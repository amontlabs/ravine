//! A computer's helper as the engine starts it, `ravine-helper run` (`computers-linux-main-on-a-mac`,
//! Cluster A `RavineHelper`). One process per computer and generation:
//!
//! 1. **Claim.** It waits for the computer's lock, reading the lease while it waits, and claims
//!    its generation in `booted` (`helper_daemon.waitForLock`). A lease that no longer names it,
//!    or a generation claimed before, ends it with nothing booted.
//! 2. **Storage.** The delta store of `{computer}/disk.raw` (`storage.startup`), the journal's
//!    observer when the disk holds ext4, the matcher, the write hook over the store
//!    (`block_hook`), and the bridge of the report rings and the observer into the matcher
//!    (`ring_matcher`).
//! 3. **Network.** The boundary with the lease's policy, Ravine's resolver on loopback, the
//!    hand-off socket, and gvproxy under its guard (`managed_net.zig`). Without gvproxy, the
//!    computer has no network device at all.
//! 4. **Machine.** The kernel and its command line (` ravine.fork=<token>` when the folder holds a
//!    fork's token, so a fork makes its own SSH host keys), the root disk with the write hook,
//!    the report ring, the network link, vsock (SSH on 22, the `BROWSER` links on 2201, the
//!    callbacks on 2202, the boundary's authority on 2203, the services of your Mac on 2206 and
//!    their ports on 2207), hvc0 on a pty read into
//!    `console.log`, a balloon, a random number device and the stop device.
//! 5. **Control.** `{data}/h/<hex16>.sock`, served to every connection at once (`serve.zig`). The
//!    computer's other sockets are beside it (`control.Socket`).
//!
//! From the start, the lines of the boundary, the disk tap and Ravine's kernel go to the engine's
//! recorder on `{data}/run/record.sock`, and the matcher's opinions to
//! `{computer}/opinions.jsonl` (`managed_record.zig`).
//!
//! The machine then runs on the calling thread. When the guest powers off, libkrun ends the
//! process, and the lock goes with it. A stand-in for libkrun returns instead, and `deinit` tears
//! everything down in the reverse order.
//!
//! Every command that changes what the computer may do is taken under one lock, one at a time: a
//! pause, a policy and a secret never interleave. A checkpoint and a fork wait for the guest's disk,
//! which the guest may keep busy for as long as it likes, so they are taken under a lock of their
//! own (`disk_mutex`), and nothing waits for the disk or its hook while it holds the first.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const adapters = @import("helper_adapters");
const storage = @import("storage");
const matcher_mod = @import("matcher");
const owed = @import("owed.zig");
const serve = @import("serve.zig");
const process = @import("process.zig");
const net_mod = @import("managed_net.zig");
const boundary = @import("boundary");
const signin_mod = @import("managed_signin.zig");
const ports_mod = @import("managed_ports.zig");
const ssh_mod = @import("managed_ssh.zig");
const ring_map = @import("ring_map.zig");
pub const mac_roots = @import("mac_roots.zig");
const record_mod = @import("managed_record.zig");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const lease = daemon.lease;
const control = daemon.control;
const ring_drain = daemon.ring_drain;
const block_hook = adapters.block_hook;
const ring_matcher = adapters.ring_matcher;
const observer = storage.observer;
const ext4 = storage.ext4;

pub const Fd = sys.Fd;
pub const Gvproxy = net_mod.Gvproxy;
pub const Net = net_mod.Net;

/// The file of the roots macOS ships as a helper of this Mac read them last, in the data directory.
pub const roots_name = roots_folder ++ "/shipped.pem";
const roots_folder = "roots";
/// The largest list of roots read back: `mac_roots` gives less.
const roots_file_max = 2 * mac_roots.roots_max * mac_roots.root_bytes_max;
/// The report ring's size.
pub const ring_bytes: usize = 2 * 1024 * 1024;
/// The guest's root disk as its kernel names it (`new_encode_dev`): virtio-blk's major is given
/// out at boot, 253 or 254, minor 0. The first is the device the disk source names its facts by;
/// the bridge names a file report on either by it. Linux 6.12 on Ravine's image gives 253.
pub const root_devs = [_]u32{ 253 << 8, 254 << 8 };
/// The slots of each ring one drain reads, and the drains one call makes while each fills it.
const drain_slots = 1024;
const drain_batches = 64;
/// How often a checkpoint or a fork that waits for another looks whether its turn has come.
const disk_turn_ms: u32 = 10;
/// How long a waited pause or resume may take.
pub const pause_timeout_ms: u32 = 5000;
/// Login tokens a fork's scrub overwrites, by the prefix each program gives them: the storage's
/// one list, which a fork of a stopped computer is scrubbed of too.
pub const login_token_prefixes = storage.scrub.login_token_prefixes;

/// Fallback CA bundle path when probing finds none: macOS's `/etc/ssl/cert.pem`, or Ubuntu/Debian's
/// `/etc/ssl/certs/ca-certificates.crt` on Linux.
const default_roots_fallback: [:0]const u8 = if (sys.is_darwin)
    "/etc/ssl/cert.pem"
else
    "/etc/ssl/certs/ca-certificates.crt";

/// Standard Linux CA bundle locations, probed in order.
const linux_roots_candidates = [_][:0]const u8{
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/etc/ssl/cert.pem",
};

pub fn defaultRoots() []const u8 {
    return defaultRootsWith(process.libraryAt);
}

fn defaultRootsWith(there: *const fn ([:0]const u8) bool) []const u8 {
    if (sys.is_darwin) return "/etc/ssl/cert.pem";
    for (linux_roots_candidates) |path| {
        if (there(path)) return path;
    }
    return default_roots_fallback;
}

pub const Options = struct {
    computer: u64,
    data: []const u8,
    generation: u64,
    kernel: []const u8,
    /// gvproxy under its guard; null: the computer has no network device.
    gvproxy: ?Gvproxy = null,
    /// The read end of the engine's lifeline; null: the helper makes one (`takeLifelineFd`).
    lifeline: ?Fd = null,
    vcpus: u8 = 4,
    ram_mib: u32 = 4096,
    /// The roots the boundary checks hosts against: a file of PEM text, always named.
    roots: []const u8 = default_roots_fallback,
    /// On a Mac, reads the roots macOS ships, which then stand in place of `roots`; null: `roots`.
    shipped_roots: ?mac_roots.ReadFn = null,
    /// How long they are waited for once the boundary runs.
    shipped_roots_wait_ms: u32 = 2000,
    /// Whether a resume that failed with no word on how far it got is one no vCPU was asked for. On
    /// macOS libkrun says so when some were; on Linux it says the same of both.
    resume_failure_is_refusal: bool = sys.is_darwin,
    /// Writes one line to the helper's log.
    say: ?*const fn (line: []const u8) void = null,
    /// hvc0 on a pty read into `console.log`; false: libkrun's log.
    pty: bool = true,
    /// How large `console.log` and `krun.log` grow, each.
    log_max: u64 = daemon.bounded_log.size_max,
    /// How often the lease is read while the lock is held by another helper.
    lock_poll_ms: u32 = 100,
    /// How often the supervisor looks at gvproxy and the store.
    tick_ms: u32 = 250,
    /// How long the start waits for the names of the disk, which give the guest's first changes
    /// their paths. A disk with more names than are read by then starts with the rest unread.
    names_wait_ms: u32 = 1000,
    /// How long after something was said once it is said again to an engine that has not said it has it.
    owed_beat_ns: u64 = owed.beat_ns,
    /// The link of the computer's lines to the engine's recorder.
    record: record_mod.Options = .{},
    /// What a sender of a sign-in link has to finish its frame.
    links_frame_timeout_ms: u32 = signin_mod.frame_timeout_ms,
    /// What a reader of the authority has to take its PEM text and close.
    ca_send_timeout_ms: u32 = net_mod.ca_send_timeout_ms,
};

pub const Claimed = enum {
    /// The lock is held and the generation claimed: the computer boots.
    boot,
    /// The lease does not name this helper, or its generation was claimed before.
    not_named,
};

pub const Ended = enum { stopped, failed };

const Secret = struct {
    id: u64 = 0,
    epoch: u64 = 0,
    name_buf: [control.label_max]u8 = @splat(0),
    name_len: usize = 0,
    placeholder_buf: [control.label_max]u8 = @splat(0),
    placeholder_len: usize = 0,
    env_var_buf: [control.label_max]u8 = @splat(0),
    env_var_len: usize = 0,
    hosts: lease.Hosts = .{},
    host_list: [lease.hosts_max][]const u8 = undefined,

    fn name(s: *const Secret) []const u8 {
        return s.name_buf[0..s.name_len];
    }

    fn placeholder(s: *const Secret) []const u8 {
        return s.placeholder_buf[0..s.placeholder_len];
    }

    fn envVar(s: *const Secret) []const u8 {
        return s.env_var_buf[0..s.env_var_len];
    }

    fn hostSlice(s: *Secret) []const []const u8 {
        var i: usize = 0;
        while (i < s.hosts.len) : (i += 1) s.host_list[i] = s.hosts.get(i);
        return s.host_list[0..s.hosts.len];
    }

    fn wipe(s: *Secret) void {
        std.crypto.secureZero(u8, s.name_buf[0..s.name_len]);
        std.crypto.secureZero(u8, s.placeholder_buf[0..s.placeholder_len]);
        std.crypto.secureZero(u8, s.env_var_buf[0..s.env_var_len]);
    }
};

