//! A managed computer's network: its boundary, Ravine's resolver, the hand-off socket gvproxy
//! passes connections through, and gvproxy itself under its guard (`open-limited-or-closed`,
//! `secrets-held-outside`).
//!
//! The boundary ends every encrypted connection with a certificate its own authority signs
//! (`ending-the-encrypted-connection-v2`), so the computer trusts that authority. Its public
//! certificate, and only it, is written to `{computer}/authority.pem` and served to the guest on
//! the Mac's vsock port `ca_port`, which libkrun connects to `{data}/h/<hex16>-ca`: each connection
//! gets the PEM text and the end of it, and is closed once the guest closes its end. What the
//! guest sends on it is dropped. The authority's key never leaves the boundary's memory, and its
//! seed stays in `authority.seed`.
//!
//! The boundary is told the computer's policy and its attached secrets as one configuration, a
//! number of its own each time either changes: the engine's policy epoch says which network
//! setting is in force, and the boundary's own count only grows, as it requires. Each value of a
//! secret is written into the configuration's text once, read into the configuration's own
//! memory, and the text wiped; the configuration wipes its values when it is freed.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const daemon = @import("helper_daemon");
const boundary = @import("boundary");
const adapters = @import("helper_adapters");
const serve = @import("serve.zig");

const c = std.c;
const sys = io.sys;
const lease = daemon.lease;
const gvproxy = daemon.gvproxy;
const relay = boundary.relay;
const config = boundary.config;

pub const Fd = sys.Fd;

comptime {
    // A rule the lease carries is one the boundary takes.
    const rules = boundary.rules;
    if (lease.rules_max > rules.rules_max or lease.rule_id_max > rules.id_max or lease.rule_method_max > rules.method_max or
        lease.rule_path_max > rules.path_max or lease.rule_reason_max > rules.reason_max or lease.rule_tool_kind_max > rules.tool_kind_max) @compileError("the lease's rules exceed the boundary's bounds");
    if (lease.rule_field_max > rules.field_max or lease.rule_field_values_max > rules.field_values_max or lease.services_max > config.services_max) @compileError("the lease's services and fields exceed the boundary's bounds");
}

/// Where a secret's placeholder is swapped for its value: the places the providers' own
/// programs put a key.
pub const secret_places = [_][]const u8{ "authorization:Bearer", "authorization:token", "header:x-api-key", "header:x-goog-api-key", "header:api-key", "basic-password", "query:key" };

/// The vsock port the guest reads the boundary's authority from, on the Mac.
pub const ca_port: u32 = 2203;
/// The vsock port the guest reads its attached secret placeholder env vars from (`B2`).
/// Serves only `ENV_VAR=ravine-secret-<16hex>\n` lines; never holds or transmits real secret values.
pub const env_port: u32 = 2204;
/// The vsock port the guest reaches the services of your Mac it is granted on
/// (`host-service-channel`): libkrun connects to `{data}/h/<hex16>-serv`, and each connection
/// names its service's port in its preamble (`boundary.service`).
pub const services_port: u32 = 2206;
/// The vsock port the guest reads the ports it is granted from: libkrun connects to
/// `{data}/h/<hex16>-list`, which writes them one per line and closes.
pub const services_list_port: u32 = 2207;
/// What the guest has to read the authority's PEM text or placeholder env lines.
pub const ca_send_timeout_ms = 2_000;
/// Maximum rendered placeholder env payload (`ENV_VAR=ravine-secret-<16hex>\n` * `secrets_max`).
pub const env_text_max = lease.secrets_max * 128;

/// The connections gvproxy's supervisor tracks at once.
pub const conns_cap = 256;
pub const Supervisor = gvproxy.Supervisor(conns_cap);

/// How long a narrowing waits for the connections it cut to leave before the helper ends the
/// computer's network instead.
pub const apply_timeout_ms: i64 = 5000;

/// One secret as the boundary is told it.
pub const Secret = struct {
    id: u64,
    name: []const u8,
    placeholder: []const u8,
    value: []const u8,
    hosts: []const []const u8,
};

/// One known subscription sign-in for a computer on a model provider host (`B5`).
pub const Subscription = config.Subscription;

pub const subscriptions_max = 16;

const OwnedSubscription = struct {
    host_buf: [lease.host_len_max]u8 = undefined,
    host_len: usize = 0,
    account_buf: [adapters.decoders_adapter.account_max]u8 = undefined,
    account_len: usize = 0,

    fn view(s: *const OwnedSubscription) Subscription {
        return .{ .host = s.host_buf[0..s.host_len], .account = s.account_buf[0..s.account_len] };
    }
};

/// How gvproxy runs: its program, its guard, and a stand-in's arguments in tests.
pub const Gvproxy = struct {
    program: [:0]const u8,
    /// The guard's program: `ravine-helper` itself, run with `guard_flag`.
    guard: [:0]const u8,
    guard_flag: ?[:0]const u8 = "--gvproxy-guard",
    /// Arguments in place of gvproxy's, for a program that stands in for it.
    argv: ?[*:null]const ?[*:0]const u8 = null,
    /// Computers sharing the Mac's budget.
    computers: u32 = 1,
};

pub const StartError = error{ OutOfMemory, BadPath, RecordFailed, BoundaryFailed, AuthorityFailed, ResolverFailed, HandoffFailed, ServicesFailed, LinkFailed, LifelineFailed, GvproxyFailed };

