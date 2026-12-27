//! The helper driver: the driver that carries out every effect with the helpers of the Mac
//! (`computers-linux-main-on-a-mac`), and of a Linux host (`linux-server-host`). It sets up each
//! computer's folder, its disk and its lease, launches the computer's `ravine-helper` (as its
//! own child, `helper_daemon.spawn`, on a Mac as a launchd job, or on a Linux host in a systemd
//! scope of its own), talks to it
//! over its control socket (`{data}/h/<hex16>.sock`), takes checkpoints, restores and forks with
//! the storage of a stopped computer, writes the managed SSH entries, and opens sign-in links in
//! the browser.
//!
//! - **The engine never waits.** `issue` copies what the effect needs out of the engine's state
//!   (`EngineView`), on the engine's thread and only while `issue` runs, then hands the job to a
//!   worker thread and returns. A secret's value is copied into the job and wiped from it once
//!   the job ends, however it ends.
//! - **One effect, one request.** An effect issued again while its job is queued or under way is
//!   the same request: it is not queued twice. A job run again after a restart finds its work
//!   done and answers the same: a lease that already names the generation and a helper that
//!   reports it booted, a disk already cloned, a checkpoint already in the chain, a swap whose
//!   effect the lease already holds.
//! - **One computer at a time.** Jobs that write a computer's lease or touch its folder hold the
//!   computer's lock, so two workers never write one lease from two reads of it.
//! - **A helper is running while it holds its lock.** Whether a command can reach a helper is
//!   asked of its socket; whether a helper is gone is asked of its lock, never of a socket that
//!   refused or a process that ended.
//! - **A helper is not always this engine's child.** One outlives the engine that started it,
//!   whatever the launch mode. So its lifeline is asked of it whenever the driver holds none, and
//!   one wanted gone that will not stop is killed as the process behind its own socket (`peer`),
//!   never by a pid remembered.
//! - **A change told failed is in force nowhere.** A helper may apply a widening, or hold a secret, that
//!   the driver tells failed: its answer was lost, or its lease could not be written. The driver
//!   takes it back (`takeBack`, `takeSecretBack`), and asks again until the helper confirms, with the
//!   computer's network off meanwhile. An engine that starts looks at the number each helper it adopts
//!   applies: past the lease's, it takes that back too.
//! - **What a helper says unasked** (`link_requested`, `port_finished`) reaches the sink from
//!   whichever connection it comes on. The monitor keeps one connection to each running helper,
//!   opened with `ping`, and probes each helper's lock: once it is free, the helper's exit reaches
//!   the sink as `computer_exited`. A helper the driver stops itself is no longer watched first:
//!   its end is the stop's result. What a helper says once, a link, a request held for you, a yes
//!   spent or the end of a hold, it says with a number and again until it is told `taken`
//!   (`helper_runner.owed`), which it is once the engine has it in its log: a full sink, a start not
//!   done yet or a crash loses none.
//! - **A port whose sign-in is done is let go.** Its helper holds it until it is closed. The monitor
//!   has it closed once the engine has the sign-in's end in its log, and asks again on the next
//!   connection for a close that was not answered (`Watched.finished`). The next sign-in finds the
//!   port free.
//! - **An import has a thread of its own.** Copying a folder from the Mac into a computer can take
//!   minutes: imports run on the import threads, never on the workers that carry every
//!   computer's stops, revokes and detaches. There is one import thread for each computer the
//!   engine can hold, and the core runs one operation at a time on a computer, so the import of
//!   one computer never waits for another's. An import takes no such lock: the core holds its
//!   computer, so nothing else touches the computer's folder while it runs, and its journal
//!   (`{computer}/imports/`) is its own.
//! - **An import not run gives up.** An import may be one the engine issued again after it
//!   started, whose earlier issue may have placed it: one the driver cannot hand to an import
//!   thread, or whose computer's folder it cannot name, ends `gave_up`, never `failed`.
//! - **Teardown.** `attach(null)` stops and joins every worker, the import threads and the
//!   monitor before it returns: no call into the sink can race the engine freeing it. An import
//!   under way kills its ssh and ends without a result. Jobs still queued are dropped, their
//!   secrets wiped: the engine issues them again when it starts.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const ssh = @import("ssh");
const signin = @import("signin");
const recipes = @import("recipes");
const driver_mod = @import("driver.zig");
const base_image = @import("base_image.zig");
const peer = @import("peer.zig");
const unfinished = @import("unfinished.zig");
/// The copy of a file or folder of the Mac into a computer (`files-imported-from-your-mac`).
pub const import = @import("import/import.zig");

const core = engine.core;
const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const c = std.c;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const control = helper_daemon.control;
const control_json = helper_daemon.control_json;
const launchd = helper_daemon.launchd;
const systemd = helper_daemon.systemd;
const spawn = helper_daemon.spawn;

const EffectRow = driver_mod.EffectRow;
const Sink = driver_mod.Sink;
const EngineView = driver_mod.EngineView;
const Outcome = core.effects.DriverOutcome;
const Lease = lease_mod.Lease;

/// How a helper is started.
pub const LaunchMode = enum {
    /// A child of the engine (`helper_daemon.spawn`), which holds the write end of the helper's
    /// lifeline: a Mac's unless launchd is asked for, and a Linux host's whose systemd gives the
    /// user no scope. On Linux the kernel ends the helper with the engine. On a Mac nothing does:
    /// it runs on, and the engine started next takes it back as it does a launchd job, by its lock
    /// and its control socket.
    direct,
    /// A launchd job of the user's GUI domain, from a plist in the computer's folder: a Mac's.
    launchd,
    /// A transient scope of the user's systemd, one for each computer (`helper_daemon.systemd`):
    /// a Linux host's. The helper is no child of the engine and in no control group of its
    /// service, so it outlives the engine as a launchd job does, and is adopted the same way:
    /// by its lock and its control socket, which hands the engine its lifeline.
    systemd_scope,
};

/// What the driver is built with. Every path is borrowed for the driver's whole life.
pub const Config = struct {
    /// The engine's data directory: `{data}/computers/c-<hex16>/` holds each computer, and
    /// `{data}/h/` the helpers' sockets.
    data_dir: []const u8,
    /// `ravine-helper`, by its full path.
    helper_bin: []const u8,
    libkrun_path: []const u8 = "",
    gvproxy_path: []const u8 = "",
    kernel_path: []const u8 = "",
    /// The disk every computer set up from nothing starts from.
    base_disk_path: []const u8,
    /// When true and `base_disk_path` is absent during setup, download and prepare the pinned
    /// Ubuntu arm64 base image offline (`base_image.ensureReady`). Defaults to false so tests
    /// passing a nonexistent base path continue to fail fast without touching the network.
    auto_prepare_base_image: bool = false,
    /// Optional image specification override when `auto_prepare_base_image` is true; null uses
    /// the pinned default plus any `RAVINE_BASE_IMAGE_*` environment overrides.
    base_image_spec: ?base_image.ImageSpec = null,
    /// Optional offline prep helper runner override for tests.
    base_prep_runner: ?base_image.PrepRunner = null,
    /// How often offline base-image prep polls its helper (defaults to `base_image.Config`'s 250 ms).
    base_prep_poll_ms: u32 = 250,
    launch_mode: LaunchMode = .direct,
    /// The program launchd jobs are asked through.
    launchctl_path: []const u8 = launchd.launchctl,
    /// The programs a helper's scope is made by and asked through.
    systemd_run_path: []const u8 = systemd.systemd_run,
    systemctl_path: []const u8 = systemd.systemctl,
    /// Where those two find the user's systemd, as their `XDG_RUNTIME_DIR`
    /// (`systemd.runtimeDir`). Needed with `systemd_scope`.
    runtime_dir: []const u8 = "",
    /// The `ravine` program the SSH entries run as their proxy.
    ravine_bin: []const u8 = "/usr/local/bin/ravine",
    /// The user each SSH entry logs in as, in the computer.
    ssh_user: []const u8 = "ravine",
    /// The user's own SSH settings, `~/.ssh/config`: read to tell whether they include Ravine's
    /// entries, never written by the driver. Null: they are taken as not including them.
    user_ssh_config: ?[]const u8 = null,
    /// What opens a link in the browser; null for `/usr/bin/open`, run with no shell. A test
    /// gives its own, so that no test opens a browser.
    opener_runner: ?signin.opener.Runner = null,
    /// How long a start waits for its helper to report it booted.
    start_timeout_ms: u32 = 60_000,
    /// How long one command waits for its helper.
    cmd_timeout_ms: u32 = 10_000,
    /// How long a computer told to stop has to shut down before its power is cut.
    stop_timeout_ms: u32 = 30_000,
    /// How long a stop, a widening or a secret waits for a helper that is at a fork: one of an earlier
    /// Ravine takes nothing else until the fork is made (`askPastDisk`). The fork itself has no limit:
    /// it reads the whole disk, and a large one takes longer than any time chosen here.
    fork_timeout_ms: u32 = 120_000,
    /// How long a checkpoint made by a running computer's helper may take: on a slow disk it waits for
    /// a flush of the computer's own, then for its own flush of the whole disk.
    checkpoint_timeout_ms: u32 = 120_000,
    /// How often a helper whose lifeline the engine does not hold is asked for one.
    lifeline_retry_ms: u32 = 500,
    /// How long `launchctl` or `systemctl` may take before it is ended: longer than systemd gives
    /// a unit to stop.
    tool_timeout_ms: u32 = 100_000,
    /// How long one under way may still take once the driver is let go.
    tool_stop_ms: u32 = 5_000,
    /// How often a wait looks again. For a helper's lifeline, its boot, its end and the cut of its
    /// lifeline it is the most: those look more often at first (`Looks`).
    poll_ms: u32 = 50,
    /// Where a line about what the driver did by itself goes: the engine's log.
    say: *const fn (line: []const u8) void = sayToLog,
    /// The bytes free on the volume of a folder, or null when the system does not say.
    free_bytes: *const fn (dir: [:0]const u8) ?u64 = freeBytes,
    /// Flushes a directory; replaced by tests to observe calls or inject failures.
    flush_dir: *const fn (path: [:0]const u8) sys.WriteError!void = sys.flushDir,
    /// Worker threads, from 1 to `workers_max`. Five: one is kept free of the jobs that take a
    /// computer's lock and of the checkpoints (`mayTake`), and four take those, so that three computers
    /// that start, fork, flush a slow disk or hang, for up to minutes, leave one to the stop or the
    /// narrowing of another.
    workers: u8 = 5,
    /// Import worker threads, from 1 to `import_threads`.
    import_workers: usize = import_threads,
    /// Where an import's scripts run in place of the computer's SSH: a test gives a local guest.
    /// Null in the engine.
    import_guest: ?import.Guest = null,
    /// Whose global Git excludes an import's walk reads: the user's own in the engine.
    import_excludes_home: import.ExcludesHome = .process,
    /// How long an import waits for its computer to answer on SSH before it sends anything: a
    /// start is done once the helper booted, and sshd inside comes up seconds later.
    import_ssh_wait_ms: u32 = 120_000,
    /// How long `waitSsh` waits between failed SSH tries.
    import_ssh_retry_ms: u32 = 1_000,
};

/// The sleeps of a wait that looks at a helper again and again: each an eighth of those before it
/// together, at least 1 ms and at most `Config.poll_ms`. What takes a helper 50 ms is seen within 7 of
/// it, and one that takes seconds is looked at no more often than every `poll_ms`.
const Looks = struct {
    slept_ms: u32 = 0,

    fn sleep(l: *Looks, poll_ms: u32) void {
        sys.sleepMs(l.next(poll_ms));
    }

    fn next(l: *Looks, poll_ms: u32) u32 {
        const ms = @min(@max(l.slept_ms / 8, 1), poll_ms);
        l.slept_ms +|= ms;
        return ms;
    }
};

pub const workers_max = 8;
/// One import thread for each computer: the core runs one operation at a time on a computer,
/// so no import waits for a thread while another computer's runs.
pub const import_threads = core.limits.computers;
/// Every operation under way has one effect: the queue holds all of them.
const queue_capacity = core.limits.operations;

// A computer's whole policy goes into its lease: every host it may allow, every host it may read and
// every secret attached to it fits there, so no change the engine accepts is refused for want of room
// in the lease.
comptime {
    if (lease_mod.hosts_max < core.limits.allowed_hosts_per_computer) @compileError("the lease holds fewer hosts than a computer may allow");
    if (lease_mod.hosts_max < core.limits.read_hosts_per_computer) @compileError("the lease holds fewer hosts than a computer may read");
    if (lease_mod.secrets_max < core.limits.secrets_per_computer) @compileError("the lease holds fewer secrets than may be attached to a computer");
    if (lease_mod.services_max < api.services_max or lease_mod.service_name_max < api.ServiceName.capacity) @compileError("the lease holds fewer services than a computer may be granted");
    // A yes to a sign-in is never given to a helper that has no port left for it.
    if (control.sign_in_ports_max < core.limits.ports_per_computer) @compileError("a helper holds fewer sign-in ports than the engine opens of a computer");
    if (lease_mod.rule_field_values_max < api.field_values_max or lease_mod.rule_field_max < api.FieldKey.capacity or lease_mod.rule_field_max < api.FieldValue.capacity) @compileError("the lease holds less of a field match than a rule may name");
}
/// Helpers the monitor watches at once: during a restore's swap, two of one computer.
const watch_max = 2 * core.limits.computers;
/// Locks of one computer each, held at once: a worker holds two for a fork, a stop of a stale
/// computer one, and the monitor one while it looks at a stale computer.
const computer_locks_max = 2 * workers_max + core.limits.computers + 1;
/// How long a lifeline whose claims time out is let be at most before it is asked for again.
const claim_pause_max_ms = 60_000;
/// How often a fork is asked for: again each time its source was stopped and started meanwhile.
const fork_tries = 3;
const ping_line = "{\"ping\":{}}\n";
/// Opens the monitor's connection. `numbered` comes first, so that the helper says nothing here
/// without the number it is to be told `taken` by; one that does not know the command refuses it, and
/// says each thing once. After `ping`, `ask_again` has it tell again of every request it holds: asks
/// are raised again whenever the monitor comes back.
const hello = "{\"numbered\":{}}\n" ++ ping_line ++ "{\"ask_again\":{}}\n";
/// The lines of `hello`, each of which the helper answers.
const hello_lines = 3;
const status_line = "{\"status\":{}}\n";
const status_why_line = "{\"status_why\":{}}\n";
/// The longest line the monitor reads from a helper: a sign-in link with its escapes.
const line_max = 16 * 1024;
const secret_value_max = @typeInfo(@FieldType(api.SecretValue, "bytes")).array.len;

/// The prefixes of login tokens a fork's disk is scrubbed of: the storage's one list.
pub const scrub_tokens = storage.scrub.login_token_prefixes;

/// A computer whose lease is wider than the engine asked, while its running helper may be too: a
/// narrowing reached neither, or the engine started again to find its lease behind. Until a lease
/// that holds what is asked is written, every fresh lifeline of the computer's gvproxy is taken
/// and closed at once, and the monitor stops its helper: nothing runs wider than asked, and a
/// helper is started again only from a lease written anew.
///
/// Or a computer whose helper may apply a widening told failed (`Back`), or hold a secret told not
/// attached (`Given`): it runs on, and is asked to take that back until it confirms.
const Stale = struct {
    used: bool = false,
    computer: u64 = 0,
    /// What its helper is asked back.
    back: ?*Back = null,
    given: [lease_mod.secrets_max]Given = @splat(.{}),
    /// The helper did not confirm it when asked: the network stays off until it does.
    off: bool = false,
    /// Its lease is behind: its helper is to stop, unless it `waits`.
    stops: bool = false,
    /// The lease must hold a policy numbered at least this; 0 once it does.
    epoch: u64 = 0,
    /// Secrets the lease must no longer hold; 0 is a free place.
    secrets: [lease_mod.secrets_max]u64 = @splat(0),
    /// What the lease lacks is being asked: until it is carried out the computer's network is kept
    /// ended, as that of any stale computer, and the computer is not stopped.
    waits: bool = false,
    /// When the monitor asked the computer's helper to stop; null before it asked.
    stop_asked_ns: ?u64 = null,

    fn met(st: *const Stale) bool {
        return st.epoch == 0 and std.mem.allEqual(u64, &st.secrets, 0);
    }

    /// Whether its helper is stopped now.
    fn stopsNow(st: *const Stale) bool {
        return st.stops and !st.waits;
    }

    /// Whether every fresh lifeline of the computer's gvproxy is closed at once.
    fn cuts(st: *const Stale) bool {
        return st.stops or st.off;
    }

    /// Whether anything is asked back of the helper.
    fn asks(st: *const Stale) bool {
        return st.back != null or st.nextGiven() != null;
    }

    fn nextGiven(st: *const Stale) ?Given {
        for (&st.given) |g| if (g.id != 0) return g;
        return null;
    }

    /// Lets go of a mark with nothing left to do.
    fn tidy(st: *Stale) void {
        if (st.met()) {
            st.stops = false;
            st.waits = false;
        }
        if (!st.asks()) st.off = false;
        if (!st.stops and !st.asks()) st.* = .{};
    }

    fn dropBack(st: *Stale, gpa: std.mem.Allocator) void {
        if (st.back) |b| gpa.destroy(b);
        st.back = null;
    }

    fn dropGiven(st: *Stale, secret: u64) void {
        for (&st.given) |*g| if (g.id == secret) {
            g.* = .{};
        };
    }
};

/// A secret told not attached that a helper may hold, and the number of its attach. Its detach is asked
/// for at that number: one that comes late takes nothing from an attach asked for since.
const Given = struct { id: u64 = 0, epoch: u64 = 0 };

/// A widening to take back out of a helper that may apply it though the engine holds it failed. It is
/// asked for as a narrowing at the widening's own number: a copy of the widening still on its way then
/// finds that number taken, and every later change has a greater one.
const Back = struct {
    epoch: u64,
    /// What the computer is shown to have, numbered `epoch`.
    before: lease_mod.Policy,
    /// What both `before` and the widening let through, which is what a helper of the last release
    /// makes of it: narrower than `before` by the holds and denies that came with the widening.
    both: lease_mod.Policy,
    /// The number of the lease's policy when the engine took over the helper (`adoptedSeen`).
    leased: u64 = 0,
};

/// What a narrowing asks the lease to hold: a policy numbered at least `epoch`, or no `secret`.
const Narrowing = struct { computer: u64, epoch: u64 = 0, secret: ?u64 = null };

/// The narrowing `effect` asks for, when it asks for one.
fn narrowingOf(effect: *const core.Effect) ?Narrowing {
    return switch (effect.*) {
        .update_network_mode => |e| if (e.narrowing) .{ .computer = @backingInt(e.change.computer), .epoch = e.epoch } else null,
        .revoke_host, .unread_host => |e| .{ .computer = @backingInt(e.change.computer), .epoch = e.epoch },
        .revoke_service => |e| .{ .computer = @backingInt(e.change.computer), .epoch = e.epoch },
        .change_rules => |*e| if (e.narrowing) .{ .computer = @backingInt(e.change.computer), .epoch = e.epoch } else null,
        .apply_extension => |*e| if (e.narrowing) .{ .computer = @backingInt(e.change.computer), .epoch = e.epoch } else null,
        .detach_secret => |e| .{ .computer = @backingInt(e.change.computer), .secret = @backingInt(e.change.secret) },
        .allow_host, .read_host, .grant_service, .attach_secret, .delete_secret, .answer_ask => null,
        .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => null,
        .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_port, .close_port, .import_files => null,
    };
}

/// A computer's mode, hosts and read hosts, as the engine holds them with an effect's change in.
const PolicyCopy = struct {
    /// The number of the computer's last policy, as the engine holds it.
    epoch: u64,
    mode: api.NetworkMode,
    hosts: api.List(api.Host, 64),
    read_hosts: api.List(api.Host, 64),
    rules: api.List(api.Rule, api.rules_per_computer) = .{},
    ask_unlisted: bool = false,
    services: api.List(api.ServiceGrant, api.services_max) = .{},
    /// The change did not fit a list of hosts, rules or services.
    overflow: bool = false,

    fn addUnique(p: *PolicyCopy, list: anytype, item: anytype, comptime eq: anytype) void {
        for (list.constSlice()) |*x| if (eq(x, item)) return;
        list.append(item) catch |err| switch (err) {
            error.Full => p.overflow = true,
        };
    }

    fn removeWhere(list: anytype, key: anytype, comptime pred: anytype) void {
        var i: usize = 0;
        while (i < list.len) {
            if (pred(&list.items[i], key)) list.orderedRemove(i) else i += 1;
        }
    }

    fn hostEq(a: *const api.Host, b: api.Host) bool {
        return a.eql(&b);
    }

    fn ruleIdEq(a: *const api.Rule, b: api.Rule) bool {
        return a.id.eql(&b.id);
    }

    fn ruleMatchesId(a: *const api.Rule, id: *const api.RuleId) bool {
        return a.id.eql(id);
    }

    fn ruleMatchesExt(a: *const api.Rule, id: *const api.ExtensionId) bool {
        return a.extension.eql(id);
    }

    fn servicePortEq(a: *const api.ServiceGrant, b: api.ServiceGrant) bool {
        return a.port == b.port;
    }

    fn serviceMatchesPort(a: *const api.ServiceGrant, port: u16) bool {
        return a.port == port;
    }

    fn addHost(p: *PolicyCopy, host: *const api.Host) void {
        p.addUnique(&p.hosts, host.*, hostEq);
    }

    fn removeHost(p: *PolicyCopy, host: *const api.Host) void {
        removeWhere(&p.hosts, host.*, hostEq);
    }

    fn addReadHost(p: *PolicyCopy, host: *const api.Host) void {
        p.addUnique(&p.read_hosts, host.*, hostEq);
    }

    fn removeReadHost(p: *PolicyCopy, host: *const api.Host) void {
        removeWhere(&p.read_hosts, host.*, hostEq);
    }

    fn addService(p: *PolicyCopy, grant: api.ServiceGrant) void {
        p.addUnique(&p.services, grant, servicePortEq);
    }

    fn removeService(p: *PolicyCopy, port: u16) void {
        removeWhere(&p.services, port, serviceMatchesPort);
    }

    /// Takes a rule edit into a policy copy, whether the row holds it already or not.
    fn editRules(p: *PolicyCopy, edit: *const api.RuleEdit) void {
        switch (edit.*) {
            .add => |*r| p.addUnique(&p.rules, r.*, ruleIdEq),
            .remove => |*id| removeWhere(&p.rules, id, ruleMatchesId),
            .ask_unlisted => |on| p.ask_unlisted = on,
        }
    }

    /// Takes an extension's change into a policy copy, whether the row holds it already or not: an
    /// install or an enable adds every host, read host and rule the core staged for it; a disable
    /// takes out every rule of the extension.
    fn applyExtension(p: *PolicyCopy, st: *const core.State, change: *const core.effects.ExtensionChange) void {
        switch (change.action) {
            .install, .enable => {
                // The parts stay staged while the change is under way; a change whose parts are
                // not there has nothing of its own to add.
                const staged = core.stagedOf(st, change) orelse return;
                for (staged.items.constSlice()) |*item| switch (item.*) {
                    .host => |*h| p.addHost(h),
                    .read_host => |*h| p.addReadHost(h),
                    .rule => |*r| p.editRules(&.{ .add = r.* }),
                };
            },
            .disable => removeWhere(&p.rules, &change.id, ruleMatchesExt),
        }
    }
};

/// A secret as a helper is given it. `value` is wiped when the job ends.
const SecretCopy = struct {
    id: u64,
    name: api.SecretName,
    env_var: api.EnvVar,
    hosts: api.SecretHosts,
    value: [secret_value_max]u8,
    len: usize,
    /// The vault held no value of it: it is leased, and not handed to the helper.
    missing: bool,
    /// Its attach was under way as the job was issued: the lease says whether it was done since.
    attaching: bool = false,
};

const NameCopy = struct { id: u64, name: api.ComputerName };
const Names = api.List(NameCopy, core.limits.computers);

/// What a restore leaves its computer as, which is what it was.
const Restart = enum { none, run, pause };

/// What a job copied out of the engine's state when it was issued.
const Snapshot = struct {
    policy: ?PolicyCopy = null,
    /// The secrets attached to the computer, or the one an `attach_secret` hands over.
    secrets: []SecretCopy = &.{},
    /// Every computer the engine holds, for the SSH entries.
    names: ?[]NameCopy = null,
    /// The order of the copy among those of the names: an older one never takes the place of a newer.
    names_seq: u64 = 0,
    link_url: ?api.Url = null,
    restart: Restart = .none,
    /// The computer whose port a `close_port` closes.
    port_computer: ?u64 = null,
    /// The engine's history: with the effect and the operation, it names an import's journal.
    history: u128 = 0,
    /// The generation of the computer's helper as the engine had it, for an effect that ends it.
    helper_gen: ?u32 = null,
    /// For a widening of the policy: what is asked back when it fails. `both` is not set yet.
    back: ?*Back = null,
    /// The checkpoint a restore goes back to, for the one it takes first.
    restores_to: ?u64 = null,
};

const Job = struct {
    row: EffectRow,
    snap: Snapshot = .{},
    /// What an import sent and left behind, once it ran.
    summary: ?api.ImportSummary = null,
    /// What it holds up while it runs; for a deletion of a secret, each turn has its own.
    holds: Holds = .{},
    /// How far a deletion of a secret is, under the driver's `mutex`.
    deletion: Deletion = .{},

    fn deinit(job: *Job, gpa: std.mem.Allocator) void {
        for (job.snap.secrets) |*s| std.crypto.secureZero(u8, &s.value);
        gpa.free(job.snap.secrets);
        if (job.snap.names) |n| gpa.free(n);
        if (job.snap.back) |b| gpa.destroy(b);
        gpa.destroy(job);
    }
};

/// How far a deletion of a secret is. It is done holder by holder, each by a worker of its own as
/// soon as that holder is free, so no holder waits for another's helper. Until every holder is
/// taken the job keeps its place in the line, so no change asked after it is taken before it.
const Deletion = struct {
    /// The holders a worker took, by their places in the effect's list.
    taken: std.StaticBitSet(core.limits.computers) = .empty,
    /// Those whose network is kept ended until the secret is out of them (`Holds.owed`).
    owed: std.StaticBitSet(core.limits.computers) = .empty,
    /// The workers at one now.
    under_way: usize = 0,
    /// The worst outcome so far; null once one ended without any, the driver being let go.
    outcome: ?Outcome = .ok,
};

/// What a worker takes from the line: a whole job, or one holder of a deletion of a secret.
const Turn = struct {
    job: *Job,
    holds: Holds = .{},
    /// The holder's place in the effect's list; null for a whole job.
    holder: ?usize = null,
};

/// A checkpoint and its computer; a computer of 0 is a free place.
const Save = struct { computer: u64 = 0, checkpoint: u64 = 0 };

/// What a turn may wait on, which is what the workers are shared out by (`mayTake`).
const Holds = struct {
    /// The computers whose locks it takes, and may wait for their helpers with.
    locks: [2]?u64 = @splat(null),
    /// The computer whose helper it asks one thing without its lock: an answer to a request held, a
    /// pause, a resume, a port, a checkpoint, a fork of it.
    asks: ?u64 = null,
    /// What it asks may take minutes: it counts among the jobs one worker is kept free of, as one that
    /// takes a lock does.
    long: bool = false,
    /// The network of the computer it narrows is kept ended until it is carried out (`Stale.waits`), so it
    /// may take the worker the others leave free. A mark waits for what was under way as the engine
    /// started, and for nothing asked since.
    owed: bool = false,
    /// The computer whose disk it reads whole or changes. One such job of a computer is out at a time, and
    /// they go in the order they were asked: a drop never takes the disk from under a fork.
    disk: ?u64 = null,

    fn slow(h: *const Holds) bool {
        return h.long or h.locks[0] != null;
    }

    fn locksOf(h: *const Holds, id: u64) bool {
        return h.locks[0] == id or h.locks[1] == id;
    }
};

/// A helper the monitor watches.
const Watched = struct {
    used: bool = false,
    computer: u64 = 0,
    generation: u32 = 0,
    /// The helper's process, when this driver spawned it and has not reaped it.
    pid: ?c.pid_t = null,
    /// The write end of the helper's lifeline: once closed, gvproxy ends (`GvKill`). The engine
    /// makes the first one of a helper it spawns, and takes every other over the helper's socket.
    lifeline: ?sys.Fd = null,
    /// The awake time before which the monitor does not ask the helper for its lifeline again.
    /// A helper hands over a fresh one each time it starts gvproxy, after a line that ended, so
    /// one it refused while gvproxy started is asked again.
    lifeline_next_ns: u64 = 0,
    /// The connection on which the lifeline was asked for and is not given yet, and until when it
    /// is waited for: one at a time, so a helper that hangs has one request of its line waiting.
    claim: ?sys.Fd = null,
    claim_end_ns: u64 = 0,
    /// How long the next claim that times out waits before another; 0 while none did.
    claim_pause_ms: u32 = 0,
    /// Cuts asked while the engine held no line, how many of them had been when the claim under
    /// way was sent, and how many are done: a line that comes with one still to do is ended.
    cuts: u32 = 0,
    claim_cuts: u32 = 0,
    cuts_done: u32 = 0,
    /// The helper's process, as the kernel named it on the monitor's connection: what a kill
    /// reaches (`peer`).
    process: ?peer.Peer = null,
    /// Lines sent on the monitor's connection that the helper has not answered yet.
    unanswered: u32 = 0,
    /// It let something asked of it time out, and has answered nothing since. It is asked nothing
    /// more but to stop, so that what it does not answer never fills its queue of connections; one
    /// ping on the connection that stands says when it is back.
    silent: bool = false,
    /// The awake time at which it was found silent; 0 when none was read.
    silent_from_ns: u64 = 0,
    /// The monitor's connection, opened with `ping`, its on-demand line buffer, and what it read
    /// of a line so far.
    fd: ?sys.Fd = null,
    line_buf: ?*[line_max]u8 = null,
    len: usize = 0,
    /// Awake time before which `life(computer)` need not be re-probed while `fd` is connected.
    next_life_ns: u64 = 0,
    /// The helper is to be asked its `status` on the monitor's connection: whether it holds the
    /// computer paused, as it does by itself when the disk is full. At each new connection, at each
    /// word of it that it paused the computer, when it answers again after a silence, and after the
    /// result of each operation that held the computer. The monitor waits for no answer.
    look: bool = false,
    /// Its `status` was asked on the connection that stands, and is not answered yet.
    asked: bool = false,
    /// It refused `status_why`: a helper from before it, which is asked `status` and names no cause.
    says_no_why: bool = false,
    /// A resume was sent, or is about to be, and is neither answered nor given up: nothing is asked
    /// meanwhile.
    resume_out: bool = false,
    /// A resume began since `status` was last asked: the answer may be older than it, and says
    /// nothing (`old_never_lands`).
    resume_since: bool = false,
    /// The latest set of listeners this helper reported: handed to the engine again after the
    /// result of a start or a restore, which a set read before it may have preceded.
    listeners: ?core.input.ListenersSeen = null,
    /// The lease format version of the running helper (below `lease_mod.version` when an older
    /// helper is adopted across an in-place upgrade).
    helper_lease_version: u16 = lease_mod.version,
    /// Of a helper this engine did not start: what its computer was shown to have as it was taken over,
    /// until the helper says the number of the policy it applies.
    adopted: ?*Back = null,
    /// That number is past the lease's: `adopted` is asked of it (`takeAdopted`).
    adopted_wider: bool = false,
    /// The ports to close because their sign-in is done, until the helper answered. One a crash of
    /// the engine loses is said again to the next engine by any helper but an older one, which says
    /// each once.
    finished: [finished_max]Finished = @splat(.{}),
    /// The preview this helper has open. Its key is kept here and nowhere else: an engine that
    /// started again no longer has it, and says so (`previewKey`).
    preview: ?struct { port: u64, key: ?PreviewKeyText } = null,
};