pub const Runner = struct {
    gpa: std.mem.Allocator,
    lib: *krun.Lib,
    opts: Options,
    hex: [16]u8,
    dir_buf: sys.PathBuf = @splat(0),
    dir_len: usize = 0,
    sock_buf: [io.socket.path_len_max + 1]u8 = @splat(0),
    sock_len: usize = 0,

    helper: daemon.Helper,
    held: ?daemon.lock.Lock = null,
    /// Every command but those of the disk, and the supervisor's tick, under it. Its holder never
    /// waits for `disk_mutex`, the write hook's lock or `bridge_mutex`, which the guest's disk keeps,
    /// nor for a thread that waits for one of them.
    mutex: sys.Mutex = .{},
    /// The last of the hook's faults told to the engine and the record. Under `mutex`.
    faults_told: u32 = 0,
    /// A checkpoint or a fork, one at a time. Taken before the write hook's lock.
    disk_mutex: sys.Mutex = .{},
    /// Flushes a directory after placing a fork's disk; replaced by tests to observe calls.
    flush_dir: *const fn ([:0]const u8) sys.WriteError!void = sys.flushDir,
    phase: control.Phase = .waiting,
    stopping: std.atomic.Value(bool) = .init(false),
    stop_asked: std.atomic.Value(bool) = .init(false),

    // Storage.
    sio: ?storage.io.PosixStorageIo = null,
    store: ?storage.Store = null,
    place: ?storage.journal_place.Keeper = null,
    disk_bytes: u64 = 0,
    disk: ext4.FdBlockReader = .{ .fd = -1, .size = 0 },
    obs: ?*observer.Observer = null,
    matcher: ?*matcher_mod.Matcher = null,
    bridge: ring_matcher.Bridge = undefined,
    bridge_ready: bool = false,
    /// Let go by `letBridgeGo` alone.
    bridge_mutex: sys.Mutex = .{},
    /// The observer said a commit or a gap in the write under way.
    undrained: std.atomic.Value(bool) = .init(false),
    /// Held while the guest's SSH host key is pinned: one pin at a time, and never `mutex`, so a
    /// pause or a stop never waits on the guest's SSH.
    ssh_pin_mutex: sys.Mutex = .{},
    /// Times the matcher refused to decide or finish, its tables full or a count unknown: the
    /// facts it held then get no opinion in `opinions.jsonl`.
    undecided: u64 = 0,
    hook: block_hook.Hook = undefined,
    hook_ready: bool = false,
    block: krun.BlockHook = undefined,
    /// The names the disk held at the start are read, as far as they can be.
    names_read: std.atomic.Value(bool) = .init(false),
    /// The start no longer waits for them, and the guest may run.
    guest_runs: std.atomic.Value(bool) = .init(false),

    // The record.
    link: ?*record_mod.Link = null,
    opinions: ?record_mod.Opinions = null,

    // Network.
    net: net_mod.Net,
    net_started: bool = false,

    // Secrets.
    vault: daemon.secrets.Vault(lease.secrets_max) = .{},
    /// The secrets attached: the lease the vault holds values for.
    attached: lease.Lease,
    secrets: [lease.secrets_max]Secret = @splat(.{}),
    env_server: net_mod.EnvServer = undefined,
    env_running: bool = false,
    /// The ids of the secrets in the boundary's configuration in force: those the helper holds,
    /// and one whose attach the boundary put in force without the helper acknowledging it (a
    /// timeout), which a detach must still take out.
    boundary_ids: [lease.secrets_max]u64 = @splat(0),
    boundary_count: usize = 0,
    /// Secret ids whose removal is in force at the boundary after `TimedOut` while cut connections
    /// are still leaving: cleared once a boundary apply succeeds with all cut connections gone.
    /// Keeps retries of `detach_secret` / `wipe_secret` from returning `.ok` before drain completes.
    detaching_ids: [lease.secrets_max]u64 = @splat(0),
    detaching_count: usize = 0,
    detaching_overflow: bool = false,
    /// The boundary may hold a widening the helper never applied: one put in force whose
    /// rollback failed before the policy applied was in force again. Until a boundary apply of
    /// the helper's own succeeds, secrets are applied under the policy applied, never the one
    /// in force, and gvproxy starts again only once the boundary took that policy back.
    boundary_dirty: bool = false,
    /// The network was ended for a paused computer to shut down: it stays off until the helper ends.
    network_ended: bool = false,
    /// The policy applied before the widening applied now: what an engine that takes that widening
    /// back asks for, at the widening's own number. Null once anything else is applied.
    before: ?lease.Policy = null,

    // The machine.
    vm: ?krun.Vm = null,
    handle: ?krun.Handle = null,
    krun_log: daemon.bounded_log.Log = .{},
    pty: ?process.Pty = null,
    console_log: daemon.bounded_log.Log = .{},
    /// The report rings and their reader. Once the threads run, read and set under
    /// `bridge_mutex` only.
    reader: ?ring_drain.Reader = null,
    region: ?ring_drain.Region = null,
    /// The guest's vCPUs are asked to stop, or stopped: a report one of them was writing stays half
    /// written, for as long as the pause lasts.
    vcpus_held: std.atomic.Value(bool) = .init(false),
    /// The machine has rings, and nothing can read them. Set before the machine runs.
    rings_unread: bool = false,
    /// The helper's own mapping of the rings, which `region` is in: unmapped at its end. Null where
    /// `region` is libkrun's.
    ring_alias: ?ring_map.Alias = null,

    // Threads and sockets.
    wake: ?sys.Wake = null,
    signals: ?sys.Wake = null,
    signals_caught: bool = false,
    server: serve.Server = undefined,
    serving: bool = false,
    links: signin_mod.Links = undefined,
    links_running: bool = false,
    /// What is said once, kept until the engine has it.
    owed_numbers: owed.Numbers = .{},
    owed_links: owed.Links,
    owed_asks: owed.Asks,
    ports: signin_mod.Ports = undefined,
    ports_ready: bool = false,
    /// The forwards, the preview and the listeners of `ports-reached-from-your-mac`.
    reached: ports_mod.Ports = undefined,
    reached_ready: bool = false,
    /// The shipped roots, being read from the start on; `rootsLoop`'s once that runs.
    roots_load: ?*mac_roots.Load = null,
    /// The phase says `booted` after a resume that failed with no word on whether any vCPU runs. Under
    /// `mutex`.
    unsure: bool = false,
    threads: [6]?std.Thread = @splat(null),

    /// A runner for computer `opts.computer` of `opts.data`, nothing opened yet.
    pub fn create(gpa: std.mem.Allocator, lib: *krun.Lib, opts: Options) error{ OutOfMemory, NameTooLong }!*Runner {
        const r = try gpa.create(Runner);
        errdefer gpa.destroy(r);
        r.* = .{
            .gpa = gpa,
            .lib = lib,
            .opts = opts,
            .hex = undefined,
            .helper = .init(opts.computer, opts.generation),
            .attached = .{ .computer = opts.computer },
            .owed_links = .{ .numbers = &r.owed_numbers },
            .owed_asks = .init(&r.owed_numbers),
            .net = .{ .gpa = gpa, .computer_text = undefined, .roots = if (opts.shipped_roots == null) opts.roots else "", .ca_send_timeout_ms = opts.ca_send_timeout_ms },
        };
        lease.hex16(&r.hex, opts.computer);
        r.net.computer_text = r.hex;
        var folder: [18]u8 = undefined;
        const dir_path = try sys.pathZ(&r.dir_buf, "{s}/computers/{s}", .{ opts.data, lease.folderName(&folder, opts.computer) });
        r.dir_len = dir_path.len;
        const sock = control.socketPath(&r.sock_buf, opts.data, opts.computer) catch return error.NameTooLong;
        r.sock_len = sock.len;
        return r;
    }

    /// The computer's folder.
    pub fn dir(r: *const Runner) [:0]const u8 {
        return r.dir_buf[0..r.dir_len :0];
    }

    /// The helper's control socket.
    pub fn socketPath(r: *const Runner) [:0]const u8 {
        return r.sock_buf[0..r.sock_len :0];
    }

    /// Where the computer's other sockets are.
    pub fn sockets(r: *const Runner) control.Sockets {
        return .{ .data_dir = r.opts.data, .computer = r.opts.computer };
    }

    /// Makes the folder of the helpers' sockets. The computer's own folder may hold those of a helper
    /// that kept them there: the lock is held, so none is in use.
    fn makeSocketsFolder(r: *const Runner) !void {
        var buf: sys.PathBuf = undefined;
        sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/h", .{r.opts.data})) catch |err| switch (err) {
            // There already, or not makeable: the listener says which.
            error.WriteFailed => {},
        };
        for ([_][]const u8{ "ssh.sock", "signin.sock", "callback.sock", "ports.sock", "ca.sock", "env.sock", "services.sock", "services-list.sock", "handoff.sock" }) |name| {
            const old = try r.pathIn(&buf, name);
            const info = sys.stat(old) catch continue;
            switch (info.kind) {
                .socket => sys.unlink(old) catch |err| switch (err) {
                    // It stays, unused, until the computer goes.
                    error.WriteFailed => {},
                },
                .file, .directory, .symlink, .other => {},
            }
        }
    }

    fn pathIn(r: *const Runner, buf: *sys.PathBuf, name: []const u8) error{NameTooLong}![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ r.dir(), name });
    }

    /// Waits for the lock and claims the generation (rule 2, BootOnce).
    pub fn claim(r: *Runner) daemon.WaitError!Claimed {
        while (true) {
            switch (try daemon.waitForLock(&r.helper, r.dir(), 50, r.opts.lock_poll_ms)) {
                .locked => |got| {
                    r.held = got.lock;
                    r.phase = .holding;
                    return .boot;
                },
                .exit => return .not_named,
                .still_waiting => {},
            }
        }
    }

    /// Opens the storage, the network and the machine, and publishes the control socket.
    pub fn start(r: *Runner) !void {
        // The boundary waits for the roots it is started without, and here nobody would give it any.
        if (r.opts.shipped_roots == null and r.opts.roots.len == 0) return error.NoRoots;
        r.wake = try sys.Wake.init();
        // Asked for first and waited for by no step of the start: `rootsLoop` takes them.
        if (r.opts.shipped_roots) |read| r.roots_load = mac_roots.Load.begin(r.gpa, read) catch null;
        try r.startRecord();
        try r.startStorage();
        try r.makeSocketsFolder();
        r.net_started = true;
        r.net.hold_events = .{ .ctx = r, .held = heldEvent, .spent = spentEvent, .ended = endedEvent };
        try r.net.start(r.dir(), r.sockets(), &r.helper.applied, &.{}, r.opts.gvproxy, r.opts.lifeline, &r.helper.leased.policy, &r.helper.applied);
        if (r.opts.shipped_roots != null) r.threads[5] = try std.Thread.spawn(.{}, rootsLoop, .{r});
        try r.buildMachine();
        try r.startControl();
        r.awaitNames();
        {
            r.mutex.lock();
            defer r.mutex.unlock();
            r.phase = .booted;
            r.helper.didBoot();
        }
        r.threads[0] = try std.Thread.spawn(.{}, tickLoop, .{r});
        if (r.region) |region| if (r.link) |l| l.readsRings(region);
        if (r.region != null) r.threads[1] = try std.Thread.spawn(.{}, ringLoop, .{r});
        if (r.pty != null) r.threads[2] = try std.Thread.spawn(.{}, consoleLoop, .{r});
    }

    /// Gives the boundary the roots macOS ships. macOS's services take about a tenth of a second to
    /// list them, which the start does not wait for: a connection that comes before them does.
    /// Publishes the loaded TLS context before writing the optional on-disk cache so slow storage
    /// never delays connections that can already verify hosts.
    fn rootsLoop(r: *Runner) void {
        if (r.shippedRoots()) |got| {
            defer r.gpa.free(got.pem);
            r.net.trustBy(got.ctx);
            var buf: sys.PathBuf = undefined;
            const path = sys.pathZ(&buf, "{s}/{s}", .{ r.opts.data, roots_name }) catch return;
            r.keepRoots(path, got.pem) catch |err|
                r.sayLine("the roots macOS ships could not be kept in {s} ({t}): this run checks hosts against them, and a later one that cannot read them has an older list or none", .{ path, err });
        } else |why| {
            const ctx = if (r.stopping.load(.acquire)) null else r.otherRoots(@errorName(why));
            r.net.trustBy(ctx);
        }
    }

    /// The roots macOS ships now, returned with their PEM bytes so the caller can publish the TLS
    /// context before keeping `roots_name` in the data directory.
    fn shippedRoots(r: *Runner) !struct { ctx: *boundary.tls.Ctx, pem: []u8 } {
        const l = r.roots_load orelse return error.OutOfMemory;
        r.roots_load = null;
        const pem = try l.take(r.opts.shipped_roots_wait_ms, if (r.wake) |w| w.read_fd else -1);
        errdefer r.gpa.free(pem);
        var list: mac_roots.InMemory = undefined;
        try list.open(pem);
        defer list.close();
        const ctx = trusting(list.path()) orelse return error.NotAList;
        return .{ .ctx = ctx, .pem = pem };
    }

    /// What stands for the roots macOS ships when they cannot be had, `why` says for what reason:
    /// the file of `roots_name`, which holds what the last good read of this Mac gave, with what
    /// somebody marked as never trusted left out. With no such list, the file of `opts.roots`, which
    /// knows nothing of those marks and may lack a root the Mac trusts. The log says which. Null when
    /// neither loads.
    fn otherRoots(r: *Runner, why: []const u8) ?*boundary.tls.Ctx {
        var buf: sys.PathBuf = undefined;
        var there = false;
        if (sys.pathZ(&buf, "{s}/{s}", .{ r.opts.data, roots_name })) |last| {
            there = if (sys.stat(last)) |_| true else |_| false;
            if (there) if (trusting(last)) |ctx| {
                r.sayLine("the roots macOS ships could not be read ({s}): hosts are checked against those read last, in {s}", .{ why, last });
                return ctx;
            };
        } else |err| switch (err) {
            // No list was kept at a path that long.
            error.NameTooLong => {},
        }
        const passed: []const u8 = if (there) "; the list read last does not load and is passed over" else "";
        const file = r.opts.roots;
        if (sys.pathZ(&buf, "{s}", .{file})) |path| {
            if (trusting(path)) |ctx| {
                r.sayLine("the roots macOS ships could not be read ({s}){s}: hosts are checked against {s}, which may lack some and may hold one marked as never trusted", .{ why, passed, file });
                return ctx;
            }
        } else |err| switch (err) {
            // It does not load either.
            error.NameTooLong => {},
        }
        r.sayLine("the roots macOS ships could not be read ({s}){s}, and {s} does not load: no host whose traffic is read is reached in this run", .{ why, passed, file });
        return null;
    }

    /// What the boundary checks hosts against with the list of roots at `path`; null for one its TLS
    /// does not take.
    fn trusting(path: [:0]const u8) ?*boundary.tls.Ctx {
        var why: [200]u8 = undefined;
        return boundary.host_trust.clientCtx(path, &why);
    }

    /// One line of the helper's log.
    fn sayLine(r: *Runner, comptime fmt: []const u8, args: anytype) void {
        const say = r.opts.say orelse return;
        var buf: [512 + 2 * sys.path_max]u8 = undefined;
        say(std.fmt.bufPrint(&buf, fmt, args) catch return);
    }

    /// Writes `pem` to `path`, unless that is what it holds: the list changes with macOS, and every
    /// start of every computer reads it. The file has a folder of its own: an engine that starts
    /// removes the new files it finds in the data directory, where it is the only one to write.
    fn keepRoots(r: *Runner, path: [:0]const u8, pem: []const u8) !void {
        // One that cannot be read is written again.
        const kept: ?[]u8 = sys.readFileAlloc(r.gpa, path, roots_file_max) catch null;
        defer if (kept) |k| r.gpa.free(k);
        if (kept) |k| if (std.mem.eql(u8, k, pem)) return;
        var dir_buf: sys.PathBuf = undefined;
        const folder = try sys.pathZ(&dir_buf, "{s}/{s}", .{ r.opts.data, roots_folder });
        try sys.mkdirPrivate(folder);
        // One helper writes there at a time: a new file found under the lock is one a helper that was
        // killed left before its rename. While another writes, this run has its list in memory.
        const dir_fd = try sys.openDir(folder);
        defer sys.close(dir_fd);
        try sys.lockExclusive(dir_fd);
        try sys.real.removeNewFiles(r.gpa, folder);
        try sys.writeFileAtomic(folder, roots_name[roots_folder.len + 1 ..], pem);
    }

    /// The link to the engine's recorder, which waits for the engine when it is not there, and
    /// the file of the matcher's opinions.
    fn startRecord(r: *Runner) !void {
        var opts = r.opts.record;
        opts.moments = true;
        const l = try record_mod.Link.create(r.gpa, r.opts.data, r.opts.computer, opts);
        r.link = l;
        try l.start();
        r.net.lines = l.boundaryHook();
        r.opinions = try record_mod.Opinions.open(r.dir(), l.process);
    }

    /// Puts in the record that the power was cut before the computer had shut down, when whoever cut it
    /// left word of it (`storage.chain.power_cut`), and lets go of the word.
    fn tellPowerCut(r: *Runner) void {
        const l = r.link orelse return;
        var buf: sys.PathBuf = undefined;
        const path = r.pathIn(&buf, storage.chain.power_cut) catch return;
        _ = sys.stat(path) catch return;
        l.powerCut();
        sys.unlink(path) catch |err| switch (err) {
            // Said again at the next start: a cut told twice, never one not told.
            error.WriteFailed => {},
        };
    }

    fn startStorage(r: *Runner) !void {
        r.sio = try storage.io.PosixStorageIo.init(r.dir());
        const sio = if (r.sio) |*p| p else return error.NoStorage;
        const s = sio.storage();
        // The engine's catalog does not reach the helper yet: every delta found is kept, so no
        // checkpoint is ever folded away here.
        const chain = try storage.chain.Chain.load(s);
        const started = try storage.startup(r.gpa, s, .{}, .{ .kept = chain.deltaIds() });
        r.store = started.store;
        const st = if (r.store) |*x| x else return error.NoStorage;
        if (r.link) |l| l.diskAt(st.newest);
        r.tellPowerCut();
        var buf: sys.PathBuf = undefined;
        const disk_path = try r.pathIn(&buf, storage.chain.disk_name);
        const info = try sys.stat(disk_path);
        r.disk_bytes = info.size;
        r.disk = .{ .fd = try sys.open(disk_path, .read), .size = info.size };
        // 72 MiB of tables, of which a computer that does little fills little.
        const m = try sys.createUnwritten(r.gpa, matcher_mod.Matcher);
        r.matcher = m;
        var secret: [16]u8 = undefined;
        try sys.randomBytes(&secret);
        try m.init(root_devs[0], 0, @bitCast(secret));
        r.bridge = try ring_matcher.Bridge.init(m, 1, .{ .devs = &root_devs, .bytes = r.disk_bytes });
        if (r.link) |l| {
            r.bridge.tap = l.kernelTap();
            r.bridge.lines_at = l.kernelLines();
            l.mutex.lock();
            l.conn_hook = .{ .ctx = r, .on_conn = onBoundaryConnection };
            l.mutex.unlock();
        }
        r.bridge_ready = true;
        // The observer reads ext4's journal. A disk it cannot start on, or no memory to, leaves the file
        // facts out: the matcher hears it once for the whole run, and the record says it of each
        // checkpoint.
        const obs = try r.gpa.create(observer.Observer);
        // The key of the names' tables is drawn here: a guest that knew it could make them slow.
        var key: [8]u8 = undefined;
        try sys.randomBytes(&key);
        const names: storage.names.Limits = .{ .key = std.mem.readInt(u64, &key, .little) };
        r.place = .{ .s = s, .newest = &st.newest, .ctx = r, .failed = placeFailed };
        const place = if (r.place) |*p| p else return error.NoStorage;
        if (observer.Observer.init(r.gpa, r.disk.reader(), .{ .ctx = r, .emit = onDiskEvent }, root_devs[0], .{ .names = names, .place = place })) |o| {
            obs.* = o;
            r.obs = obs;
        } else |err| {
            r.gpa.destroy(obs);
            r.sayLine("the changes of the disk are not read in this run: {t}", .{err});
            onDiskEvent(r, .{ .gap = .{ .reason = .journal } });
            // What cannot be kept is one with the gap just said.
            _ = place.keep(null);
            if (r.link) |l| l.diskUnread();
        }
        r.hook = .{ .store = st, .observer = r.obs, .after = .{ .ctx = r, .call = afterDiskCall } };
        r.hook_ready = true;
        r.block = r.hook.blockHook();
        if (r.obs != null) r.threads[4] = try std.Thread.spawn(.{}, namesLoop, .{r});
    }

    fn placeFailed(ctx: *anyopaque, what: []const u8, err: storage.io.Error) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        r.sayLine("whether the log of the disk is followed could not be {s}: {t}", .{ what, err });
    }

    /// Waits for the names of the disk, at most `names_wait_ms`, before the guest runs.
    fn awaitNames(r: *Runner) void {
        defer r.guest_runs.store(true, .release);
        if (r.threads[4] == null) return;
        for (0..r.opts.names_wait_ms) |_| {
            if (r.names_read.load(.acquire)) return;
            sys.sleepMs(1);
        }
    }

    fn onDiskEvent(ctx: *anyopaque, ev: observer.Event) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        r.bridge_mutex.lock();
        defer r.letBridgeGo();
        if (r.link) |l| {
            // The hook holds the store's lock while it tells the observer of a change.
            if (r.store) |*st| l.diskAt(st.newest);
            // The link numbers the disk tap's lines, the pause's own gap among them: the matcher's
            // fact names the line the link gave it.
            r.bridge.next_line = l.diskEvent(ev, r.obs);
        }
        r.bridge.onDiskEvent(ev);
        const in_call = if (r.obs) |o| o.in_call else false;
        switch (ev) {
            // libkrun ends the process when the guest powers off, and nothing of the helper runs
            // after: a commit or a gap, which the guest's last writes give before it can power
            // off, drains the rings and gives the facts while the guest waits on the write. One
            // write may hold hundreds of transactions and give thousands of gaps, and the guest
            // fill the rings again after each drain: they share one, at the write's end.
            .commit, .gap => if (in_call) r.undrained.store(true, .release) else r.drainLocked(),
            .fact => {},
        }
    }

    /// The write hook's `after`: what the commits and the gaps of the write owe.
    fn afterDiskCall(ctx: *anyopaque) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (r.undrained.swap(false, .acq_rel)) r.drain();
    }

    /// Every thread that has `bridge_mutex` lets it go here: a connection recorded meanwhile found
    /// it taken, and left its fact to whoever had it.
    pub fn letBridgeGo(r: *Runner) void {
        while (true) {
            r.takeConnections();
            r.bridge_mutex.unlock();
            // One recorded since then finds it free, or is seen here: both look under the link's lock.
            const l = r.link orelse return;
            if (l.connectionsWaiting() == 0 or !r.bridge_mutex.tryLock()) return;
        }
    }

    /// How many connections may wait for whoever has the bridge before their threads wait for it.
    const connections_wait_max = 1024;

    /// The boundary recorded a connection, on that connection's thread: a policy that cut it waits
    /// for the thread to end, so it does not wait for what the guest's disk holds.
    fn onBoundaryConnection(ctx: *anyopaque) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.bridge_ready) return;
        const l = r.link orelse return;
        if (l.connectionsWaiting() > connections_wait_max) {
            r.bridge_mutex.lock();
        } else if (!r.bridge_mutex.tryLock()) return;
        r.letBridgeGo();
    }

    /// The matcher hears the connections that wait for it, and decides once for all. Under
    /// `bridge_mutex`.
    fn takeConnections(r: *Runner) void {
        const l = r.link orelse return;
        if (l.connectionsWaiting() == 0) return;
        // Their own reports came first, and may still be in the rings.
        r.drainRingsLocked();
        var heard = false;
        while (l.nextConnection()) |ev| {
            const m = r.matcher orelse continue;
            if (m.connection(m.count(), r.bridge.next, ev.line_n, ev.conn)) |_| {
                heard = true;
            } else |err| switch (err) {
                error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => r.undecided += 1,
            }
        }
        if (heard) r.noteOpinions();
    }

    /// Registers a one-time run launch token with the matcher's process tracker (`B15`).
    pub fn registerLaunch(r: *Runner, run_id: u32, name: []const u8, token: []const u8) control.Reply {
        if (!r.bridge_ready) return refused;
        r.bridge_mutex.lock();
        defer r.letBridgeGo();
        const m = r.matcher orelse return refused;
        m.procs.launch(run_id, name, token) catch |err| switch (err) {
            error.TooMany, error.TooLong, error.UnknownCount, error.AlreadyDecided => return refused,
        };
        return .ok;
    }

    /// Decides what the matcher can and appends the opinions decided since the last time; under
    /// `bridge_mutex`. A fact the matcher cannot decide yet waits for a later call.
    fn noteOpinions(r: *Runner) void {
        const o = if (r.opinions) |*x| x else return;
        const m = r.matcher orelse return;
        _ = m.decide() catch {
            r.undecided += 1;
        };
        o.catchUp(m, r.link);
    }

    /// The command line: Ravine's, with the fork's token when the folder holds one.
    fn cmdline(r: *Runner, buf: []u8) ![]const u8 {
        var tb: sys.PathBuf = undefined;
        const token_path = try r.pathIn(&tb, "fork.token");
        var token: [64]u8 = undefined;
        const n = if (sys.open(token_path, .read)) |fd| blk: {
            defer sys.close(fd);
            break :blk try sys.readFull(fd, &token);
        } else |err| switch (err) {
            error.NotFound => return std.fmt.bufPrint(buf, "{s}", .{krun.default_cmdline}),
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return err,
        };
        const t = std.mem.trimEnd(u8, token[0..n], "\n");
        if (t.len == 0 or t.len == token.len) return error.BadForkToken;
        for (t) |ch| switch (ch) {
            '0'...'9', 'a'...'f' => {},
            else => return error.BadForkToken,
        };
        return std.fmt.bufPrint(buf, "{s} ravine.fork={s}", .{ krun.default_cmdline, t });
    }

    fn buildMachine(r: *Runner) !void {
        var lb: sys.PathBuf = undefined;
        r.krun_log = try .open(try r.pathIn(&lb, "krun.log"), r.opts.log_max);
        // The file itself, no pipe: what libkrun says as it ends the process is in it.
        try r.lib.initLog(r.krun_log.fd, krun.log_level_warn, null);
        var cmd_buf: [512]u8 = undefined;
        const cmd = try r.cmdline(&cmd_buf);
        var disk_buf: sys.PathBuf = undefined;
        const disk_path = try r.pathIn(&disk_buf, storage.chain.disk_name);
        const disks = [_]krun.Disk{.{ .id = "root", .path = disk_path, .sync_mode = krun.sync_mode_full, .hook = &r.block }};
        var ssh_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var links_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var cb_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var ca_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var env_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var services_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var services_list_buf: [io.socket.path_len_max + 1]u8 = undefined;
        var agent_buf: [io.socket.path_len_max + 1]u8 = undefined;
        const ports = [_]krun.VsockPort{
            .{ .port = 22, .path = try r.sockets().path(&ssh_buf, .ssh), .listen = true },
            // The guest connects out: libkrun connects to the helper's socket.
            .{ .port = signin_mod.browser_port, .path = try r.sockets().path(&links_buf, .signin), .listen = false },
            .{ .port = signin_mod.callback_port, .path = try r.sockets().path(&cb_buf, .callback), .listen = true },
            // The helper connects in: libkrun connects the `ports` socket to the guest's port agent.
            .{ .port = ports_mod.agent_port, .path = try r.sockets().path(&agent_buf, .ports), .listen = true },
            // The guest reads the boundary's authority: libkrun connects to the helper's socket.
            .{ .port = net_mod.ca_port, .path = try r.sockets().path(&ca_buf, .ca), .listen = false },
            // The guest reads attached placeholder env vars (never real values): libkrun connects to the `env` socket (`B2`).
            .{ .port = net_mod.env_port, .path = try r.sockets().path(&env_buf, .env), .listen = false },
            // The guest calls the services of your Mac it is granted, and reads their ports:
            // libkrun connects to the boundary's sockets (`host-service-channel`).
            .{ .port = net_mod.services_port, .path = try r.sockets().path(&services_buf, .services), .listen = false },
            .{ .port = net_mod.services_list_port, .path = try r.sockets().path(&services_list_buf, .services_list), .listen = false },
        };
        var console: krun.Console = .log;
        if (r.opts.pty) {
            if (process.Pty.open()) |p| {
                r.pty = p;
                console = .{ .pty = p.slave };
                var cl: sys.PathBuf = undefined;
                r.console_log = try .open(try r.pathIn(&cl, "console.log"), r.opts.log_max);
            } else |err| switch (err) {
                // No terminal to be had: hvc0 goes to libkrun's log, escaped and bounded there.
                error.Unavailable => {},
            }
        }
        const net: ?krun.Net = if (r.net.takeKrunLink()) |fd| .{ .fd = fd, .mac = macOf(r.opts.computer) } else null;
        const cfg: krun.VmConfig = .{
            .vcpus = r.opts.vcpus,
            .ram_mib = r.opts.ram_mib,
            .kernel_path = r.opts.kernel,
            .cmdline = cmd,
            .console = console,
            .disks = &disks,
            .net = net,
            .vsock = .{ .ports = &ports },
            .ring_bytes = ring_bytes,
        };
        r.vm = try krun.Vm.build(r.lib, &cfg, null);
        const vm = if (r.vm) |*v| v else return error.NoMachine;
        r.handle = try vm.handle(null);
        const region = vm.ringSlice() catch |err| switch (err) {
            // A machine with no ring reports nothing: the matcher hears only the disk.
            error.NoRing => return,
            error.Unaligned, error.TooSmall, error.TooLarge => return r.ringsUnread(@errorName(err)),
        };
        if (ring_map.alias(region)) |a| {
            r.ring_alias = a;
            r.region = a.region;
        } else if (ring_map.owned) {
            // Never libkrun's mapping where the helper can have its own: libkrun's goes when its loop
            // ends, while the helper's loops may still read it.
            r.ringsUnread("they could not be mapped");
        } else r.region = region;
    }

    /// Nothing reads the reports of the guest's kernel in this run: the log says why, and the record
    /// that they are missing, in the span of each checkpoint.
    fn ringsUnread(r: *Runner, why: []const u8) void {
        r.sayLine("the reports of the computer's kernel are not read in this run: {s}", .{why});
        r.rings_unread = true;
        if (r.link) |l| l.kernelUnread();
    }

    fn startControl(r: *Runner) !void {
        var pb: [io.socket.path_len_max + 1]u8 = undefined;
        try r.ports.init(r.gpa, &r.server, try r.sockets().path(&pb, .callback));
        r.ports_ready = true;
        try r.reached.init(r.gpa, &r.server, try r.sockets().path(&pb, .ports), r.opts.computer);
        r.reached_ready = true;
        r.reached.boundary = .{ .ctx = r, .connect_fn = previewConnect, .refuse_fn = previewRefuse };
        r.server = .{
            .gpa = r.gpa,
            .listener = try control.Listener.open(r.socketPath()),
            .target = .{ .ctx = r, .command_fn = command, .connect_fn = connect, .lifeline_fn = lifeline },
            .uid = sys.geteuid(),
        };
        try r.server.start();
        r.serving = true;
        var sb: [io.socket.path_len_max + 1]u8 = undefined;
        r.links = .{
            .server = &r.server,
            .owed = &r.owed_links,
            .listener = try control.Listener.open(try r.sockets().path(&sb, .signin)),
            .frame_timeout_ms = r.opts.links_frame_timeout_ms,
        };
        try r.links.start();
        r.links_running = true;
        var eb: [io.socket.path_len_max + 1]u8 = undefined;
        r.env_server = .{ .listener = try control.Listener.open(try r.sockets().path(&eb, .env)) };
        try r.env_server.start();
        r.env_running = true;
        try r.reached.startProbe();
        r.signals = try sys.Wake.init();
    }

    /// A preview's `CONNECT` to a host other than the computer's own previews: served by the
    /// boundary as the computer's own connection, decided, held and recorded as one. A helper
    /// whose boundary is not up refuses it.
    fn previewConnect(ctx: *anyopaque, fd: ports_mod.Fd, cancel: ports_mod.Fd) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        const shared = r.net.shared orelse {
            sys.close(fd);
            return;
        };
        boundary.relay.serveOr(shared, fd, .connect, cancel);
    }

    /// A preview's plain request to another host, refused: recorded as a connection of the
    /// computer's that was refused.
    fn previewRefuse(ctx: *anyopaque, host: []const u8, why: []const u8) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        const shared = r.net.shared orelse return;
        const id = shared.next_id.fetchAdd(1, .monotonic);
        shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"\",\"way\":\"refused\",\"why\":\"{s}\",\"ech\":false,\"rule\":\"\",\"rule_version\":0", .{ id, host, why });
    }

    /// SIGTERM and SIGINT stop the computer as `stop` does. For the program only: a test that
    /// runs several runners leaves the signals as they are.
    pub fn catchSignals(r: *Runner) !void {
        const w = if (r.signals) |*s| s else return;
        process.catchStopSignals(w);
        r.signals_caught = true;
        r.threads[3] = try std.Thread.spawn(.{}, signalLoop, .{r});
    }

    /// Runs the machine on this thread. With libkrun, a guest that powers off ends the process
    /// here.
    pub fn run(r: *Runner) Ended {
        const vm = if (r.vm) |*v| v else return .failed;
        vm.run() catch |err| switch (err) {
            error.EventLoopExited, error.AlreadyRun => {},
        };
        // libkrun has unmapped the guest's memory, and the rings in it. The helper's own mapping
        // stays until its end; with none, nothing reads the rings again.
        if (r.ring_alias == null) {
            r.bridge_mutex.lock();
            if (r.link) |l| l.ringsUnmapped();
            r.region = null;
            r.reader = null;
            r.letBridgeGo();
        }
        r.stopping.store(true, .release);
        r.mutex.lock();
        r.phase = .exited;
        r.mutex.unlock();
        return if (r.stop_asked.load(.acquire)) .stopped else .failed;
    }

    /// Has the guest power off, whether it runs or is paused. False when libkrun could not ask it.
    ///
    /// A paused guest hears nothing: its power would be cut in the end, and what it had not written
    /// to its disk lost. So it goes on first, with its network off for good, so that on its way out
    /// its programs do nothing outside that you had stopped by pausing it. One whose disk is still
    /// full pauses again as it writes, and is then left to whoever asked. Under the lock.
    fn stop(r: *Runner) bool {
        switch (r.phase) {
            .paused => {
                r.endNetwork();
                switch (r.unpause()) {
                    .ok => {},
                    else => r.sayLine("the computer was paused and did not go on to shut down", .{}),
                }
            },
            .waiting, .holding, .booted, .exited => {},
        }
        return r.requestStop();
    }

    /// Ends the computer's network until it is started again: the boundary lets nothing through, and
    /// gvproxy is ended and stays so.
    fn endNetwork(r: *Runner) void {
        r.network_ended = true;
        const nothing: lease.Policy = .{ .epoch = r.helper.applied.epoch, .mode = .closed };
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        r.applyBoundary(&nothing, r.secretList(&list, null, null)) catch |err| switch (err) {
            // With gvproxy ended, nothing reaches the boundary.
            error.OutOfMemory, error.Refused, error.TimedOut, error.Failed => {},
        };
        r.net.killGvproxy();
    }

    /// Asks the guest to power off. False when libkrun could not ask it.
    pub fn requestStop(r: *Runner) bool {
        r.stop_asked.store(true, .release);
        const h = r.handle orelse return false;
        h.shutdown(null) catch |err| switch (err) {
            error.Withdrawn, error.LeftRunning, error.ResumeLate, error.FeatureDisabled, error.Failed => return false,
        };
        return true;
    }

    /// The write end of the lifeline the helper made, once: the engine's to hold. Closing it
    /// ends gvproxy and nothing else. Null when the engine gave its own, or it was taken.
    pub fn takeLifelineFd(r: *Runner) ?Fd {
        return r.net.takeLifeline();
    }

    /// Tears down everything `start` opened, in the reverse order, and frees the runner. The
    /// lock is let go last.
    pub fn deinit(r: *Runner) void {
        r.stopping.store(true, .release);
        if (r.wake) |*w| w.signal();
        if (r.signals) |*w| w.signal();
        if (r.hook_ready) r.hook.wakeNames();
        // A checkpoint that waits for a change of the guest's is not made: the disk's worker ended
        // with the machine, and may never say that the change is done. Under the hook's lock, so
        // that one about to wait hears it.
        if (r.hook_ready) {
            r.hook.enter();
            r.hook.nudge();
            r.hook.leave();
        }
        // The links and the ports send events through the server: they end first.
        if (r.links_running) r.links.stop();
        r.links_running = false;
        if (r.env_running) r.env_server.stop();
        r.env_running = false;
        if (r.ports_ready) r.ports.closeAll();
        r.ports_ready = false;
        if (r.reached_ready) r.reached.closeAll();
        r.reached_ready = false;
        if (r.serving) r.server.stop();
        r.serving = false;
        r.owed_links.end();
        for (&r.threads) |*t| {
            if (t.*) |th| th.join();
            t.* = null;
        }
        // A start that failed before anyone took the roots: whatever they are is freed, now or as they come.
        if (r.roots_load) |l| {
            const pem: []u8 = l.take(0, -1) catch &.{};
            r.gpa.free(pem);
        }
        r.roots_load = null;
        // The machine has stopped and the rings' loop with it: what is left in the rings and the
        // bridge reaches the matcher, the matcher finishes, and what that decides is written,
        // while the rings' memory, the link and the opinions are all still there.
        r.lastOpinions();
        // Nothing reads the rings any more: the helper's own mapping of them goes.
        r.bridge_mutex.lock();
        if (r.link) |l| l.readsRings(null);
        r.region = null;
        r.reader = null;
        r.letBridgeGo();
        if (r.ring_alias) |a| ring_map.unmap(a);
        r.ring_alias = null;
        if (r.signals_caught) process.releaseStopSignals();
        if (r.net_started) r.net.stop();
        r.net_started = false;
        if (r.handle) |h| h.deinit();
        r.handle = null;
        if (r.vm) |*v| v.deinit();
        r.vm = null;
        if (r.obs) |o| {
            o.deinit();
            r.gpa.destroy(o);
        }
        r.obs = null;
        if (r.hook_ready) r.hook.deinit();
        r.hook_ready = false;
        // Every source has stopped: each count ends with its final number.
        if (r.link) |l| l.destroy();
        r.link = null;
        if (r.opinions) |*o| o.close();
        r.opinions = null;
        if (r.store) |*s| s.deinit();
        r.store = null;
        if (r.sio) |*s| s.deinit();
        r.sio = null;
        if (r.matcher) |m| sys.destroyUnwritten(r.gpa, m);
        r.matcher = null;
        if (r.disk.fd >= 0) sys.close(r.disk.fd);
        r.vault.wipeAll();
        for (&r.secrets) |*s| s.wipe();
        if (r.pty) |*p| p.close();
        for ([_]*daemon.bounded_log.Log{ &r.console_log, &r.krun_log }) |l| l.close();
        if (r.signals) |*w| w.deinit();
        if (r.wake) |*w| w.deinit();
        if (r.held) |*l| l.release();
        r.gpa.destroy(r);
    }

    // --- Threads.

    fn sleepOrWake(r: *Runner, ms: u32) void {
        const w = if (r.wake) |*x| x else return sys.sleepMs(ms);
        var fds = [_]io.socket.PollFd{.{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 }};
        _ = io.socket.pollMany(&fds, @intCast(ms)) catch |err| switch (err) {
            error.PollFailed => sys.sleepMs(ms),
        };
    }

    /// Reads the names of the disk for the paths of its changes: all of them at the start, and
    /// again each time the observer lost track of them. While the guest runs, this thread rests
    /// nine times as long as it read, whatever is left to read: a guest that gives it more and more
    /// takes a tenth of a core at most.
    fn namesLoop(r: *Runner) void {
        const rest = 9;
        defer r.names_read.store(true, .release);
        const obs = r.obs orelse return;
        // With no memory for it, a path says what it lacks.
        var reader = observer.NameReader.init(r.gpa, obs, r.hook.guard()) catch return;
        defer reader.deinit();
        // What it read for and has not rested for yet: a sleep is a millisecond at least.
        var to_rest: u64 = 0;
        while (!r.stopping.load(.acquire)) {
            const began = sys.tryAwakeNs() catch return;
            const more = reader.step();
            if (r.guest_runs.load(.acquire)) to_rest +|= ((sys.tryAwakeNs() catch return) -| began) *| rest;
            const ms = to_rest / std.time.ns_per_ms;
            if (ms > 0) {
                r.sleepOrWake(std.math.cast(u32, @min(ms, std.math.maxInt(i32))) orelse return);
                to_rest -= ms * std.time.ns_per_ms;
            }
            if (more) continue;
            r.names_read.store(true, .release);
            r.hook.waitNames(&r.stopping);
        }
    }

    /// gvproxy started again when it ended by itself, and the computer paused when the store
    /// failed a copy or a flush.
    fn tickLoop(r: *Runner) void {
        var aged_at: ?u64 = null;
        while (!r.stopping.load(.acquire)) {
            r.sleepOrWake(r.opts.tick_ms);
            if (r.stopping.load(.acquire)) return;
            if (r.hook_ready) {
                r.hook.nudge();
                r.ageBlocks(&aged_at);
            }
            r.tick();
            // libkrun writes it, and never looks at how large it is.
            r.krun_log.hold();
            // With no lock of the runner's: a monitor that does not read is waited for, briefly.
            r.sayOwed();
        }
    }

    /// Tells the observer how long the computer ran since `last`, for the blocks that wait for a commit.
    /// Not while the guest has the hook's lock, which it may keep for as long as a copy takes: the next
    /// tick tells it then.
    fn ageBlocks(r: *Runner, last: *?u64) void {
        const obs = r.obs orelse return;
        const now = sys.tryAwakeNs() catch return;
        r.mutex.lock();
        const runs = switch (r.phase) {
            .booted => true,
            .waiting, .holding, .paused, .exited => false,
        };
        r.mutex.unlock();
        if (runs) {
            if (!r.hook.tryEnter()) return;
            defer r.hook.leave();
            obs.ageLoose(now -| (last.* orelse now));
        }
        last.* = now;
    }

    fn tick(r: *Runner) void {
        r.mutex.lock();
        defer r.mutex.unlock();
        r.restartGvproxy();
        r.pauseOnFault();
    }

    /// Says again what an engine that is there has not said it has (`owed`).
    fn sayOwed(r: *Runner) void {
        if (!r.serving) return;
        const now = sys.tryAwakeNs() catch return;
        r.owed_links.beatAt(&r.server, now, r.opts.owed_beat_ns);
        r.owed_asks.beatAt(&r.server, now, r.opts.owed_beat_ns);
        r.net.eachHeld(r, stillHeld, heldLooked);
    }

    /// A request held at this beat.
    fn stillHeld(r: *Runner, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16) void {
        const now = sys.tryAwakeNs() catch return;
        r.owed_asks.stillHeld(&r.server, fp, version, copies, now, r.opts.owed_beat_ns);
    }

    /// Every request held now was looked at.
    fn heldLooked(r: *Runner) void {
        r.owed_asks.looked(&r.server, sys.tryAwakeNs() catch return);
    }

    /// gvproxy that ended, started again (GvLease): with the newest of the policy the helper
    /// applies, the lease's, and a narrowing in force at the boundary whose apply timed out, and
    /// on a fresh lifeline when the one before ended. Epochs only grow, and a widening reaches
    /// the lease only once applied, so the newest of them is never wider than what the engine
    /// asked for last. The boundary takes it first, every time, so a widening left in force by
    /// a rollback that failed never comes back with gvproxy. While a narrowing that timed out
    /// still has connections leaving, or while the boundary refuses that policy, the network
    /// stays off, and the next tick tries again.
    fn restartGvproxy(r: *Runner) void {
        r.net.sweep();
        if (!r.net.gvproxyEnded() or r.network_ended) return;
        if (r.net.lingering() > 0) return;
        const applied = r.helper.applied;
        // In force at the boundary beyond the policy applied: a narrowing whose apply timed
        // out, never a widening the helper did not apply.
        const held = if (r.boundary_dirty) applied else r.net.in_force;
        // A lease that cannot be read restarts gvproxy with that policy, never one wider, and
        // drops secrets (fail-closed: none can be verified as still attached).
        const now = lease.read(r.dir()) catch lease.Lease{ .computer = r.opts.computer, .policy = held };
        const target = lease.newer(lease.newer(&applied, &now.policy), &held).*;
        r.reconcileSecrets(&now);
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        r.applyBoundary(&target, r.secretList(&list, null, null)) catch return;
        if (r.helper.apply(&target)) r.before = null;
        r.net.startGvproxy(&r.helper.applied, &now.policy);
    }

    pub fn pauseOnFault(r: *Runner) void {
        if (!r.hook_ready or !r.hook.pausedByFault()) return;
        switch (r.phase) {
            .booted => {
                const h = r.handle orelse return;
                r.reached.setPaused(true);
                r.vcpus_held.store(true, .release);
                h.pauseWait(pause_timeout_ms, null) catch {
                    r.vcpus_held.store(false, .release);
                    r.reached.setPaused(false);
                    return;
                };
                r.phase = .paused;
                r.unsure = false;
                // Its held requests end as at any pause, saying so. An answer keeps no lock of the
                // runner's: one that came before this let its request go, and one that comes after
                // finds no request, as with any hold that ended (`hold-sentence`).
                r.net.endHolds();
                r.tellUntold();
            },
            // Met by a change the guest had asked for before it was paused: libkrun does not stop
            // the disk's worker with the vCPUs.
            .paused => r.tellUntold(),
            .waiting, .holding, .exited => {},
        }
    }

    /// Tells the engine and the record of the hook's last disk fault, once: whichever comes first,
    /// the pause for it or a resume that finds it.
    pub fn tellUntold(r: *Runner) void {
        const n = r.hook.faults();
        if (n == r.faults_told) return;
        r.faults_told = n;
        if (r.serving) r.server.push(.paused_by_fault);
        if (r.link) |l| l.storageFault();
    }

    /// The report rings drained into the matcher, once the guest's kernel has laid them out.
    fn ringLoop(r: *Runner) void {
        while (!r.stopping.load(.acquire)) {
            r.sleepOrWake(20);
            if (r.stopping.load(.acquire)) break;
            r.bridge_mutex.lock();
            defer r.letBridgeGo();
            r.drainRingsAs(if (r.vcpus_held.load(.acquire)) .again else .timed);
            r.settleLocked();
        }
        // Once more as the machine stops: the guest's last reports, from the helper's own
        // mapping of the rings where there is one.
        r.drain();
    }

    /// At the end, once nothing writes to the rings or the disk: the rings drained, the bridge's
    /// facts given, then the matcher finished, so no report still in a ring or fact still held is
    /// settled without them, and every opinion that leaves written.
    fn lastOpinions(r: *Runner) void {
        if (!r.bridge_ready) return;
        if (r.obs) |obs| obs.finishLoose();
        r.bridge_mutex.lock();
        defer r.letBridgeGo();
        // The rings are read from the helper's own mapping, which stays until the end; with none,
        // only when the machine never ran, as `run` drops them when libkrun's loop ends.
        r.drainRingsLocked();
        r.bridge.finish();
        r.noteOpinions();
        const m = r.matcher orelse return;
        m.finish() catch {
            r.undecided += 1;
        };
        r.noteOpinions();
    }

    fn drain(r: *Runner) void {
        r.bridge_mutex.lock();
        defer r.letBridgeGo();
        r.drainLocked();
    }

    fn drainLocked(r: *Runner) void {
        r.drainRingsLocked();
        r.settleLocked();
    }

    /// The facts the rings were read for are given, and what the matcher decides is written.
    fn settleLocked(r: *Runner) void {
        r.bridge.flushFacts();
        r.noteOpinions();
    }

    fn drainRingsLocked(r: *Runner) void {
        r.drainRingsAs(.again);
    }

    /// Whether the guest had time to write what it reserved since the last drain that was `timed`:
    /// only then is a report still unwritten held against it (`Reader.counts_stalls`). A drain a
    /// commit, a connection or a checkpoint asks for may follow another at once.
    const Drained = enum { timed, again };

    /// Drains the rings while a drain fills its budget, `drain_slots` slots of each ring a
    /// time and at most `drain_batches` times: a burst is read whole, and a guest that writes
    /// without end holds `bridge_mutex` no longer than that. Under `bridge_mutex`.
    fn drainRingsAs(r: *Runner, how: Drained) void {
        // However it ends: a mark waits for what is read here, and for a time.
        defer if (r.link) |l| l.ringsRead(if (r.reader) |*reader| .of(reader) else null);
        const region = r.region orelse return if (r.rings_unread) r.bridge.ringsUnread() else r.bridge.ringsGone();
        if (r.reader == null) r.reader = ring_drain.Reader.init(region) catch return;
        const reader = if (r.reader) |*x| x else return;
        for (0..drain_batches) |i| {
            reader.counts_stalls = switch (how) {
                .timed => i == 0,
                .again => false,
            };
            const stops = r.bridge.drainRings(reader, region, drain_slots);
            const more = for (stops) |st| switch (st) {
                .budget => break true,
                .empty, .pieces_pending => {},
            } else false;
            if (!more) return;
        }
    }

    /// hvc0's bytes, escaped and budgeted, into `console.log`.
    fn consoleLoop(r: *Runner) void {
        const p = r.pty orelse return;
        const w = if (r.wake) |*x| x else return;
        const start_ns = sys.tryAwakeNs() catch return;
        var con = daemon.console.Console.init(start_ns);
        var in: [1024]u8 = undefined;
        var out: [64 * 1024]u8 = undefined;
        var fds = [_]io.socket.PollFd{
            .{ .fd = p.master, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!r.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, -1) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (ready == 0 or fds[0].revents == 0) continue;
            const n = c.read(p.master, &in, in.len);
            if (n <= 0) {
                // The terminal's other end is gone for now: nothing to read.
                sys.sleepMs(100);
                continue;
            }
            r.logConsole(&con, in[0..@intCast(n)], sys.tryAwakeNs() catch start_ns, &out);
        }
        // What the machine wrote last and nobody read yet, then its last line, whole or not: often
        // the one that says why it ended. The terminal holds a few KiB at most.
        for (0..console_last_reads) |_| {
            if (!(io.socket.pollReadable(p.master, 0) catch false)) break;
            const n = c.read(p.master, &in, in.len);
            if (n <= 0) break;
            r.logConsole(&con, in[0..@intCast(n)], sys.tryAwakeNs() catch start_ns, &out);
        }
        r.logConsole(&con, null, sys.tryAwakeNs() catch start_ns, &out);
    }

    /// The reads the console's loop makes once the machine ended, at most.
    const console_last_reads = 256;

    /// Hands `bytes` of the console on to its log, or, with none, its end.
    fn logConsole(r: *Runner, con: *daemon.console.Console, bytes: ?[]const u8, now: u64, out: *[64 * 1024]u8) void {
        var wr: std.Io.Writer = .fixed(out);
        (if (bytes) |b| con.feed(b, now, &wr) else con.end(now, &wr)) catch |err| switch (err) {
            // The buffer holds every line one read can end: what did not fit is dropped.
            error.WriteFailed => {},
        };
        r.console_log.write(wr.buffered());
    }

    fn signalLoop(r: *Runner) void {
        const w = if (r.signals) |*x| x else return;
        var fds = [_]io.socket.PollFd{.{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 }};
        while (!r.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, -1) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (ready == 0) continue;
            w.drain();
            if (r.stopping.load(.acquire)) return;
            r.mutex.lock();
            defer r.mutex.unlock();
            _ = r.stop();
        }
    }

    // --- Held requests, told to the engine.

    fn heldEvent(ctx: *anyopaque, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.serving) return;
        r.owed_asks.isHeld(&r.server, fp, version, copies, sys.tryAwakeNs() catch 0);
    }

    fn spentEvent(ctx: *anyopaque, key: boundary.hold.Key, gen: u32) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.serving) return;
        r.owed_asks.spent(&r.server, key, gen, sys.tryAwakeNs() catch 0);
    }

    fn endedEvent(ctx: *anyopaque, key: boundary.hold.Key, why: boundary.hold.Ended) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.serving) return;
        r.owed_asks.ended(&r.server, key, why, sys.tryAwakeNs() catch 0);
    }

    // --- Commands.

    fn command(ctx: *anyopaque, conn: *serve.Conn, cmd: *const control.Command) control.Reply {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .ping => return .ok,
            // The connection's server keeps it (`serve.Conn.replied`).
            .numbered => return .ok,
            .taken => |t| {
                r.owed_links.taken(t.n);
                r.owed_asks.taken(t.n);
                return .ok;
            },
            // The ports keep their own lock: a slow callback never holds up another command.
            .open_port => |o| {
                r.ports.open(o.port_id, o.link_url) catch return refused;
                return .ok;
            },
            .close_port => |k| {
                r.ports.close(k.port_id);
                r.reached.close(k.port_id);
                return .ok;
            },
            // An open asked of another generation reached this helper on the computer's socket:
            // it binds nothing (`GenFence` in the protocol model).
            .open_forward => |o| {
                if (o.helper_gen != r.opts.generation) {
                    r.reached.refuse(o.port_id);
                    return refused;
                }
                r.reached.open(o.port_id, .forward, o.guest_port, o.host_port) catch return refused;
                return .ok;
            },
            .open_preview => |o| {
                if (o.helper_gen != r.opts.generation) {
                    r.reached.refuse(o.port_id);
                    return refused;
                }
                r.reached.open(o.port_id, .preview, 0, o.host_port) catch return refused;
                return .ok;
            },
            .open_keyed_preview => |o| {
                if (o.helper_gen != r.opts.generation) {
                    r.reached.refuse(o.port_id);
                    return refused;
                }
                conn.preview_key = r.reached.openKeyedPreview(o.port_id, o.host_port) catch return refused;
                return .{ .preview_opened = .{ .key = &conn.preview_key } };
            },
            // The held-request table keeps its own lock: an answer never waits on a slow command,
            // and a request it releases goes on at once.
            .answer => |a| {
                r.net.answer(&a) catch |err| return switch (err) {
                    error.Refused => refused,
                    error.Failed => failed,
                };
                return .ok;
            },
            .ask_again => {
                // What no engine said it has. The ends come before the requests held now.
                const now = sys.tryAwakeNs() catch 0;
                r.owed_links.again(&r.server, now);
                r.owed_asks.again(&r.server, now);
                r.net.askAgain();
                r.ports.finishedAgain();
                // The engine came back: it learns the computer's listeners again too.
                r.reached.pushLast();
                return .ok;
            },
            .register_launch => |l| return r.registerLaunch(l.run, l.name, l.token),
            .checkpoint, .fork => {
                // One given up leaves its turn, and its connection, to others: the helper serves few
                // at once, and the disk may be busy for long.
                while (!r.disk_mutex.tryLock()) {
                    if (r.givenUp(conn, cmd)) return refused;
                    sys.sleepMs(disk_turn_ms);
                }
                defer r.disk_mutex.unlock();
                if (r.givenUp(conn, cmd)) return refused;
                return switch (cmd.*) {
                    .checkpoint => |k| r.checkpoint(k.id, conn.fd),
                    .fork => |f| r.fork(f.target_id, f.dest_dir, f.fork_id, conn.fd),
                    else => refused,
                };
            },
            else => {},
        }
        r.mutex.lock();
        defer r.mutex.unlock();
        if (r.givenUp(conn, cmd)) return refused;
        return r.decide(cmd);
    }

    /// Whether `cmd`, whose turn has come, is to be left undone: the engine gave it up and closed
    /// its connection, so a newer command may have been carried out before it, which it would undo.
    /// While its connection is open, no newer one that waited for its answer has been sent. Looked
    /// at under the lock it is carried out under: a newer one then waits for that lock.
    ///
    /// What only takes away is carried out all the same: a policy that narrows, at an epoch newer
    /// than the one applied; a secret deleted, for good; the stop of this helper; and a detach,
    /// unless the secret was attached at its epoch or a later one. What came at the very epoch applied
    /// takes back a change that failed, and an engine started since may have asked for that change
    /// again, and been told that it is applied.
    fn givenUp(r: *Runner, conn: *const serve.Conn, cmd: *const control.Command) bool {
        if (peerThere(conn.fd)) return false;
        return switch (cmd.*) {
            .pause, .@"resume", .attach_secret, .checkpoint, .fork => true,
            .apply_policy => |a| !a.narrowing or a.epoch <= r.helper.applied.epoch,
            .detach_secret => |d| if (r.findSecret(d.id)) |s| d.epoch != 0 and s.epoch >= d.epoch else false,
            .wipe_secret, .stop, .status, .status_why, .ping => false,
            // Decided before any lock.
            .open_port, .close_port, .open_forward, .open_preview, .open_keyed_preview, .answer, .ask_again, .numbered, .taken, .register_launch, .connect, .lifeline => false,
        };
    }

    /// Whether the other end of `fd` is still open. Bytes it sent are left where they are.
    fn peerThere(fd: Fd) bool {
        var b: [1]u8 = undefined;
        while (true) {
            const n = c.recv(fd, &b, 1, c.MSG.PEEK | c.MSG.DONTWAIT);
            if (n >= 0) return n > 0;
            switch (c.errno(n)) {
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            }
        }
    }

    const failed: control.Reply = .{ .err = .{ .code = .failed } };
    const refused: control.Reply = .{ .err = .{ .code = .refused } };

    fn decide(r: *Runner, cmd: *const control.Command) control.Reply {
        return switch (cmd.*) {
            .ping => .ok,
            .status => .{ .status = .{ .generation = r.opts.generation, .phase = r.phase, .policy_epoch = r.helper.applied.epoch } },
            .status_why => .{ .status = .{ .generation = r.opts.generation, .phase = r.phase, .policy_epoch = r.helper.applied.epoch, .fault = r.pausedFor() } },
            .apply_policy => |a| r.applyPolicy(&a),
            .attach_secret => |a| r.attachSecret(&a),
            .detach_secret => |d| r.detachSecret(d.id),
            .wipe_secret => |w| r.detachSecret(w.id),
            .pause => r.pause(),
            .@"resume" => r.unpause(),
            // Taken before the lock, by `command`.
            .open_port, .close_port, .open_forward, .open_preview, .open_keyed_preview, .answer, .ask_again, .numbered, .taken, .register_launch, .checkpoint, .fork => refused,
            .stop => if (r.stop()) .ok else failed,
            // Answered by `connect_fn` and `lifeline_fn`, never here.
            .connect, .lifeline => refused,
        };
    }

    /// The disk fault the computer is paused for, as `status_why` names it; empty when it is not
    /// paused, or for none.
    pub fn pausedFor(r: *const Runner) []const u8 {
        return switch (r.phase) {
            .paused => if (!r.hook_ready) "" else if (r.hook.faultWhy()) |why| @tagName(why) else "",
            .waiting, .holding, .booted, .exited => "",
        };
    }

    fn lifeline(ctx: *anyopaque) ?Fd {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        return r.takeLifelineFd();
    }

    fn connect(ctx: *anyopaque, port: u16) ?Fd {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (port != 22) return null;
        var buf: [io.socket.path_len_max + 1]u8 = undefined;
        const path = r.sockets().path(&buf, .ssh) catch return null;
        // A computer with no host key pinned, a fork at its first boot, has the guest's pinned
        // first, so the managed entry's strict check passes; one pinned is never read again.
        r.ssh_pin_mutex.lock();
        ssh_mod.ensureKnownHosts(r.dir(), r.opts.computer, path);
        r.ssh_pin_mutex.unlock();
        return io.socket.connect(path) catch null;
    }

    /// A policy the boundary failed to apply: the helper still applies the one before, so a
    /// retry applies it again. A narrowing whose cut connections did not leave ends the network.
    fn boundaryFailed(r: *Runner, err: net_mod.Net.ApplyError) control.Reply {
        switch (err) {
            error.TimedOut => r.net.killGvproxy(),
            error.OutOfMemory, error.Failed => {},
            error.Refused => return refused,
        }
        return failed;
    }

    /// A widening that failed, at the boundary or because gvproxy did not start for it: the boundary
    /// takes the policy the helper applies back, so it reads and reaches nothing the widening would
    /// have added, and the network stays up, or starts again with that policy at the next tick.
    /// When that fails too the network is ended, as for a narrowing, and the boundary marked dirty:
    /// gvproxy starts again only once it took the policy applied back.
    fn wideningFailed(r: *Runner, err: net_mod.Net.ApplyError, list: []const net_mod.Secret) control.Reply {
        switch (err) {
            // Refused before it was in force: there is nothing to take back.
            error.Refused => return refused,
            error.TimedOut, error.OutOfMemory, error.Failed => {},
        }
        r.boundary_dirty = true;
        const applied = r.helper.applied;
        r.applyBoundary(&applied, list) catch r.net.killGvproxy();
        return failed;
    }

    fn applyPolicy(r: *Runner, a: *const control.ApplyPolicy) control.Reply {
        const p = a.policy() orelse return .{ .err = .{ .code = .bad_command } };
        // Nothing is narrower than a network that ended, and none is opened again.
        if (r.network_ended) return if (a.narrowing) .ok else failed;
        // An older narrowing is in the newer policy applied already; an older widening is not,
        // and is never answered as if it were.
        if (p.epoch < r.helper.applied.epoch) return if (a.narrowing) .ok else failed;
        if (p.epoch == r.helper.applied.epoch) return r.applyAtEpochApplied(&p, a.narrowing);
        // The boundary first: every connection the policy no longer allows is cut before the
        // helper says it applies it (ConnsCut). Until then the helper applies the one before.
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        const secrets = r.secretList(&list, null, null);
        r.applyBoundary(&p, secrets) catch |err| {
            return if (a.narrowing) r.boundaryFailed(err) else r.wideningFailed(err, secrets);
        };
        const before = r.helper.applied;
        var gv_applied = before;
        r.net.applyGvproxy(&gv_applied, &p) catch {
            r.sayLine("gvproxy did not start for policy {d}; the last program not started had error {d}: it is started again at the next tick", .{ p.epoch, daemon.spawn.lastRefusal() });
            r.net.killGvproxy();
            // Told failed, a widening is in force nowhere: gvproxy starts again with the policy
            // before it. A narrowing is applied all the same.
            if (!a.narrowing) return r.wideningFailed(error.Failed, secrets);
            _ = r.helper.apply(&p);
            r.before = null;
            return failed;
        };
        _ = r.helper.apply(&p);
        r.before = if (a.narrowing) null else before;
        return .ok;
    }

    /// A policy at the epoch the helper applies: a repeat when it says the same, answered ok.
    /// With another payload, the engine and the helper disagree on what that epoch holds, so
    /// the helper applies only what both let through and read (never wider than either, never
    /// a host read that the policy applied does not read), and answers ok only when that is
    /// the policy sent. Whatever it takes away is cut as a narrowing is, and gvproxy, which
    /// takes a policy only at a newer epoch, starts again with it.
    ///
    /// The policy applied before the widening of that epoch is the engine taking the widening back:
    /// it is applied as it is. What both let through would keep the holds and denies that came with
    /// the widening, as an extension's do.
    fn applyAtEpochApplied(r: *Runner, p: *const lease.Policy, narrowing: bool) control.Reply {
        const applied = r.helper.applied;
        if (lease.samePayload(&applied, p)) return .ok;
        const back = narrowing and if (r.before) |*b| lease.samePayload(b, p) else false;
        const both = if (back) p.* else lease.narrowest(&applied, p);
        if (!lease.samePayload(&both, &applied)) {
            var list: [lease.secrets_max]net_mod.Secret = undefined;
            r.applyBoundary(&both, r.secretList(&list, null, null)) catch |err| return r.boundaryFailed(err);
            r.helper.applied = both;
            r.before = null;
            r.net.killGvproxy();
        }
        return if (lease.samePayload(&both, p)) .ok else failed;
    }

    /// The secrets attached, `skip` left out and `extra` added: what the boundary is told.
    fn secretList(r: *Runner, out: *[lease.secrets_max]net_mod.Secret, skip: ?u64, extra: ?net_mod.Secret) []const net_mod.Secret {
        var n: usize = 0;
        for (&r.secrets) |*s| {
            if (s.id == 0) continue;
            if (skip) |id| {
                if (s.id == id) continue;
            }
            const value = r.vault.get(&r.attached, s.id) orelse continue;
            out[n] = .{ .id = s.id, .name = s.name(), .placeholder = s.placeholder(), .value = value, .hosts = s.hostSlice() };
            n += 1;
        }
        if (extra) |e| {
            out[n] = e;
            n += 1;
        }
        return out[0..n];
    }

    /// Tells the boundary the secrets of `list` under the policy in force there now, or under
    /// the policy applied when the one in force is a widening the helper never applied.
    fn applySecrets(r: *Runner, list: []const net_mod.Secret) net_mod.Net.ApplyError!void {
        const policy = if (r.boundary_dirty) r.helper.applied else r.net.in_force;
        return r.applyBoundary(&policy, list);
    }

    /// Tells the boundary `policy` and `list`, and notes which secrets its configuration in force
    /// holds: `list`'s, once applied or in force with its cut connections still leaving. Once
    /// in force, the boundary holds a policy the helper chose, and is no longer dirty.
    fn applyBoundary(r: *Runner, policy: *const lease.Policy, list: []const net_mod.Secret) net_mod.Net.ApplyError!void {
        r.net.applyBoundary(policy, list) catch |err| {
            switch (err) {
                error.TimedOut => {
                    // Record any secret that was in the boundary before this timed-out apply and
                    // was dropped by `list`, so a subsequent `detach_secret` / `wipe_secret` does
                    // not answer `.ok` while cut connections for it are still leaving.
                    for (r.boundary_ids[0..r.boundary_count]) |old_id| {
                        if (old_id == 0) continue;
                        const kept = for (list) |sec| {
                            if (sec.id == old_id) break true;
                        } else false;
                        if (!kept) r.markDetaching(old_id);
                    }
                    r.noteBoundary(list);
                    r.boundary_dirty = false;
                },
                error.OutOfMemory, error.Refused, error.Failed => {},
            }
            return err;
        };
        r.noteBoundary(list);
        r.clearDetaching();
        r.boundary_dirty = false;
    }

    fn noteBoundary(r: *Runner, list: []const net_mod.Secret) void {
        for (list, 0..) |sec, i| r.boundary_ids[i] = sec.id;
        for (r.boundary_ids[list.len..]) |*id| id.* = 0;
        r.boundary_count = list.len;
    }

    /// Whether the boundary's configuration in force holds secret `id`.
    fn boundaryHolds(r: *const Runner, id: u64) bool {
        return std.mem.indexOfScalar(u64, r.boundary_ids[0..r.boundary_count], id) != null;
    }

    fn markDetaching(r: *Runner, id: u64) void {
        if (id == 0 or r.isDetaching(id)) return;
        if (r.detaching_count < r.detaching_ids.len) {
            r.detaching_ids[r.detaching_count] = id;
            r.detaching_count += 1;
        } else {
            r.detaching_overflow = true;
        }
    }

    fn isDetaching(r: *const Runner, id: u64) bool {
        if (id == 0) return false;
        if (r.detaching_overflow) return true;
        return std.mem.indexOfScalar(u64, r.detaching_ids[0..r.detaching_count], id) != null;
    }

    fn clearDetaching(r: *Runner) void {
        r.detaching_ids = @splat(0);
        r.detaching_count = 0;
        r.detaching_overflow = false;
    }

    /// The hosts of `a` that are also in `b`, in `a`'s order.
    fn intersectHosts(a: *const lease.Hosts, b: *const lease.Hosts) lease.Hosts {
        var out: lease.Hosts = .{};
        var i: usize = 0;
        while (i < a.len) : (i += 1) {
            const h = a.get(i);
            if (!b.contains(h)) continue;
            @memcpy(out.names[out.len][0..h.len], h);
            out.lens[out.len] = @intCast(h.len);
            out.len += 1;
        }
        return out;
    }

    /// Drops and wipes every secret held by the helper that `l` no longer attaches.
    fn reconcileSecrets(r: *Runner, l: *const lease.Lease) void {
        var dropped = false;
        var i: usize = 0;
        while (i < r.attached.secret_count) {
            const id = r.attached.secrets[i];
            if (l.attaches(id)) {
                i += 1;
                continue;
            }
            r.attached.secret_count -= 1;
            r.attached.secrets[i] = r.attached.secrets[r.attached.secret_count];
            r.attached.secrets[r.attached.secret_count] = 0;
            dropped = true;
        }
        if (r.vault.retain(&r.attached) > 0) dropped = true;
        for (&r.secrets) |*s| {
            if (s.id == 0 or l.attaches(s.id)) continue;
            s.wipe();
            s.* = .{};
            dropped = true;
        }
        if (dropped) r.syncEnv();
    }

    fn findSecret(r: *Runner, id: u64) ?*Secret {
        for (&r.secrets) |*s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// A secret attached, or its value/hosts replaced: the boundary takes it first, and only then
    /// does the helper overwrite the slot in place (wiping its old bytes) with a single `syncEnv`.
    /// When an in-place replacement hits `error.TimedOut`, the boundary has already installed `a`,
    /// so the helper immediately updates `r.vault` to the new value (wiping the stale one) and
    /// narrows `slot.hosts` to the intersection of old and new hosts — preventing a subsequent
    /// `restartGvproxy`, `applyPolicy`, or `attachSecret` from rolling back to a stale value,
    /// re-allowing a revoked host, or persisting an unacknowledged host widening.
    fn attachSecret(r: *Runner, a: *const control.AttachSecret) control.Reply {
        if (a.value.len > daemon.secrets.value_max) return .{ .err = .{ .code = .bad_command } };
        const slot = r.findSecret(a.id) orelse r.findSecret(0) orelse return refused;
        const replacing = slot.id != 0;
        if (!replacing and r.attached.secret_count >= lease.secrets_max) return refused;
        var s: Secret = .{ .id = a.id, .epoch = a.epoch };
        defer s.wipe();
        for (a.hosts) |h| s.hosts.add(h) catch return .{ .err = .{ .code = .bad_command } };
        @memcpy(s.name_buf[0..a.name.len], a.name);
        s.name_len = a.name.len;
        if (a.env_var.len > 0) {
            @memcpy(s.env_var_buf[0..a.env_var.len], a.env_var);
            s.env_var_len = a.env_var.len;
        }
        if (a.placeholder.len > 0) {
            @memcpy(s.placeholder_buf[0..a.placeholder.len], a.placeholder);
            s.placeholder_len = a.placeholder.len;
        } else {
            // One width for every id: no placeholder is part of another.
            var hex: [16]u8 = undefined;
            lease.hex16(&hex, a.id);
            const ph = std.fmt.bufPrint(&s.placeholder_buf, "ravine-secret-{s}", .{hex}) catch return failed;
            s.placeholder_len = ph.len;
        }
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        const extra: net_mod.Secret = .{ .id = a.id, .name = s.name(), .placeholder = s.placeholder(), .value = a.value, .hosts = s.hostSlice() };
        r.applySecrets(r.secretList(&list, a.id, extra)) catch |err| {
            switch (err) {
                error.TimedOut => if (replacing) {
                    if (r.vault.put(&r.attached, a.id, a.value, daemon.secrets.digestOf(a.value))) {
                        const kept_hosts = intersectHosts(&s.hosts, &slot.hosts);
                        slot.wipe();
                        slot.* = s;
                        slot.hosts = kept_hosts;
                        r.syncEnv();
                    } else |put_err| switch (put_err) {
                        error.NotAttached, error.DigestMismatch, error.Full, error.TooLong => _ = r.forget(a.id),
                    }
                },
                error.OutOfMemory, error.Refused, error.Failed => {},
            }
            return r.boundaryFailed(err);
        };
        if (!replacing) {
            r.attached.secrets[r.attached.secret_count] = a.id;
            r.attached.secret_count += 1;
        }
        r.vault.put(&r.attached, a.id, a.value, daemon.secrets.digestOf(a.value)) catch {
            // The vault keeps what it held: the boundary goes back to the secrets the helper holds.
            if (!replacing) {
                r.attached.secret_count -= 1;
                r.attached.secrets[r.attached.secret_count] = 0;
            }
            var again: [lease.secrets_max]net_mod.Secret = undefined;
            r.applySecrets(r.secretList(&again, null, null)) catch |err| return r.boundaryFailed(err);
            return failed;
        };
        slot.wipe();
        slot.* = s;
        r.syncEnv();
        return .ok;
    }

    /// Publishes attached placeholder env vars (`ENV_VAR=ravine-secret-<16hex>\n`) on the `env` socket (`B2`).
    /// Never writes or touches real secret values.
    fn syncEnv(r: *Runner) void {
        if (!r.env_running) return;
        var out: [net_mod.env_text_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        for (&r.secrets) |*s| {
            if (s.id == 0 or s.env_var_len == 0 or s.placeholder_len == 0) continue;
            w.print("{s}={s}\n", .{ s.envVar(), s.placeholder() }) catch break;
        }
        r.env_server.set(w.buffered());
    }

    /// Drops secret `id` from the lease the vault holds values for, and wipes its value and its
    /// labels. False when it was not attached.
    fn forget(r: *Runner, id: u64) bool {
        var found = false;
        var i: usize = 0;
        while (i < r.attached.secret_count) {
            if (r.attached.secrets[i] != id) {
                i += 1;
                continue;
            }
            r.attached.secret_count -= 1;
            r.attached.secrets[i] = r.attached.secrets[r.attached.secret_count];
            r.attached.secrets[r.attached.secret_count] = 0;
            found = true;
        }
        _ = r.vault.retain(&r.attached);
        if (r.findSecret(id)) |s| {
            s.wipe();
            s.* = .{};
        }
        r.syncEnv();
        return found;
    }

    /// A secret detached or wiped: the boundary drops it first, cutting every connection that
    /// held its value, and only then does the helper acknowledge it. On `TimedOut`, the boundary
    /// already installed the configuration without `id`, so the helper forgets and wipes `id`
    /// immediately (preventing a subsequent `restartGvproxy` or `applyPolicy` from resurrecting
    /// it) while keeping `id` in `detaching_ids` so retries still wait for cut connections to
    /// leave before returning `.ok`.
    fn detachSecret(r: *Runner, id: u64) control.Reply {
        if (r.findSecret(id) == null and !r.boundaryHolds(id) and !r.isDetaching(id)) return .ok;
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        r.applySecrets(r.secretList(&list, id, null)) catch |err| {
            switch (err) {
                error.TimedOut => {
                    r.markDetaching(id);
                    _ = r.forget(id);
                },
                error.OutOfMemory, error.Refused, error.Failed => {},
            }
            return r.boundaryFailed(err);
        };
        _ = r.forget(id);
        return .ok;
    }

    fn pause(r: *Runner) control.Reply {
        const h = r.handle orelse return failed;
        switch (r.phase) {
            .paused => return .ok,
            .booted => {},
            .waiting, .holding, .exited => return refused,
        }
        // Connections through the computer's ports end before it is paused, and none is taken
        // while it is.
        r.reached.setPaused(true);
        r.vcpus_held.store(true, .release);
        h.pauseWait(pause_timeout_ms, null) catch {
            r.vcpus_held.store(false, .release);
            r.reached.setPaused(false);
            return failed;
        };
        r.phase = .paused;
        r.unsure = false;
        // A paused computer's held requests end, saying so; their asks stay open.
        r.net.endHolds();
        // Another thread that has the bridge drains the rings itself, or their loop does next.
        if (r.bridge_mutex.tryLock()) {
            defer r.letBridgeGo();
            r.drainLocked();
        }
        return .ok;
    }

    fn unpause(r: *Runner) control.Reply {
        const h = r.handle orelse return failed;
        switch (r.phase) {
            // Not known to run, it is asked again: an answer never rests on what is supposed.
            .booted => if (!r.unsure) return .ok,
            .paused => {},
            .waiting, .holding, .exited => return refused,
        }
        // The guest may write before the resume is answered: that change ends the fault the computer
        // was paused for, and a fault it meets is a new one, for the next tick.
        // What it was paused for is told first, when no tick came since.
        if (r.hook_ready) {
            r.hook.beginResume();
            r.tellUntold();
        }
        const began = sys.tryAwakeNs() catch 0;
        var diag: krun.Diag = .{};
        const how: Resumed = if (h.resumeWait(pause_timeout_ms, &diag)) .done else |err| switch (err) {
            error.ResumeLate => .late,
            error.Withdrawn, error.FeatureDisabled => .refused,
            error.Failed, error.LeftRunning => if (r.opts.resume_failure_is_refusal) .refused else .unknown,
        };
        const took_ms = ((sys.tryAwakeNs() catch began) -| began) / std.time.ns_per_ms;
        switch (how) {
            .refused => {
                if (r.hook_ready) r.hook.stayPaused();
                r.phase = .paused;
                r.unsure = false;
                r.vcpus_held.store(true, .release);
                r.reached.setPaused(true);
                return failed;
            },
            .done => {},
            .late => r.sayLine("the computer runs again, late: {s} (the resume took {d} ms in all)", .{ diag.message(), took_ms }),
            .unknown => r.sayLine("the resume failed after {d} ms, and nothing says whether the computer runs: it counts as running ({s})", .{ took_ms, diag.message() }),
        }
        if (r.hook_ready) r.hook.unpause();
        r.phase = .booted;
        r.unsure = switch (how) {
            .unknown => true,
            .done, .late, .refused => false,
        };
        r.vcpus_held.store(false, .release);
        // One that goes on only to shut down takes no new connection either.
        r.reached.setPaused(r.network_ended);
        return if (r.unsure) failed else .ok;
    }

    /// How a resume ended.
    const Resumed = enum {
        /// Every vCPU runs.
        done,
        /// Some run, and the others as each answers.
        late,
        /// None runs, and none will.
        refused,
        /// It failed, and some may run.
        unknown,
    };

    /// Checkpoint `id`, asked for on connection `asker`. The guest's change in flight is waited for,
    /// and the engine may give the checkpoint up meanwhile: it is in no list of its own then, and
    /// is not made. Nor is it once the helper ends.
    fn checkpoint(r: *Runner, id: u64, asker: Fd) control.Reply {
        if (!r.hook_ready or !r.bridge_ready) return failed;
        const Waiting = struct {
            r: *Runner,
            asker: Fd,

            fn wanted(w: @This()) bool {
                return !w.r.stopping.load(.acquire) and peerThere(w.asker);
            }
        };
        const made = r.hook.takeMomentIf(id, Waiting{ .r = r, .asker = asker }, Waiting.wanted) catch |err| return switch (err) {
            // Asked again by an engine that did not hear of it: the same request, the same answer.
            error.Stale => if (r.holdsCheckpoint(id)) .ok else failed,
            else => failed,
        };
        if (!made) return refused;
        // Only of a moment made: a mark says that the lines from before its checkpoint have come.
        if (r.link) |l| l.diskAt(id);
        var out: [storage.delta.moments_max]u64 = undefined;
        const taken = r.hook.flushDisk(&out) catch return failed;
        if (std.mem.indexOfScalar(u64, taken, id) == null) return failed;
        r.drain();
        r.bridge_mutex.lock();
        defer r.letBridgeGo();
        r.bridge.flushFacts();
        // With no boundary to ask, no connection is known to begin after this.
        r.bridge.checkpoint(if (r.net.shared) |s| s.lastNumber() else std.math.maxInt(u64));
        return .ok;
    }

    /// Whether checkpoint `id` was taken and is durable in `st`, with the write hook held: no
    /// flush of `disk.raw` failed (`disk_unsure`), `id` is not waiting on a `flushDisk`
    /// (`moments`), and the chain holds its delta or its base once thinned.
    fn checkpointTaken(st: *const storage.Store, id: u64) storage.chain.ChainError!bool {
        if (st.disk_unsure or std.mem.indexOfScalar(u64, st.moments[0..st.moment_count], id) != null) return false;
        const chain = try storage.chain.Chain.load(st.s);
        return std.mem.indexOfScalar(u64, chain.deltaIds(), id) != null or
            std.mem.indexOfScalar(u64, chain.baseIds(), id) != null;
    }

    /// Whether checkpoint `id` was made and is on the disk: it is in the chain, and no flush that was
    /// to take it is still to come or failed. The disk's turn is held.
    fn holdsCheckpoint(r: *Runner, id: u64) bool {
        const store = if (r.store) |*s| s else return false;
        r.hook.enter();
        defer r.hook.leave();
        return checkpointTaken(store, id) catch return false;
    }

    fn fork(r: *Runner, target_id: u64, dest_dir: []const u8, fork_id: u64, asker: Fd) control.Reply {
        r.forkInto(target_id, dest_dir, if (fork_id != 0) fork_id else target_id, asker) catch |err| return switch (err) {
            error.Refused => refused,
            error.Failed => failed,
        };
        return .ok;
    }

    /// Makes the disk of fork `fork_id` in this computer's folder. The write hook's lock is held for
    /// the clone alone: the rest takes as long as the whole disk takes to read, and the guest's writes
    /// go on beside it (`storage.fork.begin`). The caller holds `disk_mutex`, so the store lists the
    /// same checkpoints all along. Returns whether nobody can vouch for the log of that checkpoint
    /// (`storage.journal_place.doubted`), which the fork then says at its first start.
    fn makeFork(r: *Runner, target_id: u64, fork_id: u64, asker: Fd) error{ Refused, Failed }!bool {
        const st = if (r.store) |*s| s else return error.Failed;
        var line: [storage.fork.log_line_max]u8 = undefined;
        var said: std.Io.Writer = .fixed(&line);
        defer daemon.logLine(r.dir(), said.buffered());
        var doubted = false;
        var job = job: {
            r.hook.enter();
            defer r.hook.leave();
            // Only a checkpoint taken and durable: neither unsure nor awaiting `flushDisk`.
            const known = checkpointTaken(st, target_id) catch return error.Failed;
            if (!known) return error.Refused;
            doubted = storage.journal_place.doubted(st.s, target_id);
            break :job storage.fork.begin(st, .{ .checkpoint = target_id }, fork_id, &login_token_prefixes, &said) catch return error.Failed;
        };
        while (!job.isMade()) {
            if (!peerThere(asker)) {
                job.abandon(st) catch return error.Failed;
                return error.Refused;
            }
            job.advance(st) catch return error.Failed;
        }
        return doubted;
    }

    /// Forks checkpoint `target_id` into `dest_dir`: its disk, scrubbed of logins, and the
    /// token that makes the fork's SSH host keys its own. The token is in place before the disk,
    /// so a disk in `dest_dir` never boots as its parent; anything that fails takes back what it
    /// put there, and `dest_dir` itself once empty. So does a fork given up, whose connection
    /// `asker` closed: nobody waits for its disk any more.
    fn forkInto(r: *Runner, target_id: u64, dest_dir: []const u8, fork_id: u64, asker: Fd) error{ Refused, Failed }!void {
        if (!r.hook_ready) return error.Failed;
        var db: sys.PathBuf = undefined;
        const dest = sys.pathZ(&db, "{s}", .{dest_dir}) catch return error.Refused;
        var dd: sys.PathBuf = undefined;
        const dest_disk = sys.pathZ(&dd, "{s}/{s}", .{ dest_dir, storage.chain.disk_name }) catch return error.Refused;
        var tb: sys.PathBuf = undefined;
        const dest_token = sys.pathZ(&tb, "{s}/fork.token", .{dest_dir}) catch return error.Refused;
        // Never over a disk that is there.
        if (sys.stat(dest_disk)) |_| return error.Refused else |err| switch (err) {
            error.NotFound => {},
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.Failed,
        }
        var made_dir = true;
        // The engine makes the folder before it asks for the fork: one already there counts as
        // made here, so that a fork that fails leaves no empty folder behind.
        sys.mkdirPrivate(dest) catch |err| switch (err) {
            error.WriteFailed => made_dir = false,
        };
        var moved = false;
        errdefer if (!moved and made_dir) sys.rmdir(dest) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        const doubted = try r.makeFork(target_id, fork_id, asker);
        var fb: [storage.io.name_max]u8 = undefined;
        var src_buf: sys.PathBuf = undefined;
        const made = r.pathIn(&src_buf, storage.chain.fork_raw(&fb, fork_id)) catch return error.Failed;
        // Left for the next start's cleanup when it cannot go now: an unrecorded fork is
        // removed then.
        errdefer if (!moved) sys.unlink(made) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        var raw: [8]u8 = undefined;
        sys.randomBytes(&raw) catch return error.Failed;
        var token: [17]u8 = undefined;
        lease.hex16(token[0..16], std.mem.readInt(u64, &raw, .little));
        token[16] = '\n';
        sys.writeFileAtomic(dest, "fork.token", &token) catch return error.Failed;
        errdefer if (!moved) sys.unlink(dest_token) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        var pb: sys.PathBuf = undefined;
        const dest_place = sys.pathZ(&pb, "{s}/{s}", .{ dest_dir, storage.chain.journal_place }) catch return error.Refused;
        if (doubted) sys.writeFileAtomic(dest, storage.chain.journal_place, storage.journal_place.forked_unfollowed) catch return error.Failed;
        errdefer if (!moved and doubted) sys.unlink(dest_place) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        sys.rename(made, dest_disk) catch return error.Failed;
        moved = true;
        r.flush_dir(dest) catch return error.Failed;
        r.flush_dir(r.dir()) catch return error.Failed;
    }
};

/// A locally administered, unicast MAC address of the computer: `5a:94` and the low four bytes
/// of its id.
pub fn macOf(computer: u64) [6]u8 {
    var mac: [6]u8 = .{ 0x5a, 0x94, 0, 0, 0, 0 };
    std.mem.writeInt(u32, mac[2..6], @truncate(computer), .big);
    return mac;
}

/// How `ravine-helper run` ended.
pub const Outcome = enum {
    /// The lease did not name it: nothing booted.
    not_named,
    stopped,
    failed,
};

/// `ravine-helper run`: claims, starts and runs computer `opts.computer` on `lib`.
pub fn main(gpa: std.mem.Allocator, lib: *krun.Lib, opts: Options) !Outcome {
    const r = try Runner.create(gpa, lib, opts);
    defer r.deinit();
    switch (try r.claim()) {
        .not_named => return .not_named,
        .boot => {},
    }
    try r.start();
    try r.catchSignals();
    return switch (r.run()) {
        .stopped => .stopped,
        .failed => .failed,
    };
}

const testing = std.testing;

test "a computer's MAC address is locally administered, unicast, and its own" {
    const a = macOf(0x0123456789abcdef);
    try testing.expectEqual([6]u8{ 0x5a, 0x94, 0x89, 0xab, 0xcd, 0xef }, a);
    try testing.expect(a[0] & 0x02 != 0);
    try testing.expect(a[0] & 0x01 == 0);
    try testing.expect(!std.mem.eql(u8, &a, &macOf(0x0123456789abcdee)));
}

test "defaultRoots resolves to a readable system CA bundle on this host and respects Linux candidate order" {
    const path = defaultRoots();
    var buf: sys.PathBuf = undefined;
    const z = try sys.pathZ(&buf, "{s}", .{path});
    try testing.expect(process.libraryAt(z));
    if (!sys.is_darwin) {
        try testing.expectEqualStrings("/etc/pki/tls/certs/ca-bundle.crt", defaultRootsWith(struct {
            fn onlyRhel(p: [:0]const u8) bool {
                return std.mem.eql(u8, p, "/etc/pki/tls/certs/ca-bundle.crt");
            }
        }.onlyRhel));
        try testing.expectEqualStrings("/etc/ssl/certs/ca-certificates.crt", defaultRootsWith(struct {
            fn none(_: [:0]const u8) bool {
                return false;
            }
        }.none));
    }
}

test {
    _ = ring_map;
    _ = mac_roots;
    _ = ssh_mod;
    _ = net_mod;
    _ = signin_mod;
    _ = ports_mod;
    _ = record_mod;
}