pub const Net = struct {
    gpa: std.mem.Allocator,
    computer_text: [16]u8,
    /// The file of the roots hosts are checked against; empty when `trustBy` brings them.
    roots: []const u8,
    record: boundary.record.Record = undefined,
    record_open: bool = false,
    /// Where each line of the boundary goes besides `boundary.log`: the computer's record.
    lines: ?boundary.record.LineHook = null,
    decoders: adapters.decoders_adapter.Adapter = undefined,
    shared: ?*relay.Shared = null,
    resolver: boundary.dns.Resolver = undefined,
    dns: boundary.dns.Server = undefined,
    dns_running: bool = false,
    handoff: relay.HandoffListener = undefined,
    handoff_running: bool = false,
    /// The channel to the services of your Mac the computer is granted, and the list of their
    /// ports, served in every network mode.
    services: relay.HandoffListener = undefined,
    services_running: bool = false,
    services_list: relay.HandoffListener = undefined,
    services_list_running: bool = false,
    /// The authority's public certificate as PEM text: what `authority.pem` holds and the `ca` socket
    /// serves.
    authority_pem: ?[]u8 = null,
    ca: CaServer = undefined,
    ca_running: bool = false,
    /// Where held requests, spent yeses and ended holds are told to the engine; none until the
    /// runner listens.
    hold_events: ?relay.Shared.HoldEvents = null,
    /// The boundary's own count of configurations: only grows.
    epoch: u64 = 0,
    /// The policy in force at the boundary: the helper's, or a newer one whose apply timed out
    /// and is not acknowledged. Secrets are attached and detached under it.
    in_force: lease.Policy = .{},
    /// The computer's end of the link, which libkrun takes; -1 once handed over.
    krun_link: Fd = -1,
    /// gvproxy's end of the link, kept for every start of gvproxy.
    gv_link: Fd = -1,
    /// The read end of the lifeline the next gvproxy's guard watches: the engine's, or one the
    /// helper made once the one before ended.
    lifeline_read: Fd = -1,
    /// The write end of a lifeline the helper made itself, until the engine takes it.
    lifeline_write: ?Fd = null,
    /// Lifelines the helper made, the first one included.
    lifelines_made: u32 = 0,
    supervisor: ?Supervisor = null,
    dns_text: [32:0]u8 = @splat(0),
    handoff_path: [io.socket.path_len_max + 1]u8 = @splat(0),
    /// gvproxy's log, whose lines the computer may cause; null when it could not be opened.
    gv_log: ?daemon.bounded_log.Piped = null,
    mutex: sys.Mutex = .{},
    /// Known subscription sign-ins for this computer, serialized into every boundary config (`B5`).
    subscriptions: [subscriptions_max]OwnedSubscription = @splat(.{}),
    subscription_count: usize = 0,
    /// Tests only: the next `test_faults` boundary applies fail with `test_fault`. A
    /// `TimedOut` puts the configuration in force first, as one whose cut connections did not
    /// leave in time does.
    test_faults: u32 = 0,
    test_fault: ApplyError = error.Failed,
    /// Tests only: faults the next boundary applies fail with, one each and in order, before
    /// `test_faults` are counted.
    test_fault_list: []const ApplyError = &.{},
    /// Tests only: older policies a planted `TimedOut` leaves lingering, as its cut connections
    /// do, until a test clears it. While it is above zero `lingering` counts it, so gvproxy
    /// stays down as after a real timeout.
    test_lingering: usize = 0,
    /// What the guest has to read the authority's PEM text and close the `ca` socket.
    ca_send_timeout_ms: u32 = ca_send_timeout_ms,

    /// Starts the boundary with `policy` and `secrets`, its files in `dir`, Ravine's resolver, the
    /// hand-off socket and those for the guest at `sockets`, and gvproxy when `gv` is given.
    /// `lifeline` is the engine's: without one, the helper makes its own and keeps its write end for
    /// `takeLifeline`.
    pub fn start(n: *Net, dir: []const u8, sockets: daemon.control.Sockets, policy: *const lease.Policy, secrets: []const Secret, gv: ?Gvproxy, lifeline: ?Fd, leased: *const lease.Policy, applied: *lease.Policy) StartError!void {
        var record_path: sys.PathBuf = undefined;
        const rp = sys.pathZ(&record_path, "{s}/boundary.log", .{dir}) catch return error.BadPath;
        n.record = boundary.record.Record.open(n.gpa, rp, &n.computer_text) catch return error.RecordFailed;
        n.record.on_line = n.lines;
        n.record_open = true;
        n.epoch += 1;
        n.in_force = policy.*;
        var seed: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        authoritySeed(dir, &seed) catch return error.BoundaryFailed;
        var sub_buf: [subscriptions_max]Subscription = undefined;
        const subs = n.subscriptionViews(&sub_buf);
        const cfg = configOf(n.gpa, &n.computer_text, n.roots, n.epoch, policy, secrets, subs) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig, error.BadPlace, error.BadAddress, error.BadRule => return error.BoundaryFailed,
        };
        n.shared = relay.Shared.init(n.gpa, cfg, &n.record, seed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TlsSetupFailed, error.BadSecrets, error.KeyFailed, error.TooLong, error.BadHost => return error.BoundaryFailed,
        };
        const shared = n.shared orelse return error.BoundaryFailed;
        // Your answers and the yeses spent live beside the disk: no checkpoint holds them and no
        // fork inherits them (`held-requests-and-asks`).
        var dir_z: sys.PathBuf = undefined;
        const dz = sys.pathZ(&dir_z, "{s}", .{dir}) catch return error.BadPath;
        // Told before the log is read, so nothing the log brings back goes untold.
        shared.hold_events = n.hold_events;
        shared.useHoldLog(dz) catch |err| switch (err) {
            error.Full, error.LogFailed => return error.BoundaryFailed,
        };
        try n.publishAuthority(sockets, shared.authority.cert);
        n.decoders = adapters.decoders_adapter.Adapter.init(n.gpa);
        shared.decoders = n.decoders.decoders();
        n.resolver = shared.resolver();
        n.dns = .{ .resolver = &n.resolver };
        n.dns.start() catch return error.ResolverFailed;
        n.dns_running = true;
        const hp = sockets.path(&n.handoff_path, .handoff) catch return error.BadPath;
        n.handoff.start(shared, hp, .{}) catch return error.HandoffFailed;
        n.handoff_running = true;
        var services_buf: [io.socket.path_len_max + 1]u8 = undefined;
        const sp = sockets.path(&services_buf, .services) catch return error.BadPath;
        boundary.service.listen(&n.services, shared, sp) catch return error.ServicesFailed;
        n.services_running = true;
        var list_buf: [io.socket.path_len_max + 1]u8 = undefined;
        const lp_list = sockets.path(&list_buf, .services_list) catch return error.BadPath;
        boundary.service.listenList(&n.services_list, shared, lp_list) catch return error.ServicesFailed;
        n.services_list_running = true;

        const g = gv orelse return;
        var link: [2]Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.DGRAM, 0, &link) != 0) return error.LinkFailed;
        for (link) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        n.krun_link = link[0];
        n.gv_link = link[1];
        if (lifeline) |fd| {
            n.lifeline_read = fd;
        } else {
            n.newLifeline() catch return error.LifelineFailed;
        }
        _ = std.fmt.bufPrint(&n.dns_text, "127.0.0.1:{d}", .{n.dns.port}) catch return error.BadPath;
        var log_path: sys.PathBuf = undefined;
        n.startLog(sys.pathZ(&log_path, "{s}/gvproxy.log", .{dir}) catch return error.BadPath);
        n.supervisor = Supervisor.init(.{
            .program = g.program.ptr,
            .handoff = hp.ptr,
            .link = n.gv_link,
            .guard = .{ .engine_line = n.lifeline_read, .program = g.guard.ptr, .flag = if (g.guard_flag) |f| f.ptr else null },
            .argv = g.argv,
            .dns_upstream = &n.dns_text,
            .log = if (n.gv_log) |*l| l.writeEnd() else null,
            .budget = gvproxy.Budget.forComputers(g.computers),
        });
        const sup = &(n.supervisor orelse return error.GvproxyFailed);
        _ = sup.start(applied, leased) catch return error.GvproxyFailed;
    }

    /// Gives a boundary started with no roots what it checks hosts against, once, and hands `ctx` over
    /// to it. With null, no host whose traffic is read is reached.
    pub fn trustBy(n: *Net, ctx: ?*boundary.tls.Ctx) void {
        const shared = n.shared orelse return if (ctx) |unused| boundary.tls.stls_ctx_free(unused);
        shared.host_side.give(ctx);
    }

    /// Opens gvproxy's log at `path`. One that cannot be opened keeps no computer from its network:
    /// what gvproxy says is then lost.
    fn startLog(n: *Net, path: [:0]const u8) void {
        // Set in its place first: its thread reads it there.
        n.gv_log = @as(daemon.bounded_log.Piped, undefined);
        const l = if (n.gv_log) |*l| l else return;
        l.start(path, daemon.bounded_log.size_max, "gvproxy's output") catch {
            n.gv_log = null;
        };
    }

    /// Serves the authority's public certificate `der` on its socket (no orphan file on disk).
    fn publishAuthority(n: *Net, sockets: daemon.control.Sockets, der: []const u8) StartError!void {
        const pem = try pemOf(n.gpa, der);
        n.authority_pem = pem;
        var sock_buf: [io.socket.path_len_max + 1]u8 = undefined;
        const sp = sockets.path(&sock_buf, .ca) catch return error.BadPath;
        n.ca = .{
            .pem = pem,
            .listener = daemon.control.Listener.open(sp) catch return error.AuthorityFailed,
            .send_timeout_ms = n.ca_send_timeout_ms,
        };
        n.ca.start() catch return error.AuthorityFailed;
        n.ca_running = true;
    }

    /// The computer's end of the link, for libkrun; null without gvproxy. libkrun owns it once
    /// the machine is built.
    pub fn takeKrunLink(n: *Net) ?Fd {
        if (n.krun_link < 0) return null;
        defer n.krun_link = -1;
        return n.krun_link;
    }

    /// A fresh lifeline: its read end for the next gvproxy's guard, in place of the one before,
    /// and its write end for the engine to take, in place of one it never took.
    fn newLifeline(n: *Net) error{PipeFailed}!void {
        var p: [2]Fd = undefined;
        if (c.pipe(&p) != 0) return error.PipeFailed;
        for (p) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        if (n.supervisor) |*sup| sup.setEngineLine(p[0]) catch |err| switch (err) {
            // Every gvproxy of a managed computer runs under its guard.
            error.NoGuard => {},
        };
        if (n.lifeline_read >= 0) sys.close(n.lifeline_read);
        n.lifeline_read = p[0];
        n.mutex.lock();
        defer n.mutex.unlock();
        if (n.lifeline_write) |old| sys.close(old);
        n.lifeline_write = p[1];
        n.lifelines_made += 1;
    }

    /// Whether the lifeline the next gvproxy would get has ended: its write end is closed, by
    /// the engine's cut (GvKill) or as an engine that stopped let it go. Nothing is ever written
    /// on it, so readable is ended.
    fn lifelineEnded(n: *Net) bool {
        if (n.lifeline_read < 0) return false;
        var fds = [_]io.socket.PollFd{.{ .fd = n.lifeline_read, .events = io.socket.poll_in, .revents = 0 }};
        const ready = io.socket.pollMany(&fds, 0) catch return false;
        return ready > 0 and fds[0].revents != 0;
    }

    /// A gvproxy about to start never starts on a lifeline that ended, which would end it at
    /// once and start it again without end: it gets a fresh one.
    fn freshenLifeline(n: *Net) error{PipeFailed}!void {
        if (n.lifelineEnded()) try n.newLifeline();
    }

    /// The write end of the lifeline the helper made, once: closing it ends gvproxy.
    pub fn takeLifeline(n: *Net) ?Fd {
        n.mutex.lock();
        defer n.mutex.unlock();
        defer n.lifeline_write = null;
        return n.lifeline_write;
    }

    pub const ApplyError = error{ OutOfMemory, Refused, TimedOut, Failed };

    /// Tells the boundary the policy and secrets in force, as a new configuration: every
    /// connection it no longer allows is cut, and every value it detached wiped, before it
    /// returns. `TimedOut`: connections cut did not leave in time.
    pub fn applyBoundary(n: *Net, policy: *const lease.Policy, secrets: []const Secret) ApplyError!void {
        const shared = n.shared orelse return error.Failed;
        var planted: ?ApplyError = null;
        if (builtin.is_test) {
            var fault: ?ApplyError = null;
            if (n.test_fault_list.len > 0) {
                fault = n.test_fault_list[0];
                n.test_fault_list = n.test_fault_list[1..];
            } else if (n.test_faults > 0) {
                n.test_faults -= 1;
                fault = n.test_fault;
            }
            if (fault) |f| switch (f) {
                error.TimedOut => {
                    planted = error.TimedOut;
                    n.test_lingering += 1;
                },
                error.OutOfMemory, error.Refused, error.Failed => return f,
            };
        }
        // Older policies whose connections have left since are let go first.
        n.sweep();
        n.epoch += 1;
        var sub_buf: [subscriptions_max]Subscription = undefined;
        const subs = n.subscriptionViews(&sub_buf);
        const cfg = configOf(n.gpa, &n.computer_text, n.roots, n.epoch, policy, secrets, subs) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig, error.BadPlace, error.BadAddress, error.BadRule => return error.Refused,
        };
        const wanted = policy.*;
        shared.policies.apply(cfg, apply_timeout_ms) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadSecrets => return error.Refused,
            error.NotNewer => return error.Failed,
            error.TimedOut => {
                // In force, though its cut connections have not all left.
                n.in_force = wanted;
                return error.TimedOut;
            },
        };
        n.in_force = wanted;
        if (planted) |e| return e;
    }

    /// gvproxy's change for a new policy: started again when it crosses `closed` and the rest.
    pub fn applyGvproxy(n: *Net, applied: *lease.Policy, p: *const lease.Policy) error{Failed}!void {
        const sup = if (n.supervisor) |*s| s else return;
        n.freshenLifeline() catch return error.Failed;
        _ = sup.applyPolicy(applied, p) catch return error.Failed;
    }

    /// Records a known subscription sign-in for `(host, account)` on this computer so limited-mode
    /// requests carrying rotating tokens of that account are allowed at the boundary (`B5`).
    pub fn addSubscription(n: *Net, host: []const u8, account: []const u8) error{ Invalid, Full }!void {
        if (host.len == 0 or host.len > lease.host_len_max or account.len == 0 or account.len > adapters.decoders_adapter.account_max) return error.Invalid;
        for (n.subscriptions[0..n.subscription_count]) |*existing| {
            const v = existing.view();
            if (std.ascii.eqlIgnoreCase(v.host, host) and std.mem.eql(u8, v.account, account)) return;
        }
        if (n.subscription_count >= subscriptions_max) return error.Full;
        var slot = &n.subscriptions[n.subscription_count];
        @memcpy(slot.host_buf[0..host.len], host);
        slot.host_len = host.len;
        @memcpy(slot.account_buf[0..account.len], account);
        slot.account_len = account.len;
        n.subscription_count += 1;
    }

    fn subscriptionViews(n: *const Net, buf: *[subscriptions_max]Subscription) []const Subscription {
        for (n.subscriptions[0..n.subscription_count], 0..) |*s, i| buf[i] = s.view();
        return buf[0..n.subscription_count];
    }

    /// Lets go of every older policy the boundary holds that no connection holds any more, and says
    /// in `boundary.log` what it left out: a guest that powers off ends this process with no other
    /// moment to say it.
    pub fn sweep(n: *Net) void {
        if (n.record_open) n.record.tellLeftOut(false);
        const shared = n.shared orelse return;
        shared.policies.sweep() catch |err| switch (err) {
            // Let go at the next sweep.
            error.OutOfMemory => {},
        };
    }

    /// Older policies the boundary still holds for connections that have not left: a narrowing
    /// whose apply timed out, until its cut connections are gone.
    pub fn lingering(n: *Net) usize {
        const planted: usize = if (builtin.is_test) n.test_lingering else 0;
        const shared = n.shared orelse return planted;
        return shared.policies.lingering.items.len + planted;
    }

    /// Whether gvproxy runs under the helper and ended: reaped, and with it what it confirmed and
    /// every connection it held.
    pub fn gvproxyEnded(n: *Net) bool {
        const sup = if (n.supervisor) |*s| s else return false;
        _ = sup.poll() catch return false;
        return sup.pid == null;
    }

    /// Starts gvproxy again with the newer of `applied` and `leased` (GvLease), on a fresh
    /// lifeline when the one before ended. A start that fails is tried again at the next tick.
    pub fn startGvproxy(n: *Net, applied: *lease.Policy, leased: *const lease.Policy) void {
        const sup = if (n.supervisor) |*s| s else return;
        if (sup.pid != null) return;
        n.freshenLifeline() catch return;
        _ = sup.start(applied, leased) catch return;
    }

    /// Ends gvproxy, and with it the computer's network.
    pub fn killGvproxy(n: *Net) void {
        const sup = if (n.supervisor) |*s| s else return;
        _ = sup.killNow() catch |err| switch (err) {
            // The child is already gone, or cannot be signalled: nothing more to end here.
            error.WaitFailed, error.KillFailed => {},
        };
    }

    /// Whether gvproxy runs now.
    pub fn gvproxyRunning(n: *Net) bool {
        const sup = if (n.supervisor) |*s| s else return false;
        return sup.pid != null;
    }

    /// Takes your answer to an ask line: written durably before it returns, then applied.
    pub fn answer(n: *Net, a: *const daemon.control.Answer) error{ Refused, Failed }!void {
        const shared = n.shared orelse return error.Refused;
        const key = a.key() orelse return error.Refused;
        const given: boundary.hold.Given = .{ .key = key, .gen = a.line, .version = a.rule_version, .answer = switch (a.answer) {
            .allow_once => .once,
            .allow_and_add => .add,
            .deny => .deny,
            .always_deny => .always,
        } };
        _ = shared.holds.answer(given) catch |err| switch (err) {
            error.Full, error.LogFailed => return error.Failed,
        };
    }

    /// Tells the engine again of every request held now: it reconnected, and its asks are
    /// raised again from them.
    pub fn askAgain(n: *Net) void {
        const shared = n.shared orelse return;
        shared.holds.reraise();
    }

    /// Calls `each` for every request held now, then `after` (`hold.Table.eachParked`).
    pub fn eachHeld(n: *Net, ctx: anytype, comptime each: fn (@TypeOf(ctx), fp: *const boundary.hold.Fingerprint, version: u64, copies: u16) void, comptime after: fn (@TypeOf(ctx)) void) void {
        const shared = n.shared orelse return;
        shared.holds.eachParked(ctx, each, after);
    }

    /// Ends every held request: the computer is paused or stopping. Their lines stay open.
    pub fn endHolds(n: *Net) void {
        const shared = n.shared orelse return;
        shared.holds.endAll();
    }

    /// Stops gvproxy, the hand-off socket, the resolver and the boundary, and frees them.
    pub fn stop(n: *Net) void {
        n.endHolds();
        if (n.ca_running) n.ca.stop();
        n.ca_running = false;
        if (n.authority_pem) |p| n.gpa.free(p);
        n.authority_pem = null;
        n.killGvproxy();
        n.supervisor = null;
        if (n.gv_log) |*l| l.stop();
        n.gv_log = null;
        if (n.handoff_running) n.handoff.stop();
        n.handoff_running = false;
        if (n.services_running) n.services.stop();
        n.services_running = false;
        if (n.services_list_running) n.services_list.stop();
        n.services_list_running = false;
        if (n.dns_running) n.dns.stop();
        n.dns_running = false;
        if (n.shared) |s| freeShared(n.gpa, s);
        n.shared = null;
        if (n.record_open) {
            n.record.tellLeftOut(true);
            sys.close(n.record.fd);
        }
        n.record_open = false;
        for ([_]*Fd{ &n.krun_link, &n.gv_link, &n.lifeline_read }) |fd| {
            if (fd.* >= 0) sys.close(fd.*);
            fd.* = -1;
        }
        if (n.lifeline_write) |fd| sys.close(fd);
        n.lifeline_write = null;
    }
};

