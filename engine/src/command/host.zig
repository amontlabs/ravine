//! `ravine server` (backward-compatible alias `ravine host`): managing remote Ravine servers
//! (`word-server`, `multi-host-fleet`, `server-ssh-certificate-authority`,
//! `server-set-up-from-add-server`, `server-updated-and-uninstalled`), kept in `hosts.json` of
//! the data directory.
//!
//! Includes:
//! - `check`: read-only SSH readiness check (OS/arch, /dev/kvm, CoW storage, user linger, version)
//! - `setup` (`install`): check + verified SHA-256 push install + systemd user service + CA cert sync
//! - `update`: verified in-place update without stopping running computers + SSH re-sync
//! - `uninstall`: non-root removal of the 3 fixed install paths (`--local` or remote `<name>`)
//! - `add`, `list`, `remove`, `status`, `sync-ssh`, `sign-key`, `authorize-key`
//!
//! Like `ravine proxy`, these are setup commands of this machine, not actions of the API: they
//! take no `--json`, print plain text, and say what went wrong on standard error.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const ssh = @import("ssh");
const client_mod = @import("client");
const build_info = @import("build_info");
const calls = @import("calls.zig");
const host_ssh = @import("host_ssh.zig");
const parse = @import("parse.zig");
const table = @import("table.zig");
const text = @import("text.zig");

const api = engine.api;
const sys = io.sys;
const hosts = io.hosts;
const remote = io.remote;
const server_setup = io.server_setup;
const ssh_sync = ssh.sync;
const default_data = io.default_data;
const Exit = table.Exit;
const World = calls.World;
const Writer = std.Io.Writer;

/// What is said whenever a host is registered: where its secrets are, and who else reads them.
pub const secrets_disclosure =
    \\Each host keeps its own secrets. A secret you add on a host is stored on that host, not on
    \\this machine, and is never copied between hosts. On a Linux host, the host's root user can
    \\read the secrets stored there.
    \\
;

/// Carries out `ravine server ...` (alias `ravine host ...`), and returns its exit code.
pub fn run(world: *const World, data_arg: ?[]const u8, args: parse.HostArgs) u8 {
    const code = carryOut(world, data_arg, args) catch |err| switch (err) {
        error.WriteFailed => @backingInt(Exit.failed),
        error.OutOfMemory => fail(world, "out of memory.", .failed),
    };
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    return code;
}

fn carryOut(world: *const World, data_arg: ?[]const u8, args: parse.HostArgs) (Writer.Error || error{OutOfMemory})!u8 {
    // These two touch nothing of this machine's data directory, and work without one.
    switch (args) {
        .check => |c| return checkServerCmd(world, c.ssh_target, c.remote_data, c.ssh_path),
        .uninstall => |u| switch (u) {
            .local => |l| return uninstallLocalCmd(world, l.remote_data),
            .remote => {},
        },
        .add, .list, .remove, .status, .authorize_key, .sync_ssh, .sign_key, .setup, .update => {},
    }
    var data_buf: sys.PathBuf = undefined;
    const data = calls.resolveDataDir(world, data_arg, &data_buf, "ravine host") orelse return @backingInt(Exit.failed);
    // These two are about this machine's own computers, and read no list of hosts.
    switch (args) {
        .authorize_key => return host_ssh.authorizeKey(world, data),
        .sign_key => return host_ssh.signKey(world, data),
        .check, .add, .list, .remove, .status, .sync_ssh, .setup, .update, .uninstall => {},
    }
    // The commands that wait on a host take the lock only once it has answered.
    const needs_lock = switch (args) {
        .add, .remove => true,
        .list, .status, .sync_ssh, .setup, .update, .uninstall, .authorize_key, .sign_key, .check => false,
    };
    var locked = switch (try LockedRegistry.open(world, data, needs_lock)) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer locked.deinit();
    return act(world, data, &locked.reg, args);
}

/// Acquires `hosts.Lock` (when `take_lock`) and loads `hosts.json`, reporting errors on stderr.
const LockedRegistry = struct {
    lock: ?hosts.Lock,
    reg: hosts.Registry,

    const OpenResult = union(enum) { ok: LockedRegistry, failed: u8 };

    fn open(world: *const World, data: []const u8, take_lock: bool) error{OutOfMemory}!OpenResult {
        const lock: ?hosts.Lock = if (take_lock) hosts.Lock.acquire(data) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return .{ .failed = fail(world, "hosts.json could not be locked in the data directory: the list is as it was.", .failed) },
        } else null;
        errdefer if (lock) |l| l.release();
        const reg = hosts.Registry.load(world.gpa, data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => {
                if (lock) |l| l.release();
                return .{ .failed = fail(world, "hosts.json in the data directory is no list of hosts this command reads: nothing was done, and the file is left as it is.", .failed) };
            },
            error.ReadFailed, error.NameTooLong => {
                if (lock) |l| l.release();
                return .{ .failed = fail(world, "hosts.json in the data directory could not be read.", .failed) };
            },
        };
        return .{ .ok = .{ .lock = lock, .reg = reg } };
    }

    fn deinit(self: *LockedRegistry) void {
        self.reg.deinit();
        if (self.lock) |l| l.release();
    }
};

fn act(world: *const World, data: []const u8, registry: *hosts.Registry, args: parse.HostArgs) (Writer.Error || error{OutOfMemory})!u8 {
    return switch (args) {
        .add => |a| add(world, data, registry, a.name, a.ssh_target, a.remote_data, a.remote_ravine),
        .list => code: {
            const code = try list(world, registry);
            try sayHiddenDomains(world, registry, null);
            break :code code;
        },
        .remove => |name| remove(world, data, registry, name),
        .status => |name| code: {
            const code = try status(world, data, registry, name);
            try sayHiddenDomains(world, registry, name);
            break :code code;
        },
        .sync_ssh => |name| code: {
            const code = try host_ssh.syncSsh(world, data, registry, name);
            try sayHiddenDomains(world, registry, name);
            break :code code;
        },
        .setup => |s| setupServer(world, data, registry, s.name, s.ssh_target, s.bundle, s.remote_data, s.ssh_path),
        .update => |u| updateServer(world, data, registry, u.name, u.bundle, u.ssh_path),
        .uninstall => |u| switch (u) {
            .remote => |r| uninstallRemoteServer(world, data, registry, r.name, r.ssh_path),
            .local => |l| uninstallLocalCmd(world, l.remote_data),
        },
        // `carryOut` does these before hosts.json is read.
        .authorize_key => host_ssh.authorizeKey(world, data),
        .sign_key => host_ssh.signKey(world, data),
        .check => |c| checkServerCmd(world, c.ssh_target, c.remote_data, c.ssh_path),
    };
}

/// Endings of domains people reach over ssh, which no new server is named. A computer `alice` of
/// a server `dev` is the entry `alice.dev`, so `ssh alice.dev` would no longer reach the
/// domain. `local` and `localhost` are no server's name at all (`hosts.validName`).
const domain_endings = [_][]const u8{
    "ai", "app", "biz", "cc", "cloud", "co", "com", "dev", "edu", "gg", "gov", "info", "internal", "io", "lan", "me", "net", "org", "sh", "tech", "tv", "xyz",
};

fn isDomainEnding(name: []const u8) bool {
    for (domain_endings) |ending| {
        if (std.mem.eql(u8, name, ending)) return true;
    }
    return false;
}