/// A port whose sign-in is done, to be closed.
const Finished = struct {
    /// 0 is a free place.
    port: u64 = 0,
    /// How many answers on the connection that stands until the one to its close; 0 when the close
    /// was not sent on it.
    left: u32 = 0,
};
/// More than the ports a helper holds for sign-ins at once.
const finished_max = 8;

/// The key a helper asks for on its preview proxy, as it said it: 64 lowercase hex digits.
const PreviewKeyText = [64]u8;

/// What a command to a helper came to.
const Asked = union(enum) {
    ok,
    err: control.ErrCode,
    status: struct { generation: u64, phase: control.Phase },
    /// The preview is open, behind this key.
    keyed: PreviewKeyText,
    /// No helper listens on the computer's socket.
    absent,
    /// The connection failed or timed out, or the reply did not read.
    lost,
};

/// Whether a computer's helper holds its lock.
const Life = enum { gone, alive, unknown };

/// A job given up because the driver is being let go: the engine issues it again.
const Stopping = error{Stopping};

/// Jobs waiting for a thread, first in first out, and the condition their threads wait on.
const Lane = struct {
    cond: c.pthread_cond_t = .{},
    jobs: [queue_capacity]*Job = undefined,
    head: usize = 0,
    len: usize = 0,

    /// Takes the job `i` places behind the first out of the line; the others keep their order.
    fn take(lane: *Lane, i: usize) *Job {
        const job = lane.jobs[(lane.head + i) % queue_capacity];
        var at = i;
        while (at > 0) : (at -= 1) lane.jobs[(lane.head + at) % queue_capacity] = lane.jobs[(lane.head + at - 1) % queue_capacity];
        lane.jobs[lane.head] = job;
        return lane.pop().?;
    }

    /// Takes `job`; the caller saw room for it.
    fn push(lane: *Lane, job: *Job) void {
        std.debug.assert(lane.len < queue_capacity);
        lane.jobs[(lane.head + lane.len) % queue_capacity] = job;
        lane.len += 1;
    }

    fn pop(lane: *Lane) ?*Job {
        if (lane.len == 0) return null;
        const job = lane.jobs[lane.head];
        lane.head = (lane.head + 1) % queue_capacity;
        lane.len -= 1;
        return job;
    }
};

/// The lock of one computer, while anyone holds it or waits for it (`lockComputer`).
const ComputerLock = struct { computer: u64 = 0, users: u32 = 0, mutex: sys.Mutex = .{} };

/// The thread that stops the helper of a stale computer, or asks it back what it is to take back
/// (`stopStale`).
const Stopper = struct {
    computer: u64,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
};