/// Serves the authority's PEM text on `{data}/h/<hex16>-ca`: each connection gets the whole text and
/// the end of it, and is closed once the guest closes its end. What the guest sends is dropped
/// unread, so nothing it sends reaches the helper this way.
pub const CaServer = struct {
    pem: []const u8,
    listener: daemon.control.Listener,
    send_timeout_ms: u32 = ca_send_timeout_ms,
    worker: serve.UnixSocketWorker = undefined,
    /// Connections given the whole text.
    served: std.atomic.Value(u64) = .init(0),

    pub fn start(s: *CaServer) serve.StartError!void {
        s.worker = .{ .listener = s.listener };
        try s.worker.start(s, onConn);
    }

    pub fn stop(s: *CaServer) void {
        s.worker.stop();
    }

    fn onConn(ctx: *anyopaque, fd: Fd, wake: *sys.Wake, stopping: *const std.atomic.Value(bool)) void {
        const s: *CaServer = @ptrCast(@alignCast(ctx));
        if (serve.sendAndWaitClose(fd, s.pem, s.send_timeout_ms, wake, stopping)) {
            _ = s.served.fetchAdd(1, .acq_rel);
        }
    }
};

/// Serves the computer's attached placeholder environment variables (`ENV_VAR=ravine-secret-<16hex>\n`)
/// on `{data}/h/<hex16>-env`, connected by libkrun to vsock port `env_port` (`B2`). No real value of
/// a secret is ever placed in its buffer.
pub const EnvServer = struct {
    listener: daemon.control.Listener,
    send_timeout_ms: u32 = ca_send_timeout_ms,
    mutex: sys.Mutex = .{},
    buf: [env_text_max]u8 = @splat(0),
    len: usize = 0,
    worker: serve.UnixSocketWorker = undefined,

    pub fn start(s: *EnvServer) serve.StartError!void {
        s.worker = .{ .listener = s.listener };
        try s.worker.start(s, onConn);
    }

    pub fn stop(s: *EnvServer) void {
        s.worker.stop();
    }

    pub fn set(s: *EnvServer, text: []const u8) void {
        s.mutex.lock();
        defer s.mutex.unlock();
        const n = @min(text.len, s.buf.len);
        @memcpy(s.buf[0..n], text[0..n]);
        s.len = n;
    }

    fn onConn(ctx: *anyopaque, fd: Fd, wake: *sys.Wake, stopping: *const std.atomic.Value(bool)) void {
        const s: *EnvServer = @ptrCast(@alignCast(ctx));
        var copy: [env_text_max]u8 = undefined;
        const copy_len = blk: {
            s.mutex.lock();
            defer s.mutex.unlock();
            @memcpy(copy[0..s.len], s.buf[0..s.len]);
            break :blk s.len;
        };
        // Whether all of it arrived is not kept: nothing here could send it again.
        _ = serve.sendAndWaitClose(fd, copy[0..copy_len], s.send_timeout_ms, wake, stopping);
    }
};