/// Refuses a new server whose name, or whose address, would have ssh reach one host in place of
/// another. The exit code, said; null when neither does.
fn refuseShadowing(world: *const World, data: []const u8, name: []const u8, target: []const u8) error{OutOfMemory}!?u8 {
    if (isDomainEnding(name)) return failWith(world, "domains end in .{s}, and a server of that name would hide them: ssh alice.{s} would reach its computer alice, not the domain. Give the server another name, such as {s}-box.", .{ name, name, name });
    const address = if (std.mem.indexOfScalar(u8, target, '@')) |at| target[at + 1 ..] else target;
    if (try reachesComputerHere(world.gpa, data, address)) return failWith(world, "{s} is the name of a computer of this machine: ssh would reach that computer, not the server. Give the server's full name or its IP address, or another name you give it in your SSH settings.", .{address});
    return null;
}

/// Whether `ssh <address>` reaches a computer of this machine: one of the entries the engine keeps
/// in the data directory has that name. The file is read, not the engine asked, so that a server is
/// registered while none runs. Entries that do not read name no computer.
fn reachesComputerHere(gpa: std.mem.Allocator, data: []const u8, address: []const u8) error{OutOfMemory}!bool {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/ssh/{s}", .{ std.mem.trimEnd(u8, data, "/"), ssh.include.local_conf_name }) catch |err| switch (err) {
        error.NameTooLong => return false,
    };
    const entries = sys.readFileAlloc(gpa, path, ssh.config.text_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return false,
    };
    defer gpa.free(entries);
    var lines = std.mem.splitScalar(u8, entries, '\n');
    while (lines.next()) |line| {
        // ssh compares a host with a pattern in any case.
        if (std.mem.startsWith(u8, line, "Host ") and std.ascii.eqlIgnoreCase(line["Host ".len..], address)) return true;
    }
    return false;
}

/// Says of each server registered under the ending of a domain, or of `only`, what its name hides.
fn sayHiddenDomains(world: *const World, registry: *const hosts.Registry, only: ?[]const u8) Writer.Error!void {
    for (registry.hosts.items) |*h| {
        if (only) |name| if (!std.mem.eql(u8, h.name, name)) continue;
        if (!isDomainEnding(h.name)) continue;
        try world.err.print("ravine host: server {s} has the name of a domain ending. It works as before, but ssh <computer>.{s} reaches its computer, never a domain of that name. To change it: ravine server remove {s}, then ravine server add under another name.\n", .{ h.name, h.name, h.name });
    }
    try world.err.flush();
}

fn add(world: *const World, data: []const u8, registry: *hosts.Registry, name: []const u8, target: []const u8, remote_data: ?[]const u8, remote_ravine: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    if (!hosts.validName(name)) return fail(world, "a host's name is 1 to 32 lowercase letters, digits and -, starting with a letter, and never local or localhost, which name this machine.", .refused);
    if (!hosts.validSshTarget(target)) return fail(world, "the ssh target is what ssh is given to reach the host, host or user@host: letters, digits, ., _ and -. A port or another option of the host goes in your SSH settings, under that name.", .refused);
    if (remote_data) |d| {
        if (!hosts.validRemoteData(d)) return fail(world, "--remote-data is the engine's data directory on the host: an absolute path of letters, digits, ., _, - and /.", .refused);
    }
    if (remote_ravine) |p| {
        if (!hosts.validRemoteData(p)) return fail(world, "--remote-ravine is the ravine program's path on the host: an absolute path of letters, digits, ., _, - and /.", .refused);
    }
    // One already registered is said to be so, whatever its name.
    if (registry.find(name) == null) if (try refuseShadowing(world, data, name, target)) |code| return code;
    const now = sys.tryWallNs() catch |err| switch (err) {
        error.ClockFailed => return fail(world, "the clock could not be read.", .failed),
    };
    registry.add(.{
        .name = name,
        .ssh_target = target,
        .remote_data_dir = remote_data,
        .remote_ravine_path = remote_ravine,
        .added_at_ns = now,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Held to the same words above.
        error.Invalid => return fail(world, "the host's name, target or data directory is none a host takes.", .refused),
        error.Duplicate => return fail(world, "a host is already registered under this name: ravine host remove takes it out first.", .refused),
        error.Full => return fail(world, "the list of hosts is full.", .refused),
    };
    if (save(world, data, registry)) |code| return code;
    try world.out.print("Registered host {s}, reached over ssh as {s}. A computer of it is named <computer>.{s}, in ravine and in ssh.\n", .{ name, target, name });
    try world.out.print("Nothing was changed on the host. ravine host status says whether it answers. ravine host sync-ssh {s} sends it this machine's public SSH key and writes the SSH entries of its computers here.\n\n", .{name});
    try world.out.writeAll(secrets_disclosure);
    return 0;
}

fn remove(world: *const World, data: []const u8, registry: *hosts.Registry, name: []const u8) (Writer.Error || error{OutOfMemory})!u8 {
    if (!registry.remove(name)) return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    if (save(world, data, registry)) |code| return code;
    try world.out.print("Removed host {s} from this machine's list. Nothing was changed on the host: its engine, its computers and its secrets are as they were.\n", .{name});
    // Its computers have no SSH entry here any more.
    if (host_ssh.dropHost(world, data, registry, name)) |code| return code;
    return 0;
}

/// Writes the list; the exit code when it could not be written.
fn save(world: *const World, data: []const u8, registry: *const hosts.Registry) ?u8 {
    return codeOf(world, registry.save(world.gpa, data));
}

/// What `save` answers when the save ended as `saved`, with what is said of it on stderr.
fn codeOf(world: *const World, saved: hosts.SaveError!void) ?u8 {
    saved catch |err| switch (err) {
        // The list is the new one: the command goes on.
        error.NotFlushed => _ = fail(world, "hosts.json is saved, but it may be lost if this machine loses power now.", .failed),
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "hosts.json could not be written in the data directory: the list is as it was.", .failed),
    };
    return null;
}

/// A row of `list`.
const HostRow = struct {
    host: []const u8,
    ssh_target: []const u8,
    remote_data_dir: []const u8,
    os: []const u8,
    arch: []const u8,
    last_seen: []const u8,
};

fn list(world: *const World, registry: *const hosts.Registry) (Writer.Error || error{OutOfMemory})!u8 {
    var t: text.Table(HostRow) = .init(world.gpa);
    defer t.deinit();
    for (registry.hosts.items) |*h| {
        var time_buf: [30]u8 = undefined;
        try t.add(&.{
            .host = h.name,
            .ssh_target = h.ssh_target,
            .remote_data_dir = h.remote_data_dir orelse "default",
            .os = h.os orelse "-",
            .arch = h.arch orelse "-",
            .last_seen = if (h.last_seen_ns) |ns| io.json.rfc3339(&time_buf, ns) else "never",
        });
    }
    try t.print(world.out, "No host is registered: every computer is this machine's. ravine host add <name> <ssh-target> registers one.");
    return 0;
}

/// Runs `uname -sm` on the host over ssh. Null when ssh reaches no host, or is refused by it.
fn probeSsh(world: *const World, h: *const hosts.Host) ?ssh_sync.Uname {
    const opts = calls.optionsFor(world, true);
    return ssh_sync.probePlatform(.{ .ssh_path = opts.ssh_path, .connect_timeout_s = opts.ssh_connect_timeout_s }, h.ssh_target);
}

/// What the engine of a host answered.
const EngineSeen = union(enum) {
    ok: struct { version: u16, computers: u16 },
    failed: client_mod.Error,
    refused: api.ErrorCode,
};

