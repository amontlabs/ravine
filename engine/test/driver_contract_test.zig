//! Parametric contract tests over every API call, effect, enum, and `MockDriver` vs `HelperDriver`
//! parity (`fakes-share-contract-tests`, `feature-contracts-and-scenarios`).
//!
//! 1. Comptime exhaustiveness tables guarantee every `api.MutationCall`, `api.ReadCall`,
//!    `core.Effect`, `api.PortKind`, and `api.NetworkMode` variant is explicitly classified.
//! 2. Runtime parity runs the same effect suite against BOTH `MockDriver` and `HelperDriver`
//!    and fails on any unquarantined accept/refuse divergence. The helper behind `HelperDriver`
//!    is served by the real control socket server (`helper_runner.serve.Server`) and its
//!    sessions, which refuse every command out of its bounds (`control.Command.valid`), over a
//!    target that keeps a managed helper's state and answers as `managed.Runner` does. The
//!    probes of that socket (`helper_runner.contract_probe`) run against this target here and
//!    against a live `managed.Runner` in `src/helper/runner/runner_test.zig`; a planted fault
//!    shows a target that answers every command `ok` fails them.
//! 3. Audited divergences (from `research/2026-12-08-mvp-contract-audit/README.md`) are
//!    quarantined with self-expiring assertions: fixing a quarantined bug forces deletion of
//!    its waiver rather than silently leaving stale exemptions behind.
//! 4. A planted-fault self-check proves an unquarantined divergence fails the contract comparator.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const signin = @import("signin");
const helper_runner = @import("helper_runner");

const core = engine.core;
const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const c = std.c;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const control = helper_daemon.control;
const control_json = helper_daemon.control_json;
const serve = helper_runner.serve;
const contract_probe = helper_runner.contract_probe;
const testing = std.testing;

const Driver = drivers.Driver;
const Sink = drivers.Sink;
const EffectRow = drivers.EffectRow;
const MockDriver = drivers.MockDriver;
const HelperDriver = drivers.HelperDriver;
const Outcome = core.effects.DriverOutcome;
const EffectTag = std.meta.Tag(core.Effect);

// ---------------------------------------------------------------------------------------------
// Layer 3A: Comptime exhaustive classification over every API call and core effect
// ---------------------------------------------------------------------------------------------

const MutationExpectation = enum {
    /// Accepted end-to-end by engine core, MockDriver, and HelperDriver: `ports.open` among them,
    /// a forward or the preview (`ports-reached-from-your-mac`).
    supported,
};

fn classifyMutation(comptime group: []const u8, comptime action: []const u8) MutationExpectation {
    _ = group;
    _ = action;
    return .supported;
}

const ReadCapability = enum {
    /// Answered purely from engine state / recorder without driver hooks.
    engine_only,
    /// Depends on driver capability hooks (`ssh_info_fn` / `supports_diff` / `preview_key_fn`).
    driver_capability,
};

fn classifyRead(comptime group: []const u8, comptime action: []const u8) ReadCapability {
    if (std.mem.eql(u8, group, "computers") and std.mem.eql(u8, action, "ssh_info")) {
        return .driver_capability;
    }
    if (std.mem.eql(u8, group, "checkpoints") and std.mem.eql(u8, action, "diff")) {
        return .driver_capability;
    }
    if (std.mem.eql(u8, group, "ports") and std.mem.eql(u8, action, "preview_key")) {
        return .driver_capability;
    }
    // Every other read, the panels' among them, which fold the record the engine holds.
    return .engine_only;
}

test "comptime exhaustive matrix covers every MutationCall, ReadCall, Effect, PortKind, and NetworkMode" {
    comptime {
        // Every MutationCall group + action is enumerated and classified.
        var mutation_count: usize = 0;
        const m_info = @typeInfo(api.MutationCall).@"union";
        for (m_info.field_names, m_info.field_types) |group, Inner| {
            const inner = @typeInfo(Inner).@"union";
            for (inner.field_names) |action| {
                _ = classifyMutation(group, action);
                mutation_count += 1;
            }
        }
        if (mutation_count != 36) @compileError("expected 36 MutationCall variants; update contract matrix");

        // Every ReadCall group + action is enumerated and classified.
        var read_count: usize = 0;
        const r_info = @typeInfo(api.ReadCall).@"union";
        for (r_info.field_names, r_info.field_types) |group, Inner| {
            const inner = @typeInfo(Inner).@"union";
            for (inner.field_names) |action| {
                _ = classifyRead(group, action);
                read_count += 1;
            }
        }
        if (read_count != 27) @compileError("expected 27 ReadCall variants; update contract matrix");

        // Every core.Effect variant is explicitly handled with no wildcard fallback.
        const e_info = @typeInfo(core.Effect).@"union";
        if (e_info.field_names.len != 26) @compileError("expected 26 core.Effect variants; update contract matrix");

        // Every PortKind and NetworkMode variant is accounted for.
        if (@typeInfo(api.PortKind).@"enum".field_names.len != 3) @compileError("PortKind changed; update contract matrix");
        if (@typeInfo(api.NetworkMode).@"enum".field_names.len != 3) @compileError("NetworkMode changed; update contract matrix");
    }

    // Verify every EffectTag has a deterministic reachOf classification.
    var local_count: usize = 0;
    var helper_count: usize = 0;
    inline for (std.enums.values(EffectTag)) |tag| {
        switch (tag) {
            .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .apply_extension, .grant_service, .revoke_service, .attach_secret, .detach_secret, .delete_secret => local_count += 1,
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer, .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_port, .close_port, .answer_ask, .import_files => helper_count += 1,
        }
    }
    try testing.expectEqual(@as(usize, 12), local_count);
    try testing.expectEqual(@as(usize, 14), helper_count);
}

// ---------------------------------------------------------------------------------------------
// Layer 3B: Cross-seam contract check on secret placeholder prefix safety (Audited Bug B1)
// ---------------------------------------------------------------------------------------------

fn placeholdersOverlap(a: []const u8, b: []const u8) bool {
    return std.mem.indexOf(u8, a, b) != null or std.mem.indexOf(u8, b, a) != null;
}

fn checkPlaceholderRange(max_id: u64) error{PlaceholdersOverlap}!void {
    var i: u64 = 1;
    while (i <= max_id) : (i += 1) {
        const pi = api.placeholder(@fromBackingInt(i));
        var j: u64 = i + 1;
        while (j <= max_id) : (j += 1) {
            const pj = api.placeholder(@fromBackingInt(j));
            if (placeholdersOverlap(pi.slice(), pj.slice())) return error.PlaceholdersOverlap;
        }
    }
}

test "secret placeholder non-overlap contract (B1 fixed)" {
    // Fixed-width 16-hex placeholders ("ravine-secret-0000000000000001" .. "ravine-secret-0000000000000040")
    // guarantee no pair of secrets collides as substrings in `boundary/swap.zig`.
    try checkPlaceholderRange(64);
    try testing.expectEqualStrings("ravine-secret-0000000000000001", api.placeholder(@fromBackingInt(1)).slice());
    try testing.expectEqualStrings("ravine-secret-000000000000000a", api.placeholder(@fromBackingInt(10)).slice());
}

// ---------------------------------------------------------------------------------------------
// Layer 3C: Live MockDriver vs HelperDriver parity contract with self-expiring quarantine
// ---------------------------------------------------------------------------------------------

const ParityError = error{
    DriverContractDivergence,
    StaleQuarantineWaiver,
};

const OutcomeClass = enum { ok, failed, gave_up };

fn outcomeClass(o: Outcome) OutcomeClass {
    return switch (o) {
        .ok => .ok,
        .failed => .failed,
        .gave_up => .gave_up,
    };
}