/// `der`, a certificate, as PEM text: its base64 in lines of 64 characters between the
/// certificate's two markers.
pub fn pemOf(gpa: std.mem.Allocator, der: []const u8) error{OutOfMemory}![]u8 {
    const begin = "-----BEGIN CERTIFICATE-----\n";
    const end = "-----END CERTIFICATE-----\n";
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(der.len);
    const lines = (b64_len + 63) / 64;
    const out = try gpa.alloc(u8, begin.len + b64_len + lines + end.len);
    @memcpy(out[0..begin.len], begin);
    var at: usize = begin.len;
    var line: [64]u8 = undefined;
    var i: usize = 0;
    // 48 bytes of DER are 64 characters of base64: one line each.
    while (i < der.len) : (i += 48) {
        const text = enc.encode(&line, der[i..@min(i + 48, der.len)]);
        @memcpy(out[at..][0..text.len], text);
        at += text.len;
        out[at] = '\n';
        at += 1;
    }
    @memcpy(out[at..][0..end.len], end);
    return out;
}

/// Frees what `relay.Shared.init` made, once no connection is served: the policies, the
/// authority, every certificate made for a host, and the TLS contexts of both sides.
fn freeShared(gpa: std.mem.Allocator, s: *relay.Shared) void {
    s.policies.deinit();
    s.authority.deinit(gpa);
    s.deinitLeaves();
    s.deinitHolds();
    std.crypto.secureZero(u8, std.mem.asBytes(&s.leaf_key));
    boundary.tls.stls_ctx_free(s.server_ctx);
    s.host_side.deinit();
    gpa.destroy(s);
}