pub const HelperDriver = struct {
    gpa: std.mem.Allocator,
    config: Config,

    mutex: sys.Mutex = .{},
    /// The workers' jobs: every effect but an import.
    queue: Lane = .{},
    /// The imports, for the import threads.
    imports: Lane = .{},
    /// The effects queued or under way: one per operation, and the import threads'.
    busy: [queue_capacity + workers_max + import_threads]?core.ids.EffectId = @splat(null),
    /// What the job each worker is at holds up; null for a worker at none.
    serving: [workers_max]?Holds = @splat(null),
    /// Computers whose helper let something asked of it time out, and has answered nothing since; 0
    /// is a free place. Unlike `Watched.silent`, it stays while a stop has the helper unwatched.
    doubted: [core.limits.computers]u64 = @splat(0),
    /// Connections waiting for a checkpoint or a fork, which can take minutes. Stopping interrupts
    /// these waits. A narrowing still needs its reply or timeout so it can cut the network on failure.
    asking: [workers_max]?sys.Fd = @splat(null),
    /// The last checkpoint this driver took of each computer. A restore of a computer that runs is
    /// gone on with only from a save it took itself (`tookSave`).
    saves: [core.limits.computers]Save = @splat(.{}),
    sink: ?*Sink = null,
    stopping: std.atomic.Value(bool) = .init(false),
    workers: [workers_max]?std.Thread = @splat(null),
    clients: [workers_max]?*control.Client = @splat(null),
    /// Importer threads spawned lazily on demand up to `importers_max`. Held under `mutex`.
    importers: [import_threads]?std.Thread = @splat(null),
    importers_spawned: usize = 0,
    importers_idle: usize = 0,
    importers_max: usize = 0,
    monitor: ?std.Thread = null,
    /// Pipe waking `monitorMain` immediately on watch/stale/lifeline/shutdown changes.
    monitor_wake: ?sys.Wake = null,

    /// The engine's view, on the engine's thread, while it is attached.
    view: ?EngineView = null,
    names_seq: u64 = 0,

    // Every computer shares these locks: none is held over a wait for a helper, a program or the
    // disk, and what waits holds the lock of its own computer alone (`lockComputer`). `mutex` may be
    // taken while `watch_mutex` is held, never the other way.
    watch_mutex: sys.Mutex = .{},
    watched: [watch_max]Watched = @splat(.{}),
    /// Guards `ending`; may be taken while `watch_mutex` is held, never the other way.
    ending_mutex: sys.Mutex = .{},
    /// The children this driver let go of before they ended: a helper's lock is free a moment before
    /// its process ends, and one that was killed ends a moment later. The monitor collects each.
    ending: [watch_max]?c.pid_t = @splat(null),
    /// Guards `stale`; taken before `watch_mutex`, never after it.
    stale_mutex: sys.Mutex = .{},
    /// Computers whose lease and helper may be wider than asked (`Stale`).
    stale: [core.limits.computers]Stale = @splat(.{}),
    /// The threads that stop the helpers of stale computers, one each: the monitor's own.
    stoppers: [core.limits.computers]?*Stopper = @splat(null),
    scratch: [4 * line_max]u8 align(control_json.scratch_align) = undefined,

    /// Guards the places of `computer_locks`, not the locks in them.
    computer_locks_mutex: sys.Mutex = .{},
    computer_locks: [computer_locks_max]ComputerLock = @splat(.{}),
    /// Held while the SSH entries are written, and guards the two after it.
    ssh_mutex: sys.Mutex = .{},
    /// The last copy handed in of the computers' names, and its number: the entries are of these.
    ssh_names: Names = .{},
    ssh_names_seq: u64 = 0,
    /// The thread that removes what unfinished forks left (`sweep`).
    sweeper: ?std.Thread = null,
    /// Whether they were looked for since the driver started: only then has no job made a folder yet.
    swept: bool = false,
    /// The thread that writes the entries once the engine gave its view.
    ssh_writer: ?std.Thread = null,
    /// The computers whose entry is set aside (`writeSsh`): known before the entries are written, so
    /// that `ssh <name>` is not said to reach one whose name is the user's, also when they cannot be. Its
    /// lock is held for no input or output: a list of computers asks for each of them.
    ssh_aside_mutex: sys.Mutex = .{},
    ssh_aside: api.List(u64, core.limits.computers) = .{},

    exec: signin.opener.Exec = .{},

    /// Results the sink had no room for.
    dropped: std.atomic.Value(u64) = .init(0),
    /// Things the helpers said unasked that the sink had no room for, or that did not read.
    events_dropped: std.atomic.Value(u64) = .init(0),
    /// Times the SSH entries were not written, or not each under its computer's name: the next change
    /// of the computers writes them again.
    ssh_failures: std.atomic.Value(u64) = .init(0),
    /// Attached secrets a start could not hand its helper: the vault held no value of them.
    secrets_missing: std.atomic.Value(u64) = .init(0),
    /// Computers found stale with no place left to note it: their helper was killed at once.
    stale_overflow: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator, config: Config) error{OutOfMemory}!*HelperDriver {
        const self = try gpa.create(HelperDriver);
        self.* = .{ .gpa = gpa, .config = config };
        return self;
    }

    /// Frees the driver once the engine let it go: every lifeline and every monitor connection
    /// is closed.
    pub fn deinit(self: *HelperDriver) void {
        self.detach();
        self.watch_mutex.lock();
        for (&self.watched) |*w| self.releaseWatched(w);
        self.watch_mutex.unlock();
        for (&self.stale) |*st| st.dropBack(self.gpa);
        _ = self.collectEnding();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn driver(self: *HelperDriver) driver_mod.Driver {
        return .{ .ctx = self, .issue_fn = issue, .name = "helper", .attach_fn = attach, .view_fn = setView, .taken_fn = engineHas, .ssh_info_fn = sshInfo, .ssh_alias_fn = sshAlias, .preview_key_fn = previewKey, .supports_diff = true };
    }

    /// The alias `ssh` takes for the computer named `name`: its name. None when ssh cannot take that
    /// as a host, and none when its entry is set aside: `ssh <name>` then reaches a host of the user's.
    fn sshAlias(ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshAlias {
        if (!ssh.names.validAlias(name) or of(ctx).isSetAside(@backingInt(computer))) return null;
        return api.SshAlias.init(name) catch null;
    }

    /// Whether the entry of `computer` is set aside.
    fn isSetAside(self: *HelperDriver, computer: u64) bool {
        self.ssh_aside_mutex.lock();
        defer self.ssh_aside_mutex.unlock();
        return std.mem.indexOfScalar(u64, self.ssh_aside.constSlice(), computer) != null;
    }

    /// How a Mac reaches the computer named `name`: its alias, its user, and the command, which
    /// names Ravine's entries file unless the user's settings include it first. For one whose entry is
    /// set aside it names the file that holds it, whatever those settings include. Another machine
    /// writes its own entry of the computer from this, under a name that is no host of this one's.
    fn sshInfo(ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshInfo {
        const self = of(ctx);
        if (!ssh.names.validAlias(name)) return null;
        const aside = self.isSetAside(@backingInt(computer));
        const data_dir = std.mem.trimEnd(u8, self.config.data_dir, "/");
        var entries_buf: sys.PathBuf = undefined;
        const entries = sys.pathZ(&entries_buf, "{s}/ssh/{s}", .{ data_dir, ssh.include.local_conf_name }) catch |err| switch (err) {
            error.NameTooLong => return null,
        };
        const installed = !aside and self.includesEntries();
        var ravine_buf: sys.PathBuf = undefined;
        const fallback: [:0]const u8 = blk: {
            const file = if (aside) ssh.include.aside_conf_name else ssh.include.ravine_conf_name;
            const ravine_conf = sys.pathZ(&ravine_buf, "{s}/ssh/{s}", .{ data_dir, file }) catch |err| switch (err) {
                error.NameTooLong => if (aside) return null else break :blk entries,
            };
            if (aside) break :blk ravine_conf;
            const info = sys.stat(ravine_conf) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => break :blk entries,
            };
            break :blk switch (info.kind) {
                .file => ravine_conf,
                .symlink, .directory, .socket, .other => entries,
            };
        };
        var cmd_buf: [256]u8 = undefined;
        const cmd = (if (installed)
            std.fmt.bufPrint(&cmd_buf, "ssh {s}", .{name})
        else
            std.fmt.bufPrint(&cmd_buf, "ssh -F \"{s}\" {s}", .{ fallback, name })) catch |err| switch (err) {
            error.NoSpaceLeft => return null,
        };
        return .{
            .ssh_alias = api.SshAlias.init(name) catch return null,
            .user = api.SshUser.init(self.config.ssh_user) catch return null,
            .config_installed = installed,
            .ssh_command = api.SshCommand.init(cmd) catch return null,
        };
    }

    /// Whether the user's SSH settings include Ravine's entries (`ravine.conf` or legacy
    /// `ssh/config`) as their first setting, so they apply to every host. Settings that cannot be
    /// read include nothing.
    fn includesEntries(self: *HelperDriver) bool {
        const user = self.config.user_ssh_config orelse return false;
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}", .{user}) catch |err| switch (err) {
            error.NameTooLong => return false,
        };
        var st = ssh.include.ravineState(self.gpa, path, self.config.data_dir) catch |err| switch (err) {
            else => return false,
        };
        defer st.deinit(self.gpa);
        const state_first = switch (st.state) {
            .first => true,
            .absent, .misplaced => false,
        };
        const local_first = switch (st.local) {
            .first => true,
            .absent, .misplaced => false,
        };
        return state_first or local_first;
    }

    /// The place of `watched` that holds computer `id`'s helper; null when none does. The caller
    /// holds `watch_mutex`.
    fn watchedOf(self: *HelperDriver, id: u64) ?*Watched {
        for (&self.watched) |*w| if (w.used and w.computer == id) return w;
        return null;
    }

    /// The mark of computer `id`; null when it is not stale. The caller holds `stale_mutex`.
    fn staleOf(self: *HelperDriver, id: u64) ?*Stale {
        for (&self.stale) |*st| if (st.used and st.computer == id) return st;
        return null;
    }

    /// Computer `id`'s mark, made if it has none; null with no place left. The caller holds
    /// `stale_mutex`.
    fn staleFor(self: *HelperDriver, id: u64) ?*Stale {
        if (self.staleOf(id)) |st| return st;
        for (&self.stale) |*free| {
            if (free.used) continue;
            free.* = .{ .used = true, .computer = id };
            return free;
        }
        return null;
    }

    /// Has mark `st` ask for `b`, in place of an older one. The caller holds `stale_mutex`.
    fn placeBack(self: *HelperDriver, st: *Stale, b: *Back) void {
        const old = st.back orelse {
            st.back = b;
            return;
        };
        const newer = if (b.epoch >= old.epoch) b else old;
        self.gpa.destroy(if (newer == b) old else b);
        st.back = newer;
    }

    /// Has computer `id`'s helper asked for `what` until it confirms, its network off meanwhile when
    /// `cuts`.
    fn markBack(self: *HelperDriver, id: u64, what: union(enum) { policy: *Back, secret: Given }, cuts: bool) void {
        const noted = noted: {
            self.stale_mutex.lock();
            defer self.stale_mutex.unlock();
            const st = self.staleFor(id) orelse {
                switch (what) {
                    .policy => |b| self.gpa.destroy(b),
                    .secret => {},
                }
                break :noted false;
            };
            if (cuts) st.off = true;
            switch (what) {
                .policy => |b| self.placeBack(st, b),
                .secret => |new| {
                    st.dropGiven(new.id);
                    // As many as a lease holds, which names each of them.
                    for (&st.given) |*g| if (g.id == 0) {
                        g.* = new;
                        break;
                    } else break :noted false;
                },
            }
            break :noted true;
        };
        if (cuts) _ = self.cutWatched(id);
        self.wakeMonitor();
        if (!noted) {
            _ = self.stale_overflow.fetchAdd(1, .monotonic);
            self.killWatched(id);
        }
    }

    /// Computer `id`'s helper confirmed the policy numbered `epoch`: it applies that one, and nothing
    /// of a widening asked for before it.
    fn confirmed(self: *HelperDriver, id: u64, epoch: u64) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        if (self.staleOf(id)) |st| if (st.back) |b| if (b.epoch <= epoch) {
            st.dropBack(self.gpa);
            st.tidy();
        };
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return;
        if (w.adopted) |b| if (b.epoch <= epoch) self.dropAdopted(w);
    }

    /// Computer `id` has no helper: nothing is asked back of it. The next reads its lease.
    fn helperGone(self: *HelperDriver, id: u64) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return;
        if (!st.asks()) return;
        st.dropBack(self.gpa);
        st.given = @splat(.{});
        st.tidy();
    }

    /// Whether the monitor watches a helper of `computer`, and of which generation.
    pub fn watching(self: *HelperDriver, computer: u64) ?u32 {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(computer) orelse return null;
        return w.generation;
    }

    /// The lease format version of `computer`'s currently watched helper, or `lease_mod.version`
    /// when no older helper is running.
    pub fn watchedLeaseVersion(self: *HelperDriver, computer: u64) u16 {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(computer) orelse return lease_mod.version;
        return w.helper_lease_version;
    }

    fn setWatchedLeaseVersion(self: *HelperDriver, computer: u64, ver: u16) void {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        if (self.watchedOf(computer)) |w| w.helper_lease_version = ver;
    }

    // -----------------------------------------------------------------------------------------
    // The engine's side
    // -----------------------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *HelperDriver {
        return @ptrCast(@alignCast(ctx));
    }

    fn attach(ctx: *anyopaque, sink: ?*Sink) void {
        const self = of(ctx);
        if (sink) |s| self.start(s) else self.detach();
    }

    fn start(self: *HelperDriver, sink: *Sink) void {
        self.detach();
        self.stopping.store(false, .release);
        self.swept = false;
        self.sink = sink;
        self.monitor_wake = sys.Wake.init() catch null;
        const n: usize = @min(@max(self.config.workers, 1), workers_max);
        for (0..n) |i| {
            const client = self.gpa.create(control.Client) catch |err| switch (err) {
                error.OutOfMemory => break,
            };
            client.* = .{ .fd = -1 };
            self.clients[i] = client;
            self.workers[i] = std.Thread.spawn(.{}, workerMain, .{ self, client, i }) catch |err| switch (err) {
                error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => {
                    self.gpa.destroy(client);
                    self.clients[i] = null;
                    break;
                },
            };
        }
        // Importer threads are spawned lazily on demand up to `importers_max`, so idle engines
        // never pay for 32 unused threads and stacks.
        self.mutex.lock();
        self.importers_max = @min(@max(self.config.import_workers, 1), import_threads);
        self.importers_spawned = 0;
        self.importers_idle = 0;
        self.mutex.unlock();
        self.monitor = std.Thread.spawn(.{}, monitorMain, .{self}) catch |err| switch (err) {
            error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => null,
        };
    }

    /// Has the folders of forks and setups that were cut before they ended, and that the engine does
    /// not make again, removed (`unfinished.zig`). They are found and set aside here, on the engine's
    /// thread as it starts: no job is out yet, so every folder a job may be at is of a computer in `st`.
    fn sweep(self: *HelperDriver, st: *const core.State) void {
        if (self.swept) return;
        self.swept = true;
        if (!unfinished.setAside(self.gpa, self.config.data_dir, .{ .ctx = st, .has = isListed })) return;
        var kept: api.List(u64, core.limits.computers) = .{};
        for (st.computers.constSlice()) |*row| kept.append(@backingInt(row.id)) catch |err| switch (err) {
            // One place for each computer the engine can hold.
            error.Full => return,
        };
        self.sweeper = std.Thread.spawn(.{}, sweepMain, .{ self, kept }) catch |err| switch (err) {
            // They stay aside until the next start.
            error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => null,
        };
    }

    fn isListed(ctx: *const anyopaque, computer: u64) bool {
        const st: *const core.State = @ptrCast(@alignCast(ctx));
        return computerRow(st, @fromBackingInt(computer)) != null;
    }

    fn sweepMain(self: *HelperDriver, kept: api.List(u64, core.limits.computers)) void {
        unfinished.removeAsides(self.gpa, self.config.data_dir, kept.constSlice(), &self.stopping, self.config.say);
    }

    /// Waits until what `setView` found unfinished is removed.
    pub fn finishSweep(self: *HelperDriver) void {
        if (self.sweeper) |t| t.join();
        self.sweeper = null;
    }

    fn wakeMonitor(self: *HelperDriver) void {
        if (self.monitor_wake) |*w| w.signal();
    }

    /// Stops every thread and waits for it: once this returns, nothing calls into the sink.
    fn detach(self: *HelperDriver) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        _ = c.pthread_cond_broadcast(&self.queue.cond);
        _ = c.pthread_cond_broadcast(&self.imports.cond);
        const n_imp = self.importers_spawned;
        self.importers_max = 0;
        for (self.asking) |one| if (one) |fd| {
            _ = c.shutdown(fd, c.SHUT.RDWR);
        };
        self.mutex.unlock();
        self.wakeMonitor();
        for (&self.workers) |*t| if (t.*) |th| {
            th.join();
            t.* = null;
        };
        // An import under way sees `stopping`, kills its ssh and ends.
        for (self.importers[0..n_imp]) |*t| if (t.*) |th| {
            th.join();
            t.* = null;
        };
        if (self.monitor) |th| th.join();
        self.monitor = null;
        self.finishSweep();
        self.finishSshStart();
        // The monitor started them, and nobody else does. Each wakes the monitor as it ends: what
        // wakes it is closed after the last one.
        for (&self.stoppers) |*slot| self.joinStopper(slot);
        if (self.monitor_wake) |*w| w.deinit();
        self.monitor_wake = null;
        for (&self.clients) |*cl| if (cl.*) |client| {
            self.gpa.destroy(client);
            cl.* = null;
        };
        // What is still queued is let go: the engine issues it again when it starts.
        self.mutex.lock();
        while (self.queue.pop()) |job| job.deinit(self.gpa);
        while (self.imports.pop()) |job| job.deinit(self.gpa);
        self.importers_spawned = 0;
        self.importers_idle = 0;
        self.busy = @splat(null);
        self.doubted = @splat(0);
        self.sink = null;
        self.mutex.unlock();
        // The monitor's connections end with it; its helpers keep their places.
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| {
            self.closeWatched(w);
            dropClaim(w);
        }
    }

    /// Takes the engine's view, or lets it go with null. With a view, every computer the engine
    /// holds as running or paused is watched, so that a helper that ended while no engine ran is
    /// seen gone. So is one being restored whose swap has not begun: a restore that ends before it
    /// leaves the computer running under the helper it has.
    /// A helper adopted whose lease is behind what the engine holds (`staleOnAdoption`) is
    /// marked stale, which stops it, or ends its network while what the lease lacks is asked. A mark
    /// of a computer the engine no longer holds is let go.
    /// The SSH entries are written of the computers it holds, and at the first view what forks that
    /// were never finished left is removed.
    fn setView(ctx: *anyopaque, view: ?EngineView) void {
        const self = of(ctx);
        self.view = view;
        const v = view orelse return;
        const st = v.state();
        self.sweep(st);
        self.keepStaleOf(st);
        for (st.computers.constSlice()) |*row| {
            const adopt = switch (row.state) {
                .running, .paused, .pausing, .resuming, .not_observed => true,
                .restoring => self.keepsHelper(st, row.id),
                .setting_up, .stopped, .starting, .stopping, .dropping => false,
            };
            if (!adopt) continue;
            self.watch(@backingInt(row.id), row.helper_gen, null, null);
            self.staleOnAdoption(st, row);
        }
        self.startSshWriter(st);
    }

    /// Marks computer `row` stale when its lease is behind the engine's state: below the last
    /// narrowing asked of it, or attaching a secret neither attached to it nor being attached.
    /// Its helper may hold what the lease holds: a narrowing asked while no engine ran, or whose
    /// effect had not reached the lease, may never have reached it either. One still under way is
    /// issued again once the engine runs, and asked until it holds: the computer waits for it.
    fn staleOnAdoption(self: *HelperDriver, st: *const core.State, row: *const api.ComputerRow) void {
        const id: u64 = @backingInt(row.id);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return;
        const l = readLease(dir) catch |err| switch (err) {
            error.NotFound => return,
            // A lease written by a newer engine version is never overwritten or silently
            // corrupted; fail closed on writes without altering it on disk.
            error.VersionNewer => return,
            // A lease that does not read says nothing of what its helper holds: any lease
            // written anew lifts the mark.
            error.Damaged => return self.markStale(.{ .computer = id }),
        };
        // Record the running helper's lease version (e.g. v4 across an in-place upgrade) so
        // compatible updates keep speaking its format and the computer stays up without stopping.
        self.setWatchedLeaseVersion(id, l.lease_version);
        self.lookAtAdopted(st, row, &l);
        for (st.computer_marks.constSlice()) |*m| if (m.id == row.id and l.policy.epoch < m.last_narrowing) {
            self.markBehind(.{ .computer = id, .epoch = m.last_narrowing }, narrowingAsked(st, row.id, m.last_narrowing));
        };
        for (l.secrets[0..l.secret_count]) |secret| {
            if (!attachedOrAttaching(st, row.id, @fromBackingInt(secret))) self.markBehind(.{ .computer = id, .secret = secret }, leaving(st, row.id, @fromBackingInt(secret)));
        }
    }

    /// Keeps what computer `row` is shown to have beside its watched helper, until that says the number
    /// of the policy it applies (`adoptedSeen`). It is numbered as the newest policy the row holds
    /// whole: a widening under way has a greater number, and its own job settles it.
    fn lookAtAdopted(self: *HelperDriver, st: *const core.State, row: *const api.ComputerRow, l: *const Lease) void {
        const shown_policy = policyOf(st, row.id) orelse return;
        const before = leasedPolicy(&shown_policy, st.rowPolicyEpoch(row.id)) catch return;
        if (!lease_mod.supportsPolicyVersion(&before, l.lease_version)) return;
        // Without memory for it, the next engine looks.
        const back = self.gpa.create(Back) catch return;
        back.* = .{ .epoch = before.epoch, .before = before, .both = before, .leased = l.policy.epoch };
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(@backingInt(row.id)) orelse return self.gpa.destroy(back);
        self.dropAdopted(w);
        w.adopted = back;
    }

    fn dropAdopted(self: *HelperDriver, w: *Watched) void {
        if (w.adopted) |b| self.gpa.destroy(b);
        w.adopted = null;
        w.adopted_wider = false;
    }

    /// The helper of `w` applies the policy numbered `epoch`. One past its lease's is a widening an
    /// earlier engine told failed, or a narrowing whose lease was not written, which `adopted` holds
    /// too. One past `adopted` was asked for since. The caller holds `watch_mutex`.
    fn adoptedSeen(self: *HelperDriver, w: *Watched, epoch: u64) void {
        const b = w.adopted orelse return;
        if (epoch > b.leased and epoch <= b.epoch) w.adopted_wider = true else self.dropAdopted(w);
    }

    /// Marks each computer whose helper, taken over, applies more than its lease holds, so that it is
    /// asked back. Its network is left on until the helper was asked.
    fn takeAdopted(self: *HelperDriver) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| {
            if (!w.adopted_wider) continue;
            const b = w.adopted orelse continue;
            const st = self.staleFor(w.computer) orelse continue;
            w.adopted = null;
            w.adopted_wider = false;
            self.placeBack(st, b);
        }
    }

    fn issue(ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void {
        const self = of(ctx);
        self.mutex.lock();
        const known = self.isBusy(row.id);
        const is_import = isImport(&row.effect);
        const has_lane = if (is_import) self.importers_max > 0 else self.workers[0] != null;
        const running = self.sink != null and !self.stopping.load(.acquire) and has_lane;
        self.mutex.unlock();
        if (known) return;
        if (!running) return self.notIssued(sink, row);
        const job = self.snapshot(row) catch |err| switch (err) {
            error.OutOfMemory, error.NoView => return self.notIssued(sink, row),
        };
        job.holds = holdsOf(job);
        self.noteOwed(job);
        self.mutex.lock();
        // Only the engine's thread issues: nothing made the effect busy since the look above.
        const lane = if (is_import) &self.imports else &self.queue;
        if (lane.len == queue_capacity or !self.markBusy(row.id)) {
            self.mutex.unlock();
            job.deinit(self.gpa);
            return self.notIssued(sink, row);
        }
        if (is_import and self.imports.len + 1 > self.importers_idle and self.importers_spawned < self.importers_max) {
            if (std.Thread.spawn(.{}, importerMain, .{self})) |th| {
                self.importers[self.importers_spawned] = th;
                self.importers_spawned += 1;
            } else |_| {
                if (self.importers_spawned == 0) {
                    self.unmarkBusy(row.id);
                    self.mutex.unlock();
                    job.deinit(self.gpa);
                    return self.notIssued(sink, row);
                }
            }
        }
        lane.push(job);
        _ = c.pthread_cond_signal(&lane.cond);
        self.mutex.unlock();
    }

    /// Notes in `job` which computers wait for it with their network ended (`Holds.owed`).
    fn noteOwed(self: *HelperDriver, job: *Job) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        switch (job.row.effect) {
            .delete_secret => |*e| for (e.holders.constSlice(), 0..) |holder, i| {
                if (self.isAwaited(@backingInt(holder))) job.deletion.owed.set(i);
            },
            else => |*effect| if (narrowingOf(effect)) |n| {
                job.holds.owed = self.isAwaited(n.computer);
            },
        }
    }

    /// Whether the mark of computer `id` waits for a change under way. The caller holds `stale_mutex`.
    fn isAwaited(self: *HelperDriver, id: u64) bool {
        return if (self.staleOf(id)) |st| st.waits else false;
    }

    /// Marks computer `n.computer` stale (`Stale`) until its lease holds narrowing `n`, and cuts
    /// its gvproxy now. With no place left to note it, which one place per computer the engine
    /// holds never lets happen, its helper is killed at once.
    fn markStale(self: *HelperDriver, n: Narrowing) void {
        self.markBehind(n, false);
    }

    /// As `markStale`. With `asked`, the narrowing is about to be issued again: the computer waits for it
    /// (`Stale.waits`), unless its mark holds another that is not.
    fn markBehind(self: *HelperDriver, n: Narrowing, asked: bool) void {
        const noted = noted: {
            self.stale_mutex.lock();
            defer self.stale_mutex.unlock();
            const st = self.staleFor(n.computer) orelse break :noted false;
            st.waits = asked and (st.waits or !st.stops);
            st.stops = true;
            st.epoch = @max(st.epoch, n.epoch);
            const secret = n.secret orelse break :noted true;
            if (std.mem.indexOfScalar(u64, &st.secrets, secret) != null) break :noted true;
            const at = std.mem.indexOfScalar(u64, &st.secrets, 0) orelse break :noted false;
            st.secrets[at] = secret;
            break :noted true;
        };
        // The engine's own thread comes here: it waits for no helper. What the monitor does not
        // watch, the stop of the stale computer cuts, which the monitor starts: with nothing to
        // watch it sleeps until it is woken.
        _ = self.cutWatched(n.computer);
        self.wakeMonitor();
        if (!noted) {
            _ = self.stale_overflow.fetchAdd(1, .monotonic);
            self.killWatched(n.computer);
        }
    }

    /// A lease `l` was written for computer `id`: what of its mark the lease now holds is lifted,
    /// and the mark with it once nothing is left.
    fn leaseWritten(self: *HelperDriver, id: u64, l: *const Lease) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return;
        if (l.policy.epoch >= st.epoch) st.epoch = 0;
        for (&st.secrets) |*secret| if (secret.* != 0 and !l.attaches(secret.*)) {
            secret.* = 0;
        };
        st.tidy();
    }

    /// Lifts from computer `id`'s mark every secret of `secrets`: the engine attaches each of
    /// them again, so a lease and a helper that hold it are what is asked, not wider. Called before the lease
    /// that holds them is written, so that lease lifts the mark rather than keeping it forever.
    fn unmarkAttached(self: *HelperDriver, id: u64, secrets: []const SecretCopy) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return;
        for (&st.secrets) |*secret| for (secrets) |*s| {
            if (secret.* != 0 and secret.* == s.id) secret.* = 0;
        };
        for (secrets) |*s| st.dropGiven(s.id);
        st.tidy();
    }

    /// Writes lease `l` of computer `id` in `dir` in the format version of its running helper (or
    /// the current version when no older helper runs), and lifts what of its mark it holds.
    fn writeLease(self: *HelperDriver, id: u64, dir: [:0]const u8, l: *const Lease) lease_mod.WriteVersionError!void {
        return self.writeLeaseVersion(id, dir, l, self.watchedLeaseVersion(id));
    }

    /// Writes lease `l` of computer `id` in `dir` in format `target_version`, and lifts what of
    /// its mark it holds.
    fn writeLeaseVersion(self: *HelperDriver, id: u64, dir: [:0]const u8, l: *const Lease, target_version: u16) lease_mod.WriteVersionError!void {
        try lease_mod.writeForVersion(dir, l, target_version);
        self.leaseWritten(id, l);
    }

    /// Writes lease `l` of computer `id` in `dir` in the current lease format (for stopped
    /// computers or fresh helper launches), and lifts what of its mark it holds.
    fn writeLeaseCurrent(self: *HelperDriver, id: u64, dir: [:0]const u8, l: *const Lease) lease_mod.WriteError!void {
        try lease_mod.write(dir, l);
        self.leaseWritten(id, l);
    }

    /// Lets go of the marks of computers `st` no longer holds.
    fn keepStaleOf(self: *HelperDriver, st: *const core.State) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        for (&self.stale) |*mark| if (mark.used and computerRow(st, @fromBackingInt(mark.computer)) == null) {
            mark.dropBack(self.gpa);
            mark.* = .{};
        };
    }

    /// Lets go of computer `id`'s mark and of its save: the computer is gone.
    fn forgetComputer(self: *HelperDriver, id: u64) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (&self.saves) |*one| if (one.computer == id) {
                one.* = .{};
            };
        }
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return;
        st.dropBack(self.gpa);
        st.* = .{};
    }

    /// Whether computer `id` is marked stale, and its network kept off.
    pub fn leaseStale(self: *HelperDriver, id: u64) bool {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        return if (self.staleOf(id)) |st| st.cuts() else false;
    }

    /// An effect that could not be handed to a thread ends at once. A narrowing among them
    /// reached neither the lease nor the helper: its computer is marked stale. Any effect but an
    /// import fails: this issue did nothing. An import gives up: it may be one issued again after
    /// the engine started, whose earlier issue may have placed it.
    fn notIssued(self: *HelperDriver, sink: *Sink, row: *const EffectRow) void {
        if (narrowingOf(&row.effect)) |n| self.markStale(n);
        const outcome: Outcome = if (isImport(&row.effect)) .gave_up else .{ .failed = .failed };
        self.answer(sink, row, outcome, null);
    }

    /// Whether `effect` is an import, which runs on the import threads.
    fn isImport(effect: *const core.Effect) bool {
        return switch (effect.*) {
            .import_files => true,
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => false,
            .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .answer_ask => false,
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .restore_checkpoint, .fork_computer => false,
            .open_link, .open_port, .close_port => false,
            .grant_service, .revoke_service => false,
        };
    }

    /// Hands the engine the result of `row`, whoever carried it out or could not, and ends the
    /// effect. The engine takes no pause of a computer an operation holds: what its helper said
    /// meanwhile was let go, and it is asked again now, after the result.
    fn answer(self: *HelperDriver, sink: *Sink, row: *const EffectRow, outcome: Outcome, summary: ?api.ImportSummary) void {
        {
            // The result and the end of the effect are one step: whoever takes the result may
            // issue the same effect again at once, and `issue` lets go of one still under way.
            self.mutex.lock();
            defer self.mutex.unlock();
            sink.completeWith(row, outcome, summary) catch |err| switch (err) {
                error.Full => {
                    _ = self.dropped.fetchAdd(1, .monotonic);
                },
            };
            self.unmarkBusy(row.id);
        }
        if (heldBy(&row.effect)) |computer| self.lookAt(@backingInt(computer));
    }

    fn isBusy(self: *const HelperDriver, id: core.ids.EffectId) bool {
        for (self.busy) |b| if (b) |e| if (e == id) return true;
        return false;
    }

    fn markBusy(self: *HelperDriver, id: core.ids.EffectId) bool {
        for (&self.busy) |*b| if (b.* == null) {
            b.* = id;
            return true;
        };
        return false;
    }

    fn unmarkBusy(self: *HelperDriver, id: core.ids.EffectId) void {
        for (&self.busy) |*b| if (b.*) |e| if (e == id) {
            b.* = null;
        };
    }

    // -----------------------------------------------------------------------------------------
    // Snapshots: on the engine's thread, while `issue` runs
    // -----------------------------------------------------------------------------------------

    const SnapError = error{ OutOfMemory, NoView };

    fn snapshot(self: *HelperDriver, row: *const EffectRow) SnapError!*Job {
        const job = try self.gpa.create(Job);
        job.* = .{ .row = row.* };
        errdefer job.deinit(self.gpa);
        const ends: ?core.ids.ComputerId = switch (row.effect) {
            .stop_computer => |e| e.computer,
            .drop_computer => |e| e.computer,
            .restore_checkpoint => |e| e.computer,
            else => null,
        };
        if (ends) |id| if (self.view) |v| if (computerRow(v.state(), id)) |c_row| {
            job.snap.helper_gen = c_row.helper_gen;
        };
        switch (row.effect) {
            .create_checkpoint => {
                if (self.view) |v| {
                    job.snap.restores_to = targetOf(v.state(), row.op);
                    job.snap.restart = restartOf(v.state(), row.op);
                }
                return job;
            },
            .stop_computer, .pause_computer, .resume_computer, .detach_secret, .delete_secret, .open_link, .answer_ask => return job,
            else => {},
        }
        const v = self.view orelse return error.NoView;
        const st = v.state();
        switch (row.effect) {
            .stop_computer, .pause_computer, .resume_computer, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .answer_ask => {},
            .import_files => job.snap.history = @backingInt(st.history),
            .setup_computer, .drop_computer => try self.snapNames(job, st),
            .start_computer => |e| {
                job.snap.policy = policyOf(st, e.computer);
                try self.snapSecrets(job, v, st, e.computer);
            },
            inline .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .grant_service, .revoke_service, .apply_extension => |*e, tag| {
                job.snap.policy = policyOf(st, e.change.computer);
                if (narrowingOf(&row.effect) == null) if (job.snap.policy) |*p| {
                    if (leasedPolicy(p, e.epoch)) |before| {
                        const back = try self.gpa.create(Back);
                        back.* = .{ .epoch = e.epoch, .before = before, .both = before };
                        job.snap.back = back;
                    } else |err| switch (err) {
                        // A policy no lease holds was never applied: the widening is not asked for.
                        error.BadPolicy => {},
                    }
                };
                if (job.snap.policy) |*p| switch (tag) {
                    .update_network_mode => p.mode = e.change.mode,
                    .allow_host => p.addHost(&e.change.host),
                    .revoke_host => p.removeHost(&e.change.host),
                    .read_host => p.addReadHost(&e.change.host),
                    .unread_host => p.removeReadHost(&e.change.host),
                    .change_rules => p.editRules(&e.change.edit),
                    // The grant's id is the number of the policy that makes it.
                    .grant_service => p.addService(.{ .port = e.change.port, .name = e.change.name, .grant = e.epoch }),
                    .revoke_service => p.removeService(e.change.port),
                    .apply_extension => p.applyExtension(st, &e.change),
                    else => comptime unreachable,
                };
            },
            .attach_secret => |e| {
                const one = try self.gpa.alloc(SecretCopy, 1);
                job.snap.secrets = one;
                fillSecret(&one[0], v, st, e.change.secret, e.change.env_var);
                if (one[0].missing) _ = self.secrets_missing.fetchAdd(1, .monotonic);
            },
            .restore_checkpoint => |e| {
                job.snap.policy = policyOf(st, e.computer);
                try self.snapSecrets(job, v, st, e.computer);
                job.snap.restart = restartOf(st, row.op);
            },
            .fork_computer => |e| {
                // The fork's own, never its source's: with no row its lease stays closed.
                job.snap.policy = policyOf(st, e.fork);
                try self.snapNames(job, st);
            },
            .open_port => job.snap.link_url = linkOf(st, row.op),
            .close_port => |e| job.snap.port_computer = portComputer(st, row.op, e.port),
        }
        return job;
    }

    /// Every computer the engine holds, those being made or dropped with them.
    fn snapNames(self: *HelperDriver, job: *Job, st: *const core.State) SnapError!void {
        var names: Names = .{};
        const seq = self.copyNames(&names, st);
        job.snap.names = try self.gpa.dupe(NameCopy, names.constSlice());
        job.snap.names_seq = seq;
    }

    /// Copies into `names` every computer `st` holds, and numbers the copy.
    fn copyNames(self: *HelperDriver, names: *Names, st: *const core.State) u64 {
        for (st.computers.constSlice()) |*row| names.appendAssumeCapacity(.{ .id = @backingInt(row.id), .name = row.name });
        self.names_seq += 1;
        return self.names_seq;
    }

    /// Every secret attached to `computer`, or being attached: an attach issued before this job has its
    /// turn first, and the engine may not have its result yet.
    fn snapSecrets(self: *HelperDriver, job: *Job, v: EngineView, st: *const core.State, computer: core.ids.ComputerId) SnapError!void {
        var n: usize = 0;
        for (st.attachments.constSlice()) |*a| n += @intFromBool(a.computer == computer);
        for (st.operations.constSlice()) |*op| n += @intFromBool(attachTo(op, computer) != null);
        const secrets = try self.gpa.alloc(SecretCopy, n);
        job.snap.secrets = secrets;
        var i: usize = 0;
        for (st.attachments.constSlice()) |*a| {
            if (a.computer != computer) continue;
            fillSecret(&secrets[i], v, st, a.secret, a.env_var);
            if (secrets[i].missing) _ = self.secrets_missing.fetchAdd(1, .monotonic);
            i += 1;
        }
        for (st.operations.constSlice()) |*op| {
            const change = attachTo(op, computer) orelse continue;
            fillSecret(&secrets[i], v, st, change.secret, change.env_var);
            secrets[i].attaching = true;
            i += 1;
        }
    }

    // -----------------------------------------------------------------------------------------
    // Workers
    // -----------------------------------------------------------------------------------------

    fn workerMain(self: *HelperDriver, client: *control.Client, at: usize) void {
        while (self.next(&self.queue, null, at)) |turn| self.serve(client, turn, at);
    }

    /// What `job` holds up while it runs.
    fn holdsOf(job: *const Job) Holds {
        return switch (job.row.effect) {
            inline .setup_computer, .start_computer, .stop_computer => |*e| .{ .locks = .{ @backingInt(e.computer), null } },
            inline .drop_computer, .restore_checkpoint => |*e| .{ .locks = .{ @backingInt(e.computer), null }, .disk = @backingInt(e.computer) },
            inline .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service, .attach_secret, .detach_secret => |*e| .{ .locks = .{ @backingInt(e.change.computer), null } },
            // The source's lock is taken only to make the disk of a stopped source (`forkDisk`): a
            // narrowing or a stop of the source never waits for its fork, which may take minutes.
            .fork_computer => |*e| .{ .locks = .{ @backingInt(e.fork), null }, .asks = @backingInt(e.source), .disk = @backingInt(e.source) },
            inline .pause_computer, .resume_computer, .answer_ask, .open_port => |*e| .{ .asks = @backingInt(e.computer) },
            // The core holds the computer meanwhile, but takes a narrowing of its policy: a checkpoint
            // takes no lock, so that a narrowing never waits for the disk.
            .create_checkpoint => |*e| .{ .asks = @backingInt(e.computer), .long = true, .disk = @backingInt(e.computer) },
            .close_port => .{ .asks = job.snap.port_computer },
            // A deletion holds up one holder a turn (`turnOf`). An import takes no lock, asks no helper,
            // and has its own threads.
            .delete_secret, .open_link, .import_files => .{},
        };
    }

    /// What a worker may take of `job` now; null when nothing. Of a deletion of a secret, the first
    /// holder that is free of those no worker took. The caller holds `mutex`.
    fn turnOf(self: *const HelperDriver, job: *Job) ?Turn {
        const holders = switch (job.row.effect) {
            .delete_secret => |*e| e.holders.constSlice(),
            else => &.{},
        };
        if (holders.len == 0) return if (self.mayTake(&job.holds)) .{ .job = job, .holds = job.holds } else null;
        for (holders, 0..) |holder, i| {
            if (job.deletion.taken.isSet(i)) continue;
            const holds: Holds = .{ .locks = .{ @backingInt(holder), null }, .owed = job.deletion.owed.isSet(i) };
            if (self.mayTake(&holds)) return .{ .job = job, .holds = holds, .holder = i };
        }
        return null;
    }

    /// Whether a worker may take now what holds up `holds`, the other workers at what they are at, so
    /// that computers whose helpers hang leave workers to the others. The caller holds `mutex`.
    ///
    /// - One job at a time takes a computer's lock: a second would only wait for it.
    /// - Such jobs leave one worker, so that what asks a helper without a lock, an answer to a
    ///   request held above all, never waits for them. What a computer waits for with its network ended
    ///   (`Holds.owed`) may take that one too.
    /// - Of these, a computer has at most half of the workers.
    /// - A doubted computer (`doubted`) has one worker for all of its jobs.
    /// - One job at a time is at a computer's disk, and none while another job has its lock, which may
    ///   start or end its helper.
    fn mayTake(self: *const HelperDriver, holds: *const Holds) bool {
        const workers: usize = @min(self.config.workers, workers_max);
        if (holds.slow()) {
            var slow: usize = 0;
            for (&self.serving) |*one| if (one.*) |*h| {
                slow += @intFromBool(h.slow());
            };
            if (slow >= @max(1, workers -| 1) and !holds.owed) return false;
        }
        for (holds.locks) |one| if (one) |id| {
            if (!self.mayLock(id)) return false;
        };
        if (holds.disk) |id| {
            for (&self.serving) |*one| if (one.*) |*h| if (h.disk == id) return false;
            if (!self.mayLock(id)) return false;
        }
        const id = holds.asks orelse return true;
        const under_way = self.underWay(id);
        if (self.isDoubted(id)) return under_way.locks + under_way.asks == 0;
        return under_way.asks < @max(1, workers / 2);
    }

    /// Whether no worker is at a job that keeps one more from taking computer `id`'s lock.
    fn mayLock(self: *const HelperDriver, id: u64) bool {
        const under_way = self.underWay(id);
        return under_way.locks == 0 and (under_way.asks == 0 or !self.isDoubted(id));
    }

    /// How many workers are at a job that takes computer `id`'s lock, and at one that asks its helper
    /// without it.
    fn underWay(self: *const HelperDriver, id: u64) struct { locks: usize, asks: usize } {
        var locks: usize = 0;
        var asks: usize = 0;
        for (&self.serving) |*one| if (one.*) |*h| {
            locks += @intFromBool(h.locksOf(id));
            asks += @intFromBool(h.asks == id);
        };
        return .{ .locks = locks, .asks = asks };
    }

    fn isDoubted(self: *const HelperDriver, id: u64) bool {
        return std.mem.indexOfScalar(u64, &self.doubted, id) != null;
    }

    /// Notes that computer `id`'s helper let something asked of it time out.
    fn doubt(self: *HelperDriver, id: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.isDoubted(id)) return;
        // Every computer has a place: one that goes gives its own back.
        const free = std.mem.indexOfScalar(u64, &self.doubted, 0) orelse return;
        self.doubted[free] = id;
    }

    /// Notes that this driver took `save`.
    fn noteSave(self: *HelperDriver, save: Save) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const at = for (&self.saves) |*one| {
            if (one.computer == save.computer) break one;
        } else for (&self.saves) |*one| {
            if (one.computer == 0) break one;
        } else return;
        at.* = save;
    }

    /// Whether this driver took `save` itself, and no engine before it.
    fn tookSave(self: *HelperDriver, save: Save) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.saves) |*one| if (one.computer == save.computer) return one.checkpoint == save.checkpoint;
        return false;
    }

    /// Notes that computer `id`'s helper answered, or is gone.
    fn trust(self: *HelperDriver, id: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const at = std.mem.indexOfScalar(u64, &self.doubted, id) orelse return;
        self.doubted[at] = 0;
        self.lookAgain();
    }

    /// Has the workers with nothing to do look at the queue again: a job they passed over may be
    /// taken now. The caller holds `mutex`.
    fn lookAgain(self: *HelperDriver) void {
        if (self.queue.len > 0) _ = c.pthread_cond_broadcast(&self.queue.cond);
    }

    /// An import thread: one import at a time, so that a long copy never holds a worker.
    fn importerMain(self: *HelperDriver) void {
        // An import asks no helper anything: this client is never connected.
        var client: control.Client = .{ .fd = -1 };
        while (self.next(&self.imports, &self.importers_idle, null)) |turn| self.serve(&client, turn, null);
    }

    /// Runs `turn` and, once its job is done, hands the job's result to the sink, unless the driver
    /// is being let go. `at` is the worker's place; an import thread has none.
    fn serve(self: *HelperDriver, client: *control.Client, turn: Turn, at: ?usize) void {
        const job = turn.job;
        const came: ?Outcome = self.run(client, turn) catch |err| switch (err) {
            error.Stopping => null,
        };
        if (turn.holder != null and !self.holderDone(job, came, at.?)) return;
        const outcome = if (turn.holder != null) job.deletion.outcome else came;
        if (outcome) |o| {
            if (self.sink) |s| self.answer(s, &job.row, o, job.summary);
            // A set read before the result carried a generation the engine did not hold yet: it
            // is handed over again after it.
            switch (job.row.effect) {
                .start_computer => |e| self.listenersAgain(@backingInt(e.computer)),
                .restore_checkpoint => |e| self.listenersAgain(@backingInt(e.computer)),
                .setup_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer, .import_files => {},
                .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => {},
                .answer_ask, .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .fork_computer, .open_link, .open_port, .close_port => {},
            }
        }
        self.mutex.lock();
        // Already done where its result was handed over (`answer`): this is for one with none.
        if (outcome == null or self.sink == null) self.unmarkBusy(job.row.id);
        if (at) |i| {
            self.serving[i] = null;
            self.lookAgain();
        }
        self.mutex.unlock();
        job.deinit(self.gpa);
    }

    /// Notes that the worker at place `at` is done with one holder of `job`, a deletion of a secret,
    /// with outcome `came`. Whether it was the last holder: `job` is then this worker's alone to end,
    /// and otherwise it is no longer its to touch.
    fn holderDone(self: *HelperDriver, job: *Job, came: ?Outcome, at: usize) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const d = &job.deletion;
        d.outcome = if (d.outcome != null and came != null) worse(d.outcome.?, came.?) else null;
        d.under_way -= 1;
        self.serving[at] = null;
        self.lookAgain();
        return d.under_way == 0 and d.taken.count() == job.row.effect.delete_secret.holders.len;
    }

    /// Whether the job `behind` others in `lane` would pass one of them that is of the same computer's
    /// disk (`Holds.disk`). The caller holds `mutex`.
    fn passesDisk(lane: *const Lane, behind: usize) bool {
        const id = lane.jobs[(lane.head + behind) % queue_capacity].holds.disk orelse return false;
        for (0..behind) |i| if (lane.jobs[(lane.head + i) % queue_capacity].holds.disk == id) return true;
        return false;
    }

    /// The next turn of `lane`, or null once the driver is let go: for the worker at place `at`, of the
    /// first job in line that it may take or take a part of (`turnOf`).
    fn next(self: *HelperDriver, lane: *Lane, idle: ?*usize, at: ?usize) ?Turn {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.stopping.load(.acquire)) return null;
            if (at) |i| {
                for (0..lane.len) |behind| {
                    if (passesDisk(lane, behind)) continue;
                    const turn = self.turnOf(lane.jobs[(lane.head + behind) % queue_capacity]) orelse continue;
                    self.serving[i] = turn.holds;
                    if (turn.holder) |holder| {
                        const d = &turn.job.deletion;
                        d.taken.set(holder);
                        d.under_way += 1;
                        if (d.taken.count() < turn.job.row.effect.delete_secret.holders.len) {
                            // It stays in the line, and another worker may take its next holder.
                            self.lookAgain();
                            return turn;
                        }
                    }
                    _ = lane.take(behind);
                    return turn;
                }
            } else if (lane.pop()) |job| return .{ .job = job };
            if (idle) |c_idle| c_idle.* += 1;
            const rc = c.pthread_cond_wait(&lane.cond, &self.mutex.inner);
            if (idle) |c_idle| c_idle.* -= 1;
            switch (rc) {
                .SUCCESS => {},
                // A wait that fails waits a moment instead, then looks again.
                else => {
                    self.mutex.unlock();
                    sys.sleepMs(self.config.poll_ms);
                    self.mutex.lock();
                },
            }
        }
    }

    fn stopped(self: *const HelperDriver) bool {
        return self.stopping.load(.acquire);
    }

    fn run(self: *HelperDriver, client: *control.Client, turn: Turn) Stopping!Outcome {
        const job = turn.job;
        const row = &job.row;
        return switch (row.effect) {
            .setup_computer => |*e| try self.setup(job, e),
            .start_computer => |e| self.startComputer(client, job, e),
            .stop_computer => |e| self.stopComputer(client, job, @backingInt(e.computer)),
            .pause_computer => |e| self.simple(client, @backingInt(e.computer), .pause),
            .resume_computer => |e| self.resumeComputer(client, @backingInt(e.computer)),
            .drop_computer => |e| self.drop(client, job, @backingInt(e.computer)),
            inline .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => |*e| self.applyPolicy(client, job, @backingInt(e.change.computer), e.epoch, e.narrowing),
            .answer_ask => |*e| self.answerAsk(client, e),
            .attach_secret => |e| self.attachSecret(client, job, @backingInt(e.change.computer), e.epoch),
            .detach_secret => |e| self.detachSecret(client, row.id, @backingInt(e.change.computer), @backingInt(e.change.secret), e.epoch),
            // With no holder there is nothing to wipe it from.
            .delete_secret => |*e| if (turn.holder) |i| self.wipeHolder(client, @backingInt(e.holders.constSlice()[i]), @backingInt(e.secret)) else .ok,
            .create_checkpoint => |e| {
                const outcome = try self.checkpoint(client, @backingInt(e.computer), @backingInt(e.checkpoint), &job.snap);
                switch (outcome) {
                    .ok => self.noteSave(.{ .computer = @backingInt(e.computer), .checkpoint = @backingInt(e.checkpoint) }),
                    .failed, .gave_up => {},
                }
                return forTrigger(e.trigger, outcome);
            },
            .restore_checkpoint => |e| self.restoreCheckpoint(client, job, e),
            .fork_computer => |*e| self.forkComputer(client, job, e),
            .open_link => |*e| self.openLink(e),
            .open_port => |*e| self.openPort(client, job, e),
            .close_port => |e| self.closePort(client, job, @backingInt(e.port)),
            // On an import thread: `issue` hands no import to a worker.
            .import_files => |*e| self.importFiles(job, e),
        };
    }

    /// Waits until the computer answers on SSH, at most `import_ssh_wait_ms`: a copy-in follows
    /// its computer's start, which is done once the helper booted, before sshd inside listens.
    /// Each try is one session that runs nothing; one that fails is tried again a second later.
    /// Past the bound, or once computer `id` has no helper and so nothing that could answer, the import
    /// goes on, and its stage says what came of it.
    fn waitSsh(self: *HelperDriver, id: u64, g: *const import.SshGuest) Stopping!void {
        const started = sys.tryAwakeNs() catch return;
        const bound = @as(u64, self.config.import_ssh_wait_ms) * std.time.ns_per_ms;
        while (true) {
            if (try self.sshAnswers(g)) return;
            switch (self.life(id)) {
                .gone => return,
                .alive, .unknown => {},
            }
            const now = sys.tryAwakeNs() catch return;
            if (now -| started > bound) return;
            var waited: u32 = 0;
            while (waited < self.config.import_ssh_retry_ms) : (waited += self.config.poll_ms) {
                if (self.stopped()) return error.Stopping;
                sys.sleepMs(self.config.poll_ms);
            }
        }
    }

    /// Whether one session into the computer ends well. One that cannot be started answers yes:
    /// the import's own session meets the same cause and reports it.
    fn sshAnswers(self: *HelperDriver, g: *const import.SshGuest) Stopping!bool {
        const proc = g.run(self.gpa, "exit 0") catch |err| switch (err) {
            error.SpawnFailed, error.OutOfMemory, error.BadArgument => return true,
        };
        var session = import.guest.Session.begin(proc, &self.stopping, .{ .first_ms = 20_000, .total_ms = 30_000 });
        const ended = session.finish() catch |err| switch (err) {
            error.Stopping => return error.Stopping,
            error.TimedOut, error.WaitFailed => return false,
        };
        return switch (ended.exit) {
            .code => |code| code == 0,
            .signal => false,
        };
    }

    /// Copies the file or folder `e` names from the Mac into its computer (`import.run`), over
    /// the computer's SSH, and keeps what was sent in `job.summary`. The journal is the
    /// computer's `imports/` folder; the key is the effect, its operation and the engine's
    /// history, so an effect issued again after a restart finds its own journal.
    fn importFiles(self: *HelperDriver, job: *Job, e: *const core.effects.ImportFiles) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        // With no journal to read, whether an earlier issue of this import placed it is unknown.
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return .gave_up;
        var journal_buf: sys.PathBuf = undefined;
        const journal_dir = sys.pathZ(&journal_buf, "{s}/imports", .{dir}) catch |err| switch (err) {
            error.NameTooLong => return .gave_up,
        };
        // The session the managed SSH entry would open (`writeSsh`), every option given.
        const guest: import.Guest = self.config.import_guest orelse .{ .ssh = .{
            .ravine = self.config.ravine_bin,
            .data_dir = self.config.data_dir,
            .dir = dir,
            .computer = id,
            .user = self.config.ssh_user,
            .home = sys.getenv("HOME"),
        } };
        switch (guest) {
            .ssh => |*g| try self.waitSsh(id, g),
            .local, .remote => {},
        }
        const ctx: import.Context = .{
            .spec = .{
                .source = e.spec.source.slice(),
                .dest = e.spec.dest.slice(),
                .include_ignored = e.spec.include_ignored,
                .include_env = e.spec.include_env,
                .https_remotes = e.spec.https_remotes,
            },
            .key = .{ .effect = @backingInt(job.row.id), .op = @backingInt(job.row.op), .history = job.snap.history },
            .journal_dir = journal_dir,
            .guest = guest,
            .stopping = &self.stopping,
            .excludes_home = self.config.import_excludes_home,
        };
        return switch (import.run(self.gpa, &ctx)) {
            .done => |s| {
                job.summary = importSummary(s);
                return .ok;
            },
            .failed => |f| {
                job.summary = if (f.summary) |s| importSummary(s) else null;
                return switch (f.why) {
                    .source_unreadable => .{ .failed = .source_unreadable },
                    .destination_exists => .{ .failed = .destination_exists },
                    .too_large => .{ .failed = .import_too_large },
                    .source_changed => .{ .failed = .source_changed },
                    .guest_disk_full => .{ .failed = .guest_disk_full },
                    .nothing_to_import => .{ .failed = .nothing_to_import },
                    .failed => .{ .failed = .failed },
                    // The commit's session was lost: the copy may be in place.
                    .unknown => .gave_up,
                    // The teardown: the engine issues the import again when it starts.
                    .stopping => error.Stopping,
                };
            },
        };
    }

    fn computerDir(self: *const HelperDriver, buf: *sys.PathBuf, id: u64) ?[:0]const u8 {
        var name: [18]u8 = undefined;
        return sys.pathZ(buf, "{s}/computers/{s}", .{ self.config.data_dir, lease_mod.folderName(&name, id) }) catch null;
    }

    /// `{data}/computers/`, `{data}/h/` and the computer's folder, each private to the user.
    fn makeDirs(self: *const HelperDriver, dir: [:0]const u8) error{Failed}!void {
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "computers", "h" }) |sub| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ self.config.data_dir, sub }) catch return error.Failed;
            sys.mkdirPrivate(p) catch return error.Failed;
        }
        sys.mkdirPrivate(dir) catch return error.Failed;
    }

    /// The job's policy in the lease, numbered `epoch`, unless the lease holds a newer one.
    fn leasePolicy(self: *const HelperDriver, l: *Lease, job: *const Job, epoch: u64) error{BadPolicy}!void {
        _ = self;
        const p = if (job.snap.policy) |*p| p else return;
        if (epoch < l.policy.epoch) return if (p.overflow) error.BadPolicy;
        l.policy = try leasedPolicy(p, epoch);
    }

    /// `p` as a lease holds it, numbered `epoch`.
    fn leasedPolicy(p: *const PolicyCopy, epoch: u64) error{BadPolicy}!lease_mod.Policy {
        if (p.overflow) return error.BadPolicy;
        var policy: lease_mod.Policy = .{ .epoch = epoch, .mode = leaseMode(p.mode) };
        for (p.hosts.constSlice()) |*h| policy.hosts.add(h.slice()) catch return error.BadPolicy;
        for (p.read_hosts.constSlice()) |*h| policy.read_hosts.add(h.slice()) catch return error.BadPolicy;
        policy.ask_unlisted = p.ask_unlisted;
        for (p.rules.constSlice()) |*r| policy.rules.add(try leaseRule(r)) catch return error.BadPolicy;
        for (p.services.constSlice()) |*g| {
            const sv = lease_mod.Service.init(g.port, g.grant, g.name.slice()) catch return error.BadPolicy;
            policy.services.add(sv) catch return error.BadPolicy;
        }
        return policy;
    }

    /// The secrets attached to the computer, as the lease names them. One that was being attached is
    /// attached when the lease of before names it: its attach had its turn, and was not refused. One
    /// the lease does not name is left to its attach.
    fn leaseSecrets(self: *const HelperDriver, l: *Lease, secrets: []const SecretCopy) error{TooMany}!void {
        _ = self;
        const before = l.*;
        l.secrets = @splat(0);
        l.secret_count = 0;
        for (secrets) |*s| {
            if (l.attaches(s.id) or (s.attaching and !before.attaches(s.id))) continue;
            if (l.secret_count == lease_mod.secrets_max) return error.TooMany;
            l.secrets[l.secret_count] = s.id;
            l.secret_count += 1;
        }
    }

    /// Writes the SSH entries at the end of `job`, which made a computer, dropped one, or could not.
    fn refreshSsh(self: *HelperDriver, job: *const Job) void {
        self.refreshNames(job.snap.names orelse return, job.snap.names_seq);
    }

    /// Writes the SSH entries of the computers of the last copy of the names, which is `names` unless
    /// one numbered above `seq` was handed in: the jobs end in any order.
    fn refreshNames(self: *HelperDriver, names: []const NameCopy, seq: u64) void {
        self.ssh_mutex.lock();
        defer self.ssh_mutex.unlock();
        if (seq > self.ssh_names_seq) {
            self.ssh_names_seq = seq;
            self.ssh_names = .{};
            for (names) |*one| self.ssh_names.appendAssumeCapacity(one.*);
        }
        // Some are being made or dropped, and it is not known which will be there: the folder of each
        // says which are now, and the end of its job has the entries written again.
        var there: Names = .{};
        for (self.ssh_names.constSlice()) |*one| {
            var dir_buf: sys.PathBuf = undefined;
            if (exists(self.computerDir(&dir_buf, one.id) orelse continue)) there.appendAssumeCapacity(one.*);
        }
        self.writeSsh(there.constSlice()) catch |err| switch (err) {
            else => _ = self.ssh_failures.fetchAdd(1, .monotonic),
        };
    }

    /// Writes the SSH entries as the engine starts, of the computers `st` holds: an entry names the
    /// program of the Ravine that wrote it, which may have been moved since, and one that could not be
    /// written then, or was set aside for a name now free, is written. On a thread of its own: the
    /// engine's waits for no flush. Which are set aside is found first, for whoever asks at once.
    fn startSshWriter(self: *HelperDriver, st: *const core.State) void {
        self.finishSshStart();
        var names: Names = .{};
        const seq = self.copyNames(&names, st);
        self.keepAside(names.constSlice(), &(self.findTaken(names.constSlice()) catch |err| switch (err) {
            // Not found out: no name is known to be free.
            error.OutOfMemory, error.NameTooLong => Taken{ .unread = true },
        }), .before);
        self.ssh_writer = std.Thread.spawn(.{}, writeSshAtStart, .{ self, names, seq }) catch |err| switch (err) {
            // The next change of the computers writes them.
            error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => {
                _ = self.ssh_failures.fetchAdd(1, .monotonic);
                return;
            },
        };
    }

    fn writeSshAtStart(self: *HelperDriver, names: Names, seq: u64) void {
        self.refreshNames(names.constSlice(), seq);
    }

    /// Waits until the entries `setView` has written are written.
    pub fn finishSshStart(self: *HelperDriver) void {
        if (self.ssh_writer) |t| t.join();
        self.ssh_writer = null;
    }

    /// Which names the user's settings or a server's address take, each at the place of its computer.
    const Taken = struct {
        by: [core.limits.computers]bool = @splat(false),
        /// The user's settings cannot be read as safe: no name is known to be free.
        unread: bool = false,

        fn has(t: *const Taken, i: usize) bool {
            return t.unread or t.by[i];
        }
    };

    fn findTaken(self: *HelperDriver, names: []const NameCopy) error{ OutOfMemory, NameTooLong }!Taken {
        std.debug.assert(names.len <= core.limits.computers);
        var aliases: [core.limits.computers][]const u8 = undefined;
        for (names, aliases[0..names.len]) |*name, *alias| alias.* = name.name.slice();
        var taken: Taken = .{};
        if (self.config.user_ssh_config) |user_cfg| {
            var user_cfg_buf: sys.PathBuf = undefined;
            const path = try sys.pathZ(&user_cfg_buf, "{s}", .{user_cfg});
            ssh.include.aliasCollisions(self.gpa, path, aliases[0..names.len], taken.by[0..names.len]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => taken.unread = true,
            };
        }
        try self.takenByServers(aliases[0..names.len], taken.by[0..names.len]);
        return taken;
    }

    /// Has the computers of `names` whose name is `taken` said to be set aside. Before their entries are
    /// written one that was set aside stays so: its entry is in no other file yet.
    fn keepAside(self: *HelperDriver, names: []const NameCopy, taken: *const Taken, when: enum { before, written }) void {
        self.ssh_aside_mutex.lock();
        defer self.ssh_aside_mutex.unlock();
        const was_aside: []const u64 = switch (when) {
            .before => self.ssh_aside.constSlice(),
            .written => &.{},
        };
        var aside: api.List(u64, core.limits.computers) = .{};
        for (names, 0..) |*name, i| {
            const was = std.mem.indexOfScalar(u64, was_aside, name.id) != null;
            if (taken.has(i) or was) aside.appendAssumeCapacity(name.id);
        }
        self.ssh_aside = aside;
    }

    /// Writes the entries of the computers of `names`: those the user's settings include, and in a
    /// file of its own that no settings include, for `ssh -F`, each whose name a `Host` line of the
    /// user's or the address of a server takes. Its entry is set aside: `ssh <name>`, the user's and
    /// Ravine's own to the server, goes on reaching that host, and the other computers keep their
    /// entries. When the user's settings cannot be read as safe, no name is known to be free: every
    /// entry is set aside, and the file they include stays as it is.
    fn writeSsh(self: *HelperDriver, names: []const NameCopy) !void {
        const taken = try self.findTaken(names);
        self.keepAside(names, &taken, .before);

        const paths = try self.gpa.alloc([2]sys.PathBuf, names.len);
        defer self.gpa.free(paths);
        const entries = try self.gpa.alloc(ssh.config.Entry, names.len);
        defer self.gpa.free(entries);
        // The entries set aside are the last of `entries`, the others the first.
        var n: usize = 0;
        var aside_from: usize = names.len;
        for (names, paths, 0..) |*name, *path, i| {
            const alias = name.name.slice();
            // A computer whose name ssh cannot take as a host has no entry.
            if (!ssh.names.validAlias(alias)) continue;
            var dir_buf: sys.PathBuf = undefined;
            const dir = self.computerDir(&dir_buf, name.id) orelse return error.NameTooLong;
            const at = if (taken.has(i)) at: {
                aside_from -= 1;
                break :at aside_from;
            } else at: {
                n += 1;
                break :at n - 1;
            };
            entries[at] = .{
                .alias = alias,
                .user = self.config.ssh_user,
                .identity_file = try sys.pathZ(&path[0], "{s}/ssh/id_ed25519", .{dir}),
                .known_hosts_file = try sys.pathZ(&path[1], "{s}/ssh/known_hosts", .{dir}),
                .computer = name.id,
            };
        }
        var ssh_buf: sys.PathBuf = undefined;
        const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{self.config.data_dir});
        const text = try self.gpa.alloc(u8, ssh.config.text_max);
        defer self.gpa.free(text);
        const opts: ssh.config.Options = .{ .ravine = self.config.ravine_bin, .data_dir = self.config.data_dir };
        // First, so that a computer whose entry leaves the other file has one at every moment.
        var aside_buf: sys.PathBuf = undefined;
        const is_any_aside = aside_from < names.len;
        if (is_any_aside or exists(try sys.pathZ(&aside_buf, "{s}/{s}", .{ ssh_dir, ssh.include.aside_conf_name }))) {
            try ssh.config.writeManaged(self.gpa, ssh_dir, ssh.include.aside_conf_name, text, opts, entries[aside_from..], null);
        }
        if (!taken.unread) try ssh.config.writeManaged(self.gpa, ssh_dir, ssh.include.local_conf_name, text, opts, entries[0..n], null);
        self.keepAside(names, &taken, .written);
        if (is_any_aside) _ = self.ssh_failures.fetchAdd(1, .monotonic);
        try ssh.include.ensureRavineConf(self.gpa, self.config.data_dir);
    }

    /// Marks in `taken` each of `aliases` that is the address of a registered server.
    fn takenByServers(self: *HelperDriver, aliases: []const []const u8, taken: []bool) error{OutOfMemory}!void {
        var servers = io.hosts.Registry.load(self.gpa, self.config.data_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // No server is reached from a list that does not read.
            error.Damaged, error.ReadFailed, error.NameTooLong => return,
        };
        defer servers.deinit();
        for (servers.hosts.items) |*h| {
            const at = std.mem.indexOfScalar(u8, h.ssh_target, '@');
            const address = if (at) |i| h.ssh_target[i + 1 ..] else h.ssh_target;
            // ssh compares a host with a pattern in any case.
            for (aliases, taken) |alias, *one| if (std.ascii.eqlIgnoreCase(alias, address)) {
                one.* = true;
            };
        }
    }

    /// Takes the lock of `computer`, which no other computer shares: what holds it may wait for the
    /// computer's helper. `unlockComputer` lets it go.
    fn lockComputer(self: *HelperDriver, computer: u64) *ComputerLock {
        const lock = place: {
            self.computer_locks_mutex.lock();
            defer self.computer_locks_mutex.unlock();
            var free: ?*ComputerLock = null;
            for (&self.computer_locks) |*l| {
                if (l.users == 0) {
                    if (free == null) free = l;
                } else if (l.computer == computer) {
                    l.users += 1;
                    break :place l;
                }
            }
            break :place placeLock(free, computer);
        };
        lock.mutex.lock();
        return lock;
    }

    /// The lock of `computer` when nobody holds it or waits for it; null otherwise. `unlockComputer`
    /// lets it go.
    fn tryLockComputer(self: *HelperDriver, computer: u64) ?*ComputerLock {
        self.computer_locks_mutex.lock();
        defer self.computer_locks_mutex.unlock();
        var free: ?*ComputerLock = null;
        for (&self.computer_locks) |*l| {
            if (l.users == 0) {
                if (free == null) free = l;
            } else if (l.computer == computer) return null;
        }
        const lock = placeLock(free, computer);
        // Whoever let it go last did so before it gave its place back: nobody holds it.
        lock.mutex.lock();
        return lock;
    }

    /// Gives `computer` the place `free`, for its first user: there is one for each lock the
    /// threads can hold at once. The caller holds `computer_locks_mutex`.
    fn placeLock(free: ?*ComputerLock, computer: u64) *ComputerLock {
        const l = free.?;
        l.computer = computer;
        l.users = 1;
        return l;
    }

    fn unlockComputer(self: *HelperDriver, lock: *ComputerLock) void {
        lock.mutex.unlock();
        self.computer_locks_mutex.lock();
        defer self.computer_locks_mutex.unlock();
        lock.users -= 1;
    }

    // --- setup and drop

    fn setup(self: *HelperDriver, job: *Job, e: *const core.effects.SetupComputer) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        const outcome = try self.setupLocked(job, e);
        switch (outcome) {
            .failed, .gave_up => self.removeUnmade(id, @backingInt(job.row.id)),
            .ok => {},
        }
        self.refreshSsh(job);
        return outcome;
    }

    /// Removes the folder of computer `id`, whose setup or fork `effect` failed: the core keeps no
    /// computer of it, so no drop ever comes for its disk. Only one that effect made: a folder with
    /// a lease of another, or one that does not read, is not its own.
    fn removeUnmade(self: *HelperDriver, id: u64, effect: u64) void {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return;
        if (readLease(dir)) |l| {
            if (l.effect != effect or l.generation != 0) return;
        } else |err| switch (err) {
            error.NotFound => {},
            error.Damaged, error.VersionNewer => return,
        }
        removeTree(self.gpa, dir, 4) catch |err| switch (err) {
            // What cannot be removed stays: nothing runs from it.
            error.Failed => {},
        };
    }

    fn setupLocked(self: *HelperDriver, job: *Job, e: *const core.effects.SetupComputer) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        self.makeDirs(dir) catch return failed;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dir, storage.chain.disk_name }) catch return failed;
        // A computer whose name a `ravine` laid a claim under is made from a recipe: its disk
        // and its token are the claim's (`made-from-a-recipe`), and no base is copied.
        if (!exists(disk)) {
            _ = recipes.claim.take(&sys.real, self.gpa, self.config.data_dir, e.name.slice(), id, dir) catch return failed;
        }
        recipes.claim.settle(&sys.real, self.gpa, self.config.data_dir, id);
        if (!exists(disk)) {
            var base_buf: sys.PathBuf = undefined;
            const base = sys.pathZ(&base_buf, "{s}", .{self.config.base_disk_path}) catch return failed;
            if (!exists(base) and self.config.auto_prepare_base_image) {
                base_image.ensureReady(self.gpa, .{
                    .base_disk_path = self.config.base_disk_path,
                    .helper_bin = self.config.helper_bin,
                    .kernel_path = self.config.kernel_path,
                    .libkrun_path = self.config.libkrun_path,
                    .spec = self.config.base_image_spec orelse .{},
                    .read_env_overrides = self.config.base_image_spec == null,
                    .stopping = &self.stopping,
                    .poll_ms = self.config.base_prep_poll_ms,
                    .prep_runner = self.config.base_prep_runner,
                }) catch |err| switch (err) {
                    error.NoSpace => return .{ .failed = .disk_too_small },
                    error.Cancelled => return error.Stopping,
                    error.Offline,
                    error.ChecksumMismatch,
                    error.ImageRefused,
                    error.PrepFailed,
                    error.RuntimeMissing,
                    error.IoFailed,
                    error.OutOfMemory,
                    => return failed,
                };
            }
            var tmp_buf: sys.PathBuf = undefined;
            const tmp = sys.pathZ(&tmp_buf, "{s}/{s}", .{ dir, unfinished.disk_tmp_name }) catch return failed;
            // The base disk may be a link to one on another drive, which a copy does not follow.
            var real_buf: [sys.path_max]u8 = undefined;
            const real = sys.realpath(base, &real_buf) catch return failed;
            var from_buf: sys.PathBuf = undefined;
            const from = sys.pathZ(&from_buf, "{s}", .{real}) catch return failed;
            // Every copy of the base has its host key and its machine id. The token is there before the
            // disk is: a computer never boots without the order to make its own.
            writeToken(dir) catch return failed;
            cloneFile(from, tmp) catch |err| return switch (err) {
                error.NoSpace => .{ .failed = .disk_too_small },
                error.Failed => failed,
            };
            sys.rename(tmp, disk) catch return failed;
            sys.flushDir(dir) catch return failed;
        }
        // A lease already there is this setup's own, from a try before a restart.
        if (readLease(dir)) |_| {} else |err| switch (err) {
            error.NotFound => {
                var l: Lease = .{ .computer = id, .effect = @backingInt(job.row.id) };
                l.policy.mode = leaseMode(e.network_mode);
                self.writeLeaseCurrent(id, dir, &l) catch return failed;
            },
            error.Damaged, error.VersionNewer => return failed,
        }
        // A computer with a token of its own makes its own host keys at its first boot, as a
        // fork does: the base's is not its. One without was made by an earlier Ravine, and has the
        // base's.
        var token_buf: sys.PathBuf = undefined;
        const own_identity = exists(sys.pathZ(&token_buf, "{s}/{s}", .{ dir, recipes.builder.fork_token_file }) catch return failed);
        self.provideSsh(dir, null, if (own_identity) null else id) catch return failed;
        return .ok;
    }

    /// Gives the computer in `dir` what its managed SSH entry names: `ssh/id_ed25519`, the key
    /// `ssh` signs in with, copied from `from` (a source's folder) or else from beside the base
    /// disk; and, for a computer that boots with the base's own host keys (`pin` its id), as those an
    /// earlier Ravine made do, `ssh/known_hosts` pinning the host key `prep-base.sh` saved beside the
    /// base, as `ravine-<id>`, the entry's HostKeyAlias. Every other computer pins nothing here: it
    /// makes its own host keys at its first boot, and the helper pins them at the first SSH
    /// connection. A file already there is kept, also one another writer puts
    /// there between the check and the write, and a file missing beside the base, as on a disk
    /// made for tests, gives nothing.
    fn provideSsh(self: *const HelperDriver, dir: [:0]const u8, from: ?[:0]const u8, pin: ?u64) error{Failed}!void {
        var ssh_buf: sys.PathBuf = undefined;
        const ssh_dir = sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}) catch return error.Failed;
        sys.mkdirPrivate(ssh_dir) catch return error.Failed;
        var have_buf: sys.PathBuf = undefined;
        if (!exists(sys.pathZ(&have_buf, "{s}/{s}", .{ ssh_dir, ssh_identity }) catch return error.Failed)) {
            var src_buf: sys.PathBuf = undefined;
            const key = if (from) |f| blk: {
                const p = sys.pathZ(&src_buf, "{s}/ssh/{s}", .{ f, ssh_identity }) catch return error.Failed;
                break :blk try readOptional(self.gpa, p) orelse try self.readBeside(ssh_identity);
            } else try self.readBeside(ssh_identity);
            if (key) |k| {
                defer {
                    std.crypto.secureZero(u8, k);
                    self.gpa.free(k);
                }
                _ = sys.writeFileNew(ssh_dir, ssh_identity, k) catch return error.Failed;
            }
        }
        const id = pin orelse return;
        if (exists(sys.pathZ(&have_buf, "{s}/known_hosts", .{ssh_dir}) catch return error.Failed)) return;
        const text = try self.readBeside(base_host_key) orelse return;
        defer self.gpa.free(text);
        var line: [ssh_file_max + 64]u8 = undefined;
        const pinned = ssh.hostkey.knownHostsLineOfPublicKey(&line, id, text) orelse return;
        _ = sys.writeFileNew(ssh_dir, "known_hosts", pinned) catch return error.Failed;
    }

    /// The file `name` beside the base disk, or null when there is none.
    fn readBeside(self: *const HelperDriver, name: []const u8) error{Failed}!?[]u8 {
        const base_dir = std.fs.path.dirname(self.config.base_disk_path) orelse ".";
        var buf: sys.PathBuf = undefined;
        return readOptional(self.gpa, sys.pathZ(&buf, "{s}/{s}", .{ base_dir, name }) catch return error.Failed);
    }

    fn drop(self: *HelperDriver, client: *control.Client, job: *Job, id: u64) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        const ended = self.helperOf(id, job);
        const outcome = try self.dropLocked(client, id);
        self.refreshSsh(job);
        switch (outcome) {
            .failed => self.sayStopped(id, ended),
            .ok, .gave_up => {},
        }
        return outcome;
    }

    fn dropLocked(self: *HelperDriver, client: *control.Client, id: u64) Stopping!Outcome {
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        // A job whose helper ended on its own is still loaded: it goes with its computer.
        self.bootout(id);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        removeTree(self.gpa, dir, 4) catch return failed;
        self.forgetComputer(id);
        const sockets: control.Sockets = .{ .data_dir = self.config.data_dir, .computer = id };
        sockets.remove() catch return failed;
        return .ok;
    }

    // --- start and stop

    fn startComputer(self: *HelperDriver, client: *control.Client, job: *Job, e: core.effects.StartComputer) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch |err| switch (err) {
            error.NotFound => Lease{ .computer = id },
            error.Damaged, error.VersionNewer => return failed,
        };
        l.computer = id;
        l.generation = e.helper_gen;
        l.run = true;
        l.fence_effect = 0;
        l.effect = @max(l.effect, @backingInt(job.row.id));
        self.leasePolicy(&l, job, e.policy_epoch) catch return failed;
        self.leaseSecrets(&l, job.snap.secrets) catch return failed;
        self.unmarkAttached(id, job.snap.secrets);
        self.writeLeaseCurrent(id, dir, &l) catch return failed;
        return self.bootAndHand(client, job, dir, &l, @backingInt(job.row.id), .run);
    }

    /// Launches the helper the lease names, unless it already runs, waits until it reports it
    /// booted, hands it the attached secrets, and watches it. A start that does not boot in its
    /// time is given up (rule 10).
    fn bootAndHand(self: *HelperDriver, client: *control.Client, job: *Job, dir: [:0]const u8, l: *const Lease, effect: u64, restart: Restart) Stopping!Outcome {
        const id = l.computer;
        const gen: u32 = std.math.cast(u32, l.generation) orelse return failed;
        var pid: ?c.pid_t = null;
        var lifeline: ?sys.Fd = null;
        const booted = switch (try self.ask(client, id, .status)) {
            .status => |s| s.generation == l.generation and phaseBooted(s.phase),
            .ok, .err, .keyed, .absent, .lost => false,
        };
        if (!booted) {
            // What an earlier helper was asked back is in no lease: this one never applied it.
            self.helperGone(id);
            const launched = self.launch(dir, id, gen) catch return self.giveUp(dir, l, effect, null);
            pid = launched.pid;
            lifeline = launched.lifeline;
            const waited = self.waitBooted(client, id, l.generation, &pid) catch |err| switch (err) {
                error.Stopping => {
                    // The driver is let go before the helper booted: the helper it launched is
                    // ended, and the start, issued again, launches another.
                    abandonLaunch(pid, lifeline);
                    return error.Stopping;
                },
            };
            switch (waited) {
                .booted => {},
                .timed_out => {
                    if (lifeline) |fd| sys.close(fd);
                    const how = self.giveUp(dir, l, effect, pid);
                    switch (how) {
                        // Nothing watches it: it is collected once it ended.
                        .gave_up => if (pid) |p| self.collectLater(p),
                        .ok, .failed => {},
                    }
                    return how;
                },
            }
        }
        // One that an earlier engine started may have held the computer already, still booting: the
        // helper launched here then ends by itself, and neither its process nor its lifeline is
        // the booted one's. The monitor takes that one's line.
        if (!self.isListening(id, pid)) {
            abandonLaunch(pid, lifeline);
            pid = null;
            lifeline = null;
        }
        // The helper booted: from here on it is watched, whatever comes of the rest.
        self.watch(id, gen, pid, lifeline);
        // The engine holds the helper's lifeline before the start is done: a narrowing relies on
        // it. A helper that gives none is not started.
        if (!try self.waitLifeline(id, gen)) return self.stopOrGiveUp(client, dir, l, effect, pid);
        // Every secret the lease attaches is handed to it before the start is done.
        for (job.snap.secrets) |*s| {
            if (s.missing or !l.attaches(s.id)) continue;
            switch (try self.askSecret(client, id, s, l.policy.epoch)) {
                .ok => {},
                .err, .status, .keyed, .absent, .lost => {
                    var line: [256]u8 = undefined;
                    helper_daemon.logLine(dir, std.fmt.bufPrint(&line, "ravine-engine: the secret {s} could not be handed to the computer, which is not started: detach it, or add it again\n", .{s.name.slice()}) catch "");
                    return self.stopOrGiveUp(client, dir, l, effect, pid);
                },
            }
        }
        switch (restart) {
            .none, .run => {},
            .pause => switch (try self.ask(client, id, .pause)) {
                .ok => {},
                .err, .status, .keyed, .absent, .lost => return self.unpaused(client, dir, id, gen),
            },
        }
        return .ok;
    }

    /// Whether the child `pid` that this driver launched is the helper that listens on computer `id`'s
    /// socket. A null one is not: it ended, or none was launched. One the kernel does not say
    /// otherwise of is taken to be.
    fn isListening(self: *const HelperDriver, id: u64, pid: ?c.pid_t) bool {
        const mine = pid orelse return false;
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return true;
        return mine == (peer.pidAt(path, sys.geteuid()) orelse return true);
    }

    /// Stops the helper of a start that cannot be finished, and gives the start up: one that would
    /// not stop is killed by the give-up. A computer never runs without a secret it was given.
    fn stopOrGiveUp(self: *HelperDriver, client: *control.Client, dir: [:0]const u8, l: *const Lease, effect: u64, pid: ?c.pid_t) Stopping!Outcome {
        const still: ?c.pid_t = switch (try self.stopHelper(client, l.computer)) {
            .stopped => null,
            .still_running => pid,
        };
        return self.giveUp(dir, l, effect, still);
    }

    /// A restore of a paused computer whose new helper did not pause: the computer is never left
    /// running as if paused. Its helper is stopped, and its exit, of the generation the swap
    /// launched, reaches the sink before the restore's result: the swap ran, and the core lands
    /// the computer stopped.
    fn unpaused(self: *HelperDriver, client: *control.Client, dir: [:0]const u8, id: u64, gen: u32) Stopping!Outcome {
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        return self.restoredStopped(dir, id, gen);
    }

    /// Gives up a start (rule 10): the fence is flushed, then the lock read. A free lock fails
    /// the start; a helper that holds it may still run, and is killed.
    fn giveUp(self: *HelperDriver, dir: [:0]const u8, l: *const Lease, effect: u64, pid: ?c.pid_t) Outcome {
        var fenced: Lease = undefined;
        const how = lease_mod.giveUpStart(dir, l, effect, &fenced) catch return .gave_up;
        switch (how) {
            .failed => {
                // One that did not come to the lock in its time would take it later, and exit once
                // it read the lease; one that then hung would keep the computer from starting.
                abandonLaunch(pid, null);
                return failed;
            },
            .helper_may_live => {
                self.kill(l.computer, pid, null);
                // The core shows the computer not observed until it is told of this helper's exit. It is
                // watched without the child killed above, which may not be the one that holds the lock:
                // once that child is collected, its number is the system's to give again.
                if (std.math.cast(u32, l.generation)) |gen| self.watch(l.computer, gen, null, null);
                return .gave_up;
            },
        }
    }

    /// Whether the engine comes to hold the lifeline of helper `gen` of computer `id`, which the
    /// monitor takes, within `cmd_timeout_ms`: a helper has none to give while its gvproxy starts
    /// again, as it does once the engine that held the last one ended.
    fn waitLifeline(self: *HelperDriver, id: u64, gen: u32) Stopping!bool {
        const deadline = deadlineIn(self.config.cmd_timeout_ms);
        var looks: Looks = .{};
        while (true) {
            const held = self.lifelineOf(id, gen) orelse return false;
            if (held) return true;
            if (self.stopped()) return error.Stopping;
            if (passed(deadline) or self.leaseStale(id)) return false;
            self.askLifelineNow(id);
            looks.sleep(self.config.poll_ms);
        }
    }

    const Booted = enum { booted, timed_out };

    fn waitBooted(self: *HelperDriver, client: *control.Client, id: u64, generation: u64, pid: *?c.pid_t) Stopping!Booted {
        const deadline = deadlineIn(self.config.start_timeout_ms);
        var looks: Looks = .{};
        while (true) {
            if (self.stopped()) return error.Stopping;
            const rem_ms = deadlineLeftMs(deadline);
            if (rem_ms == 0) return .timed_out;
            const ask_ms: u32 = @min(self.config.cmd_timeout_ms, rem_ms);
            switch (try self.askWithin(client, id, .status, ask_ms)) {
                .status => |s| if (s.generation == generation and phaseBooted(s.phase)) {
                    return if (passed(deadline)) .timed_out else .booted;
                },
                .ok, .err, .keyed, .absent, .lost => {},
            }
            // A child that ended is reaped: whether its helper is gone is the lock's to say.
            if (pid.*) |p| {
                if (spawn.reap(p)) |ended| {
                    if (ended != null) pid.* = null;
                } else |err| switch (err) {
                    error.WaitFailed => pid.* = null,
                }
            }
            const left_ms = deadlineLeftMs(deadline);
            if (left_ms == 0) return .timed_out;
            sys.sleepMs(@min(looks.next(self.config.poll_ms), left_ms));
        }
    }

    const Stop = enum { stopped, still_running };

    /// Stops the computer's helper and waits until its lock is free, for as long as a computer has to
    /// shut down; kills it once that time passed, which cuts the computer's power, and says so. A
    /// helper that holds its lock after that is watched again.
    fn stopHelper(self: *HelperDriver, client: *control.Client, id: u64) Stopping!Stop {
        var w = self.unwatch(id);
        defer if (w) |*old| wipePreview(old);
        switch (self.life(id)) {
            .gone => {
                if (w) |*old| self.forget(old);
                // A helper that ended by itself may have left its job loaded, or something
                // running in its scope.
                self.bootout(id);
                return self.stoppedNow(id);
            },
            .alive, .unknown => {},
        }
        switch (try self.askPastDisk(client, id, .stop)) {
            .ok, .err, .status, .keyed, .absent, .lost => {},
        }
        if (try self.waitGone(id, self.config.stop_timeout_ms)) {
            if (w) |*old| self.forget(old);
            self.bootout(id);
            return self.stoppedNow(id);
        }
        if (w) |*old| self.kill(id, old.pid, if (old.process) |*held| held else null) else self.kill(id, null, null);
        if (try self.waitGone(id, self.config.cmd_timeout_ms)) {
            self.tellPowerCut(id);
            if (w) |*old| self.forget(old);
            self.bootout(id);
            return self.stoppedNow(id);
        }
        if (w) |*old| self.watchAgain(old);
        return .still_running;
    }

    /// Says in the log of computer `id` that its power was cut, and leaves word of it for its next
    /// start, which puts it in the record.
    fn tellPowerCut(self: *HelperDriver, id: u64) void {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return;
        var line: [192]u8 = undefined;
        const said = "ravine-engine: the computer had not shut down after {d} s: its power was cut, and what it had not written to its disk yet is lost\n";
        helper_daemon.logLine(dir, std.fmt.bufPrint(&line, said, .{self.config.stop_timeout_ms / 1000}) catch |err| switch (err) {
            // `line` holds the longest number of seconds; an empty line is none.
            error.NoSpaceLeft => "",
        });
        sys.writeFileAtomic(dir, storage.chain.power_cut, "") catch |err| switch (err) {
            // Its log says it all the same.
            error.WriteFailed, error.NameTooLong => {},
        };
    }

    /// The helper of computer `id` is gone: nothing is asked of it that could wait.
    fn stoppedNow(self: *HelperDriver, id: u64) Stop {
        self.trust(id);
        return .stopped;
    }

    /// Lets go of what a helper that is gone left: its lifeline, and its process, collected once it
    /// ended.
    fn forget(self: *HelperDriver, w: *Watched) void {
        wipePreview(w);
        if (w.lifeline) |fd| sys.close(fd);
        if (w.process) |*held| held.close();
        if (w.pid) |p| self.collectLater(p);
    }

    fn waitGone(self: *HelperDriver, id: u64, ms: u32) Stopping!bool {
        const deadline = deadlineIn(ms);
        var looks: Looks = .{};
        while (true) {
            if (self.stopped()) return error.Stopping;
            switch (self.life(id)) {
                .gone => return true,
                .alive, .unknown => {},
            }
            if (passed(deadline)) return false;
            looks.sleep(self.config.poll_ms);
        }
    }

    /// The generations the helper of computer `id` may have, read before an effect that ends it
    /// changes anything: the one watched, or else the one its lease names; and the one the engine
    /// has, for the effect may be one an earlier engine began, which wrote its own in the lease.
    fn helperOf(self: *HelperDriver, id: u64, job: *const Job) [2]?u32 {
        const engines = job.snap.helper_gen;
        if (self.watching(id)) |gen| return .{ gen, engines };
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return .{ null, engines };
        const l = readLease(dir) catch return .{ null, engines };
        return .{ std.math.cast(u32, l.generation), engines };
    }

    /// Hands the sink the exit of the helper of computer `id`, whose generation is among `gens`:
    /// the driver ended it, or found it gone, for an effect that then failed. The core puts the
    /// computer back where it was before such an effect, running, and nothing watches the helper
    /// any more to say otherwise. An exit of a generation the core does not have changes nothing.
    fn sayStopped(self: *HelperDriver, id: u64, gens: [2]?u32) void {
        const sink = self.sink orelse return;
        for (gens, 0..) |one, i| {
            const gen = one orelse continue;
            if (i == 1 and gens[0] == gen) continue;
            sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(id), .helper_gen = gen } }) catch |err| switch (err) {
                // An exit always has its place.
                error.Full => self.dropEvent(),
            };
        }
    }

    fn stopComputer(self: *HelperDriver, client: *control.Client, job: *const Job, id: u64) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        const ended = self.helperOf(id, job);
        const outcome = try self.stopLocked(client, id, job.row.id);
        switch (outcome) {
            .failed => self.sayStopped(id, ended),
            .ok, .gave_up => {},
        }
        return outcome;
    }

    fn stopLocked(self: *HelperDriver, client: *control.Client, id: u64, effect: core.ids.EffectId) Stopping!Outcome {
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        // The lease no longer lets the generation run: a helper of it that launchd or systemd
        // starts late exits before it boots.
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        if (readLease(dir)) |current| {
            var l = current;
            l.run = false;
            l.effect = @max(l.effect, @backingInt(effect));
            self.writeLeaseCurrent(id, dir, &l) catch return failed;
        } else |err| switch (err) {
            error.NotFound => {},
            error.Damaged, error.VersionNewer => return failed,
        }
        return .ok;
    }

    fn simple(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Outcome {
        return switch (try self.ask(client, id, cmd)) {
            .ok => .ok,
            .err, .status, .keyed, .absent => failed,
            .lost => .gave_up,
        };
    }

    // --- policy and secrets

    /// Applies the job's policy, numbered `epoch`. A narrowing is written to the lease first, so
    /// that a gvproxy started again reads it, and a helper that then fails to apply it has its
    /// gvproxy ended (`GvKill`): the one started again takes the lease's. A narrowing whose lease
    /// is not written is still sent to the helper, whose gvproxy started again takes what it
    /// applies, and is asked again until its lease is (`unleased`). A widening is written to the
    /// lease only once the helper applied it, or at once when no helper runs, which reads the
    /// lease when it starts: one the helper refused never comes back from the lease. One that fails,
    /// or whose lease is not written, is taken back out of the helper (`takeBack`). A widening
    /// older than the policy the lease holds is never told applied: a newer one, a narrowing
    /// among them, was applied after it was asked. The computer's lock is held throughout, so no
    /// other policy reaches the lease while the helper is asked.
    fn applyPolicy(self: *HelperDriver, client: *control.Client, job: *Job, id: u64, epoch: u64, narrowing: bool) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return self.unleased(client, job, id, epoch, narrowing);
        var l = readLease(dir) catch |err| switch (err) {
            error.VersionNewer => return failed,
            error.NotFound, error.Damaged => return self.unleased(client, job, id, epoch, narrowing),
        };
        if (!narrowing and epoch < l.policy.epoch) return failed;
        self.leasePolicy(&l, job, epoch) catch return self.unleased(client, job, id, epoch, narrowing);
        l.effect = @max(l.effect, @backingInt(job.row.id));
        const lease_ver = self.watchedLeaseVersion(id);
        if (!lease_mod.supportsPolicyVersion(&l.policy, lease_ver)) {
            if (narrowing) self.markStale(.{ .computer = id, .epoch = epoch });
            return failed;
        }
        if (narrowing) self.writeLeaseVersion(id, dir, &l, lease_ver) catch |err| switch (err) {
            error.HelperUpgradeRequired, error.BadVersion => {
                self.markStale(.{ .computer = id, .epoch = epoch });
                return failed;
            },
            error.WriteFailed, error.NameTooLong => return self.unleased(client, job, id, epoch, narrowing),
        };
        if (!narrowing) {
            const back = job.snap.back orelse return failed;
            back.both = lease_mod.narrowest(&l.policy, &back.before);
        }
        const silent = self.isSilent(id);
        const asked = try self.askPolicy(client, id, &l.policy, narrowing);
        const unsupported_cmd = switch (asked) {
            .err => |code| switch (code) {
                .bad_command => lease_ver < lease_mod.version,
                .refused, .frame_too_long, .failed => false,
            },
            .ok, .status, .keyed, .absent, .lost => false,
        };
        if (unsupported_cmd) {
            if (narrowing) self.markStale(.{ .computer = id, .epoch = epoch });
            return failed;
        }
        const outcome = self.outcomeOrGone(id, asked);
        switch (outcome) {
            .ok => {},
            .failed, .gave_up => {
                if (!narrowing) return self.takeBack(client, job, id, outcome, silent);
                self.cutLifeline(id);
                return outcome;
            },
        }
        if (!narrowing) self.writeLeaseVersion(id, dir, &l, lease_ver) catch return self.takeBack(client, job, id, failed, false);
        self.confirmed(id, l.policy.epoch);
        return .ok;
    }

    /// Takes the widening of `job`, told `told`, back out of computer `id`'s helper, which may apply it
    /// all the same. One the helper does not confirm is asked back until it does (`markBack`). To a
    /// helper that was `silent` nothing was sent now: it keeps its network, and is asked once it answers
    /// again, since an earlier engine may have sent the same. Returns what to tell: a widening taken
    /// back failed, whatever became of the answer to it.
    fn takeBack(self: *HelperDriver, client: *control.Client, job: *Job, id: u64, told: Outcome, silent: bool) Stopping!Outcome {
        const back = job.snap.back orelse return told;
        if (try self.askBack(client, id, back)) {
            self.confirmed(id, back.epoch);
            return failed;
        }
        job.snap.back = null;
        self.markBack(id, .{ .policy = back }, !silent);
        return told;
    }

    /// Tests only: asks computer `id`'s helper to take `wide` back to `before`.
    pub fn askBackForTest(self: *HelperDriver, client: *control.Client, id: u64, wide: *const lease_mod.Policy, before: *const lease_mod.Policy) !bool {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.askBack(client, id, &.{ .epoch = before.epoch, .before = before.*, .both = lease_mod.narrowest(wide, before) });
    }

    /// Asks computer `id`'s helper to apply `b`. True once it does, or once no helper holds the
    /// computer. A helper of the last release refuses what was applied before a widening that came with
    /// holds or denies of its own, having applied what both let through: it is asked for that then.
    fn askBack(self: *HelperDriver, client: *control.Client, id: u64, b: *const Back) Stopping!bool {
        const first = try self.askPolicy(client, id, &b.before, true);
        const asked = switch (first) {
            .err => if (lease_mod.samePayload(&b.before, &b.both)) first else try self.askPolicy(client, id, &b.both, true),
            .ok, .status, .keyed, .absent, .lost => first,
        };
        return switch (self.outcomeOrGone(id, asked)) {
            .ok => true,
            .failed, .gave_up => false,
        };
    }

    /// A policy change that failed before its lease was written. A widening fails. A narrowing
    /// is sent to the running helper all the same, from the engine's state: once applied, a
    /// gvproxy the helper starts again takes it over the lease's, so it fails only to be asked
    /// again until its lease holds it. One the helper does not apply marks the computer stale,
    /// which stops the helper (`Stale`).
    fn unleased(self: *HelperDriver, client: *control.Client, job: *const Job, id: u64, epoch: u64, narrowing: bool) Stopping!Outcome {
        if (!narrowing) return failed;
        var l: Lease = .{ .computer = id };
        const policy: ?*const lease_mod.Policy = if (job.snap.policy == null) null else if (self.leasePolicy(&l, job, epoch)) &l.policy else |_| null;
        const applied = if (policy) |p| switch (self.outcomeOrGone(id, try self.askPolicy(client, id, p, true))) {
            .ok => true,
            .failed, .gave_up => false,
        } else false;
        if (applied) self.confirmed(id, epoch) else self.markStale(.{ .computer = id, .epoch = epoch });
        return failed;
    }

    /// Asks computer `id`'s helper to apply `p`.
    fn askPolicy(self: *HelperDriver, client: *control.Client, id: u64, p: *const lease_mod.Policy, narrowing: bool) Stopping!Asked {
        var hosts: [lease_mod.hosts_max][]const u8 = undefined;
        for (0..p.hosts.len) |i| hosts[i] = p.hosts.get(i);
        var read_hosts: [lease_mod.hosts_max][]const u8 = undefined;
        for (0..p.read_hosts.len) |i| read_hosts[i] = p.read_hosts.get(i);
        var rule_bufs: [lease_mod.rules_max][control.rule_text_max]u8 = undefined;
        var rules: [lease_mod.rules_max][]const u8 = undefined;
        for (p.rules.slice(), 0..) |*r, i| rules[i] = control.ruleText(&rule_bufs[i], r);
        var service_bufs: [lease_mod.services_max][control.service_text_max]u8 = undefined;
        var services: [lease_mod.services_max][]const u8 = undefined;
        for (p.services.slice(), 0..) |*sv, i| services[i] = control.serviceText(&service_bufs[i], sv);
        const cmd: control.Command = .{ .apply_policy = .{
            .epoch = p.epoch,
            .mode = p.mode,
            .hosts = hosts[0..p.hosts.len],
            .read_hosts = read_hosts[0..p.read_hosts.len],
            .narrowing = narrowing,
            .rules = rules[0..p.rules.len],
            .ask_unlisted = p.ask_unlisted,
            .services = services[0..p.services.len],
        } };
        return if (narrowing) self.ask(client, id, cmd) else self.askPastDisk(client, id, cmd);
    }

    /// Hands your answer to the helper that holds the request. It answers once the answer is
    /// written durably, and refuses one it did not take: you may then answer again. A helper
    /// that is not there, or whose reply was lost, may have written it before it went: that is
    /// given up, never failed, so the line keeps its answer and sends it again rather than take
    /// a second one that could meet the first (`YesSpentOnce`).
    fn answerAsk(self: *HelperDriver, client: *control.Client, e: *const core.effects.AnswerAsk) Stopping!Outcome {
        var hex: [64]u8 = undefined;
        const fingerprint = std.fmt.bufPrint(&hex, "{x}", .{e.fingerprint}) catch return failed;
        return switch (try self.ask(client, @backingInt(e.computer), .{ .answer = .{
            .fingerprint = fingerprint,
            .line = e.line,
            .answer = switch (e.action) {
                .allow_once => .allow_once,
                .allow_and_add => .allow_and_add,
                .deny => .deny,
                .always_deny => .always_deny,
            },
            .rule_version = e.version,
        } })) {
            .ok => .ok,
            .err, .status, .keyed => failed,
            .absent, .lost => .gave_up,
        };
    }

    fn attachSecret(self: *HelperDriver, client: *control.Client, job: *Job, id: u64, epoch: u64) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        const s = if (job.snap.secrets.len == 1) &job.snap.secrets[0] else return failed;
        defer std.crypto.secureZero(u8, &s.value);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch return failed;
        const given: Given = .{ .id = s.id, .epoch = epoch };
        if (s.missing) return self.takeSecretBack(client, id, given, failed, false);
        if (!l.attaches(s.id)) {
            if (l.secret_count == lease_mod.secrets_max) return failed;
            l.secrets[l.secret_count] = s.id;
            l.secret_count += 1;
        }
        l.effect = @max(l.effect, @backingInt(job.row.id));
        self.unmarkAttached(id, job.snap.secrets);
        self.writeLease(id, dir, &l) catch return self.takeSecretBack(client, id, given, failed, false);
        const silent = self.isSilent(id);
        const outcome = self.outcomeOrGone(id, try self.askSecret(client, id, s, epoch));
        return switch (outcome) {
            .ok => .ok,
            .failed, .gave_up => self.takeSecretBack(client, id, given, outcome, silent),
        };
    }

    /// Takes secret `given`, told `told`, back out of computer `id`'s helper and its lease: an attach is
    /// asked for of a secret attached to nothing, so one that failed is held nowhere. This one's helper
    /// may hold it all the same, or an earlier engine's attach of it may be what failed to be told. As
    /// `takeBack` for the rest.
    fn takeSecretBack(self: *HelperDriver, client: *control.Client, id: u64, given: Given, told: Outcome, silent: bool) Stopping!Outcome {
        if (try self.askGivenBack(client, id, given)) return failed;
        self.markBack(id, .{ .secret = given }, !silent);
        return told;
    }

    /// Asks computer `id`'s helper to detach `given`. True once it did, or once no helper holds the
    /// computer: its lease then names it no more. A lease that is not written keeps the name, and the
    /// engine started next stops the computer over it (`staleOnAdoption`).
    fn askGivenBack(self: *HelperDriver, client: *control.Client, id: u64, given: Given) Stopping!bool {
        switch (try self.askOrGone(client, id, .{ .detach_secret = .{ .id = given.id, .epoch = given.epoch } })) {
            .ok => {},
            .failed, .gave_up => return false,
        }
        self.unmarkGiven(id, given.id);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return true;
        var l = readLease(dir) catch return true;
        if (!l.attaches(given.id)) return true;
        unleaseSecret(&l, given.id);
        self.writeLease(id, dir, &l) catch |err| switch (err) {
            // The helper holds it no more, and that is what was asked.
            error.WriteFailed, error.NameTooLong, error.HelperUpgradeRequired, error.BadVersion => {},
        };
        return true;
    }

    fn unmarkGiven(self: *HelperDriver, id: u64, secret: u64) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return;
        st.dropGiven(secret);
        st.tidy();
    }

    fn askSecret(self: *HelperDriver, client: *control.Client, id: u64, s: *SecretCopy, epoch: u64) Stopping!Asked {
        defer std.crypto.secureZero(u8, &s.value);
        var hosts: [api.secret_hosts_max][]const u8 = undefined;
        for (s.hosts.constSlice(), 0..) |*h, i| hosts[i] = h.slice();
        const ph = api.placeholder(@fromBackingInt(s.id));
        return self.askPastDisk(client, id, .{ .attach_secret = .{
            .id = s.id,
            .epoch = epoch,
            .name = s.name.slice(),
            .placeholder = ph.slice(),
            .env_var = s.env_var.slice(),
            .hosts = hosts[0..s.hosts.len],
            .value = s.value[0..s.len],
        } });
    }

    /// Detaches `secret`: out of the lease first, then out of the running helper. One whose
    /// lease is not written is still sent to the helper, and asked again until its lease is
    /// written; one that reaches neither marks the computer stale, which stops the helper.
    fn detachSecret(self: *HelperDriver, client: *control.Client, effect: core.ids.EffectId, id: u64, secret: u64, epoch: u64) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        var dir_buf: sys.PathBuf = undefined;
        const written = written: {
            const dir = self.computerDir(&dir_buf, id) orelse break :written false;
            var l = readLease(dir) catch |err| switch (err) {
                error.NotFound => return .ok,
                error.VersionNewer => return failed,
                error.Damaged => break :written false,
            };
            unleaseSecret(&l, secret);
            l.effect = @max(l.effect, @backingInt(effect));
            self.writeLease(id, dir, &l) catch |err| switch (err) {
                error.HelperUpgradeRequired, error.BadVersion => return failed,
                error.WriteFailed, error.NameTooLong => break :written false,
            };
            break :written true;
        };
        const outcome = try self.askOrGone(client, id, .{ .detach_secret = .{ .id = secret, .epoch = epoch } });
        const applied = switch (outcome) {
            .ok => true,
            .failed, .gave_up => false,
        };
        if (!written) {
            if (!applied) self.markStale(.{ .computer = id, .secret = secret });
            return failed;
        }
        // Detaching a secret is a narrowing: if the live helper failed to apply it, cut gvproxy (`GvKill`, B20b).
        if (!applied) self.cutLifeline(id);
        return outcome;
    }

    /// Wipes secret `secret` from its holder `id`, for a deletion of the secret: done only once a
    /// running holder confirmed, and a holder whose helper is gone holds nothing.
    fn wipeHolder(self: *HelperDriver, client: *control.Client, id: u64, secret: u64) Stopping!Outcome {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        var outcome: Outcome = .ok;
        var dir_buf: sys.PathBuf = undefined;
        if (self.computerDir(&dir_buf, id)) |dir| {
            if (readLease(dir)) |current| {
                var l = current;
                unleaseSecret(&l, secret);
                self.writeLease(id, dir, &l) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong, error.HelperUpgradeRequired, error.BadVersion => outcome = failed,
                };
            } else |err| switch (err) {
                error.NotFound => {},
                error.Damaged, error.VersionNewer => outcome = failed,
            }
        }
        const wiped = try self.askOrGone(client, id, .{ .wipe_secret = .{ .id = secret } });
        switch (wiped) {
            .ok => {},
            // Deleting a secret is a narrowing on every live holder (`GvKill`, B20b).
            .failed, .gave_up => self.cutLifeline(id),
        }
        return worse(outcome, wiped);
    }

    // --- checkpoints, restores and forks

    /// Takes checkpoint `checkpoint_id`; `snap` says which one the restore it is taken for goes back
    /// to, if it is taken for one. What the computer's folder says cannot be is refused before
    /// anything is asked of the helper or changed.
    fn checkpoint(self: *HelperDriver, client: *control.Client, id: u64, checkpoint_id: u64, snap: *const Snapshot) Stopping!Outcome {
        if (self.heldIn(id)) |*held| {
            if (snap.restores_to) |target| if (cannotRestore(held, target)) |why| return .{ .failed = why };
            if (std.mem.indexOfScalar(u64, held.deltaIds(), checkpoint_id) != null) {
                // Taken before a restart, and asked for again: the same request, the same answer. But
                // the save of a restore is of the disk the swap puts away, and a computer that ran
                // may have worked on since, with no engine there.
                switch (snap.restart) {
                    .run => return failed,
                    .none, .pause => {},
                }
            } else if (held.delta_count >= storage.chain.deltas_max) return .{ .failed = .checkpoints_full };
        }
        switch (try self.askWithin(client, id, .{ .checkpoint = .{ .id = checkpoint_id } }, self.config.checkpoint_timeout_ms)) {
            .ok => return .ok,
            .err => |code| return self.helperFailed(id, code),
            .status, .keyed => return failed,
            .absent, .lost => switch (self.life(id)) {
                .gone => {},
                .alive, .unknown => return .gave_up,
            },
        }
        // The computer is stopped: its store is the driver's to open.
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        return self.takeStopped(dir, checkpoint_id);
    }

    /// Why the helper of computer `id` did not make the checkpoint or the fork asked of it. It says
    /// only that it could not: on a volume without the room a checkpoint sets aside first, that is why.
    fn helperFailed(self: *const HelperDriver, id: u64, code: control.ErrCode) Outcome {
        switch (code) {
            .failed => {},
            .bad_command, .frame_too_long, .refused => return failed,
        }
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        const free = self.config.free_bytes(dir) orelse return failed;
        return if (free < storage.delta.reserve_blocks * storage.image.block_size) .{ .failed = .disk_too_small } else failed;
    }

    /// The checkpoints and put-away disks the folder of computer `id` holds, read as they are, also
    /// under a helper that runs: it adds to them and takes none away. Null when they do not read;
    /// what then opens the disk says why.
    fn heldIn(self: *const HelperDriver, id: u64) ?storage.chain.Chain {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return null;
        var posix = storage.io.PosixStorageIo.init(dir) catch return null;
        defer posix.deinit();
        return storage.chain.Chain.load(posix.storage()) catch null;
    }

    /// Whether `chain` holds checkpoint `id`: as a delta, or as a base once its empty delta was thinned.
    fn chainHolds(chain: *const storage.chain.Chain, id: u64) bool {
        return std.mem.indexOfScalar(u64, chain.deltaIds(), id) != null or
            std.mem.indexOfScalar(u64, chain.baseIds(), id) != null;
    }

    /// Why a computer that holds `held` cannot go back to checkpoint `target`, or null when it can.
    fn cannotRestore(held: *const storage.chain.Chain, target: u64) ?core.effects.DriverFailure {
        if (!chainHolds(held, target)) return .unknown_checkpoint;
        // The disk the restore replaces is put away beside the others.
        if (held.base_count >= storage.chain.bases_max) return .checkpoints_full;
        return null;
    }

    /// What a checkpoint taken for `trigger` that ended as `outcome` answers. The one before a drop
    /// says only that it cannot be taken, whatever the cause: the drop goes on without it.
    fn forTrigger(trigger: api.CheckpointTrigger, outcome: Outcome) Outcome {
        return switch (outcome) {
            .failed => switch (trigger) {
                .before_drop => .{ .failed = .cannot_save },
                .asked, .scheduled, .before_restore => outcome,
            },
            .ok, .gave_up => outcome,
        };
    }

    fn takeStopped(self: *HelperDriver, dir: [:0]const u8, checkpoint_id: u64) Outcome {
        var posix = storage.io.PosixStorageIo.init(dir) catch return failed;
        defer posix.deinit();
        const s = posix.storage();
        _ = storage.restore.recover(s) catch |err| return storageFailure(err);
        const chain = storage.chain.Chain.load(s) catch |err| return storageFailure(err);
        // Taken before a restart: the same request, the same answer.
        if (std.mem.indexOfScalar(u64, chain.deltaIds(), checkpoint_id) != null) return .ok;
        var store = storage.Store.initStopped(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return storageFailure(err);
        defer store.deinit();
        store.moment(checkpoint_id) catch |err| return storageFailure(err);
        const taken = store.flushDisk() catch |err| return storageFailure(err);
        if (std.mem.indexOfScalar(u64, taken, checkpoint_id) == null) return failed;
        return .ok;
    }

    fn restoreCheckpoint(self: *HelperDriver, client: *control.Client, job: *Job, e: core.effects.RestoreCheckpoint) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        const ended = self.helperOf(id, job);
        // One that cannot be is refused with the computer left as it is, unless this effect began
        // its swap before a restart. So is one whose save an engine before this one took of a
        // computer that ran: it may have worked on since, and that work is in no checkpoint. From the
        // swap's beginning on, and in a computer that did not run, nothing writes.
        if (!self.beganSwap(id, @backingInt(job.row.id), @backingInt(e.save))) {
            if (self.heldIn(id)) |*held| if (cannotRestore(held, @backingInt(e.checkpoint))) |why| return .{ .failed = why };
            switch (job.snap.restart) {
                .run => if (!self.tookSave(.{ .computer = id, .checkpoint = @backingInt(e.save) })) return failed,
                .none, .pause => {},
            }
        }
        const outcome = try self.restoreLocked(client, job, e);
        // Its helper was stopped first, whatever failed after: its disk did not change.
        switch (outcome) {
            .failed => self.sayStopped(id, ended),
            .ok, .gave_up => {},
        }
        return outcome;
    }

    /// Whether computer `id`, which is being restored, is still under the helper it had before, or was
    /// as that helper went: its swap has not begun.
    fn keepsHelper(self: *const HelperDriver, st: *const core.State, id: core.ids.ComputerId) bool {
        for (st.operations.constSlice()) |*o| switch (o.work) {
            .restore => |w| if (w.computer == id) return switch (w.before) {
                .running, .paused => !w.save.taken or !self.beganSwap(@backingInt(id), @backingInt(o.effect), @backingInt(w.save.checkpoint)),
                .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => false,
            },
            .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => {},
            .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        };
        return false;
    }

    /// Whether the restore `effect`, whose save is `save`, began to swap the disk of computer `id`,
    /// as its lease or the mark beside it says.
    fn beganSwap(self: *const HelperDriver, id: u64, effect: u64, save: u64) bool {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return false;
        if (readRestoreMark(dir)) |mark| if (mark.effect == effect and mark.save == save) return true;
        const l = readLease(dir) catch return false;
        return l.disk == effect;
    }

    fn restoreLocked(self: *HelperDriver, client: *control.Client, job: *Job, e: core.effects.RestoreCheckpoint) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        const effect: u64 = @backingInt(job.row.id);
        const save: u64 = @backingInt(e.save);
        // The swap is this effect's own: once the lease holds it, it ran. Between the swap and
        // the lease, the marker says whose swap it is, so that a restart does not run it again.
        const mine = if (readRestoreMark(dir)) |mark| mark.effect == effect and mark.save == save else false;
        var l = readLease(dir) catch return if (mine) self.restoredUnsure(job, id, e.helper_gen) else failed;
        const ran = l.disk == effect;
        l.disk = effect;
        l.effect = @max(l.effect, effect);
        l.generation = e.helper_gen;
        l.fence_effect = 0;
        l.run = switch (job.snap.restart) {
            .none => false,
            .run, .pause => true,
        };
        // What the lease cannot hold is met before the disk is changed.
        const fits = fits: {
            self.leasePolicy(&l, job, if (job.snap.policy) |p| p.epoch else l.policy.epoch) catch break :fits false;
            self.leaseSecrets(&l, job.snap.secrets) catch break :fits false;
            break :fits true;
        };
        if (!fits) return if (ran or mine) self.restoredUnsure(job, id, e.helper_gen) else failed;
        if (!ran) {
            if (!mine) markRestore(dir, effect, save) catch return failed;
            switch (self.swap(dir, @backingInt(e.checkpoint), save, mine)) {
                .ran => {},
                .refused => |why| return why,
                .unsure => return self.restoredUnsure(job, id, e.helper_gen),
            }
        }
        // The disk is the checkpoint's: from here on nothing answers `failed`, which would say that
        // the computer is where it was.
        forgetHostKey(dir);
        self.unmarkAttached(id, job.snap.secrets);
        self.writeLeaseCurrent(id, dir, &l) catch return self.restoredUnsure(job, id, e.helper_gen);
        var mark_buf: sys.PathBuf = undefined;
        if (sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, restore_mark_name })) |mark| {
            // The lease says whose swap it is now. One that stays is of an effect that ended.
            sys.unlink(mark) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
        switch (job.snap.restart) {
            .none => return .ok,
            .run, .pause => {},
        }
        return switch (try self.bootAndHand(client, job, dir, &l, effect, job.snap.restart)) {
            .ok => .ok,
            .failed => self.restoredStopped(dir, id, e.helper_gen),
            // Its helper was killed: once its lock is free, it is gone.
            .gave_up => if (try self.waitGone(id, self.config.cmd_timeout_ms)) self.restoredStopped(dir, id, e.helper_gen) else .gave_up,
        };
    }

    /// Ends a restore whose swap ran and whose new helper, of generation `gen`, is gone: its lease
    /// lets that one run no more, and its exit reaches the sink before the restore's result, so
    /// that the core lands the computer stopped, at the checkpoint.
    fn restoredStopped(self: *HelperDriver, dir: [:0]const u8, id: u64, gen: u32) Outcome {
        if (readLease(dir)) |current| {
            var l = current;
            l.run = false;
            self.writeLeaseCurrent(id, dir, &l) catch return .gave_up;
        } else |err| switch (err) {
            error.NotFound, error.Damaged, error.VersionNewer => return .gave_up,
        }
        const sink = self.sink orelse return .gave_up;
        sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(id), .helper_gen = gen } }) catch |err| switch (err) {
            // An exit always has its place.
            error.Full => return .gave_up,
        };
        return .ok;
    }

    /// Ends a restore whose swap ran or may have, and whose computer cannot be started: whether it
    /// went back is not known to the core. No helper runs, and one that ran before has its
    /// successor's exit said, so that the computer is shown stopped.
    fn restoredUnsure(self: *HelperDriver, job: *const Job, id: u64, gen: u32) Outcome {
        switch (job.snap.restart) {
            .none => {},
            .run, .pause => self.sayStopped(id, .{ gen, null }),
        }
        return .gave_up;
    }

    const Swapped = union(enum) {
        ran,
        /// Nothing changed: the disk is the one that was saved.
        refused: Outcome,
        /// It committed, or may have, and was not seen to end.
        unsure,
    };

    /// Swaps the disk for checkpoint `target`. `mine`: this effect marked the swap before a
    /// restart, so a swap of `save` that committed, finished now or before, is its own.
    fn swap(self: *HelperDriver, dir: [:0]const u8, target: u64, save: u64, mine: bool) Swapped {
        // What a swap marked before a restart came to is not known until its folder is read.
        const unread: Swapped = if (mine) .unsure else .{ .refused = failed };
        var posix = storage.io.PosixStorageIo.init(dir) catch return unread;
        defer posix.deinit();
        const s = posix.storage();
        const recovered = storage.restore.recover(s) catch |err| return if (mine) .unsure else .{ .refused = storageFailure(err) };
        if (mine) {
            if (recovered) |r| if (r == save) return .ran;
            if (storage.restore.finished(s, save) catch return .unsure) return .ran;
        }
        const chain = storage.chain.Chain.load(s) catch |err| return .{ .refused = storageFailure(err) };
        if (!chainHolds(&chain, target)) return .{ .refused = .{ .failed = .unknown_checkpoint } };
        var store = storage.Store.initStopped(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return .{ .refused = storageFailure(err) };
        defer store.deinit();
        return switch (storage.restore.swap(&store, target, save) catch |err| return .{ .refused = storageFailure(err) }) {
            .ran => .ran,
            .unsure => .unsure,
        };
    }

    fn forkComputer(self: *HelperDriver, client: *control.Client, job: *Job, e: *const core.effects.ForkComputer) Stopping!Outcome {
        const source: u64 = @backingInt(e.source);
        const fork: u64 = @backingInt(e.fork);
        // The source's lock, when it is taken, is taken after: a fork is always newer than its source,
        // so no two forks wait for each other.
        if (source >= fork) return failed;
        const m = self.lockComputer(fork);
        defer self.unlockComputer(m);
        const outcome = try self.forkLocked(client, job, e);
        switch (outcome) {
            .failed, .gave_up => self.removeUnmade(fork, @backingInt(job.row.id)),
            .ok => {},
        }
        self.refreshSsh(job);
        return outcome;
    }

    fn forkLocked(self: *HelperDriver, client: *control.Client, job: *Job, e: *const core.effects.ForkComputer) Stopping!Outcome {
        const source: u64 = @backingInt(e.source);
        const fork: u64 = @backingInt(e.fork);
        var src_buf: sys.PathBuf = undefined;
        const src = self.computerDir(&src_buf, source) orelse return failed;
        var dst_buf: sys.PathBuf = undefined;
        const dst = self.computerDir(&dst_buf, fork) orelse return failed;
        self.makeDirs(dst) catch return failed;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name }) catch return failed;
        if (!exists(disk)) {
            const made = try self.forkDisk(client, src, dst, e);
            switch (made) {
                .ok => {},
                .failed, .gave_up => return made,
            }
        } else {
            const flushed = self.flushForkDirs(src, dst);
            switch (flushed) {
                .ok => {},
                .failed, .gave_up => return flushed,
            }
        }
        recipes.machine.copy(&sys.real, src, dst) catch return failed;
        self.provideSsh(dst, src, null) catch return failed;
        if (readLease(dst)) |_| {} else |err| switch (err) {
            error.NotFound => {
                var l: Lease = .{ .computer = fork, .effect = @backingInt(job.row.id) };
                if (job.snap.policy) |p| l.policy.mode = leaseMode(p.mode);
                self.writeLeaseCurrent(fork, dst, &l) catch return failed;
            },
            error.Damaged, error.VersionNewer => return failed,
        }
        return .ok;
    }

    /// Makes the disk of fork `e` in its folder `dst`. The store of a source that runs or is paused is its
    /// helper's, which makes the disk. That of a stopped one is opened here, with the source's lock, so
    /// that no helper starts on it meanwhile. A stop may end the helper in the middle of the fork, and a
    /// start come before the lock is taken: then the other way is taken.
    fn forkDisk(self: *HelperDriver, client: *control.Client, src: [:0]const u8, dst: [:0]const u8, e: *const core.effects.ForkComputer) Stopping!Outcome {
        const source: u64 = @backingInt(e.source);
        const fork: u64 = @backingInt(e.fork);
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name }) catch return failed;
        for (0..fork_tries) |_| {
            switch (try self.askWithin(client, source, .{ .fork = .{ .target_id = @backingInt(e.checkpoint), .dest_dir = dst, .fork_id = fork } }, null)) {
                .ok => return .ok,
                .err => |code| return switch (code) {
                    // The disk is put there last, by this fork's own request alone: a refusal with
                    // one there by now is an ask from before the engine started again, which the
                    // helper finished; flush both folders before adopting it. A failure (such as a
                    // failed post-rename directory flush) is never turned into success.
                    .refused => if (exists(disk)) self.flushForkDirs(src, dst) else self.helperFailed(source, code),
                    .failed, .bad_command, .frame_too_long => self.helperFailed(source, code),
                },
                .status, .keyed => return failed,
                .absent, .lost => {},
            }
            // A helper that ends answers nobody, and holds its computer's lock a moment longer.
            if (!try self.waitGone(source, self.config.cmd_timeout_ms)) return .gave_up;
            self.locksToo(fork, source);
            defer self.locksToo(fork, null);
            const m = self.lockComputer(source);
            defer self.unlockComputer(m);
            switch (self.life(source)) {
                .gone => return self.forkStopped(src, dst, @backingInt(e.checkpoint), fork),
                .alive, .unknown => {},
            }
        }
        return .gave_up;
    }

    /// Notes that the worker making `fork` takes the lock of `source` too, or with null that it let it go:
    /// no other worker is sent to wait for it.
    fn locksToo(self: *HelperDriver, fork: u64, source: ?u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.serving) |*one| if (one.*) |*h| if (h.disk != null and h.locks[0] == fork) {
            h.locks[1] = source;
        };
        self.lookAgain();
    }

    /// Makes the fork's disk from a checkpoint of a stopped source, scrubbed of login tokens, and
    /// moves it into the fork's folder.
    fn forkStopped(self: *HelperDriver, src: [:0]const u8, dst: [:0]const u8, checkpoint_id: u64, fork: u64) Outcome {
        var posix = storage.io.PosixStorageIo.init(src) catch return failed;
        defer posix.deinit();
        const s = posix.storage();
        _ = storage.restore.recover(s) catch |err| return storageFailure(err);
        const chain = storage.chain.Chain.load(s) catch |err| return storageFailure(err);
        if (!chainHolds(&chain, checkpoint_id)) return .{ .failed = .unknown_checkpoint };
        var name_buf: [storage.io.name_max]u8 = undefined;
        const made_name = storage.chain.fork_raw(&name_buf, fork);
        var from_buf: sys.PathBuf = undefined;
        const from = sys.pathZ(&from_buf, "{s}/{s}", .{ src, made_name }) catch return failed;
        const made = s.exists(made_name) catch |err| return storageFailure(err);
        if (!made) {
            var store = storage.Store.initStopped(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return storageFailure(err);
            defer store.deinit();
            var line: [storage.fork.log_line_max]u8 = undefined;
            var why: std.Io.Writer = .fixed(&line);
            const result = storage.fork.make(&store, .{ .checkpoint = checkpoint_id }, fork, &scrub_tokens, &why);
            // One that is made has lines too: a key that was cut may be left in it.
            helper_daemon.logLine(src, why.buffered());
            result catch |err| return storageFailure(err);
        }
        var moved = false;
        defer if (!moved) sys.unlink(from) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        writeToken(dst) catch return failed;
        if (storage.journal_place.doubted(s, checkpoint_id))
            sys.writeFileAtomic(dst, storage.chain.journal_place, storage.journal_place.forked_unfollowed) catch return failed;
        var to_buf: sys.PathBuf = undefined;
        const to = sys.pathZ(&to_buf, "{s}/{s}", .{ dst, storage.chain.disk_name }) catch return failed;
        sys.rename(from, to) catch return failed;
        moved = true;
        return self.flushForkDirs(src, dst);
    }

    /// Flushes both the fork's folder `dst` and its source's `src` so a placed or adopted fork disk
    /// has durable directory entries on both sides.
    fn flushForkDirs(self: *const HelperDriver, src: [:0]const u8, dst: [:0]const u8) Outcome {
        self.config.flush_dir(dst) catch return failed;
        self.config.flush_dir(src) catch return failed;
        return .ok;
    }

    // --- links and ports

    fn openLink(self: *HelperDriver, e: *const core.effects.OpenLink) Outcome {
        const link = e.url.slice();
        // The link is read again at the last moment: `https`, a public host, nothing hidden.
        _ = signin.url.checkOuter(link) catch return failed;
        const runner = self.config.opener_runner orelse self.exec.runner();
        const args = [_][]const u8{ "--", link };
        runner.run(runner.ctx, signin.opener.open_path, &args) catch |err| return switch (err) {
            error.Failed, error.TimedOut => failed,
        };
        return .ok;
    }

    /// Opens a port of the Mac to the computer: a sign-in's callback with its link, a forward to
    /// one port of the computer, or the computer's preview, each bound by the helper of the
    /// generation the port was given in. An open fails only when the helper refused it, binding
    /// nothing, or no helper runs; anything else gave up, as the port may be bound.
    fn openPort(self: *HelperDriver, client: *control.Client, job: *Job, e: *const core.effects.OpenPort) Stopping!Outcome {
        const id = @backingInt(e.computer);
        const port_id = @backingInt(e.port);
        if (self.watchedLeaseVersion(id) < lease_mod.version) switch (e.kind) {
            .oneshot_callback => {},
            .forward, .preview => return failed,
        };
        const asked = switch (e.kind) {
            .oneshot_callback => try self.ask(client, id, .{ .open_port = .{ .port_id = port_id, .link_url = (job.snap.link_url orelse return failed).slice() } }),
            .forward => try self.ask(client, id, .{ .open_forward = .{ .port_id = port_id, .guest_port = e.guest_port, .host_port = e.host_port, .helper_gen = e.helper_gen } }),
            .preview => try self.askPreview(client, e),
        };
        return switch (asked) {
            .ok => .ok,
            .err => |code| switch (code) {
                .refused => .{ .failed = .port_busy },
                .bad_command => failed,
                .frame_too_long, .failed => .gave_up,
            },
            .status, .keyed, .lost => .gave_up,
            .absent => switch (self.life(id)) {
                .gone => failed,
                .alive, .unknown => .gave_up,
            },
        };
    }

    /// Asks for the computer's preview behind a key of its helper's, and keeps the key. Only a
    /// helper that says it does not know the command is asked for a preview without one: a helper
    /// that did not answer may have the proxy bound already. A preview open that the driver has no
    /// place to keep is `lost`: the engine closes it, so none stays open with a key nobody holds.
    fn askPreview(self: *HelperDriver, client: *control.Client, e: *const core.effects.OpenPort) Stopping!Asked {
        const id = @backingInt(e.computer);
        const port_id = @backingInt(e.port);
        var keyed = try self.ask(client, id, .{ .open_keyed_preview = .{ .port_id = port_id, .host_port = e.host_port, .helper_gen = e.helper_gen } });
        defer switch (keyed) {
            .keyed => |*key| std.crypto.secureZero(u8, key),
            .ok, .err, .status, .absent, .lost => {},
        };
        switch (keyed) {
            .keyed => |*key| return if (self.keepPreview(e, key)) .ok else .lost,
            .err => |code| switch (code) {
                .bad_command => {},
                .refused, .frame_too_long, .failed => return keyed,
            },
            // No answer to this command.
            .ok => return .lost,
            .status, .absent, .lost => return keyed,
        }
        const keyless = try self.ask(client, id, .{ .open_preview = .{ .port_id = port_id, .host_port = e.host_port, .helper_gen = e.helper_gen } });
        return switch (keyless) {
            .ok => if (self.keepPreview(e, null)) .ok else .lost,
            .err, .status, .keyed, .absent, .lost => keyless,
        };
    }

    fn wipePreview(w: *Watched) void {
        if (w.preview) |*p| {
            if (p.key) |*k| std.crypto.secureZero(u8, k);
            w.preview = null;
        }
    }

    /// Notes the preview `e` opened and its key, null for one without. False when the helper that
    /// opened it is no longer the one watched.
    fn keepPreview(self: *HelperDriver, e: *const core.effects.OpenPort, key: ?*const PreviewKeyText) bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(@backingInt(e.computer)) orelse return false;
        if (w.generation != e.helper_gen) return false;
        wipePreview(w);
        w.preview = .{ .port = @backingInt(e.port), .key = if (key) |k| k.* else null };
        return true;
    }

    /// What the preview `port` of `computer` asks for, from memory alone.
    fn previewKey(ctx: *anyopaque, computer: core.ids.ComputerId, port: core.ids.PortId) api.PreviewKey {
        const self = of(ctx);
        const port_id = @backingInt(port);
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(@backingInt(computer)) orelse return .forgotten;
        const held = if (w.preview) |*p| p else return .forgotten;
        if (held.port != port_id) return .forgotten;
        const key = if (held.key) |*k| k else return .none;
        return .{ .key = .{ .len = key.len, .bytes = key.* } };
    }

    /// Closes a port. The key of a preview is forgotten once its helper let go of it: a close that
    /// did not come through leaves the port open, and its window with the key it has.
    fn closePort(self: *HelperDriver, client: *control.Client, job: *Job, port: u64) Stopping!Outcome {
        const id = job.snap.port_computer orelse return .ok;
        const outcome = try self.askOrGone(client, id, .{ .close_port = .{ .port_id = port } });
        switch (outcome) {
            .ok => {
                self.watch_mutex.lock();
                defer self.watch_mutex.unlock();
                const w = self.watchedOf(id) orelse return outcome;
                if (w.preview) |*p| if (p.port == port) {
                    wipePreview(w);
                };
            },
            .failed, .gave_up => {},
        }
        return outcome;
    }

    // -----------------------------------------------------------------------------------------
    // Talking to a helper
    // -----------------------------------------------------------------------------------------

    /// What an answer comes to for a change that a helper that is gone needs no telling of: what it
    /// held went with it, and the next one reads its lease.
    fn outcomeOrGone(self: *HelperDriver, id: u64, asked: Asked) Outcome {
        return switch (asked) {
            .ok => .ok,
            .err, .status, .keyed => failed,
            .absent, .lost => switch (self.life(id)) {
                .gone => .ok,
                .alive, .unknown => .gave_up,
            },
        };
    }

    fn askOrGone(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Outcome {
        return self.outcomeOrGone(id, try self.ask(client, id, cmd));
    }

    /// Sends `cmd` on a connection of its own and reads its reply. What the helper says unasked
    /// meanwhile reaches the sink.
    fn ask(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Asked {
        return self.askWithin(client, id, cmd, self.config.cmd_timeout_ms);
    }

    /// As `ask`, for what a helper is waited for although it is at a fork or a checkpoint. One of an
    /// earlier Ravine answers nothing else until that is made, and then does what it was asked: a stop
    /// given up before would cut the power of a guest that was never told, and a widening or a secret
    /// told failed would be in force. What is narrowed is not waited for: the network is cut instead.
    fn askPastDisk(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Asked {
        const ms = self.config.cmd_timeout_ms;
        return self.askWithin(client, id, cmd, if (self.isAtDisk(id)) @max(ms, self.config.fork_timeout_ms, self.config.checkpoint_timeout_ms) else ms);
    }

    /// Whether a worker waits for computer `id`'s helper to make a fork or a checkpoint.
    fn isAtDisk(self: *HelperDriver, id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.serving) |*one| if (one.*) |*h| if (h.disk == id and h.asks == id) return true;
        return false;
    }

    /// As `ask`, with `answer_ms` for the answer in place of `cmd_timeout_ms`. With null, the helper is
    /// reached and told in the time of any command, and its answer has no limit: the wait ends with
    /// it, with the helper, whose end closes the connection, or as the driver stops (`asking`).
    fn askWithin(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command, answer_ms: ?u32) Stopping!Asked {
        // A stop is asked all the same: what comes after it is the kill.
        const is_stop = switch (cmd) {
            .stop => true,
            else => false,
        };
        if (!is_stop and self.isSilent(id)) return .lost;
        // A helper that says things unasked without end never holds the command past its time.
        const timeout_ms = answer_ms orelse self.config.cmd_timeout_ms;
        const deadline = deadlineIn(timeout_ms);
        const conn = switch (try self.connect(id, deadline)) {
            .made => |fd| fd,
            .absent => return .absent,
            .lost => {
                self.markSilent(id);
                return .lost;
            },
        };
        socket.setTimeouts(conn, timeout_ms);
        client.fd = conn;
        client.in.len = 0;
        client.used = .{};
        defer client.close();
        const place: ?*?sys.Fd = switch (cmd) {
            .checkpoint, .fork => self.beginAsking(conn) orelse return error.Stopping,
            else => null,
        };
        defer if (place) |p| self.endAsking(p);
        client.send(cmd) catch |err| {
            if (place != null and self.stopped()) return error.Stopping;
            switch (err) {
                error.SendFailed => self.markSilent(id),
                // No frame holds it: nothing was sent.
                error.TooLong, error.BadText => return .{ .err = .failed },
                error.Unreachable, error.WrongPeer, error.Closed, error.RecvFailed, error.BadReply => {},
            }
            return .lost;
        };
        if (answer_ms == null) socket.setTimeouts(conn, 0);
        while (true) {
            if (place != null and self.stopped()) return error.Stopping;
            if (answer_ms != null and passed(deadline)) return .lost;
            const r = client.next() catch |err| {
                if (place != null and self.stopped()) return error.Stopping;
                switch (err) {
                    // It left what was asked unanswered for all of its time.
                    error.RecvFailed => self.markSilent(id),
                    error.Unreachable, error.WrongPeer, error.SendFailed, error.TooLong, error.BadText, error.Closed, error.BadReply => {},
                }
                return .lost;
            };
            switch (r) {
                .ok, .err, .status, .preview_opened => self.trust(id),
                .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners => {},
            }
            switch (r) {
                .ok => return .ok,
                .err => |e| return .{ .err = e.code },
                .status => |s| return .{ .status = .{ .generation = s.generation, .phase = s.phase } },
                .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners => self.deliverUnasked(id, null, r),
                .preview_opened => |p| {
                    if (control.keyOf(p.key) == null) return .lost;
                    return .{ .keyed = p.key[0..@sizeOf(PreviewKeyText)].* };
                },
            }
        }
    }

    /// Notes that a helper is asked for a checkpoint or a fork on `fd`; null once the driver stops. Only
    /// the workers ask for these, each for one at a time.
    fn beginAsking(self: *HelperDriver, fd: sys.Fd) ?*?sys.Fd {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopped()) return null;
        for (&self.asking) |*place| if (place.* == null) {
            place.* = fd;
            return place;
        };
        unreachable;
    }

    fn endAsking(self: *HelperDriver, place: *?sys.Fd) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        place.* = null;
    }

    const Connected = union(enum) { made: sys.Fd, absent, lost };

    /// A connection to computer `id`'s helper, made by `deadline`: a helper that hangs leaves no
    /// room for one on Linux, where a plain `connect` would wait for it without end.
    fn connect(self: *HelperDriver, id: u64, deadline: ?socket.Deadline) Stopping!Connected {
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return .absent;
        while (true) {
            if (self.stopped()) return error.Stopping;
            const conn = socket.connectStarted(path) catch return .absent;
            if (!conn.pending) {
                if (socket.peerIs(conn.fd, sys.geteuid()) and control.blocking(conn.fd)) return .{ .made = conn.fd };
                sys.close(conn.fd);
                return .lost;
            }
            sys.close(conn.fd);
            const left_ms = deadlineLeftMs(deadline);
            if (left_ms == 0) return .lost;
            sys.sleepMs(@min(self.config.poll_ms, left_ms));
        }
    }

    /// Whether the watched helper of computer `id` is silent (`Watched.silent`).
    fn isSilent(self: *HelperDriver, id: u64) bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return false;
        return w.silent;
    }

    /// Marks the watched helper of computer `id` silent, and has the monitor ask whether it is.
    fn markSilent(self: *HelperDriver, id: u64) void {
        self.doubt(id);
        {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            const w = self.watchedOf(id) orelse return;
            fallSilent(w, sys.tryAwakeNs() catch 0);
        }
        self.wakeMonitor();
    }

    /// `w` is silent from `now` on, unless it already is. The caller holds `watch_mutex`.
    fn fallSilent(w: *Watched, now: u64) void {
        if (w.silent) return;
        w.silent = true;
        w.silent_from_ns = now;
    }

    /// The silent helper `w` answered. The engine is told only of one that was away for longer than
    /// a wait for it: it takes that for a new start, and sends each unconfirmed answer again with its
    /// tries counted from zero, which for a helper slow at one thing alone would never end. The
    /// caller holds `watch_mutex`.
    fn speaksAgain(self: *HelperDriver, w: *Watched) void {
        w.silent = false;
        w.look = true;
        self.trust(w.computer);
        const now = sys.tryAwakeNs() catch return self.sayListening(w);
        if (now -| w.silent_from_ns > @as(u64, self.config.cmd_timeout_ms) * std.time.ns_per_ms) self.sayListening(w);
    }

    /// Hands what a helper said unasked to the sink. When `locked_w` is non-null, the caller holds
    /// `watch_mutex` and `locked_w` is the watched slot for `id`.
    fn deliverUnasked(self: *HelperDriver, id: u64, locked_w: ?*Watched, r: control.Reply) void {
        const sink = self.sink orelse return;
        const gen_opt = if (locked_w) |w| w.generation else null;
        const observation: driver_mod.Observation = switch (r) {
            .link_requested => |l| blk: {
                const gen = gen_opt orelse self.watching(id) orelse return self.dropEvent();
                const url = api.Url.init(l.url) catch return self.neverTaken(locked_w, l.n);
                break :blk .{ .link_requested = .{ .computer = @fromBackingInt(id), .helper_gen = gen, .url = url } };
            },
            .port_finished => |p| .{ .port_finished = .{ .port = @fromBackingInt(p.port_id) } },
            // It says that something happened, once: what holds now is what its `status` answers.
            .paused_by_fault => {
                if (locked_w) |w| w.look = true else self.lookAt(id);
                return;
            },
            .held, .yes_spent, .hold_ended => blk: {
                const gen = gen_opt orelse self.watching(id) orelse return self.dropEvent();
                break :blk holdObservation(id, gen, r) orelse return self.neverTaken(locked_w, numberOf(r));
            },
            .listeners => |l| blk: {
                const gen = gen_opt orelse self.watching(id) orelse return self.dropEvent();
                const seen = listenersOf(id, gen, l.ports) orelse return self.dropEvent();
                if (locked_w) |w| w.listeners = seen else self.keepListeners(&seen);
                break :blk .{ .listeners_seen = seen };
            },
            .ok, .err, .status, .preview_opened => return,
        };
        // One with a number comes on the monitor's connection alone, and is said again when the sink
        // has no room for it. A finished port is known by its own.
        const n = numberOf(r);
        const port: ?core.ids.PortId = switch (observation) {
            .port_finished => |p| p.port,
            .link_requested, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen, .computer_paused => null,
        };
        (if (locked_w != null and (n != 0 or port != null))
            sink.observeSaid(observation, .{ .computer = @fromBackingInt(id), .helper_gen = locked_w.?.generation, .n = n, .port = port })
        else
            sink.observe(observation)) catch |err| switch (err) {
            error.Full => self.dropEvent(),
        };
    }

    /// The number of what the helper says until it is told `taken`; 0 of anything else.
    fn numberOf(r: control.Reply) u64 {
        return switch (r) {
            inline .link_requested, .held, .yes_spent, .hold_ended => |e| e.n,
            .ok, .err, .status, .port_finished, .paused_by_fault, .listeners, .preview_opened => 0,
        };
    }

    /// What the helper said as `n` is nothing the engine takes: it is told so, for it would say it
    /// again.
    fn neverTaken(self: *HelperDriver, locked_w: ?*Watched, n: u64) void {
        self.dropEvent();
        if (locked_w) |w| if (n != 0) self.tellTaken(w, n);
    }

    /// The engine has what a helper said, or will never take it: the helper that said it is told, on
    /// the monitor's connection. With none open, it says it again once one is, and is told then. A
    /// port whose sign-in is done is closed instead.
    fn engineHas(ctx: *anyopaque, said: driver_mod.Said) void {
        const self = of(ctx);
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(@backingInt(said.computer)) orelse return;
        if (w.generation != said.helper_gen) return;
        const port = @backingInt(said.port orelse return self.tellTaken(w, said.n));
        const at = for (&w.finished) |*f| {
            if (f.port == port) return;
        } else for (&w.finished) |*f| {
            if (f.port == 0) break f;
        } else return;
        at.* = .{ .port = port };
        self.closeFinished(w);
    }

    /// Asks the helper of `w` to close each port in `finished` it was not asked to close on the
    /// connection that stands. The caller holds `watch_mutex`. The socket never waits.
    fn closeFinished(self: *HelperDriver, w: *Watched) void {
        for (&w.finished) |*f| {
            if (f.port == 0 or f.left > 0) continue;
            const fd = w.fd orelse return;
            var buf: [64]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{{\"close_port\":{{\"port_id\":{d}}}}}\n", .{f.port}) catch return;
            const sent = socket.sendSome(fd, line) catch 0;
            if (sent != line.len) {
                self.closeWatched(w);
                return self.wakeMonitor();
            }
            w.unanswered += 1;
            f.left = w.unanswered;
        }
    }

    /// The caller holds `watch_mutex`. The socket never waits.
    fn tellTaken(self: *HelperDriver, w: *Watched, n: u64) void {
        const fd = w.fd orelse return;
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{{\"taken\":{{\"n\":{d}}}}}\n", .{n}) catch return;
        const sent = socket.sendSome(fd, line) catch 0;
        if (sent != line.len) {
            self.closeWatched(w);
            return self.wakeMonitor();
        }
        w.unanswered += 1;
    }

    /// Keeps `seen` as the latest set of the helper the monitor watches, when it is that one.
    fn keepListeners(self: *HelperDriver, seen: *const core.input.ListenersSeen) void {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(@backingInt(seen.computer)) orelse return;
        if (w.generation == seen.helper_gen) w.listeners = seen.*;
    }

    /// Has the monitor ask the watched helper of computer `id` whether it holds the computer paused.
    fn lookAt(self: *HelperDriver, id: u64) void {
        {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            const w = self.watchedOf(id) orelse return;
            w.look = true;
        }
        self.wakeMonitor();
    }

    /// Asks the helper of `w` its `status`, with why it paused the computer, when it is to be asked
    /// and can be: once it answered all it was asked before, so that a refusal is known for the
    /// answer to this. The caller holds `watch_mutex`.
    fn askStatus(self: *HelperDriver, w: *Watched) void {
        if (!w.look or w.asked or w.resume_out or w.silent or w.unanswered > 0) return;
        const fd = w.fd orelse return;
        const line: []const u8 = if (w.says_no_why) status_line else status_why_line;
        const sent = socket.sendSome(fd, line) catch 0;
        if (sent != line.len) return self.closeWatched(w);
        w.look = false;
        w.asked = true;
        w.resume_since = false;
    }

    /// The helper of `w` answered its `status` on the monitor's connection: that it holds the
    /// computer paused is told, and the number of its policy looked at (`adoptedSeen`). The caller
    /// holds `watch_mutex`, so that a resume begins either after what this puts in the sink, which the
    /// engine then takes while the resume holds the computer, or before it, and the answer is asked for
    /// again.
    fn statusSeen(self: *HelperDriver, w: *Watched, generation: u64, phase: control.Phase, epoch: u64, fault: []const u8) void {
        if (!w.asked) return;
        w.asked = false;
        if (w.resume_since) {
            w.look = true;
            return;
        }
        if (generation != w.generation) return;
        self.adoptedSeen(w, epoch);
        switch (phase) {
            .paused => {},
            .waiting, .holding, .booted, .exited => return,
        }
        const sink = self.sink orelse return;
        const cause: ?api.PauseCause = if (fault.len == 0) null else if (std.mem.eql(u8, fault, "no_space")) .disk_full else .disk_failed;
        sink.observe(.{ .computer_paused = .{ .computer = @fromBackingInt(w.computer), .helper_gen = w.generation, .cause = cause } }) catch |err| switch (err) {
            // A pause always finds its computer's place.
            error.Full => self.dropEvent(),
        };
    }

    /// Resumes computer `id`. An answer of its helper's from before the resume says nothing of the
    /// computer from here on, and none is asked for until the resume is answered or given up.
    fn resumeComputer(self: *HelperDriver, client: *control.Client, id: u64) Stopping!Outcome {
        self.resumeOut(id, true);
        defer self.resumeOut(id, false);
        return self.simple(client, id, .@"resume");
    }

    fn resumeOut(self: *HelperDriver, id: u64, out: bool) void {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return;
        w.resume_out = out;
        if (out) w.resume_since = true;
    }

    /// Hands the engine again the latest set of listeners computer `id`'s watched helper
    /// reported, when it reported one.
    fn listenersAgain(self: *HelperDriver, id: u64) void {
        const sink = self.sink orelse return;
        const seen = blk: {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            const w = self.watchedOf(id) orelse return;
            break :blk w.listeners;
        } orelse return;
        sink.observe(.{ .listeners_seen = seen }) catch |err| switch (err) {
            // A set always finds its computer's place.
            error.Full => self.dropEvent(),
        };
    }

    fn dropEvent(self: *HelperDriver) void {
        _ = self.events_dropped.fetchAdd(1, .monotonic);
    }

    /// Whether the computer's helper holds its lock. A folder that is not there holds no helper.
    fn life(self: *HelperDriver, id: u64) Life {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return .unknown;
        var lock_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_mod.file_name }) catch return .unknown;
        if (!exists(dir)) return .gone;
        const free = lock_mod.probeFree(path) catch |err| return switch (err) {
            error.NotFound => .gone,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.LockFailed => .unknown,
        };
        return if (free) .gone else .alive;
    }

    const Launched = struct { pid: ?c.pid_t, lifeline: ?sys.Fd };

    /// Starts the helper of generation `gen`: as a child of the engine, with the read end of its
    /// lifeline at descriptor 3, as a launchd job, or in a systemd scope. In each, what it says is
    /// added to its log in `dir`.
    fn launch(self: *HelperDriver, dir: [:0]const u8, id: u64, gen: u32) error{LaunchFailed}!Launched {
        var hex: [16]u8 = undefined;
        lease_mod.hex16(&hex, id);
        var argv: Argv = .{};
        argv.add(self.config.helper_bin) catch return error.LaunchFailed;
        for ([_][]const u8{ "run", "--computer", &hex, "--data", self.config.data_dir }) |a| argv.add(a) catch return error.LaunchFailed;
        argv.add("--generation") catch return error.LaunchFailed;
        argv.addInt(gen) catch return error.LaunchFailed;
        const paths = [_][2][]const u8{ .{ "--libkrun", self.config.libkrun_path }, .{ "--gvproxy", self.config.gvproxy_path }, .{ "--kernel", self.config.kernel_path } };
        for (paths) |p| if (p[1].len > 0) {
            argv.add(p[0]) catch return error.LaunchFailed;
            argv.add(p[1]) catch return error.LaunchFailed;
        };
        // Those its recipe asks for. A computer that says none has the helper's own.
        if (recipes.machine.read(&sys.real, dir) catch return error.LaunchFailed) |m| {
            argv.add("--cpus") catch return error.LaunchFailed;
            argv.addInt(m.cpus) catch return error.LaunchFailed;
            argv.add("--mem") catch return error.LaunchFailed;
            argv.addInt(m.memory_mib) catch return error.LaunchFailed;
        }
        switch (self.config.launch_mode) {
            .direct => {
                var fds: [2]c.fd_t = undefined;
                if (c.pipe(&fds) != 0) return error.LaunchFailed;
                for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
                argv.add("--lifeline") catch return error.LaunchFailed;
                argv.add("3") catch return error.LaunchFailed;
                // What it says goes to its own log, as in the other modes. A log that does not open
                // keeps no computer from starting: what it says is then lost.
                var log_buf: sys.PathBuf = undefined;
                const log: ?sys.Fd = if (sys.pathZ(&log_buf, "{s}/helper.log", .{dir})) |p| sys.open(p, .append_create) catch null else |_| null;
                defer if (log) |fd| sys.close(fd);
                const keep = [_]spawn.Keep{
                    .{ .from = fds[0], .to = 3 },
                    .{ .from = log orelse -1, .to = c.STDOUT_FILENO },
                    .{ .from = log orelse -1, .to = c.STDERR_FILENO },
                };
                const pid = spawn.spawn(.{
                    .path = argv.ptr(0),
                    .argv = argv.list(),
                    .env = &spawn.clean_env,
                    .keep = if (log == null) keep[0..1] else &keep,
                }) catch {
                    sys.close(fds[0]);
                    sys.close(fds[1]);
                    return error.LaunchFailed;
                };
                sys.close(fds[0]);
                return .{ .pid = pid, .lifeline = fds[1] };
            },
            .launchd => {
                var text_buf: [16 * 1024]u8 = undefined;
                var w: std.Io.Writer = .fixed(&text_buf);
                var log_buf: sys.PathBuf = undefined;
                const log = sys.pathZ(&log_buf, "{s}/helper.log", .{dir}) catch return error.LaunchFailed;
                launchd.plist(&w, .{ .folder = self.folderTag() orelse return error.LaunchFailed, .computer = id, .argv = argv.slices(), .log_path = log }) catch return error.LaunchFailed;
                sys.writeFileAtomic(dir, "helper.plist", w.buffered()) catch return error.LaunchFailed;
                var plist_buf: sys.PathBuf = undefined;
                const plist = sys.pathZ(&plist_buf, "{s}/helper.plist", .{dir}) catch return error.LaunchFailed;
                // A job of the label left from an earlier generation is unloaded first: launchd
                // bootstraps a label only once.
                _ = self.launchctl(.bootout, id, plist);
                const code = self.launchctl(.bootstrap, id, plist) orelse return error.LaunchFailed;
                if (code != 0) return error.LaunchFailed;
                return .{ .pid = null, .lifeline = null };
            },
            .systemd_scope => {
                // A scope left from an earlier helper of the computer is stopped first, with
                // whatever still runs in it: systemd makes a unit of a name only once.
                _ = self.systemctl(.stop, id);
                var buf: [96]u8 = undefined;
                var args: [systemd.run_args][]const u8 = undefined;
                const scope = systemd.runArgv(self.folderTag() orelse return error.LaunchFailed, id, &buf, &args) catch return error.LaunchFailed;
                var scoped: Argv = .{};
                scoped.add(self.config.systemd_run_path) catch return error.LaunchFailed;
                for (scope[1..]) |a| scoped.add(a) catch return error.LaunchFailed;
                for (argv.slices()) |a| scoped.add(a) catch return error.LaunchFailed;
                var env_buf: [sys.path_max + 32]u8 = undefined;
                const env = self.systemdEnv(&env_buf) orelse return error.LaunchFailed;
                // What `systemd-run` and then the helper say goes to the helper's own log, as a
                // launchd job's does: never to the engine's.
                var log_buf: sys.PathBuf = undefined;
                const log_path = sys.pathZ(&log_buf, "{s}/helper.log", .{dir}) catch return error.LaunchFailed;
                const log = sys.open(log_path, .append_create) catch return error.LaunchFailed;
                defer sys.close(log);
                // `systemd-run` becomes the helper once its scope is made. Detached, it is no
                // child of the engine, which neither reaps it nor ends it by ending.
                spawn.spawnDetached(.{
                    .path = scoped.ptr(0),
                    .argv = scoped.list(),
                    .env = &env,
                    .keep = &.{ .{ .from = log, .to = c.STDOUT_FILENO }, .{ .from = log, .to = c.STDERR_FILENO } },
                }) catch return error.LaunchFailed;
                return .{ .pid = null, .lifeline = null };
            },
        }
    }

    /// The environment of `systemd-run` and `systemctl`: the clean one, and where they find the
    /// user's systemd, written in `buf`. Null when the driver was given no such place.
    fn systemdEnv(self: *const HelperDriver, buf: []u8) ?[spawn.clean_env.len + 1:null]?[*:0]const u8 {
        if (self.config.runtime_dir.len == 0) return null;
        const entry = std.fmt.bufPrintSentinel(buf, "{s}={s}", .{ systemd.runtime_dir_var, self.config.runtime_dir }, 0) catch return null;
        var env: [spawn.clean_env.len + 1:null]?[*:0]const u8 = @splat(null);
        for (spawn.clean_env, 0..) |e, i| env[i] = e;
        env[spawn.clean_env.len] = entry.ptr;
        return env;
    }

    /// Runs `launchctl` or `systemctl` to its end: its exit code; null when it did not run, or was
    /// ended for taking too long. What it was asked is then taken for not done, and a helper's lock
    /// still says whether the helper is gone.
    fn runControlTool(self: *const HelperDriver, argv: *const Argv, env: [*:null]const ?[*:0]const u8) ?u8 {
        const pid = spawn.spawn(.{ .path = argv.ptr(0), .argv = argv.list(), .env = env }) catch return null;
        const deadline = deadlineIn(self.config.tool_timeout_ms);
        var letting_go: ?socket.Deadline = null;
        while (true) {
            const ended = (spawn.reap(pid) catch return null) orelse {
                if (letting_go == null and self.stopped()) letting_go = deadlineIn(self.config.tool_stop_ms);
                const late = passed(deadline) or if (letting_go) |d| d.expired() else false;
                if (!late) {
                    sys.sleepMs(2);
                    continue;
                }
                spawn.killChild(pid) catch |err| switch (err) {
                    error.KillFailed => {},
                };
                _ = spawn.wait(pid) catch return null;
                return null;
            };
            return switch (ended) {
                .code => |code| code,
                .signal => null,
            };
        }
    }

    /// What the names of this engine's scopes and jobs tell its data folder by from any other of the
    /// machine: the folder itself, whatever path leads to it. Null when it cannot be read.
    pub fn folderTag(self: *const HelperDriver) ?u64 {
        var buf: sys.PathBuf = undefined;
        const info = sys.stat(sys.pathZ(&buf, "{s}", .{self.config.data_dir}) catch return null) catch return null;
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u64{ info.dev, info.ino }));
    }

    /// Runs `systemctl` for computer `id`'s scope: its exit code, or null when it did not run.
    fn systemctl(self: *HelperDriver, cmd: systemd.Command, id: u64) ?u8 {
        var unit_buf: [systemd.unit_len]u8 = undefined;
        var args: [5][]const u8 = undefined;
        const list = systemd.argvOf(cmd, self.folderTag() orelse return null, id, &unit_buf, &args);
        var argv: Argv = .{};
        argv.add(self.config.systemctl_path) catch return null;
        for (list[1..]) |a| argv.add(a) catch return null;
        var env_buf: [sys.path_max + 32]u8 = undefined;
        const env = self.systemdEnv(&env_buf) orelse return null;
        return self.runControlTool(&argv, &env);
    }

    /// Runs `launchctl` for computer `id`: its exit code, or null when it did not run.
    fn launchctl(self: *HelperDriver, cmd: launchd.Command, id: u64, plist: []const u8) ?u8 {
        var buf: [256]u8 = undefined;
        var args: [5][]const u8 = undefined;
        const list = launchd.argvOf(cmd, sys.geteuid(), self.folderTag() orelse return null, id, plist, &buf, &args) catch return null;
        var argv: Argv = .{};
        argv.add(self.config.launchctl_path) catch return null;
        for (list[1..]) |a| argv.add(a) catch return null;
        return self.runControlTool(&argv, &spawn.clean_env);
    }

    /// Lets go of what started a helper proved gone: its launchd job is unloaded, its scope
    /// stopped, and with it whatever the helper left running there.
    fn bootout(self: *HelperDriver, id: u64) void {
        switch (self.config.launch_mode) {
            .direct => {},
            .launchd => _ = self.launchctl(.bootout, id, ""),
            .systemd_scope => _ = self.systemctl(.stop, id),
        }
    }

    /// Kills a helper wanted gone: the child this driver spawned, one an earlier engine spawned as
    /// the process `held` that the monitor's connection reached, or the launchd job by its label or
    /// the scope by its unit, never a pid that may have been given to another process since. An older
    /// engine gave its jobs and scopes names that say nothing of the data folder: a helper of one is
    /// killed as the process it is, and none is asked for by such a name, which may be another folder's.
    fn kill(self: *HelperDriver, id: u64, pid: ?c.pid_t, held: ?*const peer.Peer) void {
        switch (self.config.launch_mode) {
            .direct => if (pid) |p| {
                spawn.killChild(p) catch |err| switch (err) {
                    error.KillFailed => {},
                };
            } else self.killListening(id, held),
            .launchd => {
                _ = self.launchctl(.kill, id, "");
                self.killListening(id, held);
            },
            .systemd_scope => {
                _ = self.systemctl(.kill, id);
                self.killListening(id, held);
            },
        }
    }

    /// Kills the watched helper of computer `id`.
    fn killWatched(self: *HelperDriver, id: u64) void {
        var pid: ?c.pid_t = null;
        var held: ?peer.Peer = null;
        {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            if (self.watchedOf(id)) |w| {
                pid = w.pid;
                if (w.process) |*p| held = p.copy();
            }
        }
        defer if (held) |*p| p.close();
        self.kill(id, pid, if (held) |*p| p else null);
    }

    /// Kills the helper that listens on computer `id`'s socket, while the computer's lock is held:
    /// who it is is known first, and the lock read after, so a helper that let it go meanwhile is
    /// not there to kill, and neither is one started since. It is `held`, or, without it or once
    /// that one is gone, whoever a new connection reaches.
    fn killListening(self: *HelperDriver, id: u64, held: ?*const peer.Peer) void {
        if (held) |process| switch (self.life(id)) {
            .alive => if (process.kill()) return,
            .gone, .unknown => return,
        };
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return;
        var listening = peer.Peer.at(path, sys.geteuid()) orelse return;
        defer listening.close();
        switch (self.life(id)) {
            // One that ended since is not there to kill.
            .alive => _ = listening.kill(),
            .gone, .unknown => {},
        }
    }

    /// Whether the watched helper `gen` of computer `id` has its lifeline held; null when no such
    /// helper is watched.
    fn lifelineOf(self: *HelperDriver, id: u64, gen: u32) ?bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return null;
        return if (w.generation == gen) w.lifeline != null else null;
    }

    /// Has the monitor ask computer `id`'s helper for its lifeline now, when it is not asked
    /// already: a start waits for it.
    fn askLifelineNow(self: *HelperDriver, id: u64) void {
        {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            const w = self.watchedOf(id) orelse return;
            if (w.claim != null or w.lifeline != null or w.lifeline_next_ns == 0) return;
            w.lifeline_next_ns = 0;
        }
        self.wakeMonitor();
    }

    /// Asks computer `id`'s helper for the write end of its lifeline, on a connection that never
    /// waits: the line comes on it, or one byte that refuses. Null when it takes no connection.
    fn startClaim(self: *HelperDriver, id: u64) ?sys.Fd {
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return null;
        const conn = socket.connectStarted(path) catch return null;
        const sent = !conn.pending and socket.peerIs(conn.fd, sys.geteuid()) and
            (socket.sendSome(conn.fd, control.take_lifeline) catch 0) == control.take_lifeline.len;
        if (sent) return conn.fd;
        sys.close(conn.fd);
        return null;
    }

    /// Takes what came on the claim `fd` of the helper at place `at` of `watched`. The line is
    /// held, unless its gvproxy is to end: its computer is stale, or a cut was asked that found no
    /// line held. A helper that has none is asked again a moment later.
    fn endClaim(self: *HelperDriver, at: usize, fd: sys.Fd, now: ?u64) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = &self.watched[at];
        // Let go of while the monitor waited.
        if (!w.used or w.claim != fd) return;
        const line: ?sys.Fd = control.recvFd(fd) catch null;
        sys.close(fd);
        w.claim = null;
        w.claim_pause_ms = 0;
        w.lifeline_next_ns = (now orelse 0) +| @as(u64, self.config.lifeline_retry_ms) * std.time.ns_per_ms;
        const taken = line orelse {
            // Asked after the cut, it had no gvproxy of before it.
            if (w.claim_cuts == w.cuts) w.cuts_done = w.cuts;
            return;
        };
        // Held only by the engine: no program it starts later inherits it.
        _ = c.fcntl(taken, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const cut = w.cuts != w.cuts_done;
        w.cuts_done = w.cuts;
        // A start gave it one meanwhile: this one is of no use.
        if (w.lifeline != null) return sys.close(taken);
        if (cut or if (self.staleOf(w.computer)) |st| st.cuts() else false) {
            sys.close(taken);
            // The fresh line of the gvproxy the helper starts again is asked for at once.
            if (cut) w.lifeline_next_ns = 0;
            return;
        }
        w.lifeline = taken;
    }

    /// Lets go of a claim its helper did not answer in its time. The next waits longer each time,
    /// and until the helper answered a ping.
    fn claimLate(self: *HelperDriver, w: *Watched, now: u64) void {
        sys.close(w.claim.?);
        w.claim = null;
        fallSilent(w, now);
        self.doubt(w.computer);
        w.claim_pause_ms = @min(@max(self.config.lifeline_retry_ms, w.claim_pause_ms *| 2), claim_pause_max_ms);
        w.lifeline_next_ns = now +| @as(u64, w.claim_pause_ms) * std.time.ns_per_ms;
    }

    /// Takes the lifeline of a helper the monitor does not watch, waiting for it at most
    /// `cmd_timeout_ms`; null when it gives none.
    fn takeUnwatchedLine(self: *HelperDriver, id: u64) ?sys.Fd {
        const conn = switch (self.connect(id, deadlineIn(self.config.cmd_timeout_ms)) catch return null) {
            .made => |fd| fd,
            .absent, .lost => return null,
        };
        defer sys.close(conn);
        socket.setTimeouts(conn, self.config.cmd_timeout_ms);
        socket.sendAll(conn, control.take_lifeline) catch return null;
        return control.recvFd(conn) catch null;
    }

    /// Ends the watched helper's gvproxy, without waiting: its lifeline is closed, or, when the
    /// engine holds none, as while gvproxy started again, the monitor closes the one it takes next.
    /// No narrowing cut ever skips one.
    fn cutWatched(self: *HelperDriver, id: u64) Cut {
        const how: Cut = how: {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            const w = self.watchedOf(id) orelse return .unwatched;
            // The fresh line of the gvproxy the helper starts again is asked for at once.
            if (w.claim_pause_ms == 0) w.lifeline_next_ns = 0;
            if (w.lifeline) |fd| {
                sys.close(fd);
                w.lifeline = null;
                break :how .done;
            }
            w.cuts +%= 1;
            break :how .asked;
        };
        self.wakeMonitor();
        return how;
    }

    /// What `cutWatched` did: ended gvproxy, left it to the monitor to end, or found no helper.
    const Cut = enum { done, asked, unwatched };

    /// Whether the cuts asked of computer `id`'s watched helper are done, or are not to be waited
    /// for: it answers nothing, and the monitor ends its gvproxy once it does.
    fn cutSettled(self: *HelperDriver, id: u64) bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return true;
        return w.cuts == w.cuts_done or w.silent;
    }

    /// Ends the computer's gvproxy: its lifeline is closed (`GvKill`), and never the helper. The
    /// caller has the computer's lock, and tells what it failed at only once this returns: the
    /// helper is waited for, at most `cmd_timeout_ms`.
    fn cutLifeline(self: *HelperDriver, id: u64) void {
        switch (self.cutWatched(id)) {
            .done => {},
            .asked => {
                const deadline = deadlineIn(self.config.cmd_timeout_ms);
                var looks: Looks = .{};
                while (!self.cutSettled(id) and !passed(deadline) and !self.stopped()) looks.sleep(self.config.poll_ms);
            },
            .unwatched => if (self.takeUnwatchedLine(id)) |line| sys.close(line),
        }
    }

    // -----------------------------------------------------------------------------------------
    // The monitor
    // -----------------------------------------------------------------------------------------

    /// Watches generation `gen` of computer `id`'s helper. When the helper watched changes, a
    /// stop the monitor asked of the one before is not this one's: its clock starts again, so
    /// the new helper is asked to stop before it is killed.
    fn watch(self: *HelperDriver, id: u64, gen: u32, pid: ?c.pid_t, lifeline: ?sys.Fd) void {
        if (self.watchLocked(id, gen, pid, lifeline)) self.restartStaleStop(id);
        self.wakeMonitor();
    }

    /// `watch` under `watch_mutex`. Returns whether the helper watched changed: a later
    /// generation, or a computer not watched before.
    fn watchLocked(self: *HelperDriver, id: u64, gen: u32, pid: ?c.pid_t, lifeline: ?sys.Fd) bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        if (self.watchedOf(id)) |w| {
            // A later generation takes the place of an earlier one, never the other way.
            if (w.generation > gen) {
                if (lifeline) |fd| sys.close(fd);
                return false;
            }
            const changed = w.generation < gen;
            if (changed) {
                // The earlier helper's connection and lifeline are of a helper that is gone.
                self.releaseWatched(w);
                w.* = .{ .used = true, .computer = id, .generation = gen };
            }
            // The same helper watched again keeps its lifeline unless it is given a new one.
            if (lifeline) |new| {
                if (w.lifeline) |old| if (old != new) sys.close(old);
                w.lifeline = new;
            }
            if (pid) |p| w.pid = p;
            return changed;
        }
        const slot = for (&self.watched) |*w| {
            if (!w.used) break w;
        } else {
            // Every place is taken, which the engine's limits never let happen: the helper is
            // not watched, and its lifeline stays with nobody.
            if (lifeline) |fd| sys.close(fd);
            return false;
        };
        slot.* = .{ .used = true, .computer = id, .generation = gen, .pid = pid, .lifeline = lifeline };
        return true;
    }

    /// Watches again a helper that would not stop, as it was held.
    fn watchAgain(self: *HelperDriver, old: *const Watched) void {
        self.watch(old.computer, old.generation, old.pid, old.lifeline);
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        if (self.watchedOf(old.computer)) |w| if (w.generation == old.generation) {
            w.helper_lease_version = old.helper_lease_version;
            w.silent = old.silent;
            w.silent_from_ns = old.silent_from_ns;
            w.cuts = old.cuts;
            w.cuts_done = old.cuts_done;
            wipePreview(w);
            w.preview = old.preview;
            for (&w.finished, &old.finished) |*now, *was| now.port = was.port;
            if (w.process == null) {
                w.process = old.process;
                return;
            }
        };
        if (old.process) |held| {
            var process = held;
            process.close();
        }
    }

    /// Forgets when the monitor asked computer `id`'s helper to stop: the helper it asked is
    /// no longer the one watched.
    fn restartStaleStop(self: *HelperDriver, id: u64) void {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        if (self.staleOf(id)) |st| st.stop_asked_ns = null;
    }

    /// Stops watching the computer's helper and hands back what the monitor held of it.
    fn unwatch(self: *HelperDriver, id: u64) ?Watched {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        const w = self.watchedOf(id) orelse return null;
        self.closeWatched(w);
        dropClaim(w);
        self.dropAdopted(w);
        const held = w.*;
        wipePreview(w);
        w.* = .{};
        return held;
    }

    /// Who a place of `watched` held when the monitor looked, to act on it with the lock let go
    /// and check, once it is taken again, that the place still holds that helper.
    const Seen = struct { at: usize, computer: u64, generation: u32, claim: bool, cuts: u32, probe_life: bool };

    fn remainingMs(now_ns: u64, target_ns: u64) u32 {
        if (now_ns >= target_ns) return 1;
        const diff = target_ns - now_ns;
        const ms = (diff + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(ms, 2000));
    }

    /// The monitor's thread waits for the helpers' sockets alone, all at once, and for no helper: one
    /// that hangs holds up nothing of the others.
    fn monitorMain(self: *HelperDriver) void {
        var fds: [2 * watch_max + 1]socket.PollFd = undefined;
        var at: [2 * watch_max]usize = undefined;
        var places: [watch_max]Seen = undefined;
        var claims: [watch_max]?sys.Fd = undefined;
        var connected: [watch_max]?sys.Fd = undefined;
        var lives: [watch_max]Life = undefined;
        // Connected helpers are probed on a coarse 2s interval (scaled down for small test
        // `poll_ms`); socket HUP/EOF and `monitor_wake` trigger immediate exit/connect checks.
        const life_probe_ns: u64 = @as(u64, @min(@as(u32, 2000), @max(self.config.poll_ms, 1) *| 40)) * std.time.ns_per_ms;
        while (!self.stopped()) {
            // Drain before reading shared state so any signal posted after snapshotting wakes `poll`.
            if (self.monitor_wake) |*wake| wake.drain();
            const now: ?u64 = sys.tryAwakeNs() catch null;
            var m: usize = 0;
            self.watch_mutex.lock();
            for (&self.watched, 0..) |*w, i| {
                if (!w.used) continue;
                if (now) |t| if (w.claim != null and t >= w.claim_end_ns) self.claimLate(w, t);
                // A helper that let something time out says on the connection that stands when it
                // is back: one ping waits there, however long it takes.
                if (w.silent and w.unanswered == 0) if (w.fd) |fd| {
                    const sent = socket.sendSome(fd, ping_line) catch 0;
                    if (sent == ping_line.len) w.unanswered = 1 else self.closeWatched(w);
                };
                // A helper whose lifeline the engine does not hold, adopted after a restart or
                // whose line a narrowing ended, is asked for a fresh one, once it answers: at most
                // once every `lifeline_retry_ms`.
                const claim = if (now) |t| w.lifeline == null and w.claim == null and w.fd != null and w.unanswered == 0 and !w.silent and t >= w.lifeline_next_ns else false;
                const probe_life = w.fd == null or if (now) |t| t >= w.next_life_ns else true;
                if (probe_life) {
                    if (now) |t| w.next_life_ns = t + life_probe_ns;
                }
                places[m] = .{ .at = i, .computer = w.computer, .generation = w.generation, .claim = claim, .cuts = w.cuts, .probe_life = probe_life };
                connected[m] = if (w.fd) |fd| fd else null;
                m += 1;
            }
            self.watch_mutex.unlock();
            // Connections are opened and locks probed with the lock let go: neither holds up a
            // worker that watches or lets go of a helper.
            for (places[0..m], connected[0..m]) |p, *conn| {
                conn.* = if (conn.* == null) self.connectTo(p.computer) else null;
            }
            var any_gone = false;
            for (places[0..m], lives[0..m]) |p, *l| {
                l.* = if (p.probe_life) self.life(p.computer) else .alive;
                switch (l.*) {
                    .gone => any_gone = true,
                    .alive, .unknown => {},
                }
            }
            for (places[0..m], claims[0..m]) |p, *claim| claim.* = if (p.claim) self.startClaim(p.computer) else null;

            self.takeAdopted();
            const has_stale = self.stopStale();
            const has_ending = self.collectEnding();

            var n: usize = 0;
            var min_wait_ms: ?u32 = if (has_stale or has_ending) self.config.poll_ms else null;
            const now_after: ?u64 = sys.tryAwakeNs() catch null;
            self.watch_mutex.lock();
            for (places[0..m], claims[0..m]) |p, started| {
                const w = &self.watched[p.at];
                const same = w.used and w.computer == p.computer and w.generation == p.generation;
                const claim = started orelse {
                    // It took no connection: asked again a moment later.
                    if (same and p.claim) w.lifeline_next_ns = (now_after orelse 0) +| @as(u64, self.config.lifeline_retry_ms) * std.time.ns_per_ms;
                    continue;
                };
                if (!same or w.claim != null or w.lifeline != null) {
                    sys.close(claim);
                    continue;
                }
                w.claim = claim;
                w.claim_cuts = p.cuts;
                w.claim_end_ns = (now_after orelse 0) +| @as(u64, self.config.cmd_timeout_ms) * std.time.ns_per_ms;
            }
            for (places[0..m], connected[0..m]) |p, conn| {
                const fresh = conn orelse continue;
                const w = &self.watched[p.at];
                if (w.used and w.computer == p.computer and w.generation == p.generation and w.fd == null) {
                    w.fd = fresh;
                    w.len = 0;
                    w.unanswered = hello_lines;
                    w.look = true;
                    // Who it is, while the connection stands.
                    if (peer.Peer.of(fresh, sys.geteuid())) |process| {
                        if (w.process) |*old| old.close();
                        w.process = process;
                    }
                    if (now_after) |t| w.next_life_ns = t + life_probe_ns;
                    self.sayListening(w);
                } else sys.close(fresh);
            }

            for (&self.watched, 0..) |*w, i| {
                if (!w.used) continue;
                self.askStatus(w);
                self.closeFinished(w);
                if (w.fd) |fd| {
                    fds[n] = .{ .fd = fd, .events = socket.poll_in, .revents = 0 };
                    at[n] = i;
                    n += 1;
                    const rem = if (now_after) |t| remainingMs(t, w.next_life_ns) else self.config.poll_ms;
                    min_wait_ms = if (min_wait_ms) |cur| @min(cur, rem) else rem;
                } else {
                    min_wait_ms = @min(min_wait_ms orelse self.config.poll_ms, self.config.poll_ms);
                }
                const claim_wait_ns: ?u64 = if (w.claim) |fd| claim: {
                    fds[n] = .{ .fd = fd, .events = socket.poll_in, .revents = 0 };
                    at[n] = i;
                    n += 1;
                    break :claim w.claim_end_ns;
                    // One that owes an answer is asked for its line once that came.
                } else if (w.lifeline == null and w.fd != null and w.unanswered == 0) w.lifeline_next_ns else null;
                if (claim_wait_ns) |until| {
                    const rem = if (now_after) |t| remainingMs(t, until) else self.config.poll_ms;
                    min_wait_ms = if (min_wait_ms) |cur| @min(cur, rem) else rem;
                }
            }
            self.watch_mutex.unlock();

            const sock_n = n;
            const has_wake = if (self.monitor_wake) |wake| blk: {
                fds[n] = .{ .fd = wake.read_fd, .events = socket.poll_in, .revents = 0 };
                n += 1;
                break :blk true;
            } else false;

            const timeout: c_int = if (any_gone or self.stopped())
                0
            else if (min_wait_ms) |ms|
                @intCast(@min(@max(ms, 1), 2000))
            else if (has_wake)
                -1
            else
                @intCast(@min(self.config.poll_ms, 1000));

            if (n == 0) {
                if (timeout > 0) sys.sleepMs(@intCast(timeout));
            } else {
                _ = c.poll(&fds, @intCast(n), timeout);
            }

            const now_read: ?u64 = sys.tryAwakeNs() catch null;
            for (fds[0..sock_n], at[0..sock_n]) |p, i| {
                if (p.revents != 0) self.endClaim(i, p.fd, now_read);
            }
            self.watch_mutex.lock();
            for (fds[0..sock_n], at[0..sock_n]) |p, i| {
                if (p.revents == 0) continue;
                const w = &self.watched[i];
                // The place may have been let go and taken again while the monitor waited.
                if (w.fd == null or w.fd.? != p.fd) continue;
                self.readWatched(w);
            }
            // A helper seen gone before the wait is reported only if its place still holds it:
            // one watched again since, of a later generation, is not taken for gone.
            for (places[0..m], lives[0..m]) |p, l| switch (l) {
                .gone => {
                    const w = &self.watched[p.at];
                    if (w.used and w.computer == p.computer and w.generation == p.generation) self.exited(w);
                },
                .alive, .unknown => {},
            };
            self.watch_mutex.unlock();
        }
    }

    /// Has the helper of each stale computer (`Stale`) that still runs stopped, or asked back what it is
    /// to take back, by a thread of its own (`stopperMain`): it waits for that helper. Returns whether
    /// any computer was stale.
    fn stopStale(self: *HelperDriver) bool {
        for (&self.stoppers) |*slot| if (slot.*) |st| if (st.done.load(.acquire)) self.joinStopper(slot);
        var ids: [core.limits.computers]u64 = undefined;
        var n: usize = 0;
        {
            self.stale_mutex.lock();
            defer self.stale_mutex.unlock();
            for (&self.stale) |*st| if (st.used and (st.asks() or !st.waits)) {
                ids[n] = st.computer;
                n += 1;
            };
        }
        next: for (ids[0..n]) |id| {
            var free: ?*?*Stopper = null;
            for (&self.stoppers) |*slot| {
                const st = slot.* orelse {
                    if (free == null) free = slot;
                    continue;
                };
                if (st.computer == id) continue :next;
            }
            // What holds the computer's lock is starting, ending or removing it: looked at again
            // at the next turn.
            const lives = lives: {
                const m = self.tryLockComputer(id) orelse continue;
                defer self.unlockComputer(m);
                break :lives self.life(id);
            };
            switch (lives) {
                .gone => {
                    self.helperGone(id);
                    continue;
                },
                .alive, .unknown => {},
            }
            // One that cannot be started is started at the next turn.
            const slot = free orelse break;
            const st = self.gpa.create(Stopper) catch break;
            st.* = .{ .computer = id, .thread = undefined };
            st.thread = std.Thread.spawn(.{}, stopperMain, .{ self, st }) catch {
                self.gpa.destroy(st);
                break;
            };
            slot.* = st;
        }
        return n > 0;
    }

    fn joinStopper(self: *HelperDriver, slot: *?*Stopper) void {
        const st = slot.* orelse return;
        st.thread.join();
        self.gpa.destroy(st);
        slot.* = null;
    }

    /// Stops the helper of stale computer `st.computer`: it is asked to stop, and killed once
    /// `cmd_timeout_ms` passed since, or at once when it does not say it will. One that is only to take
    /// a widening back is asked to, every `lifeline_retry_ms`. Ends once the helper is gone or the mark
    /// is lifted.
    fn stopperMain(self: *HelperDriver, st: *Stopper) void {
        defer {
            st.done.store(true, .release);
            self.wakeMonitor();
        }
        const client = self.gpa.create(control.Client) catch return;
        defer self.gpa.destroy(client);
        client.* = .{ .fd = -1 };
        while (!self.stopped()) {
            var left = (self.stopStaleOnce(client, st.computer) catch return) orelse return;
            // In short sleeps: the driver, let go, waits for this thread.
            while (left > 0 and !self.stopped()) {
                const ms = @min(left, @max(self.config.poll_ms, 1));
                sys.sleepMs(ms);
                left -= ms;
            }
        }
    }

    /// One turn of `stopperMain`, with the computer's lock: how long until the next, in milliseconds,
    /// or null once nothing is left to do.
    fn stopStaleOnce(self: *HelperDriver, client: *control.Client, id: u64) Stopping!?u32 {
        const m = self.lockComputer(id);
        defer self.unlockComputer(m);
        switch (self.life(id)) {
            .gone => {
                self.helperGone(id);
                return null;
            },
            .alive, .unknown => {},
        }
        const again = self.config.poll_ms;
        if (self.isAskedBack(id)) {
            if (self.isSilent(id)) return self.config.lifeline_retry_ms;
            if (try self.askAllBack(client, id)) return null;
            self.keepOff(id);
            return self.config.lifeline_retry_ms;
        }
        const now = sys.tryAwakeNs() catch return again;
        const asked = asked: {
            self.stale_mutex.lock();
            defer self.stale_mutex.unlock();
            // Lifted meanwhile.
            const st = self.staleOf(id) orelse return null;
            if (!st.stopsNow()) return null;
            const was = st.stop_asked_ns;
            if (was == null) st.stop_asked_ns = now;
            break :asked was;
        };
        if (asked) |since| {
            if (now -| since >= @as(u64, self.config.cmd_timeout_ms) * std.time.ns_per_ms) self.killWatched(id);
            return again;
        }
        self.cutLifeline(id);
        switch (try self.ask(client, id, .stop)) {
            .ok => {},
            // Asked and not stopping: killed now.
            .err, .status, .keyed, .absent, .lost => self.killWatched(id),
        }
        return again;
    }

    /// Whether computer `id`'s helper is to take something back, and not to stop.
    fn isAskedBack(self: *HelperDriver, id: u64) bool {
        self.stale_mutex.lock();
        defer self.stale_mutex.unlock();
        const st = self.staleOf(id) orelse return false;
        return !st.stopsNow() and st.asks();
    }

    /// Asks computer `id`'s helper for all it is to take back. True once it confirmed each.
    fn askAllBack(self: *HelperDriver, client: *control.Client, id: u64) Stopping!bool {
        while (true) {
            const back: ?Back, const given: ?Given = asked: {
                self.stale_mutex.lock();
                defer self.stale_mutex.unlock();
                const st = self.staleOf(id) orelse return true;
                break :asked .{ if (st.back) |b| b.* else null, st.nextGiven() };
            };
            if (back) |b| {
                if (!try self.askBack(client, id, &b)) return false;
                self.confirmed(id, b.epoch);
            } else if (given) |g| {
                if (!try self.askGivenBack(client, id, g)) return false;
            } else return true;
        }
    }

    /// Computer `id`'s helper did not confirm what it was asked back: its network goes off, and stays so
    /// until it does.
    fn keepOff(self: *HelperDriver, id: u64) void {
        {
            self.stale_mutex.lock();
            defer self.stale_mutex.unlock();
            const st = self.staleOf(id) orelse return;
            if (st.off or !st.asks()) return;
            st.off = true;
        }
        _ = self.cutWatched(id);
    }

    /// The monitor's connection to computer `id`'s helper, opened with `ping`: where what it
    /// says unasked comes. Null when it does not listen.
    fn connectTo(self: *HelperDriver, id: u64) ?sys.Fd {
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return null;
        const conn = socket.connectStarted(path) catch return null;
        const sent = !conn.pending and socket.peerIs(conn.fd, sys.geteuid()) and
            (socket.sendSome(conn.fd, hello) catch 0) == hello.len;
        if (sent) return conn.fd;
        sys.close(conn.fd);
        return null;
    }

    /// Tells the engine that it reaches the helper of `w`, on a new connection or after it was away:
    /// the answers it has not confirmed are sent to it now.
    fn sayListening(self: *HelperDriver, w: *const Watched) void {
        const sink = self.sink orelse return;
        sink.observe(.{ .helper_listening = .{ .computer = @fromBackingInt(w.computer), .helper_gen = w.generation } }) catch |err| switch (err) {
            error.Full => self.dropEvent(),
        };
    }

    fn readWatched(self: *HelperDriver, w: *Watched) void {
        const fd = w.fd orelse return;
        const buf = w.line_buf orelse blk: {
            const b = self.gpa.create([line_max]u8) catch return self.closeWatched(w);
            w.line_buf = b;
            break :blk b;
        };
        const got = socket.recvSome(fd, buf[w.len..]) catch return self.closeWatched(w);
        const n = got orelse return;
        if (n == 0) return self.closeWatched(w);
        w.len += n;
        while (std.mem.indexOfScalar(u8, buf[0..w.len], '\n')) |nl| {
            var used: control_json.Used = .{};
            defer used.wipe(&self.scratch);
            if (control_json.parseTracked(control.Reply, buf[0..nl], &self.scratch, &used)) |r| {
                switch (r) {
                    // The answer to `status_why`, when it was asked: what was asked before it is
                    // answered, and what is asked after it is a `ping` or a `taken`, which none
                    // refuses. An older helper is asked `status` from then on.
                    .err => |e| if (w.asked) {
                        w.asked = false;
                        switch (e.code) {
                            .bad_command => if (!w.says_no_why) {
                                w.says_no_why = true;
                                w.look = true;
                            },
                            .frame_too_long, .refused, .failed => {},
                        }
                    } else self.answered(w),
                    .ok, .preview_opened => self.answered(w),
                    // Not one of `unanswered`: no other question waits for it.
                    .status => |s| self.statusSeen(w, s.generation, s.phase, s.policy_epoch, s.fault),
                    .link_requested, .port_finished, .paused_by_fault, .held, .yes_spent, .hold_ended, .listeners => {},
                }
                self.deliverUnasked(w.computer, w, r);
                // An answer that could not be written ended the connection, and this line's buffer.
                if (w.fd == null) return;
            } else |err| switch (err) {
                error.Invalid => self.dropEvent(),
            }
            const rest = w.len - (nl + 1);
            std.mem.copyForwards(u8, buf[0..rest], buf[nl + 1 .. w.len]);
            w.len = rest;
        }
        if (w.len == buf.len) self.closeWatched(w);
    }

    /// One of the lines sent on the monitor's connection is answered. What the helper was asked last
    /// is answered: it is there.
    fn answered(self: *HelperDriver, w: *Watched) void {
        w.unanswered -|= 1;
        for (&w.finished) |*f| {
            if (f.left == 0) continue;
            f.left -= 1;
            if (f.left == 0) f.port = 0;
        }
        if (w.unanswered == 0 and w.silent) self.speaksAgain(w);
    }

    fn closeWatched(self: *HelperDriver, w: *Watched) void {
        if (w.fd) |fd| sys.close(fd);
        w.fd = null;
        if (w.line_buf) |b| self.gpa.destroy(b);
        w.line_buf = null;
        w.len = 0;
        w.next_life_ns = 0;
        w.unanswered = 0;
        w.asked = false;
        for (&w.finished) |*f| f.left = 0;
    }

    /// Lets go of the claim under way of a helper no longer watched.
    fn dropClaim(w: *Watched) void {
        if (w.claim) |fd| sys.close(fd);
        w.claim = null;
    }

    /// A watched helper's lock is free: its exit reaches the sink, and its place is let go.
    fn exited(self: *HelperDriver, w: *Watched) void {
        if (self.sink) |sink| sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(w.computer), .helper_gen = w.generation } }) catch |err| switch (err) {
            // An exit always has its place.
            error.Full => self.dropEvent(),
        };
        self.trust(w.computer);
        self.releaseWatched(w);
    }

    /// Collects child `pid`, which nothing holds any more: now if it ended, else by the monitor. The
    /// pid is the child's until then, and is given to no other process.
    fn collectLater(self: *HelperDriver, pid: c.pid_t) void {
        if (childEnded(pid)) return;
        {
            self.ending_mutex.lock();
            defer self.ending_mutex.unlock();
            for (&self.ending) |*slot| {
                if (slot.* != null) continue;
                slot.* = pid;
                break;
            }
            // With every place taken by children that never end, this one is left to the system,
            // which collects it when the engine ends.
        }
        self.wakeMonitor();
    }

    /// Collects the children that ended since they were let go. Returns whether any still runs.
    fn collectEnding(self: *HelperDriver) bool {
        self.ending_mutex.lock();
        defer self.ending_mutex.unlock();
        var any = false;
        for (&self.ending) |*slot| {
            const pid = slot.* orelse continue;
            if (childEnded(pid)) slot.* = null else any = true;
        }
        return any;
    }

    fn releaseWatched(self: *HelperDriver, w: *Watched) void {
        self.closeWatched(w);
        self.dropAdopted(w);
        dropClaim(w);
        if (w.lifeline) |fd| sys.close(fd);
        if (w.process) |*held| held.close();
        if (w.pid) |p| self.collectLater(p);
        wipePreview(w);
        w.* = .{};
    }
};