/// Compares `MockDriver` and `HelperDriver` outcomes on the same effect.
/// When `quarantined` is false, any mismatch returns `error.DriverContractDivergence`.
/// When `quarantined` is true, matching outcomes return `error.StaleQuarantineWaiver` so
/// waivers can never silently linger after the underlying audit bug is fixed.
fn assertDriverParity(mock_out: Outcome, helper_out: Outcome, quarantined: bool) ParityError!void {
    const same = outcomeClass(mock_out) == outcomeClass(helper_out);
    if (!quarantined and !same) return error.DriverContractDivergence;
    if (quarantined and same) return error.StaleQuarantineWaiver;
}

const ImportParityError = ParityError || error{ImportSummaryMissing};

/// Compares two drivers' results of one import: their outcomes as `assertDriverParity` does,
/// and what each says it sent. A driver whose result carries a summary where the other's does
/// says what the Mac sent and left behind; one that drops it leaves the record without it.
fn assertImportParity(mock_res: core.effects.DriverResult, helper_res: core.effects.DriverResult) ImportParityError!void {
    try assertDriverParity(mock_res.outcome, helper_res.outcome, false);
    if ((mock_res.summary == null) != (helper_res.summary == null)) return error.ImportSummaryMissing;
}

const Tmp = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    fn make() !Tmp {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const env = sys.getenv("ATELIER_TMP");
        const base = if (env) |e| (if (e.len <= 48) e else "/tmp") else "/tmp";
        var t: Tmp = .{};
        const p = try sys.pathZ(&t.buf, "{s}/dct-{x}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.readInt(u64, &rnd, .little) });
        t.len = p.len;
        try sys.mkdirExclusive(p);
        return t;
    }

    fn path(t: *const Tmp) [:0]const u8 {
        return t.buf[0..t.len :0];
    }

    fn sub(t: *const Tmp, buf: *sys.PathBuf, name: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ t.path(), name });
    }

    fn remove(t: *const Tmp) void {
        drivers.helper.removeTree(testing.allocator, t.path(), 6) catch {};
    }
};

fn computerDir(buf: *sys.PathBuf, data: []const u8, id: u64) ![:0]const u8 {
    var name: [18]u8 = undefined;
    return sys.pathZ(buf, "{s}/computers/{s}", .{ data, lease_mod.folderName(&name, id) });
}

fn writeBaseDisk(tmp: *const Tmp, buf: *sys.PathBuf) ![:0]const u8 {
    const img = try testing.allocator.alloc(u8, 40 * storage.image.block_size);
    defer testing.allocator.free(img);
    try storage.image.format(img, true);
    const p = try tmp.sub(buf, "base.raw");
    try sys.writeFileAtomic(tmp.path(), "base.raw", img);
    return p;
}

const World = struct {
    state: *core.State,
    secret_val: []const u8 = "sk-contract-test-secret",

    fn make() !World {
        const st = try testing.allocator.create(core.State);
        st.init(@fromBackingInt(1));
        return .{ .state = st };
    }

    fn deinit(w: *World) void {
        testing.allocator.destroy(w.state);
    }

    fn view(w: *World) drivers.EngineView {
        return .{ .ctx = w, .state_fn = stateOf, .secret_value_fn = valueOf };
    }

    fn stateOf(ctx: *anyopaque) *const core.State {
        const w: *World = @ptrCast(@alignCast(ctx));
        return w.state;
    }

    fn valueOf(ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        const w: *World = @ptrCast(@alignCast(ctx));
        if (@backingInt(id) != 1) return null;
        @memcpy(out[0..w.secret_val.len], w.secret_val);
        return out[0..w.secret_val.len];
    }
};

const StubOpener = struct {
    fn runner(self: *StubOpener) signin.opener.Runner {
        return .{ .ctx = self, .run = run };
    }

    fn run(_: *anyopaque, _: []const u8, _: []const []const u8) signin.opener.RunError!void {}
};

