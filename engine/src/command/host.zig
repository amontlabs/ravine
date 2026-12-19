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
    switch (args) {
        .check => |c| {
            const code = checkServerCmd(world, c.ssh_target, c.remote_data, c.ssh_path) catch |err| switch (err) {
                error.WriteFailed => @backingInt(Exit.failed),
                error.OutOfMemory => fail(world, "out of memory.", .failed),
            };
            world.out.flush() catch |err| switch (err) {
                error.WriteFailed => return @backingInt(Exit.failed),
            };
            return code;
        },
        .uninstall => |u| switch (u) {
            .local => |l| {
                const code = uninstallLocalCmd(world, l.remote_data) catch |err| switch (err) {
                    error.WriteFailed => @backingInt(Exit.failed),
                    error.OutOfMemory => fail(world, "out of memory.", .failed),
                };
                world.out.flush() catch |err| switch (err) {
                    error.WriteFailed => return @backingInt(Exit.failed),
                };
                return code;
            },
            .remote => {},
        },
        .add, .list, .remove, .status, .authorize_key, .sync_ssh, .sign_key, .setup, .update => {},
    }

    var data_buf: sys.PathBuf = undefined;
    const data = calls.resolveDataDir(world, data_arg, &data_buf, "ravine host") orelse return @backingInt(Exit.failed);

    switch (args) {
        .authorize_key => {
            const code = host_ssh.authorizeKey(world, data) catch |err| switch (err) {
                error.WriteFailed => @backingInt(Exit.failed),
            };
            world.out.flush() catch |err| switch (err) {
                error.WriteFailed => return @backingInt(Exit.failed),
            };
            return code;
        },
        .sign_key => {
            const code = host_ssh.signKey(world, data) catch |err| switch (err) {
                error.WriteFailed => @backingInt(Exit.failed),
            };
            world.out.flush() catch |err| switch (err) {
                error.WriteFailed => return @backingInt(Exit.failed),
            };
            return code;
        },
        .add, .list, .remove, .status, .sync_ssh, .check, .setup, .update, .uninstall => {},
    }

    const needs_lock = switch (args) {
        .add, .remove => true,
        .list, .status, .sync_ssh, .setup, .update, .uninstall => false,
        .authorize_key, .sign_key, .check => false,
    };
    var locked = switch (LockedRegistry.open(world, data, needs_lock) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
    }) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer locked.deinit();
    const code = act(world, data, &locked.reg, args) catch |err| switch (err) {
        error.WriteFailed => @backingInt(Exit.failed),
        error.OutOfMemory => fail(world, "out of memory.", .failed),
    };
    world.out.flush() catch |err| switch (err) {
        error.WriteFailed => return @backingInt(Exit.failed),
    };
    return code;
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
        .list => list(world, registry),
        .remove => |name| remove(world, data, registry, name),
        .status => |name| status(world, data, registry, name),
        .sync_ssh => |name| host_ssh.syncSsh(world, data, registry, name),
        .setup => |s| setupServer(world, data, registry, s.name, s.ssh_target, s.bundle, s.remote_data, s.ssh_path),
        .update => |u| updateServer(world, data, registry, u.name, u.bundle, u.ssh_path),
        .uninstall => |u| switch (u) {
            .remote => |r| uninstallRemoteServer(world, data, registry, r.name, r.ssh_path),
            .local => |l| uninstallLocalCmd(world, l.remote_data),
        },
        // `run` carries these out before hosts.json is read.
        .authorize_key => host_ssh.authorizeKey(world, data),
        .sign_key => host_ssh.signKey(world, data),
        .check => |c| checkServerCmd(world, c.ssh_target, c.remote_data, c.ssh_path),
    };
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
    registry.save(world.gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return fail(world, "out of memory.", .failed),
        error.WriteFailed, error.NameTooLong => return fail(world, "hosts.json could not be written in the data directory: the list is as it was.", .failed),
    };
    return null;
}