/// The computer that the operation behind `effect` holds in the engine, when its helper may hold it
/// paused once the operation ended.
fn heldBy(effect: *const core.Effect) ?core.ids.ComputerId {
    return switch (effect.*) {
        inline .start_computer, .stop_computer, .pause_computer, .resume_computer, .restore_checkpoint, .create_checkpoint, .import_files => |*e| e.computer,
        // A computer being made or dropped runs no helper, and none of these holds its computer.
        .setup_computer, .drop_computer, .fork_computer => null,
        .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service => null,
        .answer_ask, .attach_secret, .detach_secret, .delete_secret, .open_link, .open_port, .close_port => null,
    };
}

/// What an import sent and left behind, as the protocol tells it: field by field, every field of
/// the one named in the other.
fn importSummary(s: import.Summary) api.ImportSummary {
    var out: api.ImportSummary = undefined;
    inline for (@typeInfo(api.ImportSummary).@"struct".field_names) |name| @field(out, name) = @field(s, name);
    comptime std.debug.assert(@typeInfo(api.ImportSummary).@"struct".field_names.len == @typeInfo(import.Summary).@"struct".field_names.len);
    return out;
}

/// The file that names the restore whose swap is out: its effect and its save, until the lease
/// holds the effect.
pub const restore_mark_name = "restore.effect";