/// The state a managed helper keeps between commands, and its answers to them, as
/// `managed.Runner.command` gives them (`fakes-share-contract-tests`, held to the same probes,
/// `helper_runner.contract_probe`): a policy older than the one applied is a widening refused or
/// a narrowing already in force; one at the epoch applied is applied only as far as both allow,
/// and answered ok only when that is the policy sent; a checkpoint's id is newer than the last, or
/// that of one made; a fork is of a checkpoint taken, onto a folder with no disk yet; a sign-in port is opened once,
/// on a link that parses, whatever the machine's phase, as the runner takes ports before it
/// looks at its state, and asked again for the same link it is open already; pause and resume of a computer already there change nothing; a restore
/// waits for the helper to be stopped; the lifeline is handed over once.
const HelperModel = struct {
    phase: control.Phase = .booted,
    /// The policy the helper applies: the lease's when the helper starts.
    applied: lease_mod.Policy = .{ .epoch = 1, .mode = .closed },
    secrets: [lease_mod.secrets_max]u64 = @splat(0),
    last_checkpoint: u64 = 0,
    taken: [64]u64 = @splat(0),
    taken_len: usize = 0,
    ports: [16]u64 = @splat(0),
    /// The link each was opened for, by its hash.
    links: [16]u64 = @splat(0),
    /// The ids of forwards and previews closed or refused: never bound again (`Tombstone`).
    closed: [16]u64 = @splat(0),
    /// The key of the preview in each slot of `ports`; null for one with none, and for a forward.
    keys: [16]?[64]u8 = @splat(null),
    keys_made: u8 = 0,
    /// Planted fault: a preview asked for again while it is open is given another key.
    new_key_each_time: bool = false,
    launches: usize = 0,

    /// The generation of this helper, as its `status` says.
    const generation: u64 = 1;

    fn bind(m: *HelperModel, id: u64, gen: u64, keyed: bool) control.Reply {
        const open = slotOf(&m.ports, id);
        const other_way = if (open) |at| (m.keys[at] != null) != keyed else false;
        if (gen != generation or slotOf(&m.closed, id) != null or other_way) {
            m.tombstone(id);
            return refused;
        }
        const at = open orelse slotOf(&m.ports, 0) orelse return refused;
        m.ports[at] = id;
        if (open == null) m.keys[at] = null;
        if (keyed and (open == null or m.new_key_each_time)) {
            m.keys_made += 1;
            m.keys[at] = std.fmt.bytesToHex(@as([32]u8, @splat(m.keys_made)), .lower);
        }
        return if (m.keys[at]) |*key| .{ .preview_opened = .{ .key = key } } else ok;
    }

    fn tombstone(m: *HelperModel, id: u64) void {
        if (slotOf(&m.closed, id) != null) return;
        const free = slotOf(&m.closed, 0) orelse return;
        m.closed[free] = id;
    }

    const ok: control.Reply = .ok;
    const bad: control.Reply = .{ .err = .{ .code = .bad_command } };
    const refused: control.Reply = .{ .err = .{ .code = .refused } };
    const failed: control.Reply = .{ .err = .{ .code = .failed } };

    fn decide(m: *HelperModel, computer_dir: []const u8, cmd: *const control.Command) control.Reply {
        // Taken before the machine's phase, as the runner takes them before its lock.
        switch (cmd.*) {
            .ping => return ok,
            .open_port => |o| {
                _ = signin.url.parse(o.link_url) catch return refused;
                const link = std.hash.Wyhash.hash(0, o.link_url);
                if (slotOf(&m.ports, o.port_id)) |i| return if (m.links[i] == link) ok else refused;
                if (o.port_id > std.math.maxInt(u32) or slotOf(&m.closed, o.port_id) != null) return refused;
                const free = slotOf(&m.ports, 0) orelse return refused;
                m.ports[free] = o.port_id;
                m.links[free] = link;
                return ok;
            },
            .close_port => |k| {
                if (slotOf(&m.ports, k.port_id)) |i| m.ports[i] = 0;
                m.tombstone(k.port_id);
                return ok;
            },
            // A forward or a preview binds the port the engine gave, for the helper of its
            // generation only, once per id; the same open again is the same answer, and an id
            // closed or refused before is refused (`GenFence`, `Tombstone`).
            .open_forward => |o| return m.bind(o.port_id, o.helper_gen, false),
            .open_preview => |o| return m.bind(o.port_id, o.helper_gen, false),
            .open_keyed_preview => |o| return m.bind(o.port_id, o.helper_gen, true),
            // As a helper's held-request table, which keeps its own lock: an answer to a request
            // it does not hold is kept for the same request sent again, and nothing held is told
            // again.
            .answer, .ask_again, .numbered, .taken => return ok,
            else => {},
        }
        switch (m.phase) {
            .exited => return switch (cmd.*) {
                .stop => ok,
                .status, .status_why => .{ .status = .{ .generation = 1, .phase = m.phase, .policy_epoch = m.applied.epoch } },
                else => refused,
            },
            .waiting, .holding, .booted, .paused => {},
        }
        return switch (cmd.*) {
            .ping, .open_port, .close_port, .answer, .ask_again, .numbered, .taken, .open_forward, .open_preview, .open_keyed_preview => unreachable,
            .register_launch => blk: {
                m.launches += 1;
                break :blk ok;
            },
            .status, .status_why => .{ .status = .{ .generation = 1, .phase = m.phase, .policy_epoch = m.applied.epoch } },
            .apply_policy => |a| blk: {
                const policy = a.policy() orelse break :blk bad;
                if (policy.epoch < m.applied.epoch) break :blk if (a.narrowing) ok else failed;
                if (policy.epoch == m.applied.epoch) {
                    if (lease_mod.samePayload(&m.applied, &policy)) break :blk ok;
                    m.applied = lease_mod.narrowest(&m.applied, &policy);
                    break :blk if (lease_mod.samePayload(&m.applied, &policy)) ok else failed;
                }
                m.applied = policy;
                break :blk ok;
            },
            .attach_secret => |a| blk: {
                if (slotOf(&m.secrets, a.id)) |_| break :blk ok;
                const free = slotOf(&m.secrets, 0) orelse break :blk refused;
                m.secrets[free] = a.id;
                break :blk ok;
            },
            .detach_secret => |d| m.drop(d.id),
            .wipe_secret => |w| m.drop(w.id),
            .pause => switch (m.phase) {
                .booted, .paused => blk: {
                    m.phase = .paused;
                    break :blk ok;
                },
                .waiting, .holding, .exited => refused,
            },
            .@"resume" => switch (m.phase) {
                .booted, .paused => blk: {
                    m.phase = .booted;
                    break :blk ok;
                },
                .waiting, .holding, .exited => refused,
            },
            .checkpoint => |k| blk: {
                if (slotOf(m.taken[0..m.taken_len], k.id) != null) break :blk ok;
                if (k.id <= m.last_checkpoint or m.taken_len == m.taken.len) break :blk failed;
                m.last_checkpoint = k.id;
                m.taken[m.taken_len] = k.id;
                m.taken_len += 1;
                break :blk ok;
            },
            .fork => |f| m.fork(computer_dir, f.target_id, f.dest_dir),
            .stop => blk: {
                m.phase = .exited;
                break :blk ok;
            },
            // Answered by the session with a descriptor or a refusal, never here.
            .connect, .lifeline => refused,
        };
    }

    fn slotOf(slots: []const u64, id: u64) ?usize {
        return std.mem.indexOfScalar(u64, slots, id);
    }

    /// A detach of a secret the helper does not hold changes nothing and is answered ok.
    fn drop(m: *HelperModel, id: u64) control.Reply {
        if (slotOf(&m.secrets, id)) |i| m.secrets[i] = 0;
        return ok;
    }

    /// Lays the computer's disk, as it is, in `dest_dir` with a token of the fork's own: enough
    /// for the driver, which reads only that the disk is there.
    fn fork(m: *HelperModel, computer_dir: []const u8, target: u64, dest_dir: []const u8) control.Reply {
        if (slotOf(m.taken[0..m.taken_len], target) == null) return refused;
        var db: sys.PathBuf = undefined;
        const dest = sys.pathZ(&db, "{s}", .{dest_dir}) catch return refused;
        var ddb: sys.PathBuf = undefined;
        const dest_disk = sys.pathZ(&ddb, "{s}/disk.raw", .{dest_dir}) catch return refused;
        if (sys.stat(dest_disk)) |_| return refused else |err| switch (err) {
            error.NotFound => {},
            else => return failed,
        }
        sys.mkdirPrivate(dest) catch {};
        var sb: sys.PathBuf = undefined;
        const src = sys.pathZ(&sb, "{s}/disk.raw", .{computer_dir}) catch return failed;
        const bytes = sys.readFileAlloc(testing.allocator, src, 64 * 1024 * 1024) catch return failed;
        defer testing.allocator.free(bytes);
        sys.writeFileAtomic(dest, "disk.raw", bytes) catch return failed;
        sys.writeFileAtomic(dest, "fork.token", "00000000000f0e01\n") catch return failed;
        return ok;
    }
};

/// An in-process helper for the contract: the computer's lock, and the real control socket
/// server and sessions (`helper_runner.serve`) over `HelperModel`. A session refuses a frame that
/// is no command, or a command out of its bounds, before the model sees it.
const ContractFakeHelper = struct {
    data: []const u8,
    id: u64,
    /// Answers every command `ok`, as the rubber stamp this fake replaced did: the planted fault.
    rubber_stamp: bool = false,
    held: ?lock_mod.Lock = null,
    server: serve.Server = undefined,
    serving: bool = false,
    mutex: sys.Mutex = .{},
    model: HelperModel = .{},
    dir_buf: sys.PathBuf = undefined,
    dir_len: usize = 0,
    line_read: ?sys.Fd = null,
    line_given: bool = false,

    fn start(f: *ContractFakeHelper) !void {
        const dir = try computerDir(&f.dir_buf, f.data, f.id);
        f.dir_len = dir.len;
        var lb: sys.PathBuf = undefined;
        const lp = try sys.pathZ(&lb, "{s}/{s}", .{ dir, lock_mod.file_name });
        var held = (try lock_mod.tryTake(lp)) orelse return error.LockBusy;
        errdefer held.release();
        if (lease_mod.read(dir)) |l| f.model.applied = l.policy else |_| {}
        var sb: [socket.path_len_max + 1]u8 = undefined;
        const sp = try control.socketPath(&sb, f.data, f.id);
        f.server = .{
            .gpa = testing.allocator,
            .listener = try control.Listener.open(sp),
            .target = .{ .ctx = f, .command_fn = command, .connect_fn = connect, .lifeline_fn = lifeline },
            .uid = sys.geteuid(),
        };
        f.server.start() catch |err| {
            f.server.listener.close();
            return err;
        };
        f.serving = true;
        f.held = held;
    }

    fn stop(f: *ContractFakeHelper) void {
        if (f.serving) f.server.stop();
        f.serving = false;
        if (f.held) |*h| h.release();
        f.held = null;
        if (f.line_read) |fd| sys.close(fd);
        f.line_read = null;
    }

    /// Ends every connection, the monitor's among them, and serves a new listener on the same
    /// socket, as a helper whose connections dropped serves the next ones.
    fn serveAgain(f: *ContractFakeHelper) !void {
        if (f.serving) f.server.stop();
        f.serving = false;
        var sb: [socket.path_len_max + 1]u8 = undefined;
        const sp = try control.socketPath(&sb, f.data, f.id);
        f.server = .{
            .gpa = testing.allocator,
            .listener = try control.Listener.open(sp),
            .target = .{ .ctx = f, .command_fn = command, .connect_fn = connect, .lifeline_fn = lifeline },
            .uid = sys.geteuid(),
        };
        f.server.start() catch |err| {
            f.server.listener.close();
            return err;
        };
        f.serving = true;
    }

    fn socketPath(f: *const ContractFakeHelper, buf: *[socket.path_len_max + 1]u8) ![:0]const u8 {
        return control.socketPath(buf, f.data, f.id);
    }

    fn command(ctx: *anyopaque, _: *serve.Conn, cmd: *const control.Command) control.Reply {
        const f: *ContractFakeHelper = @ptrCast(@alignCast(ctx));
        if (f.rubber_stamp) return switch (cmd.*) {
            .status => .{ .status = .{ .generation = 1, .phase = .booted, .policy_epoch = 1 } },
            else => .ok,
        };
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.model.decide(f.dir_buf[0..f.dir_len], cmd);
    }

    /// No guest runs behind this helper: no port of it can be reached.
    fn connect(_: *anyopaque, _: u16) ?serve.Fd {
        return null;
    }

    /// The write end of a lifeline, handed over once, as a managed helper hands over gvproxy's.
    fn lifeline(ctx: *anyopaque) ?serve.Fd {
        const f: *ContractFakeHelper = @ptrCast(@alignCast(ctx));
        f.mutex.lock();
        defer f.mutex.unlock();
        if (f.line_given) return null;
        var pipe: [2]c.fd_t = undefined;
        if (c.pipe(&pipe) != 0) return null;
        f.line_read = pipe[0];
        f.line_given = true;
        return pipe[1];
    }
};