/// Opens a connection to the host's engine through its relay, which is the protocol's
/// handshake, and reads its status.
fn probeEngine(gpa: std.mem.Allocator, opts: client_mod.Options, h: *const hosts.Host) error{OutOfMemory}!EngineSeen {
    const rc = client_mod.ReadClient.openAt(gpa, calls.targetOf(h), opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return .{ .failed = e },
    };
    defer rc.close();
    const answer = calls.readAnswer(rc, .engine_status, &{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return .{ .failed = e },
    };
    return switch (answer) {
        .ok => |v| .{ .ok = .{ .version = v.version, .computers = v.computers_count } },
        .refused => |code| .{ .refused = code },
    };
}

/// Says of each host asked whether ssh reaches it and whether its engine answers, with the
/// protocol it speaks, and keeps what the host said it is. A host that does not answer is said
/// so by name, and the others are still asked.
fn status(world: *const World, data: []const u8, registry: *hosts.Registry, only: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    const w = world.out;
    const asked: []const hosts.Host = if (only) |name|
        (registry.find(name) orelse return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused))[0..1]
    else
        registry.hosts.items;
    if (asked.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's.\n");
        return 0;
    }
    const Probed = struct {
        /// Null when ssh did not reach the host: its engine is not asked then.
        uname: ?ssh_sync.Uname = null,
        engine: error{OutOfMemory}!EngineSeen = .{ .failed = error.EngineUnreachable },
        /// When its engine answered.
        seen_ns: ?i64 = null,
    };
    var probed_buf: [hosts.hosts_max]Probed = @splat(.{});
    const probed = probed_buf[0..asked.len];
    var locked_alloc: calls.LockedAllocator = .{ .child = world.gpa };
    const Probing = struct {
        world: *const World,
        gpa: std.mem.Allocator,
        opts: client_mod.Options,
        hosts: []const hosts.Host,
        out: []Probed,

        fn run(p: *const @This(), i: usize) void {
            const h = &p.hosts[i];
            const out = &p.out[i];
            out.uname = probeSsh(p.world, h) orelse return;
            out.engine = probeEngine(p.gpa, p.opts, h);
            const seen = out.engine catch return;
            switch (seen) {
                .ok => out.seen_ns = sys.tryWallNs() catch null,
                .failed, .refused => {},
            }
        }
    };
    const probing: Probing = .{
        .world = world,
        .gpa = locked_alloc.allocator(),
        .opts = calls.optionsFor(world, true),
        .hosts = asked,
        .out = probed,
    };
    calls.fanOut(asked.len, &probing, Probing.run);

    var answered: usize = 0;
    var down: usize = 0;
    for (asked, probed) |*h, *res| {
        const uname = res.uname orelse {
            down += 1;
            try w.print("{s}: unreachable. ssh {s} did not answer, or refused your key.\n", .{ h.name, h.ssh_target });
            continue;
        };
        // A want of memory is said alone, not after half a line.
        const seen = try res.engine;
        try w.print("{s}: ssh answers ({f} {f}). ", .{ h.name, safeText(uname.os() orelse "unknown"), safeText(uname.arch() orelse "unknown") });
        switch (seen) {
            .ok => |e| {
                try w.print("Its engine answers: protocol {d}, {d} computer{s}.\n", .{ e.version, e.computers, if (e.computers == 1) "" else "s" });
                if (res.seen_ns != null) answered += 1;
            },
            .failed => |err| {
                down += 1;
                switch (err) {
                    error.EngineUnreachable => try w.writeAll("No engine answers there: start ravine-engine on the host, and have ravine on the PATH ssh gives a command.\n"),
                    error.VersionUnsupported => try w.print("Its engine speaks another protocol than this command's, {d}: update Ravine on one of the two.\n", .{api.version}),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => try w.writeAll("Its engine did not answer as the protocol says.\n"),
                }
            },
            .refused => |code| {
                down += 1;
                try w.print("Its engine refused to say its status: {s}.\n", .{@tagName(code)});
            },
        }
    }
    try w.flush();
    // What the hosts said is kept under the hosts lock by reloading and merging, so a concurrent
    // add or remove during the SSH probes is never overwritten.
    if (answered > 0) {
        var fresh = switch (try LockedRegistry.open(world, data, true)) {
            .ok => |lr| lr,
            .failed => |code| return code,
        };
        defer fresh.deinit();
        for (asked, probed) |*h, *res| {
            const seen_ns = res.seen_ns orelse continue;
            try fresh.reg.seen(h.name, seen_ns, res.uname.?.os(), res.uname.?.arch());
        }
        if (save(world, data, &fresh.reg)) |code| return code;
    }
    return if (down == 0) 0 else @backingInt(Exit.engine_unreachable);
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    return calls.failMsg(world, "ravine host", message, exit);
}

/// `fail` of a refusal, with what it names written into the message.
fn failWith(world: *const World, comptime message: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    return fail(world, std.fmt.bufPrint(&buf, message, args) catch |err| switch (err) {
        error.NoSpaceLeft => "the server's name or address is not one it can have.",
    }, .refused);
}

fn worldWithSshPath(world: *const World, ssh_path_arg: ?[]const u8, buf: *sys.PathBuf) ?World {
    var out = world.*;
    if (ssh_path_arg) |p| {
        const z = sys.pathZ(buf, "{s}", .{p}) catch |err| switch (err) {
            error.NameTooLong => return null,
        };
        out.client.ssh_path = z;
    }
    return out;
}

/// Formats remote-origin text as printable ASCII (replacing bytes `< 0x20` or `>= 0x7f` with `?`)
/// so terminal control sequences from a remote host never reach stdout or stderr.
const SafeText = struct {
    text: []const u8,

    pub fn format(self: SafeText, w: *Writer) Writer.Error!void {
        for (self.text) |ch| {
            try w.writeByte(if (ch < 0x20 or ch >= 0x7f) '?' else ch);
        }
    }
};

fn safeText(raw: []const u8) SafeText {
    return .{ .text = raw };
}

fn lowerMetaBuf(buf: *[hosts.meta_max]u8, raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > buf.len) return null;
    for (raw, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
    const s = buf[0..raw.len];
    return if (hosts.validMeta(s)) s else null;
}