/// A cell of a row of `list`.
fn cellOut(w: *Writer, cell: []const u8, width: usize, last: bool) Writer.Error!void {
    try w.writeAll(cell);
    if (last) return w.writeAll("\n");
    try w.splatByteAll(' ', width - cell.len + 2);
}

const columns = [_][]const u8{ "host", "ssh_target", "remote_data_dir", "os", "arch", "last_seen" };

fn cellsOf(h: *const hosts.Host, time_buf: *[30]u8) [columns.len][]const u8 {
    return .{
        h.name,
        h.ssh_target,
        h.remote_data_dir orelse "default",
        h.os orelse "-",
        h.arch orelse "-",
        if (h.last_seen_ns) |t| io.json.rfc3339(time_buf, t) else "never",
    };
}

fn list(world: *const World, registry: *const hosts.Registry) Writer.Error!u8 {
    const w = world.out;
    if (registry.hosts.items.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's. ravine host add <name> <ssh-target> registers one.\n");
        return 0;
    }
    var widths: [columns.len]usize = undefined;
    for (columns, 0..) |name, j| widths[j] = name.len;
    for (registry.hosts.items) |*h| {
        var time_buf: [30]u8 = undefined;
        for (cellsOf(h, &time_buf), 0..) |cell, j| widths[j] = @max(widths[j], cell.len);
    }
    for (columns, 0..) |name, j| try cellOut(w, name, widths[j], j + 1 == columns.len);
    for (registry.hosts.items) |*h| {
        var time_buf: [30]u8 = undefined;
        for (cellsOf(h, &time_buf), 0..) |cell, j| try cellOut(w, cell, widths[j], j + 1 == columns.len);
    }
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
    const r = rc.readActionReplyBorrowed(.engine, .status, &{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return .{ .failed = e },
    };
    return switch (client_mod.replyAs(.engine_status, r)) {
        .answer => |v| .{ .ok = .{ .version = v.version, .computers = v.computers_count } },
        .refused => |code| .{ .refused = code },
        .other => .{ .failed = error.ProtocolViolation },
    };
}

/// Says of each host asked whether ssh reaches it and whether its engine answers, with the
/// protocol it speaks, and keeps what the host said it is. A host that does not answer is said
/// so by name, and the others are still asked.
fn status(world: *const World, data: []const u8, registry: *hosts.Registry, only: ?[]const u8) (Writer.Error || error{OutOfMemory})!u8 {
    const w = world.out;
    if (only) |name| {
        if (registry.find(name) == null) return fail(world, "no host is registered under this name. ravine host list shows the hosts.", .refused);
    } else if (registry.hosts.items.len == 0) {
        try w.writeAll("No host is registered: every computer is this machine's.\n");
        return 0;
    }
    var targets: [hosts.hosts_max]*const hosts.Host = undefined;
    var target_len: usize = 0;
    for (registry.hosts.items) |*h| {
        if (only) |name| {
            if (!std.mem.eql(u8, h.name, name)) continue;
        }
        if (target_len < targets.len) {
            targets[target_len] = h;
            target_len += 1;
        }
    }
    const ProbeResult = struct {
        uname: ?ssh_sync.Uname = null,
        engine: ?EngineSeen = null,
        now_ns: ?i64 = null,
        oom: bool = false,
    };
    var probed: [hosts.hosts_max]ProbeResult = @splat(.{});
    var locked_alloc: calls.LockedAllocator = .{ .child = world.gpa };
    const ProbeCtx = struct {
        world: *const World,
        gpa: std.mem.Allocator,
        opts: client_mod.Options,
        hosts: []const *const hosts.Host,
        out: []ProbeResult,

        fn run(ctx: *const @This(), idx: usize) void {
            const h = ctx.hosts[idx];
            const uname = probeSsh(ctx.world, h) orelse return;
            ctx.out[idx].uname = uname;
            const eng = probeEngine(ctx.gpa, ctx.opts, h) catch {
                ctx.out[idx].oom = true;
                return;
            };
            ctx.out[idx].engine = eng;
            switch (eng) {
                .ok => ctx.out[idx].now_ns = sys.tryWallNs() catch null,
                .failed, .refused => {},
            }
        }
    };
    const pctx: ProbeCtx = .{
        .world = world,
        .gpa = if (target_len > 1) locked_alloc.allocator() else world.gpa,
        .opts = calls.optionsFor(world, true),
        .hosts = targets[0..target_len],
        .out = probed[0..target_len],
    };
    calls.fanOut(target_len, &pctx, ProbeCtx.run);

    const SeenUpdate = struct {
        name: []const u8,
        now_ns: i64,
        uname: ssh_sync.Uname,
    };
    var updates: [hosts.hosts_max]SeenUpdate = undefined;
    var update_len: usize = 0;
    var down: usize = 0;
    for (targets[0..target_len], probed[0..target_len]) |h, res| {
        if (res.oom) return error.OutOfMemory;
        const uname = res.uname orelse {
            down += 1;
            try w.print("{s}: unreachable. ssh {s} did not answer, or refused your key.\n", .{ h.name, h.ssh_target });
            continue;
        };
        try w.print("{s}: ssh answers ({f} {f}). ", .{ h.name, safeText(uname.os() orelse "unknown"), safeText(uname.arch() orelse "unknown") });
        switch (res.engine orelse EngineSeen{ .failed = error.EngineUnreachable }) {
            .ok => |e| {
                try w.print("Its engine answers: protocol {d}, {d} computer{s}.\n", .{ e.version, e.computers, if (e.computers == 1) "" else "s" });
                if (res.now_ns) |now| {
                    if (update_len < updates.len) {
                        updates[update_len] = .{ .name = h.name, .now_ns = now, .uname = uname };
                        update_len += 1;
                    }
                }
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
    if (update_len > 0) {
        var fresh = switch (try LockedRegistry.open(world, data, true)) {
            .ok => |lr| lr,
            .failed => |code| return code,
        };
        defer fresh.deinit();
        for (updates[0..update_len]) |*u| {
            try fresh.reg.seen(u.name, u.now_ns, u.uname.os(), u.uname.arch());
        }
        if (save(world, data, &fresh.reg)) |code| return code;
    }
    return if (down == 0) 0 else @backingInt(Exit.engine_unreachable);
}

/// Says `message` on standard error, and gives the exit code.
fn fail(world: *const World, message: []const u8, exit: Exit) u8 {
    return calls.failMsg(world, "ravine host", message, exit);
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

fn safeText(text: []const u8) SafeText {
    return .{ .text = text };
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
    try w.print("Install paths:\n  {s}\n  {s}\n  {s}\n", .{
        res.install_paths.lib_dir,
        res.install_paths.bin_link,
        res.install_paths.service_unit,
    });
    if (res.root_command) |cmd| {
        try w.print("Root command required before setup:\n  {s}\n", .{cmd});
    }
    switch (res.outcome) {
        .newer_installed => try w.writeAll("The server runs a newer Ravine than this machine: update Ravine on this Mac (servers are never downgraded).\n"),
        .unsupported_platform => try w.writeAll("This server platform or architecture is not supported (requires Linux x86_64).\n"),
        .ready, .installed, .older_installed, .root_needed, .unreachable_host => {},
    }
    return switch (res.outcome) {
        .ready, .installed, .older_installed => 0,
        .root_needed, .newer_installed, .unsupported_platform => @backingInt(Exit.refused),
        .unreachable_host => @backingInt(Exit.engine_unreachable),
    };
}

fn runInstall(
    world: *const World,
    ssh_target: []const u8,
    remote_data: ?[]const u8,
    bundle: []const u8,
    ssh_path: []const u8,
) error{OutOfMemory}!union(enum) {
    ok: server_setup.InstallResult,
    failed: u8,
} {
    var res = server_setup.installServer(world.gpa, .{
        .ssh_target = ssh_target,
        .remote_data_dir = remote_data,
        .version = build_info.version,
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
                world.err.print("ravine host: ravine-engine service failed to start. Check logs with:\n  {f}\n", .{safeText(journal)}) catch break :say;
                world.err.flush() catch break :say;
            }
            res.deinit(world.gpa);
            return .{ .failed = @backingInt(Exit.failed) };
        },
        .failed => {
            say: {
                if (res.detail) |d| {
                    world.err.print("ravine host: server install failed ({f}).\n", .{safeText(d)}) catch break :say;
                } else {
                    world.err.writeAll("ravine host: server install failed.\n") catch break :say;
                }
                world.err.flush() catch break :say;
            }
            res.deinit(world.gpa);
            return .{ .failed = @backingInt(Exit.failed) };
        },
    }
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

    switch (check_res.outcome) {
        .unreachable_host => return fail(world, "the server is unreachable over ssh.", .engine_unreachable),
        .unsupported_platform => return fail(world, "the server's platform or architecture is not supported (requires Linux x86_64).", .refused),
        .root_needed => {
            say: {
                if (check_res.root_command) |cmd| {
                    world.err.print("ravine host: root prerequisites are missing on the server; nothing was installed. Run:\n  {s}\n", .{cmd}) catch break :say;
                } else {
                    world.err.writeAll("ravine host: root prerequisites are missing on the server; nothing was installed.\n") catch break :say;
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
        .ready, .older_installed => {
            install_res = switch (try runInstall(world, ssh_target, remote_data, bundle, sync_world.client.ssh_path)) {
                .ok => |ir| ir,
                .failed => |code| return code,
            };
            installed_now = true;
        },
        .installed => {},
    }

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
        .remote_data_dir = remote_data,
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
        try world.out.print("Installed Ravine {s} on {s} ({s}, {s}, {s}) and registered server {s}.\n", .{
            build_info.version,
            ssh_target,
            check_res.install_paths.lib_dir,
            check_res.install_paths.bin_link,
            check_res.install_paths.service_unit,
            name,
        });
    } else {
        try world.out.print("Server {s} already runs Ravine {f}; registered as {s}.\n", .{
            ssh_target,
            safeText(check_res.installed_version orelse build_info.version),
            name,
        });
    }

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

    var install_res = switch (try runInstall(world, h.ssh_target, h.remote_data_dir, bundle, sync_world.client.ssh_path)) {
        .ok => |ir| ir,
        .failed => |code| return code,
    };
    defer install_res.deinit(world.gpa);

    var fresh = switch (try LockedRegistry.open(world, data, true)) {
        .ok => |lr| lr,
        .failed => |code| return code,
    };
    defer fresh.deinit();
    if (fresh.reg.find(name)) |fh| {
        if (install_res.remote_ravine_path) |p| {
            if (hosts.validRemoteData(p)) {
                fh.remote_ravine_path = try fresh.reg.arena.allocator().dupe(u8, p);
            }
        }
        if (save(world, data, &fresh.reg)) |code| return code;
    }

    try world.out.print("Updated server {s} in place to Ravine {s} without stopping running computers.\n", .{ name, build_info.version });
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
        error.WriteFailed => return fail(world, "uninstall could not remove files on the server.", .failed),
    };
    defer res.deinit(world.gpa);

    switch (res.outcome) {
        .unreachable_host => return fail(world, "the server is unreachable over ssh; nothing was uninstalled.", .engine_unreachable),
        .failed => return fail(world, "uninstall failed on the server.", .failed),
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
    };
    defer res.deinit(world.gpa);
    try writeUninstallReport(world.out, &res, remote_data);
    return 0;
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
        \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=\033[31mEvilOS\033[0m\nhome=/home/me\ndata_dir=/home/me/\033[31mdata\nkvm_state=ok\ncow_state=ok\ncow_detail=\033[31mBtrfs\nlinger_state=on\nravine_path=/home/me/\033[31mbin/ravine\nravine_version=ravine 0.0.0, protocol 9\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n'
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