fn denyRule(id: []const u8, host: []const u8) !api.Rule {
    return .{
        .id = try api.RuleId.init(id),
        .action = .deny,
        .host = try api.Host.init(host),
        .method = .{},
        .path = .{},
        .reason = try api.RuleReason.init("no ads"),
    };
}

fn importSpec() !api.ImportSpec {
    return importSpecOf("/Users/me/app");
}

fn importSpecOf(source: []const u8) !api.ImportSpec {
    return .{
        .source = try api.Path.init(source),
        .dest = try api.GuestPath.init("app"),
        .include_ignored = false,
        .include_env = false,
        .https_remotes = false,
    };
}

/// The result a driver gives `effect`, whole: its outcome and what an import says it sent.
fn runDriverResult(d: Driver, sink: *Sink, id_counter: *u64, effect: core.Effect) !core.effects.DriverResult {
    id_counter.* += 1;
    const row: EffectRow = .{
        .id = @fromBackingInt(id_counter.*),
        .op = @fromBackingInt(id_counter.*),
        .effect = effect,
    };
    d.issue(&row, sink);
    var waited: u32 = 0;
    while (waited < 15_000) : (waited += 5) {
        while (sink.take()) |p| switch (p) {
            .driver => |res| if (res.effect == row.id) return res,
            .observation, .said => {},
        };
        sys.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

test "MockDriver answers an import with what it sent, and every failure an import can end with" {
    const sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(sink);
    sink.* = .{};
    var mock: MockDriver = .{};
    const d = mock.driver();
    d.attach(sink);
    defer d.attach(null);
    var id: u64 = 0;
    const effect: core.Effect = .{ .import_files = .{ .computer = @fromBackingInt(1), .spec = try importSpec() } };
    // Done, with the summary the walk counted.
    const done = try runDriverResult(d, sink, &id, effect);
    try testing.expectEqual(Outcome.ok, done.outcome);
    try testing.expectEqualDeep(@as(?api.ImportSummary, MockDriver.import_summary), done.summary);
    // Every failure of an import, as a test asks for it: a walk that could not start sends
    // nothing; one that ran says what it sent.
    for (MockDriver.import_failures) |failure| {
        mock.import_answer = .{ .failed = failure };
        const r = try runDriverResult(d, sink, &id, effect);
        try testing.expectEqual(Outcome{ .failed = failure }, r.outcome);
        const walked = switch (failure) {
            .source_unreadable, .import_too_large, .nothing_to_import => false,
            else => true,
        };
        try testing.expectEqual(walked, r.summary != null);
    }
    // Given up: the copy may be in place, and the walk's summary comes with it.
    mock.import_answer = .gave_up;
    const unknown = try runDriverResult(d, sink, &id, effect);
    try testing.expectEqual(Outcome.gave_up, unknown.outcome);
    try testing.expect(unknown.summary != null);
    // No other effect carries a summary.
    mock.import_answer = null;
    const start = try runDriverResult(d, sink, &id, .{ .start_computer = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .policy_epoch = 0 } });
    try testing.expectEqual(Outcome.ok, start.outcome);
    try testing.expect(start.summary == null);
    // With faults from a seed, an import ends with each of its failures and with a give-up.
    var faulty: MockDriver = .{ .faults = .init(7, 100) };
    const fd = faulty.driver();
    fd.attach(sink);
    defer fd.attach(null);
    var seen: std.EnumSet(core.effects.DriverFailure) = .empty;
    var gave_up = false;
    for (0..400) |_| {
        switch ((try runDriverResult(fd, sink, &id, effect)).outcome) {
            .ok => {},
            .failed => |f| seen.insert(f),
            .gave_up => gave_up = true,
        }
    }
    for (MockDriver.import_failures) |failure| try testing.expect(seen.contains(failure));
    try testing.expect(gave_up);
}

fn runDriverOutcome(d: Driver, sink: *Sink, id_counter: *u64, effect: core.Effect) !Outcome {
    id_counter.* += 1;
    const row: EffectRow = .{
        .id = @fromBackingInt(id_counter.*),
        .op = @fromBackingInt(id_counter.*),
        .effect = effect,
    };
    d.issue(&row, sink);
    var waited: u32 = 0;
    while (waited < 15_000) : (waited += 5) {
        while (sink.take()) |p| switch (p) {
            .driver => |res| if (res.effect == row.id) return res.outcome,
            .observation, .said => {},
        };
        sys.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

test "MockDriver vs HelperDriver live effect parity contract and self-expiring audit quarantine" {
    var tmp = try Tmp.make();
    defer tmp.remove();
    var base_buf: sys.PathBuf = undefined;
    const base = try writeBaseDisk(&tmp, &base_buf);

    var world = try World.make();
    defer world.deinit();
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.openai.com"));
    try world.state.secrets.append(.{
        .id = @fromBackingInt(1),
        .name = try api.SecretName.init("openai"),
        .hosts = hosts,
    });
    try world.state.computers.append(.{
        .id = @fromBackingInt(1),
        .name = try api.ComputerName.init("work"),
        .state = .setting_up,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
        .read_hosts = .{},
        .helper_gen = 1,
        .policy_epoch = 1,
        .acked_epoch = 1,
    });

    const mock_sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(mock_sink);
    mock_sink.* = .{};
    const helper_sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(helper_sink);
    helper_sink.* = .{};

    var mock: MockDriver = .{ .faults = .init(1, 0) };
    const mock_drv = mock.driver();
    mock_drv.attach(mock_sink);
    defer mock_drv.attach(null);

    // An import's scripts run on this Mac, in a guest home of the test's, with the real tar:
    // no ssh in a unit test.
    var guest_buf: sys.PathBuf = undefined;
    const guest_home = try tmp.sub(&guest_buf, "guest");
    try sys.mkdirPrivate(guest_home);

    var opener: StubOpener = .{};
    const hdrv = try HelperDriver.init(testing.allocator, .{
        .data_dir = tmp.path(),
        .helper_bin = "/usr/bin/false",
        .base_disk_path = base,
        .opener_runner = opener.runner(),
        .start_timeout_ms = 2_000,
        .cmd_timeout_ms = 2_000,
        .poll_ms = 5,
        .workers = 2,
        .import_guest = .{ .local = .{ .home = guest_home } },
        .import_excludes_home = .none,
    });
    defer {
        hdrv.driver().setView(null);
        hdrv.driver().attach(null);
        hdrv.deinit();
    }
    const helper_drv = hdrv.driver();
    helper_drv.attach(helper_sink);
    helper_drv.setView(world.view());

    // Capability contract: HelperDriver advertises SSH + diff; MockDriver does not (known test-driver difference).
    try testing.expect(mock_drv.ssh_info_fn == null and helper_drv.ssh_info_fn != null);
    try testing.expect(!mock_drv.supports_diff and helper_drv.supports_diff);

    var mock_id: u64 = 100;
    var helper_id: u64 = 1000;

    // 1. Setup computer on both drivers.
    const setup_eff: core.Effect = .{ .setup_computer = .{
        .computer = @fromBackingInt(1),
        .name = try api.ComputerName.init("work"),
        .network_mode = .limited,
    } };
    try assertDriverParity(
        try runDriverOutcome(mock_drv, mock_sink, &mock_id, setup_eff),
        try runDriverOutcome(helper_drv, helper_sink, &helper_id, setup_eff),
        false,
    );

    // Move computer to running with an in-process fake helper serving control.sock.
    world.state.computers.items[0].state = .running;
    var fake: ContractFakeHelper = .{ .data = tmp.path(), .id = 1 };
    try fake.start();
    defer fake.stop();
    // The engine finds the helper running, as after it started again, and has the monitor watch it.
    helper_drv.setView(world.view());

    // 2. Shared effects that MUST agree between MockDriver and HelperDriver.
    const Case = struct {
        effect: core.Effect,
        quarantined_divergence: bool = false,
    };
    const cases = [_]Case{
        .{ .effect = .{ .update_network_mode = .{ .change = .{ .computer = @fromBackingInt(1), .mode = .open }, .epoch = 2 } } },
        .{ .effect = .{ .allow_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("github.com") }, .epoch = 3 } } },
        .{ .effect = .{ .revoke_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("github.com") }, .epoch = 4, .narrowing = true } } },
        .{ .effect = .{ .read_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("github.com") }, .epoch = 5 } } },
        .{ .effect = .{ .unread_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("github.com") }, .epoch = 6, .narrowing = true } } },
        .{ .effect = .{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(1), .computer = @fromBackingInt(1), .env_var = try api.EnvVar.init("OPENAI_API_KEY") }, .epoch = 7 } } },
        .{ .effect = .{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(1), .computer = @fromBackingInt(1) }, .epoch = 8, .narrowing = true } } },
        .{ .effect = .{ .pause_computer = .{ .computer = @fromBackingInt(1) } } },
        .{ .effect = .{ .resume_computer = .{ .computer = @fromBackingInt(1) } } },
        .{ .effect = .{ .create_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(1), .label = null, .trigger = .asked } } },
        .{ .effect = .{ .open_link = .{ .link = @fromBackingInt(1), .computer = @fromBackingInt(1), .url = try api.Url.init("https://example.com/auth") } } },
        .{ .effect = .{ .close_port = .{ .port = @fromBackingInt(1) } } },
        // A forward and the preview, of the helper's own generation, open on both drivers.
        .{ .effect = .{ .open_port = .{ .port = @fromBackingInt(2), .computer = @fromBackingInt(1), .guest_port = 3000, .host_port = 49152, .kind = .forward, .helper_gen = 1 } } },
        .{ .effect = .{ .open_port = .{ .port = @fromBackingInt(3), .computer = @fromBackingInt(1), .guest_port = 0, .host_port = 49153, .kind = .preview, .helper_gen = 1 } } },
    };

    for (cases) |tc| {
        const m_out = try runDriverOutcome(mock_drv, mock_sink, &mock_id, tc.effect);
        const h_out = try runDriverOutcome(helper_drv, helper_sink, &helper_id, tc.effect);
        try assertDriverParity(m_out, h_out, tc.quarantined_divergence);
    }
    // The preview just opened is behind a key both drivers have, as its helper made it.
    for ([_]Driver{ mock_drv, helper_drv }) |drv| {
        const key_fn = drv.preview_key_fn orelse return error.DriverContractDivergence;
        switch (key_fn(drv.ctx, @fromBackingInt(1), @fromBackingInt(3))) {
            .key => |*key| try testing.expect(control.keyOf(key.slice()) != null),
            .none, .forgotten => return error.DriverContractDivergence,
        }
    }

    // 3. Reading a host: both drivers apply it, and the helper's lease carries the read hosts
    // beside the allowed ones, in the whole policy each change writes.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, tmp.path(), 1);
        const host = try api.Host.init("api.anthropic.com");
        const read_eff: core.Effect = .{ .read_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = host }, .epoch = 9 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, read_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, read_eff),
            false,
        );
        const read_lease = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 9), read_lease.policy.epoch);
        try testing.expect(read_lease.policy.read_hosts.contains("api.anthropic.com"));
        const unread_eff: core.Effect = .{ .unread_host = .{ .change = .{ .computer = @fromBackingInt(1), .host = host }, .epoch = 10, .narrowing = true } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, unread_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, unread_eff),
            false,
        );
        const unread_lease = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 10), unread_lease.policy.epoch);
        try testing.expect(!unread_lease.policy.read_hosts.contains("api.anthropic.com"));
    }

    // 4. Rules and asking on unlisted hosts: both drivers apply them, the helper's lease carries
    // each in the whole policy, and an answer reaches the helper with the version it was given
    // at. The engine's state here holds neither, so each lease is read after its own change.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, tmp.path(), 1);
        const add_eff: core.Effect = .{ .change_rules = .{ .change = .{ .computer = @fromBackingInt(1), .edit = .{ .add = try denyRule("no-ads", "ads.example") } }, .epoch = 11, .narrowing = true } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, add_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, add_eff),
            false,
        );
        const rule_lease = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 11), rule_lease.policy.epoch);
        try testing.expectEqual(@as(usize, 1), rule_lease.policy.rules.slice().len);
        try testing.expectEqualStrings("ads.example", rule_lease.policy.rules.slice()[0].host());
        const ask_eff: core.Effect = .{ .change_rules = .{ .change = .{ .computer = @fromBackingInt(1), .edit = .{ .ask_unlisted = true } }, .epoch = 12 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, ask_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, ask_eff),
            false,
        );
        const ask_lease = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 12), ask_lease.policy.epoch);
        try testing.expect(ask_lease.policy.ask_unlisted);
        const answer_eff: core.Effect = .{ .answer_ask = .{ .computer = @fromBackingInt(1), .fingerprint = @splat(7), .line = 1, .action = .allow_once, .version = 12 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, answer_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, answer_eff),
            false,
        );
        // A tool rule: the helper's lease carries the tools it matches and the kind it names.
        var tool_rule = try denyRule("hold-fetch", "api.anthropic.com");
        tool_rule.action = .hold;
        tool_rule.tool = .{ .versioned_prefix = try api.ToolKind.init("web_fetch_") };
        const tool_eff: core.Effect = .{ .change_rules = .{ .change = .{ .computer = @fromBackingInt(1), .edit = .{ .add = tool_rule } }, .epoch = 13, .narrowing = true } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, tool_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, tool_eff),
            false,
        );
        const tool_lease = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 13), tool_lease.policy.epoch);
        const leased = tool_lease.policy.rules.slice()[tool_lease.policy.rules.slice().len - 1];
        try testing.expectEqual(lease_mod.ToolMatch.versioned_prefix, leased.tool);
        try testing.expectEqualStrings("web_fetch_", leased.toolKind());
        try testing.expectEqualStrings("", leased.method());
    }

    // 5. An extension's change: an install adds what was staged for it to the policy the helper's
    // lease holds, and a disable takes the extension's rules out of it; both drivers apply them.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, tmp.path(), 1);
        const id = try api.ExtensionId.init("acme");
        var hold = try denyRule("hold-acme-tools", "api.acme.dev");
        hold.action = .hold;
        hold.tool = .any;
        hold.extension = id;
        world.state.extension_staging.appendAssumeCapacity(.{ .computer = @fromBackingInt(1), .id = id, .digest = @splat(4), .total = 2, .items = .{} });
        defer world.state.extension_staging.len = 0;
        world.state.extension_staging.items[0].items.appendAssumeCapacity(.{ .host = try api.Host.init("api.acme.dev") });
        world.state.extension_staging.items[0].items.appendAssumeCapacity(.{ .rule = hold });
        const install_eff: core.Effect = .{ .apply_extension = .{ .change = .{ .computer = @fromBackingInt(1), .id = id, .digest = @splat(4), .action = .install }, .epoch = 14 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, install_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, install_eff),
            false,
        );
        const installed = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 14), installed.policy.epoch);
        try testing.expect(installed.policy.hosts.contains("api.acme.dev"));
        try testing.expectEqual(@as(usize, 1), installed.policy.rules.slice().len);
        try testing.expectEqualStrings("api.acme.dev", installed.policy.rules.slice()[0].host());
        const disable_eff: core.Effect = .{ .apply_extension = .{ .change = .{ .computer = @fromBackingInt(1), .id = id, .digest = @splat(4), .action = .disable }, .epoch = 15, .narrowing = true } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, disable_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, disable_eff),
            false,
        );
        const disabled = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 15), disabled.policy.epoch);
        try testing.expectEqual(@as(usize, 0), disabled.policy.rules.slice().len);
    }

    // 6. An import: both drivers copy, and each result says what the Mac sent. The HelperDriver
    // runs the real walk, archive, journal and guest scripts, on an import thread.
    {
        var src_buf: sys.PathBuf = undefined;
        const src = try tmp.sub(&src_buf, "src");
        try sys.mkdirPrivate(src);
        try sys.writeFileAtomic(src, "main.zig", "pub fn main() void {}\n");
        try sys.writeFileAtomic(src, ".env", "TOKEN=never-sent\n");
        const import_eff: core.Effect = .{ .import_files = .{ .computer = @fromBackingInt(1), .spec = try importSpecOf(src) } };
        const m_res = try runDriverResult(mock_drv, mock_sink, &mock_id, import_eff);
        const h_res = try runDriverResult(helper_drv, helper_sink, &helper_id, import_eff);
        try assertImportParity(m_res, h_res);
        // The summary is the walk's: one file sent, the env file left on the Mac.
        const sent = h_res.summary.?;
        try testing.expectEqual(@as(u32, 1), sent.files);
        try testing.expectEqual(@as(u32, 1), sent.skipped_env);
        try testing.expectEqual(@as(u8, 1), sent.attempts);
        var landed_buf: sys.PathBuf = undefined;
        const landed = try sys.pathZ(&landed_buf, "{s}/app/main.zig", .{guest_home});
        const text = try sys.readFileAlloc(testing.allocator, landed, 1024);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("pub fn main() void {}\n", text);
        var env_buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&env_buf, "{s}/app/.env", .{guest_home})));
        // The journal is in the computer's folder.
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, tmp.path(), 1);
        var journal_buf: sys.PathBuf = undefined;
        _ = try sys.stat(try sys.pathZ(&journal_buf, "{s}/imports", .{dir}));

        // Planted fault: a second import onto the same destination. The MockDriver copies; the
        // HelperDriver keeps what is there and fails, and the comparator catches the divergence.
        const again_m = try runDriverResult(mock_drv, mock_sink, &mock_id, import_eff);
        const again_h = try runDriverResult(helper_drv, helper_sink, &helper_id, import_eff);
        try testing.expectEqual(Outcome{ .failed = .destination_exists }, again_h.outcome);
        try testing.expectError(error.DriverContractDivergence, assertImportParity(again_m, again_h));
    }

    // 6. A service of your Mac: a grant reaches the helper's lease with its id, a service rule
    // with the field it matches, and a revoke takes the grant out; both drivers apply them.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try computerDir(&dir_buf, tmp.path(), 1);
        const grant_eff: core.Effect = .{ .grant_service = .{ .change = .{ .computer = @fromBackingInt(1), .port = 11434, .name = try api.ServiceName.init("ollama") }, .epoch = 16 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, grant_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, grant_eff),
            false,
        );
        const granted = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 16), granted.policy.epoch);
        try testing.expectEqual(@as(u64, 16), granted.policy.services.byPort(11434).?.grant);
        var values: api.List(api.FieldValue, api.field_values_max) = .{};
        try values.append(try api.FieldValue.init("llama3:"));
        const chat: api.Rule = .{
            .id = try api.RuleId.init("chat"),
            .action = .allow,
            .host = .{},
            .method = try api.RuleMethod.init("POST"),
            .path = try api.RulePath.init("/api/chat"),
            .reason = .{},
            .service = 11434,
            .field = .{ .key = try api.FieldKey.init("model"), .op = .prefix, .values = values },
        };
        const rule_eff: core.Effect = .{ .change_rules = .{ .change = .{ .computer = @fromBackingInt(1), .edit = .{ .add = chat } }, .epoch = 17 } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, rule_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, rule_eff),
            false,
        );
        const ruled = try lease_mod.read(dir);
        const leased = ruled.policy.rules.slice()[ruled.policy.rules.slice().len - 1];
        try testing.expectEqual(@as(u16, 11434), leased.service);
        try testing.expectEqualStrings("", leased.host());
        try testing.expectEqualStrings("model", leased.fieldKey());
        try testing.expectEqualStrings("llama3:", leased.fieldValue(0));
        // The engine's row holds the grant once it is applied; the revoke takes it out.
        try world.state.computers.items[0].services.append(.{ .port = 11434, .name = try api.ServiceName.init("ollama"), .grant = 16 });
        defer world.state.computers.items[0].services.len = 0;
        const revoke_eff: core.Effect = .{ .revoke_service = .{ .change = .{ .computer = @fromBackingInt(1), .port = 11434 }, .epoch = 18, .narrowing = true } };
        try assertDriverParity(
            try runDriverOutcome(mock_drv, mock_sink, &mock_id, revoke_eff),
            try runDriverOutcome(helper_drv, helper_sink, &helper_id, revoke_eff),
            false,
        );
        const revoked = try lease_mod.read(dir);
        try testing.expectEqual(@as(u64, 18), revoked.policy.epoch);
        try testing.expect(revoked.policy.services.byPort(11434) == null);
        // The revoke narrows what the grant's lease let through: the helper cuts what it
        // admitted before it confirms (`RevokeAckedOnlyAfterCut`).
        try testing.expect(granted.policy.widerThan(&revoked.policy));
    }

    // B13 fixed: link-driven `open_port(.oneshot_callback)` (via a `bind_callback` operation in
    // engine state) succeeds on BOTH MockDriver and HelperDriver.
    // `runDriverOutcome` increments `helper_id` before constructing the EffectRow, so the next op/effect id is `helper_id + 1`.
    const cb_op = @as(core.ids.OperationId, @fromBackingInt(helper_id + 1));
    const cb_port: core.effects.OpenPort = .{
        .port = @fromBackingInt(1),
        .computer = @fromBackingInt(1),
        .guest_port = 8080,
        .host_port = 8080,
        .kind = .oneshot_callback,
        .helper_gen = 1,
    };
    const cb_url = try api.Url.init("https://auth.example.com/oauth?redirect_uri=http://127.0.0.1:8080/cb");
    try world.state.operations.append(.{
        .id = cb_op,
        .effect = @fromBackingInt(helper_id + 1),
        .work = .{ .bind_callback = .{
            .link = .{ .link = @fromBackingInt(1), .computer = @fromBackingInt(1), .url = cb_url },
            .port = cb_port,
            .requested_awake_ns = 0,
            .port_finished = false,
            .helper_gen = 1,
        } },
    });
    defer world.state.operations.len -= 1;
    const m_cb = try runDriverOutcome(mock_drv, mock_sink, &mock_id, .{ .open_port = cb_port });
    const h_cb = try runDriverOutcome(helper_drv, helper_sink, &helper_id, .{ .open_port = cb_port });
    try assertDriverParity(m_cb, h_cb, false);
}