/// Writes a new `fork.token` in `dir`, durably. The computer's kernel is started with it, and a disk
/// that has not seen it makes a host key and a machine id of its own before it answers anything.
fn writeToken(dir: [:0]const u8) error{Failed}!void {
    var raw: [8]u8 = undefined;
    sys.randomBytes(&raw) catch return error.Failed;
    var token: [17]u8 = undefined;
    lease_mod.hex16(token[0..16], std.mem.readInt(u64, &raw, .little));
    token[16] = '\n';
    sys.writeFileAtomic(dir, recipes.builder.fork_token_file, &token) catch return error.Failed;
}

/// Lets go of the SSH host key pinned for the computer in `dir`, stopped, whose disk went back, when
/// it makes its keys itself at its first boot (`fork.token`): a disk from before that boot makes
/// others, and the pin would have every session and import refused. The helper pins the key the
/// computer has now at its next session, over its own way in, as it did the first time. The keys of
/// the base disk are on every disk of a computer that has them, and stay pinned.
fn forgetHostKey(dir: [:0]const u8) void {
    var buf: sys.PathBuf = undefined;
    const token = sys.pathZ(&buf, "{s}/{s}", .{ dir, recipes.builder.fork_token_file }) catch return;
    if (!exists(token)) return;
    const pins = sys.pathZ(&buf, "{s}/ssh/known_hosts", .{dir}) catch return;
    sys.unlink(pins) catch |err| switch (err) {
        // The sessions are refused until it is removed; the disk went back all the same.
        error.WriteFailed => {},
    };
}