fn runCheck(world: *const World, ssh_target: []const u8, remote_data: ?[]const u8, ssh_path: []const u8) error{OutOfMemory}!union(enum) {
    ok: server_setup.CheckResult,
    failed: u8,
} {
    const res = server_setup.checkServer(world.gpa, .{
        .ssh_target = ssh_target,
        .remote_data_dir = remote_data,
        .local_version = build_info.version,
        .local_protocol = api.version,
        .ssh_path = ssh_path,
        .connect_timeout_s = world.client.ssh_connect_timeout_s,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTarget => return .{ .failed = fail(world, "the ssh target is what ssh is given to reach the server, host or user@host: letters, digits, ., _ and -.", .refused) },
        error.InvalidDataDir => return .{ .failed = fail(world, "--remote-data is the engine's data directory on the server: an absolute path of letters, digits, ., _, - and /.", .refused) },
        error.InvalidVersion => return .{ .failed = fail(world, "this ravine build does not carry a valid version string.", .failed) },
        error.NameTooLong => return .{ .failed = fail(world, "the ssh path is too long.", .failed) },
    };
    return .{ .ok = res };
}

/// What becomes of the computers in a data directory that a server's service is taken off.
const left_behind = "The computers in {f} stay on disk and are no longer listed.";

fn checkServerCmd(world: *const World, ssh_target: []const u8, remote_data: ?[]const u8, ssh_path_arg: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    var ssh_buf: sys.PathBuf = undefined;
    const w_opts = worldWithSshPath(world, ssh_path_arg, &ssh_buf) orelse return fail(world, "the --ssh-path is too long.", .failed);
    var res = switch (try runCheck(world, ssh_target, remote_data, w_opts.client.ssh_path)) {
        .ok => |r| r,
        .failed => |code| return code,
    };
    defer res.deinit(world.gpa);

    const w = world.out;
    try w.print("Outcome: {s}\n", .{@tagName(res.outcome)});
    switch (res.outcome) {
        .unreachable_host => {
            try w.print("Target: {s}\n", .{ssh_target});
            return @backingInt(Exit.engine_unreachable);
        },
        .ready, .installed, .older_installed, .newer_installed, .root_needed, .unsupported_platform => {},
    }
    try w.print("System: {f} {f} ({f})\n", .{
        safeText(if (res.os_name.len > 0) res.os_name else "unknown"),
        safeText(if (res.arch.len > 0) res.arch else "unknown"),
        safeText(if (res.distro.len > 0) res.distro else "unknown"),
    });
    if (res.data_dir.len > 0) try w.print("Data directory: {f}\n", .{safeText(res.data_dir)});
    try w.print("/dev/kvm: {s} ({f})\n", .{ if (res.kvm_ok) "ok" else "not ready", safeText(res.kvm_detail) });
    try w.print("Copy-on-write storage: {s} ({f})\n", .{ if (res.cow_ok) "ok" else "not ready", safeText(res.cow_detail) });
    try w.print("User systemd linger: {s} ({f})\n", .{ if (res.linger_ok) "ok" else "not ready", safeText(res.linger_detail) });
    if (res.installed_version) |ver| {
        try w.print("Installed version: {f}", .{safeText(ver)});
        if (res.installed_protocol) |proto| try w.print(" (protocol {d})", .{proto});
        if (res.installed_ravine_path) |p| try w.print(" at {f}", .{safeText(p)});
        try w.writeAll("\n");
    } else {
        try w.writeAll("Installed version: none\n");
    }
    try w.print("Service: {s}\n", .{if (res.service_active) "active" else "inactive"});
    if (res.left_data_dir) |left| try w.print("Service data directory: {f}\n", .{safeText(left)});
    try w.print("Install paths:\n  {s}\n  {s}\n  {s}\n", .{
        res.install_paths.lib_dir,
        res.install_paths.bin_link,
        res.install_paths.service_unit,
    });
    if (res.root_command) |cmd| {
        try w.print("Root command required before setup:\n  {s}\n", .{cmd});
    }
    if (res.cut_install) try w.writeAll("An install was cut on this server. ravine server update <name> finishes it, or puts back what ran before. If its engine runs there and does not answer, a newer release takes its place; or uninstall Ravine there with ravine server uninstall <name> and set it up again, which keeps the computers and their data.\n");
    // Whether an install is the next step there. A server that has this release with the data directory
    // asked for is registered with nothing installed.
    const installs = switch (res.outcome) {
        .ready, .older_installed => true,
        .installed => !res.serves_data_dir,
        .root_needed, .newer_installed, .unsupported_platform, .unreachable_host => false,
    };
    const refusal: ?[]const u8 = if (installs) res.refusal else null;
    if (refusal) |why| {
        try w.print("{f}\n", .{safeText(why)});
    } else if (installs) if (res.left_data_dir) |left| {
        try w.print("ravine server setup has the service use {f} in place of {f}. " ++ left_behind ++ "\n", .{ safeText(res.data_dir), safeText(left), safeText(left) });
    };
    switch (res.outcome) {
        .newer_installed => try w.writeAll("The server runs a newer Ravine than this machine: update Ravine on this Mac (servers are never downgraded).\n"),
        .unsupported_platform => try w.writeAll("This server platform or architecture is not supported (requires Linux x86_64).\n"),
        .ready, .installed, .older_installed, .root_needed, .unreachable_host => {},
    }
    return switch (res.outcome) {
        .ready, .installed, .older_installed => if (refusal == null) 0 else @backingInt(Exit.refused),
        .root_needed, .newer_installed, .unsupported_platform => @backingInt(Exit.refused),
        .unreachable_host => @backingInt(Exit.engine_unreachable),
    };
}

/// Installs on the server, and says why when it did not. An update puts the same release there again, and
/// moves nothing: `remote_data` is then only for a server whose service has no data directory.
fn runInstall(
    world: *const World,
    ssh_target: []const u8,
    remote_data: ?[]const u8,
    bundle: []const u8,
    ssh_path: []const u8,
    is_update: bool,
) error{OutOfMemory}!union(enum) {
    ok: server_setup.InstallResult,
    failed: u8,
} {
    var res = server_setup.installServer(world.gpa, .{
        .ssh_target = ssh_target,
        .remote_data_dir = remote_data,
        .keeps_data = is_update,
        .version = build_info.version,
        .local_protocol = api.version,
        .replace_same = is_update,
        .bundle_dir = bundle,
        .ssh_path = ssh_path,
        .connect_timeout_s = world.client.ssh_connect_timeout_s,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTarget => return .{ .failed = fail(world, "the ssh target is invalid.", .refused) },
        error.InvalidDataDir => return .{ .failed = fail(world, "--remote-data is invalid.", .refused) },
        error.InvalidVersion => return .{ .failed = fail(world, "this ravine build does not carry a valid version string.", .failed) },
        error.InvalidBundle => return .{ .failed = fail(world, "--bundle is not a valid bundle directory.", .failed) },
        error.MissingBundleFile => return .{ .failed = fail(world, "--bundle is missing one of the 6 required payload files (ravine, ravine-engine, ravine-helper, libkrun.so, gvproxy, vmlinux).", .failed) },
        error.BundleReadFailed => return .{ .failed = fail(world, "could not read one of the payload files from --bundle.", .failed) },
        error.NameTooLong => return .{ .failed = fail(world, "a bundle or ssh path is too long.", .failed) },
    };
    switch (res.outcome) {
        .ok => return .{ .ok = res },
        .unreachable_host => {
            res.deinit(world.gpa);
            return .{ .failed = fail(world, "the server is unreachable over ssh.", .engine_unreachable) };
        },
        .hash_mismatch => {
            const fname = res.failed_file orelse "unknown file";
            say: {
                world.err.print("ravine host: SHA-256 verification failed for {f}; nothing was installed.\n", .{safeText(fname)}) catch break :say;
                world.err.flush() catch break :say;
            }
            res.deinit(world.gpa);
            return .{ .failed = @backingInt(Exit.failed) };
        },
        .service_start_failed => {
            const journal = res.journal_command orelse "journalctl --user -u ravine-engine -n 40";
            say: {
                const why = res.detail orelse "Ravine did not start on this server.";
                world.err.print("ravine host: {f} Its log says why:\n  {f}\n", .{ safeText(why), safeText(journal) }) catch break :say;
                world.err.flush() catch break :say;
            }
            res.deinit(world.gpa);
            return .{ .failed = @backingInt(Exit.failed) };
        },
        .unfinished, .failed => {
            defer res.deinit(world.gpa);
            say: {
                const w = world.err;
                w.writeAll("ravine host: ") catch break :say;
                if (res.reason != null and res.detail != null) {
                    w.print("{f}{s}\n", .{ safeText(res.detail.?), if (std.mem.endsWith(u8, res.detail.?, ".")) "" else "." }) catch break :say;
                } else if (res.detail) |d| {
                    w.print("server install failed ({f}).\n", .{safeText(d)}) catch break :say;
                } else {
                    w.writeAll("server install failed.\n") catch break :say;
                }
                w.flush() catch break :say;
            }
            return .{ .failed = @backingInt(exitOf(res.reason)) };
        },
    }
}

/// A server that has a release this machine must not replace is refused; what may do better when it is
/// run again failed.
fn exitOf(reason: ?server_setup.Reason) Exit {
    return switch (reason orelse return .failed) {
        .newer_installed, .engine_unknown => .refused,
        .changed_meanwhile, .busy, .no_flock, .no_systemd, .wrong_files, .file_in_way, .disk_full, .tar_failed, .bad_manifest, .missing_args, .went_back, .none_runs, .systemd_failed, .still_starting, .unfinished, .putting_back => .failed,
    };
}

fn setupServer(
    world: *const World,
    data: []const u8,
    registry: *const hosts.Registry,
    name: []const u8,
    ssh_target: []const u8,
    bundle: []const u8,
    remote_data: ?[]const u8,
    ssh_path_arg: ?[]const u8,
) (Writer.Error || error{OutOfMemory})!u8 {
    if (!hosts.validName(name)) return fail(world, "a server's name is 1 to 32 lowercase letters, digits and -, starting with a letter, and never local or localhost, which name this machine.", .refused);
    if (!hosts.validSshTarget(ssh_target)) return fail(world, "the ssh target is what ssh is given to reach the server, host or user@host: letters, digits, ., _ and -.", .refused);
    if (remote_data) |d| {
        if (!hosts.validRemoteData(d)) return fail(world, "--remote-data is the engine's data directory on the server: an absolute path of letters, digits, ., _, - and /.", .refused);
    }
    if (bundle.len == 0) return fail(world, "--bundle must name a directory.", .refused);
    if (registry.find(name) != null) return fail(world, "a server is already registered under this name: ravine server remove takes it out first.", .refused);
    // Before anything is asked of the server or put on it.
    if (try refuseShadowing(world, data, name, ssh_target)) |code| return code;

    var ssh_buf: sys.PathBuf = undefined;
    const sync_world = worldWithSshPath(world, ssh_path_arg, &ssh_buf) orelse return fail(world, "the --ssh-path is too long.", .failed);

    var check_res = switch (try runCheck(world, ssh_target, remote_data, sync_world.client.ssh_path)) {
        .ok => |r| r,
        .failed => |code| return code,
    };
    defer check_res.deinit(world.gpa);

    var installed_now = false;
    var install_res: ?server_setup.InstallResult = null;
    defer if (install_res) |*ir| ir.deinit(world.gpa);

    // One that runs this release with another data directory does not run what is asked for.
    const runs_as_asked = check_res.serves_data_dir and switch (check_res.outcome) {
        .installed => true,
        .unreachable_host, .root_needed, .ready, .older_installed, .newer_installed, .unsupported_platform => false,
    };
    switch (check_res.outcome) {
        .unreachable_host => return fail(world, "the server is unreachable over ssh.", .engine_unreachable),
        .unsupported_platform => return fail(world, "the server's platform or architecture is not supported (requires Linux x86_64).", .refused),
        .root_needed => {
            say: {
                if (check_res.root_command) |cmd| {
                    world.err.print("ravine host: root prerequisites are missing on the server; nothing was installed. Run:\n  {s}\n", .{cmd}) catch break :say;
                } else {
                    world.err.print("ravine host: {f}; nothing was installed.\n", .{safeText(check_res.kvm_detail)}) catch break :say;
                }
                world.err.flush() catch break :say;
            }
            return @backingInt(Exit.refused);
        },
        .newer_installed => {
            say: {
                world.err.print(
                    "ravine host: the server runs a newer Ravine ({f}) than this machine ({s}): update Ravine on this Mac. Servers are never downgraded.\n",
                    .{ safeText(check_res.installed_version orelse "newer"), build_info.version },
                ) catch break :say;
                world.err.flush() catch break :say;
            }
            return @backingInt(Exit.refused);
        },
        .ready, .older_installed, .installed => if (!runs_as_asked) {
            if (check_res.left_data_dir) |left| {
                try world.out.print("This has the service on {s} use {s} in place of {f}. " ++ left_behind ++ "\n", .{ ssh_target, remote_data.?, safeText(left), safeText(left) });
                try world.out.flush();
            }
            install_res = switch (try runInstall(world, ssh_target, remote_data, bundle, sync_world.client.ssh_path, false)) {
                .ok => |ir| ir,
                .failed => |code| return code,
            };
            installed_now = true;
        },
    }

    // With none asked for the service keeps the one it has, and the server is reached by it.
    const kept_data: ?[]const u8 = if (remote_data != null)
        null
    else if (install_res) |*ir| (if (ir.kept_data_dir) |d| (if (d.len > 0) d else null) else null) else check_res.kept_data_dir;

    const raw_ravine_path: ?[]const u8 = if (install_res) |*ir|
        ir.remote_ravine_path orelse check_res.installed_ravine_path
    else
        check_res.installed_ravine_path;
    const remote_ravine_path: ?[]const u8 = if (raw_ravine_path) |p|
        (if (hosts.validRemoteData(p)) p else null)
    else
        null;

    var os_buf: [hosts.meta_max]u8 = undefined;
    var arch_buf: [hosts.meta_max]u8 = undefined;
    const os_val = lowerMetaBuf(&os_buf, check_res.os_name);
    const arch_val = lowerMetaBuf(&arch_buf, check_res.arch);

    const now = sys.tryWallNs() catch |err| switch (err) {
        error.ClockFailed => return fail(world, "the clock could not be read.", .failed),
    };

    var fresh = switch (try LockedRegistry.open(world, data, true)) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer fresh.deinit();
    fresh.reg.add(.{
        .name = name,
        .ssh_target = ssh_target,
        .remote_data_dir = remote_data orelse kept_data,
        .remote_ravine_path = remote_ravine_path,
        .added_at_ns = now,
        .os = os_val,
        .arch = arch_val,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return fail(world, "the server's name, target or data directory is invalid.", .refused),
        error.Duplicate => return fail(world, "a server is already registered under this name: ravine server remove takes it out first.", .refused),
        error.Full => return fail(world, "the list of servers is full.", .refused),
    };
    if (save(world, data, &fresh.reg)) |code| return code;

    if (installed_now) {
        try world.out.print("Installed Ravine {s} on {s} ({s}, {s}, {s}) and registered server {s}.", .{
            build_info.version,
            ssh_target,
            check_res.install_paths.lib_dir,
            check_res.install_paths.bin_link,
            check_res.install_paths.service_unit,
            name,
        });
    } else {
        try world.out.print("Server {s} already runs Ravine {f}; registered as {s}.", .{
            ssh_target,
            safeText(check_res.installed_version orelse build_info.version),
            name,
        });
    }
    if (kept_data) |dir| {
        try world.out.print(" Its data is in {f}, as before.", .{safeText(dir)});
    } else if (installed_now) if (check_res.left_data_dir) |left| {
        try world.out.print(" Its data is in {s} now. " ++ left_behind, .{ remote_data.?, safeText(left) });
    };
    try world.out.writeAll("\n");

    const sync_code = try host_ssh.syncSsh(&sync_world, data, &fresh.reg, name);
    try world.out.writeAll("\n");
    try world.out.writeAll(secrets_disclosure);
    return sync_code;
}

fn updateServer(
    world: *const World,
    data: []const u8,
    registry: *const hosts.Registry,
    name: []const u8,
    bundle: []const u8,
    ssh_path_arg: ?[]const u8,
) (Writer.Error || error{OutOfMemory})!u8 {
    if (bundle.len == 0) return fail(world, "--bundle must name a directory.", .refused);
    const h = registry.find(name) orelse return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);

    var ssh_buf: sys.PathBuf = undefined;
    const sync_world = worldWithSshPath(world, ssh_path_arg, &ssh_buf) orelse return fail(world, "the --ssh-path is too long.", .failed);

    var install_res = switch (try runInstall(world, h.ssh_target, h.remote_data_dir, bundle, sync_world.client.ssh_path, true)) {
        .ok => |ir| ir,
        .failed => |code| return code,
    };
    defer install_res.deinit(world.gpa);

    var fresh = switch (try LockedRegistry.open(world, data, true)) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer fresh.deinit();
    var data_found: ?[]const u8 = null;
    if (fresh.reg.find(name)) |fh| {
        const arena = fresh.reg.arena.allocator();
        if (install_res.remote_ravine_path) |p| {
            if (hosts.validRemoteData(p)) fh.remote_ravine_path = try arena.dupe(u8, p);
        }
        // The service can have another data directory than the one this machine registered: it kept it, and
        // is reached by no other.
        if (install_res.kept_data_dir) |kept| if (install_res.remote_data_dir) |dir| {
            const is_registered = if (fh.remote_data_dir) |d| std.mem.eql(u8, d, dir) else kept.len == 0;
            if (!is_registered) {
                fh.remote_data_dir = if (kept.len > 0) try arena.dupe(u8, kept) else null;
                data_found = dir;
            }
        };
        if (save(world, data, &fresh.reg)) |code| return code;
    }

    try world.out.print("Updated server {s} in place to Ravine {s} without stopping running computers.", .{ name, build_info.version });
    if (data_found) |dir| try world.out.print(" Its data is in {f}, as before, and {s} is registered with that now.", .{ safeText(dir), name });
    try world.out.writeAll("\n");
    return host_ssh.syncSsh(&sync_world, data, &fresh.reg, name);
}

fn uninstallRemoteServer(
    world: *const World,
    data: []const u8,
    registry: *const hosts.Registry,
    name: []const u8,
    ssh_path_arg: ?[]const u8,
) (Writer.Error || error{OutOfMemory})!u8 {
    const h = registry.find(name) orelse return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    var ssh_buf: sys.PathBuf = undefined;
    const w_opts = worldWithSshPath(world, ssh_path_arg, &ssh_buf) orelse return fail(world, "the --ssh-path is too long.", .failed);

    var res = server_setup.uninstallServer(world.gpa, .{
        .ssh_target = h.ssh_target,
        .remote_data_dir = h.remote_data_dir,
        .ssh_path = w_opts.client.ssh_path,
        .connect_timeout_s = w_opts.client.ssh_connect_timeout_s,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTarget => return fail(world, "the server's ssh target is invalid.", .refused),
        error.InvalidDataDir => return fail(world, "the server's remote data directory is invalid.", .refused),
        error.InvalidHomeDir => return fail(world, "the server's home directory is invalid.", .failed),
        error.NameTooLong => return fail(world, "the ssh path is too long.", .failed),
        error.WriteFailed, error.DataUnknown, error.InstallRunning, error.EngineRunning, error.EngineUnknown => return fail(world, "uninstall could not remove files on the server.", .failed),
    };
    defer res.deinit(world.gpa);

    switch (res.outcome) {
        .unreachable_host => return fail(world, "the server is unreachable over ssh; nothing was uninstalled.", .engine_unreachable),
        .failed => return uninstallRefused(world, "uninstall failed on the server: ", &res),
        .ok => {},
    }

    var fresh = switch (try LockedRegistry.open(world, data, true)) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer fresh.deinit();
    _ = fresh.reg.remove(name);
    if (save(world, data, &fresh.reg)) |code| return code;

    try writeUninstallReport(world.out, &res, h.remote_data_dir);
    try world.out.print("Removed server {s} from this machine's list.\n", .{name});
    if (host_ssh.dropHost(world, data, &fresh.reg, name)) |code| return code;
    return 0;
}

fn uninstallLocalCmd(world: *const World, remote_data: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    const home = world.env.get("HOME") orelse return fail(world, "HOME is not set: cannot locate ~/.local/lib/ravine, ~/.local/bin/ravine, or ~/.config/systemd/user/ravine-engine.service.", .failed);
    var res = server_setup.uninstallLocal(world.gpa, home, remote_data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHomeDir => return fail(world, "HOME is not a valid absolute directory.", .failed),
        error.InvalidDataDir => return fail(world, "--remote-data is invalid: an absolute path of letters, digits, ., _, - and /.", .refused),
        error.InvalidTarget => return fail(world, "invalid target.", .failed),
        error.NameTooLong => return fail(world, "a path is too long.", .failed),
        error.WriteFailed => return fail(world, "could not remove one of the installed paths.", .failed),
        error.InstallRunning => return fail(world, "an install is still finishing on this machine, so nothing was removed. Try again in a few minutes.", .failed),
        error.EngineRunning => return fail(world, "the engine still runs here: systemctl --user stop ravine-engine.service did not stop it, or another engine runs with the same data directory. Nothing was removed.", .failed),
        error.EngineUnknown => return fail(world, "whether the engine still runs here could not be told: the data directory could not be opened, or systemctl --user did not answer and the processes could not be looked at. Nothing was removed. Sign in as this user so that systemctl --user status answers, then run this again.", .failed),
        error.DataUnknown => return fail(world, "the way to the data directory could not be followed to its end: a place on it cannot be looked at by this user, or its path is too long. Nothing was removed.", .failed),
    };
    defer res.deinit(world.gpa);
    switch (res.outcome) {
        .ok => {},
        .failed, .unreachable_host => return uninstallRefused(world, "uninstall failed: ", &res),
    }
    try writeUninstallReport(world.out, &res, remote_data);
    return 0;
}

/// Says after `what` why an uninstall failed, and gives the exit code.
fn uninstallRefused(world: *const World, what: []const u8, res: *const server_setup.UninstallResult) u8 {
    const why = res.detail orelse "it did not say why";
    say: {
        world.err.print("ravine host: {s}{f}{s}\n", .{ what, safeText(why), if (std.mem.endsWith(u8, why, ".")) "" else "." }) catch break :say;
        world.err.flush() catch break :say;
    }
    return @backingInt(Exit.failed);
}

fn writeUninstallReport(w: *Writer, res: *const server_setup.UninstallResult, fallback_data: ?[]const u8) Writer.Error!void {
    try w.print("Removed ~/.config/systemd/user/ravine-engine.service: {s}\n", .{if (res.removed_service) "yes" else "not present"});
    try w.print("Removed ~/.local/bin/ravine: {s}\n", .{if (res.removed_bin) "yes" else "not present"});
    try w.print("Removed ~/.local/lib/ravine/: {s}\n", .{if (res.removed_lib) "yes" else "not present"});
    try w.print("Data directory kept untouched: {f}\n", .{safeText(res.kept_data_dir orelse fallback_data orelse "~/.local/share/ravine")});
}

const testing = std.testing;

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        testing.allocator.free(self.out);
        testing.allocator.free(self.err);
    }
};

fn runHost(data: []const u8, args: parse.HostArgs, ssh_path: ?[:0]const u8) !Ran {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
    if (ssh_path) |p| world.client.ssh_path = p;
    const code = run(&world, data, args);
    const o = try out.toOwnedSlice();
    errdefer testing.allocator.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

fn tmpData(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    const p = try sys.pathZ(buf, "/tmp/ravine-host-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(p);
    return p;
}

fn removeData(dir: [:0]const u8) void {
    const found = sys.listDir(testing.allocator, dir) catch return;
    defer sys.freeNames(testing.allocator, found);
    for (found) |name| {
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        sys.unlink(child) catch continue;
    }
    sys.rmdir(dir) catch return;
}

test "a server is not registered under the ending of a domain, and one that was keeps working, with a word on it" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    for ([_][]const u8{ "dev", "app", "io", "com", "ai", "sh", "internal" }) |name| {
        const setup: parse.HostArgs = .{ .setup = .{ .name = name, .ssh_target = "me@box", .bundle = "/nowhere", .remote_data = null, .ssh_path = "/nonexistent/ssh" } };
        for ([_]parse.HostArgs{ .{ .add = .{ .name = name, .ssh_target = "me@box", .remote_data = null } }, setup }) |args| {
            const ran = try runHost(data, args, null);
            defer ran.deinit();
            try testing.expectEqual(@as(u8, 1), ran.code);
            try testing.expectEqualStrings("", ran.out);
            var want: [128]u8 = undefined;
            try testing.expect(std.mem.indexOf(u8, ran.err, try std.fmt.bufPrint(&want, "domains end in .{s}", .{name})) != null);
        }
    }
    for ([_][]const u8{ "devbox", "dev-1", "apps", "studio" }) |name| try testing.expect(!isDomainEnding(name));

    // One registered under such a name before is listed as ever, and its name is spoken of apart.
    {
        var reg = try hosts.Registry.load(testing.allocator, data);
        defer reg.deinit();
        try reg.add(.{ .name = "dev", .ssh_target = "me@box", .added_at_ns = 1 });
        try reg.add(.{ .name = "mini", .ssh_target = "mini", .added_at_ns = 2 });
        try reg.save(testing.allocator, data);
    }
    const listed = try runHost(data, .list, null);
    defer listed.deinit();
    try testing.expectEqual(@as(u8, 0), listed.code);
    try testing.expect(std.mem.indexOf(u8, listed.out, "dev ") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed.err, "\n"));
    try testing.expect(std.mem.startsWith(u8, listed.err, "ravine host: server dev has the name of a domain ending"));
    // Asked of another server, nothing is said of it.
    const other = try runHost(data, .{ .status = "mini" }, "/nonexistent/ssh");
    defer other.deinit();
    try testing.expectEqualStrings("", other.err);
    const asked = try runHost(data, .{ .status = "dev" }, "/nonexistent/ssh");
    defer asked.deinit();
    try testing.expect(std.mem.indexOf(u8, asked.err, "server dev has the name of a domain ending") != null);
}

test "a server is not registered at the name of a computer of this machine, which ssh would reach in its place" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{data});
    try sys.mkdirPrivate(ssh_dir);
    defer removeData(ssh_dir);
    // The entries as the engine writes them.
    var text_buf: [8192]u8 = undefined;
    try ssh.config.writeManaged(testing.allocator, ssh_dir, ssh.include.local_conf_name, &text_buf, .{ .ravine = "/usr/local/bin/ravine" }, &.{
        .{ .alias = "main", .user = "u", .identity_file = "/k", .known_hosts_file = "/h", .computer = 1 },
        .{ .alias = "web", .user = "u", .identity_file = "/k", .known_hosts_file = "/h", .computer = 2 },
    }, null);
    for ([_][]const u8{ "web", "me@web", "me@WEB" }) |target| {
        const setup: parse.HostArgs = .{ .setup = .{ .name = "box", .ssh_target = target, .bundle = "/nowhere", .remote_data = null, .ssh_path = "/nonexistent/ssh" } };
        for ([_]parse.HostArgs{ .{ .add = .{ .name = "box", .ssh_target = target, .remote_data = null } }, setup }) |args| {
            const ran = try runHost(data, args, null);
            defer ran.deinit();
            try testing.expectEqual(@as(u8, 1), ran.code);
            try testing.expectEqualStrings("", ran.out);
            try testing.expect(std.mem.indexOf(u8, ran.err, "is the name of a computer of this machine: ssh would reach that computer, not the server.") != null);
        }
    }
    // An address that only holds the name is another host's, and so is the user before the @.
    for ([_][]const u8{ "web.example.com", "web@box", "website" }, [_][]const u8{ "a", "b", "c" }) |target, name| {
        const ran = try runHost(data, .{ .add = .{ .name = name, .ssh_target = target, .remote_data = null } }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
    }
}