test "planted fault: a revoke whose lease kept the grant, or granted it again under the revoked id, is caught as wider than asked" {
    var granted: lease_mod.Policy = .{ .epoch = 2, .mode = .closed };
    try granted.services.add(try lease_mod.Service.init(11434, 2, "ollama"));
    var revoked: lease_mod.Policy = .{ .epoch = 3, .mode = .closed };
    try testing.expect(granted.widerThan(&revoked));
    // Planted: the revoke's lease kept the grant. The policy it holds is the granted one, and is
    // no narrowing of it: a helper handed it would cut nothing.
    var kept = revoked;
    try kept.services.add(try lease_mod.Service.init(11434, 2, "ollama"));
    try testing.expect(!granted.widerThan(&kept));
    try testing.expect(kept.widerThan(&revoked));
    // A grant again of the port is a grant of its own: the policy before it is wider all the same.
    var again: lease_mod.Policy = .{ .epoch = 4, .mode = .closed };
    try again.services.add(try lease_mod.Service.init(11434, 4, "ollama"));
    try testing.expect(granted.widerThan(&again));
}

test "planted fault: driver parity comparator catches unquarantined divergence and stale waivers" {
    // Unquarantined Mock=.ok vs Helper=.failed must fail.
    try testing.expectError(
        error.DriverContractDivergence,
        assertDriverParity(.ok, .{ .failed = .failed }, false),
    );
    // Quarantined waiver that no longer diverges (both .ok) must fail so waivers never linger.
    try testing.expectError(
        error.StaleQuarantineWaiver,
        assertDriverParity(.ok, .ok, true),
    );
    // An import done on both, where one driver drops what it sent, must fail.
    const effect: core.ids.EffectId = @fromBackingInt(1);
    const op: core.ids.OperationId = @fromBackingInt(1);
    try testing.expectError(
        error.ImportSummaryMissing,
        assertImportParity(
            .{ .effect = effect, .op = op, .outcome = .ok, .summary = MockDriver.import_summary },
            .{ .effect = effect, .op = op, .outcome = .ok, .summary = null },
        ),
    );
    try assertImportParity(
        .{ .effect = effect, .op = op, .outcome = .ok, .summary = MockDriver.import_summary },
        .{ .effect = effect, .op = op, .outcome = .ok, .summary = .{ .files = 1, .dirs = 0, .links = 0, .bytes = 1, .skipped_ignored = 0, .skipped_env = 0, .skipped_links_outside = 0, .skipped_special = 0, .skipped_unreadable = 0, .repositories = 1, .ssh_remotes = 0, .remotes_rewritten = 0, .credentials_removed = 0, .attempts = 1 } },
    );
}

