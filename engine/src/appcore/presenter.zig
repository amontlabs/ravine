//! What a window shows of the engines it follows, and all it asks of them, with no call that waits. A
//! worker for each engine waits on it (`presenter_host`), and one more on this Mac's own files, its
//! settings and its servers; the window says what it shows, asks for actions, and is woken by one
//! descriptor when what it may show is another (`Versions`).
//!
//! Locks are taken in this order, and none is held while anything is waited on: the table of the open
//! presenters (`c.zig`), then `Presenter.mu`, then the one that guards a connection's descriptors.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const actions = @import("presenter_actions.zig");
const feed = @import("feed.zig");
const grain = @import("grain.zig");
const line_places = @import("line_places.zig");
const presenter_ask = @import("presenter_ask.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");
const presenter_read = @import("presenter_read.zig");
const receipt_cut = @import("receipt_cut.zig");
const record_log = @import("record_log.zig");
const stratum = @import("stratum.zig");
const wire = @import("wire.zig");

const api = engine.api;
const socket = io.socket;
const sys = io.sys;
const Code = presenter_engine.Code;
const Config = presenter_host.Config;
const Host = presenter_host.Host;

/// What a bench is asked for (`RavineGrainReq`).
pub const GrainRequest = extern struct {
    computer: u64,
    /// The first moment drawn and the last.
    t0_ns: i64,
    t1_ns: i64,
    /// The receipt drawn: from this checkpoint, 0 for the one before, to this one. Both 0 for the record.
    from_checkpoint: u64,
    to_checkpoint: u64,
    host: u32,
    /// The last column holds what came after `t1_ns` too.
    keeps_later: bool,
    reserved: [3]u8 = @splat(0),
};

/// What a window may show, each with a number that moves on when it is another.
pub const Topic = enum(u6) { fleet, projection, actions, record, history, aux, jobs };

/// `RavineVersions`: how many times each topic moved on.
pub const Versions = extern struct {
    total: u64 = 0,
    /// A bit for each topic that moved on since they were last asked: the first is the lowest.
    dirty_mask: u64 = 0,
    fleet: u64 = 0,
    projection: u64 = 0,
    actions: u64 = 0,
    record: u64 = 0,
    history: u64 = 0,
    aux: u64 = 0,
    jobs: u64 = 0,
    reserved: [7]u64 = @splat(0),
};

pub const Error = error{ OutOfMemory, UnknownComputer, UnknownReceipt };

pub const Now = struct {
    /// Since the machine started, while it was awake.
    ms: i64,
    /// Since 1970.
    ns: i64,
};

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    read: *const fn (ctx: ?*anyopaque) error{ClockFailed}!Now = system,

    pub fn now(clock: Clock) error{ClockFailed}!Now {
        return clock.read(clock.ctx);
    }

    fn system(_: ?*anyopaque) error{ClockFailed}!Now {
        return .{ .ms = @intCast(try sys.tryAwakeNs() / std.time.ns_per_ms), .ns = try sys.tryWallNs() };
    }
};

/// Makes the connection of each host: null for one with no engine to reach.
pub const Connector = struct {
    ctx: ?*anyopaque = null,
    make: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, config: *const Config) error{OutOfMemory}!?presenter_engine.Engine = none,

    fn none(_: ?*anyopaque, _: std.mem.Allocator, _: *const Config) error{OutOfMemory}!?presenter_engine.Engine {
        return null;
    }
};

/// Carries out what is asked of this Mac and of its servers, one at a time: its answer is JSON.
pub const Local = struct {
    run: *const fn (gpa: std.mem.Allocator, op: []const u8, args: *const std.json.ObjectMap, progress: *const Progress) error{OutOfMemory}!Answer = none,

    pub const Answer = struct { code: i32, text: []u8 };

    pub const Progress = struct {
        p: *Presenter,
        job: *Job,

        pub fn say(progress: *const Progress, phase: []const u8, sent: u64, total: u64) void {
            progress.p.mu.lock();
            defer progress.p.mu.unlock();
            var x: Job.Progress = .{ .phase = .{}, .sent = sent, .total = total };
            x.phase = api.Label.init(phase[0..@min(phase.len, api.Label.capacity)]) catch return;
            progress.job.progress = x;
            progress.p.bump(.jobs);
        }
    };

    fn none(_: std.mem.Allocator, _: []const u8, _: *const std.json.ObjectMap, _: *const Progress) error{OutOfMemory}!Answer {
        return .{ .code = @backingInt(Code.invalid_argument), .text = &.{} };
    }
};

pub const Options = struct {
    clock: Clock = .{},
    connector: Connector = .{},
    local: Local = .{},
    /// A test takes each step itself.
    has_workers: bool = true,
};