test "a host is added once, listed, and removed, and adding one says who reads its secrets" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    {
        const none = try runHost(data, .list, null);
        defer none.deinit();
        try testing.expectEqual(@as(u8, 0), none.code);
        try testing.expect(std.mem.startsWith(u8, none.out, "No host is registered"));
    }
    {
        const added = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "me@devbox.ts.net", .remote_data = "/srv/ravine" } }, null);
        defer added.deinit();
        try testing.expectEqual(@as(u8, 0), added.code);
        try testing.expectEqualStrings("", added.err);
        try testing.expect(std.mem.indexOf(u8, added.out, "Registered host devbox, reached over ssh as me@devbox.ts.net.") != null);
        try testing.expect(std.mem.indexOf(u8, added.out, "<computer>.devbox") != null);
        // Said in plain words, every time a host is registered.
        try testing.expect(std.mem.indexOf(u8, added.out, "On a Linux host, the host's root user can\nread the secrets stored there.") != null);
        try testing.expect(std.mem.indexOf(u8, added.out, "is stored on that host, not on\nthis machine") != null);
    }
    {
        const again = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "other", .remote_data = null } }, null);
        defer again.deinit();
        try testing.expectEqual(@as(u8, 1), again.code);
        try testing.expectEqualStrings("", again.out);
        try testing.expect(std.mem.startsWith(u8, again.err, "ravine host: a host is already registered under this name"));
    }
    // A name, a target or a directory that is none a host takes is refused, and nothing is kept.
    const refused = [_]parse.HostArgs{
        .{ .add = .{ .name = "local", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "localhost", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "Dev", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "a.b", .ssh_target = "h", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "-oProxyCommand=evil", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "h; id", .remote_data = null } },
        .{ .add = .{ .name = "ok", .ssh_target = "h", .remote_data = "/a b" } },
        .{ .add = .{ .name = "ok", .ssh_target = "h", .remote_data = "relative" } },
        .{ .remove = "mini" },
        .{ .status = "mini" },
    };
    for (refused) |args| {
        const ran = try runHost(data, args, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 1), ran.code);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "ravine host: "));
    }
    {
        const listed = try runHost(data, .list, null);
        defer listed.deinit();
        try testing.expectEqualStrings(
            \\host    ssh_target        remote_data_dir  os  arch  last_seen
            \\devbox  me@devbox.ts.net  /srv/ravine      -   -     never
            \\
        , listed.out);
    }
    {
        const removed = try runHost(data, .{ .remove = "devbox" }, null);
        defer removed.deinit();
        try testing.expectEqual(@as(u8, 0), removed.code);
        try testing.expect(std.mem.startsWith(u8, removed.out, "Removed host devbox"));
        var reg = try hosts.Registry.load(testing.allocator, data);
        defer reg.deinit();
        try testing.expectEqual(@as(usize, 0), reg.hosts.items.len);
    }
}