test "planted fault: the contract helper's real socket server refuses invalid commands, absent resources and repeats, and a rubber stamp fails the probes" {
    var tmp = try Tmp.make();
    defer tmp.remove();
    var cb: sys.PathBuf = undefined;
    const dir = try computerDir(&cb, tmp.path(), 1);
    var hb: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&hb, "computers"));
    try sys.mkdirPrivate(try tmp.sub(&hb, "h"));
    try sys.mkdirPrivate(dir);
    var sb: [socket.path_len_max + 1]u8 = undefined;

    // The contract fake answers every probe as a managed helper does.
    {
        var fake: ContractFakeHelper = .{ .data = tmp.path(), .id = 1 };
        try fake.start();
        defer fake.stop();
        try contract_probe.probe(try fake.socketPath(&sb));
        try contract_probe.expectAnswer(try fake.socketPath(&sb), .stop, .ok);
        try contract_probe.probeStopped(try fake.socketPath(&sb));
    }
    // Planted fault: a target that answers every command it is handed `ok`, over the same server,
    // is caught. The session still refuses what is out of bounds, so the probes it fails are the
    // state's.
    {
        var stamp: ContractFakeHelper = .{ .data = tmp.path(), .id = 1, .rubber_stamp = true };
        try stamp.start();
        defer stamp.stop();
        try testing.expectError(error.ContractAnswerWrong, contract_probe.probe(try stamp.socketPath(&sb)));
        // What it lets through: an older checkpoint, a port of another link, a fork of nothing.
        try testing.expectError(error.ContractAnswerWrong, contract_probe.expectAnswer(try stamp.socketPath(&sb), .{ .fork = .{ .target_id = 777, .dest_dir = "/nowhere/x" } }, .refused));
    }
    // Planted fault: a helper that gives a preview still open another key each time is caught.
    {
        var forgetful: ContractFakeHelper = .{ .data = tmp.path(), .id = 1, .model = .{ .new_key_each_time = true } };
        try forgetful.start();
        defer forgetful.stop();
        try testing.expectError(error.ContractAnswerWrong, contract_probe.probe(try forgetful.socketPath(&sb)));
    }
}