/// Asked once, and answered once: its result is handed out, and then forgotten.
pub const Job = struct {
    id: u64,
    host: ?u32,
    /// The host history the job was queued in; null for a local job.
    history: ?api.HistoryId = null,
    what: What,
    state: enum { queued, under_way, ended } = .queued,
    progress: ?Progress = null,
    code: i32 = 0,
    result: []u8 = &.{},
    /// The result is text, and no JSON.
    is_text: bool = false,
    /// How many had ended once it did.
    ended: u64 = 0,

    pub const What = union(enum) {
        preview_key: api.PortRef,
        export_receipt: *api.ReceiptExport,
        import_extension: *api.ExtensionImport,
        stop_engine: struct { force: bool, app_managed_only: bool },
        /// A JSON object: `op`, and `args`.
        local: []u8,
    };
    pub const Progress = struct { phase: api.Label, sent: u64, total: u64 };

    fn create(gpa: std.mem.Allocator, host: ?u32, do: *const Do) error{OutOfMemory}!*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .id = 0, .host = host, .what = undefined };
        switch (do.*) {
            .preview_key => |x| job.what = .{ .preview_key = x },
            .export_receipt => |*x| {
                job.what = .{ .export_receipt = try gpa.create(api.ReceiptExport) };
                job.what.export_receipt.* = x.*;
            },
            .import_extension => |x| {
                job.what = .{ .import_extension = try gpa.create(api.ExtensionImport) };
                const bytes = &job.what.import_extension.manifest;
                bytes.len = @intCast(x.manifest.len);
                @memcpy(bytes.bytes[0..x.manifest.len], x.manifest);
            },
            .stop_engine => |x| job.what = .{ .stop_engine = .{ .force = x.force, .app_managed_only = x.app_managed_only } },
            .local => |*x| job.what = .{ .local = std.json.Stringify.valueAlloc(gpa, x, .{}) catch return error.OutOfMemory },
            else => unreachable,
        }
        return job;
    }

    pub fn isPreviewKey(job: *const Job) bool {
        return switch (job.what) {
            .preview_key => true,
            .export_receipt, .import_extension, .stop_engine, .local => false,
        };
    }

    pub fn destroy(job: *Job, gpa: std.mem.Allocator) void {
        switch (job.what) {
            .export_receipt => |x| gpa.destroy(x),
            .import_extension => |x| gpa.destroy(x),
            .local => |text| gpa.free(text),
            .preview_key, .stop_engine => {},
        }
        // A preview's key is a secret.
        std.crypto.secureZero(u8, job.result);
        gpa.free(job.result);
        gpa.destroy(job);
    }
};

/// What becomes of the engine of this Mac when the window's program ends.
pub const Quit = enum(i32) {
    /// It goes on.
    detach = 0,
    /// It stops when no computer runs.
    stop_idle = 1,
    /// Every computer stops, and then it does.
    stop_all = 2,
};

/// A descriptor that a thread waits on, and any other makes readable.
pub const Kick = struct {
    ends: [2]sys.Fd,

    pub fn open() error{OpenFailed}!Kick {
        const kick: Kick = .{ .ends = try sys.pipe() };
        errdefer kick.close();
        for (kick.ends) |end| sys.setNonBlocking(end) catch return error.OpenFailed;
        return kick;
    }

    pub fn close(kick: Kick) void {
        for (kick.ends) |end| sys.close(end);
    }

    pub fn raise(kick: Kick) void {
        sys.writeAll(kick.ends[1], "\x01") catch |err| switch (err) {
            // It is full, so it is readable already.
            error.WriteFailed => {},
        };
    }

    pub fn drain(kick: Kick) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = socket.recvSome(kick.ends[0], &buf) catch return orelse return;
            // The other end is closed.
            if (n == 0) return;
        }
    }

    /// Waits until it is raised, `also` is readable, or `ms` passed.
    pub fn wait(kick: Kick, also: ?sys.Fd, ms: u31) void {
        var fds = [_]socket.PollFd{ .{ .fd = kick.ends[0], .events = socket.poll_in, .revents = 0 }, .{ .fd = also orelse -1, .events = socket.poll_in, .revents = 0 } };
        _ = socket.pollMany(fds[0..if (also == null) 1 else 2], ms) catch return sys.sleepMs(1);
        kick.drain();
    }
};

/// Which lines of a record a window lists.
pub const Filter = struct {
    kinds: ?u64 = null,
    is: api.RecordIs = .all,
    search: []const u8 = "",
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,

    /// The same, asked of the disk: of the record of `computer`, 0 for the engine's own, or of its lines after
    /// the first of `bounds`, up to the second. Null when the text is longer than the engine looks for.
    pub fn browse(f: *const Filter, computer: u64, bounds: ?[2]u64) ?api.RecordBrowse {
        const search: ?api.RecordSearchText = if (f.search.len == 0) null else api.RecordSearchText.init(f.search) catch return null;
        return .{
            .computer = if (computer == 0) null else @fromBackingInt(computer),
            .since_ns = f.since_ns,
            .until_ns = f.until_ns,
            .kinds = f.kinds,
            .is = f.is,
            .limit = null,
            .after_seq = if (bounds) |b| (if (b[0] > 0) b[0] else null) else null,
            .before_seq = if (bounds) |b| b[1] +| 1 else null,
            .search = search,
        };
    }
};

/// What a window shows: all that is read is read for it, and kept up to date while it is shown.
pub const View = struct {
    host: u32 = 0,
    computer: ?u64 = null,
    lens: enum { record, diff, network, traffic } = .record,
    /// A receipt, from a checkpoint, 0 for the one before, to another; null for the record as it goes on.
    scope: ?struct { from: u64 = 0, to: u64 } = null,
    record: Filter = .{},
    /// The line looked at.
    selected: ?u64 = null,
    docks: []const presenter_ask.Ask = &.{},
    visible_panels: []const struct { extension: api.ExtensionId, panel: api.PanelId } = &.{},
    /// The records of every computer that runs are read on, and the checkpoints of every computer are read, on
    /// every host.
    poll_fleet: bool = false,
};