/// The seed of the authority the boundary signs its certificates with: the computer's own, kept
/// in its folder, so the computer trusts the same authority on every start.
fn authoritySeed(dir: []const u8, out: *[32]u8) error{ BadPath, ReadFailed, WriteFailed, EntropyFailed }!void {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/authority.seed", .{dir}) catch return error.BadPath;
    if (sys.open(path, .read)) |fd| {
        defer sys.close(fd);
        const n = sys.readFull(fd, out) catch return error.ReadFailed;
        if (n == out.len) return;
    } else |err| switch (err) {
        error.NotFound => {},
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.ReadFailed,
    }
    sys.randomBytes(out) catch return error.EntropyFailed;
    var dir_buf: sys.PathBuf = undefined;
    const d = sys.pathZ(&dir_buf, "{s}", .{dir}) catch return error.BadPath;
    sys.writeFileAtomic(d, "authority.seed", out) catch return error.WriteFailed;
}

/// Writes JSON text into `buf`, or only counts it when `buf` is null.
const Out = struct {
    buf: ?[]u8,
    n: usize = 0,

    fn put(o: *Out, bytes: []const u8) void {
        if (o.buf) |b| @memcpy(b[o.n..][0..bytes.len], bytes);
        o.n += bytes.len;
    }

    fn str(o: *Out, s: []const u8) void {
        o.put("\"");
        const hex = "0123456789abcdef";
        for (s) |ch| switch (ch) {
            '"' => o.put("\\\""),
            '\\' => o.put("\\\\"),
            0...0x1f, 0x7f => o.put(&.{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0xf] }),
            else => o.put(&.{ch}),
        };
        o.put("\"");
    }

    fn strs(o: *Out, list: []const []const u8) void {
        o.put("[");
        for (list, 0..) |s, i| {
            if (i > 0) o.put(",");
            o.str(s);
        }
        o.put("]");
    }

    fn hosts(o: *Out, h: *const lease.Hosts) void {
        o.put("[");
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (i > 0) o.put(",");
            o.str(h.get(i));
        }
        o.put("]");
    }

    fn number(o: *Out, v: u64) void {
        var b: [20]u8 = undefined;
        const t = std.fmt.bufPrint(&b, "{d}", .{v}) catch |err| switch (err) {
            // A u64 has at most 20 digits.
            error.NoSpaceLeft => return,
        };
        o.put(t);
    }

    fn kvStr(o: *Out, prefix_and_key: []const u8, val: []const u8) void {
        o.put(prefix_and_key);
        o.str(val);
    }

    fn kvNum(o: *Out, prefix_and_key: []const u8, val: u64) void {
        o.put(prefix_and_key);
        o.number(val);
    }
};

fn writeConfig(o: *Out, computer: []const u8, roots: []const u8, epoch: u64, policy: *const lease.Policy, secrets: []const Secret, subscriptions: []const Subscription) void {
    o.kvStr("{\"computer\":", computer);
    o.kvNum(",\"epoch\":", epoch);
    o.kvStr(",\"mode\":", @tagName(policy.mode));
    o.put(",\"allow\":");
    switch (policy.mode) {
        .limited => o.hosts(&policy.hosts),
        .closed, .open => o.put("[]"),
    }
    // Only the hosts the policy marks read are read; no provider host is read by default
    // (`ending-the-encrypted-connection-v3`). A closed computer reads nothing.
    o.put(",\"read\":");
    switch (policy.mode) {
        .limited, .open => o.hosts(&policy.read_hosts),
        .closed => o.put("[]"),
    }
    // The version the rules are issued at: the engine's policy epoch, not the boundary's own
    // count (`allow-hold-or-deny`).
    o.kvNum(",\"rule_version\":", policy.epoch);
    o.put(if (policy.ask_unlisted) ",\"ask_unlisted\":true,\"rules\":[" else ",\"ask_unlisted\":false,\"rules\":[");
    for (policy.rules.slice(), 0..) |*r, i| {
        if (i > 0) o.put(",");
        o.kvStr("{\"id\":", r.id());
        o.kvStr(",\"action\":", @tagName(r.action));
        o.kvStr(",\"host\":", r.host());
        if (r.method().len > 0) o.kvStr(",\"method\":", r.method());
        if (r.path().len > 0) o.kvStr(",\"path_prefix\":", r.path());
        o.kvStr(",\"reason\":", r.reason());
        switch (r.tool) {
            .none => {},
            .any, .equals, .versioned_prefix => {
                o.kvStr(",\"tool\":", @tagName(r.tool));
                o.kvStr(",\"tool_kind\":", r.toolKind());
            },
        }
        if (r.service != 0) o.kvNum(",\"service\":", r.service);
        if (r.field_op) |op| {
            o.kvStr(",\"field\":{\"key\":", r.fieldKey());
            o.kvStr(",\"op\":", @tagName(op));
            o.put(",\"values\":[");
            for (0..r.field_values_len) |v| {
                if (v > 0) o.put(",");
                o.str(r.fieldValue(v));
            }
            o.put("]}");
        }
        o.put("}");
    }
    // The services granted, in every mode: a service's channel is not the network.
    o.put("],\"services\":[");
    for (policy.services.slice(), 0..) |*sv, i| {
        if (i > 0) o.put(",");
        o.kvNum("{\"port\":", sv.port);
        o.kvStr(",\"name\":", sv.name());
        o.kvNum(",\"grant\":", sv.grant);
        o.put("}");
    }
    o.kvStr("],\"roots\":", roots);
    o.put(",\"subscriptions\":[");
    for (subscriptions, 0..) |sub, i| {
        if (i > 0) o.put(",");
        o.kvStr("{\"host\":", sub.host);
        o.kvStr(",\"account\":", sub.account);
        o.put("}");
    }
    o.put("],\"secrets\":[");
    for (secrets, 0..) |s, i| {
        if (i > 0) o.put(",");
        o.kvStr("{\"name\":", s.name);
        o.kvStr(",\"computer\":", computer);
        o.kvStr(",\"placeholder\":", s.placeholder);
        o.kvStr(",\"value\":", s.value);
        o.put(",\"hosts\":");
        o.strs(s.hosts);
        o.put(",\"places\":");
        o.strs(&secret_places);
        o.put("}");
    }
    o.put("]}");
}

/// The boundary's configuration for `policy`, `secrets`, and `subscriptions`. The text that held
/// the values is wiped before it is freed.
pub fn configOf(gpa: std.mem.Allocator, computer: []const u8, roots: []const u8, epoch: u64, policy: *const lease.Policy, secrets: []const Secret, subscriptions: []const Subscription) config.Error!config.Config {
    var count: Out = .{ .buf = null };
    writeConfig(&count, computer, roots, epoch, policy, secrets, subscriptions);
    const text = try gpa.alloc(u8, count.n);
    defer {
        std.crypto.secureZero(u8, text);
        gpa.free(text);
    }
    var o: Out = .{ .buf = text };
    writeConfig(&o, computer, roots, epoch, policy, secrets, subscriptions);
    return config.parse(gpa, text);
}