// ---------------------------------------------------------------------------------------------
// Ports reached from your Mac: the driver's words, and a listener set never dropped
// ---------------------------------------------------------------------------------------------

/// The words of a driver for a port (`ports-reached-from-your-mac`): an open of a computer no
/// helper runs in failed, and a close of one ok; an open whose answer was lost gave up, as the
/// port may be bound.
fn checkPortWords(open_absent: Outcome, close_absent: Outcome, open_lost: Outcome) error{DriverContractDivergence}!void {
    if (outcomeClass(open_absent) != .failed) return error.DriverContractDivergence;
    if (outcomeClass(close_absent) != .ok) return error.DriverContractDivergence;
    if (outcomeClass(open_lost) != .gave_up) return error.DriverContractDivergence;
}

test "port words: no helper is failed for an open and ok for a close, and a lost answer is gave_up" {
    // Planted: each word given another way is caught.
    try testing.expectError(error.DriverContractDivergence, checkPortWords(.gave_up, .ok, .gave_up));
    try testing.expectError(error.DriverContractDivergence, checkPortWords(.{ .failed = .failed }, .gave_up, .gave_up));
    try testing.expectError(error.DriverContractDivergence, checkPortWords(.{ .failed = .failed }, .ok, .{ .failed = .failed }));

    var tmp = try Tmp.make();
    defer tmp.remove();
    const sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(sink);
    sink.* = .{};
    var world = try World.make();
    defer world.deinit();
    var opener: StubOpener = .{};
    const hdrv = try HelperDriver.init(testing.allocator, .{
        .data_dir = tmp.path(),
        .helper_bin = "/usr/bin/false",
        .base_disk_path = "/nonexistent/base.raw",
        .opener_runner = opener.runner(),
        .start_timeout_ms = 500,
        .cmd_timeout_ms = 300,
        .poll_ms = 5,
        .workers = 1,
    });
    defer {
        hdrv.driver().setView(null);
        hdrv.driver().attach(null);
        hdrv.deinit();
    }
    const d = hdrv.driver();
    d.attach(sink);
    d.setView(world.view());
    var id: u64 = 100;
    // Computer 7: no folder, no helper.
    const open_absent = try runDriverOutcome(d, sink, &id, .{ .open_port = .{ .port = @fromBackingInt(1), .computer = @fromBackingInt(7), .guest_port = 3000, .host_port = 49152, .kind = .forward, .helper_gen = 1 } });
    try world.state.ports.append(.{ .id = @fromBackingInt(1), .computer = @fromBackingInt(7), .guest_port = 3000, .host_port = 49152, .kind = .forward, .state = .closing, .expires_awake_ns = 0, .granted_by = .you });
    const close_absent = try runDriverOutcome(d, sink, &id, .{ .close_port = .{ .port = @fromBackingInt(1) } });
    // Computer 8: a socket that takes the request and never answers.
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, tmp.path(), 8);
    try sys.mkdirPrivate(try tmp.sub(&dir_buf, "computers"));
    try sys.mkdirPrivate(dir);
    try sys.mkdirPrivate(try tmp.sub(&dir_buf, "h"));
    var sock_buf: [socket.path_len_max + 1]u8 = undefined;
    const listen_fd = try socket.listen(try control.socketPath(&sock_buf, tmp.path(), 8));
    defer sys.close(listen_fd);
    const open_lost = try runDriverOutcome(d, sink, &id, .{ .open_port = .{ .port = @fromBackingInt(2), .computer = @fromBackingInt(8), .guest_port = 3000, .host_port = 49153, .kind = .forward, .helper_gen = 1 } });
    try checkPortWords(open_absent, close_absent, open_lost);
}