pub const RestoreMark = struct { effect: u64, save: u64 };

/// Writes the mark of restore `effect`, with save `save`, durably, before its swap.
pub fn markRestore(dir: [:0]const u8, effect: u64, save: u64) error{ WriteFailed, NameTooLong }!void {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], effect, .little);
    std.mem.writeInt(u64, bytes[8..16], save, .little);
    return sys.writeFileAtomic(dir, restore_mark_name, &bytes);
}

/// The mark of a restore whose swap is out; null when there is none, or it does not read.
fn readRestoreMark(dir: [:0]const u8) ?RestoreMark {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, restore_mark_name }) catch return null;
    const fd = sys.open(path, .read) catch return null;
    defer sys.close(fd);
    var bytes: [17]u8 = undefined;
    const n = sys.preadFull(fd, &bytes, 0) catch return null;
    if (n != 16) return null;
    return .{ .effect = std.mem.readInt(u64, bytes[0..8], .little), .save = std.mem.readInt(u64, bytes[8..16], .little) };
}

/// Ends a helper launched for a start that is let go before it booted: its lifeline closed, the
/// child this driver spawned killed and reaped.
fn abandonLaunch(pid: ?c.pid_t, lifeline: ?sys.Fd) void {
    if (lifeline) |fd| sys.close(fd);
    const p = pid orelse return;
    spawn.killChild(p) catch |err| switch (err) {
        // Already reaped by the wait: nothing is left of it.
        error.KillFailed => return,
    };
    _ = spawn.wait(p) catch |err| switch (err) {
        error.WaitFailed => {},
    };
}