const testing = std.testing;

test "a configuration holds the policy, its read hosts, subscriptions and each secret's places, and parses back" {
    var p: lease.Policy = .{ .epoch = 3, .mode = .limited };
    try p.hosts.add("github.com");
    try p.hosts.add("api.anthropic.com");
    try p.read_hosts.add("github.com");
    const hosts = [_][]const u8{"api.anthropic.com"};
    const secrets = [_]Secret{.{ .id = 5, .name = "an \"anthropic\" key", .placeholder = "ravine-secret-0000000000000005", .value = "sk-ant-\\real\x01", .hosts = &hosts }};
    const subs = [_]Subscription{
        .{ .host = "chatgpt.com", .account = "acct-openai-1" },
        .{ .host = "api.anthropic.com", .account = "org-ant-42" },
    };
    var cfg = try configOf(testing.allocator, "00000000000000aa", "/etc/ssl/cert.pem", 9, &p, &secrets, &subs);
    defer cfg.deinit();
    try testing.expectEqual(@as(u64, 9), cfg.epoch);
    try testing.expectEqual(config.NetworkMode.limited, cfg.mode);
    try testing.expectEqual(@as(usize, 2), cfg.allow.len);
    try testing.expectEqualStrings("github.com", cfg.allow[0]);
    // No provider host is named apart from the policy's own lists.
    try testing.expectEqual(@as(usize, 0), cfg.model_hosts.len);
    try testing.expectEqual(@as(usize, 1), cfg.read.len);
    try testing.expectEqualStrings("/etc/ssl/cert.pem", cfg.roots);
    try testing.expectEqual(@as(usize, 2), cfg.subscriptions.len);
    try testing.expectEqualStrings("chatgpt.com", cfg.subscriptions[0].host);
    try testing.expectEqualStrings("acct-openai-1", cfg.subscriptions[0].account);
    try testing.expectEqualStrings("api.anthropic.com", cfg.subscriptions[1].host);
    try testing.expectEqualStrings("org-ant-42", cfg.subscriptions[1].account);
    try testing.expectEqual(@as(usize, 1), cfg.secrets.len);
    try testing.expectEqualStrings("an \"anthropic\" key", cfg.secrets[0].name);
    try testing.expectEqualStrings("sk-ant-\\real\x01", cfg.secrets[0].value);
    try testing.expectEqualStrings("00000000000000aa", cfg.secrets[0].computer);
    try testing.expectEqual(secret_places.len, cfg.secrets[0].places.len);
    try testing.expectEqualStrings("Bearer", cfg.secrets[0].places[0].authorization);
    try testing.expectEqualStrings("token", cfg.secrets[0].places[1].authorization);
    // The secret's host is not read: attaching a secret never turns reading on.
    try testing.expect(cfg.isRead("github.com"));
    try testing.expect(!cfg.isRead("api.anthropic.com"));
    // Open names no allowed hosts, and reads only its read hosts.
    var open: lease.Policy = .{ .epoch = 4, .mode = .open };
    try open.read_hosts.add("api.openai.com");
    var cfg2 = try configOf(testing.allocator, "00000000000000aa", "/r", 10, &open, &.{}, &.{});
    defer cfg2.deinit();
    try testing.expectEqual(config.NetworkMode.open, cfg2.mode);
    try testing.expectEqual(@as(usize, 0), cfg2.allow.len);
    try testing.expectEqual(@as(usize, 0), cfg2.subscriptions.len);
    try testing.expect(cfg2.isRead("api.openai.com") and !cfg2.isRead("api.anthropic.com"));
    // Closed reads nothing.
    var closed = open;
    closed.mode = .closed;
    var cfg3 = try configOf(testing.allocator, "00000000000000aa", "/r", 11, &closed, &.{}, &.{});
    defer cfg3.deinit();
    try testing.expectEqual(@as(usize, 0), cfg3.read.len);
}

test "the range gvproxy hands over is the one Ravine's resolver gives placeholders from" {
    const p = boundary.placeholders;
    try testing.expectEqualStrings(p.cidr, gvproxy.placeholders);
    const slash = std.mem.findScalar(u8, p.cidr, '/').?;
    var parts = std.mem.splitScalar(u8, p.cidr[0..slash], '.');
    var base: u32 = 0;
    while (parts.next()) |part| base = base << 8 | try std.fmt.parseInt(u8, part, 10);
    try testing.expectEqual(p.base, base);
    const bits = try std.fmt.parseInt(u6, p.cidr[slash + 1 ..], 10);
    try testing.expectEqual(@as(u64, p.size), @as(u64, 1) << (32 - bits));
}

test "the resolver has a place for both lookups of every query the network stack lets wait" {
    // For each A or AAAA query the network stack asks for both kinds of address.
    try testing.expect(boundary.dns.Server.udp_max >= 2 * gvproxy.Budget.forComputers(1).max_dns_lookups);
}

test "a policy's rules and its asking on unlisted hosts reach the boundary, at the engine's rule version" {
    var p: lease.Policy = .{ .epoch = 7, .mode = .limited, .ask_unlisted = true };
    try p.hosts.add("api.example.com");
    try p.rules.add(try lease.Rule.init(.hold, "charges", "api.example.com", "POST", "/v1/charges", "money moves"));
    try p.rules.add(try lease.Rule.init(.deny, "no-ads", "ads.example", "", "", ""));
    var cfg = try configOf(testing.allocator, "00000000000000aa", "/etc/ssl/cert.pem", 21, &p, &.{}, &.{});
    defer cfg.deinit();
    // The boundary's own count names the configuration; the engine's epoch names the rules.
    try testing.expectEqual(@as(u64, 21), cfg.epoch);
    try testing.expectEqual(@as(u64, 7), cfg.rule_version);
    try testing.expect(cfg.ask_unlisted);
    try testing.expectEqual(@as(usize, 2), cfg.rules.len);
    try testing.expectEqualStrings("/v1/charges", cfg.rules[0].path_prefix orelse "");
    try testing.expectEqualStrings("POST", cfg.rules[0].method orelse "");
    try testing.expect(cfg.rules[1].method == null and cfg.rules[1].path_prefix == null);
    try testing.expectEqual(boundary.rules.Action.deny, cfg.rules[1].action);
}