/// A computer's latest listener set reaches the engine, whatever else filled the sink.
fn checkListenersKept(taken: ?core.input.ListenersSeen, want: *const core.input.ListenersSeen) error{DriverContractDivergence}!void {
    const got = taken orelse return error.DriverContractDivergence;
    if (got.helper_gen != want.helper_gen or got.computer != want.computer) return error.DriverContractDivergence;
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(got.listeners.constSlice()), std.mem.sliceAsBytes(want.listeners.constSlice()))) return error.DriverContractDivergence;
}

test "a listener set is never dropped: the latest one is handed over after a full sink, and again after a newer one" {
    var want: core.input.ListenersSeen = .{ .computer = @fromBackingInt(3), .helper_gen = 2, .listeners = .{} };
    want.listeners.appendAssumeCapacity(.{ .port = 3000, .loopback_only = true });
    // Planted: a set dropped, or an older one handed over, is caught.
    try testing.expectError(error.DriverContractDivergence, checkListenersKept(null, &want));
    var older = want;
    older.helper_gen = 1;
    try testing.expectError(error.DriverContractDivergence, checkListenersKept(older, &want));

    // Both drivers hand their sets to the same sink: the MockDriver's, after the queue of what
    // programs asked for is full.
    const sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(sink);
    sink.* = .{};
    sink.setLive(&.{@fromBackingInt(3)});
    var mock: MockDriver = .{};
    const md = mock.driver();
    md.attach(sink);
    defer md.attach(null);
    const url = try api.Url.init("https://example.com/a");
    var filled: usize = 0;
    while (true) : (filled += 1) {
        mock.observe(.{ .link_requested = .{ .computer = @fromBackingInt(3), .helper_gen = 2, .url = url } }) catch |err| switch (err) {
            error.Full => break,
            error.NoSink => return error.TestUnexpectedResult,
        };
    }
    try testing.expect(filled > 0);
    try mock.reportListeners(@fromBackingInt(3), 1, older.listeners.constSlice());
    try mock.reportListeners(@fromBackingInt(3), 2, want.listeners.constSlice());
    var taken: ?core.input.ListenersSeen = null;
    var sets: usize = 0;
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .listeners_seen => |l| {
                taken = l;
                sets += 1;
            },
            else => {},
        },
        .driver, .said => {},
    };
    try checkListenersKept(taken, &want);
    // The newer set took the older one's place: one set, the latest.
    try testing.expectEqual(@as(usize, 1), sets);
}

/// The set the driver hands the sink once the helper pushes `ports` on its monitor's connection,
/// pushed again until it comes, the connection taking a moment to be served; null when none
/// comes in time.
fn pushedUntilTaken(fake: *ContractFakeHelper, sink: *Sink, ports: []const u8) ?core.input.ListenersSeen {
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 20) {
        fake.server.push(.{ .listeners = .{ .ports = ports } });
        sys.sleepMs(20);
        while (sink.take()) |pending| switch (pending) {
            .observation => |o| switch (o) {
                .listeners_seen => |l| return l,
                else => {},
            },
            .driver, .said => {},
        };
    }
    return null;
}

/// Whether the driver reached the helper again, by the `helper_listening` it hands the sink;
/// a listener set it hands meanwhile is returned in `set`.
fn reachedAgain(sink: *Sink, set: *?core.input.ListenersSeen) bool {
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 10) {
        while (sink.take()) |pending| switch (pending) {
            .observation => |o| switch (o) {
                .helper_listening => return true,
                .listeners_seen => |l| set.* = l,
                else => {},
            },
            .driver, .said => {},
        };
        sys.sleepMs(10);
    }
    return false;
}

test "a listener set reaches the engine again once the monitor's dropped connection comes back and the helper pushes it on it" {
    var tmp = try Tmp.make();
    defer tmp.remove();
    var dir_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&dir_buf, "computers"));
    try sys.mkdirPrivate(try computerDir(&dir_buf, tmp.path(), 9));
    try sys.mkdirPrivate(try tmp.sub(&dir_buf, "h"));
    var world = try World.make();
    defer world.deinit();
    try world.state.computers.append(.{
        .id = @fromBackingInt(9),
        .name = try api.ComputerName.init("main"),
        .state = .running,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
        .read_hosts = .{},
        .helper_gen = 3,
        .policy_epoch = 1,
        .acked_epoch = 1,
    });
    var fake: ContractFakeHelper = .{ .data = tmp.path(), .id = 9 };
    try fake.start();
    defer fake.stop();
    const sink = try testing.allocator.create(Sink);
    defer testing.allocator.destroy(sink);
    sink.* = .{};
    sink.setLive(&.{@fromBackingInt(9)});
    var opener: StubOpener = .{};
    const hdrv = try HelperDriver.init(testing.allocator, .{
        .data_dir = tmp.path(),
        .helper_bin = "/usr/bin/false",
        .base_disk_path = "/nonexistent/base.raw",
        .opener_runner = opener.runner(),
        .start_timeout_ms = 500,
        .cmd_timeout_ms = 500,
        .poll_ms = 5,
        .workers = 1,
    });
    defer {
        hdrv.driver().setView(null);
        hdrv.driver().attach(null);
        hdrv.deinit();
    }
    const d = hdrv.driver();
    d.attach(sink);
    // The engine holds the computer running: its helper is watched.
    d.setView(world.view());
    var want: core.input.ListenersSeen = .{ .computer = @fromBackingInt(9), .helper_gen = 3, .listeners = .{} };
    want.listeners.appendAssumeCapacity(.{ .port = 3000, .loopback_only = true });
    want.listeners.appendAssumeCapacity(.{ .port = 5173, .loopback_only = false });
    try checkListenersKept(pushedUntilTaken(&fake, sink, "5173 3000/loopback"), &want);

    // The monitor's connection drops and the driver reaches the helper again. Planted: a helper
    // that pushes nothing on the new connection leaves the engine no set from it, and is caught.
    try fake.serveAgain();
    var meanwhile: ?core.input.ListenersSeen = null;
    try testing.expect(reachedAgain(sink, &meanwhile));
    try testing.expectError(error.DriverContractDivergence, checkListenersKept(meanwhile, &want));
    // The helper pushes its set again on the new connection, as it does on every one: the driver
    // hands it over again, of the same generation.
    try checkListenersKept(pushedUntilTaken(&fake, sink, "5173 3000/loopback"), &want);
}