/// What a person asks for.
const Do = union(enum) {
    call: api.MutationCall,
    /// Each once the one before it ended done.
    sequence: []const api.MutationCall,
    attach: struct { secret: api.SecretId, computer: api.ComputerId, env_var: api.EnvVar, allows_hosts: bool = false, reads_hosts: bool = false },
    preview: struct { computer: api.ComputerId, guest_port: u16 },
    preview_key: api.PortRef,
    export_receipt: api.ReceiptExport,
    import_extension: struct { manifest: []const u8 },
    stop_engine: struct { force: bool = false, app_managed_only: bool = true },
    local: struct { op: []const u8, args: std.json.Value },
    follow_host: Config,
    unfollow_host,
    read_older: struct { lines: u32 },
    read_again,
    reconnect,
    dismiss_import: api.ComputerRef,
    /// Has the record of a computer checked, 0 for the engine's own.
    verify_record: struct { computer: u64 },
};

const Asked = struct {
    host: u32 = 0,
    /// The history of what the person saw.
    history: ?api.HistoryId = null,
    do: Do,
};

/// A receipt to cut: of a computer of a host, from a checkpoint, 0 for the one before, to another.
pub const Receipt = struct {
    host: u32,
    computer: u64,
    from: u64,
    to: u64,
    /// The lines read of the computer's record from the disk are to be placed in it too (`Cut.holds`).
    places_disk: bool = false,
};

/// What the lines held say of a receipt (`receipt_cut.Answer.Outcome`).
pub const Way = union(receipt_cut.Answer.Outcome) {
    /// Its lines, oldest first.
    cut: []const record_log.Cut,
    /// The computer whose record is needed.
    needs_record: u64,
    unknown,
    not_on_the_way,
};

/// The most steps of a sequence, and the most jobs kept that ended and nobody read: the answer to one may be
/// a key.
const steps_max = 32;
const unread_max = 64;
/// How often what the engine says of the Linux image is read while it gets it ready.
const image_poll_ms = 250;
const worker_stack = 512 * 1024;