test "a list that is in place, and not surely on the disk, is said to be saved, and the command goes on" {
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const world: World = .{ .gpa = testing.allocator, .out = &out.writer, .err = &err.writer, .env = default_data.Env.process };
    try testing.expectEqual(@as(?u8, null), codeOf(&world, {}));
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(@as(?u8, null), codeOf(&world, error.NotFlushed));
    try testing.expectEqualStrings("ravine host: hosts.json is saved, but it may be lost if this machine loses power now.\n", err.written());
    err.clearRetainingCapacity();
    try testing.expectEqual(@as(?u8, @backingInt(Exit.failed)), codeOf(&world, error.WriteFailed));
    try testing.expect(std.mem.endsWith(u8, err.written(), "the list is as it was.\n"));
}

test "a list of hosts that does not read is never written over" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    try sys.writeFileAtomic(data, hosts.file_name, "not a list");
    for ([_]parse.HostArgs{ .list, .{ .add = .{ .name = "devbox", .ssh_target = "h", .remote_data = null } }, .{ .remove = "devbox" }, .{ .status = null } }) |args| {
        const ran = try runHost(data, args, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try testing.expectEqualStrings("", ran.out);
    }
    var file_buf: sys.PathBuf = undefined;
    const kept = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&file_buf, "{s}/{s}", .{ data, hosts.file_name }), 4096);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("not a list", kept);
}