test "a policy's services and service rules reach the boundary in every mode, a closed one included, and decide its calls there" {
    for ([_]lease.Mode{ .open, .limited, .closed }) |mode| {
        var p: lease.Policy = .{ .epoch = 9, .mode = mode };
        try p.services.add(try lease.Service.init(11434, 5, "ollama"));
        try p.rules.add(try (try lease.Rule.initService(.allow, "chat", 11434, "POST", "/api/chat", "")).withField(.prefix, "model", &.{ "llama3:", "qwen2.5:" }));
        try p.rules.add(try (try lease.Rule.initService(.deny, "cloud", 11434, "", "", "no model in the cloud")).withField(.suffix, "model", &.{"-cloud"}));
        try p.rules.add(try lease.Rule.init(.allow, "net", "api.example.com", "", "", ""));
        var cfg = try configOf(testing.allocator, "00000000000000aa", "r", 3, &p, &.{}, &.{});
        defer cfg.deinit();
        try testing.expectEqual(@as(usize, 1), cfg.services.len);
        try testing.expectEqual(@as(u16, 11434), cfg.services[0].port);
        try testing.expectEqual(@as(u64, 5), cfg.services[0].grant);
        try testing.expectEqualStrings("ollama", cfg.services[0].name);
        try testing.expectEqual(@as(usize, 3), cfg.rules.len);
        const chat = cfg.rules[0];
        try testing.expect(chat.isService() and chat.host.len == 0 and chat.valid());
        try testing.expectEqual(@as(u16, 11434), chat.service);
        try testing.expectEqual(boundary.rules.FieldOp.prefix, chat.field.?.op);
        try testing.expectEqualStrings("model", chat.field.?.key);
        try testing.expectEqual(@as(usize, 2), chat.field.?.values.len);
        try testing.expectEqualStrings("qwen2.5:", chat.field.?.values[1]);
        try testing.expectEqualStrings("no model in the cloud", cfg.rules[1].reason);
        const Facts = boundary.rules.ServiceFacts;
        const local: Facts = .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "llama3:8b" } }} };
        const cloud: Facts = .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "llama3:8b-cloud" } }} };
        try testing.expectEqual(boundary.rules.Action.allow, boundary.rules.decideService(cfg.rules, 11434, local).action);
        try testing.expectEqualStrings("cloud", cfg.rules[boundary.rules.decideService(cfg.rules, 11434, cloud).rule.?].id);
        // The network's rule takes no part in a call, nor a service rule in the network.
        try testing.expectEqual(boundary.rules.Action.deny, boundary.rules.decideService(cfg.rules, 11434, .{ .method = "GET", .path = "/" }).action);
    }
    // No grant: no service.
    var none: lease.Policy = .{ .epoch = 1, .mode = .open };
    var cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &none, &.{}, &.{});
    defer cfg.deinit();
    try testing.expectEqual(@as(usize, 0), cfg.services.len);
}

test "the authority's seed is made once and read back on every later start" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    try authoritySeed(dir.path(), &a);
    try authoritySeed(dir.path(), &b);
    try testing.expectEqualSlices(u8, &a, &b);
    var buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&buf, "{s}/authority.seed", .{dir.path()});
    const info = try sys.stat(p);
    try testing.expect(!info.sharedWithOthers());
    try sys.unlink(p);
}

test "B3: Net.start does not leak secret config when authoritySeed fails" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var seed_dir_buf: sys.PathBuf = undefined;
    const seed_dir = try sys.pathZ(&seed_dir_buf, "{s}/authority.seed", .{dir.path()});
    try sys.mkdirPrivate(seed_dir);
    defer sys.rmdir(seed_dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    var p: lease.Policy = .{ .epoch = 1, .mode = .limited };
    try p.hosts.add("api.anthropic.com");
    const hosts = [_][]const u8{"api.anthropic.com"};
    const secrets = [_]Secret{.{ .id = 1, .name = "k", .placeholder = "ravine-secret-0000000000000001", .value = "sk-ant-secret", .hosts = &hosts }};
    var applied = p;
    var net: Net = .{ .gpa = testing.allocator, .computer_text = "0000000000000001".*, .roots = "/etc/ssl/cert.pem" };
    defer net.stop();
    try testing.expectError(error.BoundaryFailed, net.start(dir.path(), .{ .data_dir = dir.path(), .computer = 1 }, &p, &secrets, null, null, &p, &applied));
}

test "a certificate as PEM: its base64 in lines of 64 between the two markers" {
    var der: [100]u8 = undefined;
    for (&der, 0..) |*b, i| b.* = @intCast(i);
    const pem = try pemOf(testing.allocator, &der);
    defer testing.allocator.free(pem);
    var want_b64: [200]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&want_b64, &der);
    var want: [400]u8 = undefined;
    const w = try std.fmt.bufPrint(&want, "-----BEGIN CERTIFICATE-----\n{s}\n{s}\n{s}\n-----END CERTIFICATE-----\n", .{ b64[0..64], b64[64..128], b64[128..] });
    try testing.expectEqualStrings(w, pem);
    const empty = try pemOf(testing.allocator, "");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n", empty);
}

test "an allowed, read provider host is held to the model-host rules, and another read host is not" {
    var adapter = adapters.decoders_adapter.Adapter.init(testing.allocator);
    var p: lease.Policy = .{ .epoch = 1, .mode = .limited };
    for ([_][]const u8{ "api.anthropic.com", "api.openai.com", "api.typeform.com" }) |host| {
        try p.hosts.add(host);
        try p.read_hosts.add(host);
    }
    const Case = struct { host: []const u8, request: []const u8, why: ?[]const u8 };
    const cases = [_]Case{
        // A file upload with a key that is not this computer's: the provider would keep it under
        // another account, so a limited computer never sends it.
        .{ .host = "api.anthropic.com", .request = "POST /v1/files HTTP/1.1\r\nHost: api.anthropic.com\r\n" ++
            "x-api-key: sk-ant-api03-ATTACKER\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello", .why = "foreign-credential" },
        .{ .host = "api.anthropic.com", .request = "GET /v1/models HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: sk-ant-api03-ATTACKER\r\n\r\n", .why = "foreign-credential" },
        // A body no decoder reads, which could turn on anything.
        .{ .host = "api.anthropic.com", .request = "POST /v1/messages/batches HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: 15\r\n\r\n{\"requests\":[]}", .why = "model-call-not-read" },
        .{ .host = "api.anthropic.com", .request = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: 88\r\n\r\n" ++
            "{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}],\"messages\":[]}", .why = "tool-the-provider-runs" },
        // The same request compressed: the boundary reads it as it unpacks it, and refuses it the
        // same. One in a coding the boundary does not unpack is not read, and not sent.
        .{ .host = "api.anthropic.com", .request = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 92\r\n\r\n" ++
            "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\xab\x56\xca\xcd\x4f\x49\xcd\x51\xb2\x52\xca\x55\xd2\x51\x2a\xc9\xcf\xcf\x29\x56\xb2\x8a\xae\x56\x2a\xa9\x2c\x48\x05\x0a\x96\xa7\x26\xc5\x17\xa7\x26\x16\x25\x67\xc4\x1b\x19\x18\x99\x1a\x18\x1b\x98\x02\x95\xe5\x25\xe6\xa2\x4a\x2a\xd5\xc6\xea\x28\xe5\xa6\x16\x17\x27\xa6\xa7\x82\xf4\xc7\xd6\x02\x00\x47\xd3\x99\x61\x58\x00\x00\x00", .why = "tool-the-provider-runs" },
        .{ .host = "api.anthropic.com", .request = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Encoding: gzip, br\r\nContent-Length: 92\r\n\r\n" ++
            "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\xab\x56\xca\xcd\x4f\x49\xcd\x51\xb2\x52\xca\x55\xd2\x51\x2a\xc9\xcf\xcf\x29\x56\xb2\x8a\xae\x56\x2a\xa9\x2c\x48\x05\x0a\x96\xa7\x26\xc5\x17\xa7\x26\x16\x25\x67\xc4\x1b\x19\x18\x99\x1a\x18\x1b\x98\x02\x95\xe5\x25\xe6\xa2\x4a\x2a\xd5\xc6\xea\x28\xe5\xa6\x16\x17\x27\xa6\xa7\x82\xf4\xc7\xd6\x02\x00\x47\xd3\x99\x61\x58\x00\x00\x00", .why = "model-call-not-read" },
        // A picture by address, which Anthropic would fetch from a host the computer does not reach.
        .{ .host = "api.anthropic.com", .request = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: 134\r\n\r\n" ++
            "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"https://unlisted.example/x.png\"}}]}]}", .why = "tool-the-provider-runs" },
        .{ .host = "api.openai.com", .request = "GET /v1/realtime HTTP/1.1\r\nHost: api.openai.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", .why = "websocket-not-read-before-sending" },
        // A form's answer with the program's own token, on a host no decoder reads calls to, and
        // a path a model call would take there: neither is a model call.
        .{ .host = "api.typeform.com", .request = "POST /forms/abc/responses HTTP/1.1\r\nHost: api.typeform.com\r\n" ++
            "authorization: Bearer tfp_program_token\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\na=b", .why = null },
        .{ .host = "api.typeform.com", .request = "POST /v1/messages HTTP/1.1\r\nHost: api.typeform.com\r\nauthorization: Bearer tfp_program_token\r\nContent-Length: 3\r\n\r\na=b", .why = null },
    };
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    var rb: [8192]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("case on {s}, refused as {?s}\n", .{ case.host, case.why });
        const cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &p, &.{}, &.{});
        // No provider host is named in the configuration: the decoders name them.
        try testing.expectEqual(@as(usize, 0), cfg.model_hosts.len);
        const got = try relay.testing_probe.once(cfg, adapter.decoders(), case.host, case.request, &hb, &pb, &rb);
        if (case.why) |why| {
            try testing.expectEqual(@as(usize, 0), got.host.len);
            try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
            var want_buf: [80]u8 = undefined;
            const want = try std.fmt.bufPrint(&want_buf, "\"why\":\"{s}\"", .{why});
            try testing.expect(std.mem.find(u8, got.record, want) != null);
        } else {
            try testing.expect(std.mem.endsWith(u8, got.host, "a=b"));
            try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
            try testing.expect(std.mem.find(u8, got.record, "request-refused") == null);
        }
    }
}