pub const Presenter = struct {
    gpa: std.mem.Allocator,
    options: Options,
    mu: sys.Mutex = .{},
    wake: Kick,
    is_wake_pending: bool = false,
    versions: Versions = .{},
    last_id: u64 = 0,
    /// By their numbers, those followed no more too.
    hosts: std.ArrayList(*Host) = .empty,
    view: View = .{},
    view_memory: std.heap.ArenaAllocator.State = .init,
    view_version: u64 = 1,
    jobs: std.ArrayList(*Job) = .empty,
    /// How many ended.
    jobs_ended: u64 = 0,
    /// The jobs of this Mac, in their order.
    local_jobs: std.ArrayList(*Job) = .empty,
    local_kick: Kick,
    local_thread: ?std.Thread = null,
    /// What the engine says of the Linux image it gets ready for a computer being set up, as JSON.
    image: []u8 = &.{},
    is_closing: bool = false,

    /// Follows the hosts `config` lists, a JSON object: `{"hosts":[Config,...]}`.
    pub fn open(gpa: std.mem.Allocator, config: []const u8, options: Options) error{ Damaged, OutOfMemory, OpenFailed }!*Presenter {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const asked = try wire.parse(struct { hosts: []const Config }, state.allocator(), config);
        const p = try create(gpa, options);
        errdefer p.end();
        for (asked.hosts) |*host| _ = p.follow(host) catch |err| switch (err) {
            error.OutOfMemory, error.OpenFailed => |e| return e,
            // Nothing else has it yet.
            error.Closed => unreachable,
        };
        if (options.has_workers) p.local_thread = std.Thread.spawn(.{ .stack_size = worker_stack }, workLocally, .{p}) catch return error.OpenFailed;
        return p;
    }

    fn create(gpa: std.mem.Allocator, options: Options) error{ OutOfMemory, OpenFailed }!*Presenter {
        const p = try gpa.create(Presenter);
        errdefer gpa.destroy(p);
        const wake: Kick = try .open();
        errdefer wake.close();
        p.* = .{ .gpa = gpa, .options = options, .wake = wake, .local_kick = try .open() };
        return p;
    }

    /// Follows one host more, and gives its number.
    fn follow(p: *Presenter, config: *const Config) error{ OutOfMemory, OpenFailed, Closed }!u32 {
        // Made before the lock is taken, which the window waits for.
        const h: *Host = try .create(p, config);
        errdefer h.destroy();
        p.mu.lock();
        defer p.mu.unlock();
        if (p.is_closing) return error.Closed;
        const index: u32 = @intCast(p.hosts.items.len);
        try p.hosts.ensureUnusedCapacity(p.gpa, 1);
        h.index = index;
        // Its worker begins once the lock is let go.
        if (p.options.has_workers and h.engine != null) h.thread = std.Thread.spawn(.{ .stack_size = worker_stack }, Host.work, .{h}) catch return error.OpenFailed;
        p.hosts.appendAssumeCapacity(h);
        p.bump(.fleet);
        return index;
    }

    /// Ends what is under way, does as `quit` says with the engine of this Mac within `timeout_ms`, and frees
    /// all of it: 0, or why the engine or a computer did not stop. Nothing else uses it any more.
    pub fn close(p: *Presenter, quit: Quit, timeout_ms: u32) i32 {
        p.mu.lock();
        p.is_closing = true;
        const is_detach = switch (quit) {
            .detach => true,
            .stop_idle, .stop_all => false,
        };
        const is_stop_all = switch (quit) {
            .stop_all => true,
            .detach, .stop_idle => false,
        };
        for (p.hosts.items) |h| {
            if (h.engine == null or h.config.ssh != null or h.is_stopping or is_detach) h.is_quit_done = true else h.quit = quit;
            h.quit_from = p.last_id;
            if (h.isLive()) h.quit_history = h.state().?.history;
            // Computers are to stop: their engine is reached now, or not at all.
            if (!h.is_quit_done and is_stop_all) h.is_hurried = true;
            h.kick.raise();
        }
        p.mu.unlock();
        // It begins no other job.
        p.local_kick.raise();
        const code = p.settleDown(timeout_ms);
        p.end();
        return code;
    }

    /// Waits until every call asked for was answered and every engine told to stop did.
    fn settleDown(p: *Presenter, timeout_ms: u32) i32 {
        const deadline: ?socket.Deadline = if (p.options.has_workers) socket.Deadline.afterMs(timeout_ms) catch null else null;
        while (true) {
            var is_quiet = true;
            var code: i32 = 0;
            {
                p.mu.lock();
                defer p.mu.unlock();
                for (p.hosts.items) |h| {
                    if (h.isLive() and (h.is_calling or h.jobs.items.len > 0 or for (h.actions.under_way.items) |a| {
                        switch (a.phase) {
                            .sending => break true,
                            .accepted, .unknown_outcome => {},
                        }
                    } else false)) is_quiet = false;
                    // One that is not there needs no stopping, unless computers were to stop first. One that is
                    // being reached may be.
                    const is_disconnected = switch (h.phase) {
                        .disconnected => true,
                        .connecting, .live, .resyncing => false,
                    };
                    const is_stop_idle = if (h.quit) |q| switch (q) {
                        .stop_idle => true,
                        .detach, .stop_all => false,
                    } else false;
                    if (is_disconnected and is_stop_idle) h.is_quit_done = true;
                    if (!h.is_quit_done) {
                        is_quiet = false;
                        code = if (h.isLive()) @backingInt(api.ErrorCode.operation_under_way) else @backingInt(api.ErrorCode.engine_unreachable);
                    } else if (h.quit_code != 0) code = h.quit_code;
                }
            }
            if (is_quiet or deadline == null or deadline.?.expired()) return code;
            sys.sleepMs(2);
        }
    }

    /// Stops the workers, joins them, and frees all that is held.
    fn end(p: *Presenter) void {
        p.mu.lock();
        p.is_closing = true;
        for (p.hosts.items) |h| {
            h.is_stopping = true;
            h.kick.raise();
            if (h.engine) |to| to.vtable.cancel(to.ctx);
        }
        p.mu.unlock();
        p.local_kick.raise();
        for (p.hosts.items) |h| if (h.thread) |thread| thread.join();
        if (p.local_thread) |thread| thread.join();
        for (p.hosts.items) |h| h.destroy();
        p.hosts.deinit(p.gpa);
        for (p.jobs.items) |job| job.destroy(p.gpa);
        p.jobs.deinit(p.gpa);
        p.local_jobs.deinit(p.gpa);
        p.view_memory.promote(p.gpa).deinit();
        p.gpa.free(p.image);
        p.wake.close();
        p.local_kick.close();
        p.gpa.destroy(p);
    }

    pub fn nextId(p: *Presenter) u64 {
        p.last_id += 1;
        return p.last_id;
    }

    /// Says that `topic` is another now. With the lock held, which `pollVersions` takes to let the wake go: one
    /// raised since is never lost.
    pub fn bump(p: *Presenter, topic: Topic) void {
        const v = &p.versions;
        v.total += 1;
        v.dirty_mask |= @as(u64, 1) << @backingInt(topic);
        switch (topic) {
            inline else => |t| @field(v, @tagName(t)) += 1,
        }
        if (p.is_wake_pending) return;
        p.is_wake_pending = true;
        p.wake.raise();
    }

    pub fn wakeFd(p: *const Presenter) sys.Fd {
        return p.wake.ends[0];
    }

    /// What moved on, and lets the wake go: the descriptor is readable again once anything does.
    pub fn pollVersions(p: *Presenter) Versions {
        p.mu.lock();
        defer p.mu.unlock();
        if (p.is_wake_pending) p.wake.drain();
        p.is_wake_pending = false;
        defer p.versions.dirty_mask = 0;
        return p.versions;
    }

    /// Shows `text`, a `View` as JSON, from now on.
    pub fn show(p: *Presenter, text: []const u8) error{ Damaged, OutOfMemory }!void {
        var memory: std.heap.ArenaAllocator = .init(p.gpa);
        errdefer memory.deinit();
        const view = try wire.parse(View, memory.allocator(), text);
        if (view.record.search.len > api.RecordSearchText.capacity) return error.Damaged;
        p.mu.lock();
        defer p.mu.unlock();
        // Older lines asked for of a record shown no more are not those of another.
        if (p.view.host != view.host or p.view.computer != view.computer) for (p.hosts.items) |h| {
            h.older_lines = 0;
        };
        p.view_memory.promote(p.gpa).deinit();
        p.view = view.*;
        p.view_memory = memory.state;
        p.view_version += 1;
        for (p.hosts.items) |h| h.kick.raise();
        p.bump(.record);
    }

    // -------------------------------------------------------------------------------------------
    // Actions
    // -------------------------------------------------------------------------------------------

    /// Does what `text`, an `Asked` as JSON, asks, or queues it: 0, or why nothing of it was sent. `id` is the
    /// number of the action, the sequence, the job or the host; of the action under way on the same thing,
    /// when that is why. `secret` is wiped, whatever happens.
    pub fn act(p: *Presenter, text: []const u8, secret: []u8, id: *u64) i32 {
        defer std.crypto.secureZero(u8, secret);
        id.* = 0;
        return p.carryOut(text, secret, id) catch |err| switch (err) {
            error.Damaged => @backingInt(Code.invalid_argument),
            error.OutOfMemory => @backingInt(Code.out_of_memory),
            error.OpenFailed => @backingInt(api.ErrorCode.engine_unreachable),
            error.Closed => @backingInt(Code.handle_closed),
        };
    }

    fn carryOut(p: *Presenter, text: []const u8, secret: []const u8, id: *u64) error{ Damaged, OutOfMemory, OpenFailed, Closed }!i32 {
        var memory: std.heap.ArenaAllocator = .init(p.gpa);
        defer memory.deinit();
        return p.doAsked(memory.allocator(), try wire.parse(Asked, memory.allocator(), text), secret, id);
    }

    /// Does `asked`, in a frame of its own: a call is some of the window's thread's stack, and so is what
    /// reads one.
    noinline fn doAsked(p: *Presenter, arena: std.mem.Allocator, asked: *const Asked, secret: []const u8, id: *u64) error{ Damaged, OutOfMemory, OpenFailed, Closed }!i32 {
        const do_tag = api.tagOf(Do, &asked.do);
        const adds_secret = switch (do_tag) {
            .call => blk: {
                const call = api.constCaseOf(Do, "call", &asked.do);
                break :blk switch (api.tagOf(api.MutationCall, call)) {
                    .secrets => switch (api.tagOf(@FieldType(api.MutationCall, "secrets"), api.constCaseOf(api.MutationCall, "secrets", call))) {
                        .add => true,
                        .attach, .detach, .delete => false,
                    },
                    .computers, .network, .checkpoints, .links, .ports, .extensions => false,
                };
            },
            .sequence, .attach, .preview, .preview_key, .export_receipt, .import_extension, .stop_engine, .follow_host, .unfollow_host, .read_older, .read_again, .reconnect, .dismiss_import, .verify_record, .local => false,
        };
        if (secret.len > 0 and !adds_secret) return error.Damaged;
        if (secret.len > api.SecretValue.capacity) return @backingInt(api.ErrorCode.invalid_input);
        switch (do_tag) {
            .follow_host => {
                id.* = try p.follow(api.constCaseOf(Do, "follow_host", &asked.do));
                return 0;
            },
            .local => return switch (api.constCaseOf(Do, "local", &asked.do).args) {
                .object => p.queueJob(null, null, &asked.do, id),
                .null, .bool, .integer, .float, .number_string, .string, .array => error.Damaged,
            },
            .sequence => if (api.constCaseOf(Do, "sequence", &asked.do).len > steps_max) return error.Damaged,
            .import_extension => if (api.constCaseOf(Do, "import_extension", &asked.do).manifest.len > api.ManifestBytes.capacity) return @backingInt(api.ErrorCode.manifest_refused),
            .call, .attach, .preview, .preview_key, .export_receipt, .stop_engine, .unfollow_host, .read_older, .read_again, .reconnect, .dismiss_import, .verify_record => {},
        }

        p.mu.lock();
        const h = if (asked.host < p.hosts.items.len) p.hosts.items[asked.host] else null;
        const is_closing = p.is_closing;
        p.mu.unlock();
        if (is_closing) return @backingInt(Code.handle_closed);
        const host = h orelse return error.Damaged;
        if (host.engine == null) return @backingInt(api.ErrorCode.engine_unreachable);
        switch (asked.do) {
            .follow_host, .local => unreachable,
            .preview_key, .export_receipt, .import_extension, .stop_engine => return p.queueJob(host, asked.history, &asked.do, id),
            .call, .sequence, .attach, .preview => {},
            .verify_record => |x| {
                p.mu.lock();
                defer p.mu.unlock();
                if (!host.isTaking()) return @backingInt(api.ErrorCode.engine_unreachable);
                // Its number is another computer's in another history.
                if (asked.history) |seen| if (seen != host.state().?.history) return @backingInt(Code.history_changed);
                if (!try host.askCheck(x.computer)) return @backingInt(api.ErrorCode.unknown_computer);
                host.kick.raise();
                return 0;
            },
            .unfollow_host, .read_older, .read_again, .reconnect, .dismiss_import => {
                p.mu.lock();
                defer p.mu.unlock();
                defer host.kick.raise();
                switch (asked.do) {
                    .unfollow_host => {
                        host.is_stopping = true;
                        host.engine.?.vtable.cancel(host.engine.?.ctx);
                        p.wipeEndedPreviewKeysForHost(host.index, .handle_closed);
                    },
                    .read_older => |x| host.older_lines +|= x.lines,
                    .read_again => {
                        host.reads_again = true;
                        p.view_version += 1;
                    },
                    .reconnect => host.is_hurried = true,
                    .dismiss_import => |x| host.dismissImport(@backingInt(x.computer)),
                    else => unreachable,
                }
                return 0;
            },
        }

        p.mu.lock();
        defer p.mu.unlock();
        // What an engine last showed says nothing of what it would take now.
        if (!host.isTaking()) return @backingInt(api.ErrorCode.engine_unreachable);
        const shown = host.state().?;
        const history = asked.history orelse shown.history;
        const steps: []const api.MutationCall = switch (asked.do) {
            .call => |*call| call[0..1],
            .sequence => |calls| calls,
            .attach => |*x| steps: {
                if (history != shown.history) return @backingInt(Code.history_changed);
                const attach: api.Attach = .{ .secret = x.secret, .computer = x.computer, .env_var = x.env_var };
                // Refused before any of it is sent: no host is allowed for an attach that cannot be.
                if (actions.attachRefusal(shown, &attach)) |code| return @backingInt(code);
                break :steps try actions.attachSteps(arena, shown, &attach, x.allows_hosts, x.reads_hosts);
            },
            .preview => |x| if (history == shown.history) try actions.previewSteps(arena, shown, x.computer, x.guest_port) else return @backingInt(Code.history_changed),
            else => unreachable,
        };
        try host.actions.reserve(p.gpa);
        var rest: std.ArrayList(*actions.Action) = .empty;
        errdefer {
            for (rest.items) |a| a.destroy(p.gpa);
            rest.deinit(p.gpa);
        }
        try rest.ensureTotalCapacityPrecise(p.gpa, steps.len);
        var i = steps.len;
        while (i > 0) {
            i -= 1;
            rest.appendAssumeCapacity(try .create(p.gpa, &steps[i], secret));
        }
        switch (do_tag) {
            .call => {
                defer rest.deinit(p.gpa);
                return p.start(host, rest.pop().?, history, id);
            },
            .sequence, .attach, .preview, .preview_key, .export_receipt, .import_extension, .stop_engine, .follow_host, .unfollow_host, .read_older, .read_again, .reconnect, .dismiss_import, .verify_record, .local => {},
        }
        const sequence = p.nextId();
        if (rest.pop()) |first| {
            first.sequence = sequence;
            const code = p.start(host, first, history, id);
            if (code != 0) {
                for (rest.items) |a| a.destroy(p.gpa);
                rest.deinit(p.gpa);
                return code;
            }
        }
        host.actions.keep(p.gpa, .{ .id = sequence, .history = history, .steps = steps.len, .action = id.*, .rest = rest, .state = if (steps.len > 0) .running else .done });
        id.* = sequence;
        p.bump(.actions);
        return 0;
    }

    /// Starts `a` on `h`, or frees it. With the lock held.
    fn start(p: *Presenter, h: *Host, a: *actions.Action, history: api.HistoryId, id: *u64) i32 {
        const code = h.start(a, history);
        if (code == 0) {
            id.* = a.id;
            return 0;
        }
        switch (code) {
            @backingInt(api.ErrorCode.operation_under_way) => id.* = h.actions.on(&a.key).?.id,
            else => {},
        }
        a.destroy(p.gpa);
        return code;
    }

    /// Queues a job of `h`, asked in `history` when that is said, or of this Mac when it is null.
    fn queueJob(p: *Presenter, h: ?*Host, history: ?api.HistoryId, do: *const Do, id: *u64) error{OutOfMemory}!i32 {
        const job: *Job = try .create(p.gpa, if (h) |host| host.index else null, do);
        errdefer job.destroy(p.gpa);
        p.mu.lock();
        defer p.mu.unlock();
        const refusal: i32 = if (p.is_closing) @backingInt(Code.handle_closed) else if (h) |host| refusal: {
            if (!host.isTaking()) break :refusal @backingInt(api.ErrorCode.engine_unreachable);
            // What it names by a number is another thing in another history.
            const is_other = history != null and history.? != host.state().?.history;
            break :refusal if (is_other) @backingInt(Code.history_changed) else 0;
        } else 0;
        if (refusal != 0) {
            job.destroy(p.gpa);
            return refusal;
        }
        if (h) |host| job.history = host.state().?.history;
        try p.jobs.ensureUnusedCapacity(p.gpa, 1);
        try (if (h) |host| &host.jobs else &p.local_jobs).append(p.gpa, job);
        job.id = p.nextId();
        p.jobs.appendAssumeCapacity(job);
        id.* = job.id;
        p.bump(.jobs);
        if (h) |host| host.kick.raise() else p.local_kick.raise();
        return 0;
    }

    /// Ends `job`, which owns `result` from now on.
    pub fn endJob(p: *Presenter, job: *Job, code: i32, result: []u8, is_text: bool) void {
        p.mu.lock();
        defer p.mu.unlock();
        p.settleJob(job, code, result, is_text);
    }

    /// The same, with the lock held. `job` may be gone after: of those that ended and nobody read, the first
    /// that did goes when there are too many.
    fn settleJob(p: *Presenter, job: *Job, code: i32, result: []u8, is_text: bool) void {
        var final_code = code;
        var final_result = result;
        var final_is_text = is_text;
        if (job.isPreviewKey()) if (job.host) |host_index| {
            const h = p.hosts.items[host_index];
            const is_history_changed = switch (h.reason) {
                .history_changed => true,
                .none, .reconnected, .outcome_unknown, .session_evicted => false,
            };
            const stale_code: ?Code = if (p.is_closing or h.is_stopping)
                .handle_closed
            else if (is_history_changed)
                .history_changed
            else if (job.history) |pinned| blk: {
                const shown = h.state() orelse break :blk .history_changed;
                break :blk if (shown.history != pinned) .history_changed else null;
            } else null;
            if (stale_code) |replacement| if (final_code == 0 or final_result.len > 0) {
                std.crypto.secureZero(u8, final_result);
                p.gpa.free(final_result);
                final_result = &.{};
                final_is_text = false;
                final_code = @backingInt(replacement);
            };
        };
        p.jobs_ended += 1;
        job.state = .ended;
        job.code = final_code;
        job.result = final_result;
        job.is_text = final_is_text;
        job.ended = p.jobs_ended;
        p.bump(.jobs);
        var unread: usize = 0;
        var first: ?usize = null;
        for (p.jobs.items, 0..) |other, i| switch (other.state) {
            .ended => {
                unread += 1;
                if (first == null or other.ended < p.jobs.items[first.?].ended) first = i;
            },
            .queued, .under_way => {},
        };
        if (unread > unread_max) p.jobs.orderedRemove(first.?).destroy(p.gpa);
    }

    /// Ends every job of `queue`, none of which was begun, with `code`. With the lock held.
    pub fn refuseJobs(p: *Presenter, queue: *std.ArrayList(*Job), code: Code) void {
        for (queue.items) |job| p.settleJob(job, @backingInt(code), &.{}, false);
        queue.clearRetainingCapacity();
    }

    /// Wipes the plaintext result of every unread ended preview-key job of `host` and rewrites its code to
    /// `code`, so a key from an earlier history or a host followed no more never stays in memory or is handed
    /// out. With the lock held.
    pub fn wipeEndedPreviewKeysForHost(p: *Presenter, host: u32, code: Code) void {
        var wiped = false;
        for (p.jobs.items) |job| {
            if (job.host != host or !job.isPreviewKey()) continue;
            switch (job.state) {
                .ended => {},
                .queued, .under_way => continue,
            }
            if (job.code != 0 and job.result.len == 0) continue;
            std.crypto.secureZero(u8, job.result);
            p.gpa.free(job.result);
            job.result = &.{};
            job.is_text = false;
            job.code = @backingInt(code);
            wiped = true;
        }
        if (wiped) p.bump(.jobs);
    }

    fn workLocally(p: *Presenter) void {
        while (p.stepLocally()) |wait_ms| if (wait_ms > 0) p.local_kick.wait(null, wait_ms);
    }

    /// Does the next job of this Mac, or reads how far the Linux image is. How long to wait before the next;
    /// null once the presenter closes, which begins none: one can take as long as a server does.
    pub fn stepLocally(p: *Presenter) ?u31 {
        p.mu.lock();
        if (p.is_closing) {
            defer p.mu.unlock();
            p.refuseJobs(&p.local_jobs, .handle_closed);
            return null;
        }
        const job = if (p.local_jobs.items.len > 0) p.local_jobs.orderedRemove(0) else null;
        const setup = p.setUpNow();
        const had_image = p.image.len > 0;
        if (job) |x| {
            x.state = .under_way;
            p.bump(.jobs);
        }
        p.mu.unlock();
        if (job) |x| {
            p.runLocal(x) catch |err| switch (err) {
                error.OutOfMemory => p.endJob(x, @backingInt(Code.out_of_memory), &.{}, false),
            };
            return 0;
        }
        if (setup == null and !had_image) return 60_000;
        p.readImage(setup) catch |err| switch (err) {
            // It is read again soon.
            error.OutOfMemory => {},
        };
        return if (setup == null) 60_000 else image_poll_ms;
    }

    /// The engine of this Mac that sets a computer up: its data directory, and when that began, if known.
    const Setup = struct { data: []const u8, since_ns: ?i64 };

    /// With the lock held.
    fn setUpNow(p: *const Presenter) ?Setup {
        for (p.hosts.items) |h| if (!h.is_stopping and h.isSettingUp()) {
            return .{ .data = h.config.data_dir orelse continue, .since_ns = h.setup_since_ns };
        };
        return null;
    }

    fn readImage(p: *Presenter, setup: ?Setup) error{OutOfMemory}!void {
        var memory: std.heap.ArenaAllocator = .init(p.gpa);
        defer memory.deinit();
        const status = if (setup) |s| try io.image_status.Status.read(memory.allocator(), s.data, s.since_ns) else null;
        const text = if (status) |of| std.json.Stringify.valueAlloc(p.gpa, of, .{}) catch return error.OutOfMemory else try p.gpa.alloc(u8, 0);
        p.mu.lock();
        defer p.mu.unlock();
        if (std.mem.eql(u8, text, p.image)) return p.gpa.free(text);
        p.gpa.free(p.image);
        p.image = text;
        p.bump(.fleet);
    }

    fn runLocal(p: *Presenter, job: *Job) error{OutOfMemory}!void {
        var memory: std.heap.ArenaAllocator = .init(p.gpa);
        defer memory.deinit();
        const said = io.json.objectOf(memory.allocator(), job.what.local) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return p.endJob(job, @backingInt(Code.invalid_argument), &.{}, false),
        };
        const args = line_places.objectOf(said.get("args").?) catch return p.endJob(job, @backingInt(Code.invalid_argument), &.{}, false);
        const answer = try p.options.local.run(p.gpa, said.get("op").?.string, &args, &.{ .p = p, .job = job });
        p.endJob(job, answer.code, answer.text, false);
    }

    /// Writes the answer to `text`, a `presenter_read.Query` as JSON, into `out`, and its length in `len`: 0,
    /// or `buffer_too_small` when it is longer, with nothing taken.
    pub fn read(p: *Presenter, text: []const u8, out: []u8, len: *usize) i32 {
        len.* = 0;
        return presenter_read.answer(p, text, out, len) catch |err| switch (err) {
            error.Damaged => @backingInt(Code.invalid_argument),
            error.OutOfMemory => @backingInt(Code.out_of_memory),
            error.UnknownComputer => @backingInt(api.ErrorCode.unknown_computer),
            error.UnknownReceipt => @backingInt(api.ErrorCode.unknown_receipt),
        };
    }

    // -------------------------------------------------------------------------------------------
    // What is drawn at the pace of the screen
    // -------------------------------------------------------------------------------------------

    /// The feed of `computer` on host `host`, made when there is none.
    pub fn feedFor(p: *Presenter, host: u32, computer: u64) error{OutOfMemory}!*feed.Feed {
        return &(try p.hosts.items[host].hold(computer)).feed;
    }

    fn feedOf(p: *const Presenter, host: u32, computer: u64) error{UnknownComputer}!*const feed.Feed {
        if (host >= p.hosts.items.len) return error.UnknownComputer;
        const held = p.hosts.items[host].records.get(computer) orelse return error.UnknownComputer;
        return &held.feed;
    }

    pub fn meta(p: *Presenter, host: u32, computer: u64) error{UnknownComputer}!feed.Meta {
        p.mu.lock();
        defer p.mu.unlock();
        return (try p.feedOf(host, computer)).meta();
    }

    /// Fills `columns` with the bench asked for. That of a record allocates nothing.
    pub fn project(p: *Presenter, asked: *const GrainRequest, columns: []grain.Column) Error!void {
        p.mu.lock();
        defer p.mu.unlock();
        const f = try p.feedOf(asked.host, asked.computer);
        if (asked.from_checkpoint == 0 and asked.to_checkpoint == 0) return f.grain.project(columns, asked.t0_ns, asked.t1_ns, asked.keeps_later);
        var state: std.heap.ArenaAllocator = .init(p.gpa);
        defer state.deinit();
        const arena = state.allocator();
        const cuts = try p.cut(arena, &.{ .host = asked.host, .computer = asked.computer, .from = asked.from_checkpoint, .to = asked.to_checkpoint });
        var of: grain.Grain = .{};
        var lines: usize = 0;
        for (cuts) |*c| lines += c.log.entries.list.items.len;
        try of.reserve(arena, lines);
        of.addCuts(cuts);
        of.project(columns, asked.t0_ns, asked.t1_ns, asked.keeps_later);
    }

    /// What the aperture shows of the computer at `now_ns` (`stratum.live`).
    pub fn live(p: *Presenter, host: u32, computer: u64, now_ns: i64, counts: *stratum.Counts, out: *[stratum.slots_max]stratum.Particle) error{UnknownComputer}!usize {
        p.mu.lock();
        defer p.mu.unlock();
        return (try p.feedOf(host, computer)).live(now_ns, counts, out);
    }

    /// What the aperture shows of a receipt of the computer (`stratum.receipt`).
    pub fn receipt(p: *Presenter, host: u32, computer: u64, from: u64, to: u64, counts: *stratum.Counts, out: *[stratum.slots_max]stratum.Slot) Error!usize {
        var state: std.heap.ArenaAllocator = .init(p.gpa);
        defer state.deinit();
        p.mu.lock();
        defer p.mu.unlock();
        return stratum.receipt(try p.cut(state.allocator(), &.{ .host = host, .computer = computer, .from = from, .to = to }), computer, to, counts, out);
    }

    /// The lines held of a receipt: one whose cut the lines held do not say is not known. With the lock held.
    fn cut(p: *const Presenter, arena: std.mem.Allocator, of: *const Receipt) Error![]const record_log.Cut {
        return switch (try p.wayOf(arena, of)) {
            .cut => |cuts| cuts,
            .needs_record, .unknown, .not_on_the_way => error.UnknownReceipt,
        };
    }

    /// Cuts a receipt from the records held of the computer and of those it was forked from. With the lock held.
    pub fn wayOf(p: *const Presenter, arena: std.mem.Allocator, of: *const Receipt) error{ OutOfMemory, UnknownComputer }!Way {
        _ = try p.feedOf(of.host, of.computer);
        // No checkpoint is numbered 0.
        if (of.to == 0) return .unknown;
        var records: std.ArrayList(receipt_cut.Record) = .empty;
        const segments = while (true) {
            const answer: receipt_cut.Answer = try .cut(arena, records.items, of.computer, if (of.from == 0) null else of.from, of.to);
            switch (answer.outcome) {
                .cut => break answer.segments,
                .unknown => return .unknown,
                .not_on_the_way => return .not_on_the_way,
                // It never asks for one it was given.
                .needs_record => {
                    const computer = answer.computer.?;
                    const f = p.feedOf(of.host, computer) catch |err| switch (err) {
                        error.UnknownComputer => return .{ .needs_record = computer },
                    };
                    const beside = if (of.places_disk and computer == of.computer) f.disk.extra.list.items else &.{};
                    try records.append(arena, f.log.record(arena, computer, f.log.origin(), beside) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Damaged => return .unknown,
                    });
                },
            }
        };
        const cuts = try arena.alloc(record_log.Cut, segments.len);
        for (cuts, segments) |*c, segment| {
            const places = for (records.items) |*r| {
                if (r.computer == segment.computer) break r.told.places;
            } else &.{};
            c.* = .{ .log = &(try p.feedOf(of.host, segment.computer)).log, .segment = segment, .places = places };
        }
        return .{ .cut = cuts };
    }
};