/// Whether child `pid` ended, without waiting: it is then collected. One the system knows no more as
/// a child was collected already.
fn childEnded(pid: c.pid_t) bool {
    const how = spawn.reap(pid) catch |err| switch (err) {
        error.WaitFailed => return true,
    };
    return how != null;
}

const failed: Outcome = .{ .failed = .failed };

/// The worse of two outcomes: a failure over giving up over done.
fn worse(a: Outcome, b: Outcome) Outcome {
    const rank = struct {
        fn of(o: Outcome) u8 {
            return switch (o) {
                .ok => 0,
                .gave_up => 1,
                .failed => 2,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
}

fn phaseBooted(p: control.Phase) bool {
    return switch (p) {
        .booted, .paused => true,
        .waiting, .holding, .exited => false,
    };
}

fn freeBytes(dir: [:0]const u8) ?u64 {
    const s = io.xfs_store.status(dir) catch |err| switch (err) {
        error.NotFound, error.Unavailable => return null,
    };
    return s.free_bytes;
}

fn storageFailure(err: anyerror) Outcome {
    return switch (err) {
        error.NoSpace => .{ .failed = .disk_too_small },
        else => failed,
    };
}

fn leaseMode(mode: api.NetworkMode) lease_mod.Mode {
    return switch (mode) {
        .open => .open,
        .limited => .limited,
        .closed => .closed,
    };
}

// ---------------------------------------------------------------------------------------------
// Reading the engine's state
// ---------------------------------------------------------------------------------------------

/// Whether `secret` is attached to `computer` in `st`, or being attached to it.
fn attachedOrAttaching(st: *const core.State, computer: core.ids.ComputerId, secret: core.ids.SecretId) bool {
    for (st.attachments.constSlice()) |*a| if (a.computer == computer and a.secret == secret) return true;
    for (st.operations.constSlice()) |*op| if (attachTo(op, computer)) |change| if (change.secret == secret) return true;
    return false;
}

/// Whether narrowing `epoch` of `computer`'s policy is under way: it is asked until it holds.
fn narrowingAsked(st: *const core.State, computer: core.ids.ComputerId, epoch: u64) bool {
    for (st.operations.constSlice()) |*op| {
        const p = op.work.policyInfo() orelse continue;
        if (p.narrowing and !p.is_secret and p.computer == computer and p.epoch == epoch) return true;
    }
    return false;
}

/// Whether `secret` is being detached from `computer`, or deleted there, which is asked until it holds.
fn leaving(st: *const core.State, computer: core.ids.ComputerId, secret: core.ids.SecretId) bool {
    for (st.operations.constSlice()) |*op| switch (op.work) {
        .detach_secret => |*w| if (w.change.computer == computer and w.change.secret == secret) return true,
        .delete_secret => |*w| if (w.secret == secret and std.mem.indexOfScalar(core.ids.ComputerId, w.holders.constSlice(), computer) != null) return true,
        .setup, .fork, .control, .restore, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => {},
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension => {},
        .grant_service, .revoke_service => {},
    };
    return false;
}

/// The attach to `computer` that `op` carries out, or null when it is none.
fn attachTo(op: *const core.Operation, computer: core.ids.ComputerId) ?*const api.Attach {
    return switch (op.work) {
        .attach_secret => |*w| if (w.change.computer == computer) &w.change else null,
        .setup, .fork, .control, .restore, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .import_files => null,
        .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .detach_secret, .delete_secret, .apply_extension => null,
        .grant_service, .revoke_service => null,
    };
}

fn computerRow(st: *const core.State, id: core.ids.ComputerId) ?*const api.ComputerRow {
    for (st.computers.constSlice()) |*row| if (row.id == id) return row;
    return null;
}

fn policyOf(st: *const core.State, id: core.ids.ComputerId) ?PolicyCopy {
    const row = computerRow(st, id) orelse return null;
    // Numbered as the newest policy the row holds whole: a widening under way is applied after.
    var p: PolicyCopy = .{ .epoch = st.rowPolicyEpoch(id), .mode = row.network_mode, .hosts = row.hosts, .read_hosts = row.read_hosts, .ask_unlisted = row.ask_unlisted, .services = row.services };
    for (st.rules.constSlice()) |*r| if (r.computer == id) p.rules.append(r.rule) catch |err| switch (err) {
        error.Full => p.overflow = true,
    };
    return p;
}

/// The listeners a helper's `listeners` push names, as the observation of `computer`'s helper of
/// generation `gen`: each `<port>` or `<port>/loopback`, separated by spaces, lowest first, the
/// lowest `limits.listeners_per_computer` kept. Null when any of it does not read, a port is 0
/// or named twice: a push that does not read says nothing.
pub fn listenersOf(computer: u64, gen: u32, text: []const u8) ?core.input.ListenersSeen {
    var seen: std.StaticBitSet(65536) = .empty;
    var loopback: std.StaticBitSet(65536) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        const number, const only_loopback = if (std.mem.indexOfScalar(u8, word, '/')) |slash| blk: {
            if (!std.mem.eql(u8, word[slash + 1 ..], "loopback")) return null;
            break :blk .{ word[0..slash], true };
        } else .{ word, false };
        if (number.len == 0 or number.len > 5) return null;
        for (number) |d| if (!std.ascii.isDigit(d)) return null;
        const port = std.fmt.parseInt(u16, number, 10) catch return null;
        if (port == 0 or seen.isSet(port)) return null;
        seen.set(port);
        if (only_loopback) loopback.set(port);
    }
    var out: core.input.ListenersSeen = .{ .computer = @fromBackingInt(computer), .helper_gen = gen, .listeners = .{} };
    var bits = seen.iterator(.{});
    while (bits.next()) |port| {
        if (out.listeners.isFull()) break;
        out.listeners.appendAssumeCapacity(.{ .port = @intCast(port), .loopback_only = loopback.isSet(port) });
    }
    return out;
}

test "a listeners push reads as the lowest ports, each once, or not at all" {
    const read = listenersOf(3, 2, "5173 3000/loopback  8080").?;
    try std.testing.expectEqual(@as(u32, 2), read.helper_gen);
    const want = [_]api.Listener{ .{ .port = 3000, .loopback_only = true }, .{ .port = 5173, .loopback_only = false }, .{ .port = 8080, .loopback_only = false } };
    const n = @min(want.len, core.limits.listeners_per_computer);
    try std.testing.expectEqualSlices(api.Listener, want[0..n], read.listeners.constSlice());
    try std.testing.expectEqual(@as(usize, 0), listenersOf(3, 2, "").?.listeners.len);
    for ([_][]const u8{ "3000 x", "0", "70000", "3000/lo", "3000 3000/loopback", "-1", "3000/loopback/loopback", "+80" }) |bad| {
        try std.testing.expect(listenersOf(3, 2, bad) == null);
    }
}

/// What a helper says of a held request, as an observation; null when it cannot be read.
fn holdObservation(computer: u64, gen: u32, r: control.Reply) ?driver_mod.Observation {
    const id: core.ids.ComputerId = @fromBackingInt(computer);
    switch (r) {
        .held => |h| {
            const key = control.keyOf(h.fingerprint) orelse return null;
            var body: ?[32]u8 = null;
            if (h.body_sha256.len > 0) body = control.keyOf(h.body_sha256) orelse return null;
            return .{ .held = .{
                .computer = id,
                .helper_gen = gen,
                .fingerprint = key,
                .service = h.service,
                .host = api.Host.init(h.host) catch return null,
                .port = h.port,
                .method = api.RuleMethod.init(h.method) catch return null,
                .path = shown(api.RulePath, h.path),
                .body_sha256 = body,
                .rule_version = h.rule_version,
                .copies = h.copies,
                .rule = api.RuleId.init(h.rule) catch return null,
                .tool = shown(api.ToolKind, h.tool),
            } };
        },
        .yes_spent => |y| return .{ .yes_spent = .{ .computer = id, .helper_gen = gen, .fingerprint = control.keyOf(y.fingerprint) orelse return null, .line = y.line } },
        .hold_ended => |e| return .{ .hold_ended = .{
            .computer = id,
            .helper_gen = gen,
            .fingerprint = control.keyOf(e.fingerprint) orelse return null,
            .how = std.meta.stringToEnum(core.input.HoldEnd, e.how) orelse return null,
        } },
        .ok, .err, .status, .link_requested, .port_finished, .paused_by_fault, .listeners, .preview_opened => return null,
    }
}

/// A held request's path, or the kind of the tool it is held for, as an ask line shows it: its
/// first bytes, each byte a line cannot show as it is written `?`.
fn shown(comptime T: type, text: []const u8) T {
    var out: T = .{};
    const n = @min(text.len, T.capacity);
    for (text[0..n], out.bytes[0..n]) |b, *o| o.* = if (b < 0x20 or b >= 0x7f or b == '"' or b == '\\') '?' else b;
    out.len = @intCast(n);
    return out;
}

/// A rule as the lease holds it: on a host, or, naming a service, on calls to it, with the field
/// of a body it matches.
fn leaseRule(r: *const api.Rule) error{BadPolicy}!lease_mod.Rule {
    const action: lease_mod.RuleAction = switch (r.action) {
        .allow => .allow,
        .hold => .hold,
        .deny => .deny,
    };
    const rule = (if (r.service == 0)
        lease_mod.Rule.init(action, r.id.slice(), r.host.slice(), r.method.slice(), r.path.slice(), r.reason.slice())
    else
        lease_mod.Rule.initService(action, r.id.slice(), r.service, r.method.slice(), r.path.slice(), r.reason.slice())) catch return error.BadPolicy;
    const ruled = switch (r.tool) {
        .none => rule,
        .any => rule.withTool(.any, ""),
        .equals => |*k| rule.withTool(.equals, k.slice()),
        .versioned_prefix => |*k| rule.withTool(.versioned_prefix, k.slice()),
    } catch return error.BadPolicy;
    const f = if (r.field) |*f| f else return ruled;
    var values: [api.field_values_max][]const u8 = undefined;
    for (f.values.constSlice(), 0..) |*v, i| values[i] = v.slice();
    const op: lease_mod.FieldOp = switch (f.op) {
        .equals => .equals,
        .prefix => .prefix,
        .suffix => .suffix,
    };
    return ruled.withField(op, f.key.slice(), values[0..f.values.len]) catch error.BadPolicy;
}

fn fillSecret(out: *SecretCopy, v: EngineView, st: *const core.State, id: core.ids.SecretId, env_var: api.EnvVar) void {
    out.* = .{ .id = @backingInt(id), .name = .{}, .env_var = env_var, .hosts = .{}, .value = undefined, .len = 0, .missing = true };
    std.crypto.secureZero(u8, &out.value);
    for (st.secrets.constSlice()) |*s| if (s.id == id) {
        out.name = s.name;
        out.hosts = s.hosts;
    };
    if (v.secretValue(id, &out.value)) |value| {
        out.len = value.len;
        out.missing = false;
    }
}

/// What a restore leaves its computer as: what it was before the restore began.
fn restartOf(st: *const core.State, op: core.ids.OperationId) Restart {
    for (st.operations.constSlice()) |*o| if (o.id == op) return switch (o.work) {
        .restore => |w| switch (w.before) {
            .running => .run,
            .paused => .pause,
            .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => .none,
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => .none,
        .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => .none,
    };
    return .none;
}

/// The checkpoint the restore `op` goes back to, or null when `op` is none.
fn targetOf(st: *const core.State, op: core.ids.OperationId) ?u64 {
    for (st.operations.constSlice()) |*o| if (o.id == op) return switch (o.work) {
        .restore => |w| @backingInt(w.checkpoint),
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => null,
        .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => null,
    };
    return null;
}

/// The link a sign-in's callback port is bound for.
fn linkOf(st: *const core.State, op: core.ids.OperationId) ?api.Url {
    for (st.operations.constSlice()) |*o| if (o.id == op) return switch (o.work) {
        .bind_callback => |*b| b.link.url,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => null,
        .create_checkpoint, .open_link, .open_port, .close_port, .apply_extension, .import_files, .grant_service, .revoke_service => null,
    };
    return null;
}

fn portComputer(st: *const core.State, op: core.ids.OperationId, port: core.ids.PortId) ?u64 {
    for (st.operations.constSlice()) |*o| {
        if (o.id != op) continue;
        switch (o.work) {
            .close_port => |w| return @backingInt(w.computer),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .detach_secret, .delete_secret => {},
            .create_checkpoint, .open_link, .bind_callback, .open_port, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
    }
    for (st.ports.constSlice()) |*p| if (p.id == port) return @backingInt(p.computer);
    return null;
}

// ---------------------------------------------------------------------------------------------
// Folders, leases and files
// ---------------------------------------------------------------------------------------------

const LeaseReadError = error{ NotFound, Damaged, VersionNewer };

fn readLease(dir: [:0]const u8) LeaseReadError!Lease {
    return lease_mod.read(dir) catch |err| switch (err) {
        error.NotFound => error.NotFound,
        error.VersionNewer => error.VersionNewer,
        else => error.Damaged,
    };
}

fn unleaseSecret(l: *Lease, secret: u64) void {
    var i: usize = 0;
    while (i < l.secret_count) {
        if (l.secrets[i] == secret) {
            l.secret_count -= 1;
            l.secrets[i] = l.secrets[l.secret_count];
            l.secrets[l.secret_count] = 0;
        } else i += 1;
    }
}

fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}

/// The key `ssh` signs in to a computer with, in `{computer}/ssh/` and beside the base disk.
const ssh_identity = unfinished.ssh_identity;
/// The base image's SSH host key, saved beside the base disk by `prep-base.sh`.
const base_host_key = "ssh_host_ed25519_key.pub";
/// The longest SSH key file read.
const ssh_file_max = 16 * 1024;

/// The file at `path`, or null when there is none.
fn readOptional(gpa: std.mem.Allocator, path: [:0]const u8) error{Failed}!?[]u8 {
    return sys.readFileAlloc(gpa, path, ssh_file_max) catch |err| switch (err) {
        error.NotFound => null,
        else => error.Failed,
    };
}

/// The awake deadline `ms` from now; null when the clock does not read.
/// Standard error is the engine's log. A line that cannot be written changes nothing of what it is about.
fn sayToLog(line: []const u8) void {
    sys.writeAll(c.STDERR_FILENO, line) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn deadlineIn(ms: u32) ?socket.Deadline {
    return socket.Deadline.afterMs(ms) catch null;
}

/// Whether the awake clock passed `deadline`; a clock that fails counts as passed, so no wait
/// is without end.
fn passed(deadline: ?socket.Deadline) bool {
    const d = deadline orelse return true;
    return d.expired();
}

/// Milliseconds left until `deadline`, or 0 when it passed or the clock failed.
fn deadlineLeftMs(deadline: ?socket.Deadline) u32 {
    const d = deadline orelse return 0;
    const ms = d.remainingMs() catch return 0;
    return if (ms <= 0) 0 else @intCast(ms);
}

/// Removes `path` and everything under it, `depth` levels down at most.
pub fn removeTree(gpa: std.mem.Allocator, path: [:0]const u8, depth: u8) error{Failed}!void {
    sys.removeTree(gpa, path, depth) catch return error.Failed;
}

/// A copy of `from` at `to`, which must not exist: a block-sharing clone where the volume makes
/// one (`clonefile` on a Mac, a reflink on Linux), else a copy of every byte, flushed. A full
/// volume is `NoSpace`.
fn cloneFile(from: [:0]const u8, to: [:0]const u8) error{ NoSpace, Failed }!void {
    sys.unlink(to) catch return error.Failed;
    sys.cloneOrCopy(&sys.real, from, to, 0o600) catch |err| return switch (err) {
        error.NoSpace => error.NoSpace,
        error.AlreadyExists, error.OutOfMemory, error.IoFailed => error.Failed,
    };
}

/// A program's arguments, each ended by a zero byte, for `posix_spawn`.
const Argv = struct {
    storage: [8 * 1024]u8 = undefined,
    used: usize = 0,
    ptrs: [argv_max + 1]?[*:0]const u8 = @splat(null),
    texts: [argv_max][]const u8 = undefined,
    n: usize = 0,

    const argv_max = 32;

    fn add(a: *Argv, text: []const u8) error{TooLong}!void {
        if (a.n == argv_max or a.used + text.len + 1 > a.storage.len) return error.TooLong;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.TooLong;
        @memcpy(a.storage[a.used..][0..text.len], text);
        a.storage[a.used + text.len] = 0;
        a.ptrs[a.n] = a.storage[a.used .. a.used + text.len :0].ptr;
        a.texts[a.n] = a.storage[a.used..][0..text.len];
        a.used += text.len + 1;
        a.n += 1;
    }

    fn addInt(a: *Argv, v: u64) error{TooLong}!void {
        var buf: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.TooLong;
        return a.add(text);
    }

    fn ptr(a: *const Argv, i: usize) [*:0]const u8 {
        return a.ptrs[i].?;
    }

    fn list(a: *const Argv) [*:null]const ?[*:0]const u8 {
        return a.ptrs[0..a.n :null].ptr;
    }

    fn slices(a: *const Argv) []const []const u8 {
        return a.texts[0..a.n];
    }
};

test {
    _ = @import("helper_test.zig");
    _ = @import("import/import.zig");
    _ = peer;
}

test "a wait on a helper sleeps an eighth of what it waited, a millisecond at least and poll_ms at most" {
    var looks: Looks = .{};
    var waited: u32 = 0;
    var n: usize = 0;
    while (waited < 10_000) : (n += 1) {
        const ms = looks.next(50);
        try std.testing.expect(ms >= 1 and ms <= 50 and (ms == 1 or ms <= waited / 8));
        if (waited > 500) try std.testing.expectEqual(@as(u32, 50), ms);
        waited += ms;
    }
    // Ten seconds take few more looks than the 200 there are in them every 50 ms.
    try std.testing.expect(n < 250);
    var short: Looks = .{};
    for (0..100) |_| try std.testing.expectEqual(@as(u32, 1), short.next(1));
}

test "a stop asked of a stale computer's helper starts again when another helper is watched" {
    const self = try HelperDriver.init(std.testing.allocator, .{ .data_dir = "/nonexistent", .helper_bin = "/nonexistent", .base_disk_path = "/nonexistent" });
    defer std.testing.allocator.destroy(self);
    self.markStale(.{ .computer = 7, .epoch = 3 });
    self.stale[0].stop_asked_ns = 1;
    // The same helper watched again keeps the time its stop was asked: it is the one asked.
    self.watch(7, 1, null, null);
    self.stale[0].stop_asked_ns = 1;
    self.watch(7, 1, null, null);
    try std.testing.expectEqual(@as(?u64, 1), self.stale[0].stop_asked_ns);
    // A later generation was never asked: it is asked to stop before it is killed.
    self.watch(7, 2, null, null);
    try std.testing.expectEqual(@as(?u64, null), self.stale[0].stop_asked_ns);
    try std.testing.expect(self.stale[0].used);
    // The earlier helper's process is not the later one's: a kill of this one never goes to it.
    self.watchedOf(7).?.pid = std.math.maxInt(c.pid_t);
    self.watch(7, 3, null, null);
    try std.testing.expectEqual(@as(?c.pid_t, null), self.watchedOf(7).?.pid);
    self.watched = @splat(.{});
}

test "a helper whose process ends a moment after its lock was free leaves no dead process behind" {
    const gpa = std.testing.allocator;
    const sink = try gpa.create(Sink);
    defer gpa.destroy(sink);
    sink.* = .{};
    const self = try HelperDriver.init(gpa, .{ .data_dir = "/nonexistent", .helper_bin = "/nonexistent", .base_disk_path = "/nonexistent", .poll_ms = 1 });
    defer self.deinit();
    self.driver().attach(sink);
    defer self.driver().attach(null);
    // A child that ends once this test closes its line, of a computer whose lock nobody holds.
    var line: [2]c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&line));
    for (line) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "read x" };
    const pid = try spawn.spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &spawn.clean_env, .keep = &.{.{ .from = line[0], .to = 0 }} });
    sys.close(line[0]);
    self.watch(7, 1, pid, null);
    // The monitor lets it go while it still runs.
    for (0..10_000) |_| {
        if (self.watching(7) == null) break;
        sys.sleepMs(1);
    } else return error.TestUnexpectedResult;
    sys.close(line[1]);
    try std.testing.expect(@import("helper_test.zig").collected(pid));
}