test "status says a host ssh does not reach is unreachable, and one with no engine has none" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);
    {
        const added = try runHost(data, .{ .add = .{ .name = "devbox", .ssh_target = "devbox", .remote_data = null } }, null);
        added.deinit();
    }
    // An ssh that reaches nothing: the host is said unreachable, by name, and nothing is kept.
    var down_buf: sys.PathBuf = undefined;
    const down = try remote.writeFakeSsh(data, "ssh-down", "exit 255", &down_buf);
    {
        const ran = try runHost(data, .{ .status = null }, down);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.out, "devbox: unreachable."));
    }
    // An ssh that reaches the host, where no ravine answers: ssh is said to answer, the engine not.
    var up_buf: sys.PathBuf = undefined;
    const up = try remote.writeFakeSsh(data, "ssh-up", "if [ \"$1\" = uname ]; then echo 'Linux x86_64'; exit 0; fi\nexit 127", &up_buf);
    {
        const ran = try runHost(data, .{ .status = "devbox" }, up);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 3), ran.code);
        try testing.expect(std.mem.startsWith(u8, ran.out, "devbox: ssh answers (linux x86_64). No engine answers there"));
    }
    var reg = try hosts.Registry.load(testing.allocator, data);
    defer reg.deinit();
    try testing.expectEqual(@as(?i64, null), reg.find("devbox").?.last_seen_ns);
}