test "tool rules a lease carries decide a limited computer's model calls: Anthropic's web search goes on, its web fetch is held naming the rule and the tool, and a WebSocket stays refused" {
    var adapter = adapters.decoders_adapter.Adapter.init(testing.allocator);
    var p: lease.Policy = .{ .epoch = 1, .mode = .limited };
    try p.hosts.add("api.anthropic.com");
    try p.read_hosts.add("api.anthropic.com");
    try p.rules.add(try (try lease.Rule.init(.allow, "allow-anthropic-web-search", "api.anthropic.com", "", "", "")).withTool(.versioned_prefix, "web_search_"));
    try p.rules.add(try (try lease.Rule.init(.hold, "hold-anthropic-web-fetch", "api.anthropic.com", "", "", "Let Anthropic fetch web pages for this call?")).withTool(.versioned_prefix, "web_fetch_"));
    // Even a rule that allows every tool lets no WebSocket message reach the provider unread.
    try p.rules.add(try (try lease.Rule.init(.allow, "allow-every-tool", "api.anthropic.com", "", "", "")).withTool(.any, ""));
    const search_body = "{\"model\":\"m\",\"max_tokens\":5,\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}],\"messages\":[]}";
    const fetch_body = "{\"model\":\"m\",\"max_tokens\":5,\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"},{\"type\":\"web_fetch_20250910\",\"name\":\"web_fetch\"}],\"messages\":[]}";
    const Case = struct { request: []const u8, sent: bool, record: []const u8, status: []const u8 = "HTTP/1.1 403 " };
    const cases = [_]Case{
        .{ .request = std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{search_body.len}) ++ search_body, .sent = true, .record = "\"decision\":\"allow\"" },
        .{ .request = std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{fetch_body.len}) ++ fetch_body, .sent = false, .record = "\"rule\":\"hold-anthropic-web-fetch\",\"tool\":\"web_fetch_20250910\"", .status = "HTTP/1.1 400 " },
        .{ .request = "GET /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", .sent = false, .record = "\"why\":\"websocket-not-read-before-sending\"" },
    };
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    var rb: [8192]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.record});
        var cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &p, &.{}, &.{});
        // A hold ends at once here: nobody answers it.
        cfg.hold_limit_ms = 50;
        const got = try relay.testing_probe.once(cfg, adapter.decoders(), "api.anthropic.com", case.request, &hb, &pb, &rb);
        try testing.expect(std.mem.find(u8, got.record, case.record) != null);
        if (case.sent) {
            try testing.expect(std.mem.endsWith(u8, got.host, search_body));
            try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
        } else {
            try testing.expectEqual(@as(usize, 0), got.host.len);
            try testing.expect(std.mem.startsWith(u8, got.program, case.status));
        }
    }
}

test "a secret configured by managed_net swaps Authorization: token on its host and nowhere else" {
    var p: lease.Policy = .{ .epoch = 1, .mode = .limited };
    try p.hosts.add("api.github.com");
    try p.hosts.add("other.example.com");
    try p.read_hosts.add("api.github.com");
    try p.read_hosts.add("other.example.com");
    const secret_hosts = [_][]const u8{ "api.github.com", "github.com" };
    const placeholder = "ravine-secret-0000000000000007";
    const real_value = "ghp_realTokenForGhPrCreate00001";
    const secrets = [_]Secret{.{
        .id = 7,
        .name = "github-token",
        .placeholder = placeholder,
        .value = real_value,
        .hosts = &secret_hosts,
    }};
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    var rb: [8192]u8 = undefined;

    // `gh pr create` sends `Authorization: token <token>` to api.github.com; the header swaps
    // while a placeholder in the body stays untouched.
    const body = "{\"query\":\"" ++ placeholder ++ "\"}";
    const gh_req = std.fmt.comptimePrint(
        "POST /graphql HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: token " ++ placeholder ++ "\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n",
        .{body.len},
    ) ++ body;
    {
        const cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &p, &secrets, &.{});
        const got = try relay.testing_probe.once(cfg, null, "api.github.com", gh_req, &hb, &pb, &rb);
        try testing.expect(std.mem.find(u8, got.host, "Authorization: token " ++ real_value ++ "\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, got.host, body));
        try testing.expect(std.mem.find(u8, got.host, real_value) == std.mem.findLast(u8, got.host, real_value));
    }

    // Another allowed host does not receive the real value.
    const other_host_req = "GET /check HTTP/1.1\r\nHost: other.example.com\r\nAuthorization: token " ++ placeholder ++ "\r\n\r\n";
    {
        const cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &p, &secrets, &.{});
        const got = try relay.testing_probe.once(cfg, null, "other.example.com", other_host_req, &hb, &pb, &rb);
        try testing.expect(std.mem.find(u8, got.host, real_value) == null);
        try testing.expect(std.mem.find(u8, got.host, "Authorization: token " ++ placeholder ++ "\r\n") != null);
    }

    // An undeclared Authorization scheme on api.github.com does not swap either.
    const digest_req = "GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Digest " ++ placeholder ++ "\r\n\r\n";
    {
        const cfg = try configOf(testing.allocator, "00000000000000aa", "r", 1, &p, &secrets, &.{});
        const got = try relay.testing_probe.once(cfg, null, "api.github.com", digest_req, &hb, &pb, &rb);
        try testing.expect(std.mem.find(u8, got.host, real_value) == null);
        try testing.expect(std.mem.find(u8, got.host, "Authorization: Digest " ++ placeholder ++ "\r\n") != null);
    }
}