test "a held request reaches the engine with the rule that holds it and the tool, which an ask line shows" {
    const fp = "9bfaebbed408ea186fc6656729f68d95eaf49bfe30956200d4f83edce0323064";
    const o = holdObservation(1, 2, .{ .held = .{ .fingerprint = fp, .host = "api.anthropic.com", .method = "POST", .path = "/v1/messages", .body_sha256 = fp, .rule_version = 4, .rule = "hold-fetch", .tool = "web_fetch_\"x\x01" } }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hold-fetch", o.held.rule.slice());
    try std.testing.expectEqualStrings("web_fetch_?x?", o.held.tool.slice());
    // A rule id an engine never gives is no held request.
    try std.testing.expect(holdObservation(1, 2, .{ .held = .{ .fingerprint = fp, .host = "a.example", .rule_version = 4, .rule = &(@as([api.RuleId.capacity + 1]u8, @splat(0x72))) } }) == null);
}

test "forkStopped unlinks fork-<id>.raw when writing the destination fails and succeeds when destination exists" {
    const gpa = std.testing.allocator;
    var td = try io.testdir.make();
    defer td.remove();

    var src_buf: sys.PathBuf = undefined;
    const src = try sys.pathZ(&src_buf, "{s}/src", .{td.path()});
    try sys.mkdirPrivate(src);

    // Minimal valid ext4 stopped source folder with one committed checkpoint (id 1).
    const disk = try gpa.alloc(u8, 40 * storage.image.block_size);
    defer gpa.free(disk);
    try storage.image.format(disk, true);
    try sys.writeFileAtomic(src, storage.chain.disk_name, disk);
    {
        var posix = try storage.io.PosixStorageIo.init(src);
        defer posix.deinit();
        var store = try storage.Store.init(gpa, posix.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
    }

    const self = try HelperDriver.init(gpa, .{ .data_dir = td.path(), .helper_bin = "/nonexistent", .base_disk_path = "/nonexistent" });
    defer gpa.destroy(self);

    // 1. Missing destination directory causes writeToken(dst) to fail after storage.fork.make:
    //    fork-42.raw must be unlinked rather than leaked in src.
    var missing_dst_buf: sys.PathBuf = undefined;
    const missing_dst = try sys.pathZ(&missing_dst_buf, "{s}/no-such-dst", .{td.path()});
    try std.testing.expectEqual(failed, self.forkStopped(src, missing_dst, 1, 42));
    var leaked_buf: sys.PathBuf = undefined;
    var name_buf: [storage.io.name_max]u8 = undefined;
    const leaked = try sys.pathZ(&leaked_buf, "{s}/{s}", .{ src, storage.chain.fork_raw(&name_buf, 42) });
    try std.testing.expectError(error.NotFound, sys.stat(leaked));

    // 2. Contrast: valid destination directory succeeds, moves disk.raw into dst, and leaves no fork-43.raw in src.
    var ok_dst_buf: sys.PathBuf = undefined;
    const ok_dst = try sys.pathZ(&ok_dst_buf, "{s}/dst", .{td.path()});
    try sys.mkdirPrivate(ok_dst);
    try std.testing.expectEqual(Outcome.ok, self.forkStopped(src, ok_dst, 1, 43));
    var moved_buf: sys.PathBuf = undefined;
    const moved = try sys.pathZ(&moved_buf, "{s}/{s}", .{ ok_dst, storage.chain.disk_name });
    _ = try sys.stat(moved);
    const leftover = try sys.pathZ(&leaked_buf, "{s}/{s}", .{ src, storage.chain.fork_raw(&name_buf, 43) });
    try std.testing.expectError(error.NotFound, sys.stat(leftover));
}