test "remote-origin strings from server_setup are sanitized before printing to stdout or stderr" {
    var buf: sys.PathBuf = undefined;
    const data = try tmpData(&buf);
    defer removeData(data);

    // 1. server check with ANSI ESC sequences in remote fields -> no raw 0x1b on stdout.
    var check_ssh_buf: sys.PathBuf = undefined;
    const check_ssh = try remote.writeFakeSsh(
        data,
        "ssh-ansi-check",
        \\cat >/dev/null
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=\033[31mEvilOS\033[0m\nhome=/home/me\ndata_dir=/home/me/\033[31mdata\nkvm_state=ok\ncow_state=ok\ncow_detail=\033[31mBtrfs\nlinger_state=on\nravine_path=/home/me/\033[31mbin/ravine\nravine_version=ravine 0.0.0, protocol 9\nservice_active=no\nlib_exists=yes\nRAVINE_CHECK_END\n'
    ,
        &check_ssh_buf,
    );
    {
        const ran = try runHost(data, .{ .check = .{ .ssh_target = "me@evil", .remote_data = null, .ssh_path = check_ssh } }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.out, 0x1b));
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.err, 0x1b));
        try testing.expect(std.mem.indexOf(u8, ran.out, "?[31mEvilOS?[0m") != null);
        try testing.expect(std.mem.indexOf(u8, ran.out, "/home/me/?[31mdata") != null);
        try testing.expect(std.mem.indexOf(u8, ran.out, "?[31mBtrfs") != null);
        try testing.expect(std.mem.indexOf(u8, ran.out, "/home/me/?[31mbin/ravine") != null);
    }

    // 2. server update hitting RAVINE_ERR and RAVINE_HASH_MISMATCH with ANSI ESC -> no raw 0x1b on stderr.
    {
        const added = try runHost(data, .{ .add = .{ .name = "evil", .ssh_target = "me@evil", .remote_data = null } }, null);
        defer added.deinit();
        try testing.expectEqual(@as(u8, 0), added.code);
    }
    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try tmpData(&bundle_buf);
    defer removeData(bundle);
    for ([_][]const u8{ "ravine", "ravine-engine", "ravine-helper", "libkrun.so", "gvproxy", "vmlinux" }) |fname| {
        try sys.writeFileAtomic(bundle, fname, "payload");
    }

    var err_ssh_buf: sys.PathBuf = undefined;
    const err_ssh = try remote.writeFakeSsh(
        data,
        "ssh-ansi-err",
        "printf 'RAVINE_ERR \\033[31mbad_detail\\n'\nexit 1",
        &err_ssh_buf,
    );
    {
        const ran = try runHost(data, .{ .update = .{ .name = "evil", .bundle = bundle, .ssh_path = err_ssh } }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.out, 0x1b));
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.err, 0x1b));
        try testing.expect(std.mem.indexOf(u8, ran.err, "?[31mbad_detail") != null);
    }

    var hash_ssh_buf: sys.PathBuf = undefined;
    const hash_ssh = try remote.writeFakeSsh(
        data,
        "ssh-ansi-hash",
        \\printf 'RAVINE_READY\n'
        \\while IFS= read -r line; do
        \\  if [ "$line" = "END" ]; then break; fi
        \\done
        \\printf 'RAVINE_STREAM\n'
        \\cat >/dev/null
        \\printf 'RAVINE_HASH_MISMATCH \033[31mravine-helper\n'
        \\exit 1
    ,
        &hash_ssh_buf,
    );
    {
        const ran = try runHost(data, .{ .update = .{ .name = "evil", .bundle = bundle, .ssh_path = hash_ssh } }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 2), ran.code);
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.out, 0x1b));
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.err, 0x1b));
        try testing.expect(std.mem.indexOf(u8, ran.err, "?[31mravine-helper") != null);
    }

    // 3. server uninstall returning ANSI ESC in DATA= -> no raw 0x1b on stdout.
    var un_ssh_buf: sys.PathBuf = undefined;
    const un_ssh = try remote.writeFakeSsh(
        data,
        "ssh-ansi-uninst",
        "cat >/dev/null\nprintf 'RAVINE_UNINSTALLED\\nDATA=/home/me/\\033[31mdata\\nREMOVED_SERVICE=1\\nREMOVED_BIN=1\\nREMOVED_LIB=1\\n'",
        &un_ssh_buf,
    );
    {
        const ran = try runHost(data, .{ .uninstall = .{ .remote = .{ .name = "evil", .ssh_path = un_ssh } } }, null);
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.code);
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.out, 0x1b));
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, ran.err, 0x1b));
        try testing.expect(std.mem.indexOf(u8, ran.out, "/home/me/?[31mdata") != null);
    }
}
