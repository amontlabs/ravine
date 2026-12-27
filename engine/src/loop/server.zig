//! The engine's loop (`engine-own-program`, `engine-inputs`): one thread that owns the state. It
//! takes calls from the socket, results and observations from drivers and ticks of the clock,
//! passes each through validation into the core, writes every input that changed the state to
//! the log and flushes it, and only then answers, streams the events and hands out the effects.
//! A read is answered from the state as of the last flushed input.
//!
//! Who may call (`who-can-call-the-engine`): a connection is checked against this user, from the
//! kernel, before a single byte of it is read; one that fails is closed. Where a call comes from
//! is the socket it came in on, never what it says. The root of the `loop` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const recorder = @import("recorder");
const receipts = @import("receipts");
const extensions = @import("extensions");
const panels = @import("panels");

pub const datadir = @import("datadir.zig");
pub const store_mod = @import("store.zig");
pub const secret_vault = @import("secret_vault.zig");
pub const recording = @import("recording.zig");
pub const inputs = @import("inputs.zig");
pub const runtime = @import("runtime.zig");
pub const PreviewPorts = @import("preview_ports.zig").PreviewPorts;
const file_tree = @import("file_tree.zig");
const receipt_index = @import("receipt_index.zig");
pub const record_server = @import("record_server.zig");
pub const panels_read = @import("panels_read.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;
const json = io.json;

pub const conns_max = 64;
/// The most connections that follow at once. The others are kept for callers: followers, however
/// many and however idle, never keep a call out.
pub const followers_max = conns_max - 8;

/// Decides whether a connection may call, from the kernel's word on its peer. It reads nothing
/// from the connection. By default the peer must be the user the engine runs as.
pub const PeerAuth = struct {
    /// The user a peer must be; the engine's own user when null.
    expected_uid: ?sys.Uid = null,
    /// For tests that change who may call while the engine runs: asked first, and the peer is
    /// refused when it says no. The check of the user above runs after it all the same.
    test_gate: ?*const std.atomic.Value(bool) = null,
    /// For tests: who every peer is recorded as, in place of what the kernel and its code say,
    /// so that what a test's record holds does not hang on where its program was built.
    test_identity: ?*const io.peer_auth.Identity = null,
    /// For tests: a value mixed into every audit token read of a peer, so a test can make the
    /// peer another process between its `hello` and a later message, as an `exec` would.
    test_token_shift: ?*const std.atomic.Value(u32) = null,

    pub fn allows(self: PeerAuth, ops: *const sys.Sys, fd: sys.Fd) bool {
        if (self.test_gate) |gate| if (!gate.load(.acquire)) return false;
        return socket.peerIs(fd, self.expected_uid orelse ops.geteuid());
    }

    /// The token of the peer of `fd`, read now from the kernel: a Mac's audit token, or what
    /// Linux says of the peer's process (`io.peer_auth`). A token the kernel does not give is
    /// none. On a system whose kernel has none to give, every peer has the same empty token,
    /// and the nonce alone binds a message to the connection that was welcomed.
    pub fn token(self: PeerAuth, fd: sys.Fd) ?io.peer_auth.AuditToken {
        var t: io.peer_auth.AuditToken = if (comptime io.peer_auth.kernel_gives_tokens)
            io.peer_auth.peerToken(fd) orelse return null
        else
            @splat(0);
        if (self.test_token_shift) |shift| t[5] ^= shift.load(.acquire);
        return t;
    }
};

pub const Options = struct {
    data: []const u8,
    driver: drivers.Driver,
    peer_auth: PeerAuth = .{},
    /// Where calls on this engine's socket come from. Only the host's socket exists in MVP: a
    /// socket of computers refuses every connection with `not_allowed`.
    origin: api.CallerOrigin = .host,
    clock_interval_ms: u32 = 10_000,
    save_every: u32 = 512,
    /// How long one frame may take to arrive, from its first byte.
    io_timeout_ms: u32 = 5_000,
    /// How long a connection that neither calls nor follows is kept.
    idle_timeout_ms: u32 = 10 * 60 * 1000,
    /// The most bytes waiting to be sent to one connection. A peer that lets more pile up is
    /// too slow: it is closed, and the others are never held up by it.
    out_queue_max: usize = 8 << 20,
    /// The most bytes of exports handed back as text that the engine holds, those still being
    /// sent to every connection together. It is also the longest answer a client takes
    /// (`api.answer_size_max`); a longer export is written to a file.
    export_text_max: usize = api.answer_size_max,
    /// For tests: stop as a crash would, right after this many inputs were flushed, before the
    /// last one's answer leaves and before its record lines are written.
    crash_after_flushes: ?u64 = null,
    /// The machine the engine's files and clocks are on (`core-and-its-loop-simulated`): the
    /// real one, or a simulated one for a test. Sockets are always the real machine's.
    ops: *const sys.Sys = &sys.real,
    /// Where the values of secrets are kept across restarts (`secret-values-v2`): the Mac's
    /// Keychain, which only `ravine-engine` gives, or, when null, a Keychain in the engine's memory
    /// that lives as long as it does. So no test ever reaches the Keychain of the Mac it runs on.
    keychain: ?*const io.keychain.Keychain = null,
    /// Set when `Ravine.app` launched this engine (`--managed-by-app`), allowing the app to stop
    /// it cleanly when idle on quit while leaving manually started engines alone.
    managed_by_app: bool = false,
};

pub const StartError = runtime.OpenError || error{ ListenFailed, OutOfMemory, OpenFailed };
pub const RunError = error{ WriteFailed, CountersExhausted, OutOfMemory, Crashed, WaitFailed, ClockFailed, DataDirectoryGone, ReadFailed };

/// The loop's counts. The loop alone writes them, and a test reads them from another thread
/// while the loop runs: each is an atomic value, so a plain read of one does not compile.
pub const Stats = struct {
    accepted: Count = .init(0),
    refused_peers: Count = .init(0),
    /// Bytes read from connections, all of them after their peer was checked.
    bytes_read: Count = .init(0),
    closed_bad_frames: Count = .init(0),
    closed_slow: Count = .init(0),
    closed_idle: Count = .init(0),
    /// Followers closed to make room for a newer one, past `followers_max`.
    closed_followers: Count = .init(0),
    /// Connections closed because the engine had no memory for them: their frames, when it took
    /// them, a read's answer, or bytes to send. Their clients connect again, send the read
    /// again, or follow again.
    closed_out_of_memory: Count = .init(0),
    /// Results of effects the engine answers itself that the sink had no place for. It keeps
    /// one for every operation under way, so this stays 0.
    results_refused: Count = .init(0),
    /// Newcomers refused with `engine_unreachable`: every place was taken by a connection
    /// owed answers, sending a frame or following, none of which is closed to make room.
    refused_full: Count = .init(0),
    /// Connections that could not be taken: the process had no descriptor left, or `accept`
    /// failed. Each pauses taking connections for `accept_pause_ms`.
    accepts_failed: Count = .init(0),
    /// Turns of the loop, each one wait: a loop that does not wait turns without end.
    turns: Count = .init(0),

    pub const Count = std.atomic.Value(u64);
    pub const Field = std.meta.FieldEnum(Stats);
    /// Every count at one time, each read atomically, as plain numbers.
    pub const Snapshot = std.EnumArray(Field, u64);

    fn add(stats: *Stats, comptime field: Field, n: u64) void {
        _ = @field(stats, @tagName(field)).fetchAdd(n, .release);
    }

    /// One count, read atomically from any thread.
    pub fn load(stats: *const Stats, comptime field: Field) u64 {
        return @field(stats, @tagName(field)).load(.acquire);
    }

    /// Every count, each read atomically from any thread.
    pub fn snapshot(stats: *const Stats) Snapshot {
        var out: Snapshot = undefined;
        inline for (comptime std.enums.values(Field)) |field| out.set(field, stats.load(field));
        return out;
    }
};

const Follow = struct { history: api.HistoryId, after: u64 };

const Conn = struct {
    fd: sys.Fd = -1,
    ready: bool = false,
    follow: ?Follow = null,
    /// The frame being read: its bytes so far, and how many it has in all once its header is in.
    in: ?*socket.FrameBuf = null,
    in_len: usize = 0,
    need: usize = api.header_size,
    /// When the frame being read began to arrive, or null between frames.
    frame_started_ns: ?u64 = null,
    /// When the connection last moved bytes, either way: a frame came in, or its peer took bytes
    /// sent to it.
    last_active_ns: u64 = 0,
    /// Bytes waiting to be sent, from `out_pos`.
    out: std.ArrayList(u8) = .empty,
    out_pos: usize = 0,
    /// The rest of an answer too long to wait in `out` at once.
    rest: ?Rest = null,
    /// The peer ended its side between two frames while answers were still waiting: nothing more
    /// is read, what is waiting is sent, and then the connection is closed.
    draining: bool = false,
    /// Whether the engine's record says who the peer is yet: read when it first registers or
    /// calls, never for a connection that only reads or follows.
    caller_recorded: bool = false,
    /// The nonce the connection's `welcome` gave, and the peer's audit token read before it was
    /// sent: every later message echoes the one and comes from the other.
    challenge: ?io.peer_auth.Challenge = null,
    /// The protocol version negotiated during `hello`; used to frame all replies/events on this
    /// connection and validated against every subsequent incoming frame.
    negotiated_version: u16 = api.version,

    /// An export's text, whose next chunk joins `out` only once the peer took those before it.
    /// Nothing more is read of the peer meanwhile, so no other answer comes between two chunks.
    const Rest = struct { text: []u8, session: u64, number: u64, index: u16, count: u16 };

    fn live(c: *const Conn) bool {
        return c.fd >= 0;
    }

    fn pending(c: *const Conn) usize {
        return c.out.items.len - c.out_pos;
    }
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    /// The machine the engine's files and clocks are on: `opts.ops`.
    ops: *const sys.Sys,
    /// The data, the state, the vault and the record, and the order every input goes through.
    rt: runtime.Runtime,
    sink: drivers.Sink = .{},
    wake: sys.Wake,
    listen_fd: sys.Fd,
    conns: [conns_max]Conn = @splat(.{}),
    /// `{data}/run/record.sock`, where the helpers send their computers' lines, which never
    /// reach the core.
    records: *record_server.Server,
    stop_requested: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},
    next_clock_ns: u64,
    /// The machine's awake time as the loop last read it: when a connection last moved bytes.
    now_ns: u64 = 0,
    /// The awake time up to which the loop listened to its peers, or left what it did instead out of
    /// their time (`leaveOutTurn`).
    listened_ns: u64 = 0,
    /// While set, the listening socket is not waited on, until this awake time: a connection
    /// that could not be taken stays waiting, and would wake the loop again at once.
    accept_paused_until: ?u64 = null,
    /// The last remove of an extension each session made that let its manifest go (`noteLetGo`).
    let_go: [core.limits.sessions]CallName = @splat(.{}),
    // Buffers, made once at start.
    out_buf: *socket.FrameBuf,
    read_request: *api.Read,
    reply: *api.ReplyBody,
    batch: *core.events.Batch,
    chunk: *api.StateChunk,
    projection: *core.projection.Projection,
    /// What the engine knows of each computer's record to answer reads of its checkpoints and
    /// receipts, by computer: made at the first such read, and kept up to the record's last line.
    indexes: std.AutoHashMapUnmanaged(u64, *receipt_index.Index) = .empty,
    /// Where the lines of each computer's opinions end in their file, by computer: noted as pages
    /// are read, so that the next one starts near its lines.
    opinion_places: std.AutoHashMapUnmanaged(u64, OpinionPlaces) = .empty,
    /// 1-block verified cache reused across sequential `record.query` pages.
    block_cache: recorder.BlockCache = .{},
    /// The rows of the diff each client asked for last, while pages of it are left to ask for.
    kept_diffs: [kept_diffs_max]?KeptDiff = @splat(null),
    /// The connection whose read is being answered.
    asking: ?*const Conn = null,
    /// The pages of diffs handed out, which orders those kept.
    diff_turns: u64 = 0,
    /// The extensions the engine holds: those Ravine ships, and those imported into its store,
    /// `<data>/extensions/`.
    registry: extensions.registry.Registry,
    /// The directory of the imported extensions, as the registry reads and writes it.
    disk_store: extensions.registry.DiskStore = .{},
    /// Why the store was not read at start, when it was not: the engine runs with the
    /// extensions it ships alone, and refuses imports and removals.
    store_refused: ?[]const u8 = null,
    /// The ports followers of protocol v8 are told nothing of.
    preview_ports: PreviewPorts = .{},

    /// Opens the data directory, loads and replays the state, and listens on the socket.
    pub fn start(gpa: std.mem.Allocator, opts: Options) StartError!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.opts = opts;
        self.ops = opts.ops;
        try self.rt.open(gpa, opts.ops, .{ .data = opts.data, .save_every = opts.save_every, .crash_after_flushes = opts.crash_after_flushes, .keychain = opts.keychain });
        errdefer self.rt.close(.crash);
        self.wake = try sys.Wake.init();
        errdefer self.wake.deinit();
        self.sink = .{};
        self.sink.wake = &self.wake;
        opts.driver.attach(&self.sink);
        errdefer opts.driver.attach(null);
        // The sink keeps the exits of the computers the engine holds from the start: a driver
        // that watches helpers from the view sees one gone before the loop's first turn.
        self.tellSinkLive();
        opts.driver.setView(self.engineView());
        errdefer opts.driver.setView(null);
        self.conns = @splat(.{});
        self.stop_requested = .init(false);
        self.stats = .{};
        self.next_clock_ns = 0;
        self.now_ns = 0;
        self.accept_paused_until = null;
        self.indexes = .empty;
        self.opinion_places = .empty;
        self.block_cache = .{};
        self.kept_diffs = @splat(null);
        self.asking = null;
        self.diff_turns = 0;
        self.preview_ports = .{};
        self.preview_ports.sync(self.rt.store.state);
        try self.loadExtensions();
        errdefer self.closeExtensions();

        self.out_buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.out_buf);
        self.read_request = try gpa.create(api.Read);
        errdefer gpa.destroy(self.read_request);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.batch = try gpa.create(core.events.Batch);
        errdefer gpa.destroy(self.batch);
        self.chunk = try gpa.create(api.StateChunk);
        errdefer gpa.destroy(self.chunk);
        self.projection = try gpa.create(core.projection.Projection);
        errdefer gpa.destroy(self.projection);

        var sock_buf: sys.PathBuf = undefined;
        const sock = self.rt.dir.socketPath(&sock_buf) catch |err| switch (err) {
            error.NameTooLong => return error.SocketPathTooLong,
        };
        self.listen_fd = socket.listen(sock) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
        };
        // An engine that does not start leaves no socket a caller would find and be refused on.
        errdefer socket.removeSocketFile(sock) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        errdefer socket.close(self.listen_fd);
        socket.setNonBlocking(self.listen_fd) catch |err| switch (err) {
            // A listening socket that waits would hold up the loop on every caller.
            error.NonBlockingFailed => return error.ListenFailed,
        };
        var record_buf: sys.PathBuf = undefined;
        const record_sock = self.rt.dir.recordSocketPath(&record_buf) catch |err| switch (err) {
            error.NameTooLong => return error.SocketPathTooLong,
        };
        self.records = record_server.Server.open(gpa, record_sock, self.recordTarget(), opts.io_timeout_ms, opts.idle_timeout_ms) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return self;
    }

    /// Stops the engine: a clean stop saves the state; a crash, for tests, leaves the log to
    /// replay. Either way every secret value is wiped.
    pub fn deinit(self: *Engine, how: enum { clean, crash }) void {
        self.opts.driver.setView(null);
        self.opts.driver.attach(null);
        for (&self.conns) |*c| self.closeConn(c);
        var sock_buf: sys.PathBuf = undefined;
        self.removeSocketFile(self.rt.dir.socketPath(&sock_buf));
        socket.close(self.listen_fd);
        self.records.close();
        self.removeSocketFile(self.rt.dir.recordSocketPath(&sock_buf));
        std.crypto.secureZero(u8, self.out_buf);
        std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        std.crypto.secureZero(u8, std.mem.asBytes(self.reply));
        self.dropIndexes();
        self.closeExtensions();
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.chunk);
        self.gpa.destroy(self.batch);
        self.gpa.destroy(self.reply);
        self.gpa.destroy(self.read_request);
        self.gpa.destroy(self.out_buf);
        self.wake.deinit();
        switch (how) {
            .clean => self.rt.close(.clean),
            .crash => self.rt.close(.crash),
        }
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Removes the socket file at `path`, one of the engine's own, as it stops. A socket file left
    /// behind is removed by the next start; failing here loses nothing. It is removed by path, so
    /// only while the data directory is still in place: once that was moved or removed, the path
    /// may hold another engine's socket.
    fn removeSocketFile(self: *const Engine, path: error{NameTooLong}![:0]const u8) void {
        const p = path catch |err| switch (err) {
            error.NameTooLong => return,
        };
        self.rt.dir.checkInPlace() catch |err| switch (err) {
            error.DataDirectoryGone, error.ReadFailed => return,
        };
        socket.removeSocketFile(p) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }

    /// What the record's server is given of the engine: each computer's counts, and the check
    /// of its peers.
    fn recordTarget(self: *Engine) record_server.Target {
        return .{ .ctx = self, .counts_fn = recordCounts, .allows_fn = recordAllows };
    }

    /// The counts of `computer`'s sources, for a computer the engine holds.
    fn recordCounts(ctx: *anyopaque, computer: u64) ?*record_server.Counts {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        const id: api.ComputerId = @fromBackingInt(computer);
        _ = indexOf(&self.rt.store.state.computers, id) orelse return null;
        const taken_up = !self.rt.recording.counts.contains(computer);
        const sc = self.rt.recording.countsFor(computer) catch |err| switch (err) {
            // Its record cannot be opened or read now: the source is closed, and comes again.
            else => return null,
        };
        if (taken_up) sc.counts.quietSince(self.now_ns);
        return &sc.counts;
    }

    fn recordAllows(ctx: *anyopaque, fd: sys.Fd) bool {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        return self.opts.peer_auth.allows(self.ops, fd);
    }

    /// The awake time `now` passed for every count open: a source silent past its interval gets
    /// a silence. The time a computer is paused is not counted, so pausing never fabricates
    /// silence gaps (`B20g`).
    fn tickCounts(self: *Engine, now: u64) void {
        const st = self.rt.store.state;
        var it = self.rt.recording.counts.iterator();
        while (it.next()) |kv| {
            const comp_id: core.ids.ComputerId = @fromBackingInt(kv.key_ptr.*);
            // A dropped computer's record ended with it, and `recordCounts` no longer gives it.
            const idx = indexOf(&st.computers, comp_id) orelse continue;
            switch (st.computers.items[idx].state) {
                .paused => {
                    kv.value_ptr.*.counts.quietSince(now);
                    continue;
                },
                .setting_up, .stopped, .starting, .running, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => {},
            }
            kv.value_ptr.*.counts.tick(now) catch |err| switch (err) {
                // The silence is written at the next tick.
                else => continue,
            };
            self.records.flushCounts(kv.key_ptr.*, now);
        }
    }

    /// What a driver may read of the engine while it is handed an effect, on this thread.
    fn engineView(self: *Engine) drivers.EngineView {
        return .{ .ctx = self, .state_fn = viewState, .secret_value_fn = viewSecret };
    }

    fn viewState(ctx: *anyopaque) *const core.State {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        return self.rt.store.state;
    }

    /// Copies the value the vault holds of `id` into `out`, the driver's to wipe.
    fn viewSecret(ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        const value = self.rt.vault.value(id) orelse return null;
        if (value.len > out.len) return null;
        @memcpy(out[0..value.len], value);
        return out[0..value.len];
    }

    /// Frees what the engine knows of each record and of its opinions: a read makes it again from
    /// the files.
    fn dropIndexes(self: *Engine) void {
        var it = self.indexes.valueIterator();
        while (it.next()) |index| {
            index.*.deinit(self.gpa);
            self.gpa.destroy(index.*);
        }
        self.indexes.deinit(self.gpa);
        self.indexes = .empty;
        var places = self.opinion_places.valueIterator();
        while (places.next()) |p| p.list.deinit(self.gpa);
        self.opinion_places.deinit(self.gpa);
        self.opinion_places = .empty;
        self.dropKeptDiffs();
        self.block_cache.deinit(self.gpa);
    }

    /// Asks the loop to stop. Any thread may call it.
    pub fn requestStop(self: *Engine) void {
        self.stop_requested.store(true, .release);
        self.wake.signal();
    }

    pub fn state(self: *const Engine) *const core.State {
        return self.rt.store.state;
    }

    fn ms(n: u32) u64 {
        return @as(u64, n) * std.time.ns_per_ms;
    }

    /// Reads the machine's awake clock, and keeps what it read as the loop's time.
    fn awake(self: *Engine) sys.ClockError!u64 {
        self.now_ns = try self.ops.awakeNs();
        return self.now_ns;
    }

    /// A turn of the loop shorter than this is no time a peer could have used.
    const long_turn_ns = 100 * std.time.ns_per_ms;

    /// Takes the time the loop spent at something else since it last listened out of what its peers
    /// and the sources are given: what they sent meanwhile waits in their sockets, where nobody
    /// looked, and one whose socket was full could send no more. One that is slow, or silent, is so
    /// while the loop listens. Keeps what it read of the clock as `awake` does.
    fn leaveOutTurn(self: *Engine) sys.ClockError!void {
        const now = try self.awake();
        const spent = now -| self.listened_ns;
        self.listened_ns = now;
        if (spent < long_turn_ns) return;
        for (&self.conns) |*c| {
            if (c.frame_started_ns) |*t| t.* +|= spent;
            c.last_active_ns +|= spent;
        }
        self.records.leaveOut(spent);
        for (self.rt.recording.counts.values()) |c| c.counts.leaveOut(spent);
    }

    /// Runs until `requestStop`, or until a write or the wait fails. Every socket is
    /// non-blocking: the loop waits only in `poll`, so no peer can hold up the others, the clock
    /// or the drivers.
    pub fn run(self: *Engine) RunError!void {
        // Effects still under way when the engine stopped are handed out again, after the sink
        // knows which computers the engine holds.
        self.tellSinkLive();
        for (self.rt.store.state.operations.constSlice()) |*op| self.issue(&op.effectRow());
        self.listened_ns = try self.awake();
        self.next_clock_ns = self.listened_ns + ms(self.opts.clock_interval_ms);
        var fds: [conns_max + 2 + record_server.conns_max + 1]socket.PollFd = undefined;
        var owners: [conns_max + 2]?usize = undefined;
        while (!self.stop_requested.load(.acquire)) {
            self.stats.add(.turns, 1);
            const more = try self.fromDrivers();
            try self.leaveOutTurn();
            try self.tickClock();
            try self.leaveOutTurn();
            const now = self.now_ns;
            self.expireConns(now);
            self.records.expire(now);
            if (self.accept_paused_until) |until| {
                if (now >= until) self.accept_paused_until = null;
            }

            fds[0] = .{ .fd = self.wake.read_fd, .events = socket.poll_in, .revents = 0 };
            // While taking connections is paused, the listening socket is waited on for
            // nothing: its slot stays, so the connections keep theirs.
            fds[1] = .{ .fd = self.listen_fd, .events = if (self.accept_paused_until == null) socket.poll_in else 0, .revents = 0 };
            owners[0] = null;
            owners[1] = null;
            var n: usize = 2;
            var wait_ns = self.next_clock_ns -| now;
            if (self.accept_paused_until) |until| wait_ns = @min(wait_ns, until -| now);
            for (&self.conns, 0..) |*c, i| {
                if (!c.live()) continue;
                // A peer that ended its side is readable for ever: only what it is owed is sent.
                // Nor is a peer read while the rest of an answer waits for it.
                const events: i16 = if (c.draining or c.rest != null) socket.poll_out else if (c.pending() > 0) socket.poll_in | socket.poll_out else socket.poll_in;
                fds[n] = .{ .fd = c.fd, .events = events, .revents = 0 };
                owners[n] = i;
                n += 1;
                wait_ns = @min(wait_ns, self.deadlineOf(c) -| now);
            }
            // The helpers' sockets come after the callers'.
            const callers_end = n;
            n += self.records.fillPoll(fds[n..]);
            if (self.records.deadline()) |d| wait_ns = @min(wait_ns, d -| now);
            // What a turn left of the drivers' has had its wake already.
            const timeout: i32 = if (more) 0 else @intCast(@min(wait_ns / std.time.ns_per_ms + 1, 60_000));
            // A wait that fails would fail again at once, for ever: the loop stops with its name
            // instead of turning without waiting. One a signal cut short finds nothing ready.
            _ = socket.pollMany(fds[0..n], timeout) catch |err| switch (err) {
                error.PollFailed => return error.WaitFailed,
            };
            // The wait may have lasted up to a minute. Bytes sent from here on, and those for
            // what the drivers hand in at the next turn's start, are stamped with the time after it.
            self.listened_ns = try self.awake();
            if (fds[0].revents != 0) self.wake.drain();
            if (fds[1].revents & socket.poll_in != 0) try self.acceptAll();
            self.records.onPoll(fds[callers_end..n], self.now_ns);
            for (fds[2..callers_end], owners[2..callers_end]) |pfd, owner| {
                if (self.stop_requested.load(.acquire)) break;
                if (pfd.revents == 0) continue;
                const c = &self.conns[owner.?];
                if (!c.live()) continue;
                if (pfd.revents & socket.poll_out != 0) self.flushOut(c);
                if (!c.live()) continue;
                if (c.draining or c.rest != null) {
                    // Nothing more is read of it. A peer gone both ways, or a socket in error,
                    // takes nothing more either.
                    if (pfd.revents & (socket.poll_hup | socket.poll_err) != 0) self.closeConn(c);
                    continue;
                }
                if (pfd.revents & socket.poll_readable != 0) try self.onReadable(c);
            }
        }
    }

    /// When `c` is due to be closed for taking too long: a frame begun and not finished, output
    /// stalled without the peer taking it, or a connection that neither calls nor follows.
    fn deadlineOf(self: *const Engine, c: *const Conn) u64 {
        if (c.frame_started_ns) |t| return t + ms(self.opts.io_timeout_ms);
        // A peer that ended its side, or takes nothing of what it is owed, is gone.
        if (c.draining or c.pending() > 0 or c.rest != null) return c.last_active_ns + ms(self.opts.io_timeout_ms);
        if (c.follow != null) return std.math.maxInt(u64);
        return c.last_active_ns + ms(self.opts.idle_timeout_ms);
    }

    fn expireConns(self: *Engine, now: u64) void {
        for (&self.conns) |*c| {
            if (!c.live() or now < self.deadlineOf(c)) continue;
            if (c.frame_started_ns != null) self.stats.add(.closed_bad_frames, 1) else self.stats.add(.closed_idle, 1);
            self.closeConn(c);
        }
    }

    /// The most connections taken, frames read from one connection, and results and observations
    /// of the drivers taken, in one turn of the loop: no peer, and no program in a computer,
    /// however busy, keeps the others, the clock or a stop waiting.
    const per_tick_max = 16;

    /// How long taking connections waits after one could not be taken.
    const accept_pause_ms = 100;

    fn acceptAll(self: *Engine) RunError!void {
        var n: usize = 0;
        while (n < per_tick_max) : (n += 1) {
            const taken = socket.acceptNext(self.listen_fd) catch |err| switch (err) {
                // The connection stays waiting, and the socket readable: taking connections
                // pauses, so the loop waits rather than turn without end. A connection closed
                // meanwhile frees a descriptor and ends the pause.
                error.TooManyOpen, error.AcceptFailed => {
                    self.stats.add(.accepts_failed, 1);
                    self.accept_paused_until = (try self.awake()) + ms(accept_pause_ms);
                    return;
                },
            };
            const fd = taken orelse return;
            try self.acceptOne(fd);
        }
    }

    fn acceptOne(self: *Engine, fd: sys.Fd) RunError!void {
        // The peer is checked before anything is read from it.
        if (!self.opts.peer_auth.allows(self.ops, fd)) {
            self.stats.add(.refused_peers, 1);
            socket.close(fd);
            return;
        }
        socket.setNonBlocking(fd) catch |err| switch (err) {
            // A connection that waits would hold up the loop: it is not taken.
            error.NonBlockingFailed => {
                self.stats.add(.accepts_failed, 1);
                socket.close(fd);
                return;
            },
        };
        switch (self.opts.origin) {
            .host => {},
            // In MVP nothing inside a computer may call: not a hello, a read, a follow, a
            // register or a request. The connection is told so and closed, unread.
            .computer => return self.turnAway(fd, .not_allowed),
        }
        // A clock that cannot be read stops the loop: the connection it was taking goes with it.
        errdefer socket.close(fd);
        const now = try self.awake();
        // Its frames' buffer before its place: a connection the engine has no memory for closes
        // no idle one to make room.
        const in = self.gpa.create(socket.FrameBuf) catch |err| switch (err) {
            // No memory for its frames: the connection is closed, and its caller tries again.
            error.OutOfMemory => {
                self.stats.add(.closed_out_of_memory, 1);
                socket.close(fd);
                return;
            },
        };
        const slot = self.freeSlot() orelse {
            // Every place is busy: the newcomer is told the engine cannot take it, and its
            // client tries again, rather than a busy peer losing what it is owed.
            self.gpa.destroy(in);
            self.stats.add(.refused_full, 1);
            return self.turnAway(fd, .engine_unreachable);
        };
        slot.* = .{ .fd = fd, .in = in, .last_active_ns = now };
        self.stats.add(.accepted, 1);
    }

    /// Tells a newcomer why it is not taken, when its socket has room for that, and closes it.
    fn turnAway(self: *Engine, fd: sys.Fd, code: api.ErrorCode) void {
        const body: api.ErrorMsg = .{ .code = code };
        const bytes = socket.encodeMessage(self.out_buf, .error_msg, 0, 0, &socket.no_nonce, &body);
        _ = socket.sendSome(fd, bytes) catch |err| switch (err) {
            error.SendFailed => 0,
        };
        socket.close(fd);
    }

    /// A free connection, or one closed to make room: idle connections never keep a caller out.
    /// Only a connection that loses nothing by its close goes, the one active least recently:
    /// never a follower, one in the middle of a frame, one owed answers, or one whose peer ended
    /// its side and is owed answers (`mvp-api-v3`). With none, there is no room.
    fn freeSlot(self: *Engine) ?*Conn {
        var idlest: ?*Conn = null;
        for (&self.conns) |*c| {
            if (!c.live()) return c;
            if (c.follow != null or c.frame_started_ns != null) continue;
            if (lossOfClosing(c) > 0) continue;
            if (idlest) |best| if (c.last_active_ns >= best.last_active_ns) continue;
            idlest = c;
        }
        const c = idlest orelse return null;
        self.stats.add(.closed_idle, 1);
        self.closeConn(c);
        return c;
    }

    /// What closing `c` loses. 0: it is owed nothing and nothing from its peer waits to be read.
    /// 1: it is owed answers, or frames from its peer wait to be read: a client asks for them
    /// again. 2: its peer ended its side and is still owed answers: it cannot ask again, and a
    /// peer that stops taking them is closed by its own deadline.
    fn lossOfClosing(c: *const Conn) u2 {
        if (c.draining) return 2;
        if (c.pending() > 0 or socket.bytesWaiting(c.fd) > 0) return 1;
        return 0;
    }

    fn closeConn(self: *Engine, c: *Conn) void {
        self.dropKeptDiff(c);
        if (c.fd >= 0) {
            socket.close(c.fd);
            // A descriptor is free again: a connection waiting to be taken may be.
            self.accept_paused_until = null;
        }
        if (c.in) |b| {
            std.crypto.secureZero(u8, b);
            self.gpa.destroy(b);
        }
        std.crypto.secureZero(u8, c.out.items);
        c.out.deinit(self.gpa);
        self.dropRest(c);
        c.* = .{};
    }

    fn dropRest(self: *Engine, c: *Conn) void {
        const rest = c.rest orelse return;
        std.crypto.secureZero(u8, rest.text);
        self.gpa.free(rest.text);
        c.rest = null;
    }

    /// Queues the bytes of one message for `c` and sends what the socket takes now. A peer that
    /// lets too much pile up is closed.
    fn queue(self: *Engine, c: *Conn, bytes: []const u8) void {
        self.enqueue(c, bytes);
        if (c.live()) self.flushOut(c);
    }

    fn enqueue(self: *Engine, c: *Conn, bytes: []const u8) void {
        if (!c.live()) return;
        const was_idle_out = c.pending() == 0 and c.rest == null;
        if (c.pending() + bytes.len > self.opts.out_queue_max) {
            self.stats.add(.closed_slow, 1);
            return self.closeConn(c);
        }
        c.out.appendSlice(self.gpa, bytes) catch |err| switch (err) {
            // Not a slow peer: the engine had no memory for its bytes.
            error.OutOfMemory => return self.closeOutOfMemory(c),
        };
        if (was_idle_out and self.now_ns > c.last_active_ns) c.last_active_ns = self.now_ns;
    }

    /// Sends what waits for `c`, and the rest of a long answer as the peer takes it.
    fn flushOut(self: *Engine, c: *Conn) void {
        while (true) {
            self.sendWaiting(c);
            if (!c.live() or c.pending() > 0 or c.rest == null) return;
            self.enqueueNextChunk(c);
        }
    }

    /// Puts the next chunk of the rest of `c`'s answer in its queue, and lets the text go with
    /// the last one.
    fn enqueueNextChunk(self: *Engine, c: *Conn) void {
        const rest = if (c.rest) |*x| x else return;
        const from = @as(usize, rest.index) * chunk_size;
        const bytes = api.ChunkBytes.init(rest.text[from..@min(rest.text.len, from + chunk_size)]) catch |err| switch (err) {
            error.TooLong => return self.closeConn(c),
        };
        self.reply.* = .{ .read = .{ .receipts_export = .{ .text = .{ .index = rest.index, .count = rest.count, .bytes = bytes } } } };
        const message = self.encodeReply(c, rest.session, rest.number) orelse return self.closeConn(c);
        rest.index += 1;
        if (rest.index == rest.count) self.dropRest(c);
        self.enqueue(c, message);
    }

    fn sendWaiting(self: *Engine, c: *Conn) void {
        while (c.pending() > 0) {
            const sent = socket.sendSome(c.fd, c.out.items[c.out_pos..]) catch |err| switch (err) {
                error.SendFailed => return self.closeConn(c),
            };
            if (sent == 0) break;
            c.out_pos += sent;
            // The socket's buffer took bytes: the connection is active. That is not proof its
            // peer read them, only that its buffer had room; a peer that stopped reading fills
            // it, and from then on is active no more.
            c.last_active_ns = self.now_ns;
        }
        if (c.pending() == 0) {
            c.out.clearRetainingCapacity();
            c.out_pos = 0;
            // A peer that ended its side has had all it was owed.
            if (c.draining and c.rest == null) self.closeConn(c);
        } else if (c.out_pos >= 4096 or c.out_pos * 2 >= c.out.items.len) {
            // What was sent is dropped from the front, so a follower that always has bytes
            // waiting holds only those, never everything it was ever sent.
            const rest = c.out.items.len - c.out_pos;
            std.mem.copyForwards(u8, c.out.items[0..rest], c.out.items[c.out_pos..]);
            std.crypto.secureZero(u8, c.out.items[rest..]);
            c.out.shrinkRetainingCapacity(rest);
            c.out_pos = 0;
        }
    }

    fn send(self: *Engine, c: *Conn, comptime kind: api.Kind, session: u64, number: u64, value: *const api.Body(kind)) void {
        self.queue(c, socket.encodeMessageVersioned(self.out_buf, c.negotiated_version, kind, session, number, &socket.no_nonce, value));
    }

    /// Tells the peer why it is being closed, and closes it.
    fn closeWith(self: *Engine, c: *Conn, code: api.ErrorCode) void {
        const body: api.ErrorMsg = .{ .code = code };
        self.send(c, .error_msg, 0, 0, &body);
        if (c.live()) self.flushOut(c);
        self.closeConn(c);
    }

    /// Reads what `c` sent, without waiting, and acts on each whole frame, up to `per_tick_max`
    /// frames; the rest waits for the next turn of the loop, still in the socket.
    fn onReadable(self: *Engine, c: *Conn) RunError!void {
        var frames: usize = 0;
        while (c.live() and c.rest == null and frames < per_tick_max and !self.stop_requested.load(.acquire)) {
            const buf = c.in.?;
            const got = socket.recvSome(c.fd, buf[c.in_len..c.need]) catch |err| switch (err) {
                error.RecvFailed => {
                    wipeFrame(c);
                    return self.closeConn(c);
                },
            };
            const n = got orelse return;
            if (n == 0) {
                // The peer ended its side. Discard any partial frame and drain replies owed
                // for complete requests. The peer follows no more.
                const mid_frame = c.in_len > 0;
                if (mid_frame) self.stats.add(.closed_bad_frames, 1);
                wipeFrame(c);
                if (c.pending() > 0) {
                    c.draining = true;
                    c.follow = null;
                    return;
                }
                return self.closeConn(c);
            }
            self.stats.add(.bytes_read, n);
            const now = try self.awake();
            if (c.in_len == 0) c.frame_started_ns = now;
            c.in_len += n;
            c.last_active_ns = now;
            if (c.in_len < c.need) continue;
            if (c.need == api.header_size) {
                const header = api.decodeHeader(buf[0..api.header_size]) catch |err| {
                    self.stats.add(.closed_bad_frames, 1);
                    wipeFrame(c);
                    return switch (api.headerVerdict(err)) {
                        .close => self.closeConn(c),
                        .refuse => |code| self.closeWith(c, code),
                    };
                };
                c.need = api.header_size + header.body_size;
                if (c.in_len < c.need) continue;
            }
            try self.onFrame(c);
            frames += 1;
        }
    }

    fn wipeFrame(c: *Conn) void {
        if (c.in) |b| std.crypto.secureZero(u8, b[0..c.in_len]);
        c.in_len = 0;
        c.need = api.header_size;
        c.frame_started_ns = null;
    }

    /// Acts on the whole frame in `c.in`, then wipes it: a frame can hold a secret's value.
    fn onFrame(self: *Engine, c: *Conn) RunError!void {
        defer if (c.live()) wipeFrame(c);
        const buf = c.in.?;
        const header = api.decodeHeader(buf[0..api.header_size]) catch |err| switch (api.headerVerdict(err)) {
            .close => return self.closeConn(c),
            .refuse => |code| return self.closeWith(c, code),
        };
        const msg: socket.Message = .{ .header = header, .body = buf[api.header_size..c.need] };
        api.checkFrameSum(header, msg.body.len, io.crc32c.of(msg.body)) catch |err| {
            self.stats.add(.closed_bad_frames, 1);
            std.crypto.secureZero(u8, buf[0..c.in_len]);
            return switch (api.frameVerdict(err)) {
                .close => self.closeConn(c),
                .refuse => |code| self.closeWith(c, code),
            };
        };
        if (!c.ready) return self.hello(c, &msg);
        // Every message after the welcome echoes its nonce, from the peer the welcome was sent
        // to: the token read again now is the one read before it (`who-can-call-the-engine-v2`).
        const challenge = c.challenge orelse return self.closeWith(c, .unauthenticated);
        if (!challenge.accepts(&msg.header.nonce, self.opts.peer_auth.token(c.fd))) {
            self.stats.add(.refused_peers, 1);
            return self.closeWith(c, .unauthenticated);
        }
        if (msg.header.version != c.negotiated_version) return self.closeWith(c, .version_unsupported);
        switch (msg.header.kind) {
            .register, .request => try self.call(c, &msg),
            .read => self.read(c, &msg),
            .follow => self.startFollow(c, &msg),
            .stop_engine => self.stopEngine(c, &msg),
            .hello, .welcome, .registered, .reply, .state, .events, .resync, .error_msg => self.closeWith(c, .invalid_input),
        }
    }

    /// Handles an authenticated `stop_engine` request atomically on the event loop thread:
    /// checks pinned history, `--managed-by-app` ownership when requested, and idle state when
    /// `force` is false, flushes the reply, and stops the loop before any later frame runs.
    fn stopEngine(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var req: api.EngineStop = undefined;
        api.decodeAll(api.EngineStop, msg.body, &req) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.stopEngineRefused(c, msg, .invalid_input),
        };
        if (req.history != self.rt.store.state.history) return self.stopEngineRefused(c, msg, .session_evicted);
        if (req.app_managed_only and !self.opts.managed_by_app) return self.stopEngineRefused(c, msg, .not_allowed);
        if (!req.force) {
            const st = self.rt.store.state;
            for (st.computers.constSlice()) |*row| {
                switch (row.state) {
                    .stopped => {},
                    .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {
                        return self.stopEngineRefused(c, msg, .computer_running);
                    },
                }
            }
            if (st.operations.len > 0) return self.stopEngineRefused(c, msg, .operation_under_way);
        }
        self.reply.* = .{ .stop_engine = .stopping };
        self.sendReply(c, msg);
        if (c.live()) self.flushOut(c);
        self.requestStop();
    }

    fn stopEngineRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .stop_engine = .{ .refused = code } };
        self.sendReply(c, msg);
    }

    fn hello(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var h: api.Hello = undefined;
        switch (msg.header.kind) {
            .hello => {},
            .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => return self.closeWith(c, .invalid_input),
        }
        socket.decodeBody(.hello, msg, &h) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.closeWith(c, .invalid_input),
        };
        const chosen = api.negotiateVersion(h.versions.constSlice()) orelse return self.closeWith(c, .version_unsupported);
        c.negotiated_version = chosen;
        // The peer's token is read before the nonce is sent; a peer the kernel gives no token
        // of is not welcomed.
        const token = self.opts.peer_auth.token(c.fd) orelse {
            self.stats.add(.refused_peers, 1);
            return self.closeWith(c, .unauthenticated);
        };
        c.challenge = io.peer_auth.Challenge.begin(self.ops, token) catch |err| switch (err) {
            // No nonce without the system's random bytes: the peer is not welcomed.
            error.EntropyFailed => return self.closeWith(c, .engine_unreachable),
        };
        const w: api.Welcome = .{
            .version = chosen,
            .history = self.rt.store.state.history,
            .last_event = self.rt.store.state.lastEvent(),
            .nonce = if (c.challenge) |ch| ch.nonce else return,
        };
        self.send(c, .welcome, 0, 0, &w);
        c.ready = true;
    }

    // -----------------------------------------------------------------------------------------
    // Extensions (`importing-an-extension`, `import-then-install`)
    // -----------------------------------------------------------------------------------------

    /// Reads the extensions Ravine ships, then those imported into `<data>/extensions/`. A store
    /// that cannot be opened or read is left out whole: the engine starts with the extensions it
    /// ships alone, says why in `extensions.list`, and refuses imports and removals until it
    /// starts again with a store it reads. The store is the engine's own, on the disk of the
    /// machine it runs on, whatever machine its options give the rest of its files.
    fn loadExtensions(self: *Engine) error{OutOfMemory}!void {
        self.registry = .init(self.gpa);
        self.store_refused = null;
        self.disk_store = .{};
        errdefer self.closeExtensions();
        self.registry.loadShipped() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The shipped manifests are embedded and read by their own tests: one refused is a
            // build that ships a broken extension, and the engine starts without them.
            else => |e| {
                self.store_refused = @errorName(e);
                return;
            },
        };
        var path_buf: sys.PathBuf = undefined;
        const path = self.rt.dir.sub(&path_buf, "extensions") catch |err| switch (err) {
            error.NameTooLong => {
                self.store_refused = @errorName(err);
                return;
            },
        };
        self.disk_store.open(self.gpa, path) catch |err| {
            self.store_refused = @errorName(err);
            return;
        };
        self.registry.store = self.disk_store.store();
        self.registry.loadStore() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| {
                self.store_refused = @errorName(e);
                self.registry.store = null;
            },
        };
    }

    fn closeExtensions(self: *Engine) void {
        self.registry.deinit();
        self.disk_store.close();
    }

    /// The policy of `computer` as the extensions' plans read it: its hosts, the hosts it reads,
    /// and the rules extensions brought, each with the digest of its manifest's rule when it is
    /// still that rule.
    fn policyFor(self: *Engine, arena: std.mem.Allocator, computer: *const api.ComputerRow) error{OutOfMemory}!extensions.registry.Policy {
        const st = self.rt.store.state;
        const hosts = try arena.alloc([]const u8, computer.hosts.len);
        for (computer.hosts.constSlice(), hosts) |*h, *out| out.* = h.slice();
        const read_hosts = try arena.alloc([]const u8, computer.read_hosts.len);
        for (computer.read_hosts.constSlice(), read_hosts) |*h, *out| out.* = h.slice();
        const ports = try arena.alloc(u16, computer.services.len);
        for (computer.services.constSlice(), ports) |*g, *out| out.* = g.port;
        var rules: std.ArrayList(extensions.registry.RuleRef) = .empty;
        for (st.rules.constSlice()) |*row| {
            if (row.computer != computer.id or row.rule.extension.len == 0) continue;
            var digest: [32]u8 = @splat(0);
            if (self.registry.find(row.rule.extension.slice())) |entry| for (entry.manifest.rules) |r| {
                if (!std.mem.eql(u8, r.id, row.rule.id.slice())) continue;
                const as_held = ruleOfManifest(entry.manifest.id, &r) orelse break;
                if (as_held.eql(&row.rule)) digest = r.digest;
            };
            try rules.append(arena, .{
                .extension = row.rule.extension.slice(),
                .rule = row.rule.id.slice(),
                .action = switch (row.rule.action) {
                    .allow => .allow,
                    .hold => .hold,
                    .deny => .deny,
                },
                .digest = digest,
            });
        }
        return .{ .hosts = hosts, .read = read_hosts, .rules = rules.items, .services = ports };
    }

    /// What the engine stages for an install or an enable of `id` on `computer`, shown as
    /// `shown`: each host, read host and rule the plan adds, or the refusal the call gets before
    /// the core sees it.
    fn partsOf(self: *Engine, arena: std.mem.Allocator, computer: *const api.ComputerRow, id: []const u8, shown: [32]u8, out: *[core.limits.extension_items]core.input.ExtensionItem) error{OutOfMemory}!union(enum) { parts: usize, refused: api.ErrorCode } {
        const policy = try self.policyFor(arena, computer);
        var plan = self.registry.planEnable(arena, id, shown, policy) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotImported => return .{ .refused = .unknown_extension },
            error.ChangedSinceShown => return .{ .refused = .changed_since_shown },
            else => return .{ .refused = .invalid_input },
        };
        defer plan.deinit();
        const total = plan.hosts_to_allow.len + plan.hosts_to_read.len + plan.rules_to_add.len;
        if (total > out.len) return .{ .refused = .table_full };
        var n: usize = 0;
        for (plan.hosts_to_allow) |h| {
            out[n] = .{ .host = api.Host.init(h) catch return .{ .refused = .invalid_input } };
            n += 1;
        }
        for (plan.hosts_to_read) |h| {
            out[n] = .{ .read_host = api.Host.init(h) catch return .{ .refused = .invalid_input } };
            n += 1;
        }
        for (plan.rules_to_add) |*r| {
            // A rule the boundary cannot hold as the manifest says is refused whole: nothing of
            // the extension is installed in part.
            const rule = ruleOfManifest(id, r) orelse return .{ .refused = .invalid_input };
            core.input.checkExtensionRule(&rule) catch return .{ .refused = .invalid_input };
            out[n] = .{ .rule = rule };
            n += 1;
        }
        // Text a part brings enters the state, the log and the record as it is.
        for (out[0..n]) |*item| {
            if (inputs.partHoldsSecret(&self.rt.vault, item)) return .{ .refused = .invalid_input };
        }
        return .{ .parts = n };
    }

    /// An install, an enable or a remove of an extension, which the engine prepares before the
    /// core sees it: an install or an enable has its parts staged, each an input of its own, then
    /// the call sealed with their count; a remove lets the manifest go from the store once the
    /// core accepted it. A repeat goes to the core as it is, for the reply it gave first. Returns
    /// false for any other call.
    fn extensionCall(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!bool {
        // Only the group's number is read first, so no other call is decoded here.
        const group_at = @sizeOf(api.HistoryId);
        if (msg.body.len <= group_at) return false;
        const group = std.enums.fromInt(api.Group, msg.body[group_at]) orelse return false;
        switch (group) {
            .extensions => {},
            .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .record, .receipts, .panels => return false,
        }
        api.checkFrameSum(msg.header, msg.body.len, io.crc32c.of(msg.body)) catch return false;
        var req: api.Request = undefined;
        api.decodeAll(api.Request, msg.body, &req) catch return false;
        const call_value = switch (req.call) {
            .extensions => |e| e,
            .computers, .network, .secrets, .checkpoints, .links, .ports => return false,
        };
        switch (call_value) {
            .install, .enable => |*a| try self.extensionInstall(c, msg, req.history, a),
            .remove => |*r| try self.extensionRemove(c, msg, req.history, &r.id),
            .disable => return false,
        }
        return true;
    }

    /// Whether the core has not answered `msg` yet, a request of history `history`.
    fn isFresh(self: *const Engine, msg: *const socket.Message, history: api.HistoryId) bool {
        const st = self.rt.store.state;
        return history == st.history and freshNumber(st, msg.header.session, msg.header.number);
    }

    /// Stages what the manifest the caller was shown installs on its computer, then hands the
    /// call to the core with how many parts it staged. A repeat, or a call about a computer the
    /// state does not hold, stages nothing: the core answers it, or refuses it by name.
    fn extensionInstall(self: *Engine, c: *Conn, msg: *const socket.Message, history: api.HistoryId, a: anytype) RunError!void {
        const st = self.rt.store.state;
        const n: u16 = if (!self.isFresh(msg, history)) 0 else n: {
            const entry = self.registry.find(a.id.slice()) orelse return self.callRefused(c, msg, .unknown_extension);
            if (!std.mem.eql(u8, &entry.manifest.digest, &a.shown_digest)) return self.callRefused(c, msg, .changed_since_shown);
            const at = indexOf(&st.computers, a.computer) orelse break :n 0;
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            var items: [core.limits.extension_items]core.input.ExtensionItem = undefined;
            const made = self.partsOf(arena_state.allocator(), &st.computers.items[at], a.id.slice(), a.shown_digest, &items) catch |err| switch (err) {
                error.OutOfMemory => return self.closeOutOfMemory(c),
            };
            const total: u16 = switch (made) {
                .parts => |total| @intCast(total),
                .refused => |code| return self.callRefused(c, msg, code),
            };
            for (items[0..total], 0..) |item, i| {
                const part: core.input.ExtensionPart = .{ .computer = a.computer, .id = a.id, .digest = a.shown_digest, .index = @intCast(i), .total = total, .item = item };
                try self.rt.stage(&part, DriverSink{ .engine = self });
            }
            break :n total;
        };
        try self.handToCore(c, msg, n, CallSink{ .engine = self, .c = c, .msg = msg });
    }

    fn extensionRemove(self: *Engine, c: *Conn, msg: *const socket.Message, history: api.HistoryId, id: *const api.ExtensionId) RunError!void {
        if (self.isFresh(msg, history)) {
            const found = self.registry.find(id.slice());
            if (found) |entry| switch (entry.origin) {
                .shipped => return self.callRefused(c, msg, .shipped_with_ravine),
                .imported => {},
            };
            // While the imports cannot be read, which of them are there is not known, and none is
            // let go.
            if (self.store_refused != null) return self.callRefused(c, msg, .write_failed);
            if (found == null and !installedAnywhere(self.rt.store.state, id)) {
                // An extension the engine holds no manifest of, whose rows the state still
                // holds, left the store by hand: the core takes its rows out, or refuses
                // while one is enabled, and there is no manifest to let go.
                return self.callRefused(c, msg, .unknown_extension);
            }
        }
        const sink: CallSink = .{ .engine = self, .c = c, .msg = msg };
        // A repeat of a remove that was carried out whole lets nothing go: what the store holds under
        // that name now was imported since.
        if (self.hasLetGo(msg)) return self.handToCore(c, msg, 0, sink);
        try self.handToCore(c, msg, 0, RemoveSink{ .call = sink, .id = id.* });
    }

    /// A call by its session and its number in it. No session is numbered 0.
    const CallName = struct { session: u64 = 0, number: u64 = 0 };

    fn hasLetGo(self: *const Engine, msg: *const socket.Message) bool {
        for (self.let_go) |n| if (n.session == msg.header.session and n.number == msg.header.number) return true;
        return false;
    }

    /// Notes that the remove `msg` let its manifest go. A session's last call alone is ever
    /// repeated, so each session has one place, and one that is over gives its place back.
    fn noteLetGo(self: *Engine, msg: *const socket.Message) void {
        const place = for (&self.let_go) |*n| {
            if (n.session == msg.header.session) break n;
        } else for (&self.let_go) |*n| {
            if (indexOf(&self.rt.store.state.sessions, @as(api.SessionId, @fromBackingInt(n.session))) == null) break n;
        } else return;
        place.* = .{ .session = msg.header.session, .number = msg.header.number };
    }

    /// A remove's answer: once the core accepted it, the manifest leaves the store, and so the
    /// registry. A store that fails to let it go answers `write_failed`: the extension stays
    /// imported, installed nowhere, and the same remove sent again lets it go. One whose file left
    /// the store, though its directory was not synced, is removed: the registry let it go too.
    const RemoveSink = struct {
        call: CallSink,
        id: api.ExtensionId,

        pub fn applied(_: RemoveSink, _: *const core.State) void {}

        pub fn answer(s: RemoveSink, a: runtime.Answer) void {
            switch (a) {
                .reply => |reply| switch (reply) {
                    .accepted => |acc| switch (acc) {
                        .extension_removed => {
                            s.call.engine.letGo(s.id.slice()) catch return s.call.answer(.{ .reply = .{ .refused = .write_failed } });
                            s.call.engine.noteLetGo(s.call.msg);
                        },
                        .unchanged, .op, .computer, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .ports_granted, .ports_revoked => {},
                    },
                    .refused => {},
                },
                .refused, .registered => {},
            }
            s.call.answer(a);
        }

        pub fn publish(s: RemoveSink, outputs: *const core.Outputs) void {
            s.call.publish(outputs);
        }
    };

    /// Lets an imported extension the core no longer holds anywhere go from the store and the
    /// registry. One already gone is let go.
    fn letGo(self: *Engine, id: []const u8) error{StoreFailed}!void {
        const entry = self.registry.find(id) orelse return;
        switch (entry.origin) {
            .shipped => return,
            .imported => {},
        }
        if (self.store_refused != null) return error.StoreFailed;
        self.registry.remove(id) catch |err| switch (err) {
            error.RemovedWithoutSync => {},
            else => return error.StoreFailed,
        };
    }

    /// `extensions.import`: the manifest is read, held to every rule of the manifest, and kept in
    /// the store; no computer and no policy changes (`importing-changes-nothing`).
    fn extensionImport(self: *Engine, q: *const api.ExtensionImport) error{OutOfMemory}!Answered {
        const bytes = q.manifest.checkedSlice() orelse return self.refuse(.invalid_input);
        if (self.store_refused != null) return self.importRefused(.write_failed, "", "");
        if (try extensions.refusal.checkInlinePanels(self.registry.gpa, bytes)) |refused| {
            return self.importRefused(.manifest_refused, refused.reason, refused.field());
        }
        var diag: extensions.manifest.Diagnostic = .{};
        const entry = self.registry.importManifest(bytes, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AlreadyImported => return self.importRefused(.already_imported, "alreadyImported", "id"),
            error.ShippedWithRavine => return self.importRefused(.shipped_with_ravine, "shippedWithRavine", "id"),
            error.RegistryFull => return self.importRefused(.table_full, "registryFull", ""),
            error.TooLarge, error.NotJson, error.DuplicateKey, error.UnknownField, error.MissingField, error.WrongType => |e| return self.importRefused(.manifest_refused, extensions.manifest.reasonName(e), diag.field()),
            error.BadVersion, error.UnsupportedKind, error.BadId, error.BadText, error.BadHost, error.HostNotListed, error.BadPort, error.ServiceNotListed => |e| return self.importRefused(.manifest_refused, extensions.manifest.reasonName(e), diag.field()),
            error.BadEnvVar, error.BadPlace, error.BadPrefix, error.BadAction, error.BadAsk, error.BadRule, error.BadPath => |e| return self.importRefused(.manifest_refused, extensions.manifest.reasonName(e), diag.field()),
            error.BadPanel, error.UnknownTool, error.TooMany, error.DuplicateEntry => |e| return self.importRefused(.manifest_refused, extensions.manifest.reasonName(e), diag.field()),
            // Its file is in the store, though its directory was not synced, and the registry
            // holds it, the last it took in: imported, as an import sent again would say.
            error.ImportedWithoutSync => &self.registry.list()[self.registry.list().len - 1],
            // The store could not keep it: written nowhere it stays.
            else => return self.importRefused(.write_failed, @errorName(err), ""),
        };
        self.reply.* = .{ .read = .{ .extensions_import = .{ .imported = .{
            .id = api.ExtensionId.init(entry.manifest.id) catch return self.refuse(.invalid_input),
            .digest = entry.manifest.digest,
        } } } };
        return .reply;
    }

    fn importRefused(self: *Engine, code: api.ErrorCode, reason: []const u8, field: []const u8) Answered {
        self.reply.* = .{ .read = .{ .extensions_import = .{ .refused = .{
            .code = code,
            .reason = api.ManifestReason.init(reason[0..@min(reason.len, api.ManifestReason.capacity)]) catch .{},
            .field = api.ManifestField.init(field[0..@min(field.len, api.ManifestField.capacity)]) catch .{},
        } } } };
        return .reply;
    }

    /// `extensions.list`: every extension the engine holds, shipped and imported, with what its
    /// manifest brings and where it is installed; and the rows of an extension it no longer holds.
    fn extensionList(self: *Engine) error{OutOfMemory}!Answered {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        self.writeExtensionList(&out.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        return .{ .chunks = .{ .bytes = try out.toOwnedSlice(), .kind = .extensions_list } };
    }

    fn writeExtensionList(self: *Engine, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const st = self.rt.store.state;
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try s.objectField("store");
        try s.beginObject();
        try panels.writeObjectFields(&s, .{ .loaded = self.store_refused == null, .refused = self.store_refused });
        try s.endObject();
        try s.objectField("extensions");
        try s.beginArray();
        for (self.registry.list()) |*entry| {
            const m = &entry.manifest;
            try s.beginObject();
            try panels.writeObjectFields(&s, .{
                .id = m.id,
                .origin = @tagName(entry.origin),
                .name = m.name,
                .about = if (m.about.len == 0) @as(?[]const u8, null) else m.about,
                .digest = &extensions.manifest.digestHex(m.digest),
            });
            try s.objectField("grants");
            try s.beginWriteRaw();
            try m.grants().writeJson(s.writer);
            s.endWriteRaw();
            try s.objectField("installations");
            try writeInstallations(&s, st, m.id);
            try s.endObject();
        }
        // Rows of an extension the engine no longer holds: its manifest left the store by hand.
        for (st.extensions.constSlice(), 0..) |*row, i| {
            if (self.registry.find(row.id.slice()) != null) continue;
            const first = for (st.extensions.constSlice()[0..i]) |*earlier| {
                if (earlier.id.eql(&row.id)) break false;
            } else true;
            if (!first) continue;
            try s.beginObject();
            try panels.writeObjectFields(&s, .{ .id = row.id.slice(), .origin = "missing" });
            try s.objectField("installations");
            try writeInstallations(&s, st, row.id.slice());
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
    }

    /// `extensions.inspect`: the manifest as it was read, its grants as JSON and as the lines a
    /// person reads, its digest, the files it is made of, and, with a computer, what installing or
    /// enabling it there would change.
    fn extensionInspect(self: *Engine, q: *const api.ExtensionInspect) error{OutOfMemory}!Answered {
        const id = q.id.checkedSlice() orelse return self.refuse(.invalid_input);
        const entry = self.registry.find(id) orelse return self.refuse(.unknown_extension);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var plan: ?extensions.registry.EnablePlan = null;
        defer if (plan) |*p| p.deinit();
        var row: ?*const api.ExtensionRow = null;
        if (q.computer) |computer| {
            const st = self.rt.store.state;
            const at = indexOf(&st.computers, computer) orelse return self.refuse(.unknown_computer);
            const policy = try self.policyFor(arena, &st.computers.items[at]);
            plan = self.registry.planEnable(arena, id, entry.manifest.digest, policy) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.refuse(.invalid_input),
            };
            for (st.extensions.constSlice()) |*r| {
                if (r.computer == computer and r.id.eql(&q.id)) row = r;
            }
        }
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        writeInspect(&out.writer, self.gpa, entry, q.computer, row, if (plan) |*p| p else null) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        return .{ .chunks = .{ .bytes = try out.toOwnedSlice(), .kind = .extensions_inspect } };
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// A register or a mutating request: the runtime seals, validates, guards and applies it,
    /// and answers the caller only once it is durable.
    fn call(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        // Who calls is in the record before the first input of the connection is.
        if (!c.caller_recorded) {
            const wall = self.ops.wallNs() catch |err| switch (err) {
                error.ClockFailed => return error.ClockFailed,
            };
            var caller: io.peer_auth.Identity = undefined;
            if (self.opts.peer_auth.test_identity) |id| caller = id.* else self.ops.peerIdentity(c.fd, &caller);
            self.rt.recording.recordCaller(wall, msg.header.session, &caller) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                // No memory to write who calls: the call is not taken, and its client tries
                // again.
                error.OutOfMemory => return self.closeOutOfMemory(c),
            };
            c.caller_recorded = true;
        }
        const is_request = switch (msg.header.kind) {
            .request => true,
            .register, .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => false,
        };
        if (is_request and c.negotiated_version == 8 and requestIsV9Only(msg.body)) {
            return self.callRefused(c, msg, .version_unsupported);
        }
        if (is_request and try self.extensionCall(c, msg)) return;
        try self.handToCore(c, msg, 0, CallSink{ .engine = self, .c = c, .msg = msg });
    }

    /// Hands a call to the runtime, with how many parts were staged for it. A call there was no
    /// memory to check closes its connection, as a read there was none to answer does, and one a
    /// record that does not read keeps from being checked is refused as a read of it is.
    fn handToCore(self: *Engine, c: *Conn, msg: *const socket.Message, staged: u16, sink: anytype) RunError!void {
        self.rt.callStaged(self.opts.origin, msg.header, msg.body, staged, sink) catch |err| switch (err) {
            error.CallNotTaken => self.closeOutOfMemory(c),
            error.RecordUnreadable => self.callRefused(c, msg, .log_damaged),
            error.WriteFailed, error.CountersExhausted, error.OutOfMemory, error.Crashed, error.DataDirectoryGone, error.ReadFailed => |e| return e,
        };
    }

    /// Whether a raw encoded `api.Request` body names a v9-only mutation (`ports.grant`,
    /// `ports.revoke`, or `ports.open` with `.preview`).
    fn requestIsV9Only(body: []const u8) bool {
        // `api.Request` is `history: u128` (16 bytes), `group: u8` (byte 16), `action: u8` (byte 17).
        if (body.len < 18) return false;
        const group = std.enums.fromInt(api.Group, body[16]) orelse return false;
        switch (group) {
            .ports => {},
            .engine, .computers, .network, .secrets, .checkpoints, .links, .record, .receipts, .extensions, .panels => return false,
        }
        const action = std.enums.fromInt(std.meta.Tag(api.PortsMutation), body[17]) orelse return false;
        return switch (action) {
            .grant, .revoke => true,
            .close => false,
            .open => blk: {
                // `PortOpen`: `computer: u64` (8), `guest_port: u16` (2), `kind: u8` (byte 28).
                if (body.len <= 28) break :blk false;
                const kind = std.enums.fromInt(api.PortKind, body[28]) orelse break :blk false;
                break :blk !api.portKindIsV8(kind);
            },
        };
    }

    /// What leaves the engine for a call: its answer to the connection it came on, then its
    /// events and effects.
    const CallSink = struct {
        engine: *Engine,
        c: *Conn,
        msg: *const socket.Message,

        pub fn applied(_: CallSink, _: *const core.State) void {}

        pub fn answer(s: CallSink, a: runtime.Answer) void {
            switch (a) {
                .refused => |code| s.engine.callRefused(s.c, s.msg, code),
                .registered => |id| {
                    const body: api.Registered = .{ .session = id };
                    s.engine.send(s.c, .registered, @backingInt(id), 0, &body);
                },
                .reply => |reply| {
                    s.engine.reply.* = .{ .call = reply };
                    s.engine.sendReply(s.c, s.msg);
                },
            }
        }

        pub fn publish(s: CallSink, outputs: *const core.Outputs) void {
            s.engine.publish(outputs);
        }
    };

    /// What leaves the engine for a driver's word or a tick: its events and effects.
    const DriverSink = struct {
        engine: *Engine,

        pub fn applied(_: DriverSink, _: *const core.State) void {}

        pub fn publish(s: DriverSink, outputs: *const core.Outputs) void {
            s.engine.publish(outputs);
        }
    };

    /// Refuses a request before the core sees it. The reply carries the number 0, not the
    /// request's: the core did not take the number, and the caller sends its next call with it.
    fn callRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .call = .{ .refused = code } };
        self.send(c, .reply, msg.header.session, 0, self.reply);
    }

    /// Once an input is durable and its caller answered: the events to every follower and the
    /// effects to the driver.
    fn publish(self: *Engine, outputs: *const core.Outputs) void {
        // Only the computers the engine holds keep a place for their helpers' exits.
        self.tellSinkLive();
        self.preview_ports.sync(self.rt.store.state);
        for (&self.conns) |*c| {
            if (c.live() and c.follow != null) self.pushEvents(c);
        }
        for (outputs.effects.constSlice()) |*row| self.issue(row);
    }

    /// Tells the sink which computers the engine holds now.
    fn tellSinkLive(self: *Engine) void {
        var held: [core.limits.computers]core.ids.ComputerId = undefined;
        const computers = self.rt.state().computers.constSlice();
        for (computers, 0..) |*c, i| held[i] = c.id;
        self.sink.setLive(held[0..computers.len]);
    }

    fn issue(self: *Engine, row: *const core.EffectRow) void {
        switch (row.effect) {
            // A secret whose value the engine does not hold, as after a restart before it is
            // added again, cannot be handed to a computer: attaching it fails by name.
            .attach_secret => |e| if (!self.rt.vault.has(e.change.secret)) {
                self.sink.complete(row, .{ .failed = .failed }) catch |err| switch (err) {
                    // The sink keeps a place for the result of every operation under way, and
                    // this effect is answered here only: its place is free.
                    error.Full => self.stats.add(.results_refused, 1),
                };
                return;
            },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret, .delete_secret => {},
            .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_port, .close_port => {},
            .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
        }
        self.opts.driver.issue(row, &self.sink);
    }

    /// Takes what the drivers handed in, oldest first and at most `per_tick_max`: a program in a
    /// computer decides how much there is of it. Whether some may be left for the next turn.
    fn fromDrivers(self: *Engine) RunError!bool {
        for (0..per_tick_max) |_| {
            if (self.stop_requested.load(.acquire)) return false;
            try self.fromDriver(self.sink.take() orelse return false);
        }
        return true;
    }

    fn fromDriver(self: *Engine, pending: drivers.Sink.Pending) RunError!void {
        const raw: input.Raw = switch (pending) {
            .driver => |d| .{ .driver = d },
            .observation => |o| .{ .observation = o },
            .said => |s| {
                // Told only once it is in the log: an engine that dies before is told it again.
                if (try self.rt.fromHelper(s.observation, s.said, DriverSink{ .engine = self })) self.opts.driver.taken(s.said);
                return;
            },
        };
        try self.rt.fromDriver(raw, DriverSink{ .engine = self });
    }

    fn tickClock(self: *Engine) RunError!void {
        // The core asks for the clock when a pending link is due to expire.
        if (self.rt.takeClockDue()) |due| {
            if (due < self.next_clock_ns) self.next_clock_ns = due;
        }
        const now = try self.awake();
        if (now < self.next_clock_ns) return;
        self.next_clock_ns = now + ms(self.opts.clock_interval_ms);
        try self.rt.tick(now, DriverSink{ .engine = self });
        self.tickCounts(now);
    }

    // -----------------------------------------------------------------------------------------
    // Following
    // -----------------------------------------------------------------------------------------

    fn startFollow(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var f: api.Follow = undefined;
        socket.decodeBody(.follow, msg, &f) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.closeWith(c, .invalid_input),
        };
        c.follow = .{ .history = f.history, .after = @backingInt(f.after) };
        self.pushEvents(c);
        // Only a connection still following after its first events counts: one told to resync,
        // or closed as too slow, takes no follower's place.
        if (c.live() and c.follow != null) self.roomForFollower(c);
    }

    /// Keeps the followers at most `followers_max`, `kept` among them: past it, one other
    /// follower is closed. One with bytes waiting, which stopped reading, goes before one with
    /// none; among those alike, the one active least recently. Its client follows again from the
    /// whole state, on a connection of its own; one that stopped reading is gone for good.
    fn roomForFollower(self: *Engine, kept: *const Conn) void {
        var followers: usize = 0;
        var victim: ?*Conn = null;
        for (&self.conns) |*o| {
            if (!o.live() or o.follow == null) continue;
            followers += 1;
            if (o == kept) continue;
            const v = victim orelse {
                victim = o;
                continue;
            };
            const stalled = o.pending() > 0;
            const v_stalled = v.pending() > 0;
            if (stalled != v_stalled) {
                if (stalled) victim = o;
            } else if (o.last_active_ns < v.last_active_ns) victim = o;
        }
        if (followers <= followers_max) return;
        self.stats.add(.closed_followers, 1);
        self.closeConn(victim.?);
    }

    /// Whether event record `rec` is valid to stream directly to a protocol v8 follower: `eventIsV8`
    /// plus excluding `.port_state` and `.port_closed` for `.preview` ports omitted from v8 snapshots.
    fn eventIsV8ForState(self: *const Engine, st: *const core.State, rec: *const api.EventRecord) bool {
        if (!api.eventIsV8(&rec.event)) return false;
        return switch (rec.event) {
            .port_state => |e| !self.preview_ports.hides(st, e.port, @backingInt(rec.seq)),
            .port_closed => |e| !self.preview_ports.hides(st, e.port, @backingInt(rec.seq)),
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .operation_started, .operation_finished, .computer_epochs, .host_read, .host_unread, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => true,
        };
    }

    /// Ends `c`'s following: its peer reads the whole state, then follows again.
    fn resync(self: *Engine, c: *Conn) void {
        const st = self.rt.store.state;
        const body: api.Resync = .{ .history = st.history, .last_event = st.lastEvent() };
        c.follow = null;
        self.send(c, .resync, 0, 0, &body);
    }

    /// Sends a follower every flushed event after its number, or `resync`.
    fn pushEvents(self: *Engine, c: *Conn) void {
        const st = self.rt.store.state;
        self.preview_ports.sync(st);
        while (c.follow) |*f| {
            switch (core.events.read(.none, &st.ring, st.history, f.history, @fromBackingInt(f.after), self.batch)) {
                .resync => return self.resync(c),
                .events => {
                    const records = self.batch.constSlice();
                    if (records.len == 0) return;
                    // Version 9 has every event of today's, one of them with less in it.
                    if (c.negotiated_version == 8) {
                        for (records) |*r| {
                            if (!self.eventIsV8ForState(st, r)) {
                                // A v9-only event (including .port_state / .port_closed of a
                                // .preview port omitted from v8 snapshots) cannot be encoded for a
                                // v8 follower without a seq gap or UnknownRow; resync so the
                                // follower fetches a fresh v8 snapshot at the current seq and
                                // continues live.
                                return self.resync(c);
                            }
                        }
                    }
                    var at: usize = 0;
                    while (at < records.len) {
                        const n = @min(records.len - at, api.events_per_message_max);
                        var msg: api.Events = .{ .history = st.history, .records = .{} };
                        for (records[at..][0..n]) |r| msg.records.append(r) catch |err| switch (err) {
                            // `n` is at most the message's capacity.
                            error.Full => break,
                        };
                        const older: ?(api.EncodeError![]u8) = switch (c.negotiated_version) {
                            8 => api.encodeEventsV8(&msg, self.out_buf[api.header_size..]),
                            9 => api.encodeEventsV9(&msg, self.out_buf[api.header_size..]),
                            else => null,
                        };
                        if (older) |encoded| {
                            const body = encoded catch |err| switch (err) {
                                error.NoSpace => return self.closeConn(c),
                            };
                            self.queue(c, socket.encodeRawVersioned(self.out_buf, c.negotiated_version, .events, 0, 0, &socket.no_nonce, body.len));
                        } else {
                            self.send(c, .events, 0, 0, &msg);
                        }
                        if (!c.live()) return;
                        at += n;
                    }
                    f.after = @backingInt(records[records.len - 1].seq);
                },
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    const ChunkKind = enum {
        state,
        export_text,
        extensions_list,
        extensions_inspect,
        panels_list,
        panels_show,
    };

    /// How a read is answered: one `reply` holding `self.reply`, the whole state in `state`
    /// messages, or a multi-chunk payload handed out in several replies.
    const Answered = union(enum) {
        reply,
        snapshot,
        chunks: struct { bytes: []u8, kind: ChunkKind },
    };

    /// Why a read of the records has no answer, as its steps return it: `answerFor` refuses the
    /// read with the protocol's code for it.
    const RecordError = recorder.QueryError || error{ UnknownComputer, UnknownCheckpoint, UnknownReceipt };

    /// The code a read that failed with `err` is refused with. A want of memory is no refusal.
    fn codeOf(err: RecordError) error{OutOfMemory}!api.ErrorCode {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => .log_damaged,
            error.VersionUnsupported => .version_unsupported,
            error.UnknownComputer => .unknown_computer,
            error.UnknownCheckpoint => .unknown_checkpoint,
            error.UnknownReceipt => .unknown_receipt,
        };
    }

    fn read(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        defer std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        // A mutating call sent as a read does not decode as one: it is refused, by name.
        api.decodeAll(api.Read, msg.body, self.read_request) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.readRefused(c, msg, .invalid_input),
        };
        // A read of another history would page through rows that are not this history's.
        if (self.read_request.history != self.rt.store.state.history) return self.readRefused(c, msg, .session_evicted);
        self.asking = c;
        defer self.asking = null;
        const how = self.answerFor(&self.read_request.call, c.negotiated_version) catch |err| switch (err) {
            error.OutOfMemory => return self.closeOutOfMemory(c),
        };
        switch (how) {
            .reply => self.sendReply(c, msg),
            .snapshot => {
                self.projection.fill(self.rt.store.state);
                const buf = self.gpa.alloc(u8, comptime api.maxEncodedSize(core.projection.Projection)) catch |err| switch (err) {
                    error.OutOfMemory => return self.closeOutOfMemory(c),
                };
                defer self.gpa.free(buf);
                const bytes = (switch (c.negotiated_version) {
                    8 => core.codec.encodeProjectionV8(self.projection, buf),
                    9 => core.codec.encodeProjectionV9(self.projection, buf),
                    else => api.encodeToBuffer(core.projection.Projection, self.projection, buf),
                }) catch |err| switch (err) {
                    error.NoSpace => return self.closeOutOfMemory(c),
                };
                self.sendChunked(c, msg, .state, bytes);
            },
            .chunks => |ch| switch (ch.kind) {
                .export_text => self.sendExport(c, msg, ch.bytes),
                .state, .extensions_list, .extensions_inspect, .panels_list, .panels_show => {
                    defer self.gpa.free(ch.bytes);
                    self.sendChunked(c, msg, ch.kind, ch.bytes);
                },
            },
        }
    }

    /// A read the engine has no memory to answer, or a call it has none to take: the connection
    /// is closed, and its client sends it again, as after any drop. The engine goes on: nothing
    /// was changed, so nothing is lost.
    fn closeOutOfMemory(self: *Engine, c: *Conn) void {
        self.stats.add(.closed_out_of_memory, 1);
        self.closeConn(c);
    }

    fn sendReply(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        self.queue(c, self.encodeReply(c, msg.header.session, msg.header.number) orelse return self.closeConn(c));
    }

    /// `self.reply` as a message to `c`, in `out_buf`; null when the peer's version of it does
    /// not fit one.
    fn encodeReply(self: *Engine, c: *const Conn, session: u64, number: u64) ?[]const u8 {
        const older: ?(api.EncodeError![]u8) = switch (c.negotiated_version) {
            8 => api.encodeReplyBodyV8(self.reply, self.out_buf[api.header_size..]),
            9 => api.encodeReplyBodyV9(self.reply, self.out_buf[api.header_size..]),
            else => null,
        };
        if (older) |encoded| {
            const body = encoded catch |err| switch (err) {
                error.NoSpace => return null,
            };
            return socket.encodeRawVersioned(self.out_buf, c.negotiated_version, .reply, session, number, &socket.no_nonce, body.len);
        }
        return socket.encodeMessageVersioned(self.out_buf, c.negotiated_version, .reply, session, number, &socket.no_nonce, self.reply);
    }

    /// Sends the text of an export, which it takes, a chunk at a time as the peer takes them. A
    /// follower's events cannot come between two chunks: every chunk joins its queue at once, and
    /// nothing waits in `c.rest`.
    fn sendExport(self: *Engine, c: *Conn, msg: *const socket.Message, text: []u8) void {
        var held: usize = text.len;
        for (&self.conns) |*other| held += if (other.rest) |rest| rest.text.len else 0;
        const count = std.math.cast(u16, @max(1, std.math.divCeil(usize, text.len, chunk_size) catch 1));
        if (c.follow != null) {
            const most = @min(self.opts.export_text_max, self.opts.out_queue_max / 2);
            if (text.len > most or held > self.opts.export_text_max or count == null) {
                std.crypto.secureZero(u8, text);
                self.gpa.free(text);
                return self.readRefused(c, msg, .source_full);
            }
            defer {
                std.crypto.secureZero(u8, text);
                self.gpa.free(text);
            }
            var i: u16 = 0;
            while (i < count.?) : (i += 1) {
                const from = @as(usize, i) * chunk_size;
                const bytes = api.ChunkBytes.init(text[from..@min(text.len, from + chunk_size)]) catch |err| switch (err) {
                    error.TooLong => return self.closeConn(c),
                };
                self.reply.* = .{ .read = .{ .receipts_export = .{ .text = .{ .index = i, .count = count.?, .bytes = bytes } } } };
                const message = self.encodeReply(c, msg.header.session, msg.header.number) orelse return self.closeConn(c);
                self.enqueue(c, message);
                if (!c.live()) return;
            }
            self.flushOut(c);
            return;
        }
        if (held > self.opts.export_text_max or count == null) {
            std.crypto.secureZero(u8, text);
            self.gpa.free(text);
            return self.readRefused(c, msg, .source_full);
        }
        if (c.pending() == 0 and c.rest == null and self.now_ns > c.last_active_ns) c.last_active_ns = self.now_ns;
        c.rest = .{ .text = text, .session = msg.header.session, .number = msg.header.number, .index = 0, .count = count.? };
        self.flushOut(c);
    }

    fn readRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .read = .{ .refused = code } };
        self.sendReply(c, msg);
    }

    fn refuse(self: *Engine, code: api.ErrorCode) Answered {
        self.reply.* = .{ .read = .{ .refused = code } };
        return .reply;
    }

    fn sendChunked(self: *Engine, c: *Conn, msg: *const socket.Message, kind: ChunkKind, bytes: []const u8) void {
        const size = chunk_size;
        const count = @max(1, (bytes.len + size - 1) / size);
        if (count > std.math.maxInt(u16)) return self.readRefused(c, msg, .source_full);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const part = bytes[i * size .. @min(bytes.len, (i + 1) * size)];
            const chunk_bytes = api.ChunkBytes.init(part) catch |err| switch (err) {
                error.TooLong => return self.closeConn(c),
            };
            switch (kind) {
                .state => {
                    self.chunk.history = self.rt.store.state.history;
                    self.chunk.event_seq = self.rt.store.state.lastEvent();
                    self.chunk.index = @intCast(i);
                    self.chunk.count = @intCast(count);
                    self.chunk.bytes = chunk_bytes;
                    self.send(c, .state, msg.header.session, msg.header.number, self.chunk);
                },
                // An export goes through `sendExport`.
                .export_text => return,
                .extensions_list, .extensions_inspect, .panels_list, .panels_show => {
                    const chunk: api.Chunk = .{
                        .index = @intCast(i),
                        .count = @intCast(count),
                        .bytes = chunk_bytes,
                    };
                    self.reply.* = .{ .read = switch (kind) {
                        .extensions_list => .{ .extensions_list = chunk },
                        .extensions_inspect => .{ .extensions_inspect = chunk },
                        .panels_list => .{ .panels_list = chunk },
                        .panels_show => .{ .panels_show = chunk },
                        .state, .export_text => unreachable,
                    } };
                    self.sendReply(c, msg);
                },
            }
            if (!c.live()) return;
        }
    }

    fn answerFor(self: *Engine, call_value: *const api.ReadCall, negotiated_version: u16) error{OutOfMemory}!Answered {
        return self.answerRead(call_value, negotiated_version) catch |err| self.refuse(try codeOf(err));
    }

    fn answerRead(self: *Engine, call_value: *const api.ReadCall, negotiated_version: u16) RecordError!Answered {
        const st = self.rt.store.state;
        switch (call_value.*) {
            .engine => |e| switch (e) {
                .status => {
                    const last_event = st.lastEvent();
                    const acked: core.ids.EventSeq = @fromBackingInt(recording.Recording.lastEngineEvent(&self.rt.recording.engine_scope));
                    const rec_state: api.RecorderState = if (@backingInt(acked) < @backingInt(last_event)) .behind else .running;
                    self.reply.* = .{ .read = .{ .engine_status = .{
                        .version = negotiated_version,
                        .history = st.history,
                        .event_seq = last_event,
                        .recorder_acked_seq = acked,
                        .recorder_state = rec_state,
                        .computers_count = st.computers.len,
                    } } };
                    return .reply;
                },
                .snapshot => return .snapshot,
            },
            .computers => |cc| switch (cc) {
                .list => {
                    self.reply.* = .{ .read = .{ .computers_list = .{ .rows = .{} } } };
                    const rows = &self.reply.read.computers_list.rows;
                    for (st.computers.constSlice()) |*row| rows.append(summaryOf(row, self.opts.driver)) catch |err| switch (err) {
                        // The table holds as many computers as the list.
                        error.Full => break,
                    };
                    return .reply;
                },
                .get => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    self.reply.* = .{ .read = .{ .computers_get = summaryOf(&st.computers.items[i], self.opts.driver) } };
                    return .reply;
                },
                .ssh_info => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    // A driver with no SSH, or a computer whose name is no alias ssh takes.
                    const info = sshInfoOf(&st.computers.items[i], self.opts.driver) orelse return self.refuse(.not_supported_in_mvp);
                    self.reply.* = .{ .read = .{ .computers_ssh_info = info } };
                    return .reply;
                },
            },
            .network => |n| switch (n) {
                .list_hosts => |r| return self.listHosts(r.computer),
                .list_rules => |r| return self.listRules(r.computer),
                .list_asks => |f| return self.listAsks(f.computer),
            },
            .secrets => |s| switch (s) {
                .list => |q| {
                    self.reply.* = .{ .read = .{ .secrets_list = .{ .rows = .{}, .next = null } } };
                    const out = &self.reply.read.secrets_list;
                    for (st.secrets.constSlice()) |*row| {
                        if (q.after) |a| if (@backingInt(row.id) <= @backingInt(a)) continue;
                        if (out.rows.isFull()) {
                            out.next = out.rows.items[out.rows.len - 1].id;
                            break;
                        }
                        var attached: api.List(api.ComputerId, 32) = .{};
                        for (st.attachments.constSlice()) |*at| {
                            if (at.secret == row.id) attached.append(at.computer) catch |err| switch (err) {
                                // A secret is attached to at most every computer.
                                error.Full => break,
                            };
                        }
                        out.rows.append(.{ .id = row.id, .name = row.name, .allowed_hosts = row.hosts, .attached_computers = attached, .value_missing = !self.rt.vault.has(row.id) }) catch |err| switch (err) {
                            error.Full => break,
                        };
                    }
                    return .reply;
                },
            },
            .checkpoints => |cp| switch (cp) {
                .list => |q| return self.checkpointList(&q),
                .diff => |d| {
                    if (indexOf(&st.computers, d.computer) == null) return self.refuse(.unknown_computer);
                    const next = st.next.checkpoint;
                    for ([_]api.CheckpointId{ d.from, d.to }) |id| {
                        if (core.ids.raw(id) == 0 or core.ids.raw(id) >= next) return self.refuse(.unknown_checkpoint);
                    }
                    // Without the disk tap's file changes in the record, there is nothing to
                    // compare checkpoints by.
                    if (!self.opts.driver.supports_diff) return self.refuse(.not_supported_in_mvp);
                    // The paths are text of the record (`VaultGate`).
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.checkpointDiff(&d);
                },
            },
            .links => |l| switch (l) {
                .list_pending => |q| {
                    self.reply.* = .{ .read = .{ .links_list_pending = .{ .rows = .{}, .next = null } } };
                    const out = &self.reply.read.links_list_pending;
                    for (st.links.constSlice()) |row| {
                        if (q.after) |a| if (@backingInt(row.id) <= @backingInt(a)) continue;
                        if (out.rows.isFull()) {
                            out.next = out.rows.items[out.rows.len - 1].id;
                            break;
                        }
                        out.rows.append(row) catch |err| switch (err) {
                            error.Full => break,
                        };
                    }
                    return .reply;
                },
            },
            .ports => |p| switch (p) {
                .list => |f| {
                    if (f.computer) |id| if (indexOf(&st.computers, id) == null) return self.refuse(.unknown_computer);
                    self.reply.* = .{ .read = .{ .ports_list = .{ .rows = .{}, .listeners = .{}, .grants = .{} } } };
                    const list = &self.reply.read.ports_list;
                    appendByComputer(&list.rows, st.ports.constSlice(), f.computer);
                    appendByComputer(&list.listeners, st.listeners.constSlice(), f.computer);
                    appendByComputer(&list.grants, st.port_grants.constSlice(), f.computer);
                    return .reply;
                },
                .preview_key => |r| {
                    const i = indexOf(&st.ports, r.port) orelse return self.refuse(.unknown_port);
                    const row = &st.ports.items[i];
                    switch (row.kind) {
                        // A client of protocol v8 is told of no preview.
                        .preview => if (negotiated_version == 8) return self.refuse(.unknown_port),
                        .oneshot_callback, .forward => return self.refuse(.unknown_port),
                    }
                    switch (row.state) {
                        .open => {},
                        .opening, .closing => return self.refuse(.operation_under_way),
                    }
                    const d = &self.opts.driver;
                    self.reply.* = .{ .read = .{ .ports_preview_key = if (d.preview_key_fn) |of| of(d.ctx, row.computer, row.id) else .none } };
                    return .reply;
                },
            },
            .record => |r| switch (r) {
                .query => |q| {
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.recordQuery(&q);
                },
                .browse => |q| {
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.recordBrowse(&q);
                },
                .head => |h| {
                    const scope = if (h.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
                        if (indexOf(&st.computers, id) == null) return self.refuse(.unknown_computer);
                        return self.refuse(.record_behind);
                    } else &self.rt.recording.engine_scope;
                    const head = scope.head() orelse return self.refuse(.record_behind);
                    // A scope with a head holds its last line, and the time that line was read
                    // or written with.
                    const time_ns = scope.last_time_ns orelse return self.refuse(.log_damaged);
                    self.reply.* = .{ .read = .{ .record_head = .{ .seq = head.seq, .hash = head.hash, .time_ns = time_ns } } };
                    return .reply;
                },
                .verify => |v| {
                    const scope = if (v.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
                        if (indexOf(&st.computers, id) == null) return self.refuse(.unknown_computer);
                        return self.refuse(.record_behind);
                    } else &self.rt.recording.engine_scope;
                    // Through the scope's writer: its files must end at the line it last wrote, so
                    // a segment or a head taken away while the directory stays shows too.
                    const rep = try scope.verify();
                    const ok = switch (rep.outcome) {
                        .intact => true,
                        .damaged, .torn_tail => false,
                        .version_unsupported => return self.refuse(.version_unsupported),
                    };
                    self.reply.* = .{ .read = .{ .record_verify = .{ .ok = ok, .checked_lines = rep.lines, .first_bad_seq = if (ok) null else rep.lines + 1 } } };
                    return .reply;
                },
                .opinions => |q| {
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.recordOpinions(&q);
                },
            },
            // While a secret of the state has no value in the vault, record text is not handed
            // out: what to take out of it is not known (`VaultGate`).
            .receipts => |rc| if (!self.rt.vaultComplete()) return self.refuse(.not_allowed) else switch (rc) {
                .list => |l| return self.receiptsList(&l),
                .get => |g| return self.receiptGet(&g),
                .@"export" => |e| return self.receiptExport(&e),
            },
            .extensions => |*x| switch (x.*) {
                .list => return self.extensionList(),
                .inspect => |*q| return self.extensionInspect(q),
                .import => |*q| return self.extensionImport(q),
            },
            .panels => |p| switch (p) {
                .list => |l| return self.panelsList(l.where),
                // A panel shows text of the record (`VaultGate`).
                .show => |s| if (!self.rt.vaultComplete()) return self.refuse(.not_allowed) else return self.panelsShow(&s),
            },
        }
    }

    fn panelsList(self: *Engine, where: ?api.PanelWhere) error{OutOfMemory}!Answered {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        panels_read.writeList(self.gpa, self.registry.list(), where, &out.writer) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        return .{ .chunks = .{ .bytes = try out.toOwnedSlice(), .kind = .panels_list } };
    }

    /// Folds a computer's record into a panel, one line at a time as the record is read: no
    /// line is kept past the block it is read in, and the panel holds what it folded in fixed
    /// memory (`panels.eval`). A computer with no record yet shows the panel over no line.
    fn panelsShow(self: *Engine, s: *const api.PanelShow) RecordError!Answered {
        if (indexOf(&self.rt.store.state.computers, s.computer) == null) return self.refuse(.unknown_computer);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const panel = try self.gpa.create(panels.Panel);
        defer self.gpa.destroy(panel);
        {
            const scratch = try self.gpa.alloc(u8, panels.spec.scratch_min);
            defer self.gpa.free(scratch);
            switch (try panels_read.find(arena.allocator(), self.registry.list(), s.extension.slice(), s.panel.slice(), panel, scratch)) {
                .ok => {},
                .unknown_panel => return self.refuse(.unknown_panel),
                .panel_refused => return self.refuse(.panel_refused),
            }
        }
        const ev = try self.gpa.create(panels.Evaluator);
        defer self.gpa.destroy(ev);
        ev.init(panel);
        var marked = false;
        if (self.rt.recording.existingScope(@backingInt(s.computer))) |scope| {
            const calls_sections = recorder.sectionBit(.model_calls) | recorder.sectionBit(.tool_calls) |
                recorder.sectionBit(.hosts) | recorder.sectionBit(.boundary) | recorder.sectionBit(.reports);
            const filter: recorder.Filter = switch (panel.rows) {
                .calls => .{ .sections = calls_sections, .keep_long_lines = true },
                .lines => .{},
            };
            var fold: PanelFold = .{ .engine = self, .ev = ev, .guard = self.guard(), .arena = .init(self.gpa) };
            defer fold.arena.deinit();
            try scope.walk(self.gpa, 1, filter, &fold, PanelFold.line);
            marked = fold.any_marked;
            switch (panel.rows) {
                .calls => ev.read = scope.next_seq - 1,
                .lines => {},
            }
        }
        ev.finish();
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        ev.write(&out.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        if (try self.panelLeaks(out.written(), marked)) return self.refuse(.not_allowed);
        return .{ .chunks = .{ .bytes = try out.toOwnedSlice(), .kind = .panels_show } };
    }

    /// Folds each line of a record into a panel, as it is handed out (`recorder.own_fields`).
    const PanelFold = struct {
        engine: *const Engine,
        ev: *panels.Evaluator,
        guard: ?recorder.search.Guard,
        arena: std.heap.ArenaAllocator,
        /// Whether a line it was given holds `value_mark` in place of a value.
        any_marked: bool = false,

        fn line(f: *PanelFold, l: *const recorder.Line) recorder.QueryError!bool {
            _ = f.arena.reset(.retain_capacity);
            const text = if (f.guard) |*g| try recorder.own_fields.handedOut(f.arena.allocator(), l.bytes, g) orelse l.bytes else l.bytes;
            f.ev.lineWithKind(if (f.ev.wantsKind(l.kind_name) and !f.engine.clearOfSecrets(text)) try f.marked(text) else text, l.kind_name);
            return true;
        }

        /// `text` with `value_mark` in place of each secret's value in it. A panel keeps the first
        /// bytes of a text, and could hold a part of a value, which nothing that looks for the value
        /// in its output would find.
        fn marked(f: *PanelFold, text: []const u8) error{OutOfMemory}![]const u8 {
            const arena = f.arena.allocator();
            var v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The panel takes nothing from a line that does not read.
                else => return "{}",
            };
            if (!try f.markIn(&v)) return text;
            f.any_marked = true;
            return std.json.Stringify.valueAlloc(arena, v, .{});
        }

        /// Marks what `v` holds; whether it held anything.
        fn markIn(f: *PanelFold, v: *std.json.Value) error{OutOfMemory}!bool {
            switch (v.*) {
                .string => |s| {
                    if (!vaultHolds(&f.engine.rt.vault, s)) return false;
                    v.* = .{ .string = try f.markText(s) };
                    return true;
                },
                .array => |a| {
                    var any = false;
                    for (a.items) |*item| any = try f.markIn(item) or any;
                    return any;
                },
                .object => |*o| {
                    var any = false;
                    for (o.values()) |*item| any = try f.markIn(item) or any;
                    return any;
                },
                .null, .bool, .integer, .float, .number_string => return false,
            }
        }

        fn markText(f: *PanelFold, s: []const u8) error{OutOfMemory}![]const u8 {
            const vault = &f.engine.rt.vault;
            var out: std.ArrayList(u8) = .empty;
            var at: usize = 0;
            while (vault.firstIn(s, at)) |found| : (at = found.end) {
                try out.appendSlice(f.arena.allocator(), s[at..found.start]);
                try out.appendSlice(f.arena.allocator(), value_mark);
            }
            try out.appendSlice(f.arena.allocator(), s[at..]);
            // One written in another form, as the escapes of a name: nothing of the text is kept.
            return if (at == 0 or vaultHolds(vault, out.items)) value_mark else out.items;
        }
    };

    /// Stands for a secret's value in a line a panel is given: one character, which no cut parts. A
    /// text from outside may hold it too, so it is looked for only once it was put in
    /// (`PanelFold.any_marked`).
    const value_mark = "\u{E0FF}";

    fn holdsMark(_: void, text: []const u8) bool {
        return std.mem.indexOf(u8, text, value_mark) != null;
    }

    /// What takes the secrets' values out of a text in each form it is written in, or null while
    /// there is none to look for.
    fn guard(self: *const Engine) ?recorder.search.Guard {
        return if (self.rt.vault.isEmpty()) null else self.rt.recording.guardIn(self.gpa);
    }

    /// Whether a panel's output would hand out a secret's value in a value it took from the
    /// record, checked as the record's lines are before they leave the engine. `marked`: a line it was
    /// given holds `value_mark` in place of one.
    fn panelLeaks(self: *const Engine, text: []const u8, marked: bool) error{OutOfMemory}!bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The evaluator writes JSON: output that does not read is not handed out.
            else => return true,
        };
        if (marked and panels_read.eachRecordValue(v, {}, holdsMark)) return true;
        return panels_read.eachRecordValue(v, &self.rt.vault, vaultHolds);
    }

    /// Whether `text`, or the name it is escaped, holds a secret's value.
    fn vaultHolds(vault: *const secret_vault.Vault, text: []const u8) bool {
        return recorder.search.textHolds(text, vault, secret_vault.Vault.appearsIn);
    }

    /// Lines that leave the engine are checked once more for a secret's value, in the text they
    /// took from outside: the record never holds one, and if a bug ever put one there it is
    /// refused here rather than handed out. The engine's own words in a line are not looked at,
    /// so a short value such as `1` never refuses a clean record.
    fn linesLeak(self: *const Engine, lines: []const receipts.Line) bool {
        return receipts.anyString(lines, &self.rt.vault, secret_vault.Vault.appearsIn);
    }

    const LineVerdict = enum { clean, damaged, leaked };

    /// What checking one line after another keeps between them.
    const LeakScratch = struct {
        arena: std.heap.ArenaAllocator,
        keys: std.ArrayList([]const u8) = .empty,

        fn init(gpa: std.mem.Allocator) LeakScratch {
            return .{ .arena = .init(gpa) };
        }

        fn deinit(self: *LeakScratch, gpa: std.mem.Allocator) void {
            self.keys.deinit(gpa);
            self.arena.deinit();
        }
    };

    /// The names read so far of each object a line is inside of, to find one written twice.
    const KeysSeen = struct {
        /// The names of the open objects of few names, one object's after the other's.
        few: *std.ArrayList([]const u8),
        gpa: std.mem.Allocator,
        /// The names of the objects of many.
        many: std.HashMapUnmanaged(Scoped, void, ScopedCtx, 80) = .empty,
        arena: std.mem.Allocator,

        const few_max = 16;
        const Scoped = struct { object: u32, key: []const u8 };
        const ScopedCtx = struct {
            pub fn hash(_: @This(), k: Scoped) u64 {
                var h = std.hash.Wyhash.init(k.object);
                h.update(k.key);
                return h.final();
            }
            pub fn eql(_: @This(), a: Scoped, b: Scoped) bool {
                return a.object == b.object and std.mem.eql(u8, a.key, b.key);
            }
        };

        /// Adds `key` to the names of the object `of`, the innermost open one; false when it is
        /// there already.
        fn add(k: *KeysSeen, of: *LineFrame, key: []const u8) error{OutOfMemory}!bool {
            if (!of.many_keys) {
                const own = k.few.items[of.key_start..];
                for (own) |seen| if (std.mem.eql(u8, seen, key)) return false;
                if (own.len < few_max) {
                    try k.few.append(k.gpa, key);
                    return true;
                }
                for (own) |seen| try k.many.put(k.arena, .{ .object = of.object, .key = seen }, {});
                of.many_keys = true;
            }
            return !(try k.many.getOrPut(k.arena, .{ .object = of.object, .key = key })).found_existing;
        }
    };

    /// An object or an array of a line that is open where the check reads.
    const LineFrame = struct {
        is_object: bool,
        depth: u8,
        /// Whether its strings may hold text from outside the engine.
        outside: bool = false,
        /// Whether it is part of a field every line carries.
        in_envelope: bool = false,
        in_source: bool = false,
        key_start: usize = 0,
        object: u32 = 0,
        many_keys: bool = false,
    };

    /// What a line's own fields say, as `receipts.parseLines` reads them, so far.
    const LineSaid = struct {
        has_seq: bool = false,
        has_time: bool = false,
        is_fact: ?bool = null,
        kind: ?[]const u8 = null,
        has_source: bool = false,
        engine_event: bool = false,
        source_valid: bool = true,
        checkpoint: bool = false,
        host: ?[]const u8 = null,
        /// The line says more of its host than its name (`host_escaped`).
        host_marked: bool = false,
        bytes_out: u64 = 0,
        bytes_in: u64 = 0,

        /// `receipts.fromEngine`.
        fn fromEngine(l: *const LineSaid) bool {
            return (l.is_fact orelse false) and l.has_source and l.engine_event and l.source_valid;
        }

        /// Takes in the field `key` of the line; false when no line of the record holds `value`
        /// there. For an object or an array, `value` is its beginning.
        fn field(l: *LineSaid, key: []const u8, value: std.json.Token) bool {
            if (std.mem.eql(u8, key, "seq")) {
                if (tokNonNegI64(value) != null) l.has_seq = true;
            } else if (std.mem.eql(u8, key, "time")) {
                if (tokStr(value)) |t| if (json.parseRfc3339(t) != null) {
                    l.has_time = true;
                };
            } else if (std.mem.eql(u8, key, "is")) {
                const is = tokStr(value) orelse return false;
                l.is_fact = std.mem.eql(u8, is, "fact");
                if (!l.is_fact.? and !std.mem.eql(u8, is, "report")) return false;
            } else if (std.mem.eql(u8, key, "kind")) {
                l.kind = tokStr(value) orelse return false;
            } else if (std.mem.eql(u8, key, "source")) {
                l.has_source = true;
                switch (value) {
                    .object_begin => {},
                    else => l.source_valid = false,
                }
            } else if (std.mem.eql(u8, key, "checkpoint")) {
                if (tokNonNegI64(value)) |n| if (n > 0) {
                    l.checkpoint = true;
                };
            } else if (std.mem.eql(u8, key, "host")) {
                if (tokStr(value)) |h| l.host = h;
            } else if (std.mem.startsWith(u8, key, "host_")) {
                l.host_marked = true;
            } else if (std.mem.eql(u8, key, "bytes_out")) {
                if (tokNonNegI64(value)) |n| l.bytes_out = n;
            } else if (std.mem.eql(u8, key, "bytes_in")) {
                if (tokNonNegI64(value)) |n| l.bytes_in = n;
            }
            return true;
        }

        /// Takes in the field `key` of the line's source.
        fn sourceField(l: *LineSaid, key: []const u8, value: std.json.Token) void {
            if (std.mem.eql(u8, key, "engine_event")) {
                const is_event = switch (value) {
                    .number, .allocated_number => |s| if (std.fmt.parseInt(u64, s, 10)) |_| true else |err| switch (err) {
                        error.Overflow, error.InvalidCharacter => false,
                    },
                    else => false,
                };
                if (is_event) l.engine_event = true else l.source_valid = false;
            } else if (std.mem.eql(u8, key, "history")) {
                const is_history = if (tokStr(value)) |h| recorder.segment.isHistoryHex(h) else false;
                if (!is_history) l.source_valid = false;
            } else {
                l.source_valid = false;
            }
        }

        /// Whether the line, read to its end, is one of the record's.
        fn whole(l: *const LineSaid) bool {
            const kind = l.kind orelse return false;
            if (!l.has_seq or !l.has_time or l.is_fact == null) return false;
            return l.checkpoint or !l.fromEngine() or !std.mem.eql(u8, kind, "computer_checkpoint");
        }
    };

    fn isOutsideTextField(key: []const u8) bool {
        const fields = [_][]const u8{ "name", "label", "url", "host", "env_var", "text", "summary", "path", "title", "model", "tool", "command" };
        for (fields) |f| if (std.mem.eql(u8, key, f)) return true;
        return false;
    }

    fn isEnvelopeField(key: []const u8) bool {
        const fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };
        for (fields) |f| if (std.mem.eql(u8, key, f)) return true;
        return false;
    }

    fn isJsonNumberString(s: []const u8) bool {
        if (std.mem.indexOfAny(u8, s, ".eE") == null) {
            if (std.fmt.parseInt(i64, s, 10)) |_| return false else |err| switch (err) {
                error.Overflow, error.InvalidCharacter => return true,
            }
        }
        const f = std.fmt.parseFloat(f64, s) catch |err| switch (err) {
            error.InvalidCharacter => return true,
        };
        return !std.math.isFinite(f);
    }

    fn tokStr(tok: std.json.Token) ?[]const u8 {
        return switch (tok) {
            .string, .allocated_string => |s| s,
            else => null,
        };
    }

    fn tokNonNegI64(tok: std.json.Token) ?u64 {
        return switch (tok) {
            .number, .allocated_number => |s| blk: {
                const n = std.fmt.parseInt(i64, s, 10) catch |err| switch (err) {
                    error.Overflow, error.InvalidCharacter => break :blk null,
                };
                break :blk if (n >= 0) @intCast(n) else null;
            },
            else => null,
        };
    }

    /// Whether `text`, lines of the record as they are stored, holds no form of any secret's
    /// value, whatever a line of it says: with no escape in it, each string is there as it reads,
    /// and with no list of numbers no text is there as its bytes (`recorder.named`).
    fn clearOfSecrets(self: *const Engine, text: []const u8) bool {
        const vault = &self.rt.vault;
        return vault.isEmpty() or (std.mem.indexOfScalar(u8, text, '\\') == null and !recorder.named.hasNumberList(text) and !vault.appearsIn(text));
    }

    /// Makes `text`, lines of the record as they are stored, what is handed out of them
    /// (`recorder.own_fields.handedOut`): with the secrets' values taken out of the names in them.
    /// A program chooses its files' names, and may choose one that spells a value only once it is
    /// written: no name may refuse every answer that holds its line. A value that is in a text as
    /// it is stays, and refuses the answer.
    fn handOut(self: *const Engine, text: *std.ArrayList(u8)) error{OutOfMemory}!void {
        const g = self.guard() orelse return;
        if (!recorder.own_fields.mayChange(text.items)) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        // The lines before `kept` are in `out`.
        var kept: usize = 0;
        var at: usize = 0;
        while (at < text.items.len) {
            const end = std.mem.indexOfScalarPos(u8, text.items, at, '\n') orelse text.items.len;
            _ = arena.reset(.retain_capacity);
            if (try recorder.own_fields.handedOut(arena.allocator(), text.items[at..end], &g)) |line| {
                try out.appendSlice(self.gpa, text.items[kept..at]);
                try out.appendSlice(self.gpa, line);
                kept = end;
            }
            at = end + 1;
        }
        if (kept == 0) return;
        try out.appendSlice(self.gpa, text.items[kept..]);
        std.mem.swap(std.ArrayList(u8), text, &out);
    }

    /// Whether the line `raw` reads as `receipts.parseLines` reads one, and holds no secret's
    /// value where `receipts.anyString` looks, in one pass over its tokens. With `text_clear`
    /// the text it is of is `clearOfSecrets`. With `host_acc`, what a `host_reached` line says
    /// was sent is added to it.
    fn checkLineStreaming(
        self: *const Engine,
        scratch: *LeakScratch,
        raw: []const u8,
        text_clear: bool,
        host_acc: ?*receipts.HostAcc,
        host_arena: std.mem.Allocator,
    ) error{OutOfMemory}!LineVerdict {
        const vault = &self.rt.vault;
        const clear = text_clear or self.clearOfSecrets(raw);
        _ = scratch.arena.reset(.retain_capacity);
        const arena = scratch.arena.allocator();
        scratch.keys.clearRetainingCapacity();
        var keys: KeysSeen = .{ .few = &scratch.keys, .gpa = self.gpa, .arena = arena };

        var scanner = std.json.Scanner.initCompleteInput(arena, raw);
        defer scanner.deinit();
        switch (try nextTok(&scanner, arena) orelse return .damaged) {
            .object_begin => {},
            else => return .damaged,
        }

        var stack: [40]LineFrame = undefined;
        stack[0] = .{ .is_object = true, .depth = 1 };
        var open: usize = 1;
        var objects: u32 = 1;
        var said: LineSaid = .{};
        // Whether a field's text may come from outside depends on what the line says it is and
        // whose it is. The recorder writes both first; a line that does not is read whole below.
        var out_of_order = false;

        while (open > 0) {
            const top = &stack[open - 1];
            var value = try nextTok(&scanner, arena) orelse return .damaged;
            switch (value) {
                .object_end, .array_end => {
                    if (top.is_object) scratch.keys.shrinkRetainingCapacity(top.key_start);
                    open -= 1;
                    continue;
                },
                else => {},
            }
            var frame: LineFrame = .{
                .is_object = false,
                .depth = top.depth + 1,
                .outside = top.outside,
                .in_envelope = top.in_envelope,
            };
            if (top.is_object) {
                const key = tokStr(value) orelse return .damaged;
                if (!try keys.add(top, key)) return .damaged;
                frame.in_envelope = top.in_envelope or (top.depth == 1 and isEnvelopeField(key));
                frame.outside = false;
                if (!frame.in_envelope) {
                    if (frame.depth > 32) return .leaked;
                    if (said.is_fact == null or !said.has_source) out_of_order = true;
                    if (!clear and !out_of_order) {
                        const check_key = top.outside or !said.fromEngine();
                        if (check_key and vault.appearsIn(key)) return .leaked;
                        frame.outside = check_key or isOutsideTextField(key);
                    }
                }
                value = try nextTok(&scanner, arena) orelse return .damaged;
                if (top.in_source) {
                    said.sourceField(key, value);
                } else if (top.depth == 1) {
                    if (!said.field(key, value)) return .damaged;
                    frame.in_source = std.mem.eql(u8, key, "source");
                }
            } else if (!frame.in_envelope and frame.depth > 32) return .leaked;

            const looked_at = !frame.in_envelope and frame.outside;
            switch (value) {
                .object_begin, .array_begin => {
                    if (open >= stack.len) return .damaged;
                    frame.is_object = switch (value) {
                        .object_begin => true,
                        else => false,
                    };
                    frame.in_source = frame.in_source and frame.is_object;
                    frame.key_start = scratch.keys.items.len;
                    frame.object = objects;
                    objects += 1;
                    stack[open] = frame;
                    open += 1;
                },
                .string, .allocated_string => |s| if (looked_at and vaultHolds(vault, s)) return .leaked,
                .number, .allocated_number => |s| if (looked_at and isJsonNumberString(s) and vault.appearsIn(s)) return .leaked,
                .true, .false, .null => {},
                else => return .damaged,
            }
        }

        switch (try nextTok(&scanner, arena) orelse return .damaged) {
            .end_of_document => {},
            else => return .damaged,
        }
        if (!said.whole()) return .damaged;
        if (!clear) {
            if (!said.fromEngine() and vault.appearsIn(said.kind.?)) return .leaked;
            if (out_of_order or recorder.named.hasNumberList(raw)) {
                const lines = receipts.parseLines(arena, raw) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Damaged => return .damaged,
                };
                if (self.linesLeak(lines)) return .leaked;
            }
        }
        if (host_acc) |acc| {
            const plain = if (said.host) |h| !said.host_marked and !std.mem.startsWith(u8, h, "\x00") else false;
            if (plain and !receipts.maySayRefused(raw)) {
                // The text is the name's key.
                try acc.add(host_arena, said.host.?, said.bytes_out, said.bytes_in);
            } else {
                // A name its line says more of, or does not hold as text, or none; or a connection
                // that may have been refused.
                const lines = receipts.parseLines(arena, raw) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Damaged => return .damaged,
                };
                for (lines) |*l| try acc.addLine(host_arena, l);
            }
        }
        return .clean;
    }

    /// The next token of a line, or null when the line does not read.
    fn nextTok(scanner: *std.json.Scanner, arena: std.mem.Allocator) error{OutOfMemory}!?std.json.Token {
        return scanner.nextAlloc(arena, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    fn textLeaks(self: *const Engine, text: []const u8) error{OutOfMemory}!bool {
        const text_clear = self.clearOfSecrets(text);
        var scratch = LeakScratch.init(self.gpa);
        defer scratch.deinit(self.gpa);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            if (raw.len == 0) continue;
            switch (try self.checkLineStreaming(&scratch, raw, text_clear, null, self.gpa)) {
                .clean => {},
                .damaged, .leaked => return true,
            }
        }
        return false;
    }

    fn recordQuery(self: *Engine, q: *const api.RecordQuery) RecordError!Answered {
        const scope = if (q.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
            if (indexOf(&self.rt.store.state.computers, id) == null) return self.refuse(.unknown_computer);
            self.reply.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = null } } };
            return .reply;
        } else &self.rt.recording.engine_scope;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        // From the blocks that hold the page, each checked against the hashes the scope's writer
        // holds: never the record from its first line.
        var page = try scope.queryCached(self.gpa, .{
            .since_ns = q.since_ns,
            .until_ns = q.until_ns,
            .kinds = q.kinds,
            .is = switch (q.is) {
                .all => null,
                .fact => .fact,
                .report => .report,
            },
            .limit = q.limit,
            .after_seq = q.after_seq,
            .byte_budget = api.RecordText.capacity,
        }, &self.block_cache, &out);
        try self.handOut(&out);
        if (out.items.len > api.RecordText.capacity) {
            // A name is longer as text than as its bytes: the last lines go to the next page.
            const end = if (std.mem.lastIndexOfScalar(u8, out.items[0..api.RecordText.capacity], '\n')) |nl| nl + 1 else return self.refuse(.source_full);
            const last = if (std.mem.lastIndexOfScalar(u8, out.items[0 .. end - 1], '\n')) |nl| nl + 1 else 0;
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            page.next_seq = (try receipts.parseLines(arena.allocator(), out.items[last..end]))[0].seq;
            out.shrinkRetainingCapacity(end);
        }
        if (!(page.all_clean_json and self.clearOfSecrets(out.items))) {
            if (try self.textLeaks(out.items)) return self.refuse(.not_allowed);
        }
        if (page.lines == 0 and page.next_seq != null) return self.refuse(.source_full);
        self.reply.* = .{
            .read = .{
                .record_query = .{
                    .lines = api.RecordText.init(out.items) catch |err| switch (err) {
                        // The query's budget is one text.
                        error.TooLong => return self.refuse(.source_full),
                    },
                    .next_seq = page.next_seq,
                },
            },
        };
        return .reply;
    }

    fn recordBrowse(self: *Engine, q: *const api.RecordBrowse) RecordError!Answered {
        const scope = if (q.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
            if (indexOf(&self.rt.store.state.computers, id) == null) return self.refuse(.unknown_computer);
            self.reply.* = .{ .read = .{ .record_browse = .{ .lines = .{}, .next_before_seq = null, .total_lines = 0, .report_count = 0 } } };
            return .reply;
        } else &self.rt.recording.engine_scope;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        const search: ?[]const u8 = if (q.search) |*s| blk: {
            const slice = s.checkedSlice() orelse return self.refuse(.invalid_input);
            break :blk if (slice.len > 0) slice else null;
        } else null;
        const g = self.guard();
        const leakCheck = struct {
            fn check(ctx: *const anyopaque, raw: []const u8, clean_json: bool) error{OutOfMemory}!bool {
                const eng: *const Engine = @ptrCast(@alignCast(ctx));
                if (clean_json and eng.clearOfSecrets(raw)) return false;
                return eng.textLeaks(raw);
            }
        }.check;
        var page = try scope.browseCached(self.gpa, .{
            .since_ns = q.since_ns,
            .until_ns = q.until_ns,
            .kinds = q.kinds,
            .is = switch (q.is) {
                .all => null,
                .fact => .fact,
                .report => .report,
            },
            .limit = q.limit,
            .after_seq = q.after_seq,
            .before_seq = q.before_seq,
            .search = search,
            .byte_budget = api.RecordText.capacity,
            .guard = if (g) |*gp| gp else null,
            .leak_check = if (search != null and !self.rt.vault.isEmpty()) leakCheck else null,
            .leak_ctx = self,
        }, &self.block_cache, &out);
        if (page.leaked) return self.refuse(.not_allowed);
        try self.handOut(&out);
        var slice: []const u8 = out.items;
        if (slice.len > api.RecordText.capacity) {
            // `handOut` expanded a computer name past the frame budget: drop complete oldest lines
            // from the front so the newest lines stay contiguous and set `next_before_seq` to the
            // first kept line's seq so the next page resumes immediately before it.
            const excess = slice.len - api.RecordText.capacity;
            const nl = std.mem.indexOfScalarPos(u8, slice, excess - 1, '\n') orelse return self.refuse(.source_full);
            if (nl + 1 >= slice.len) return self.refuse(.source_full);
            slice = slice[nl + 1 ..];
            const first_end = std.mem.indexOfScalar(u8, slice, '\n') orelse slice.len;
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const parsed = try receipts.parseLines(arena.allocator(), slice[0..first_end]);
            if (parsed.len == 0) return self.refuse(.log_damaged);
            page.next_before_seq = parsed[0].seq;
        }
        if (slice.len > 0 and !(page.all_clean_json and self.clearOfSecrets(slice))) {
            if (try self.textLeaks(slice)) return self.refuse(.not_allowed);
        }
        if (page.oversized) return self.refuse(.source_full);
        self.reply.* = .{
            .read = .{
                .record_browse = .{
                    .lines = api.RecordText.init(slice) catch |err| switch (err) {
                        error.TooLong => return self.refuse(.source_full),
                    },
                    .next_before_seq = page.next_before_seq,
                    .total_lines = page.total_lines,
                    .report_count = page.report_count,
                },
            },
        };
        return .reply;
    }

    fn jsonValueLeaks(self: *const Engine, v: std.json.Value, depth: usize) error{Damaged}!bool {
        if (depth > 32) return error.Damaged;
        return switch (v) {
            .string, .number_string => |s| vaultHolds(&self.rt.vault, s),
            .array => |arr| blk: {
                for (arr.items) |item| if (try self.jsonValueLeaks(item, depth + 1)) break :blk true;
                break :blk false;
            },
            .object => |obj| blk: {
                var it = obj.iterator();
                while (it.next()) |kv| {
                    if (self.rt.vault.appearsIn(kv.key_ptr.*) or try self.jsonValueLeaks(kv.value_ptr.*, depth + 1)) break :blk true;
                }
                break :blk false;
            },
            .null, .bool, .integer, .float => false,
        };
    }

    fn opinionLineCheck(self: *const Engine, arena: *std.heap.ArenaAllocator, line: []const u8) error{ OutOfMemory, Damaged, Leaked }!void {
        _ = arena.reset(.retain_capacity);
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError,
            error.UnexpectedEndOfInput,
            error.BufferUnderrun,
            error.ValueTooLong,
            error.Overflow,
            error.InvalidCharacter,
            error.InvalidNumber,
            error.InvalidEnumTag,
            error.DuplicateField,
            error.UnknownField,
            error.MissingField,
            error.LengthMismatch,
            error.UnexpectedToken,
            => return error.Damaged,
        };
        switch (value) {
            .object => {},
            .null, .bool, .integer, .float, .number_string, .string, .array => return error.Damaged,
        }
        if (try self.jsonValueLeaks(value, 1)) return error.Leaked;
    }

    /// Reads matcher opinions for `q.computer` from `{data}/computers/c-<hex16>/opinions.jsonl`,
    /// strictly separate from the computer's record (`opinion-stored-apart`). Paginates by 1-based
    /// line number using `q.after_line` and `q.limit`, bounded by `api.RecordText.capacity`.
    fn recordOpinions(self: *Engine, q: *const api.OpinionsQuery) error{OutOfMemory}!Answered {
        if (indexOf(&self.rt.store.state.computers, q.computer) == null) return self.refuse(.unknown_computer);
        if (q.limit) |lim| if (lim == 0) {
            self.reply.* = .{ .read = .{ .record_opinions = .{ .lines = .{}, .next_seq = null } } };
            return .reply;
        };
        var path_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&path_buf, "{s}/computers/c-{x:0>16}/opinions.jsonl", .{ self.rt.dir.path(), @backingInt(q.computer) }) catch |err| switch (err) {
            error.NameTooLong => return self.refuse(.log_damaged),
        };
        const ops = self.rt.dir.ops;
        const fd = ops.open(path, .read) catch |err| switch (err) {
            error.NotFound => {
                self.reply.* = .{ .read = .{ .record_opinions = .{ .lines = .{}, .next_seq = null } } };
                return .reply;
            },
            error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return self.refuse(.log_damaged),
        };
        defer ops.close(fd);
        const info = ops.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return self.refuse(.log_damaged),
        };
        switch (info.kind) {
            .file => {},
            .directory, .socket, .symlink, .other => return self.refuse(.log_damaged),
        }

        const after = q.after_line orelse 0;
        // With no memory to note places in, every page is read from the top.
        const places: ?*OpinionPlaces = places: {
            const got = self.opinion_places.getOrPut(self.gpa, @backingInt(q.computer)) catch |err| switch (err) {
                error.OutOfMemory => break :places null,
            };
            if (!got.found_existing) got.value_ptr.* = .{};
            break :places got.value_ptr;
        };
        var page: OpinionPage = .{ .eng = self, .limit = q.limit, .after = after, .arena = .init(self.gpa), .places = places, .size = info.size };
        defer page.deinit();
        if (places) |p| if (p.before(after)) |place| {
            // A place holds as long as a line still ends there.
            var last: [1]u8 = undefined;
            const n = ops.preadFull(fd, &last, place.end - 1) catch |err| switch (err) {
                error.ReadFailed => return self.refuse(.log_damaged),
            };
            if (n == 1 and last[0] == '\n') {
                page.number = place.line;
                page.at = place.end;
            } else p.list.clearRetainingCapacity();
        };
        var chunk: [8192]u8 = undefined;
        while (!page.full) {
            const n = ops.preadFull(fd, &chunk, page.at) catch |err| switch (err) {
                error.ReadFailed => return self.refuse(.log_damaged),
            };
            const refused = if (n > 0) try page.read(chunk[0..n]) else try page.endFile();
            if (refused) |code| return self.refuse(code);
            if (n == 0) break;
        }

        self.reply.* = .{
            .read = .{
                .record_opinions = .{
                    .lines = api.RecordText.init(page.out.items) catch |err| switch (err) {
                        error.TooLong => return self.refuse(.source_full),
                    },
                    .next_seq = if (page.full) page.last else null,
                },
            },
        };
        return .reply;
    }

    /// Places in the file of a computer's opinions, in its order: so many lines end at this byte.
    /// The helper appends to the file, and takes back only what it could not write whole or left
    /// without a newline, so a place far enough from the end stays one.
    pub const OpinionPlaces = struct {
        list: std.ArrayList(Place) = .empty,
        /// A place is noted only this far from the file's end: more than the helper appends at
        /// once (`managed_record.Opinions.append_max`), which is the most it takes back.
        end_kept: u64 = apart,

        /// The least file between two places.
        pub const apart = 64 * 1024;

        const Place = struct { line: u64, end: u64 };

        /// The last place whose lines are all among the first `after` of the file.
        fn before(p: *const OpinionPlaces, after: u64) ?Place {
            const n = std.sort.partitionPoint(Place, p.list.items, after, struct {
                fn atOrBefore(line: u64, place: Place) bool {
                    return place.line <= line;
                }
            }.atOrBefore);
            return if (n == 0) null else p.list.items[n - 1];
        }

        /// Notes that line `line` ends at byte `end` of a file of `size` bytes, where that makes a
        /// place. One there is no memory for is left out.
        fn note(p: *OpinionPlaces, gpa: std.mem.Allocator, line: u64, end: u64, size: u64) void {
            const last = if (p.list.items.len == 0) 0 else p.list.items[p.list.items.len - 1].end;
            if (end < last +| apart or end +| p.end_kept > size) return;
            p.list.append(gpa, .{ .line = line, .end = end }) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
        }
    };

    /// A page of a computer's opinions, taken from its file as it is read: the lines after line
    /// `after`, up to `limit` of them and to one answer's text.
    const OpinionPage = struct {
        eng: *const Engine,
        limit: ?u32,
        after: u64,
        arena: std.heap.ArenaAllocator,
        out: std.ArrayList(u8) = .empty,
        lines: u32 = 0,
        /// The number of the last line in `out`.
        last: u64 = 0,
        /// A line past the page was found: the next page starts after `last`.
        full: bool = false,
        /// The line being read, let go once it is longer than an answer's text.
        line: std.ArrayList(u8) = .empty,
        line_long: bool = false,
        number: u64 = 0,
        /// The byte of the file to read next.
        at: u64 = 0,
        /// Where to note the places passed, null when there is no memory for them.
        places: ?*OpinionPlaces,
        /// The file's size when the page was begun.
        size: u64,

        fn deinit(p: *OpinionPage) void {
            p.out.deinit(p.eng.gpa);
            p.line.deinit(p.eng.gpa);
            p.arena.deinit();
        }

        /// Takes in the file's next bytes; why the read is refused, or null.
        fn read(p: *OpinionPage, bytes: []const u8) error{OutOfMemory}!?api.ErrorCode {
            p.at += bytes.len;
            var rest = bytes;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                try p.addToLine(rest[0..nl]);
                rest = rest[nl + 1 ..];
                if (try p.endLine()) |code| return code;
                if (p.places) |places| places.note(p.eng.gpa, p.number, p.at - rest.len, p.size);
                if (p.full) return null;
            }
            try p.addToLine(rest);
            return null;
        }

        fn addToLine(p: *OpinionPage, bytes: []const u8) error{OutOfMemory}!void {
            if (p.line_long) return;
            if (p.line.items.len + bytes.len > api.RecordText.capacity) {
                p.line_long = true;
                p.line.clearRetainingCapacity();
            } else {
                try p.line.appendSlice(p.eng.gpa, bytes);
            }
        }

        /// Takes in the end of the file. A last line without its newline is one the matcher is
        /// still writing, or was when the machine stopped: it is a line once it reads whole, and
        /// before that the file ends where it starts.
        fn endFile(p: *OpinionPage) error{OutOfMemory}!?api.ErrorCode {
            if (p.line.items.len == 0 and !p.line_long) return null;
            const before: ?api.ErrorCode = try p.endLine();
            return switch (before orelse return null) {
                .log_damaged => null,
                else => |code| code,
            };
        }

        /// Puts the line read in the page, when it is one of the page's.
        fn endLine(p: *OpinionPage) error{OutOfMemory}!?api.ErrorCode {
            defer {
                p.line.clearRetainingCapacity();
                p.line_long = false;
            }
            const text = p.line.items;
            p.number += 1;
            if (p.number <= p.after or (text.len == 0 and !p.line_long)) return null;
            const past_limit = if (p.limit) |lim| p.lines >= lim else false;
            if (past_limit or p.line_long or p.out.items.len + text.len + 1 > api.RecordText.capacity) {
                // A line that no page can hold is said so: the next page would start at it again.
                if (!past_limit and p.lines == 0) return .source_full;
                p.full = true;
                return null;
            }
            p.eng.opinionLineCheck(&p.arena, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Damaged => return .log_damaged,
                error.Leaked => return .not_allowed,
            };
            try p.out.appendSlice(p.eng.gpa, text);
            try p.out.append(p.eng.gpa, '\n');
            p.lines += 1;
            p.last = p.number;
            return null;
        }
    };

    /// What the engine knows of one computer's record, to answer reads of its checkpoints and
    /// receipts: its scope, null when the computer has no record yet, and the index of it.
    const Indexed = struct {
        scope: ?*const recorder.Scope,
        index: *const receipt_index.Index,
        name: []const u8,

        fn taken(p: *const Indexed) []const receipt_index.Taken {
            return p.index.taken.items;
        }

        /// The checkpoint `mark` was taken after, when the record shows it taken (`beforeOf` says
        /// why it may not).
        fn parentOfTaken(p: *const Indexed, mark: receipt_index.Taken) ?receipt_index.Taken {
            const parent = mark.parent orelse return null;
            const at = p.index.takenOf(parent) orelse return null;
            return p.taken()[at];
        }
    };

    /// What comes before a checkpoint on its computer.
    const Before = union(enum) {
        /// Nothing: the computer began there, or was forked there from another.
        start,
        taken: receipt_index.Taken,
        /// The checkpoint of this number, whose line the record lost.
        lost: u64,
    };

    /// What comes before `mark`, a checkpoint `p`, the record of `computer`, shows taken. A fork
    /// holds the checkpoints of the computer it was made from up to the one it was made at, and
    /// checkpoints are numbered in the order they are taken: one after that is its own.
    fn beforeOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, computer: api.ComputerId, p: *const Indexed, mark: receipt_index.Taken) RecordError!Before {
        if (p.parentOfTaken(mark)) |parent| return .{ .taken = parent };
        const parent = mark.parent orelse return .start;
        // The line of the checkpoint before went with the one that says where the computer came from.
        if (self.originLost(computer, p)) return .{ .lost = parent };
        if (try self.originOf(arena, loaded, computer, p)) |fork| if (parent <= fork.checkpoint) return .start;
        return .{ .lost = parent };
    }

    const no_record: receipt_index.Index = .{};

    /// The index of `computer`'s record, brought up to its last line: each line is read once,
    /// whatever the number of reads. A record that does not read is said so by name.
    fn indexed(self: *Engine, arena: std.mem.Allocator, computer: api.ComputerId) RecordError!Indexed {
        var name_buf: [24]u8 = undefined;
        const name = try arena.dupe(u8, recorder.scopeName(&name_buf, @backingInt(computer)));
        const scope = self.rt.recording.existingScope(@backingInt(computer)) orelse {
            if (indexOf(&self.rt.store.state.computers, computer) == null) return error.UnknownComputer;
            return .{ .scope = null, .index = &no_record, .name = name };
        };
        const index = self.indexes.get(@backingInt(computer)) orelse made: {
            try self.indexes.ensureUnusedCapacity(self.gpa, 1);
            const made = try self.gpa.create(receipt_index.Index);
            made.* = .{ .taps = .init(self.opts.driver.supports_diff) };
            self.indexes.putAssumeCapacityNoClobber(@backingInt(computer), made);
            break :made made;
        };
        try index.refresh(self.gpa, scope);
        if (index.unreadable) return error.Damaged;
        return .{ .scope = scope, .index = index, .name = name };
    }

    /// Lines `after + 1` to `upto` of the record of `p`, read from the blocks that hold them, their
    /// text held by `loaded`.
    fn spanOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, after: u64, upto: u64) RecordError![]const receipts.Line {
        const scope = p.scope orelse return &.{};
        if (upto <= after) return &.{};
        try loaded.texts.ensureUnusedCapacity(self.gpa, 1);
        var span: SpanText = .{ .gpa = self.gpa, .upto = upto };
        defer span.text.deinit(self.gpa);
        try scope.walk(self.gpa, after + 1, .{}, &span, SpanText.take);
        try self.handOut(&span.text);
        const text = try span.text.toOwnedSlice(self.gpa);
        loaded.texts.appendAssumeCapacity(text);
        return receipts.parseLines(arena, text);
    }

    /// The line `at` of the record of `p`, read again and checked against its hash, its text held
    /// by `loaded`.
    fn lineAt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, at: recorder.Located) RecordError!*const receipts.Line {
        // Only a record holds a line.
        const scope = p.scope orelse return error.Damaged;
        try loaded.texts.ensureUnusedCapacity(self.gpa, 1);
        const text = try scope.readLineWith(self.gpa, &loaded.seg_fd, at);
        loaded.texts.appendAssumeCapacity(text);
        const lines = try receipts.parseLines(arena, text);
        if (lines.len != 1) return error.Damaged;
        return &lines[0];
    }

    fn checkpointList(self: *Engine, q: *const api.CheckpointsQuery) RecordError!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const p = try self.indexed(arena.allocator(), q.computer);
        self.reply.* = .{ .read = .{ .checkpoints_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.checkpoints_list;
        const taken = p.taken();
        for (taken, 0..) |m, i| {
            if (q.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            // Only the line of each checkpoint listed is read.
            const line = try self.lineAt(arena.allocator(), &loaded, &p, m.at);
            // A label is text from outside, recorded as it was before any secret whose value it
            // holds was added: a page that would hand one out is refused, as a page of the
            // record is.
            if (self.linesLeak(line[0..1])) return self.refuse(.not_allowed);
            out.rows.append(.{
                .id = @fromBackingInt(m.checkpoint),
                .created_at_ns = m.time_ns,
                .trigger = triggerOf(line),
                .label = labelOf(line),
                .parent = switch (try receipts.idField(line, "parent")) {
                    .id => |parent| @fromBackingInt(parent),
                    .none => null,
                    // A line written before lines named their parent: the checkpoint taken
                    // before it, which is its parent unless the computer went back since.
                    .absent => if (i == 0) null else @fromBackingInt(taken[i - 1].checkpoint),
                },
            }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// A computer's rules, in the order they were added, and whether it asks on unlisted hosts.
    fn listRules(self: *Engine, computer: api.ComputerId) Answered {
        const st = self.rt.store.state;
        const i = indexOf(&st.computers, computer) orelse return self.refuse(.unknown_computer);
        // Rules are text callers chose: while a secret has no value in the vault, nothing they
        // hold is known to be free of it (`VaultGate`).
        if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
        self.reply.* = .{ .read = .{ .network_list_rules = .{ .ask_unlisted = st.computers.items[i].ask_unlisted, .rows = .{} } } };
        const out = &self.reply.read.network_list_rules;
        for (st.rules.constSlice()) |*row| {
            if (row.computer != computer) continue;
            // A computer holds no more rules than a list has room for.
            out.rows.append(row.rule) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// The open lines of a computer's ask, or of every computer's, with the computer's ask
    /// revision when one is named, the one an answer gives back.
    fn listAsks(self: *Engine, computer: ?api.ComputerId) Answered {
        const st = self.rt.store.state;
        var revision: u64 = 0;
        if (computer) |id| {
            const i = indexOf(&st.computers, id) orelse return self.refuse(.unknown_computer);
            revision = st.computers.items[i].ask_revision;
        }
        if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
        self.reply.* = .{ .read = .{ .network_list_asks = .{ .revision = revision, .rows = .{} } } };
        const out = &self.reply.read.network_list_asks;
        // A line still gathered is on no ask yet (`asks-for-a-burst`).
        for (st.ask_lines.constSlice(), st.ask_times.constSlice()) |*row, *t| {
            if (!t.shown) continue;
            if (computer) |id| if (row.computer != id) continue;
            out.rows.append(row.*) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// The names of one answer as a person reads them, each text by itself: no two are the same.
    const Names = struct {
        arena: std.mem.Allocator,
        guard: ?*const recorder.search.Guard,
        /// The most bytes a text may take.
        max: usize,
        given: std.StringHashMapUnmanaged(void) = .empty,
        /// How many names were told apart by a number, by what they read as without it.
        numbered: std.StringHashMapUnmanaged(usize) = .empty,

        const more = "\u{2026}";

        /// The text of `name`: cut to fit, with `…` where it is; and, with `noted`, or when another
        /// name reads the same, whether it is written escaped, the digest a cut one is known by,
        /// and last a number. A name can be the very text another is given with its note, so a
        /// text given before is never given again. It is searched last, as it is handed out: where a
        /// secret is so short that it is in every note, two names may read the same.
        fn give(n: *Names, name: *const recorder.named.Shown, noted: bool) error{OutOfMemory}![]const u8 {
            const known_by = name.digest[0..@min(name.digest.len, 64)];
            const said = known_by.len > 0 or name.escaped;
            if (!noted or !said) {
                const plain = try n.written(name, "");
                if (!(try n.given.getOrPut(n.arena, plain)).found_existing) return plain;
            }
            const words = try std.mem.join(n.arena, ", ", if (known_by.len > 0 and name.escaped)
                &.{ known_by, "escaped" }
            else if (known_by.len > 0) &.{known_by} else if (name.escaped) &.{"escaped"} else &.{});
            const base = try n.written(name, words);
            const count = try n.numbered.getOrPutValue(n.arena, base, if (said) 0 else 1);
            var before: []const u8 = base;
            while (true) {
                count.value_ptr.* += 1;
                const number = count.value_ptr.*;
                const text = if (number == 1)
                    base
                else if (said)
                    try n.written(name, try std.fmt.allocPrint(n.arena, "{s}, {d}", .{ words, number }))
                else
                    try n.written(name, try std.fmt.allocPrint(n.arena, "{d}", .{number}));
                if (!(try n.given.getOrPut(n.arena, text)).found_existing) return text;
                // The number does not show.
                if (number > 1) if (std.mem.eql(u8, text, before)) return text;
                before = text;
            }
        }

        fn written(n: *Names, name: *const recorder.named.Shown, words: []const u8) error{OutOfMemory}![]const u8 {
            const note = if (words.len == 0) "" else try std.fmt.allocPrint(n.arena, " ({s})", .{words});
            var text = name.text;
            // A placeholder may be longer than what it stands for.
            var room = n.max - note.len;
            while (true) : (room -|= 64) {
                const whole = !name.cut and text.len <= room;
                const begins = if (whole)
                    text
                else if (name.escaped)
                    recorder.named.cut(text, room -| more.len)
                else
                    io.printable.cut(text, room -| more.len);
                text = try std.mem.concat(n.arena, u8, &.{ begins, if (whole) "" else more, note });
                text = try recorder.search.cleaned(n.arena, n.guard, text, .{ .escaped = name.escaped });
                if (text.len <= n.max) return text;
                // Nothing of the name is left to take away, and the note is still too long.
                if (room == 0) return io.printable.cut(text, n.max);
                text = name.text;
            }
        }
    };

    /// The hosts a computer may reach, those whose traffic is read, and those its record shows it
    /// reached and was refused, or the last of them and how many are left out.
    fn listHosts(self: *Engine, computer: api.ComputerId) RecordError!Answered {
        const st = self.rt.store.state;
        const i = indexOf(&st.computers, computer) orelse return self.refuse(.unknown_computer);
        // The hosts are text of the record: while a secret has no value in the vault, nothing
        // it holds is known to be free of it (`VaultGate`).
        if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const p = try self.indexed(arena.allocator(), computer);
        self.reply.* = .{ .read = .{ .network_list_hosts = .{ .allowed = st.computers.items[i].hosts, .read = st.computers.items[i].read_hosts, .seen = .{}, .denied = .{}, .services = st.computers.items[i].services } } };
        const out = &self.reply.read.network_list_hosts;
        const held = self.guard();
        const guarded = if (held) |*g| g else null;
        const lists = [_]struct { *const receipt_index.Hosts, *api.List(api.Host, 64), *u32 }{
            .{ &p.index.seen, &out.seen, &out.seen_left_out },
            .{ &p.index.denied, &out.denied, &out.denied_left_out },
        };
        for (lists) |pair| {
            const hosts, const into, const left_out = pair;
            // The hosts named last, for a program can name any number before the one that matters.
            var shown_buf: [@TypeOf(into.*).capacity]recorder.named.Shown = undefined;
            var shown: std.ArrayList(recorder.named.Shown) = .initBuffer(&shown_buf);
            // Hosts that are one with the values taken out are listed once.
            var listed: std.StringHashMapUnmanaged(void) = .empty;
            const order = try hosts.newestFirst(arena.allocator());
            var next: usize = 0;
            while (next < order.len and shown.items.len < shown_buf.len) : (next += 1) {
                var name = try recorder.named.shown(arena.allocator(), hosts.items.keys()[order[next]]);
                // A host recorded before a secret whose value it holds was added: refused, as a
                // page of the record that holds it is. One that no line holds as plain text is
                // shown with the value taken out, as that page shows it.
                if (hosts.items.values()[order[next]].text_at != null and !name.escaped) if (guarded) |g| if (g.finds(name.text)) return self.refuse(.not_allowed);
                name.text = try recorder.search.cleaned(arena.allocator(), guarded, name.text, .{ .escaped = name.escaped });
                const one = try std.fmt.allocPrint(arena.allocator(), "{}{}{s}\x00{s}", .{ name.escaped, name.cut, name.digest, name.text });
                if ((try listed.getOrPut(arena.allocator(), one)).found_existing) continue;
                shown.appendAssumeCapacity(name);
            }
            left_out.* = @intCast(order.len - next + @intFromBool(hosts.past_at != null));
            // The one named last comes last.
            var names: Names = .{ .arena = arena.allocator(), .guard = guarded, .max = api.Host.capacity };
            while (shown.pop()) |name| into.appendAssumeCapacity(api.Host.init(try names.give(&name, name.escaped)) catch |err| switch (err) {
                // `Names` gives at most the bound.
                error.TooLong => unreachable,
            });
        }
        return .reply;
    }

    const LineageNode = struct {
        computer_id: u64,
        p: Indexed,
        mark: receipt_index.Taken,
        /// The checkpoint before this one is lost from the record: the way to it is not known.
        after_lost: bool = false,
    };

    const ForkParent = struct { computer: api.ComputerId, indexed: Indexed, held: u64 };

    /// Steps one level up a fork lineage: reads `child`'s origin, enforces `through <= fork.checkpoint`,
    /// checks for parent cycles in `walked`, ensures the parent's scope exists, and indexes it.
    /// Null at the top of the lineage, a computer set up and not forked.
    fn stepForkParent(
        self: *Engine,
        arena: std.mem.Allocator,
        loaded: *Loaded,
        walked: *std.ArrayList(u64),
        child_id: api.ComputerId,
        child: *const Indexed,
        through: ?u64,
        through_gt_err: RecordError,
    ) RecordError!?ForkParent {
        const fork = try self.originOf(arena, loaded, child_id, child) orelse return null;
        const held = if (through) |cp| blk: {
            if (cp > fork.checkpoint) return through_gt_err;
            break :blk cp;
        } else fork.checkpoint;
        const parent_id: u64 = @backingInt(fork.computer);
        for (walked.items) |w| if (w == parent_id) return error.Damaged;
        try walked.append(arena, parent_id);
        if (self.rt.recording.existingScope(parent_id) == null) return error.Damaged;
        const parent = try self.indexed(arena, fork.computer);
        return .{ .computer = fork.computer, .indexed = parent, .held = held };
    }

    /// Resolves the causal checkpoint chain from the root of `computer`'s lineage down to
    /// `target_cp` (oldest first). `target_cp` may be any checkpoint taken on `computer` itself
    /// (including sibling branches after restores), or a checkpoint on the causal ancestry of a
    /// fork ancestor at or before the fork point.
    fn lineageOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, computer: api.ComputerId, target_cp: u64) RecordError![]const LineageNode {
        if (target_cp == 0) return error.UnknownCheckpoint;
        const start_p = try self.indexed(arena, computer);
        var walked: std.ArrayList(u64) = .empty;
        try walked.append(arena, @backingInt(computer));

        var holder_id: api.ComputerId = computer;
        var holder_p: Indexed = start_p;
        var target_mark: receipt_index.Taken = undefined;

        if (start_p.index.takenOf(target_cp)) |at| {
            target_mark = start_p.taken()[at];
        } else {
            var child_id = computer;
            var child = start_p;
            var through: ?u64 = null;
            while (true) {
                const step = try self.stepForkParent(arena, loaded, &walked, child_id, &child, through, error.UnknownCheckpoint) orelse return error.UnknownCheckpoint;
                if (step.indexed.index.takenOf(step.held)) |fork_at| {
                    var cur: ?receipt_index.Taken = step.indexed.taken()[fork_at];
                    var found: ?receipt_index.Taken = null;
                    var steps: usize = 0;
                    while (cur) |m| {
                        if (m.checkpoint == target_cp) {
                            found = m;
                            break;
                        }
                        steps += 1;
                        if (steps > step.indexed.taken().len) return error.Damaged;
                        cur = switch (try self.beforeOf(arena, loaded, step.computer, &step.indexed, m)) {
                            .start => null,
                            .taken => |pv| if (pv.at.seq >= m.at.seq) return error.Damaged else pv,
                            .lost => return error.Damaged,
                        };
                    }
                    if (found) |m| {
                        holder_id = step.computer;
                        holder_p = step.indexed;
                        target_mark = m;
                        break;
                    }
                    if (step.indexed.index.takenOf(target_cp) != null) return error.UnknownCheckpoint;
                    through = null;
                } else {
                    if (step.indexed.index.takenOf(target_cp) != null) return error.UnknownCheckpoint;
                    through = step.held;
                }
                child_id = step.computer;
                child = step.indexed;
            }
        }

        var rev: std.ArrayList(LineageNode) = .empty;
        var cur_id = holder_id;
        var cur_p = holder_p;
        var cur_mark: ?receipt_index.Taken = target_mark;
        var through: ?u64 = null;
        var origin_walked: std.ArrayList(u64) = .empty;
        try origin_walked.append(arena, @backingInt(holder_id));

        while (true) {
            if (cur_mark) |start_mark| {
                var m: ?receipt_index.Taken = start_mark;
                var steps: usize = 0;
                while (m) |node| {
                    try rev.append(arena, .{ .computer_id = @backingInt(cur_id), .p = cur_p, .mark = node });
                    steps += 1;
                    if (steps > cur_p.taken().len) return error.Damaged;
                    m = switch (try self.beforeOf(arena, loaded, cur_id, &cur_p, node)) {
                        .start => null,
                        .taken => |pv| if (pv.at.seq >= node.at.seq) return error.Damaged else pv,
                        .lost => blk: {
                            rev.items[rev.items.len - 1].after_lost = true;
                            break :blk null;
                        },
                    };
                }
            }
            // What is known of the way there starts at a checkpoint of this computer.
            if (cur_mark != null and self.originLost(cur_id, &cur_p)) break;
            const step = try self.stepForkParent(arena, loaded, &origin_walked, cur_id, &cur_p, through, error.Damaged) orelse break;
            cur_id = step.computer;
            cur_p = step.indexed;
            if (step.indexed.index.takenOf(step.held)) |fork_at| {
                cur_mark = step.indexed.taken()[fork_at];
                through = null;
            } else {
                cur_mark = null;
                through = step.held;
            }
        }

        std.mem.reverse(LineageNode, rev.items);
        return rev.items;
    }

    fn piecesForRange(arena: std.mem.Allocator, chain: []const LineageNode, lo: usize, hi: usize) RecordError![]const Piece {
        var pieces: std.ArrayList(Piece) = .empty;
        var idx = lo;
        while (idx < hi) {
            const comp = chain[idx].computer_id;
            var end_idx = idx + 1;
            while (end_idx < hi and chain[end_idx].computer_id == comp) : (end_idx += 1) {}
            const prev_mark: ?receipt_index.Taken = if (idx > 0 and chain[idx - 1].computer_id == comp) chain[idx - 1].mark else null;
            const part = try causalPieces(arena, &chain[idx].p, prev_mark, chain[end_idx - 1].mark);
            try pieces.appendSlice(arena, part);
            idx = end_idx;
        }
        return pieces.items;
    }

    /// The stretches of the record a diff reads: those up to where the ways to its two checkpoints
    /// part, then those of each way.
    const Between = struct { base: []const Piece, from: []const Piece, to: []const Piece };

    fn piecesBetween(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, d: *const api.Diff) RecordError!Between {
        const from_chain = try self.lineageOf(arena, loaded, d.computer, @backingInt(d.from));
        const to_chain = try self.lineageOf(arena, loaded, d.computer, @backingInt(d.to));

        var lca_len: usize = 0;
        while (lca_len < from_chain.len and lca_len < to_chain.len and
            from_chain[lca_len].computer_id == to_chain[lca_len].computer_id and
            from_chain[lca_len].mark.checkpoint == to_chain[lca_len].mark.checkpoint)
        {
            lca_len += 1;
        }
        // Where the two ways part may be among the checkpoints lost: compared from another place,
        // files made before it would be told as removed.
        for ([_][]const LineageNode{ from_chain[lca_len..], to_chain[lca_len..] }) |way| for (way) |*node| {
            if (node.after_lost) return error.Damaged;
        };
        return .{
            .base = try piecesForRange(arena, from_chain, 0, lca_len),
            .from = try piecesForRange(arena, from_chain, lca_len, from_chain.len),
            .to = try piecesForRange(arena, to_chain, lca_len, to_chain.len),
        };
    }

    /// What the record is missing of the files that changed on the ways of a diff
    /// (`api.diff_gaps`): what no line of the record says, then each gap of the disk tap, oldest
    /// first, as a receipt says it.
    fn diffGaps(self: *Engine, d: *const api.Diff) RecordError!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const between = try self.piecesBetween(arena, &loaded, d);
        const ways = [_][]const Piece{ between.from, between.to };
        const held = self.guard();
        const guarded = if (held) |*g| g else null;

        self.reply.* = .{ .read = .{ .receipts_get = .{ .summary = .{
            .id = @fromBackingInt(@backingInt(d.to)),
            .computer = d.computer,
            .from = d.from,
            .to = d.to,
            .started_ns = 0,
            .ended_ns = 0,
            .title = .{},
        }, .facts = .{} } } };
        const out = &self.reply.read.receipts_get;
        var unsaid: receipts.tap.Unsaid = .{};
        for (ways) |pieces| unsaid.add(unsaidOf(pieces));
        putUnsaid(out, &unsaid.only(.disk_tap));
        // Both ways may hold one gap: it is told once.
        var told: std.AutoHashMapUnmanaged(struct { *const receipt_index.Index, u64 }, void) = .empty;
        for (ways) |pieces| {
            var src: PieceSource = .{ .engine = self, .pieces = pieces, .section_mask = receipts.sectionBit(.gaps) };
            defer src.deinit();
            while (try src.next()) |l| {
                const index = pieces[src.piece].p.index;
                if (!index.taps.saysFilesMissing(l)) continue;
                if ((try told.getOrPut(arena, .{ index, l.seq })).found_existing) continue;
                if (self.linesLeak(l[0..1])) return self.refuse(.not_allowed);
                if (out.facts.isFull()) out.omitted_facts +|= 1 else putFact(out, .gap, try receipts.factText(arena, l, guarded));
            }
        }
        return .reply;
    }

    /// The rows of a diff a page of which was handed out and whose last was not, so that its next
    /// pages read no line again, kept while the client that reads them is connected. They are what
    /// the record held when its first page was read, so that every page is of one list; a first page
    /// is always of the record as it is. What the vault searches for may change in between, and a
    /// value it did not search for when the lines were read may be in any of them.
    const KeptDiff = struct {
        computer: api.ComputerId,
        from: api.CheckpointId,
        to: api.CheckpointId,
        /// `Vault.values_kept` when the lines of the span were read.
        values_kept: u64,
        /// Holds `rows` and their paths.
        arena: std.heap.ArenaAllocator,
        rows: []const DiffFold,
        /// The connection its pages are handed to: when it closes, nothing asks for the next one.
        reader: ?*const Conn,
        /// The turn a page of it was handed out in last.
        turn: u64,

        /// Whether `d` asks for the rows after some of these: from a row there is, past the
        /// first. A first page is always read again, and so is one at a place no page ends.
        fn answers(k: *const KeptDiff, d: *const api.Diff, vault: *const secret_vault.Vault) bool {
            const after = d.after orelse return false;
            if (after == 0 or after >= k.rows.len) return false;
            return k.computer == d.computer and k.from == d.from and k.to == d.to and k.values_kept == vault.values_kept;
        }
    };

    /// The most diffs kept at once. A client past them takes the place of the one that has asked for
    /// no page for longest, whose next page reads the record again.
    const kept_diffs_max = 8;

    fn keptDiffOf(self: *Engine, reader: ?*const Conn) ?*KeptDiff {
        for (&self.kept_diffs) |*slot| if (slot.*) |*k| if (k.reader == reader) return k;
        return null;
    }

    fn dropKeptDiff(self: *Engine, reader: ?*const Conn) void {
        for (&self.kept_diffs) |*slot| if (slot.*) |*k| if (k.reader == reader) {
            k.arena.deinit();
            slot.* = null;
        };
    }

    fn dropKeptDiffs(self: *Engine) void {
        for (&self.kept_diffs) |*slot| if (slot.*) |*k| {
            k.arena.deinit();
            slot.* = null;
        };
    }

    /// A place for the rows of one more diff.
    fn placeForDiff(self: *Engine) *?KeptDiff {
        var oldest: *?KeptDiff = &self.kept_diffs[0];
        for (&self.kept_diffs) |*slot| {
            const k = if (slot.*) |*k| k else return slot;
            if (k.turn < oldest.*.?.turn) oldest = slot;
        }
        oldest.*.?.arena.deinit();
        oldest.* = null;
        return oldest;
    }

    /// The files that changed from checkpoint `d.from` to `d.to`, as the disk tap's
    /// `file_change` facts between them say, a page from row `d.after` on. Compares any two
    /// checkpoints in `d.computer`'s lineage (ancestor-descendant, sibling branches after a
    /// restore, reverse order, or across forks; `mvp-api-v3`). A first page reads the record;
    /// those after it are read from the rows it made (`KeptDiff`). What the record is missing of
    /// them is asked for apart (`api.diff_gaps`), while another reading may be under way: it leaves
    /// the rows kept for that one alone.
    fn checkpointDiff(self: *Engine, d: *const api.Diff) RecordError!Answered {
        if (d.after == api.diff_gaps) return self.diffGaps(d);
        const reader = self.asking;
        const known = if (self.keptDiffOf(reader)) |k| k.answers(d, &self.rt.vault) else false;
        if (!known) {
            self.dropKeptDiff(reader);
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer arena.deinit();
            const rows = try self.diffRows(arena.allocator(), d) orelse {
                arena.deinit();
                return self.refuse(.not_allowed);
            };
            self.placeForDiff().* = .{ .computer = d.computer, .from = d.from, .to = d.to, .values_kept = self.rt.vault.values_kept, .arena = arena, .rows = rows, .reader = reader, .turn = 0 };
        }
        const kept = self.keptDiffOf(reader).?;
        self.diff_turns += 1;
        kept.turn = self.diff_turns;
        const rows = kept.rows;

        self.reply.* = .{ .read = .{ .checkpoints_diff = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.checkpoints_diff;
        var at: usize = if (d.after) |a| @as(usize, a) else 0;
        while (at < rows.len) : (at += 1) {
            if (out.rows.isFull()) {
                out.next = std.math.cast(u32, at) orelse return self.refuse(.invalid_input);
                break;
            }
            const row = rows[at];
            out.rows.append(.{
                .path = api.Path.init(row.path) catch |err| switch (err) {
                    // `shownRows` cuts every path to the bound.
                    error.TooLong => unreachable,
                },
                .kind = row.kind,
                .size_before = row.size_before,
                .size_after = row.size_after,
            }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        // The last page was handed out: nothing asks for the rows again.
        if (out.next == null) self.dropKeptDiff(reader);
        return .reply;
    }

    /// `rows`, each with its file's name as a person reads it in place of its key, sorted by it:
    /// no two read alike (`Names`). Where a name written escaped, or cut in its line, would read as
    /// another, it says that it is, or which it is.
    fn shownRows(arena: std.mem.Allocator, rows: []const DiffFold, guarded: ?*const recorder.search.Guard) error{OutOfMemory}![]const DiffFold {
        const Row = struct {
            fold: DiffFold,
            name: recorder.named.Shown,
            alike: bool = false,

            /// Whether its text is its name, whole.
            fn whole(r: *const @This()) bool {
                return !r.name.escaped and !r.name.cut and r.name.text.len <= api.Path.capacity;
            }

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return switch (std.mem.order(u8, a.fold.path, b.fold.path)) {
                    .lt => true,
                    .gt => false,
                    .eq => if (a.whole() != b.whole()) a.whole() else if (a.name.escaped != b.name.escaped) b.name.escaped else switch (std.mem.order(u8, a.name.digest, b.name.digest)) {
                        .lt => true,
                        .gt => false,
                        .eq => std.mem.lessThan(u8, a.name.text, b.name.text),
                    },
                };
            }
        };
        var names: Names = .{ .arena = arena, .guard = guarded, .max = api.Path.capacity };
        const list = try arena.alloc(Row, rows.len);
        for (rows, list) |row, *n| {
            n.* = .{ .fold = row, .name = try recorder.named.shown(arena, row.path) };
            n.fold.path = try names.written(&n.name, "");
        }
        std.mem.sort(Row, list, {}, Row.lessThan);
        for (list, 0..) |*n, i| {
            n.alike = (i > 0 and std.mem.eql(u8, list[i - 1].fold.path, n.fold.path)) or
                (i + 1 < list.len and std.mem.eql(u8, list[i + 1].fold.path, n.fold.path));
        }
        // The names that are their own text have it first.
        for ([_]bool{ true, false }) |whole| {
            for (list) |*n| if (n.whole() == whole) {
                n.fold.path = try names.give(&n.name, n.alike);
            };
        }
        const out = try arena.alloc(DiffFold, rows.len);
        for (list, out) |*n, *row| row.* = n.fold;
        return out;
    }

    /// Every row of the diff `d` asks for, sorted by path, made in `out` with their paths. Null
    /// when a text between the two checkpoints holds a secret's value.
    fn diffRows(self: *Engine, out: std.mem.Allocator, d: *const api.Diff) RecordError!?[]const DiffFold {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);

        const between = try self.piecesBetween(arena, &loaded, d);
        const base_pieces = between.base;
        const from_pieces = between.from;
        const to_pieces = between.to;

        var base_fold: DiffFolder = .init(arena, self.gpa);
        defer base_fold.deinit();
        // What came before the span gives no row: no text of it is in the answer.
        _ = try self.foldChanges(base_pieces, &base_fold, .before);

        const rows: []const DiffFold = if (from_pieces.len == 0) blk: {
            if (!try self.foldChanges(to_pieces, &base_fold, .in_span)) return null;
            break :blk try base_fold.rows();
        } else blk: {
            var from_side = try base_fold.branch();
            defer from_side.deinit();
            if (!try self.foldChanges(from_pieces, &from_side, .in_span)) return null;
            if (!try self.foldChanges(to_pieces, &base_fold, .in_span)) return null;
            break :blk try from_side.rowsAcross(&base_fold);
        };

        // Copied out of the arena the lines were folded in, which holds far more than the rows.
        const held = self.guard();
        const kept = try out.dupe(DiffFold, try shownRows(arena, rows, if (held) |*g| g else null));
        for (kept) |*row| row.path = try out.dupe(u8, row.path);
        return kept;
    }

    /// Folds the `file_change` facts of `pieces`, before the span a diff is of or in it. False
    /// when a text of the span holds a secret's value.
    fn foldChanges(self: *Engine, pieces: []const Piece, folder: *DiffFolder, place: enum { before, in_span }) RecordError!bool {
        var src: PieceSource = .{ .engine = self, .pieces = pieces, .section_mask = receipts.sectionBit(.file_diffs) };
        defer src.deinit();
        while (try src.next()) |l| {
            if (!isFileChange(l)) continue;
            switch (place) {
                .before => try folder.before(l),
                .in_span => {
                    if (self.linesLeak(l[0..1])) return false;
                    try folder.inSpan(l);
                },
            }
        }
        return true;
    }

    fn receiptsList(self: *Engine, l: *const api.ReceiptsList) RecordError!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const p = try self.indexed(arena.allocator(), l.computer);
        self.reply.* = .{ .read = .{ .receipts_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.receipts_list;
        const taken = p.taken();
        var max_cp: u64 = 0;
        for (taken, 0..) |m, idx| {
            const strictly_new = m.checkpoint > max_cp;
            if (strictly_new) max_cp = m.checkpoint;
            if (l.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            // O(1) index on monotonically increasing checkpoint ids; fall back to `takenOf` only
            // if a crafted record repeated an earlier checkpoint id.
            const at = if (strictly_new) idx else p.index.takenOf(m.checkpoint).?;
            const to = taken[at];
            const before: Before = if (at > 0 and to.parent == taken[at - 1].checkpoint) .{ .taken = taken[at - 1] } else try self.beforeOf(arena.allocator(), &loaded, l.computer, &p, to);
            if (l.since_ns) |since| if (to.time_ns < since) continue;
            if (l.until_ns) |until| if (to.time_ns >= until) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            const line = try self.lineAt(arena.allocator(), &loaded, &p, to.at);
            // The title holds the label: refused as `checkpointList` refuses it, and as the
            // receipt that ends at this checkpoint is.
            if (self.linesLeak(line[0..1])) return self.refuse(.not_allowed);
            out.rows.append(try self.titled(summaryOfSpan(.{
                .id = to.checkpoint,
                .computer = l.computer,
                .from = switch (before) {
                    .start => null,
                    .taken => |f| f.checkpoint,
                    .lost => |f| f,
                },
                .to = to.checkpoint,
                .started_ns = switch (before) {
                    .start => p.index.first_time_ns.?,
                    .taken => |f| f.time_ns,
                    // When it began is lost with the line.
                    .lost => to.time_ns,
                },
                .ended_ns = to.time_ns,
                .label = labelOf(line),
            }))) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// The texts of the records one read loaded, freed together once it has answered: the lines
    /// of its receipt point into them.
    const Loaded = struct {
        texts: std.ArrayList([]u8) = .empty,
        /// The segment read last, kept open: lines read one by one are mostly of one segment.
        seg_fd: recorder.SegmentFd = .{},

        fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
            l.seg_fd.close();
            for (l.texts.items) |t| gpa.free(t);
            l.texts.deinit(gpa);
        }
    };

    /// A receipt found: its summary, and its lines, or, for an export, none, with the pieces of
    /// the record that hold them.
    const Resolved = struct { receipt: receipts.Receipt, computer: api.ComputerId, pieces: []const Piece };
    /// Whether a receipt's lines are read and kept, or left in the record for a `PieceSource`.
    const LinesWanted = enum { kept, left };

    /// The receipt `target` names, for `receipts.get` and `receipts.export` alike: the one that
    /// ends at a checkpoint, or the span between two.
    fn resolveReceipt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, target: api.ReceiptGet, wanted: LinesWanted) RecordError!Resolved {
        return switch (target) {
            .by_id => |id| self.findReceipt(arena, loaded, id, wanted),
            .between => |b| self.receiptAcross(arena, loaded, b, wanted),
        };
    }

    /// The receipt named `id`, searched for in every computer's record of this history. A record
    /// that does not read is said so by name, never taken for one without the receipt.
    fn findReceipt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, id: api.ReceiptId, wanted: LinesWanted) RecordError!Resolved {
        for (self.rt.recording.computers.keys()) |computer| {
            const p = try self.indexed(arena, @fromBackingInt(computer));
            const at = p.index.takenOf(@backingInt(id)) orelse continue;
            const taken = p.taken();
            const from: ?receipt_index.Taken = switch (try self.beforeOf(arena, loaded, @fromBackingInt(computer), &p, taken[at])) {
                .start => null,
                .taken => |parent| parent,
                .lost => |parent| return self.receiptAfterLoss(arena, loaded, &p, parent, taken[at], @fromBackingInt(computer), wanted),
            };
            return self.receiptOfSpan(arena, loaded, &p, from, taken[at], @fromBackingInt(computer), wanted);
        }
        return error.UnknownReceipt;
    }

    /// The receipt that ends at `to`, taken after the checkpoint `lost`, whose line the record lost:
    /// what the record holds from the line on that says so.
    fn receiptAfterLoss(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, lost: u64, to: receipt_index.Taken, computer: api.ComputerId, wanted: LinesWanted) RecordError!Resolved {
        const taps = &p.index.taps;
        const after = (taps.lossBefore(to.at.seq) orelse 1) - 1;
        const pieces = try arena.dupe(Piece, try causalPieces(arena, p, null, to));
        for (pieces) |*pc| {
            pc.after = @max(pc.after, after);
            if (pc.cut) |*c| c.look_after = @max(c.look_after, after);
            if (pc.named) |*d| {
                // The lines that name a checkpoint from before `lost` are of others.
                d.stretch.before = @max(d.stretch.before, lost);
                const w = taps.window(&d.stretch, null) orelse .{ pc.after, pc.after };
                d.after = w[0];
                d.upto = w[1];
            }
        }
        var r = try self.receiptOf(arena, loaded, p, null, p, to, computer, pieces, wanted);
        r.receipt.from_checkpoint = lost;
        r.receipt.from_lost = true;
        return r;
    }

    fn receiptOfSpan(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken, computer: api.ComputerId, wanted: LinesWanted) RecordError!Resolved {
        const pieces = try causalPieces(arena, p, from, to);
        return self.receiptOf(arena, loaded, p, from, p, to, computer, pieces, wanted);
    }

    /// A stretch of one computer's record a receipt holds: the lines after `after` up to `upto`;
    /// with `cut`, for a checkpoint that names cutoffs of its sources' counts, those read from
    /// `cut.look_after`, one stretch further back and never across a restore, that
    /// `receipts.inStretch` keeps, by the cutoffs the lines at `cut.end` and `cut.from` name.
    /// With `named`, once lines of the helper's sources name checkpoints, those lines and the gaps
    /// of their counts are the ones `receipts.tap` keeps for the stretch, read from `named.after` to
    /// `named.upto`: they come before or after the checkpoint's own line, which a piece after this
    /// one holds. `unsaid`: what the stretch says that no line does.
    const Piece = struct {
        p: Indexed,
        after: u64,
        upto: u64,
        cut: ?struct { look_after: u64, end: recorder.Located, from: ?recorder.Located } = null,
        named: ?struct {
            stretch: receipts.tap.Stretch,
            /// The stretch before it, when it is of the same answer.
            told: ?receipts.tap.Stretch,
            after: u64,
            upto: u64,
        } = null,
        unsaid: receipts.tap.Unsaid = .{},

        fn placedAfter(pc: *const Piece) u64 {
            return if (pc.cut) |c| c.look_after else pc.after;
        }

        /// The lines read for the piece: after this one, up to `readUpto`.
        fn readAfter(pc: *const Piece) u64 {
            return if (pc.named) |d| @min(d.after, pc.placedAfter()) else pc.placedAfter();
        }

        fn readUpto(pc: *const Piece) u64 {
            return if (pc.named) |d| @max(d.upto, pc.upto) else pc.upto;
        }

        /// Whether a line read for the piece may not be of it.
        fn sifts(pc: *const Piece) bool {
            return pc.cut != null or pc.named != null;
        }

        /// Whether `l`, a line read for the piece, is of it; the cutoffs are those `cut` names.
        fn holds(pc: *const Piece, l: *const receipts.Line, from_cuts: *const receipts.Cutoffs, end_cuts: *const receipts.Cutoffs) bool {
            if (pc.named) |*d| {
                if (l.seq == d.stretch.seq) return false;
                if (pc.p.index.taps.holds(l, &d.stretch, if (d.told) |*t| t else null)) |held| return held;
                if (l.seq <= pc.placedAfter() or l.seq > pc.upto) return false;
            }
            return receipts.inStretch(l, pc.after, from_cuts, end_cuts);
        }
    };

    /// The stretches of `p`'s record on the path from `from` to `to`, oldest first. A restore
    /// begins a new stretch at the line that says so, which names both the checkpoint left and
    /// the one gone back to.
    fn causalPieces(arena: std.mem.Allocator, p: *const Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken) RecordError![]const Piece {
        var pieces: std.ArrayList(Piece) = .empty;
        const start_seq = if (from) |f| f.at.seq else 0;
        var end = to;
        while (end.at.seq != start_seq) {
            if (end.at.seq < start_seq) return error.UnknownCheckpoint;
            const previous = p.parentOfTaken(end);
            const previous_seq = if (previous) |parent| parent.at.seq else 0;
            if (previous_seq >= end.at.seq) return error.Damaged;
            if (previous_seq < start_seq) return error.UnknownCheckpoint;
            const after = @max(previous_seq, end.restored_at -| 1);
            // Skip reading checkpoint lines from disk when neither boundary carries source cutoffs.
            const has_cut = end.has_cutoffs or (if (previous) |pv| pv.has_cutoffs else false);
            const last = if (pieces.items.len > 0) &pieces.items[pieces.items.len - 1] else null;
            const taps = &p.index.taps;
            const stretch = taps.stretchOf(end.checkpoint);
            const unsaid: receipts.tap.Unsaid = if (stretch) |*s| taps.said(s) else .{};
            if (has_cut or (stretch != null and taps.names())) {
                const before_previous = if (previous) |pv| (if (p.parentOfTaken(pv)) |pp| pp.at.seq else 0) else 0;
                var piece: Piece = .{ .p = p.*, .after = after, .upto = end.at.seq, .unsaid = unsaid };
                if (has_cut) piece.cut = .{
                    .look_after = @max(before_previous, end.restored_at -| 1),
                    .end = end.at,
                    .from = if (previous) |pv| pv.at else null,
                };
                if (stretch) |*s| if (taps.names()) {
                    const told = if (previous) |pv| (if (pv.at.seq > start_seq) taps.stretchOf(pv.checkpoint) else null) else null;
                    const w = taps.window(s, if (told) |*t| t else null) orelse .{ after, after };
                    piece.named = .{ .stretch = s.*, .told = told, .after = w[0], .upto = w[1] };
                    // The stretch ends with the checkpoint's own line.
                    try pieces.append(arena, .{ .p = p.*, .after = end.at.seq - 1, .upto = end.at.seq });
                };
                try pieces.append(arena, piece);
            } else if (last != null and last.?.after == end.at.seq and !last.?.sifts()) {
                // Adjacent stretches share one record read.
                last.?.after = after;
                last.?.unsaid.add(unsaid);
            } else {
                try pieces.append(arena, .{ .p = p.*, .after = after, .upto = end.at.seq, .unsaid = unsaid });
            }
            end = previous orelse break;
        }
        std.mem.reverse(Piece, pieces.items);
        return pieces.items;
    }

    /// The cutoffs the checkpoint line `at` of `scope` names, its text read, checked and let go.
    /// `arena` holds the line while it is read.
    fn cutsAt(self: *Engine, arena: std.mem.Allocator, seg_fd: *recorder.SegmentFd, scope: *const recorder.Scope, at: recorder.Located) recorder.QueryError!receipts.Cutoffs {
        const text = try scope.readLineWith(self.gpa, seg_fd, at);
        defer self.gpa.free(text);
        const lines = try receipts.parseLines(arena, text);
        if (lines.len != 1) return error.Damaged;
        return .of(&lines[0]);
    }

    /// Every line `pieces` hold, read and kept: for `receipts.get`, whose answer holds its first
    /// facts. An export reads them a part at a time (`PieceSource`).
    fn linesOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, pieces: []const Piece) RecordError![]const receipts.Line {
        var spans: std.ArrayList([]const receipts.Line) = .empty;
        var count: usize = 0;
        for (pieces) |*pc| {
            const window = try self.spanOf(arena, loaded, &pc.p, pc.readAfter(), pc.readUpto());
            const lines = if (pc.sifts()) blk: {
                const scope = pc.p.scope orelse return error.Damaged;
                const end_cuts: receipts.Cutoffs = if (pc.cut) |c| try self.cutsAt(arena, &loaded.seg_fd, scope, c.end) else .{};
                const from: ?recorder.Located = if (pc.cut) |c| c.from else null;
                const from_cuts: receipts.Cutoffs = if (from) |f| try self.cutsAt(arena, &loaded.seg_fd, scope, f) else .{};
                var kept: std.ArrayList(receipts.Line) = .empty;
                for (window) |*l| if (pc.holds(l, &from_cuts, &end_cuts)) try kept.append(arena, l.*);
                break :blk kept.items;
            } else window;
            if (pieces.len == 1) return lines;
            try spans.append(arena, lines);
            count += lines.len;
        }
        const lines = try arena.alloc(receipts.Line, count);
        var at: usize = 0;
        for (spans.items) |span| {
            @memcpy(lines[at..][0..span.len], span);
            at += span.len;
        }
        return lines;
    }

    /// The receipt from `from`, a checkpoint of `from_p`'s record, or from the start, to `to`, one
    /// of `p`'s, that holds `lines`. The times of the two checkpoints are read from their lines.
    fn receiptOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, from_p: *const Indexed, from: ?receipt_index.Taken, p: *const Indexed, to: receipt_index.Taken, computer: api.ComputerId, pieces: []const Piece, wanted: LinesWanted) RecordError!Resolved {
        const lines: []const receipts.Line = switch (wanted) {
            .kept => try self.linesOf(arena, loaded, pieces),
            .left => &.{},
        };
        const from_line: ?*const receipts.Line = if (from) |f| try self.lineAt(arena, loaded, from_p, f.at) else null;
        const to_line = try self.lineAt(arena, loaded, p, to.at);
        return .{ .computer = computer, .pieces = pieces, .receipt = .{
            .id = to.checkpoint,
            .computer = p.name,
            .from_checkpoint = if (from) |f| f.checkpoint else null,
            .to_checkpoint = to.checkpoint,
            .from_time = if (from_line) |l| l.time else null,
            .to_time = to_line.time,
            .from_time_ns = if (from) |f| f.time_ns else null,
            .to_time_ns = to.time_ns,
            .lines = lines,
            .unsaid = unsaidOf(pieces),
        } };
    }

    fn unsaidOf(pieces: []const Piece) receipts.tap.Unsaid {
        var out: receipts.tap.Unsaid = .{};
        for (pieces) |*pc| out.add(pc.unsaid);
        return out;
    }

    /// The receipt from `b.from` to `b.to`, a checkpoint taken of `b.computer`. `from` is taken
    /// of `b.computer` before `to`, or of a computer it descends from by forks, at or before the
    /// checkpoint the fork on the way down was made from. A fork may be made at a checkpoint its
    /// source did not take but holds from its own source: no line of that source is then on the
    /// way, which goes on up to the computer that took the checkpoint. The receipt holds, oldest
    /// first, the lines of the computer `from` was taken of, after `from` up to the checkpoint
    /// the way down leaves it at, those of every computer below it whose lines are on the way,
    /// up to the checkpoint it was left at, and those of `b.computer` up to `to`. A checkpoint
    /// of a sibling, or one taken of an ancestor after the way down left it, is on no such way:
    /// `unknown_checkpoint`. Parents that go round are damage: `log_damaged`.
    fn receiptAcross(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, b: api.ReceiptBetween, wanted: LinesWanted) RecordError!Resolved {
        const target = try self.indexed(arena, b.computer);
        const from = @backingInt(b.from);
        const to = @backingInt(b.to);
        // No checkpoint is numbered 0.
        if (from == 0) return error.UnknownCheckpoint;
        const to_at = target.index.takenOf(to) orelse return error.UnknownCheckpoint;
        const to_mark = target.taken()[to_at];
        if (target.index.takenOf(from)) |from_at| {
            return self.receiptOfSpan(arena, loaded, &target, target.taken()[from_at], to_mark, b.computer, wanted);
        }
        // The lines of each computer on the way, newest first: those after a line, up to a line.
        const Part = struct { p: Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken };
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(arena, .{ .p = target, .from = null, .to = to_mark });
        var walked: std.ArrayList(u64) = .empty;
        try walked.append(arena, @backingInt(b.computer));
        var child_id = b.computer;
        var child = target;
        // The checkpoint the child was forked at, when its parent did not take it: the parent
        // holds it from a computer above it, which it was forked from at that checkpoint or a
        // later one, since checkpoints are numbered in the order they are taken.
        var through: ?u64 = null;
        const First = struct { p: Indexed, mark: receipt_index.Taken };
        const first: First = while (true) {
            // At the top of the lineage, `from` was not on the way.
            const step = try self.stepForkParent(arena, loaded, &walked, child_id, &child, through, error.UnknownCheckpoint) orelse return error.UnknownCheckpoint;
            const from_at = step.indexed.index.takenOf(from);
            if (step.indexed.index.takenOf(step.held)) |fork_at| {
                const fork_mark = step.indexed.taken()[fork_at];
                if (step.held == from) break .{ .p = step.indexed, .mark = fork_mark };
                if (from_at) |f_at| {
                    const f = step.indexed.taken()[f_at];
                    try parts.append(arena, .{ .p = step.indexed, .from = f, .to = fork_mark });
                    break .{ .p = step.indexed, .mark = f };
                }
                try parts.append(arena, .{ .p = step.indexed, .from = null, .to = fork_mark });
                through = null;
            } else {
                // None of the parent's lines is on the way, and a checkpoint it took is after.
                if (from_at != null) return error.UnknownCheckpoint;
                through = step.held;
            }
            child_id = step.computer;
            child = step.indexed;
        };
        // Each part's stretches, now that the way is known, oldest first.
        var pieces: std.ArrayList(Piece) = .empty;
        var i = parts.items.len;
        while (i > 0) {
            i -= 1;
            const part = &parts.items[i];
            const part_pieces = try causalPieces(arena, &part.p, part.from, part.to);
            try pieces.appendSlice(arena, part_pieces);
        }
        // `first` is checkpoint `from`, taken of the computer the way starts at.
        return self.receiptOf(arena, loaded, &first.p, first.mark, &target, to_mark, b.computer, pieces.items, wanted);
    }

    const Fork = struct { computer: api.ComputerId, checkpoint: u64 };

    /// Where `computer`, whose record is `p`, was forked from, as the `computer_added` line of
    /// its record says. A line written before lines named the parent computer names only the
    /// checkpoint: the parent is then the one the state names, or the computer whose record took
    /// that checkpoint. A record with neither falls back on the state. A parent named in part,
    /// one that is the computer itself, or one that is not a number is damage. Null for a
    /// computer set up, not forked.
    fn originOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, computer: api.ComputerId, p: *const Indexed) RecordError!?Fork {
        const added = p.index.added orelse return self.liveOrigin(computer);
        const line = try self.lineAt(arena, loaded, p, added);
        return switch (try receipts.Origin.of(line, @backingInt(computer))) {
            .unsaid => self.liveOrigin(computer),
            .set_up => null,
            .fork => |f| .{ .computer = @fromBackingInt(f.computer), .checkpoint = f.checkpoint },
            .fork_of_unnamed => |checkpoint| self.legacyParent(arena, computer, checkpoint),
        };
    }

    /// Whether nothing says any more where `computer`, whose record is `p`, came from: it was removed, and
    /// its record lost the line that said so.
    fn originLost(self: *const Engine, computer: api.ComputerId, p: *const Indexed) bool {
        return p.index.added == null and indexOf(&self.rt.store.state.computers, computer) == null;
    }

    /// Where `computer` was forked from, as its row in the state says.
    fn liveOrigin(self: *const Engine, computer: api.ComputerId) RecordError!?Fork {
        const st = self.rt.store.state;
        const i = indexOf(&st.computers, computer) orelse return error.Damaged;
        const row = &st.computers.items[i];
        const pc = row.parent_computer orelse return if (row.parent_checkpoint == null) null else error.Damaged;
        const cp = row.parent_checkpoint orelse return error.Damaged;
        if (pc == computer) return error.Damaged;
        return .{ .computer = pc, .checkpoint = @backingInt(cp) };
    }

    /// The computer `computer` was forked from at `checkpoint`, for a record whose line names
    /// only the checkpoint: the one the state names, or else the computer whose record took it.
    /// A record that does not read is passed over; if it was the real parent, no other record
    /// took `checkpoint`, so the scan still ends with `log_damaged`.
    fn legacyParent(self: *Engine, arena: std.mem.Allocator, computer: api.ComputerId, checkpoint: u64) RecordError!?Fork {
        const st = self.rt.store.state;
        if (indexOf(&st.computers, computer)) |i| {
            const row = &st.computers.items[i];
            if (row.parent_computer) |pc| if (row.parent_checkpoint) |cp| {
                const at: u64 = @backingInt(cp);
                if (at == checkpoint and pc != computer) return .{ .computer = pc, .checkpoint = checkpoint };
            };
        }
        const own: u64 = @backingInt(computer);
        for (self.rt.recording.computers.keys()) |other| {
            if (other == own) continue;
            const q = self.indexed(arena, @fromBackingInt(other)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Damaged, error.ReadFailed, error.NameTooLong, error.VersionUnsupported => continue,
                error.UnknownComputer, error.UnknownCheckpoint, error.UnknownReceipt => continue,
            };
            if (q.index.takenOf(checkpoint) != null) return .{ .computer = @fromBackingInt(other), .checkpoint = checkpoint };
        }
        return error.Damaged;
    }

    fn receiptGet(self: *Engine, g: *const api.ReceiptGet) RecordError!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const found = try self.resolveReceipt(arena, &loaded, g.*, .kept);
        return self.putReceipt(arena, &found.receipt, found.computer);
    }

    /// `summary` with its title searched last, as it is handed out: the label in it was searched
    /// by itself.
    fn titled(self: *const Engine, summary: api.ReceiptSummary) error{OutOfMemory}!api.ReceiptSummary {
        const g = self.guard() orelse return summary;
        const title = summary.title.slice();
        const label_at = std.mem.indexOf(u8, title, ", ") orelse return summary;
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try receipts.writeSearched(&out.writer, &g, title[0 .. label_at + 2], title[label_at + 2 ..]);
        var with = summary;
        with.title = api.ReceiptTitle.init(io.printable.cut(out.written(), api.ReceiptTitle.capacity)) catch |err| switch (err) {
            // `cut` gives at most the bound.
            error.TooLong => unreachable,
        };
        return with;
    }

    /// A receipt as the protocol carries it: its first facts, each as one line of text cut to fit
    /// where a character ends, and how many facts come after them. A gap is a fact of the record,
    /// so nothing but the count says that facts were left out.
    fn putReceipt(self: *Engine, arena: std.mem.Allocator, r: *const receipts.Receipt, computer: api.ComputerId) error{OutOfMemory}!Answered {
        // Checked before any fact is copied: a refused receipt leaves no text of it in the
        // answer, nor in `arena`.
        if (self.linesLeak(r.lines)) return self.refuse(.not_allowed);
        self.reply.* = .{ .read = .{ .receipts_get = .{ .summary = try self.titled(summaryOfReceipt(r, computer)), .facts = .{} } } };
        const held = self.guard();
        const guarded = if (held) |*g| g else null;
        const out = &self.reply.read.receipts_get;
        // First, so that no flood of facts leaves it out.
        putUnsaid(out, &r.unsaid);
        for (r.lines) |*l| {
            const kind = factKind(l) orelse continue;
            if (out.facts.isFull()) out.omitted_facts +|= 1 else putFact(out, kind, try receipts.factText(arena, l, guarded));
        }
        return .reply;
    }

    fn putUnsaid(out: *api.Receipt, unsaid: *const receipts.tap.Unsaid) void {
        var buf: [receipts.unsaid_max][]const u8 = undefined;
        for (receipts.unsaidTexts(unsaid, &buf)) |text| putFact(out, .gap, text);
    }

    /// One more fact of a receipt with room for it, its text cut to fit where a character ends.
    fn putFact(out: *api.Receipt, kind: api.FactKind, text: []const u8) void {
        out.facts.appendAssumeCapacity(.{
            .kind = kind,
            .text = api.FactText.init(io.printable.cut(text, api.FactText.capacity)) catch |err| switch (err) {
                // `cut` gives at most the bound.
                error.TooLong => unreachable,
            },
        });
    }

    fn receiptExport(self: *Engine, e: *const api.ReceiptExport) RecordError!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dest: ?[]const u8 = if (e.dest_path) |*d| d.checkedSlice() orelse return self.refuse(.invalid_input) else null;
        switch (e.format) {
            .bundle => if (dest == null) return self.refuse(.invalid_input),
            .markdown, .jsonl => {},
        }
        const pinned: ?PinnedDest = if (dest) |d| switch (self.pinDest(d, e.format)) {
            .ok => |p| p,
            .refused => |code| return self.refuse(code),
        } else null;
        defer if (pinned) |p| self.ops.close(p.parent_fd);
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        // The lines stay in the record: the export reads them a part at a time, once for each
        // part of what it writes, and holds a part of its span, never all of it.
        const found = try self.resolveReceipt(arena, &loaded, e.target, .left);
        var src: PieceSource = .{ .engine = self, .pieces = found.pieces };
        const held = self.guard();
        const guarded = if (held) |*g| g else null;
        defer src.deinit();
        // Every line is checked whole before a byte is written. The same pass finds which sections
        // have lines and what each host was sent, so the writers never read for either.
        var leak_scratch = LeakScratch.init(self.gpa);
        defer leak_scratch.deinit(self.gpa);
        var sections_present: u8 = 0;
        var host_acc: receipts.HostAcc = .{};
        while (true) {
            if (src.chunk_pos >= src.chunk.items.len) {
                if (!try src.refill()) break;
                if (src.trySkipCleanChunk()) |mask| {
                    sections_present |= mask;
                    continue;
                }
            }
            const item = try src.nextRawWithMeta() orelse break;
            const is_hosts = switch (item.section) {
                .hosts => true,
                .model_calls, .tool_calls, .file_diffs, .gaps, .boundary, .engine, .reports => false,
            };
            switch (try self.checkLineStreaming(&leak_scratch, item.raw, false, if (is_hosts) &host_acc else null, arena)) {
                .clean => {},
                .damaged => return self.refuse(.log_damaged),
                .leaked => return self.refuse(.not_allowed),
            }
            sections_present |= recorder.sectionBit(item.section);
        }
        src.sum = .{
            .sections_present = sections_present,
            .hosts = try host_acc.toSlice(arena, guarded),
        };
        const job: ExportJob = .{ .arena = arena, .r = &found.receipt, .src = &src, .format = e.format, .include_record = e.include_record, .include_diffs = e.include_diffs, .guard = guarded };
        switch (e.format) {
            .markdown, .jsonl => {
                const p = if (pinned) |*pin| pin else {
                    var text: BoundedText = .init(self.gpa, self.opts.export_text_max);
                    defer text.deinit();
                    job.text(&text.w) catch |err| switch (err) {
                        error.WriteFailed => return if (text.out_of_memory) error.OutOfMemory else self.refuse(.source_full),
                        error.OutOfMemory, error.Damaged => |x| return x,
                    };
                    return .{ .chunks = .{ .bytes = try text.toOwnedSlice(), .kind = .export_text } };
                };
                self.ops.writeFileAtomicAtWith(p.parent_fd, p.leaf(), &job, ExportJob.text) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                    error.OutOfMemory, error.Damaged => |x| return x,
                };
            },
            .bundle => {
                const p = &pinned.?;
                writeBundleAtWith(self.ops, p.parent_fd, p.leaf(), &job, p.forbidden()) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                    error.NotAllowed => return self.refuse(.not_allowed),
                    error.OutOfMemory, error.Damaged => |x| return x,
                };
            },
        }
        self.reply.* = .{ .read = .{ .receipts_export = .{ .written = e.dest_path.? } } };
        return .reply;
    }

    const PinnedDest = struct {
        parent_fd: sys.Fd,
        leaf_buf: sys.PathBuf = undefined,
        leaf_len: usize = 0,
        data_ids: [64]sys.Info = undefined,
        data_depth: usize = 0,

        fn leaf(p: *const PinnedDest) [:0]const u8 {
            return p.leaf_buf[0..p.leaf_len :0];
        }

        fn forbidden(p: *const PinnedDest) []const sys.Info {
            return p.data_ids[0..p.data_depth];
        }
    };

    const PinResult = union(enum) {
        ok: PinnedDest,
        refused: api.ErrorCode,
    };

    /// Validates `path` and pins its parent directory descriptor (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`)
    /// by walking every ancestor component from `/`, checking `(dev, ino)` against the engine's
    /// data directory on every descriptor. The path is absolute, names no `.` or `..`, holds no
    /// zero byte, passes through no symbolic link, and is not in the engine's data: an export
    /// never writes over the engine's own files, even if an ancestor directory is swapped to a
    /// symlink while the receipt is streamed.
    fn pinDest(self: *const Engine, path: []const u8, format: api.ExportFormat) PinResult {
        if (path.len < 2 or path[0] != '/' or path[path.len - 1] == '/') return .{ .refused = .invalid_input };
        if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .refused = .invalid_input };
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return .{ .refused = .invalid_input };
        }
        // The data directory, and every directory above it, by device and inode: a path that
        // differs only in case on a volume that ignores case still names the same one.
        var out: PinnedDest = .{ .parent_fd = -1 };
        var data_buf: [sys.path_max]u8 = undefined;
        const data = self.ops.realpath(self.rt.dir.rootZ(), &data_buf) catch return .{ .refused = .not_allowed };
        {
            var at: usize = 1;
            while (at <= data.len) : (at += 1) {
                if (at != data.len and data[at] != '/') continue;
                if (out.data_depth == out.data_ids.len) return .{ .refused = .not_allowed };
                var buf: sys.PathBuf = undefined;
                const prefix = sys.pathZ(&buf, "{s}", .{data[0..at]}) catch return .{ .refused = .not_allowed };
                out.data_ids[out.data_depth] = self.ops.stat(prefix) catch return .{ .refused = .not_allowed };
                out.data_depth += 1;
            }
        }
        const data_id = out.data_ids[out.data_depth - 1];
        const last_slash = std.mem.lastIndexOfScalar(u8, path, '/').?;
        const leaf_z = sys.pathZ(&out.leaf_buf, "{s}", .{path[last_slash + 1 ..]}) catch return .{ .refused = .invalid_input };
        out.leaf_len = leaf_z.len;

        var cur_fd = self.ops.openDir("/") catch return .{ .refused = .not_allowed };
        var keep_fd = false;
        defer if (!keep_fd) self.ops.close(cur_fd);
        const root_info = self.ops.fstat(cur_fd) catch return .{ .refused = .not_allowed };
        if (root_info.sameFile(data_id)) return .{ .refused = .not_allowed };
        if (last_slash > 0) {
            var anc = std.mem.splitScalar(u8, path[1..last_slash], '/');
            while (anc.next()) |part| {
                var part_buf: sys.PathBuf = undefined;
                const part_z = sys.pathZ(&part_buf, "{s}", .{part}) catch return .{ .refused = .invalid_input };
                const next_fd = self.ops.openDirAt(cur_fd, part_z) catch |err| switch (err) {
                    error.NotFound, error.NameTooLong => return .{ .refused = .invalid_input },
                    error.AccessDenied => {
                        const st = self.ops.statAt(cur_fd, part_z) catch return .{ .refused = .not_allowed };
                        return .{ .refused = switch (st.kind) {
                            .file => .invalid_input,
                            .symlink, .socket, .other, .directory => .not_allowed,
                        } };
                    },
                    error.OpenFailed, error.AlreadyExists => return .{ .refused = .not_allowed },
                };
                self.ops.close(cur_fd);
                cur_fd = next_fd;
                const info = self.ops.fstat(cur_fd) catch return .{ .refused = .not_allowed };
                if (info.sameFile(data_id)) return .{ .refused = .not_allowed };
            }
        }

        if (self.ops.statAt(cur_fd, leaf_z)) |info| {
            if (info.sameFile(data_id)) return .{ .refused = .not_allowed };
            switch (info.kind) {
                .symlink, .socket, .other => return .{ .refused = .not_allowed },
                .directory => {
                    switch (format) {
                        .bundle => {},
                        .markdown, .jsonl => return .{ .refused = .invalid_input },
                    }
                    // A bundle swapped in at a directory that holds the data would move it.
                    for (out.forbidden()) |d| {
                        if (info.sameFile(d)) return .{ .refused = .not_allowed };
                    }
                    if (!takesABundleAt(self.ops, cur_fd, leaf_z, out.forbidden())) return .{ .refused = .not_allowed };
                },
                .file => switch (format) {
                    .bundle => return .{ .refused = .invalid_input },
                    .markdown, .jsonl => {},
                },
            }
        } else |err| switch (err) {
            error.NotFound => {},
            error.NameTooLong => return .{ .refused = .invalid_input },
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .{ .refused = .not_allowed },
        }
        out.parent_fd = cur_fd;
        keep_fd = true;
        return .{ .ok = out };
    }
};

/// The files a bundle may hold. Every bundle holds the first two: `.ravine-bundle`, a file only
/// Ravine writes, which tells a bundle apart from a directory of the user's that holds files of the
/// same names, and `receipt.md`.
const bundle_files = [_][]const u8{ bundle_marker, "receipt.md", "record.jsonl", "diffs.json" };
pub const bundle_marker = ".ravine-bundle";
/// What the marker holds: what wrote the bundle, and the version of its form.
pub const bundle_marker_text = "ravine receipt bundle 1\n";

/// Whether a bundle may take the place of the directory `dir` under `parent_fd`: it is empty, or
/// it holds an earlier bundle, `.ravine-bundle` holding what Ravine writes in it, `receipt.md`
/// and perhaps the other files a bundle holds, each a regular file and nothing else. A directory
/// of the user's that holds `receipt.md`, `record.jsonl` or `diffs.json` and no marker never may:
/// it is not Ravine's to replace. Nor may a directory reached through a link, one matching any of
/// `forbidden`, or one that cannot be read.
fn takesABundleAt(ops: *const sys.Sys, parent_fd: sys.Fd, dir: [:0]const u8, forbidden: []const sys.Info) bool {
    comptime std.debug.assert(std.mem.eql(u8, bundle_files[0], bundle_marker));
    comptime std.debug.assert(std.mem.eql(u8, bundle_files[1], "receipt.md"));
    if (forbidden.len > 0) {
        const info = ops.statAt(parent_fd, dir) catch return false;
        for (forbidden) |d| {
            if (info.sameFile(d)) return false;
        }
    }
    const held = ops.filesAmongAt(parent_fd, dir, &bundle_files) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    } orelse return false;
    if (held == 0) return true;
    if (held & 0b11 != 0b11) return false;
    // The marker holds what Ravine writes in it: a file of the user's that bears its name is no
    // marker.
    const dir_fd = ops.openDirAt(parent_fd, dir) catch return false;
    defer ops.close(dir_fd);
    const fd = ops.openAt(dir_fd, bundle_marker, .read) catch return false;
    defer ops.close(fd);
    var text: [bundle_marker_text.len + 1]u8 = undefined;
    const n = ops.readFull(fd, &text) catch return false;
    return std.mem.eql(u8, text[0..n], bundle_marker_text);
}

/// Writes a bundle's files into a new directory beside `dest`, flushed, then puts it at `dest`
/// in one rename or swap: a reader sees the old bundle or the new, never a mix of the two.
///
/// What the swap took from `dest` is checked again: something else may have come there since
/// `pinDest` looked. Anything but an empty directory or an earlier bundle is swapped back to
/// `dest` and the new bundle removed, as `NotAllowed`. Should that swap back fail, what was at
/// `dest` stays beside it under the new directory's name and is never removed.
pub fn writeBundle(ops: *const sys.Sys, dest: []const u8, b: *const receipts.Bundle) (sys.WriteError || error{ NameTooLong, NotAllowed })!void {
    const Bytes = struct {
        b: *const receipts.Bundle,

        pub fn hasRecord(f: *const @This()) bool {
            return f.b.record_jsonl != null;
        }
        pub fn hasDiffs(f: *const @This()) bool {
            return f.b.diffs_json != null;
        }
        pub fn receiptMd(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.receipt_md);
        }
        pub fn recordJsonl(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.record_jsonl.?);
        }
        pub fn diffsJson(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.diffs_json.?);
        }
    };
    const files: Bytes = .{ .b = b };
    return writeBundleWith(ops, dest, &files);
}

/// `writeBundle`, each file's bytes made by `files` as they are written: `receiptMd`, and
/// `recordJsonl` and `diffsJson` when `hasRecord` and `hasDiffs` say the bundle holds them.
pub fn writeBundleWith(ops: *const sys.Sys, dest: []const u8, files: anytype) !void {
    const parent = std.fs.path.dirname(dest) orelse return error.WriteFailed;
    var parent_buf: sys.PathBuf = undefined;
    const pz = try sys.pathZ(&parent_buf, "{s}", .{parent});
    const parent_fd = ops.openDir(pz) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
    };
    defer ops.close(parent_fd);
    var leaf_buf: sys.PathBuf = undefined;
    const leaf_z = try sys.pathZ(&leaf_buf, "{s}", .{std.fs.path.basename(dest)});
    return writeBundleAtWith(ops, parent_fd, leaf_z, files, &.{});
}

/// `writeBundleWith` operating strictly relative to an already-pinned `parent_fd`.
fn writeBundleAtWith(ops: *const sys.Sys, parent_fd: sys.Fd, leaf_z: [:0]const u8, files: anytype, forbidden: []const sys.Info) !void {
    var name_buf: [96]u8 = undefined;
    const staging_name = ops.uniqueName(&name_buf, ".ravine-export-") catch |err| switch (err) {
        error.EntropyFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var staging_buf: sys.PathBuf = undefined;
    const staging_z = try sys.pathZ(&staging_buf, "{s}", .{staging_name});
    try ops.mkdirExclusiveAt(parent_fd, staging_z);
    var placed = false;
    defer if (!placed) removeStagingAt(ops, parent_fd, staging_z);
    {
        const staging_fd = ops.openDirAt(parent_fd, staging_z) catch |err| switch (err) {
            error.NameTooLong => return error.NameTooLong,
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
        };
        defer ops.close(staging_fd);
        try ops.writeFileAtomicAt(staging_fd, bundle_marker, bundle_marker_text);
        const F = @TypeOf(files.*);
        try ops.writeFileAtomicAtWith(staging_fd, "receipt.md", files, F.receiptMd);
        if (files.hasRecord()) try ops.writeFileAtomicAtWith(staging_fd, "record.jsonl", files, F.recordJsonl);
        if (files.hasDiffs()) try ops.writeFileAtomicAtWith(staging_fd, "diffs.json", files, F.diffsJson);
        try ops.flushDirFd(staging_fd);
    }
    const how = try ops.renameOrSwapAt(parent_fd, staging_z, leaf_z);
    placed = true;
    switch (how) {
        .renamed => try ops.flushDirFd(parent_fd),
        .swapped => {
            // What was at `leaf_z` is now where the new bundle was made.
            if (!takesABundleAt(ops, parent_fd, staging_z, forbidden)) {
                _ = try ops.renameOrSwapAt(parent_fd, staging_z, leaf_z);
                removeStagingAt(ops, parent_fd, staging_z);
                try ops.flushDirFd(parent_fd);
                return error.NotAllowed;
            }
            // The old bundle is removed even when the flush fails, so that nothing is left
            // beside `leaf_z`.
            const flushed = ops.flushDirFd(parent_fd);
            removeStagingAt(ops, parent_fd, staging_z);
            try flushed;
        },
    }
}

/// Removes a directory of exported files the engine made under `parent_fd`, and the files in it.
fn removeStagingAt(ops: *const sys.Sys, parent_fd: sys.Fd, dir: [:0]const u8) void {
    if (ops.openDirAt(parent_fd, dir)) |dir_fd| {
        defer ops.close(dir_fd);
        for (bundle_files) |name| {
            var buf: sys.PathBuf = undefined;
            const p = sys.pathZ(&buf, "{s}", .{name}) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            // A file that is not there needs no removing; one that stays is left with its directory.
            ops.unlinkAt(dir_fd, p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
    } else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
    }
    // A directory a file stayed in stays too: it holds an export nobody reads, never data.
    ops.rmdirAt(parent_fd, dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

// ---------------------------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------------------------

/// Whether `number` is the next number of `session`: a call the core has not answered yet. A
/// repeat is answered by the core from what it kept, and the engine stages nothing for it.
fn freshNumber(state: *const core.State, session: u64, number: u64) bool {
    for (state.sessions.constSlice()) |*row| {
        if (row.id != @as(api.SessionId, @fromBackingInt(session))) continue;
        const last = row.last orelse return number == 1;
        return last.number < std.math.maxInt(u64) and number == last.number + 1;
    }
    return false;
}

/// A rule of an extension's manifest as a computer holds it: a rule on the tools a model call to
/// its host turns on, its question its reason, and its extension named. Null when the manifest's
/// rule is one the boundary cannot hold: a fact other than `tool_declared`, or a text longer
/// than a rule holds.
fn ruleOfManifest(extension_id: []const u8, r: *const extensions.manifest.Rule) ?api.Rule {
    if (r.service != 0) return serviceRuleOfManifest(extension_id, r);
    if (!std.mem.eql(u8, r.fact, "tool_declared")) return null;
    return .{
        .id = api.RuleId.init(r.id) catch return null,
        .action = switch (r.action) {
            .allow => .allow,
            .hold => .hold,
            .deny => .deny,
        },
        .host = api.Host.init(r.host) catch return null,
        .method = .{},
        .path = .{},
        .reason = api.RuleReason.init(r.ask orelse "") catch return null,
        .tool = switch (r.match) {
            .any => .any,
            .versioned_prefix => |p| .{ .versioned_prefix = api.ToolKind.init(p) catch return null },
            .equals => |e| .{ .equals = api.ToolKind.init(e) catch return null },
        },
        .extension = api.ExtensionId.init(extension_id) catch return null,
    };
}

/// The rule a manifest's rule on a service of your Mac is on a computer: no host and no tool, the
/// port, the method and path prefix it names, and its field. Null when a part does not fit.
fn serviceRuleOfManifest(extension_id: []const u8, r: *const extensions.manifest.Rule) ?api.Rule {
    var field: ?api.FieldMatch = null;
    if (r.field) |f| {
        var values: api.List(api.FieldValue, api.field_values_max) = .{};
        for (f.values) |v| values.append(api.FieldValue.init(v) catch return null) catch return null;
        field = .{
            .key = api.FieldKey.init(f.key) catch return null,
            .op = switch (f.op) {
                .equals => .equals,
                .prefix => .prefix,
                .suffix => .suffix,
            },
            .values = values,
        };
    }
    return .{
        .id = api.RuleId.init(r.id) catch return null,
        .action = switch (r.action) {
            .allow => .allow,
            .hold => .hold,
            .deny => .deny,
        },
        .host = .{},
        .method = api.RuleMethod.init(r.method) catch return null,
        .path = api.RulePath.init(r.path) catch return null,
        .reason = api.RuleReason.init(r.ask orelse "") catch return null,
        .tool = .none,
        .extension = api.ExtensionId.init(extension_id) catch return null,
        .service = r.service,
        .field = field,
    };
}

/// Whether the state holds a row of extension `id` on any computer, enabled or not.
fn installedAnywhere(st: *const core.State, id: *const api.ExtensionId) bool {
    for (st.extensions.constSlice()) |*row| {
        if (row.id.eql(id)) return true;
    }
    return false;
}

/// The rows of extension `id`, one per computer it is installed on.
fn writeInstallations(s: *std.json.Stringify, st: *const core.State, id: []const u8) std.Io.Writer.Error!void {
    try s.beginArray();
    for (st.extensions.constSlice()) |*row| {
        if (!std.mem.eql(u8, row.id.slice(), id)) continue;
        try s.beginObject();
        try panels.writeObjectFields(s, .{
            .computer = @backingInt(row.computer),
            .digest = &extensions.manifest.digestHex(row.digest),
            .enabled = row.enabled,
        });
        try s.endObject();
    }
    try s.endArray();
}

fn writeInspect(w: *std.Io.Writer, gpa: std.mem.Allocator, entry: *const extensions.registry.Entry, computer: ?api.ComputerId, row: ?*const api.ExtensionRow, plan: ?*const extensions.registry.EnablePlan) std.Io.Writer.Error!void {
    const m = &entry.manifest;
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try panels.writeObjectFields(&s, .{
        .id = m.id,
        .origin = @tagName(entry.origin),
        .digest = &extensions.manifest.digestHex(m.digest),
    });
    try s.objectField("manifest");
    try s.beginWriteRaw();
    try m.writeJson(s.writer);
    s.endWriteRaw();
    try s.objectField("grants");
    try s.beginWriteRaw();
    try m.grants().writeJson(s.writer);
    s.endWriteRaw();
    // The grants as a person reads them, one per line, exactly as the command prints them.
    try s.objectField("grants_text");
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    m.grants().writeText(&text.writer) catch return error.WriteFailed;
    try s.write(text.written());
    // The files it is made of: its manifest, and those beside it that it names, as Ravine ships
    // them. An imported extension is its manifest alone.
    try s.objectField("files");
    try s.beginArray();
    try s.beginObject();
    try panels.writeObjectFields(&s, .{ .name = "manifest.json", .text = m.source });
    try s.endObject();
    switch (entry.origin) {
        .shipped => for (extensions.registry.shipped) |sh| {
            if (!std.mem.eql(u8, sh.id, m.id)) continue;
            for (sh.files) |f| {
                try s.beginObject();
                try panels.writeObjectFields(&s, .{ .name = f.name, .text = f.bytes });
                try s.endObject();
            }
        },
        .imported => {},
    }
    try s.endArray();
    try s.objectField("plan");
    const p = plan orelse {
        try s.write(null);
        return s.endObject();
    };
    try s.beginObject();
    try panels.writeObjectFields(&s, .{
        .computer = if (computer) |id| @backingInt(id) else 0,
        .installed = row != null,
        .enabled = if (row) |r| r.enabled else false,
        .hosts_to_allow = p.hosts_to_allow,
        .hosts_to_read = p.hosts_to_read,
    });
    // The services of your Mac it asks to reach: shown, and never granted by enabling.
    try s.objectField("services_to_reach");
    try s.beginArray();
    for (p.services_to_reach) |svc| {
        try s.beginObject();
        try panels.writeObjectFields(&s, .{ .id = svc.id, .name = svc.name, .port = svc.port });
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("rules_to_add");
    try s.beginArray();
    for (p.rules_to_add) |r| {
        try s.beginObject();
        try panels.writeObjectFields(&s, .{ .id = r.id, .action = @tagName(r.action), .host = r.host, .service = r.service });
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("rules_replaced");
    try s.beginArray();
    for (p.rules_replaced) |r| {
        try s.beginObject();
        try panels.writeObjectFields(&s, .{ .id = r.rule, .action = @tagName(r.action) });
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
}

const chunk_size = @FieldType(api.StateChunk, "bytes").capacity;

fn summaryOf(row: *const api.ComputerRow, driver: drivers.Driver) api.ComputerSummary {
    return .{
        .id = row.id,
        .name = row.name,
        .state = row.state,
        .network_mode = row.network_mode,
        // A driver with no SSH gives no alias, nor one that `ssh` alone does not reach the computer
        // by. It reads no file for it: a list of computers asks for each of them.
        .ssh_alias = if (driver.ssh_alias_fn) |f| f(driver.ctx, row.id, row.name.slice()) orelse .{} else .{},
        .last_checkpoint = row.last_checkpoint,
        .parent_computer = row.parent_computer,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
        .services = row.services,
        .pause_cause = row.pause_cause,
    };
}

/// How a Mac reaches the computer of `row` over SSH, as `driver` says; null with no SSH.
fn sshInfoOf(row: *const api.ComputerRow, driver: drivers.Driver) ?api.SshInfo {
    const f = driver.ssh_info_fn orelse return null;
    return f(driver.ctx, row.id, row.name.slice());
}

/// One file changed between two checkpoints, before it is a row of the answer.
const DiffFold = struct {
    path: []const u8,
    kind: api.DiffKind,
    size_before: ?u64,
    size_after: ?u64,
};

/// Folds `file_change` facts into one row a path (`file_tree.zig`), each path the key of its name, which is
/// the name only of a file named by text (`recorder.named`, `Engine.shownRows`): `added` for a path the span
/// gave a file, `removed` for one gone at its end, `changed` for any other; one that is there on neither side
/// has none. A file that no line names before its first change in the span was there all along. A rename is
/// its old path gone and its new one made, and that of a folder so for each file known in it.
///
/// A change of a file the disk tap had no name for is the change of the file another line of the span
/// names: one still open after its removal, or one whose name came after its data. It is that file's row
/// then, and it has one of its own, `<orphan INO>`, only when no line of the span names it.
const DiffFolder = struct {
    /// What the rows are made in: the request's arena.
    gpa: std.mem.Allocator,
    /// What the files known are held in: a path made and removed again and again before the span holds
    /// memory only while it is there.
    kept: std.mem.Allocator,
    files: file_tree.Tree,
    /// The names of the fact read last, when they are not text in its line.
    path_buf: std.ArrayList(u8) = .empty,
    old_buf: std.ArrayList(u8) = .empty,
    inode_buf: [32]u8 = undefined,
    /// Each file a line of the span names.
    named: std.AutoHashMapUnmanaged(file_tree.Id, void) = .empty,
    /// Each file the span changed with no name for it, and its size then; null when a line that named it
    /// said its size since.
    nameless: std.AutoArrayHashMapUnmanaged(file_tree.Id, ?u64) = .empty,

    fn init(gpa: std.mem.Allocator, kept: std.mem.Allocator) DiffFolder {
        return .{ .gpa = gpa, .kept = kept, .files = .init(kept) };
    }

    fn deinit(f: *DiffFolder) void {
        f.files.deinit();
        f.path_buf.deinit(f.kept);
        f.old_buf.deinit(f.kept);
    }

    /// Another that goes on from the facts read up to here.
    fn branch(f: *DiffFolder) error{OutOfMemory}!DiffFolder {
        return .{ .gpa = f.gpa, .kept = f.kept, .files = try f.files.branch(f.kept) };
    }

    /// Reads a fact: null for a block no file owns, which is no change of a file. A name that
    /// does not read is said, never left out: the change is then one of `<inode N>`, or of
    /// `<no name>`, and only that something changed is known of it. Its names are valid until the
    /// next fact is read.
    fn lineOf(f: *DiffFolder, l: *const receipts.Line) error{OutOfMemory}!?struct { line: file_tree.Line, named: bool } {
        const op = receipts.strField(l.object, "op") orelse "change";
        if (std.mem.eql(u8, op, "unowned")) return null;
        const ino = receipts.intField(l.object, "ino");
        const path = try recorder.named.keyOf(f.kept, &f.path_buf, l.object, "path") orelse {
            const name = if (ino) |i|
                std.fmt.bufPrint(&f.inode_buf, "<inode {d}>", .{i}) catch |err| switch (err) {
                    error.NoSpaceLeft => unreachable, // the digits of a u64 fit
                }
            else
                "<no name>";
            return .{ .line = .{ .op = .change, .path = name }, .named = false };
        };
        var line: file_tree.Line = .{ .op = .change, .path = path, .size = receipts.intField(l.object, "size") };
        // A write of its bytes is a change, and so is what this engine does not know.
        for ([_]file_tree.Op{ .create, .link, .rename, .unlink }) |named| {
            if (std.mem.eql(u8, op, @tagName(named))) line.op = named;
        }
        if (std.mem.eql(u8, op, "rename")) line.old = try recorder.named.keyOf(f.kept, &f.old_buf, l.object, "old_path");
        const gen = receipts.intField(l.object, "gen");
        if (ino) |i| if (gen) |g| {
            line.id = .{ .ino = i, .gen = g };
        };
        // A write in place is of no transaction, and says 0.
        if (receipts.intField(l.object, "commit")) |tid| if (tid > 0) {
            const count: u64 = if (l.object.get("count")) |c| switch (c) {
                .object => |o| receipts.intField(o, "id") orelse 0,
                .null, .bool, .integer, .float, .number_string, .string, .array => 0,
            } else 0;
            line.commit = .{ .count = count, .tid = tid };
        };
        return .{ .line = line, .named = true };
    }

    /// A fact up to the span's first checkpoint.
    fn before(f: *DiffFolder, l: *const receipts.Line) error{OutOfMemory}!void {
        const read = try f.lineOf(l) orelse return;
        if (read.named) try f.files.take(read.line);
    }

    /// A fact of the span.
    fn inSpan(f: *DiffFolder, l: *const receipts.Line) error{OutOfMemory}!void {
        const read = try f.lineOf(l) orelse return;
        try f.span();
        if (read.line.id) |id| {
            if (isNameless(&read.line, id)) {
                const size = try f.nameless.getOrPut(f.gpa, id);
                if (!size.found_existing or read.line.size != null) size.value_ptr.* = read.line.size;
                return;
            }
            try f.named.put(f.gpa, id, {});
            if (read.line.size != null) if (f.nameless.getPtr(id)) |size| {
                size.* = null;
            };
        }
        try f.files.take(read.line);
    }

    /// Whether the path of a line says only that the disk tap had no name for file `id`.
    fn isNameless(line: *const file_tree.Line, id: file_tree.Id) bool {
        var buf: [40]u8 = undefined;
        return std.mem.eql(u8, line.path, orphanPath(&buf, id));
    }

    fn orphanPath(buf: *[40]u8, id: file_tree.Id) []const u8 {
        return std.fmt.bufPrint(buf, "<orphan {d}>", .{id.ino}) catch |err| switch (err) {
            error.NoSpaceLeft => unreachable, // the digits of a u64 fit
        };
    }

    /// The span ends: each change of a file with no name is the named file's, or a row of its own.
    fn end(f: *DiffFolder) error{OutOfMemory}!void {
        try f.span();
        for (f.nameless.keys(), f.nameless.values()) |id, size| {
            if (f.named.contains(id)) continue;
            var buf: [40]u8 = undefined;
            try f.files.take(.{ .op = .change, .path = orphanPath(&buf, id), .size = size, .id = id });
        }
        try f.files.resize(&f.nameless);
    }

    fn rows(f: *DiffFolder) error{OutOfMemory}![]const DiffFold {
        try f.end();
        return f.rowsOf(&try f.files.changes(f.gpa));
    }

    /// The rows of the end of `to` against the end of this one, two branches of one.
    fn rowsAcross(f: *DiffFolder, to: *DiffFolder) error{OutOfMemory}![]const DiffFold {
        try f.end();
        try to.end();
        return f.rowsOf(&try file_tree.Tree.across(f.gpa, &f.files, &to.files));
    }

    /// The span begins, unless a fact of it did so.
    fn span(f: *DiffFolder) error{OutOfMemory}!void {
        if (!f.files.began) try f.files.begin();
    }

    fn rowsOf(f: *const DiffFolder, changes: *const file_tree.Changes) error{OutOfMemory}![]const DiffFold {
        var out: std.ArrayList(DiffFold) = .empty;
        for (changes.keys(), changes.values()) |path, *e| {
            if (!e.was and !e.is) continue;
            try out.append(f.gpa, .{
                .path = path,
                .kind = if (!e.was) .added else if (!e.is) .removed else .changed,
                .size_before = if (e.was) e.was_size else null,
                .size_after = if (e.is) e.size else null,
            });
        }
        return out.items;
    }
};

fn isFileChange(l: *const receipts.Line) bool {
    return l.is_fact and std.mem.eql(u8, l.kind, "file_change");
}

fn triggerOf(line: *const receipts.Line) api.CheckpointTrigger {
    const raw = receipts.strField(line.object, "trigger") orelse return .asked;
    if (std.mem.eql(u8, raw, "asked")) return .asked;
    if (std.mem.eql(u8, raw, "scheduled")) return .scheduled;
    if (std.mem.eql(u8, raw, "before_restore")) return .before_restore;
    if (std.mem.eql(u8, raw, "before_drop")) return .before_drop;
    return .asked;
}

fn summaryOfReceipt(r: *const receipts.Receipt, computer: api.ComputerId) api.ReceiptSummary {
    const ended = r.to_time_ns;
    return summaryOfSpan(.{
        .id = r.id,
        .computer = computer,
        .from = r.from_checkpoint,
        .to = r.to_checkpoint,
        // A receipt with no checkpoint before it starts at its first line. When one began whose
        // checkpoint before it is lost is not known.
        .started_ns = if (r.from_time_ns) |t| t else if (r.lines.len > 0 and !r.from_lost) r.lines[0].time_ns else ended,
        .ended_ns = ended,
        .label = if (r.lines.len > 0) labelOf(&r.lines[r.lines.len - 1]) else null,
    });
}

/// What a summary of a receipt is made of: its checkpoints, its times, and the label of the
/// line it ends at.
const SpanSummary = struct {
    id: u64,
    computer: api.ComputerId,
    from: ?u64,
    to: u64,
    started_ns: i64,
    ended_ns: i64,
    label: ?api.Label,
};

fn summaryOfSpan(s: SpanSummary) api.ReceiptSummary {
    var title_buf: [128]u8 = undefined;
    const title = if (s.label) |*l|
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}, {s}", .{ s.to, l.slice() }) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        }
    else
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}", .{s.to}) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        };
    return .{
        .id = @fromBackingInt(s.id),
        .computer = s.computer,
        .from = if (s.from) |f| @fromBackingInt(f) else null,
        .to = @fromBackingInt(s.to),
        .started_ns = s.started_ns,
        .ended_ns = s.ended_ns,
        .title = api.ReceiptTitle.init(title) catch |err| switch (err) {
            error.TooLong => .{},
        },
    };
}

fn labelOf(l: *const receipts.Line) ?api.Label {
    const s = receipts.strField(l.object, "label") orelse return null;
    return api.Label.init(s) catch |err| switch (err) {
        error.TooLong => null,
    };
}

/// The protocol's kind of a fact line, or null for a line that is not one of a receipt's facts.
fn factKind(l: *const receipts.Line) ?api.FactKind {
    if (!l.is_fact) return null;
    return switch (receipts.kindOf(l).queryKind(false)) {
        .model_call => .model_call,
        .tool_call => .tool_call,
        .file_change => .file_change,
        .host_reached => .host_reached,
        .gap => .gap,
        .control, .report => null,
    };
}

/// Text written into memory that grows with it, up to `max` bytes: a write past them fails, and
/// one there was no memory for fails with `out_of_memory` set.
const BoundedText = struct {
    gpa: std.mem.Allocator,
    max: usize,
    out_of_memory: bool = false,
    w: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .rebase = rebase, .flush = std.Io.Writer.noopFlush };

    fn init(gpa: std.mem.Allocator, max: usize) BoundedText {
        return .{ .gpa = gpa, .max = max, .w = .{ .buffer = &.{}, .vtable = &vtable } };
    }

    fn deinit(t: *BoundedText) void {
        t.gpa.free(t.w.buffer);
        t.w.buffer = &.{};
        t.w.end = 0;
    }

    fn toOwnedSlice(t: *BoundedText) error{OutOfMemory}![]u8 {
        const text = try t.gpa.realloc(t.w.buffer, t.w.end);
        t.w.buffer = &.{};
        t.w.end = 0;
        return text;
    }

    fn room(t: *BoundedText, more: usize) std.Io.Writer.Error!void {
        const need = std.math.add(usize, t.w.end, more) catch return error.WriteFailed;
        if (need <= t.w.buffer.len) return;
        if (need > t.max) return error.WriteFailed;
        const size = @min(t.max, @max(need, 2 * t.w.buffer.len, 64 << 10));
        t.w.buffer = t.gpa.realloc(t.w.buffer, size) catch |err| switch (err) {
            error.OutOfMemory => {
                t.out_of_memory = true;
                return error.WriteFailed;
            },
        };
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
        // Nothing written ever leaves the buffer.
        _ = preserve;
        const t: *BoundedText = @alignCast(@fieldParentPtr("w", w));
        try t.room(capacity);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const t: *BoundedText = @alignCast(@fieldParentPtr("w", w));
        const last = data[data.len - 1];
        var total: usize = last.len * splat;
        for (data[0 .. data.len - 1]) |bytes| total += bytes.len;
        try t.room(total);
        for (data[0 .. data.len - 1]) |bytes| {
            @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
            w.end += bytes.len;
        }
        for (0..splat) |_| {
            @memcpy(w.buffer[w.end..][0..last.len], last);
            w.end += last.len;
        }
        return total;
    }
};

/// What an export writes, from a receipt's summary and a source of its lines: its text as
/// Markdown or JSON lines, or the files of a bundle.
const ExportJob = struct {
    arena: std.mem.Allocator,
    r: *const receipts.Receipt,
    src: *PieceSource,
    format: api.ExportFormat,
    include_record: bool,
    include_diffs: bool,
    /// What is searched for in the text of the export as it leaves, whatever made it.
    guard: ?*const recorder.search.Guard,

    fn text(job: *const ExportJob, w: *std.Io.Writer) !void {
        try job.searched(w, struct {
            fn write(j: *const ExportJob, out: *std.Io.Writer) !void {
                switch (j.format) {
                    .markdown => try receipts.writeMarkdownFrom(out, j.arena, j.r, j.src, j.include_record, j.include_diffs),
                    .jsonl, .bundle => try receipts.writeJsonlFrom(out, j.r, j.src, j.include_record, j.include_diffs),
                }
            }
        }.write);
    }

    fn searched(job: *const ExportJob, w: *std.Io.Writer, comptime write: anytype) !void {
        const g = job.guard orelse return write(job, w);
        var last: recorder.search.LastSearch = .{ .out = w, .guard = g };
        defer last.deinit();
        write(job, &last.interface) catch |err| return if (last.out_of_memory) error.OutOfMemory else err;
        try last.finish();
    }

    pub fn hasRecord(job: *const ExportJob) bool {
        return job.include_record;
    }
    pub fn hasDiffs(job: *const ExportJob) bool {
        return job.include_diffs;
    }
    pub fn receiptMd(job: *const ExportJob, w: *std.Io.Writer) !void {
        try job.searched(w, struct {
            fn write(j: *const ExportJob, out: *std.Io.Writer) !void {
                try receipts.writeMarkdownFrom(out, j.arena, j.r, j.src, false, false);
            }
        }.write);
    }
    pub fn recordJsonl(job: *const ExportJob, w: *std.Io.Writer) !void {
        try job.searched(w, struct {
            fn write(j: *const ExportJob, out: *std.Io.Writer) !void {
                try receipts.writeRecordFrom(out, j.src);
            }
        }.write);
    }
    pub fn diffsJson(job: *const ExportJob, w: *std.Io.Writer) !void {
        try job.searched(w, struct {
            fn write(j: *const ExportJob, out: *std.Io.Writer) !void {
                try receipts.writeDiffsFrom(out, j.src);
            }
        }.write);
    }
};

comptime {
    const r_fields = std.meta.fieldNames(recorder.Section);
    const e_fields = std.meta.fieldNames(receipts.Section);
    if (r_fields.len != e_fields.len) @compileError("recorder.Section and receipts.Section differ");
    for (r_fields, e_fields) |a, b| {
        if (!std.mem.eql(u8, a, b)) @compileError("recorder.Section and receipts.Section differ: " ++ a);
    }
}

/// The lines of a receipt's pieces, read from the record a block-aligned chunk at a time with a
/// cached segment fd, the lines of one section or all of them (`receipts.BucketSource` says what
/// a source of lines is): it holds one chunk of text and one parsed line, whatever the size of the span.
const PieceSource = struct {
    engine: *Engine,
    pieces: []const Engine.Piece,
    piece: usize = 0,
    /// The next line to read of the piece, or null before the piece is begun.
    next_seq: ?u64 = null,
    section_mask: u8 = receipts.all_sections,
    sum: receipts.Summary = .{},
    seg_fd: recorder.SegmentFd = .{},
    chunk: std.ArrayList(u8) = .empty,
    chunk_secs: std.ArrayList(recorder.Section) = .empty,
    chunk_pos: usize = 0,
    chunk_line_idx: usize = 0,
    chunk_all_clean: bool = false,
    chunk_sections_mask: u8 = 0,
    from_cuts: receipts.Cutoffs = .{},
    end_cuts: receipts.Cutoffs = .{},
    line_arena: ?std.heap.ArenaAllocator = null,
    line: receipts.Line = undefined,

    const chunk_max = 64 << 10;
    pub const Error = error{ OutOfMemory, Damaged };
    const RawLine = struct { raw: []const u8, section: recorder.Section };

    fn deinit(src: *PieceSource) void {
        src.seg_fd.close();
        src.chunk.deinit(src.engine.gpa);
        src.chunk_secs.deinit(src.engine.gpa);
        if (src.line_arena) |*a| a.deinit();
    }

    pub fn summary(src: *const PieceSource) receipts.Summary {
        return src.sum;
    }

    pub fn rewind(src: *PieceSource, only: ?receipts.Section) void {
        src.section_mask = if (only) |s| receipts.sectionBit(s) else receipts.all_sections;
        src.piece = 0;
        src.next_seq = null;
        src.chunk.clearRetainingCapacity();
        src.chunk_secs.clearRetainingCapacity();
        src.chunk_pos = 0;
        src.chunk_line_idx = 0;
        src.chunk_all_clean = false;
        src.chunk_sections_mask = 0;
    }

    fn arena(src: *PieceSource) *std.heap.ArenaAllocator {
        if (src.line_arena == null) src.line_arena = .init(src.engine.gpa);
        return &src.line_arena.?;
    }

    /// Fills `src.chunk` with the next block-aligned chunk of lines matching `src.section_mask`.
    /// Returns false when all pieces have been exhausted.
    fn refill(src: *PieceSource) Error!bool {
        if (!try src.readChunk()) return false;
        try src.engine.handOut(&src.chunk);
        return true;
    }

    fn readChunk(src: *PieceSource) Error!bool {
        while (true) {
            if (src.piece == src.pieces.len) return false;
            const pc = &src.pieces[src.piece];
            const from = src.next_seq orelse blk: {
                try src.begin(pc);
                break :blk pc.readAfter() + 1;
            };
            const upto = pc.readUpto();
            if (from > upto or pc.p.scope == null) {
                src.piece += 1;
                src.next_seq = null;
                continue;
            }
            src.chunk.clearRetainingCapacity();
            src.chunk_secs.clearRetainingCapacity();
            src.chunk_pos = 0;
            src.chunk_line_idx = 0;
            var reader: ChunkText = .{ .gpa = src.engine.gpa, .text = &src.chunk, .secs = &src.chunk_secs, .upto = upto };
            pc.p.scope.?.walkWith(src.engine.gpa, from, .{ .sections = src.section_mask }, &src.seg_fd, null, &reader, ChunkText.take) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Damaged, error.ReadFailed, error.NameTooLong, error.VersionUnsupported => error.Damaged,
            };
            if (reader.stopped_early) {
                src.next_seq = reader.next_seq;
                src.chunk_all_clean = reader.all_clean;
                src.chunk_sections_mask = reader.sections_mask;
                return true;
            }
            // Walk reached `upto` or end of scope without hitting chunk cap.
            if (src.section_mask == receipts.all_sections) {
                const last_seq = reader.last orelse return error.Damaged;
                if (last_seq < upto) return error.Damaged;
            }
            if (src.chunk.items.len > 0) {
                src.next_seq = upto + 1;
                src.chunk_all_clean = reader.all_clean;
                src.chunk_sections_mask = reader.sections_mask;
                return true;
            }
            src.piece += 1;
            src.next_seq = null;
        }
    }

    fn trySkipCleanChunk(src: *PieceSource) ?u8 {
        if (src.chunk_pos != 0 or src.chunk.items.len == 0) return null;
        const pc = &src.pieces[src.piece];
        if (pc.sifts() or !src.chunk_all_clean) return null;
        if ((src.chunk_sections_mask & recorder.sectionBit(.hosts)) != 0) return null;
        if (!src.engine.clearOfSecrets(src.chunk.items)) return null;
        src.chunk_pos = src.chunk.items.len;
        src.chunk_line_idx = src.chunk_secs.items.len;
        return src.chunk_sections_mask;
    }

    fn nextRawWithMeta(src: *PieceSource) Error!?RawLine {
        while (true) {
            if (src.chunk_pos < src.chunk.items.len) {
                const pc = &src.pieces[src.piece];
                if (pc.sifts()) {
                    const l = try src.nextFromChunk() orelse continue;
                    return .{ .raw = l.raw, .section = @fromBackingInt(@intCast(@backingInt(receipts.sectionOf(l)))) };
                }
                const text = src.chunk.items;
                const nl = std.mem.indexOfScalarPos(u8, text, src.chunk_pos, '\n') orelse return error.Damaged;
                const raw = text[src.chunk_pos..nl];
                const sec = src.chunk_secs.items[src.chunk_line_idx];
                src.chunk_pos = nl + 1;
                src.chunk_line_idx += 1;
                return .{ .raw = raw, .section = sec };
            }
            if (!try src.refill()) return null;
        }
    }

    pub fn nextRaw(src: *PieceSource) Error!?[]const u8 {
        const item = try src.nextRawWithMeta() orelse return null;
        return item.raw;
    }

    pub fn parseRaw(src: *PieceSource, raw: []const u8) Error!*const receipts.Line {
        _ = src.arena().reset(.retain_capacity);
        const parsed = try receipts.parseLines(src.arena().allocator(), raw);
        if (parsed.len != 1) return error.Damaged;
        src.line = parsed[0];
        return &src.line;
    }

    fn nextFromChunk(src: *PieceSource) Error!?*const receipts.Line {
        const text = src.chunk.items;
        const nl = std.mem.indexOfScalarPos(u8, text, src.chunk_pos, '\n') orelse return error.Damaged;
        const raw = text[src.chunk_pos..nl];
        src.chunk_pos = nl + 1;
        src.chunk_line_idx += 1;
        _ = src.arena().reset(.retain_capacity);
        const parsed = try receipts.parseLines(src.arena().allocator(), raw);
        if (parsed.len != 1) return error.Damaged;
        const pc = &src.pieces[src.piece];
        if (pc.sifts() and !pc.holds(&parsed[0], &src.from_cuts, &src.end_cuts)) return null;
        src.line = parsed[0];
        return &src.line;
    }

    fn next(src: *PieceSource) Error!?*const receipts.Line {
        while (true) {
            if (src.chunk_pos < src.chunk.items.len) {
                if (try src.nextFromChunk()) |l| return l;
                continue;
            }
            if (!try src.refill()) return null;
        }
    }

    /// The cutoffs of a piece cut by its sources' counts, read from its two checkpoints' lines.
    fn begin(src: *PieceSource, pc: *const Engine.Piece) Error!void {
        src.from_cuts = .{};
        src.end_cuts = .{};
        const c = pc.cut orelse return;
        const scope = pc.p.scope orelse return error.Damaged;
        src.end_cuts = try src.cutsOf(scope, c.end);
        if (c.from) |f| src.from_cuts = try src.cutsOf(scope, f);
    }

    fn cutsOf(src: *PieceSource, scope: *const recorder.Scope, at: recorder.Located) Error!receipts.Cutoffs {
        _ = src.arena().reset(.retain_capacity);
        return src.engine.cutsAt(src.arena().allocator(), &src.seg_fd, scope, at) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong, error.VersionUnsupported => error.Damaged,
        };
    }
};

/// Lines of a record read into a chunk, up to `upto`, pausing only on a `Block` boundary once
/// the chunk holds at least `chunk_max` bytes so no block is read or hashed twice.
const ChunkText = struct {
    gpa: std.mem.Allocator,
    text: *std.ArrayList(u8),
    secs: *std.ArrayList(recorder.Section),
    upto: u64,
    last: ?u64 = null,
    stopped_early: bool = false,
    next_seq: u64 = 0,
    all_clean: bool = true,
    sections_mask: u8 = 0,

    fn take(c: *ChunkText, line: *const recorder.Line) recorder.QueryError!bool {
        if (line.at.seq > c.upto) return false;
        try c.text.appendSlice(c.gpa, line.bytes);
        try c.text.append(c.gpa, '\n');
        try c.secs.append(c.gpa, line.section);
        if (!line.clean_json) c.all_clean = false;
        c.sections_mask |= recorder.sectionBit(line.section);
        c.last = line.at.seq;
        if (line.at.seq == c.upto) return false;
        if (line.block_end and c.text.items.len >= PieceSource.chunk_max) {
            c.stopped_early = true;
            c.next_seq = line.block_end_seq + 1;
            return false;
        }
        return true;
    }
};

/// The text of the lines a walk hands out, one a line, up to and with line `upto`.
const SpanText = struct {
    gpa: std.mem.Allocator,
    upto: u64,
    text: std.ArrayList(u8) = .empty,

    fn take(s: *SpanText, line: *const recorder.Line) recorder.QueryError!bool {
        try s.text.appendSlice(s.gpa, line.bytes);
        try s.text.append(s.gpa, '\n');
        return line.at.seq < s.upto;
    }
};

/// Appends every row of `src` matching `computer` (or all rows when null) to `dst`.
fn appendByComputer(dst: anytype, src: anytype, computer: ?api.ComputerId) void {
    for (src) |row| {
        if (computer) |id| if (row.computer != id) continue;
        dst.append(row) catch |err| switch (err) {
            error.Full => break,
        };
    }
}

/// The position of the row whose id is `id`.
fn indexOf(list: anytype, id: anytype) ?usize {
    for (list.constSlice(), 0..) |*row, i| {
        if (row.id == id) return i;
    }
    return null;
}

test {
    // The files of this module that are not its root: their tests run with it.
    _ = datadir;
    _ = file_tree;
    _ = store_mod;
    _ = secret_vault;
    _ = recording;
    _ = inputs;
    _ = runtime;
    _ = receipt_index;
    _ = panels_read;
}

/// What the runtime hands out to a test that calls it without a socket: the answer to the last
/// call.
/// The driver of an engine a test builds by hand: one that issues nothing, with no SSH and no
/// diffs, as the reads it answers ask of its driver.
var test_mock: drivers.MockDriver = .{};

const TestSink = struct {
    answered: ?runtime.Answer = null,

    pub fn applied(_: *TestSink, _: *const core.State) void {}
    pub fn answer(s: *TestSink, a: runtime.Answer) void {
        s.answered = a;
    }
    pub fn publish(_: *TestSink, _: *const core.Outputs) void {}
};

/// An engine whose runtime is open on `ops`, with no socket, and computers with checkpoints
/// taken of them (each labelled with its number), forked from one another:
///
/// - `main` (1): checkpoints 1 and 2, then 5 after the forks;
/// - `fork` (2), forked from `main` at 2: checkpoint 3, and dropped since;
/// - `grand` (3), forked from `fork` at 3: checkpoint 4, and dropped since;
/// - `side` (4), forked from `main` at 1: checkpoint 6, and dropped since;
/// - `later` (5), forked from `main` at 5: checkpoint 7;
/// - `inherit` (6), forked from `later` at 2, which `later` holds from `main`: checkpoint 8.
///
/// No more than three computers are there at once, as the tiny limits allow.
/// Only what reads need is made; `gpa` is what the reads allocate with.
/// Gives a test's engine the extensions Ravine ships, and no store, as `loadExtensions` gives
/// one whose store is not read. The caller deinits `e.registry`.
fn shippedExtensionsOnly(e: *Engine, gpa: std.mem.Allocator) !void {
    e.registry = .init(gpa);
    errdefer e.registry.deinit();
    try e.registry.loadShipped();
    e.store_refused = null;
    e.disk_store = .{};
}

fn readyForReads(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    return readyForReadsWith(e, std.testing.allocator, gpa, ops);
}

fn readyForReadsWith(e: *Engine, setup_gpa: std.mem.Allocator, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var host = try openForReadsWith(e, setup_gpa, gpa, ops);
    const id = struct {
        fn computer(n: u64) api.ComputerId {
            return @fromBackingInt(n);
        }
        fn checkpoint(n: u64) api.CheckpointId {
            return @fromBackingInt(n);
        }
        fn take(n: u64, label: []const u8) !api.MutationCall {
            return .{ .checkpoints = .{ .create = .{ .computer = computer(n), .label = try api.Label.init(label) } } };
        }
        fn fork(n: u64, at: u64, name: []const u8) !api.MutationCall {
            return .{ .checkpoints = .{ .fork = .{ .computer = computer(n), .checkpoint = checkpoint(at), .name = try api.ComputerName.init(name) } } };
        }
    };
    // A drop takes its checkpoint first: `fork`'s is 5, `side`'s 8 and `grand`'s 9, so `five`
    // is 6, `six` 7, `seven` 10 and `eight` 11.
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .network = .{ .allow_host = .{ .computer = id.computer(1), .host = try api.Host.init("pypi.org") } } },
        try id.take(1, "one"),
        try id.take(1, "two"),
        try id.fork(1, 2, "fork"),
        try id.take(2, "three"),
        try id.fork(2, 3, "grand"),
        try id.take(3, "four"),
        .{ .computers = .{ .drop = .{ .computer = id.computer(2) } } },
        try id.take(1, "five"),
        try id.fork(1, 1, "side"),
        try id.take(4, "six"),
        .{ .computers = .{ .drop = .{ .computer = id.computer(4) } } },
        .{ .computers = .{ .drop = .{ .computer = id.computer(3) } } },
        try id.fork(1, 6, "later"),
        try id.take(5, "seven"),
        try id.fork(5, 2, "inherit"),
        try id.take(6, "eight"),
    };
    errdefer e.rt.close(.crash);
    errdefer setup_gpa.destroy(e.reply);
    for (&calls) |*call| try host.run(call.*);
}

/// An engine whose runtime is open on `ops`, with no socket and nothing in it but a session of
/// the host's; `gpa` is what the reads allocate with.
fn openForReads(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !HostCalls {
    return openForReadsWith(e, std.testing.allocator, gpa, ops);
}

fn openForReadsWith(e: *Engine, setup_gpa: std.mem.Allocator, gpa: std.mem.Allocator, ops: *const sys.Sys) !HostCalls {
    e.gpa = gpa;
    e.ops = ops;
    e.now_ns = 0;
    e.accept_paused_until = null;
    e.indexes = .empty;
    e.opinion_places = .empty;
    e.block_cache = .{};
    e.kept_diffs = @splat(null);
    e.asking = null;
    e.diff_turns = 0;
    e.preview_ports = .{};
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = ops };
    e.reply = try setup_gpa.create(api.ReplyBody);
    errdefer setup_gpa.destroy(e.reply);
    try e.rt.open(setup_gpa, ops, .{ .data = "/data", .segment_size_max = 700 });
    errdefer e.rt.close(.crash);
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    return .{ .e = e, .setup_gpa = setup_gpa, .session = @backingInt(sink.answered.?.registered) };
}

/// Calls of the host a test makes of an engine's runtime, without a socket.
const HostCalls = struct {
    e: *Engine,
    setup_gpa: std.mem.Allocator = std.testing.allocator,
    session: u64,
    number: u64 = 1,

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    /// Makes `call`, which must be accepted, and answers every effect it starts as done.
    fn run(h: *HostCalls, call: api.MutationCall) !void {
        const e = h.e;
        var sink: TestSink = .{};
        const body = try h.setup_gpa.create([api.body_size_max]u8);
        defer h.setup_gpa.destroy(body);
        const request: api.Request = .{ .history = e.rt.state().history, .call = call };
        const bytes = try api.encodeToBuffer(api.Request, &request, body);
        try e.rt.call(.host, header(.request, h.session, h.number, bytes), bytes, &sink);
        h.number += 1;
        switch (sink.answered.?) {
            .reply => |r| switch (r) {
                .accepted => {},
                .refused => |code| {
                    std.debug.print("setting up for reads: refused {t}\n", .{code});
                    return error.TestUnexpectedResult;
                },
            },
            .refused => |code| {
                std.debug.print("setting up for reads: refused {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
            .registered => return error.TestUnexpectedResult,
        }
        // The driver answers every effect under way: done.
        while (e.rt.state().operations.len > 0) {
            const row = e.rt.state().operations.items[0].effectRow();
            try e.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, &sink);
        }
    }
};

fn runReadsLifeOn(e: *Engine, gpa: std.mem.Allocator) !void {
    try shippedExtensionsOnly(e, gpa);
    defer e.registry.deinit();
    // A driver whose computers' records hold file changes: `checkpoints.diff` reads them.
    e.opts.driver.supports_diff = true;
    const st = e.rt.state();
    const main = st.computers.items[0].id;
    const one: api.CheckpointId = @fromBackingInt(1);
    const two: api.CheckpointId = @fromBackingInt(2);
    // A receipt is named by the checkpoint it ends at.
    const receipt: api.ReceiptId = @fromBackingInt(2);
    const grand: api.ComputerId = @fromBackingInt(3);
    const four: api.CheckpointId = @fromBackingInt(4);
    // From `main` through `fork`, dropped, to `grand`.
    const across: api.ReceiptGet = .{ .between = .{ .computer = grand, .from = one, .to = four } };
    const reads = [_]api.ReadCall{
        .{ .engine = .status },
        .{ .engine = .snapshot },
        .{ .computers = .list },
        .{ .computers = .{ .get = .{ .computer = main } } },
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .secrets = .{ .list = .{ .after = null } } },
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .checkpoints = .{ .diff = .{ .computer = main, .from = one, .to = two, .after = null } } },
        .{ .links = .{ .list_pending = .{ .after = null } } },
        .{ .ports = .{ .list = .{ .computer = null } } },
        .{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
        .{ .record = .{ .head = .{ .computer = main } } },
        .{ .record = .{ .verify = .{ .computer = main } } },
        .{ .record = .{ .query = .{ .computer = null, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
        .{ .record = .{ .head = .{ .computer = null } } },
        .{ .record = .{ .verify = .{ .computer = null } } },
        .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } },
        .{ .receipts = .{ .get = .{ .by_id = receipt } } },
        .{ .receipts = .{ .get = .{ .between = .{ .computer = main, .from = one, .to = two } } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } },
        .{ .receipts = .{ .get = across } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } },
        // A bundle written, then written again over the earlier one, which is listed first.
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .bundle, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init("/out") } } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .bundle, .include_record = true, .include_diffs = false, .dest_path = try api.Path.init("/out") } } },
        .{ .panels = .{ .list = .{ .where = null } } },
        .{ .panels = .{ .show = .{ .computer = main, .extension = try api.ExtensionId.init("anthropic"), .panel = try api.PanelId.init("anthropic-traffic") } } },
    };
    for (&reads) |*read_call| {
        switch (try e.answerFor(read_call, api.version)) {
            .reply, .snapshot => {},
            .chunks => |ch| gpa.free(ch.bytes),
        }
        switch (e.reply.*) {
            .read => |r| switch (r) {
                .refused => |code| {
                    std.debug.print("{t} refused: {t}\n", .{ std.meta.activeTag(read_call.*), code });
                    return error.TestUnexpectedResult;
                },
                else => {},
            },
            .call, .stop_engine => return error.TestUnexpectedResult,
        }
    }
}

test "the answers to every read and to an export, every allocation failed" {
    const Fixture = struct {
        setup_gpa: std.mem.Allocator,
        sim: io.sim_sys.SimSys,
        ops: sys.Sys,
        e: *Engine,

        pub fn init(self: *@This(), setup_gpa: std.mem.Allocator) !void {
            self.setup_gpa = setup_gpa;
            self.sim = .init(setup_gpa, .{});
            errdefer self.sim.deinit();
            self.ops = self.sim.ops();
            self.e = try setup_gpa.create(Engine);
            errdefer setup_gpa.destroy(self.e);
            try readyForReadsWith(self.e, setup_gpa, setup_gpa, &self.ops);
        }

        pub fn deinit(self: *@This()) void {
            self.e.dropIndexes();
            self.e.rt.close(.crash);
            self.setup_gpa.destroy(self.e.reply);
            self.setup_gpa.destroy(self.e);
            self.sim.deinit();
        }

        pub fn step(self: *@This(), gpa: std.mem.Allocator) !void {
            if (self.ops.openDir("/")) |root_fd| {
                defer self.ops.close(root_fd);
                removeStagingAt(&self.ops, root_fd, "out");
            } else |_| {}
            self.e.gpa = gpa;
            defer self.e.gpa = self.setup_gpa;
            defer self.e.dropIndexes();
            try runReadsLifeOn(self.e, gpa);
        }
    };
    try @import("server_test.zig").checkAllAllocationFailures(std.Thread, Fixture);
}

fn ReadOomFixture(
    comptime count: usize,
    comptime buildReads: fn (*Engine) anyerror![count]api.ReadCall,
    comptime makePair: fn (*[2]sys.Fd) anyerror!void,
    comptime closeFd: fn (sys.Fd) void,
) type {
    return struct {
        pub const item_count = count;

        setup_gpa: std.mem.Allocator,
        sim: io.sim_sys.SimSys,
        ops: sys.Sys,
        e: *Engine,
        reads: [item_count]api.ReadCall,

        pub fn init(self: *@This(), setup_gpa: std.mem.Allocator) !void {
            self.setup_gpa = setup_gpa;
            self.sim = .init(setup_gpa, .{});
            errdefer self.sim.deinit();
            self.ops = self.sim.ops();
            self.e = try setup_gpa.create(Engine);
            errdefer setup_gpa.destroy(self.e);
            try readyForReadsWith(self.e, setup_gpa, setup_gpa, &self.ops);
            errdefer {
                self.e.dropIndexes();
                self.e.rt.close(.crash);
                setup_gpa.destroy(self.e.reply);
            }
            try shippedExtensionsOnly(self.e, setup_gpa);
            errdefer self.e.registry.deinit();
            self.e.stats = .{};
            self.e.read_request = try setup_gpa.create(api.Read);
            errdefer setup_gpa.destroy(self.e.read_request);
            self.e.out_buf = try setup_gpa.create(socket.FrameBuf);
            errdefer setup_gpa.destroy(self.e.out_buf);
            self.e.projection = try setup_gpa.create(core.projection.Projection);
            errdefer setup_gpa.destroy(self.e.projection);
            self.e.chunk = try setup_gpa.create(api.StateChunk);
            errdefer setup_gpa.destroy(self.e.chunk);
            self.reads = try buildReads(self.e);
        }

        pub fn deinit(self: *@This()) void {
            self.e.dropIndexes();
            self.setup_gpa.destroy(self.e.chunk);
            self.setup_gpa.destroy(self.e.projection);
            self.setup_gpa.destroy(self.e.out_buf);
            self.setup_gpa.destroy(self.e.read_request);
            self.e.registry.deinit();
            self.e.rt.close(.crash);
            self.setup_gpa.destroy(self.e.reply);
            self.setup_gpa.destroy(self.e);
            self.sim.deinit();
        }

        fn runRead(self: *@This(), item_idx: usize, failing: *std.testing.FailingAllocator, fail_at: ?usize) !bool {
            const read_call = self.reads[item_idx];
            var fds: [2]sys.Fd = undefined;
            try makePair(&fds);
            defer closeFd(fds[1]);
            var c: Conn = .{ .fd = fds[0], .ready = true };
            errdefer if (c.live()) self.e.closeConn(&c);
            try socket.setNonBlocking(c.fd);
            var body_buf: [256]u8 = undefined;
            const request: api.Read = .{ .history = self.e.rt.state().history, .call = read_call };
            const body = try api.encodeToBuffer(api.Read, &request, &body_buf);
            const msg: socket.Message = .{
                .header = .{ .version = api.version, .kind = .read, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = 0, .number = 0 },
                .body = body,
            };
            self.e.gpa = failing.allocator();
            defer self.e.gpa = self.setup_gpa;
            defer self.e.dropIndexes();
            failing.fail_index = if (fail_at) |at| failing.alloc_index + at else std.math.maxInt(usize);
            failing.has_induced_failure = false;
            const closed = self.e.stats.load(.closed_out_of_memory);
            self.e.read(&c, &msg);
            failing.fail_index = std.math.maxInt(usize);
            const memory = !failing.has_induced_failure;
            const live = c.live();
            if (live) self.e.closeConn(&c);
            if (live != memory) {
                std.debug.print("{t} with allocation {?d} failed {}: the connection is live {}\n", .{ std.meta.activeTag(read_call), fail_at, !memory, live });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(closed + @intFromBool(!memory), self.e.stats.load(.closed_out_of_memory));
            return memory;
        }

        pub fn probeItem(self: *@This(), item_idx: usize, failing: *std.testing.FailingAllocator) !usize {
            try std.testing.expect(try self.runRead(item_idx, failing, null));
            try std.testing.expect(failing.alloc_index > 0);
            return failing.alloc_index;
        }

        pub fn checkAt(self: *@This(), item_idx: usize, failing: *std.testing.FailingAllocator, at: usize, is_final: bool) !void {
            const memory = try self.runRead(item_idx, failing, at);
            if (memory != is_final) {
                std.debug.print("{t} with allocation {d} expected memory={} got {}\n", .{ std.meta.activeTag(self.reads[item_idx]), at, is_final, memory });
                return error.TestUnexpectedResult;
            }
        }
    };
}

test "a read the engine has no memory to answer closes its connection, and the engine goes on" {
    const H = struct {
        fn build(e: *Engine) ![7]api.ReadCall {
            const main = e.rt.state().computers.items[0].id;
            const across: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(1), .to = @fromBackingInt(4) } };
            return .{
                .{ .engine = .snapshot },
                .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
                .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(2) }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } },
                .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
                .{ .record = .{ .query = .{ .computer = null, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
                .{ .panels = .{ .list = .{ .where = null } } },
                .{ .panels = .{ .show = .{ .computer = main, .extension = try api.ExtensionId.init("anthropic"), .panel = try api.PanelId.init("anthropic-traffic") } } },
            };
        }
        fn pair(fds: *[2]sys.Fd) !void {
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, fds));
        }
        fn closeFd(fd: sys.Fd) void {
            sys.close(fd);
        }
    };
    try @import("server_test.zig").sweepAllocations(std.Thread, ReadOomFixture(7, H.build, H.pair, H.closeFd));
}

test "an extension's list or inspection the engine has no memory to answer closes its connection, and the engine goes on" {
    const H = struct {
        fn build(e: *Engine) ![2]api.ReadCall {
            const main = e.rt.state().computers.items[0].id;
            return .{
                .{ .extensions = .list },
                .{ .extensions = .{ .inspect = .{ .id = try api.ExtensionId.init("anthropic"), .computer = main } } },
            };
        }
        fn pair(fds: *[2]sys.Fd) !void {
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, fds));
        }
        fn closeFd(fd: sys.Fd) void {
            sys.close(fd);
        }
    };
    try @import("server_test.zig").sweepAllocations(std.Thread, ReadOomFixture(2, H.build, H.pair, H.closeFd));
}

test "a follower that takes its events is active, and one that stopped reading is closed first to make room" {
    const gpa = std.testing.allocator;
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.opts = .{ .data = "/data", .driver = test_mock.driver() };
    e.stats = .{};
    e.conns = @splat(.{});
    e.accept_paused_until = null;
    e.kept_diffs = @splat(null);
    e.asking = null;
    e.diff_turns = 0;
    e.now_ns = 0;
    var peers: [followers_max + 1]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    // As many followers as may follow at once, and one more, the last to follow. The first
    // followed first, and none has sent a byte since it followed.
    for (e.conns[0 .. followers_max + 1], &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = fds[1];
        c.* = .{ .fd = fds[0], .ready = true, .follow = .{ .history = @fromBackingInt(1), .after = 0 }, .last_active_ns = at };
        try socket.setNonBlocking(c.fd);
    }
    const events: [4096]u8 = @splat(0xee);
    // Every follower but the first is sent events until its socket is full: it stopped reading.
    e.now_ns = 100;
    for (e.conns[1..followers_max]) |*c| {
        while (c.live() and c.pending() == 0) e.queue(c, &events);
        try std.testing.expect(c.live());
    }
    // Later, more events: the first follower takes them, and the others take none.
    e.now_ns = 200;
    for (e.conns[0..followers_max]) |*c| e.queue(c, &events);
    // One more follows: the follower closed to make room is one that stopped reading.
    e.roomForFollower(&e.conns[followers_max]);
    if (!e.conns[0].live() or e.conns[1].live()) {
        std.debug.print("closed: the follower that reads {}, the first that stopped {}\n", .{ !e.conns[0].live(), !e.conns[1].live() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_followers));
    try std.testing.expect(e.conns[followers_max].live());
}

test "a full engine refuses a newcomer with engine_unreachable, and never closes a peer it owes answers to make room" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.ops = &ops;
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = &ops };
    e.stats = .{};
    e.conns = @splat(.{});
    e.accept_paused_until = null;
    e.kept_diffs = @splat(null);
    e.asking = null;
    e.diff_turns = 0;
    e.now_ns = 0;
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    var peers: [conns_max]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    // Every place is taken by a connection owed an answer; one in three's peer ended its side.
    for (&e.conns, &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = try connOf(c, fds);
        c.last_active_ns = at;
        c.draining = at % 3 == 0;
        try c.out.appendSlice(gpa, "owed");
    }
    // The sockets are the kernel's, not the simulated machine's: a peer is the user this test
    // runs as, whoever the machine says its own user is.
    e.opts.peer_auth.expected_uid = socket.peerUid(peers[0]) orelse return error.TestUnexpectedResult;
    const newcomer = blk: {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        try e.acceptOne(fds[0]);
        break :blk fds[1];
    };
    defer sys.close(newcomer);
    // The newcomer is told, then closed; every peer owed an answer is still there.
    var want_buf: socket.FrameBuf = undefined;
    const body: api.ErrorMsg = .{ .code = .engine_unreachable };
    const want = socket.encodeMessage(&want_buf, .error_msg, 0, 0, &socket.no_nonce, &body);
    var got: [256]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const k = std.c.read(newcomer, got[n..].ptr, got.len - n);
        if (k <= 0) break;
        n += @intCast(k);
    }
    try std.testing.expectEqualSlices(u8, want, got[0..n]);
    for (&e.conns) |*c| try std.testing.expect(c.live() and c.pending() == 4);
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.refused_full));
    try std.testing.expectEqual(@as(u64, 0), e.stats.load(.closed_idle));
    // A connection owed nothing is closed to make room, and the next newcomer is taken.
    e.conns[4].out.clearRetainingCapacity();
    {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer sys.close(fds[1]);
        try e.acceptOne(fds[0]);
    }
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_idle));
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.accepted));
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.refused_full));
}

/// A follow for `c` from `f`, as it arrives from its peer.
fn followFrom(e: *Engine, c: *Conn, f: api.Follow) !void {
    var body_buf: [256]u8 = undefined;
    const body = try api.encodeToBuffer(api.Follow, &f, &body_buf);
    const msg: socket.Message = .{
        .header = .{ .version = api.version, .kind = .follow, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = 0, .number = 0 },
        .body = body,
    };
    e.startFollow(c, &msg);
}

test "a follow told to resync takes no follower's place, and one that follows takes the place of the least active" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    var peers: [followers_max + 2]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    const st = e.rt.state();
    // As many followers as may follow at once, each with every event: none has bytes waiting.
    // The first followed first.
    const current: Follow = .{ .history = st.history, .after = @backingInt(st.lastEvent()) };
    for (e.conns[0 .. followers_max + 2], &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = fds[1];
        c.* = .{ .fd = fds[0], .ready = true, .follow = current, .last_active_ns = at };
        try socket.setNonBlocking(c.fd);
    }
    const late = &e.conns[followers_max];
    late.follow = null;
    const later = &e.conns[followers_max + 1];
    later.follow = null;
    // One more asks to follow a history that is not this one: it is told to resync, and follows
    // nothing. Every follower keeps its place.
    try followFrom(e, late, .{ .history = @fromBackingInt(@backingInt(st.history) +% 1), .after = @fromBackingInt(0) });
    try std.testing.expect(late.live());
    try std.testing.expect(late.follow == null);
    for (e.conns[0..followers_max], 0..) |*c, i| if (!c.live()) {
        std.debug.print("a follow told to resync closed follower {d}\n", .{i});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(u64, 0), e.stats.load(.closed_followers));
    // It follows this history: it takes the place of the follower active least recently.
    try followFrom(e, late, .{ .history = st.history, .after = st.lastEvent() });
    try std.testing.expect(late.live());
    try std.testing.expect(late.follow != null);
    try std.testing.expect(!e.conns[0].live());
    for (e.conns[1..followers_max]) |*c| try std.testing.expect(c.live());
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_followers));
    // A follower active more recently than every other stops reading: its bytes wait. When one
    // more follows, it is closed before the follower active least recently, which has none.
    const stalled = &e.conns[5];
    const events: [4096]u8 = @splat(0xee);
    e.now_ns = 1000;
    while (stalled.live() and stalled.pending() == 0) e.queue(stalled, &events);
    try std.testing.expect(stalled.live());
    try followFrom(e, later, .{ .history = st.history, .after = st.lastEvent() });
    try std.testing.expect(later.live());
    try std.testing.expect(!stalled.live());
    try std.testing.expect(e.conns[1].live());
    try std.testing.expectEqual(@as(u64, 2), e.stats.load(.closed_followers));
}

/// The receipt `target` names, which must be one.
fn receiptFor(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, target: api.ReceiptGet) !receipts.Receipt {
    const found = e.resolveReceipt(arena, loaded, target, .kept) catch |err| {
        std.debug.print("{any} refused: {t}\n", .{ target, err });
        return err;
    };
    return found.receipt;
}

/// Why `target` names no receipt.
fn refusalFor(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, target: api.ReceiptGet) !api.ErrorCode {
    if (e.resolveReceipt(arena, loaded, target, .kept)) |_| {
        std.debug.print("{any} is a receipt\n", .{target});
        return error.TestUnexpectedResult;
    } else |err| return Engine.codeOf(err);
}

fn expectReply(a: Engine.Answered) !void {
    switch (a) {
        .reply => {},
        .snapshot => return error.TestUnexpectedResult,
        .chunks => |ch| {
            std.testing.allocator.free(ch.bytes);
            return error.TestUnexpectedResult;
        },
    }
}

fn spanOf(computer: u64, from: u64, to: u64) api.ReceiptGet {
    return .{ .between = .{ .computer = @fromBackingInt(computer), .from = @fromBackingInt(from), .to = @fromBackingInt(to) } };
}

/// The scope each line of `r` was read from, one letter run per computer: `c1 c2 c3` for lines
/// of `c1`, then of `c2`, then of `c3`.
fn scopesOf(arena: std.mem.Allocator, r: *const receipts.Receipt) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last: []const u8 = "";
    for (r.lines) |*l| {
        const c = receipts.strField(l.object, "computer").?;
        if (std.mem.eql(u8, c, last)) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, c);
        last = c;
    }
    return out.items;
}

/// The lines of `computer`'s record after checkpoint `after`, or from its start, up to and with
/// checkpoint `upto`.
fn recordSpan(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, computer: u64, after: ?u64, upto: u64) ![]const receipts.Line {
    const p = try e.indexed(arena, @fromBackingInt(computer));
    const start = if (after) |a| p.taken()[p.index.takenOf(a).?].at.seq else 0;
    return e.spanOf(arena, loaded, &p, start, p.taken()[p.index.takenOf(upto).?].at.seq);
}

fn expectSameLines(want: []const []const receipts.Line, got: []const receipts.Line) !void {
    var at: usize = 0;
    for (want) |part| {
        for (part) |*l| {
            try std.testing.expect(at < got.len);
            try std.testing.expectEqualStrings(l.raw, got[at].raw);
            at += 1;
        }
    }
    try std.testing.expectEqual(at, got.len);
}

test "a receipt runs from a checkpoint of an ancestor to one of a fork, through a computer dropped since" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);

    // `main` 1 → `grand` 4: what `main` did after 1 up to the fork at 2, all `fork` did up to
    // the fork at 3, and all `grand` did up to 4.
    const across = try receiptFor(e, arena, &loaded, spanOf(3, 1, 4));
    try std.testing.expectEqualStrings("c1 c2 c3", try scopesOf(arena, &across));
    try expectSameLines(&.{
        try recordSpan(e, arena, &loaded, 1, 1, 2),
        try recordSpan(e, arena, &loaded, 2, null, 3),
        try recordSpan(e, arena, &loaded, 3, null, 4),
    }, across.lines);
    try std.testing.expectEqual(@as(?u64, 1), across.from_checkpoint);
    try std.testing.expectEqual(@as(u64, 4), across.to_checkpoint);
    try std.testing.expectEqualStrings("c3", across.computer);
    const until_one = try recordSpan(e, arena, &loaded, 1, null, 1);
    try std.testing.expectEqualStrings(until_one[until_one.len - 1].time, across.from_time.?);
    try std.testing.expectEqualStrings(across.lines[across.lines.len - 1].time, across.to_time);

    // From the checkpoint a fork was made from: none of the parent's lines.
    const from_fork = try receiptFor(e, arena, &loaded, spanOf(3, 2, 4));
    try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 2, null, 3), try recordSpan(e, arena, &loaded, 3, null, 4) }, from_fork.lines);
    const from_grand_fork = try receiptFor(e, arena, &loaded, spanOf(3, 3, 4));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 3, null, 4)}, from_grand_fork.lines);
    const side = try receiptFor(e, arena, &loaded, spanOf(4, 1, 7));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 4, null, 7)}, side.lines);
    // The dropped computer's own receipts still read, and one computer's span is as before.
    const of_dropped = try receiptFor(e, arena, &loaded, spanOf(2, 1, 3));
    try std.testing.expectEqualStrings("c1 c2", try scopesOf(arena, &of_dropped));
    try std.testing.expectEqual(@as(usize, 0), (try receiptFor(e, arena, &loaded, spanOf(3, 4, 4))).lines.len);
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 1, 1, 6)}, (try receiptFor(e, arena, &loaded, spanOf(1, 1, 6))).lines);

    // A fork made at a checkpoint its source holds from its own source: none of the source's
    // lines, and those of `main` up to that checkpoint.
    const inherited = try receiptFor(e, arena, &loaded, spanOf(6, 2, 11));
    try std.testing.expectEqualStrings("c6", try scopesOf(arena, &inherited));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 6, null, 11)}, inherited.lines);
    const inherited_from_one = try receiptFor(e, arena, &loaded, spanOf(6, 1, 11));
    try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 1, 1, 2), try recordSpan(e, arena, &loaded, 6, null, 11) }, inherited_from_one.lines);
    try std.testing.expectEqual(until_one[until_one.len - 1].time_ns, inherited_from_one.from_time_ns.?);

    // A checkpoint off the way down is none of the fork's past.
    const Refusal = struct { target: api.ReceiptGet, code: api.ErrorCode };
    for ([_]Refusal{
        // Taken of `main` after the fork at 2.
        .{ .target = spanOf(3, 6, 4), .code = .unknown_checkpoint },
        // A sibling's, and a cousin's.
        .{ .target = spanOf(3, 7, 4), .code = .unknown_checkpoint },
        .{ .target = spanOf(4, 3, 7), .code = .unknown_checkpoint },
        // Taken of `main` after `side` was forked from it at 1.
        .{ .target = spanOf(4, 2, 7), .code = .unknown_checkpoint },
        // Taken of `main` after 2, and taken of `later` itself: `inherit` holds neither.
        .{ .target = spanOf(6, 6, 11), .code = .unknown_checkpoint },
        .{ .target = spanOf(6, 10, 11), .code = .unknown_checkpoint },
        // The save `fork` took before its drop is none of `inherit`'s past either.
        .{ .target = spanOf(6, 5, 11), .code = .unknown_checkpoint },
        // No checkpoint is numbered 0.
        .{ .target = spanOf(6, 0, 11), .code = .unknown_checkpoint },
        // An end that is not the computer's, an end before the start, no checkpoint at all.
        .{ .target = spanOf(3, 1, 3), .code = .unknown_checkpoint },
        .{ .target = spanOf(1, 2, 1), .code = .unknown_checkpoint },
        .{ .target = spanOf(3, 99, 4), .code = .unknown_checkpoint },
        .{ .target = spanOf(99, 1, 4), .code = .unknown_computer },
    }) |case| {
        try std.testing.expectEqual(case.code, try refusalFor(e, arena, &loaded, case.target));
    }

    // A secret's value in a line of an ancestor refuses the receipt that holds that line, read
    // or exported, and not one that leaves it out.
    try e.rt.vault.put(@fromBackingInt(77), "two");
    defer e.rt.vault.remove(@fromBackingInt(77));
    const leaks = [_]api.ReadCall{
        .{ .receipts = .{ .get = spanOf(3, 1, 4) } },
        .{ .receipts = .{ .@"export" = .{ .target = spanOf(3, 1, 4), .format = .jsonl, .include_record = false, .include_diffs = false, .dest_path = null } } },
    };
    for (&leaks) |*call| {
        try expectReply(try e.answerFor(call, api.version));
        try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    }
    try expectReply(try e.answerFor(&.{ .receipts = .{ .get = spanOf(3, 2, 4) } }, api.version));
    try std.testing.expectEqual(@as(u64, 2), @backingInt(e.reply.read.receipts_get.summary.from.?));
    // `main`'s line labelled `two` is in the inherited span from 1, and not in the one from 2.
    try expectReply(try e.answerFor(&.{ .receipts = .{ .get = spanOf(6, 1, 11) } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    try expectReply(try e.answerFor(&.{ .receipts = .{ .get = spanOf(6, 2, 11) } }, api.version));
    try std.testing.expectEqual(@as(u64, 11), @backingInt(e.reply.read.receipts_get.summary.to.?));
}

test "a span across forks exports as the engine renders it" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    for ([_][3]u64{ .{ 6, 2, 11 }, .{ 6, 1, 11 } }) |span| {
        const call: api.ReadCall = .{ .receipts = .{ .@"export" = .{ .target = spanOf(span[0], span[1], span[2]), .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } };
        const text = switch (try e.answerFor(&call, api.version)) {
            .chunks => |ch| ch.bytes,
            .reply, .snapshot => return error.TestUnexpectedResult,
        };
        defer gpa.free(text);
        var want: [128]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, text, try std.fmt.bufPrint(&want, "{{\"v\":3,\"kind\":\"receipt\",\"receipt\":11,\"computer\":\"c6\",\"from_checkpoint\":{d},", .{span[1]})));
        // `main`'s lines are in the span from 1 only.
        try std.testing.expectEqual(span[1] == 1, std.mem.indexOf(u8, text, "\"computer\":\"c1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "\"computer\":\"c5\"") == null);
    }
    for ([_]u64{ 3, 6, 10 }) |from| {
        try expectReply(try e.answerFor(&.{ .receipts = .{ .@"export" = .{ .target = spanOf(6, from, 11), .format = .markdown, .include_record = false, .include_diffs = false, .dest_path = null } } }, api.version));
        try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, e.reply.read.refused);
    }
}

/// Fields a test writes in a line, after the line's own.
const TestFields = struct {
    fields: []const struct { []const u8, std.json.Value },

    pub fn writeFields(f: TestFields, jw: *json.Stringify) json.Error!void {
        for (f.fields) |field| {
            try jw.objectField(field[0]);
            try jw.write(field[1]);
        }
    }
};

/// The source of a line a test writes as the engine writes its events' lines: the engine's last
/// event, of its history.
fn engineSource(e: *Engine) recorder.Source {
    const st = e.rt.state();
    return .{ .engine_event = .{ .seq = st.ring.last, .history = @backingInt(st.history) } };
}

/// A record for `computer` the engine never made: its `computer_added` line with `added`, if
/// any, then checkpoint `taken` taken of it, both written as the engine writes them.
fn writeRecord(e: *Engine, computer: u64, added: ?[]const struct { []const u8, std.json.Value }, taken: u64) !void {
    const scope = try e.rt.recording.scopeFor(computer);
    const time_ns: i64 = 1_800_000_000_000_000_000;
    if (added) |fields| try scope.append(time_ns, "computer_added", engineSource(e), TestFields{ .fields = fields });
    try scope.append(time_ns, "computer_checkpoint", engineSource(e), TestFields{ .fields = &.{
        .{ "checkpoint", .{ .integer = @intCast(taken) } },
        .{ "taken", .{ .bool = true } },
    } });
    try scope.commit();
}

fn setupLineageRecords(e: *Engine) !void {
    const int = struct {
        fn of(n: i64) std.json.Value {
            return .{ .integer = n };
        }
    }.of;
    // Each computer `n` takes checkpoint `n + 50`.
    // 50 and 51 name each other as parents.
    try writeRecord(e, 50, &.{ .{ "parent_computer", int(51) }, .{ "parent_checkpoint", int(101) } }, 100);
    try writeRecord(e, 51, &.{ .{ "parent_computer", int(50) }, .{ "parent_checkpoint", int(100) } }, 101);
    // Its own parent; a parent named in part; a parent that is no number; a parent with no
    // record; no `computer_added` line and no row in the state.
    try writeRecord(e, 52, &.{ .{ "parent_computer", int(52) }, .{ "parent_checkpoint", int(1) } }, 102);
    try writeRecord(e, 53, &.{ .{ "parent_computer", int(1) }, .{ "parent_checkpoint", .null } }, 103);
    try writeRecord(e, 54, &.{ .{ "parent_computer", .{ .string = "1" } }, .{ "parent_checkpoint", int(1) } }, 104);
    try writeRecord(e, 57, &.{ .{ "parent_computer", int(77) }, .{ "parent_checkpoint", int(1) } }, 107);
    try writeRecord(e, 58, null, 108);
    // Written before lines named the parent computer: the one whose record took checkpoint 2,
    // or none.
    try writeRecord(e, 55, &.{.{ "parent_checkpoint", int(2) }}, 105);
    try writeRecord(e, 56, &.{.{ "parent_checkpoint", int(999) }}, 106);
    // Written so, beside a record that does not read: the search passes over it to the record
    // that took 114.
    {
        const scope = try e.rt.recording.scopeFor(63);
        try scope.append(1_800_000_000_000_000_000, "computer_checkpoint", engineSource(e), TestFields{ .fields = &.{} });
        try scope.commit();
    }
    try writeRecord(e, 64, null, 114);
    try writeRecord(e, 65, &.{.{ "parent_checkpoint", int(114) }}, 115);
    // Forked from `side` at 1, which `side` was itself forked at and took no checkpoint of;
    // forked from `fork` at 1, which `fork` holds from `main`.
    try writeRecord(e, 59, &.{ .{ "parent_computer", int(4) }, .{ "parent_checkpoint", int(1) } }, 109);
    try writeRecord(e, 60, &.{ .{ "parent_computer", int(2) }, .{ "parent_checkpoint", int(1) } }, 110);
    // Forked from `fork` at 6, which `main` took after `fork` was forked at 2: `fork` does not
    // hold 6, so walking past `fork` must refuse rather than reaching `main`'s 6.
    try writeRecord(e, 62, &.{ .{ "parent_computer", int(2) }, .{ "parent_checkpoint", int(6) } }, 112);
    // Set up, not forked: no earlier checkpoint is in its past.
    try writeRecord(e, 61, &.{ .{ "parent_computer", .null }, .{ "parent_checkpoint", .null } }, 111);
}

fn checkLineageReadsOn(e: *Engine, gpa: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);

    for ([_]u64{ 50, 52, 53, 54, 57, 58, 56 }) |computer| {
        std.testing.expectEqual(api.ErrorCode.log_damaged, try refusalFor(e, arena, &loaded, spanOf(computer, 1, computer + 50))) catch |err| {
            std.debug.print("computer {d}\n", .{computer});
            return err;
        };
    }
    try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, try refusalFor(e, arena, &loaded, spanOf(62, 1, 112)));
    try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, try refusalFor(e, arena, &loaded, spanOf(60, 3, 110)));
    try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, try refusalFor(e, arena, &loaded, spanOf(61, 1, 111)));
    try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, try refusalFor(e, arena, &loaded, spanOf(59, 7, 109)));

    const legacy = try receiptFor(e, arena, &loaded, spanOf(55, 1, 105));
    try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 1, 1, 2), try recordSpan(e, arena, &loaded, 55, null, 105) }, legacy.lines);
    const through = try receiptFor(e, arena, &loaded, spanOf(59, 1, 109));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 59, null, 109)}, through.lines);
    const past_damage = try receiptFor(e, arena, &loaded, spanOf(65, 114, 115));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 65, null, 115)}, past_damage.lines);
    try std.testing.expectEqual(api.ErrorCode.log_damaged, try refusalFor(e, arena, &loaded, spanOf(63, 1, 113)));
    const held = try receiptFor(e, arena, &loaded, spanOf(60, 1, 110));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 60, null, 110)}, held.lines);
}

/// Reads of lineages whose records the test wrote, `gpa` what the reads allocate with.
fn lineageReads(gpa: std.mem.Allocator) !void {
    const setup_gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(setup_gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try setup_gpa.create(Engine);
    defer setup_gpa.destroy(e);
    try readyForReadsWith(e, setup_gpa, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        setup_gpa.destroy(e.reply);
    }
    try setupLineageRecords(e);
    try checkLineageReadsOn(e, gpa);
}

test "a lineage whose records do not agree is damage, and one written before parents were named is followed" {
    try lineageReads(std.testing.allocator);
}

test "lineages read across records the test wrote, every allocation failed" {
    const Fixture = struct {
        setup_gpa: std.mem.Allocator,
        sim: io.sim_sys.SimSys,
        ops: sys.Sys,
        e: *Engine,

        pub fn init(self: *@This(), setup_gpa: std.mem.Allocator) !void {
            self.setup_gpa = setup_gpa;
            self.sim = .init(setup_gpa, .{});
            errdefer self.sim.deinit();
            self.ops = self.sim.ops();
            self.e = try setup_gpa.create(Engine);
            errdefer setup_gpa.destroy(self.e);
            try readyForReadsWith(self.e, setup_gpa, setup_gpa, &self.ops);
            errdefer {
                self.e.dropIndexes();
                self.e.rt.close(.crash);
                setup_gpa.destroy(self.e.reply);
            }
            try setupLineageRecords(self.e);
        }

        pub fn deinit(self: *@This()) void {
            self.e.dropIndexes();
            self.e.rt.close(.crash);
            self.setup_gpa.destroy(self.e.reply);
            self.setup_gpa.destroy(self.e);
            self.sim.deinit();
        }

        pub fn step(self: *@This(), gpa: std.mem.Allocator) !void {
            self.e.gpa = gpa;
            defer self.e.gpa = self.setup_gpa;
            defer self.e.dropIndexes();
            try checkLineageReadsOn(self.e, gpa);
        }
    };
    try @import("server_test.zig").checkAllAllocationFailures(std.Thread, Fixture);
}

/// Fails unless `dir` holds exactly `want`, by name in order.
fn expectEntries(ops: *const sys.Sys, dir: [:0]const u8, want: []const []const u8) !void {
    const names = try ops.listDir(std.testing.allocator, dir);
    defer sys.freeNames(std.testing.allocator, names);
    try std.testing.expectEqual(want.len, names.len);
    for (names, want) |n, w| try std.testing.expectEqualStrings(w, n);
}

test "a bundle stays only in the place of an empty directory or of an earlier bundle, which its marker tells apart" {
    var sim: io.sim_sys.SimSys = .init(std.testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var md = "new\n".*;
    const b: receipts.Bundle = .{ .receipt_md = &md, .record_jsonl = null, .diffs_json = null };

    // What came to the path after `unsafeDest` looked is swapped back as it was, and nothing
    // staged is left beside it: a directory of the user's, one that holds a file named as a
    // bundle's but no receipt, and ones that hold every file a bundle holds but no marker.
    for ([_][]const u8{ "/a/out/notes.txt", "/b/out/record.jsonl", "/e/out/receipt.md", "/f/out/diffs.json" }) |mine| {
        if (std.mem.eql(u8, mine, "/f/out/diffs.json")) {
            sim.writeDurable("/f/out/receipt.md", "my notes\n");
            sim.writeDurable("/f/out/record.jsonl", "mine\n");
        }
        sim.writeDurable(mine, "mine\n");
        const out = std.fs.path.dirname(mine).?;
        var out_buf: sys.PathBuf = undefined;
        const out_z = try sys.pathZ(&out_buf, "{s}", .{out});
        try std.testing.expectError(error.NotAllowed, writeBundle(&ops, out, &b));
        try std.testing.expectEqualStrings("mine\n", sim.contents(mine).?);
        if (std.mem.eql(u8, mine, "/f/out/diffs.json")) {
            try std.testing.expectEqualStrings("my notes\n", sim.contents("/f/out/receipt.md").?);
            try expectEntries(&ops, out_z, &.{ "diffs.json", "receipt.md", "record.jsonl" });
        } else try expectEntries(&ops, out_z, &.{std.fs.path.basename(mine)});
        var parent_buf: sys.PathBuf = undefined;
        try expectEntries(&ops, try sys.pathZ(&parent_buf, "{s}", .{std.fs.path.dirname(out).?}), &.{"out"});
    }

    // An earlier bundle is replaced, and removed; the new one carries its marker.
    sim.writeDurable("/c/out/" ++ bundle_marker, bundle_marker_text);
    sim.writeDurable("/c/out/receipt.md", "old\n");
    sim.writeDurable("/c/out/diffs.json", "old\n");
    try writeBundle(&ops, "/c/out", &b);
    try expectEntries(&ops, "/c/out", &.{ bundle_marker, "receipt.md" });
    try std.testing.expectEqualStrings("new\n", sim.contents("/c/out/receipt.md").?);
    try std.testing.expectEqualStrings(bundle_marker_text, sim.contents("/c/out/" ++ bundle_marker).?);
    try expectEntries(&ops, "/c", &.{"out"});

    // The earlier bundle is removed even when the flush after the swap fails. The flushes of
    // this write: the marker's, the receipt's, the new directory's, then its parent's.
    sim.writeDurable("/d/out/" ++ bundle_marker, bundle_marker_text);
    sim.writeDurable("/d/out/receipt.md", "old\n");
    sim.fault = .{ .at = sim.op_calls.get(.flush_dir) + 4, .op = .flush_dir, .effect = .fail };
    try std.testing.expectError(error.WriteFailed, writeBundle(&ops, "/d/out", &b));
    try std.testing.expect(sim.struck);
    try std.testing.expectEqualStrings("new\n", sim.contents("/d/out/receipt.md").?);
    try expectEntries(&ops, "/d", &.{"out"});
    try sim.expectNoLeaks();
}

/// The receipt of `facts` lines of `kind` with `fields`, then checkpoint 1, as `receipts.get`
/// answers it.
fn putReceiptOf(e: *Engine, arena: std.mem.Allocator, facts: usize, kind: []const u8, fields: []const u8) !*const api.Receipt {
    var text: std.ArrayList(u8) = .empty;
    for (0..facts) |i| try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"{s}\"{s}}}\n", .{ i + 1, kind, fields });
    try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"engine_event\":1}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}}\n", .{facts + 1});
    const lines = try receipts.parseLines(arena, text.items);
    const r = try receipts.receiptEndingAt("c1", lines, try receipts.marks(arena, lines), 1);
    try expectReply(try e.putReceipt(arena, &r, @fromBackingInt(1)));
    return switch (e.reply.read) {
        .receipts_get => |*got| got,
        else => error.TestUnexpectedResult,
    };
}

test "a receipt read holds as many facts as it has room for, counts the rest, and makes up no gap" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const room: usize = @FieldType(api.Receipt, "facts").capacity;
    for ([_]usize{ 0, 1, room - 1, room, room + 1, room + 70 }) |n| {
        const got = try putReceiptOf(e, arena.allocator(), n, "host_reached", ",\"host\":\"pypi.org\"");
        // Every fact it holds is one the record holds: a host reached, never a gap it made up.
        try std.testing.expectEqual(@min(n, room), got.facts.len);
        for (got.facts.constSlice()) |*f| try std.testing.expectEqual(api.FactKind.host_reached, f.kind);
        // The rest are counted, and only counted.
        try std.testing.expectEqual(@as(u32, @intCast(n -| room)), got.omitted_facts);
    }
}

test "a fact cut to fit a receipt read ends where a character ends" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // `{"path":"` then characters of two, three and four bytes, past the bound: each lands a
    // character across it at one offset or another.
    for ([_][]const u8{ "\u{e9}", "\u{20ac}", "\u{1d11e}" }) |c| for (0..4) |shift| {
        var fields: std.ArrayList(u8) = .empty;
        try fields.appendSlice(arena.allocator(), ",\"path\":\"");
        try fields.appendNTimes(arena.allocator(), 'a', shift);
        for (0..api.FactText.capacity / c.len + 1) |_| try fields.appendSlice(arena.allocator(), c);
        try fields.appendSlice(arena.allocator(), "\"");
        const got = try putReceiptOf(e, arena.allocator(), 1, "file_change", fields.items);
        const text = got.facts.constSlice()[0].text.slice();
        try std.testing.expect(text.len > api.FactText.capacity - 4);
        if (!std.unicode.utf8ValidateSlice(text)) {
            std.debug.print("a fact cut inside a character: ...{x}\n", .{text[text.len - 4 ..]});
            return error.TestUnexpectedResult;
        }
    };
}

test "a receipt read that would hand out a secret's value is refused before any fact is copied" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try e.rt.vault.put(@fromBackingInt(77), "ghp_SECRET");
    defer e.rt.vault.remove(@fromBackingInt(77));
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"ghp_SECRET.example"}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","checkpoint":1}
        \\
    ;
    const lines = try receipts.parseLines(arena.allocator(), text);
    const r = try receipts.receiptEndingAt("c1", lines, try receipts.marks(arena.allocator(), lines), 1);
    try expectReply(try e.putReceipt(arena.allocator(), &r, @fromBackingInt(1)));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    // The answer's memory holds no fact of the receipt refused, not even where the refusal does
    // not reach.
    try std.testing.expect(std.mem.indexOf(u8, std.mem.asBytes(e.reply), "ghp_SECRET") == null);
}

/// The answer to `call` as the engine hands it out: its reply encoded, or the text of an export.
/// The caller frees it with the engine's allocator.
fn answerBytes(e: *Engine, call: *const api.ReadCall) ![]u8 {
    return switch (try e.answerFor(call, api.version)) {
        .reply => blk: {
            const buf = try e.gpa.alloc(u8, comptime api.maxEncodedSize(api.ReplyBody));
            defer e.gpa.free(buf);
            const bytes = api.encodeToBuffer(api.ReplyBody, e.reply, buf) catch return error.OutOfMemory;
            break :blk try e.gpa.dupe(u8, bytes);
        },
        .chunks => |ch| ch.bytes,
        .snapshot => error.TestUnexpectedResult,
    };
}

/// Answers `call` with what the engine kept of each record, then with `fresh` (the indexes an
/// engine started at this step makes from the files on disk), and expects the same bytes.
fn expectKeptAsMadeAnew(
    e: *Engine,
    fresh: *std.AutoHashMapUnmanaged(u64, *receipt_index.Index),
    call: *const api.ReadCall,
) !void {
    const kept = try answerBytes(e, call);
    defer e.gpa.free(kept);
    const held = e.indexes;
    e.indexes = fresh.*;
    defer {
        fresh.* = e.indexes;
        e.indexes = held;
    }
    const anew = try answerBytes(e, call);
    defer e.gpa.free(anew);
    std.testing.expectEqualSlices(u8, anew, kept) catch |err| {
        std.debug.print("{any}: the index kept answers otherwise than one made anew\n", .{call.*});
        return err;
    };
}

/// Every read of checkpoints and receipts of computers 1 to `computers`, and of checkpoints 1 to
/// `checkpoints` and one past them, held to `expectKeptAsMadeAnew` against an index map built
/// anew from the files at this step.
fn expectIndexesAsMadeAnew(e: *Engine, computers: u64, checkpoints: u64) !void {
    var fresh: std.AutoHashMapUnmanaged(u64, *receipt_index.Index) = .empty;
    defer {
        const held = e.indexes;
        e.indexes = fresh;
        e.dropIndexes();
        e.indexes = held;
    }
    var c: u64 = 1;
    while (c <= computers) : (c += 1) {
        const id: api.ComputerId = @fromBackingInt(c);
        for ([_]?u64{ null, 1 }) |after| {
            try expectKeptAsMadeAnew(e, &fresh, &.{ .checkpoints = .{ .list = .{ .computer = id, .after = if (after) |a| @fromBackingInt(a) else null } } });
            try expectKeptAsMadeAnew(e, &fresh, &.{ .receipts = .{ .list = .{ .computer = id, .since_ns = null, .until_ns = null, .after = if (after) |a| @fromBackingInt(a) else null } } });
        }
        var from: u64 = 1;
        while (from <= checkpoints) : (from += 1) {
            var to: u64 = 1;
            while (to <= checkpoints + 1) : (to += 1) {
                try expectKeptAsMadeAnew(e, &fresh, &.{ .receipts = .{ .get = .{ .between = .{ .computer = id, .from = @fromBackingInt(from), .to = @fromBackingInt(to) } } } });
            }
        }
    }
    var cp: u64 = 1;
    while (cp <= checkpoints + 1) : (cp += 1) {
        try expectKeptAsMadeAnew(e, &fresh, &.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(cp) } } });
        try expectKeptAsMadeAnew(e, &fresh, &.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(cp) }, .format = .jsonl, .include_record = true, .include_diffs = true, .dest_path = null } } });
    }
}

test "the index of each record, kept between reads as the record grows, answers as one made anew" {
    var pool = recorder.parallel_test.PoolAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const gpa = pool.allocator();
    {
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var host = try openForReadsWith(e, gpa, gpa, &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        const id = struct {
            fn computer(n: u64) api.ComputerId {
                return @fromBackingInt(n);
            }
            fn checkpoint(n: u64) api.CheckpointId {
                return @fromBackingInt(n);
            }
        };
        // Each call, then every read, with each record's index kept from the reads before it: lines
        // taken by checkpoints, restores, forks that inherit a parent's checkpoints, and drops.
        const Step = struct { call: api.MutationCall, computers: u64, checkpoints: u64 };
        const steps = [_]Step{
            .{ .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }, .computers = 1, .checkpoints = 0 },
            .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("one") } } }, .computers = 1, .checkpoints = 1 },
            .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = null } } }, .computers = 1, .checkpoints = 2 },
            .{ .call = .{ .checkpoints = .{ .restore = .{ .computer = id.computer(1), .checkpoint = id.checkpoint(1) } } }, .computers = 1, .checkpoints = 3 },
            .{ .call = .{ .checkpoints = .{ .fork = .{ .computer = id.computer(1), .checkpoint = id.checkpoint(2), .name = try api.ComputerName.init("fork") } } }, .computers = 2, .checkpoints = 3 },
            .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(2), .label = try api.Label.init("on the fork") } } }, .computers = 2, .checkpoints = 4 },
            .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("main again") } } }, .computers = 2, .checkpoints = 5 },
            .{ .call = .{ .checkpoints = .{ .fork = .{ .computer = id.computer(2), .checkpoint = id.checkpoint(1), .name = try api.ComputerName.init("grand") } } }, .computers = 3, .checkpoints = 5 },
            .{ .call = .{ .computers = .{ .drop = .{ .computer = id.computer(2) } } }, .computers = 3, .checkpoints = 6 },
            .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(3), .label = try api.Label.init("grand's") } } }, .computers = 3, .checkpoints = 7 },
            .{ .call = .{ .checkpoints = .{ .restore = .{ .computer = id.computer(3), .checkpoint = id.checkpoint(1) } } }, .computers = 3, .checkpoints = 8 },
        };
        try expectIndexesAsMadeAnew(e, 1, 0);
        for (steps, 0..) |step, i| {
            try host.run(step.call);
            expectIndexesAsMadeAnew(e, step.computers, step.checkpoints + 1) catch |err| {
                std.debug.print("after step {d}\n", .{i});
                return err;
            };
        }
        // Started again: the indexes are made from the files, then kept as the record grows.
        e.dropIndexes();
        e.rt.close(.clean);
        try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
        try expectIndexesAsMadeAnew(e, 3, 9);
        var again = try openSession(e);
        again.setup_gpa = gpa;
        try again.run(.{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("after a start") } } });
        try expectIndexesAsMadeAnew(e, 3, 10);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.live_allocs);
}

/// A new session of the host on the engine's runtime.
fn openSession(e: *Engine) !HostCalls {
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    return .{ .e = e, .session = @backingInt(sink.answered.?.registered) };
}

test "an index whose making ran out of memory part way is finished by the next read, and answers as one made whole" {
    const Fixture = struct {
        pub const item_count = 5;

        setup_gpa: std.mem.Allocator,
        sim: io.sim_sys.SimSys,
        ops: sys.Sys,
        e: *Engine,
        reads: [item_count]api.ReadCall,
        wants: [item_count][]u8,
        wants_len: usize = 0,

        pub fn init(self: *@This(), setup_gpa: std.mem.Allocator) !void {
            self.setup_gpa = setup_gpa;
            self.wants_len = 0;
            self.sim = .init(setup_gpa, .{});
            errdefer self.sim.deinit();
            self.ops = self.sim.ops();
            self.e = try setup_gpa.create(Engine);
            errdefer setup_gpa.destroy(self.e);
            try readyForReadsWith(self.e, setup_gpa, setup_gpa, &self.ops);
            errdefer {
                self.e.dropIndexes();
                self.e.rt.close(.crash);
                setup_gpa.destroy(self.e.reply);
            }
            // Checkpoints whose files' lines come just before their own, with what the kernel and the
            // boundary said: each list of each source grows at a line of each kind, a checkpoint's
            // among them.
            const scope = try self.e.rt.recording.scopeFor(1);
            const tap: recorder.Source = .{ .outside_fact = .disk_tap };
            const t = 1_800_000_000_000_000_000;
            try scope.append(t, "mark", .{ .outside_fact = .recorder }, RawFields{ .text = "mark=\"count_open\";count={\"id\":9,\"source\":{\"outside\":\"disk_tap\"}};process=7;source_version=2" });
            const kernel: recorder.Source = .{ .inside_report = .kernel_ring };
            try scope.append(t, "mark", .{ .outside_fact = .recorder }, RawFields{ .text = "mark=\"count_open\";count={\"id\":10,\"source\":{\"inside\":\"kernel_ring\"}};process=7;source_version=2" });
            try scope.append(t, "mark", .{ .outside_fact = .recorder }, RawFields{ .text = "mark=\"count_open\";count={\"id\":11,\"source\":{\"outside\":\"boundary\"}};process=7;source_version=2" });
            for (0..14) |i| {
                var buf: [96]u8 = undefined;
                try scope.append(t, "control", kernel, RawFields{ .text = try std.fmt.bufPrint(&buf, "count={{\"id\":10,\"n\":{d}}};control=\"checkpoint_moment\";since={d}", .{ 2 * i + 1, 100 + i }) });
                try scope.append(t, "process", kernel, RawFields{ .text = try std.fmt.bufPrint(&buf, "count={{\"id\":10,\"n\":{d}}};op=\"exec\";argv=[\"a\\n\"];since={d}", .{ 2 * i + 2, 100 + i }) });
                try scope.append(t, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = try std.fmt.bufPrint(&buf, "count={{\"id\":11,\"n\":{d}}};host=\"a.example\";since={d}", .{ i + 1, 100 + i }) });
                try scope.append(t, "file_change", tap, RawFields{ .text = try std.fmt.bufPrint(&buf, "count={{\"id\":9,\"n\":{d}}};op=\"create\";path=\"/f\";since={d}", .{ i + 1, 100 + i }) });
                try scope.append(t, "computer_checkpoint", engineSource(self.e), RawFields{ .text = try std.fmt.bufPrint(&buf, "checkpoint={d};parent=null;taken=true", .{101 + i}) });
            }
            try scope.commit();
            const main: api.ComputerId = @fromBackingInt(1);
            const across: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(1), .to = @fromBackingInt(4) } };
            self.reads = .{
                .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
                .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } },
                // Found by looking through every computer's index, dropped computers' too.
                .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(11) } } },
                .{ .receipts = .{ .get = across } },
                .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
            };
            errdefer for (self.wants[0..self.wants_len]) |w| setup_gpa.free(w);
            for (&self.reads, 0..) |*call, i| {
                self.e.dropIndexes();
                self.wants[i] = try answerBytes(self.e, call);
                self.wants_len = i + 1;
            }
            self.e.dropIndexes();
        }

        pub fn deinit(self: *@This()) void {
            self.e.dropIndexes();
            for (self.wants[0..self.wants_len]) |w| self.setup_gpa.free(w);
            self.e.rt.close(.crash);
            self.setup_gpa.destroy(self.e.reply);
            self.setup_gpa.destroy(self.e);
            self.sim.deinit();
        }

        pub fn probeItem(self: *@This(), item_idx: usize, failing: *std.testing.FailingAllocator) !usize {
            const call = &self.reads[item_idx];
            self.e.gpa = failing.allocator();
            defer self.e.gpa = self.setup_gpa;
            defer self.e.dropIndexes();
            switch (try self.e.answerFor(call, api.version)) {
                .chunks => |ch| self.e.gpa.free(ch.bytes),
                .reply, .snapshot => {},
            }
            return failing.alloc_index;
        }

        pub fn checkAt(self: *@This(), item_idx: usize, failing: *std.testing.FailingAllocator, at: usize, is_final: bool) !void {
            const call = &self.reads[item_idx];
            self.e.gpa = failing.allocator();
            defer self.e.gpa = self.setup_gpa;
            defer self.e.dropIndexes();
            // Each allocation the read makes from no index at all, failed in turn; then the same
            // engine, with whatever it kept, reads again with memory.
            failing.fail_index = failing.alloc_index + at;
            failing.has_induced_failure = false;
            const first = self.e.answerFor(call, api.version);
            failing.fail_index = std.math.maxInt(usize);
            const struck = failing.has_induced_failure;
            if (first) |a| switch (a) {
                .chunks => |ch| self.e.gpa.free(ch.bytes),
                .reply, .snapshot => {},
            } else |err| switch (err) {
                error.OutOfMemory => try std.testing.expect(struck),
            }
            try std.testing.expectEqual(!is_final, struck);
            const got = try answerBytes(self.e, call);
            defer self.e.gpa.free(got);
            std.testing.expectEqualSlices(u8, self.wants[item_idx], got) catch |err| {
                std.debug.print("{t}, allocation {d} failed: the next read answers otherwise\n", .{ std.meta.activeTag(call.*), at });
                return err;
            };
        }
    };
    try @import("server_test.zig").sweepAllocations(std.Thread, Fixture);
}

test "a checkpoint's label that holds a secret's value is refused by the lists, as the receipt that ends at it is" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const value = "tok-9f3a2b7c11d04e";
    const main: api.ComputerId = @fromBackingInt(1);
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("before") } } });
    // A label written before the secret whose value it holds was added: the record holds it.
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ value) } } });
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("after") } } });
    try e.rt.vault.put(@fromBackingInt(77), value);
    defer e.rt.vault.remove(@fromBackingInt(77));
    const Case = struct { call: api.ReadCall, holds: bool };
    const cases = [_]Case{
        // The receipt that ends at checkpoint 2 holds its line; the others do not.
        .{ .call = .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(2) } } }, .holds = true },
        .{ .call = .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(3) } } }, .holds = false },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } }, .holds = true },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = @fromBackingInt(1) } } }, .holds = true },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = @fromBackingInt(2) } } }, .holds = false },
        .{ .call = .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } }, .holds = true },
        .{ .call = .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = @fromBackingInt(2) } } }, .holds = false },
    };
    for (&cases) |*case| {
        const bytes = try answerBytes(e, &case.call);
        defer gpa.free(bytes);
        // Neither in what is handed out, nor in the answer's memory where the refusal does not
        // reach.
        const leaked = std.mem.indexOf(u8, bytes, value) != null or std.mem.indexOf(u8, std.mem.asBytes(e.reply), value) != null;
        const refused = switch (e.reply.*) {
            .read => |r| switch (r) {
                .refused => |code| code == .not_allowed,
                else => false,
            },
            .call, .stop_engine => false,
        };
        std.testing.expect(!leaked and refused == case.holds) catch |err| {
            std.debug.print("{any}: the value handed out {}, refused {}\n", .{ case.call, leaked, refused });
            return err;
        };
    }
}

/// The first end of a pair of local sockets as a ready connection `c`; the second, which it
/// returns, is the peer's. Neither end waits.
fn connOf(c: *Conn, fds: [2]sys.Fd) !sys.Fd {
    c.* = .{ .fd = fds[0], .ready = true };
    try socket.setNonBlocking(fds[0]);
    try socket.setNonBlocking(fds[1]);
    return fds[1];
}

/// Every byte `e` sent `c`, read on `peer`: what `c` still holds waiting is sent as the peer
/// reads, until nothing is left or the connection is closed. The caller frees it.
fn sentTo(e: *Engine, c: *Conn, peer: sys.Fd) ![]u8 {
    const gpa = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try socket.recvSome(peer, &buf) orelse 0;
        if (n > 0) {
            try got.appendSlice(gpa, buf[0..n]);
            continue;
        }
        if (!c.live() or c.pending() == 0) break;
        e.flushOut(c);
    }
    return got.toOwnedSlice(gpa);
}

/// What `e` sends a peer that reads `call`, as `read` gets it from the socket.
fn readFrom(e: *Engine, c: *Conn, peer: sys.Fd, call: api.ReadCall) ![]u8 {
    const body = try std.testing.allocator.create([api.body_size_max]u8);
    defer std.testing.allocator.destroy(body);
    const request: api.Read = .{ .history = e.rt.state().history, .call = call };
    const bytes = try api.encodeToBuffer(api.Read, &request, body);
    const msg: socket.Message = .{ .header = HostCalls.header(.read, 0, 1, bytes), .body = bytes };
    e.read(c, &msg);
    return sentTo(e, c, peer);
}

/// Sends `call` as request `number` of `session`, and returns what the runtime answers.
fn sendCall(e: *Engine, session: u64, number: u64, call: api.MutationCall) !runtime.Answer {
    const body = try std.testing.allocator.create([api.body_size_max]u8);
    defer std.testing.allocator.destroy(body);
    const request: api.Request = .{ .history = e.rt.state().history, .call = call };
    const bytes = try api.encodeToBuffer(api.Request, &request, body);
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.request, session, number, bytes), bytes, &sink);
    return sink.answered.?;
}

test "no event a follower replays and no read's answer holds a value the vault holds, when text held the value before the vault did" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var adder = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    e.read_request = try gpa.create(api.Read);
    defer gpa.destroy(e.read_request);
    e.chunk = try gpa.create(api.StateChunk);
    defer gpa.destroy(e.chunk);
    e.projection = try gpa.create(core.projection.Projection);
    defer gpa.destroy(e.projection);
    defer for (&e.conns) |*c| e.closeConn(c);

    const value = "tok-9f3a2b7c11d04e";
    const earlier = "tok-earlier-5e0d2c";
    const main: api.ComputerId = @fromBackingInt(1);
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const addOf = struct {
        fn f(name: []const u8, v: []const u8, h: api.SecretHosts) !api.MutationCall {
            return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = h, .value = try api.SecretValue.init(v) } } };
        }
    }.f;
    try adder.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const first = @backingInt(e.rt.state().lastEvent());
    // A checkpoint's label holds a value, then a secrets.add of it: refused, as text the state
    // holds, the label's event in the ring among it, already holds the value.
    try adder.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ earlier) } } });
    const refused_add = try sendCall(e, adder.session, adder.number, try addOf("early", earlier, hosts));
    try std.testing.expect(refused_add == .refused and refused_add.refused == .invalid_input);
    const add = try addOf("token", value, hosts);
    const add_number = adder.number;
    try adder.run(add);
    try std.testing.expectEqual(@as(usize, 1), e.rt.vault.count());

    // The engine stops and starts again: the vault, held only in memory, starts empty, and
    // another client of the host writes the value into a checkpoint's label, a computer's name
    // and a host, which the vault holds no value to refuse.
    e.dropIndexes();
    e.rt.close(.clean);
    try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
    try std.testing.expectEqual(@as(usize, 0), e.rt.vault.count());
    var other = try openSession(e);
    try other.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ value) } } });
    try other.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(value), .network_mode = .limited } } });
    try other.run(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init(value ++ ".example.com") } } });
    const named: api.ComputerId = for (e.rt.state().computers.constSlice()) |*row| {
        if (std.mem.eql(u8, row.name.slice(), value)) break row.id;
    } else return error.TestUnexpectedResult;
    // The first client, never answered as far as it knows, sends its secrets.add again: it gets
    // its first reply, and the value stays out of the vault, as a new secrets.add of it is
    // refused.
    const again = try sendCall(e, adder.session, add_number, add);
    try std.testing.expect(again == .reply and again.reply == .accepted);
    const fresh = try sendCall(e, other.session, other.number, try addOf("token-again", value, hosts));
    try std.testing.expect(fresh == .refused and fresh.refused == .invalid_input);

    // A follower from before both labels replays every event since, the labels' among them.
    var leaks: usize = 0;
    {
        const c = &e.conns[0];
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        const peer = try connOf(c, fds);
        defer sys.close(peer);
        defer e.closeConn(c);
        try followFrom(e, c, .{ .history = e.rt.state().history, .after = @fromBackingInt(first) });
        const sent = try sentTo(e, c, peer);
        defer gpa.free(sent);
        try std.testing.expect(c.live() and c.follow != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "deploy ") != null);
        if (e.rt.vault.appearsIn(sent)) {
            std.debug.print("a follower from event {d} is sent a value the vault holds\n", .{first});
            leaks += 1;
        }
    }
    // Every read that answers from the state's rows, or from the labels of the record.
    const reads = [_]api.ReadCall{
        .{ .engine = .snapshot },
        .{ .computers = .list },
        .{ .computers = .{ .get = .{ .computer = named } } },
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .secrets = .{ .list = .{ .after = null } } },
    };
    for (reads) |call| {
        const c = &e.conns[1];
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        const peer = try connOf(c, fds);
        defer sys.close(peer);
        defer e.closeConn(c);
        const sent = try readFrom(e, c, peer, call);
        defer gpa.free(sent);
        if (e.rt.vault.appearsIn(sent)) {
            std.debug.print("{any} is answered with a value the vault holds\n", .{call});
            leaks += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), leaks);
}

/// An engine whose runtime is open on `ops`, with one computer, `main` (1), that took
/// checkpoint 1, allowed `a.example`, took 2, saved 3 before going back to 1, allowed
/// `b.example`, and took 4: 4's line names 1 as its parent.
fn readyAcrossRestore(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var host = try openForReads(e, gpa, ops);
    errdefer e.rt.close(.crash);
    errdefer std.testing.allocator.destroy(e.reply);
    const main: api.ComputerId = @fromBackingInt(1);
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("one") } } },
        .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("a.example") } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("two") } } },
        .{ .checkpoints = .{ .restore = .{ .computer = main, .checkpoint = @fromBackingInt(1) } } },
        .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("b.example") } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("three") } } },
    };
    for (calls) |call| try host.run(call);
}

fn withAcrossRestore(comptime body: fn (e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) anyerror!void) !void {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyAcrossRestore(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    try body(e, arena_state.allocator(), &loaded);
}

test "across a restore: the receipt a click on a checkpoint opens starts at the parent its line names" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            // `checkpoints.list`: 4 was taken after going back to 1.
            try expectReply(try e.answerFor(&.{ .checkpoints = .{ .list = .{ .computer = @fromBackingInt(1), .after = null } } }, api.version));
            const rows = e.reply.read.checkpoints_list.rows.constSlice();
            try std.testing.expectEqual(@as(?u64, 1), if (rows[3].parent) |p| @backingInt(p) else null);
            const ending = try receiptFor(e, arena, loaded, .{ .by_id = @fromBackingInt(4) });
            try std.testing.expectEqual(@as(?u64, 1), ending.from_checkpoint);
        }
    }.run);
}

test "across a restore: a receipt from 1 to 4 holds nothing of the branch the restore left" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            const span = try receiptFor(e, arena, loaded, spanOf(1, 1, 4));
            var saw_restore = false;
            var left: usize = 0;
            for (span.lines) |*l| {
                const cp = receipts.intField(l.object, "checkpoint");
                const of_branch = std.mem.indexOf(u8, l.raw, "a.example") != null or
                    (std.mem.eql(u8, l.kind, "computer_checkpoint") and cp != null and (cp.? == 2 or cp.? == 3));
                if (of_branch) left += 1;
                if (std.mem.eql(u8, l.kind, "computer_checkpoint") and cp == 1 and
                    !receipt_index.takenMark(l) and receipts.intField(l.object, "parent") == 3)
                {
                    saw_restore = true;
                }
            }
            try std.testing.expect(saw_restore);
            const markdown = try receipts.render(arena, &span, .markdown, false, false);
            try std.testing.expect(std.mem.indexOf(u8, markdown, "went back to `#1` from `#3`") != null);
            try std.testing.expectEqual(@as(usize, 0), left);
        }
    }.run);
}

test "across a restore: no receipt runs to 4 from 2, which is not on its way" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, try refusalFor(e, arena, loaded, spanOf(1, 2, 4)));
        }
    }.run);
}

/// The boot of a Linux computer as its record holds it, on `computer`: `reports` lines of the
/// kernel ring's and `facts` of the disk tap's.
fn writeBoot(e: *Engine, computer: u64, reports: usize, facts: usize) !void {
    const scope = try e.rt.recording.scopeFor(computer);
    scope.segment_size_max = recorder.segment_size_max_default;
    const t: i64 = 1_800_000_000_000_000_000;
    var buf: [512]u8 = undefined;
    for (0..reports) |i| {
        const fields = try std.fmt.bufPrint(&buf, "op=\"create\";pid={d};pser={d};thread=false;dev=26;ino={d};gen=1;sync_tid=0;aux=0;name=\"memory.pressure\"", .{ i, i, i });
        try scope.append(t, "file", .{ .inside_report = .kernel_ring }, RawFields{ .text = fields });
    }
    for (0..facts) |i| {
        const fields = try std.fmt.bufPrint(&buf, "op=\"change\";path=\"/var/lib/systemd/unit-{d}\";ino={d};gen=1;commit={d};size=1;mode=33188;metadata=true;checksum_unchecked=false", .{ i, i, i });
        try scope.append(t, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = fields });
    }
}

test "the receipt of a computer's first boot is handed back whole as text, past what one connection holds at once" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.read_request = try gpa.create(api.Read);
    defer gpa.destroy(e.read_request);
    defer for (&e.conns) |*c| e.closeConn(c);
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    // Markdown summarizes `kernel_ring` reports cleanly, so 18,000 reports + 3,000 facts ensures
    // the full `--include-record --include-diffs` export still exceeds the 4 MiB connection queue.
    try writeBoot(e, 1, 18_000, 3_000);
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("booted") } } });

    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    const c = &e.conns[0];
    const peer = try connOf(c, fds);
    defer sys.close(peer);
    const sent = try readFrom(e, c, peer, .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(1) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } });
    defer gpa.free(sent);
    try std.testing.expect(c.live());

    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var at: usize = 0;
    var index: u16 = 0;
    var count: u16 = 1;
    while (at < sent.len) : (index += 1) {
        const header = try api.decodeHeader(sent[at..][0..api.header_size]);
        try api.decodeAll(api.ReplyBody, sent[at + api.header_size ..][0..header.body_size], reply);
        at += api.header_size + header.body_size;
        switch (reply.read) {
            .refused => |code| {
                std.debug.print("the export was refused: {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
            .receipts_export => |x| {
                try std.testing.expectEqual(index, x.text.index);
                count = x.text.count;
                try text.appendSlice(gpa, x.text.bytes.slice());
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(count, index);
    // The whole receipt: past the most bytes one connection holds waiting, its last line there.
    try std.testing.expect(text.items.len > e.opts.out_queue_max);
    try std.testing.expect(std.mem.startsWith(u8, text.items, "# Receipt 1\n"));
    try std.testing.expect(std.mem.endsWith(u8, text.items, "```\n"));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "\"label\":\"booted\"") != null);
    // Nothing of it is held once it was sent.
    try std.testing.expect(c.rest == null);

    // Past the most the engine holds, it is refused by name, and the connection answers on.
    e.opts.export_text_max = text.items.len - 1;
    const refused = try readFrom(e, c, peer, .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(1) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } });
    defer gpa.free(refused);
    try api.decodeAll(api.ReplyBody, refused[api.header_size..], reply);
    try std.testing.expectEqual(api.ErrorCode.source_full, reply.read.refused);
    try std.testing.expect(c.live());
}

test "follower receipts.export enqueues all chunks without interleaving events" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.read_request = try gpa.create(api.Read);
    defer gpa.destroy(e.read_request);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    defer for (&e.conns) |*c| e.closeConn(c);

    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    // Enough lines for multiple 60 KiB export chunks (> AF_UNIX SO_SNDBUF), while fitting in out_queue_max / 2.
    try writeBoot(e, 1, 1_200, 300);
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("snap") } } });

    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    const c = &e.conns[0];
    const peer = try connOf(c, fds);
    defer sys.close(peer);
    c.follow = .{ .history = e.rt.state().history, .after = @backingInt(e.rt.state().lastEvent()) };

    // Issue the export read without draining peer yet so the socket buffer fills mid-export.
    const body = try gpa.create([api.body_size_max]u8);
    defer gpa.destroy(body);
    const request: api.Read = .{ .history = e.rt.state().history, .call = .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(1) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } } };
    const req_bytes = try api.encodeToBuffer(api.Read, &request, body);
    const msg: socket.Message = .{ .header = HostCalls.header(.read, 0, 1, req_bytes), .body = req_bytes };
    e.read(c, &msg);
    try std.testing.expect(c.live());
    try std.testing.expect(c.rest == null);
    try std.testing.expect(c.pending() > 0);

    // Emit a new event and push to the follower while export chunks are still pending in c.out.
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("second"), .network_mode = .limited } } });
    e.pushEvents(c);
    try std.testing.expect(c.live());

    const sent = try sentTo(e, c, peer);
    defer gpa.free(sent);

    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    var at: usize = 0;
    var expected_index: u16 = 0;
    var total_chunks: ?u16 = null;
    var events_seen: usize = 0;
    while (at < sent.len) {
        const header = try api.decodeHeader(sent[at..][0..api.header_size]);
        const payload = sent[at + api.header_size ..][0..header.body_size];
        at += api.header_size + header.body_size;
        switch (header.kind) {
            .reply => {
                // No .events frame may appear before the final chunk of the export reply.
                try std.testing.expectEqual(@as(usize, 0), events_seen);
                try api.decodeAll(api.ReplyBody, payload, reply);
                const x = reply.read.receipts_export.text;
                try std.testing.expectEqual(expected_index, x.index);
                total_chunks = x.count;
                expected_index += 1;
            },
            .events => {
                // Events may only arrive once every chunk of the export reply has been sent.
                try std.testing.expect(total_chunks != null);
                try std.testing.expectEqual(total_chunks.?, expected_index);
                events_seen += 1;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(total_chunks.? >= 2);
    try std.testing.expectEqual(total_chunks.?, expected_index);
    try std.testing.expect(events_seen >= 1);
}

test "stalled export holder and stalled follower expire at io_timeout_ms and release export budget" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.read_request = try gpa.create(api.Read);
    defer gpa.destroy(e.read_request);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    e.opts.io_timeout_ms = 500;
    e.opts.idle_timeout_ms = 600_000;
    defer for (&e.conns) |*c| e.closeConn(c);

    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try writeBoot(e, 1, 1_200, 300);
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("snap") } } });

    // 1. Non-follower holds c.rest without reading from peer0.
    var fds0: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds0));
    const c0 = &e.conns[0];
    const peer0 = try connOf(c0, fds0);
    defer sys.close(peer0);
    e.now_ns = 10 * std.time.ns_per_s;
    c0.last_active_ns = e.now_ns;

    const body = try gpa.create([api.body_size_max]u8);
    defer gpa.destroy(body);
    const export_call: api.ReadCall = .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(1) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } };
    const request: api.Read = .{ .history = e.rt.state().history, .call = export_call };
    const req_bytes = try api.encodeToBuffer(api.Read, &request, body);
    const msg: socket.Message = .{ .header = HostCalls.header(.read, 0, 1, req_bytes), .body = req_bytes };
    e.read(c0, &msg);
    try std.testing.expect(c0.live());
    try std.testing.expect(c0.rest != null);
    const held_len = c0.rest.?.text.len;
    e.opts.export_text_max = held_len;

    // A second client is blocked by source_full while c0 holds the export budget.
    var fds1: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds1));
    const c1 = &e.conns[1];
    const peer1 = try connOf(c1, fds1);
    defer sys.close(peer1);
    c1.last_active_ns = e.now_ns;
    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    {
        const refused = try readFrom(e, c1, peer1, export_call);
        defer gpa.free(refused);
        try api.decodeAll(api.ReplyBody, refused[api.header_size..], reply);
        try std.testing.expectEqual(api.ErrorCode.source_full, reply.read.refused);
    }

    // c0 must expire at io_timeout_ms (500ms), not idle_timeout_ms (600s).
    const due0 = c0.last_active_ns + Engine.ms(e.opts.io_timeout_ms);
    try std.testing.expectEqual(due0, e.deadlineOf(c0));
    e.expireConns(due0 - 1);
    try std.testing.expect(c0.live());
    e.expireConns(due0);
    try std.testing.expect(!c0.live());
    try std.testing.expect(c0.rest == null);

    // Budget is released: c1's export now succeeds.
    {
        const ok_bytes = try readFrom(e, c1, peer1, export_call);
        defer gpa.free(ok_bytes);
        const h = try api.decodeHeader(ok_bytes[0..api.header_size]);
        try api.decodeAll(api.ReplyBody, ok_bytes[api.header_size..][0..h.body_size], reply);
        try std.testing.expectEqual(@as(u16, 0), reply.read.receipts_export.text.index);
    }

    // 2. Follower with pending bytes also expires at io_timeout_ms (whereas an idle follower does not).
    var fds2: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds2));
    const c2 = &e.conns[2];
    const peer2 = try connOf(c2, fds2);
    defer sys.close(peer2);
    c2.last_active_ns = 1 * std.time.ns_per_s;
    c2.follow = .{ .history = e.rt.state().history, .after = @backingInt(e.rt.state().lastEvent()) };
    try std.testing.expectEqual(std.math.maxInt(u64), e.deadlineOf(c2));

    e.now_ns = 20 * std.time.ns_per_s;
    e.read(c2, &msg);
    try std.testing.expect(c2.live());
    try std.testing.expect(c2.pending() > 0);
    const due2 = c2.last_active_ns + Engine.ms(e.opts.io_timeout_ms);
    try std.testing.expectEqual(due2, e.deadlineOf(c2));
    e.expireConns(due2 - 1);
    try std.testing.expect(c2.live());
    e.expireConns(due2);
    try std.testing.expect(!c2.live());
}

test "record.browse pages newest-first, searches case-insensitively, reports exact report_count, and refuses secret leaks" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try writeBoot(e, 1, 15, 6);
    const scope = try e.rt.recording.scopeFor(1);
    try scope.append(1_800_000_000_000_000_100, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = "host=\"Special-Host.Example\";bytes_out=12;bytes_in=34" });
    try scope.commit();

    // Limit 0 returns exact totals with 0 lines.
    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .all,
        .limit = 0,
        .after_seq = null,
        .before_seq = null,
        .search = null,
    } } }, api.version));
    try std.testing.expectEqual(@as(usize, 0), e.reply.read.record_browse.lines.slice().len);
    try std.testing.expectEqual(@as(u64, 15), e.reply.read.record_browse.report_count);
    try std.testing.expect(e.reply.read.record_browse.total_lines >= 22);

    // Search finds the host case-insensitively across facts.
    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 10,
        .after_seq = null,
        .before_seq = null,
        .search = try api.RecordSearchText.init("special-host"),
    } } }, api.version));
    try std.testing.expect(std.mem.indexOf(u8, e.reply.read.record_browse.lines.slice(), "Special-Host.Example") != null);
    try std.testing.expectEqual(@as(?u64, null), e.reply.read.record_browse.next_before_seq);

    // Facts-only paging skips all 15 kernel_ring reports.
    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 3,
        .after_seq = null,
        .before_seq = null,
        .search = null,
    } } }, api.version));
    try std.testing.expect(std.mem.indexOf(u8, e.reply.read.record_browse.lines.slice(), "\"is\":\"report\"") == null);
    try std.testing.expect(e.reply.read.record_browse.next_before_seq != null);

    // A single matching line over `api.RecordText.capacity` is refused with `source_full`.
    const huge = try gpa.alloc(u8, api.RecordText.capacity + 256);
    defer gpa.free(huge);
    @memset(huge, 'z');
    const HugeFields = struct {
        blob: []const u8,
        pub fn writeFields(self: @This(), jw: *std.json.Stringify) io.json.Error!void {
            try jw.objectField("blob");
            try jw.write(self.blob);
        }
    };
    const saved_max = scope.source_line_max;
    scope.source_line_max = api.RecordText.capacity + 1024;
    defer scope.source_line_max = saved_max;
    try scope.append(1_800_000_000_000_000_200, "file_change", .{ .outside_fact = .disk_tap }, HugeFields{ .blob = huge });
    scope.source_line_max = saved_max;
    try scope.commit();
    const huge_seq = scope.next_seq - 1;
    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 1,
        .after_seq = huge_seq - 1,
        .before_seq = huge_seq + 1,
        .search = null,
    } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.source_full, e.reply.read.refused);

    // Add a secret, then append both a `file_change` whose path `handOut` redacts and an
    // unredacted line containing the secret value directly to the scope:
    // 1. Searching for the secret in the redacted path does NOT match (matched post-redaction).
    // 2. Searching with an unrelated needle across the leaked line still refuses `.not_allowed`
    //    (no boolean oracle distinguishing matching vs non-matching guesses).
    const secret_val = "sk_secret_browse_oracle_9999";
    var hosts_list: api.SecretHosts = .{};
    try hosts_list.append(try api.Host.init("api.example.com"));
    try host.run(.{ .secrets = .{ .add = .{
        .name = try api.SecretName.init("browse-tok"),
        .allowed_hosts = hosts_list,
        .value = try api.SecretValue.init(secret_val),
    } } });

    const PathFields = struct {
        path: []const u8,
        pub fn writeFields(self: @This(), jw: *std.json.Stringify) io.json.Error!void {
            try jw.objectField("op");
            try jw.write("write");
            try jw.objectField("path");
            try jw.write(self.path);
            try jw.objectField("path_escaped");
            try jw.write(true);
        }
    };
    try scope.append(1_800_000_000_000_000_300, "file_change", .{ .outside_fact = .disk_tap }, PathFields{ .path = "\\x01" ++ secret_val });
    const redacted_seq = scope.next_seq - 1;
    try scope.append(1_800_000_000_000_000_301, "host_reached", .{ .outside_fact = .boundary }, HugeFields{ .blob = secret_val });
    const leaked_seq = scope.next_seq - 1;
    try scope.commit();

    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 10,
        .after_seq = redacted_seq - 1,
        .before_seq = redacted_seq + 1,
        .search = try api.RecordSearchText.init("browse_oracle_9999"),
    } } }, api.version));
    try std.testing.expectEqual(@as(usize, 0), e.reply.read.record_browse.lines.slice().len);

    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 10,
        .after_seq = leaked_seq - 1,
        .before_seq = leaked_seq + 1,
        .search = try api.RecordSearchText.init("totally-unrelated-needle"),
    } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    try expectReply(try e.answerFor(&.{ .record = .{ .browse = .{
        .computer = @fromBackingInt(1),
        .since_ns = null,
        .until_ns = null,
        .kinds = null,
        .is = .fact,
        .limit = 10,
        .after_seq = leaked_seq - 1,
        .before_seq = leaked_seq + 1,
        .search = null,
    } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
}

test "a half-close during a frame drains replies owed for earlier requests" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.ops = &ops;
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = &ops };
    e.stats = .{};
    e.now_ns = 0;
    e.accept_paused_until = null;
    e.kept_diffs = @splat(null);
    e.asking = null;
    e.diff_turns = 0;

    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    var c: Conn = undefined;
    const peer = try connOf(&c, fds);
    defer sys.close(peer);
    defer e.closeConn(&c);
    c.in = try gpa.create(socket.FrameBuf);

    const reply: [4096]u8 = @splat(0xab);
    var queued: usize = 0;
    while (c.live() and c.pending() == 0) {
        e.queue(&c, &reply);
        queued += reply.len;
    }
    try std.testing.expect(c.live() and c.pending() > 0);
    try std.testing.expectEqual(@as(usize, 1), try socket.sendSome(peer, "x"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(peer, std.c.SHUT.WR));
    try e.onReadable(&c);

    const received = try sentTo(e, &c, peer);
    defer gpa.free(received);
    try std.testing.expectEqual(queued, received.len);
    try std.testing.expect(std.mem.allEqual(u8, received, 0xab));
    try std.testing.expect(!c.live());
}

/// A line of a test record whose fields are written as they are: a checkpoint's, or a line a
/// source numbered.
const RawFields = struct {
    text: []const u8,

    pub fn writeFields(f: RawFields, jw: *json.Stringify) json.Error!void {
        var it = std.mem.splitScalar(u8, f.text, ';');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            try jw.objectField(pair[0..eq]);
            try jw.beginWriteRaw();
            try jw.writer.writeAll(pair[eq + 1 ..]);
            jw.endWriteRaw();
        }
    }
};

test "the index takes a checkpoint, goes back to one, and finds a computer's first line only from the engine's own lines" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const scope = try e.rt.recording.scopeFor(80);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    const rec: recorder.Source = .{ .outside_fact = .recorder };
    // The engine's kinds from other sources: a computer added, a checkpoint taken, one gone back
    // to, and one that names no checkpoint at all.
    try scope.append(t, "computer_added", boundary, RawFields{ .text = "computer_id=80;parent_computer=1;parent_checkpoint=1" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=801;parent=null;taken=true" });
    try scope.append(t, "computer_checkpoint", boundary, RawFields{ .text = "checkpoint=801;parent=802;taken=false" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "taken=true" });
    try scope.append(t, "computer_checkpoint", engineSource(e), RawFields{ .text = "checkpoint=802;parent=null;taken=true" });
    try scope.append(t, "computer_checkpoint", boundary, RawFields{ .text = "checkpoint=803;parent=802;taken=true" });
    try scope.commit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try e.indexed(arena, @fromBackingInt(80));
    try std.testing.expectEqual(@as(usize, 1), p.index.taken.items.len);
    const only = p.index.taken.items[0];
    try std.testing.expectEqual(@as(u64, 802), only.checkpoint);
    try std.testing.expectEqual(@as(?u64, null), only.parent);
    try std.testing.expectEqual(@as(u64, 0), only.restored_at);
    try std.testing.expectEqual(@as(?recorder.Located, null), p.index.added);
    try std.testing.expectEqual(@as(usize, 0), p.index.restored.items.len);
    // The engine's own `computer_added` line is the computer's first.
    try scope.append(t, "computer_added", engineSource(e), RawFields{ .text = "computer_id=80" });
    try scope.commit();
    const again = try e.indexed(arena, @fromBackingInt(80));
    try std.testing.expectEqual(@as(u64, 7), again.index.added.?.seq);
}

test "the engine cuts a source's lines at the numbers a checkpoint names, as the receipts module reads the whole record" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    // Line 3, the boundary's second, is written after checkpoint 702's moment and before its
    // line: 702 names 1 as the boundary's last line before it.
    const scope = try e.rt.recording.scopeFor(70);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    const rec = engineSource(e);
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=701;parent=null;taken=true;source_counts=[{\"count\":1,\"last\":0}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"a.example\";count={\"id\":1,\"n\":1}" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"b.example\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "tool_call", boundary, RawFields{ .text = "text=\"before 702\"" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=702;parent=701;taken=true;source_counts=[{\"count\":1,\"last\":1}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"c.example\";count={\"id\":1,\"n\":3}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=703;parent=702;taken=true;source_counts=[{\"count\":1,\"last\":3}]" });
    try scope.commit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/c70", .{e.rt.recording.rootZ()});
    _ = try recorder.queryWithSys(arena, &ops, dir, 70, .{}, &out);
    const whole = try receipts.parseLines(arena, out.items);
    const all = try receipts.causalMarks(arena, whole);
    for ([_][2]?u64{ .{ null, 702 }, .{ null, 703 }, .{ 701, 703 } }) |span| {
        const want = try receipts.receiptAlong(arena, "c70", whole, all, span[0], span[1].?);
        const got = try receiptFor(e, arena, &loaded, if (span[0]) |f| spanOf(70, f, span[1].?) else .{ .by_id = @fromBackingInt(span[1].?) });
        try std.testing.expectEqual(want.lines.len, got.lines.len);
        for (want.lines, got.lines) |w, g| try std.testing.expectEqualStrings(w.raw, g.raw);
    }
    const two = try receiptFor(e, arena, &loaded, .{ .by_id = @fromBackingInt(702) });
    for (two.lines) |*l| if (receipts.strField(l.object, "host")) |h| try std.testing.expectEqualStrings("a.example", h);
}

test "the engine cuts a count that closes between two checkpoints as the receipts module does: no line falls between the receipts" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const scope = try e.rt.recording.scopeFor(71);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    const rec = engineSource(e);
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=711;parent=null;taken=true;source_counts=[{\"count\":1,\"last\":0}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"a.example\";count={\"id\":1,\"n\":1}" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"b.example\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=712;parent=711;taken=true;source_counts=[{\"count\":1,\"last\":1}]" });
    try scope.append(t, "mark", .{ .outside_fact = .recorder }, RawFields{ .text = "mark=\"count_end\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=713;parent=712;taken=true" });
    try scope.commit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/c71", .{e.rt.recording.rootZ()});
    _ = try recorder.queryWithSys(arena, &ops, dir, 71, .{}, &out);
    const whole = try receipts.parseLines(arena, out.items);
    const all = try receipts.causalMarks(arena, whole);
    var hosts: usize = 0;
    for ([_][2]?u64{ .{ null, 712 }, .{ null, 713 }, .{ 711, 713 } }) |span| {
        const want = try receipts.receiptAlong(arena, "c71", whole, all, span[0], span[1].?);
        const got = try receiptFor(e, arena, &loaded, if (span[0]) |f| spanOf(71, f, span[1].?) else .{ .by_id = @fromBackingInt(span[1].?) });
        try std.testing.expectEqual(want.lines.len, got.lines.len);
        for (want.lines, got.lines) |w, g| try std.testing.expectEqualStrings(w.raw, g.raw);
        if (span[0] == null) for (got.lines) |*l| {
            hosts += @intFromBool(receipts.strField(l.object, "host") != null);
        };
    }
    // Each line a source wrote is in one receipt of the two.
    try std.testing.expectEqual(@as(usize, 2), hosts);
}

test "with a secret whose value the vault does not hold, the hosts seen and the diff of checkpoints are refused" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main = e.rt.state().computers.items[0].id;
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try h.run(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init("gate-value-91") } } });
    const reads = [_]api.ReadCall{
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } },
    };
    // With every value held, both are answered.
    for (&reads) |*call| {
        try expectReply(try e.answerFor(call, api.version));
        switch (e.reply.read) {
            .refused => return error.TestUnexpectedResult,
            else => {},
        }
    }
    const secret = e.rt.state().secrets.items[0].id;
    const secrets: api.ReadCall = .{ .secrets = .{ .list = .{ .after = null } } };
    try expectReply(try e.answerFor(&secrets, api.version));
    try std.testing.expect(!e.reply.read.secrets_list.rows.items[0].value_missing);
    e.rt.vault.remove(secret);
    try std.testing.expect(!e.rt.vaultComplete());
    // The list of secrets says which one it is: deleting it is the way out.
    try expectReply(try e.answerFor(&secrets, api.version));
    try std.testing.expect(e.reply.read.secrets_list.rows.items[0].value_missing);
    for (&reads) |*call| {
        try expectReply(try e.answerFor(call, api.version));
        switch (e.reply.read) {
            .refused => |code| try std.testing.expectEqual(api.ErrorCode.not_allowed, code),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "the pages of a diff after its first read none of the record's lines again, and a value added between two pages is refused" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    const Changes = struct {
        fn write(eng: *Engine, first: usize, count: usize, op: []const u8, size: u64) !void {
            const scope = try eng.rt.recording.scopeFor(1);
            for (first..first + count) |i| {
                var buf: [128]u8 = undefined;
                const fields = try std.fmt.bufPrint(&buf, "op=\"{s}\";path=\"/work/f{d:0>4}\";size={d}", .{ op, i, size });
                try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = fields });
            }
            try scope.commit();
        }
    };
    // Files made before the first checkpoint, all changed between it and the second, with as
    // many made there: four pages and more.
    try Changes.write(e, 0, 100, "create", 5);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try Changes.write(e, 0, 200, "create", 9);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });

    var after: ?u32 = null;
    var rows: usize = 0;
    var first_reads: u64 = 0;
    while (true) {
        const before = sim.op_calls.get(.pread);
        try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = after } } }, api.version));
        const reads = sim.op_calls.get(.pread) - before;
        const page = &e.reply.read.checkpoints_diff;
        for (page.rows.constSlice()) |*row| {
            var buf: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "/work/f{d:0>4}", .{rows}), row.path.slice());
            try std.testing.expectEqual(if (rows < 100) api.DiffKind.changed else .added, row.kind);
            try std.testing.expectEqual(if (rows < 100) @as(?u64, 5) else null, row.size_before);
            try std.testing.expectEqual(@as(?u64, 9), row.size_after);
            rows += 1;
        }
        if (after == null) {
            first_reads = reads;
            try std.testing.expect(first_reads > 0);
        } else try std.testing.expectEqual(@as(u64, 0), reads);
        after = page.next orelse break;
    }
    try std.testing.expectEqual(@as(usize, 200), rows);

    // A first page is read from the record again, and so is one that begins where no row is: what
    // it asks for is not in the rows kept. The page after one goes on from them.
    const Asked = struct { after: ?u32, reads: bool };
    for ([_]Asked{ .{ .after = null, .reads = true }, .{ .after = null, .reads = true }, .{ .after = 48, .reads = false }, .{ .after = 200, .reads = true }, .{ .after = std.math.maxInt(u32), .reads = true } }) |asked| {
        const before = sim.op_calls.get(.pread);
        try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = asked.after } } }, api.version));
        try std.testing.expectEqual(asked.reads, sim.op_calls.get(.pread) > before);
    }

    // A page of other checkpoints between two pages changes neither's rows.
    const ask: api.ReadCall = .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = 150 } } };
    const back: api.ReadCall = .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(2), .to = @fromBackingInt(1), .after = 150 } } };
    for (0..2) |_| {
        try expectReply(try e.answerFor(&ask, api.version));
        try std.testing.expectEqual(api.DiffKind.added, e.reply.read.checkpoints_diff.rows.items[0].kind);
        try expectReply(try e.answerFor(&back, api.version));
        try std.testing.expectEqual(api.DiffKind.removed, e.reply.read.checkpoints_diff.rows.items[0].kind);
    }

    // The span holds the value of a secret added since its first page: no page of it is handed
    // out, wherever the value is.
    try expectReply(try e.answerFor(&ask, api.version));
    try std.testing.expectEqual(@as(usize, 48), e.reply.read.checkpoints_diff.rows.len);
    try e.rt.vault.putSearched(@fromBackingInt(91), "work/f0003");
    try expectReply(try e.answerFor(&ask, api.version));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
}

test "the engine's record verifies whole while the line of who calls waits for an input to follow it" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    // A connection's first call writes who calls; one refused before it is an input, as a call
    // that holds a secret's value is, has no line after it.
    const caller: io.peer_auth.Identity = .{};
    try e.rt.recording.recordCaller(try ops.wallNs(), 1, &caller);
    try expectReply(try e.answerFor(&.{ .record = .{ .verify = .{ .computer = null } } }, api.version));
    try std.testing.expect(e.reply.read.record_verify.ok);
}

test "record.verify returns record_behind when a live computer has no scope yet and unknown_computer otherwise" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }

    // Absent computer -> unknown_computer for both head and verify.
    try expectReply(try e.answerFor(&.{ .record = .{ .head = .{ .computer = @fromBackingInt(99) } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.unknown_computer, e.reply.read.refused);
    try expectReply(try e.answerFor(&.{ .record = .{ .verify = .{ .computer = @fromBackingInt(99) } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.unknown_computer, e.reply.read.refused);

    // Live computer whose scope has not been written yet (record_behind) -> record_behind for both.
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    if (e.rt.recording.computers.fetchSwapRemove(1)) |kv| {
        kv.value.close();
        gpa.destroy(kv.value);
    }
    try expectReply(try e.answerFor(&.{ .record = .{ .head = .{ .computer = @fromBackingInt(1) } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.record_behind, e.reply.read.refused);
    try expectReply(try e.answerFor(&.{ .record = .{ .verify = .{ .computer = @fromBackingInt(1) } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.record_behind, e.reply.read.refused);
}

test "a source is called silent once its interval passed since the engine began to listen to it, never before, and never after its computer is dropped" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
    e.records = &records;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
    const tap: recorder.counts.Origin = .{ .outside_fact = .disk_tap };
    const interval = @import("recording.zig").ScopeCounts.silence_after_ns;

    e.now_ns = 10 * interval;
    {
        const cs = Engine.recordCounts(e, 1).?;
        try cs.hello(boundary, 9, 1, null, e.now_ns);
        try cs.hello(tap, 9, 1, null, e.now_ns);
        try cs.line(boundary, 1, 1, "host_reached", "{\"host\":\"pypi.org\"}", e.now_ns);
        try cs.line(tap, 2, 1, "file_change", "{\"op\":\"create\",\"path\":\"/work/a\"}", e.now_ns);
        e.records.flushCounts(1, e.now_ns);
    }
    // The engine starts again, on a Mac awake for long. One source is back at once, the other a
    // moment later: neither was silent.
    e.dropIndexes();
    e.rt.close(.crash);
    try e.rt.open(std.testing.allocator, &ops, .{ .data = "/data", .segment_size_max = 700 });
    const again = 20 * interval;
    e.now_ns = again;
    {
        const cs = Engine.recordCounts(e, 1).?;
        try cs.hello(boundary, 9, 1, 1, e.now_ns);
        e.now_ns += interval / 2;
        e.tickCounts(e.now_ns);
        try std.testing.expectEqual(@as(usize, 0), try silences(e));
        // One that does not come back is.
        try cs.heartbeat(boundary, 1, 1, e.now_ns);
        e.now_ns = again + interval;
        e.tickCounts(e.now_ns);
        try std.testing.expectEqual(@as(usize, 1), try silences(e));
    }

    // The computer is dropped while the engine holds a source's count open: its record ends.
    const st = e.rt.state();
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    h.session = @backingInt(sink.answered.?.registered);
    h.number = 1;
    try h.run(.{ .computers = .{ .drop = .{ .computer = @fromBackingInt(1) } } });
    try std.testing.expectEqual(@as(usize, 0), st.computers.constSlice().len);
    const last = e.rt.recording.existingScope(1).?.head().?.seq;
    e.now_ns += 10 * interval;
    e.tickCounts(e.now_ns);
    try std.testing.expectEqual(last, e.rt.recording.existingScope(1).?.head().?.seq);
}

test "the time a computer is paused is no silence of its sources, while it is or after" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
    e.records = &records;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
    const interval = @import("recording.zig").ScopeCounts.silence_after_ns;
    const second = std.time.ns_per_s;
    e.now_ns = interval;
    const cs = Engine.recordCounts(e, 1).?;
    try cs.hello(boundary, 9, 1, null, e.now_ns);
    try h.run(.{ .computers = .{ .start = .{ .computer = main } } });
    try h.run(.{ .computers = .{ .pause = .{ .computer = main } } });
    for (0..10) |_| {
        e.now_ns += interval / 4;
        e.tickCounts(e.now_ns);
    }
    try std.testing.expectEqual(@as(usize, 0), try silences(e));
    // Its sources, held with it, have not said a word yet when the clock next ticks.
    try h.run(.{ .computers = .{ .@"resume" = .{ .computer = main } } });
    e.now_ns += second;
    e.tickCounts(e.now_ns);
    try std.testing.expectEqual(@as(usize, 0), try silences(e));
    // One that stays quiet once the computer runs is silent.
    e.now_ns += interval;
    e.tickCounts(e.now_ns);
    try std.testing.expectEqual(@as(usize, 1), try silences(e));
}

/// How many silences the record of computer 1 holds.
fn silences(e: *Engine) !usize {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try e.rt.recording.existingScope(1).?.query(std.testing.allocator, .{}, &out);
    return std.mem.count(u8, out.items, "\"kind\":\"silence\"");
}

/// A helper's end of one link to the record's socket, sending for one source of one computer, the
/// engine on a simulated machine.
const TestLink = struct {
    fd: sys.Fd,
    computer: u64,
    origin: recorder.counts.Origin,

    fn open(e: *Engine, path: [:0]const u8, computer: u64, origin: recorder.counts.Origin) !TestLink {
        const l: TestLink = .{ .fd = try socket.connect(path), .computer = computer, .origin = origin };
        errdefer socket.close(l.fd);
        // It connects as this process's user, whom the simulated machine need not have for its own.
        e.opts.peer_auth.expected_uid = socket.peerUid(l.fd) orelse return error.TestUnexpectedResult;
        try socket.setNonBlocking(l.fd);
        try turn(e);
        return l;
    }

    /// One turn of the engine's loop, for the record's links.
    fn turn(e: *Engine) !void {
        var fds: [record_server.conns_max + 1]socket.PollFd = undefined;
        const n = e.records.fillPoll(&fds);
        _ = try socket.pollMany(fds[0..n], 0);
        e.records.onPoll(fds[0..n], e.now_ns);
    }

    /// Sends `f`, has the engine take it, and returns what it answers: null for nothing.
    fn send(l: *const TestLink, e: *Engine, f: recorder.counts.Frame) !?recorder.counts.Reply {
        var buf: [512]u8 = undefined;
        const body = try recorder.counts.encode(buf[record_server.envelope_size..], f);
        std.mem.writeInt(u32, buf[0..4], @intCast(8 + 2 + body.len), .little);
        std.mem.writeInt(u64, buf[4..12], l.computer, .little);
        buf[12] = switch (l.origin) {
            .outside_fact => 0,
            .inside_report => 1,
        };
        buf[13] = switch (l.origin) {
            .outside_fact => |who| @backingInt(who),
            .inside_report => |who| @backingInt(who),
        };
        const all = buf[0 .. record_server.envelope_size + body.len];
        try std.testing.expectEqual(all.len, try socket.sendSome(l.fd, all));
        try turn(e);
        return l.take();
    }

    /// The next answer; null when none waits. `LinkClosed` when the engine closed the link.
    fn take(l: *const TestLink) !?recorder.counts.Reply {
        var got: [record_server.reply_size]u8 = undefined;
        const n = try socket.recvSome(l.fd, &got) orelse return null;
        if (n == 0) return error.LinkClosed;
        try std.testing.expectEqual(got.len, n);
        const a = std.mem.readInt(u64, got[15..23], .little);
        const b = std.mem.readInt(u64, got[23..31], .little);
        const d = std.mem.readInt(u64, got[31..39], .little);
        return .{ .origin = l.origin, .what = switch (got[14]) {
            1 => .{ .welcome = .{ .count = a, .last_held = b, .process = d } },
            2 => .{ .ack = .{ .count = a, .last = b } },
            3 => .{ .ended = .{ .count = a, .last = b } },
            4 => .{ .stale = .{ .count = a } },
            else => return error.TestUnexpectedResult,
        } };
    }

    fn line(l: *const TestLink, e: *Engine, count: u64, n: u64) !?recorder.counts.Reply {
        var buf: [64]u8 = undefined;
        return l.send(e, .{ .line = .{ .count = count, .n = n, .kind = "host_reached", .fields = try std.fmt.bufPrint(&buf, "{{\"host\":\"h{d}.org\"}}", .{n}) } });
    }

    fn hello(l: *const TestLink, e: *Engine, resume_count: ?u64) !?recorder.counts.Reply {
        return l.send(e, .{ .hello = .{ .process = 9, .version = 1, .resume_count = resume_count } });
    }
};

/// How often each of the numbers 1 to `n` of `count` is in the record of `computer`, no gap
/// among them.
fn expectEachOnce(e: *Engine, computer: u64, count: u64, n: u64) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const scope = e.rt.recording.existingScope(computer).?;
    try std.testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
    _ = try scope.query(std.testing.allocator, .{}, &out);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "\"kind\":\"gap\""));
    for (1..n + 1) |k| {
        var buf: [96]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, try std.fmt.bufPrint(&buf, "\"kind\":\"host_reached\",\"count\":{{\"id\":{d},\"n\":{d}}}", .{ count, k })));
    }
}

test "a flush of a record that fails closes the links of that computer's sources and no other's, and what they send again is there once" {
    const gpa = std.testing.allocator;
    // Whether the record then goes on by itself, or refuses its sources until a start.
    for ([_]bool{ false, true }) |refuses| for ([_]io.sim_sys.Effect{ .fail, .fail_dropping }) |effect| {
        var dir = try io.testdir.make();
        defer dir.remove();
        var path_buf: [sys.path_max]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/record.sock", .{dir.path()}, 0);
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var h = try openForReads(e, gpa, &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        e.records = try record_server.Server.open(gpa, path, e.recordTarget(), 60_000, 60_000);
        defer e.records.close();
        for ([_][]const u8{ "main", "second" }) |name| {
            try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } } });
        }
        const boundary = try TestLink.open(e, path, 1, .{ .outside_fact = .boundary });
        defer socket.close(boundary.fd);
        const tap = try TestLink.open(e, path, 1, .{ .outside_fact = .disk_tap });
        defer socket.close(tap.fd);
        const other = try TestLink.open(e, path, 2, .{ .outside_fact = .boundary });
        defer socket.close(other.fd);
        for ([_]*const TestLink{ &boundary, &tap, &other }, [_]u64{ 1, 2, 1 }) |l, count| {
            try std.testing.expectEqual(count, (try l.hello(e, null)).?.what.welcome.count);
            try std.testing.expectEqual(@as(u64, 1), (try l.line(e, count, 1)).?.what.ack.last);
        }
        (try e.rt.recording.countsFor(1)).log.refuses = refuses;
        // The next flush is of the line, and not of the header of another segment.
        e.rt.recording.existingScope(1).?.segment_size_max = recorder.segment_size_max_default;

        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = effect };
        try std.testing.expectError(error.LinkClosed, boundary.line(e, 1, 2));
        try std.testing.expect(sim.struck);
        try std.testing.expectError(error.LinkClosed, tap.take());
        try std.testing.expectEqual(@as(?recorder.counts.Reply, null), try other.take());
        try std.testing.expectEqual(@as(u64, 2), (try other.line(e, 1, 2)).?.what.ack.last);

        const again = try TestLink.open(e, path, 1, .{ .outside_fact = .boundary });
        defer socket.close(again.fd);
        try std.testing.expectEqual(@as(u64, 1), (try again.hello(e, 1)).?.what.welcome.last_held);
        if (refuses) {
            try std.testing.expectError(error.LinkClosed, again.line(e, 1, 2));
            // What the engine itself writes of the computer is written, and the engine goes on.
            const before = e.rt.recording.existingScope(1).?.head().?.seq;
            try h.run(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = null } } });
            try std.testing.expect(e.rt.recording.existingScope(1).?.head().?.seq > before);
        } else {
            try std.testing.expectEqual(@as(u64, 2), (try again.line(e, 1, 2)).?.what.ack.last);
        }

        // The machine stops, and the engine starts again: its sources take their counts up.
        sim.crash();
        sim.restart();
        e.dropIndexes();
        e.rt.close(.crash);
        try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
        const held: u64 = if (refuses) 1 else 2;
        for ([_]u64{ 1, 2 }, [_]u64{ held, 2 }) |computer, last| {
            const l = try TestLink.open(e, path, computer, .{ .outside_fact = .boundary });
            defer socket.close(l.fd);
            try std.testing.expectEqual(last, (try l.hello(e, 1)).?.what.welcome.last_held);
            for (last + 1..4) |n| try std.testing.expectEqual(n, (try l.line(e, 1, n)).?.what.ack.last);
            try expectEachOnce(e, computer, 1, 3);
            if (computer == 1) try expectEachOnce(e, 1, 2, 1);
        }
    };
}

test "a source that ended its count and lost the answer hears that it ended when it asks again, on another link or after a start" {
    const gpa = std.testing.allocator;
    var dir = try io.testdir.make();
    defer dir.remove();
    var path_buf: [sys.path_max]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/record.sock", .{dir.path()}, 0);
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.records = try record_server.Server.open(gpa, path, e.recordTarget(), 60_000, 60_000);
    defer e.records.close();
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
    {
        const l = try TestLink.open(e, path, 1, boundary);
        defer socket.close(l.fd);
        _ = try l.hello(e, null);
        for (1..4) |n| _ = try l.line(e, 1, n);
        // The answer is on its way when the link goes.
        try std.testing.expectEqual(@as(u64, 3), (try l.send(e, .{ .end = .{ .count = 1, .last = 3 } })).?.what.ended.last);
    }
    try TestLink.turn(e);
    for ([_]bool{ false, true }) |start| {
        if (start) {
            sim.crash();
            sim.restart();
            e.dropIndexes();
            e.rt.close(.crash);
            try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
        }
        const before = if (e.rt.recording.existingScope(1).?.head()) |head| head.seq else 0;
        const l = try TestLink.open(e, path, 1, boundary);
        defer socket.close(l.fd);
        try std.testing.expectEqual(@as(u64, 3), (try l.hello(e, 1)).?.what.ended.last);
        // Another process, and a count nobody ended, are told nothing of it.
        try std.testing.expectEqual(@as(u64, 1), (try l.send(e, .{ .hello = .{ .process = 10, .version = 1, .resume_count = 1 } })).?.what.stale.count);
        try std.testing.expectEqual(@as(u64, 7), (try l.hello(e, 7)).?.what.stale.count);
        try std.testing.expectEqual(before, e.rt.recording.existingScope(1).?.head().?.seq);
    }
    try expectEachOnce(e, 1, 1, 3);

    // A count the recorder closed itself is not one that ended: its source may hold more of it.
    {
        const l = try TestLink.open(e, path, 1, boundary);
        defer socket.close(l.fd);
        const count = (try l.hello(e, null)).?.what.welcome.count;
        _ = try l.line(e, count, 1);
        // A number it already holds.
        _ = try l.line(e, count, 1);
        try std.testing.expectEqual(count, (try l.hello(e, count)).?.what.stale.count);
    }
}

test "the rows of a diff go with the client that reads it, whichever page it leaves at, and not with another" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    e.stats = .{};
    e.stop_requested = .init(false);
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    e.read_request = try gpa.create(api.Read);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.out_buf);
        gpa.destroy(e.read_request);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const scope = try e.rt.recording.scopeFor(1);
    for (0..100) |i| {
        var buf: [64]u8 = undefined;
        try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = try std.fmt.bufPrint(&buf, "op=\"create\";path=\"/f{d:0>3}\";size=1", .{i}) });
    }
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });

    const peer_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(peer_buf);
    const Client = struct {
        from: u64 = 1,
        to: u64 = 2,
        conn: Conn,
        fd: sys.Fd,
        nonce: @FieldType(api.Welcome, "nonce"),

        fn open(c: *@This(), eng: *Engine, buf: *socket.FrameBuf) !void {
            var fds: [2]sys.Fd = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
            c.* = .{ .conn = .{ .fd = fds[0], .in = try std.testing.allocator.create(socket.FrameBuf) }, .fd = fds[1], .nonce = undefined };
            try socket.setNonBlocking(fds[0]);
            var hello: api.Hello = .{ .versions = .{}, .role = .command };
            try hello.versions.append(api.version);
            try socket.sendMessageVersioned(c.fd, buf, api.version, .hello, 0, 0, &socket.no_nonce, &hello);
            try eng.onReadable(&c.conn);
            var count: u64 = 0;
            const got = socket.readFrame(c.fd, buf, &count);
            var w: api.Welcome = undefined;
            try socket.decodeBody(.welcome, &got.message, &w);
            c.nonce = w.nonce;
        }

        fn ask(c: *@This(), eng: *Engine, buf: *socket.FrameBuf, after: ?u32) !void {
            const call: api.ReadCall = .{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(1), .from = @fromBackingInt(c.from), .to = @fromBackingInt(c.to), .after = after } } };
            const body = try api.encodeRead(eng.rt.store.state.history, &call, buf[api.header_size..]);
            try socket.sendRawVersioned(c.fd, buf, api.version, .read, 0, 0, &c.nonce, body.len);
            try eng.onReadable(&c.conn);
            try std.testing.expect(c.conn.live());
        }

        fn leave(c: *@This(), eng: *Engine) !void {
            sys.close(c.fd);
            try eng.onReadable(&c.conn);
            try std.testing.expect(!c.conn.live());
        }
    };
    var one: Client = undefined;
    try one.open(e, peer_buf);
    defer e.closeConn(&one.conn);
    var other: Client = undefined;
    try other.open(e, peer_buf);
    defer e.closeConn(&other.conn);
    // Another client leaves: the pages go on. The one that reads them does: nothing is kept.
    try one.ask(e, peer_buf, null);
    try std.testing.expect(e.keptDiffOf(&one.conn) != null);
    // Nor does one that asks what the same diff is missing take them with it.
    try other.ask(e, peer_buf, api.diff_gaps);
    try other.leave(e);
    try std.testing.expect(e.keptDiffOf(&one.conn) != null);
    try one.ask(e, peer_buf, 48);
    try std.testing.expect(e.keptDiffOf(&one.conn) != null);
    try one.leave(e);
    try std.testing.expect(e.keptDiffOf(&one.conn) == null);

    // Two that read a large diff each, a page in turn: each record is read once for each.
    var first: Client = undefined;
    try first.open(e, peer_buf);
    defer e.closeConn(&first.conn);
    defer sys.close(first.fd);
    var second: Client = undefined;
    try second.open(e, peer_buf);
    defer e.closeConn(&second.conn);
    defer sys.close(second.fd);
    second.from = 2;
    second.to = 1;
    try first.ask(e, peer_buf, null);
    try second.ask(e, peer_buf, null);
    const read = sim.op_calls.get(.pread);
    for ([_]u32{ 48, 96 }) |after| {
        try first.ask(e, peer_buf, after);
        try second.ask(e, peer_buf, after);
    }
    try std.testing.expectEqual(read, sim.op_calls.get(.pread));
}

test "what a diff is missing is said while another reading of it is under way" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropKeptDiffs();
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const scope = try e.rt.recording.scopeFor(1);
    const t = 1_800_000_000_000_000_000;
    try scope.append(t, "mark", .{ .outside_fact = .recorder }, RawFields{ .text = "mark=\"count_open\";count={\"id\":9,\"source\":{\"outside\":\"disk_tap\"}};process=7;source_version=2" });
    for (0..200) |i| {
        var buf: [96]u8 = undefined;
        try scope.append(t, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = try std.fmt.bufPrint(&buf, "count={{\"id\":9,\"n\":{d}}};op=\"create\";path=\"/f{d:0>3}\";since=1", .{ i + 1, i }) });
    }
    try scope.append(t, "gap", .{ .outside_fact = .recorder }, RawFields{ .text = "count={\"id\":9};after=200;missing=null;cause=\"source_died\"" });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });

    const Asked = struct {
        fn page(eng: *Engine, after: ?u32) !*const api.ReadReply {
            const how = try eng.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(1), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = after } } }, api.version);
            try std.testing.expect(how == .reply);
            return &eng.reply.read;
        }
    };
    const next = (try Asked.page(e, null)).checkpoints_diff.next.?;
    const kept = e.keptDiffOf(null).?.rows;
    // The answer to what is missing is no page of rows, and takes none from the reading under way.
    const missing = (try Asked.page(e, api.diff_gaps)).receipts_get.facts.constSlice();
    try std.testing.expect(missing.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, missing[missing.len - 1].text.slice(), "\"cause\":\"source_died\"") != null);
    try std.testing.expectEqual(kept.ptr, e.keptDiffOf(null).?.rows.ptr);
    const second = &(try Asked.page(e, next)).checkpoints_diff;
    try std.testing.expectEqual(kept.ptr, e.keptDiffOf(null).?.rows.ptr);
    try std.testing.expectEqualStrings(kept[next].path, second.rows.constSlice()[0].path.slice());
}

/// The changes of a diff's test, each `op path`, with `old>new` for a rename, and the size after
/// it, as the disk tap's lines say them, folded into `fold`. `@tid ino` after them is the commit of the
/// line and its file.
fn foldText(arena: std.mem.Allocator, fold: *DiffFolder, text: []const u8, place: enum { before, in_span }) !void {
    var it = std.mem.tokenizeAny(u8, text, ";");
    while (it.next()) |change| {
        var words = std.mem.tokenizeScalar(u8, change, ' ');
        const op = words.next().?;
        const names = words.next().?;
        const size = words.next() orelse "0";
        const of = if (words.next()) |tid| try std.fmt.allocPrint(arena, ",\"commit\":{s},\"ino\":{s},\"gen\":1", .{ tid[1..], words.next().? }) else "";
        const arrow = std.mem.indexOfScalar(u8, names, '>');
        const old = if (arrow) |a| try std.fmt.allocPrint(arena, ",\"old_path\":\"{s}\"", .{names[0..a]}) else "";
        const path = if (arrow) |a| names[a + 1 ..] else names;
        const line = try std.fmt.allocPrint(arena,
            \\{{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{{"outside":"disk_tap"}},"is":"fact","kind":"file_change","op":"{s}","path":"{s}"{s},"size":{s}{s}}}
        , .{ op, path, old, size, of });
        const lines = try receipts.parseLines(arena, line);
        switch (place) {
            .before => try fold.before(&lines[0]),
            .in_span => try fold.inSpan(&lines[0]),
        }
    }
}

/// The rows of a diff as text: `+path after`, `-path before` or `~path before after`.
fn rowsText(arena: std.mem.Allocator, rows: []const DiffFold) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try Engine.shownRows(arena, rows, null)) |*row| {
        try out.append(arena, switch (row.kind) {
            .added => '+',
            .removed => '-',
            .changed => '~',
        });
        try out.print(arena, "{s} {?d} {?d};", .{ row.path, row.size_before, row.size_after });
    }
    return out.items;
}

test "a diff's rows say a file was there before when a change of it says so, though no line gave its size" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const along = [_]struct { base: []const u8 = "", span: []const u8, want: []const u8 }{
        .{ .span = "create /a 3", .want = "+/a null 3;" },
        .{ .span = "change /a 3", .want = "~/a null 3;" },
        .{ .span = "unlink /a", .want = "-/a null null;" },
        .{ .span = "create /a 3;unlink /a", .want = "" },
        .{ .span = "create /a 3;unlink /a;create /a 4", .want = "+/a null 4;" },
        .{ .base = "create /a 3", .span = "unlink /a;create /a 4", .want = "~/a 3 4;" },
        // A file of the image, which no line named before: taken away and made again, it was
        // there on both sides.
        .{ .span = "unlink /a;create /a 4", .want = "~/a null 4;" },
        // A file saved by a rename over it, then taken away: it was there before.
        .{ .base = "create /a 3", .span = "create /t 4;rename /t>/a 4;unlink /a", .want = "-/a 3 null;" },
        .{ .base = "create /a 3", .span = "create /t 4;rename /t>/a 4", .want = "~/a 3 4;" },
        .{ .base = "create /a 3", .span = "rename /a>/b 3", .want = "-/a 3 null;+/b null 3;" },
    };
    for (along) |c| {
        var fold: DiffFolder = .init(arena, arena);
        try foldText(arena, &fold, c.base, .before);
        try foldText(arena, &fold, c.span, .in_span);
        const got = try rowsText(arena, try fold.rows());
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("before: {s}, in the span: {s}\n", .{ c.base, c.span });
            return err;
        };
    }

    // Two branches that left a checkpoint, compared where each ends.
    const across = [_]struct { base: []const u8 = "", from: []const u8 = "", to: []const u8 = "", want: []const u8 }{
        .{ .to = "create /a 3", .want = "+/a null 3;" },
        .{ .from = "create /a 3", .want = "-/a 3 null;" },
        .{ .base = "create /a 2", .to = "change /a 3", .want = "~/a 2 3;" },
        .{ .base = "create /a 2", .to = "unlink /a", .want = "-/a 2 null;" },
        .{ .base = "create /a 2", .from = "unlink /a", .want = "+/a null 2;" },
        // Files of the image, which no line named before the branches left.
        .{ .to = "change /a 3", .want = "~/a null 3;" },
        .{ .from = "change /a 3", .want = "~/a 3 null;" },
        .{ .to = "unlink /a", .want = "-/a null null;" },
        .{ .from = "unlink /a", .want = "+/a null null;" },
        .{ .from = "unlink /a", .to = "unlink /a", .want = "" },
        .{ .from = "unlink /a;create /a 5", .want = "~/a 5 null;" },
        .{ .from = "create /a 5", .to = "create /a 6;unlink /a", .want = "-/a 5 null;" },
    };
    for (across) |c| {
        var base: DiffFolder = .init(arena, arena);
        try foldText(arena, &base, c.base, .before);
        var from = try base.branch();
        try foldText(arena, &from, c.from, .in_span);
        try foldText(arena, &base, c.to, .in_span);
        const got = try rowsText(arena, try from.rowsAcross(&base));
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("before: {s}, from: {s}, to: {s}\n", .{ c.base, c.from, c.to });
            return err;
        };
    }
}

test "a diff has a folder's files where the folder is, and a file renamed as made, whatever order a commit says them in" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { base: []const u8 = "", span: []const u8, want: []const u8 }{
        // `mv a b`: the inode's change is said first, by the name the commit leaves.
        .{ .base = "create /a 3 @1 12", .span = "change /b 3 @2 12;rename /a>/b 3 @2 12", .want = "-/a 3 null;+/b null 3;" },
        // `ln a b`.
        .{ .base = "create /a 3 @1 12", .span = "change /b 3 @2 12;link /b 3 @2 12", .want = "+/b null 3;" },
        // `mv a b` over a file.
        .{ .base = "create /a 3 @1 12;create /b 5 @1 13", .span = "change /b 0 @2 13;change /b 3 @2 12;unlink /b 0 @2 13;rename /a>/b 3 @2 12", .want = "-/a 3 null;~/b 5 3;" },
        // `mv a b`, then `rm b`.
        .{ .base = "create /a 3 @1 12", .span = "change /b 3 @2 12;rename /a>/b 3 @2 12;change /b 0 @3 12;unlink /b 0 @3 12", .want = "-/a 3 null;" },
        // `mv current old; mv next current`, as it is said now and as older helpers said it.
        .{
            .base = "create /current 3 @1 12;create /next 4 @1 13",
            .span = "change /old 3 @2 12;change /current 4 @2 13;unlink /current 0 @2 12;rename /next>/current 4 @2 13;link /old 3 @2 12",
            .want = "~/current 3 4;-/next 4 null;+/old null 3;",
        },
        .{
            .base = "create /current 3 @1 12;create /next 4 @1 13",
            .span = "change /old 3 @2 12;change /current 4 @2 13;rename /next>/current 4 @2 13;rename /current>/old 3 @2 12",
            .want = "~/current 3 4;-/next 4 null;+/old null 3;",
        },
        // `tar xzf app.tgz`, then `mv app-1 app`.
        .{
            .span = "create /app-1 4096 @1 12;create /app-1/a.js 3 @1 13;create /app-1/lib 4096 @1 14;create /app-1/lib/b.js 5 @1 15;change /app 4096 @2 12;rename /app-1>/app 4096 @2 12",
            .want = "+/app null 4096;+/app/a.js null 3;+/app/lib null 4096;+/app/lib/b.js null 5;",
        },
        // An edit in `src`, then `mv src ui`; and both in one commit.
        .{
            .base = "create /src 4096 @1 12;create /src/a.js 3 @1 13;create /src/b.js 4 @1 14",
            .span = "change /src/a.js 5 @2 13;change /ui 4096 @3 12;rename /src>/ui 4096 @3 12",
            .want = "-/src 4096 null;-/src/a.js 3 null;-/src/b.js 4 null;+/ui null 4096;+/ui/a.js null 5;+/ui/b.js null 4;",
        },
        .{
            .base = "create /src 4096 @1 12;create /src/a.js 3 @1 13",
            .span = "change /ui/a.js 5 @3 13;change /ui 4096 @3 12;rename /src>/ui 4096 @3 12",
            .want = "-/src 4096 null;-/src/a.js 3 null;+/ui null 4096;+/ui/a.js null 5;",
        },
        // A folder moved into another, which is said as a name that goes and one that comes, and a file of
        // the image in it that changes after.
        .{ .span = "change /w/src 4096 @3 12;unlink /src 0 @3 12;link /w/src 4096 @3 12;change /w/src/a.js 5 @4 13", .want = "-/src null null;-/src/a.js null null;+/w/src null 4096;+/w/src/a.js null 5;" },
        // `rm -rf dist; mv build dist`: what went with the old folder is named before the commit.
        .{
            .base = "create /dist 4096 @1 12;create /dist/a.js 3 @1 13;create /build 4096 @1 14;create /build/a.js 7 @1 15",
            .span = "change /dist/a.js 0 @2 13;change /dist 0 @2 12;unlink /dist/a.js 0 @2 13;change /dist 4096 @2 14;unlink /dist 0 @2 12;rename /build>/dist 4096 @2 14",
            .want = "-/build 4096 null;-/build/a.js 7 null;~/dist 4096 4096;~/dist/a.js 3 7;",
        },
        // Moved away and back.
        .{
            .base = "create /src 4096 @1 12;create /src/a.js 3 @1 13",
            .span = "rename /src>/ui 4096 @2 12;rename /ui>/src 4096 @3 12",
            .want = "~/src 4096 4096;",
        },
        // Before the span too: the size a file had is found at its new path.
        .{ .base = "create /src 4096 @1 12;create /src/a.js 3 @1 13;rename /src>/ui 4096 @2 12", .span = "change /ui/a.js 5 @3 13", .want = "~/ui/a.js 3 5;" },
    }) |c| {
        var fold: DiffFolder = .init(arena, arena);
        try foldText(arena, &fold, c.base, .before);
        try foldText(arena, &fold, c.span, .in_span);
        const got = try rowsText(arena, try fold.rows());
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("before: {s}, in the span: {s}\n", .{ c.base, c.span });
            return err;
        };
    }
}

test "a file whose name is not text is in the diff by its bytes, one of no name as a change with none, and a name longer than a row holds is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"disk_tap\"},\"is\":\"fact\",\"kind\":\"file_change\",";
    const cases = [_]struct { base: []const u8 = "", span: []const u8, want: []const u8 }{
        // `/w/\xff\p`, as a writer of JSON puts bytes that are not UTF-8.
        .{ .span = "\"op\":\"create\",\"path\":[47,119,47,255,92,112],\"size\":4", .want = "+/w/\\xff\\\\p null 4;" },
        .{ .base = "\"op\":\"create\",\"path\":[47,254],\"size\":1", .span = "\"op\":\"unlink\",\"path\":[47,254],\"size\":0", .want = "-/\\xfe 1 null;" },
        .{ .base = "\"op\":\"create\",\"path\":[47,254],\"size\":1", .span = "\"op\":\"rename\",\"path\":\"/b\",\"old_path\":[47,254],\"size\":1", .want = "-/\\xfe 1 null;+/b null 1;" },
        // A control character of such a name, and an invisible one, U+202E.
        .{ .span = "\"op\":\"create\",\"path\":[47,10,226,128,174,255],\"size\":4", .want = "+/\n\u{202e}\\xff null 4;" },
        // Not the bytes of a name: none, a number past a byte, a mix, nothing.
        .{ .span = "\"op\":\"create\",\"path\":[47,256],\"ino\":12,\"size\":4", .want = "~<inode 12> null null;" },
        .{ .span = "\"op\":\"unlink\",\"path\":[47,\"a\"]", .want = "~<no name> null null;" },
        .{ .span = "\"op\":\"create\",\"path\":7", .want = "~<no name> null null;" },
        .{ .span = "\"op\":\"create\",\"path\":[]", .want = "~<no name> null null;" },
        .{ .span = "\"op\":\"write\"", .want = "~<no name> null null;" },
        .{ .span = "\"path\":\"/a\",\"size\":3", .want = "~/a null 3;" },
        // A block no file owns is no change of a file.
        .{ .span = "\"op\":\"unowned\",\"size\":0", .want = "" },
    };
    for (cases) |c| {
        var fold: DiffFolder = .init(arena, std.testing.allocator);
        defer fold.deinit();
        if (c.base.len > 0) {
            const lines = try receipts.parseLines(arena, try std.mem.concat(arena, u8, &.{ head, c.base, "}" }));
            try fold.before(&lines[0]);
        }
        const lines = try receipts.parseLines(arena, try std.mem.concat(arena, u8, &.{ head, c.span, "}" }));
        try fold.inSpan(&lines[0]);
        const got = try rowsText(arena, try fold.rows());
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("before: {s}, in the span: {s}\n", .{ c.base, c.span });
            return err;
        };
    }

    // Through the engine: a path longer than a row's text, and a value in the bytes of a name.
    var sim: io.sim_sys.SimSys = .init(std.testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(e);
    var h = try openForReads(e, std.testing.allocator, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        std.testing.allocator.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    var long_list: std.ArrayList(u8) = .empty;
    try long_list.append(arena, '/');
    for (0..800) |_| try long_list.appendSlice(arena, "d\u{e9}");
    const long = long_list.items;
    const scope = try e.rt.recording.scopeFor(1);
    const tap: recorder.Source = .{ .outside_fact = .disk_tap };
    try scope.append(1_800_000_000_000_000_000, "file_change", tap, RawFields{ .text = try std.fmt.allocPrint(arena, "op=\"create\";path=\"{s}\";size=1", .{long}) });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const first: api.ReadCall = .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } };
    try expectReply(try e.answerFor(&first, api.version));
    const rows = e.reply.read.checkpoints_diff.rows.constSlice();
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const shown = rows[0].path.slice();
    try std.testing.expect(std.mem.endsWith(u8, shown, "\u{2026}"));
    try std.testing.expect(std.mem.startsWith(u8, long, shown[0 .. shown.len - "\u{2026}".len]));
    try std.testing.expect(shown.len > api.Path.capacity - 4 and std.unicode.utf8ValidateSlice(shown));

    // `/s3cret-value\xff`.
    try e.rt.vault.putSearched(@fromBackingInt(91), "s3cret-value");
    try scope.append(1_800_000_000_000_000_000, "file_change", tap, RawFields{ .text = "op=\"create\";path=[47,115,51,99,114,101,116,45,118,97,108,117,101,255];size=1" });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(2), .to = @fromBackingInt(3), .after = null } } }, api.version));
    const placeholder = api.placeholder(@fromBackingInt(91));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "/{s}\\xff", .{placeholder.slice()}), e.reply.read.checkpoints_diff.rows.items[0].path.slice());
}

test "a secret's value in a name held as its bytes is taken out of every answer, and one in a text refuses it" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    e.opts.out_queue_max = 4 << 20;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const scope = try e.rt.recording.scopeFor(1);
    const at = 1_800_000_000_000_000_000;
    // The value and a byte that is no character, then many of them in lines whose name is far
    // longer as text than as a list: past what one page of the record holds.
    const numbers = "115,51,99,114,101,116,45,118,97,108,117,101";
    try scope.append(at, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = "op=\"create\";path=[47," ++ numbers ++ ",255];size=1" });
    try scope.append(at, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = "host=[" ++ numbers ++ ",255];bytes_out=7;bytes_in=8" });
    var odd: std.ArrayList(u8) = .empty;
    for (0..400) |_| try odd.appendSlice(arena, "254,1,");
    for (0..90) |i| try scope.append(at, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = try std.fmt.allocPrint(arena, "op=\"create\";path=[47,{s}{d},{s}];size=1", .{ odd.items, i + 1, numbers }) });
    const last_clean = scope.next_seq - 1;
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try scope.append(at, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = "op=\"create\";path=\"/s3cret-value\";size=1" });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    // The value of a secret that the search of the record did not find when it was added.
    try e.rt.vault.putSearched(@fromBackingInt(91), "s3cret-value");
    const held = api.placeholder(@fromBackingInt(91));
    const placeholder = held.slice();

    const Check = struct {
        fn clean(text: []const u8, want: []const u8) !void {
            try std.testing.expect(std.mem.indexOf(u8, text, "s3cret-value") == null);
            try std.testing.expect(std.mem.indexOf(u8, text, numbers) == null);
            std.testing.expect(std.mem.indexOf(u8, text, want) != null) catch |err| {
                std.debug.print("no {s} in {s}\n", .{ want, text[0..@min(text.len, 3000)] });
                return err;
            };
        }
    };
    // The record, page by page, up to the second checkpoint: every line once.
    var after: ?u64 = null;
    var next: u64 = 1;
    var pages: usize = 0;
    while (next <= last_clean) : (pages += 1) {
        try expectReply(try e.answerFor(&.{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = @intCast(last_clean + 1 - next), .after_seq = after } } }, api.version));
        const page = &e.reply.read.record_query;
        const text = page.lines.slice();
        try std.testing.expect(std.mem.endsWith(u8, text, "\n"));
        for (try receipts.parseLines(arena, text)) |*l| {
            try std.testing.expectEqual(next, l.seq);
            next += 1;
        }
        if (after == null) try Check.clean(text, try std.fmt.allocPrint(arena, "\"path\":\"/{s}\\\\xff\",\"path_escaped\":true,\"size\":1}}", .{placeholder}));
        try Check.clean(text, placeholder);
        after = page.next_seq orelse break;
        try std.testing.expectEqual(next - 1, after.?);
    }
    try std.testing.expectEqual(last_clean + 1, next);
    try std.testing.expect(pages > 2);

    // The receipt of the two checkpoints, its facts and every form of its export.
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
    try expectReply(try e.answerFor(&.{ .receipts = .{ .get = by_id } }, api.version));
    try Check.clean(e.reply.read.receipts_get.facts.items[0].text.slice(), placeholder);
    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| for ([_]bool{ false, true }) |whole| {
        const bytes = try answerBytes(e, &.{ .receipts = .{ .@"export" = .{ .target = by_id, .format = format, .include_record = whole, .include_diffs = whole, .dest_path = null } } });
        defer gpa.free(bytes);
        try Check.clean(bytes, switch (format) {
            .markdown => try std.fmt.allocPrint(arena, "| `{s}\\xff` (escaped) | 7 | 8 |", .{placeholder}),
            .jsonl, .bundle => try std.fmt.allocPrint(arena, "{{\"host\":\"{s}\\\\xff\",\"host_escaped\":true,\"bytes_out\":7,\"bytes_in\":8}}", .{placeholder}),
        });
    };
    try expectReply(try e.answerFor(&.{ .network = .{ .list_hosts = .{ .computer = main } } }, api.version));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\\xff (escaped)", .{placeholder}), e.reply.read.network_list_hosts.seen.items[0].slice());
    try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } }, api.version));
    for (e.reply.read.checkpoints_diff.rows.constSlice()) |*row| try std.testing.expect(std.mem.indexOf(u8, row.path.slice(), "s3cret-value") == null);

    // The line that holds it as text.
    const third: api.ReceiptGet = .{ .by_id = @fromBackingInt(3) };
    for (&[_]api.ReadCall{
        .{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = last_clean } } },
        .{ .receipts = .{ .get = third } },
        .{ .receipts = .{ .@"export" = .{ .target = third, .format = .markdown, .include_record = false, .include_diffs = false, .dest_path = null } } },
        .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(2), .to = @fromBackingInt(3), .after = null } } },
    }) |*call| {
        try expectReply(try e.answerFor(call, api.version));
        try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    }
}

test "no answer says whether a cut name ends in a part of a secret's value: names with each next letter of it read the same but for the letter" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    e.opts.out_queue_max = 4 << 20;
    var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
    e.records = &records;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    const value = "ghp_x7Kq92LmZa4RtQ0v";
    try e.rt.vault.putSearched(@fromBackingInt(91), value);
    const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const tap: recorder.counts.Origin = .{ .outside_fact = .disk_tap };
    const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
    const scope = try e.rt.recording.scopeFor(1);
    {
        const cs = Engine.recordCounts(e, 1).?;
        try cs.hello(tap, 9, 1, null, 0);
        try cs.hello(boundary, 9, 1, null, 0);
    }
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    var n: u64 = 0;
    // What is known of it, a letter more each time: as far as all but its last. In each way a
    // name is written, and as its base64 begins.
    var base_buf: [64]u8 = undefined;
    const base = std.base64.standard.Encoder.encode(&base_buf, value);
    for ([_]struct { known: []const u8, how: enum { text, escaped, list } }{
        .{ .known = value[0..4], .how = .text },
        .{ .known = value[0..11], .how = .escaped },
        .{ .known = value[0..18], .how = .list },
        .{ .known = base[0..9], .how = .text },
    }, 1..) |turn, taken| {
        const before = scope.next_seq - 1;
        for (letters) |letter| {
            n += 1;
            const start: []const u8 = switch (turn.how) {
                .text => "/t/",
                .escaped, .list => "/t\xff/",
            };
            const path = try namedField(arena, "path", try std.mem.concat(arena, u8, &.{ start, turn.known, &.{letter} }), turn.how == .list);
            const host = try namedField(arena, "host", try std.mem.concat(arena, u8, &.{ start, turn.known, &.{letter} }), turn.how == .list);
            const cs = Engine.recordCounts(e, 1).?;
            try cs.line(tap, 1, n, "file_change", try std.fmt.allocPrint(arena, "{{\"op\":\"create\",{s},\"path_cut\":true,\"path_bytes\":9000,\"size\":1}}", .{path}), 0);
            try cs.line(boundary, 2, n, "host_reached", try std.fmt.allocPrint(arena, "{{{s},\"host_cut\":true,\"host_bytes\":9000,\"bytes_out\":1,\"bytes_in\":1}}", .{host}), 0);
        }
        e.records.flushCounts(1, 0);
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });

        // Every answer, read as whoever tries the letters reads it: with each letter tried written
        // `?` at the end of its name, all names are one.
        var texts: std.ArrayList(u8) = .empty;
        var after: ?u64 = before;
        while (true) {
            try expectReply(try e.answerFor(&.{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = after } } }, api.version));
            try texts.appendSlice(arena, e.reply.read.record_query.lines.slice());
            after = e.reply.read.record_query.next_seq orelse break;
        }
        const receipt: api.ReceiptGet = .{ .by_id = @fromBackingInt(taken + 1) };
        for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
            const bytes = try answerBytes(e, &.{ .receipts = .{ .@"export" = .{ .target = receipt, .format = format, .include_record = true, .include_diffs = true, .dest_path = null } } });
            defer gpa.free(bytes);
            try texts.appendSlice(arena, bytes);
        }
        var row: ?u32 = null;
        while (true) {
            try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(taken), .to = @fromBackingInt(taken + 1), .after = row } } }, api.version));
            for (e.reply.read.checkpoints_diff.rows.constSlice()) |*one| try texts.print(arena, "{s}\n", .{one.path.slice()});
            row = e.reply.read.checkpoints_diff.next orelse break;
        }
        try std.testing.expect(std.mem.indexOf(u8, texts.items, "ravine-secret-") == null);
        const times = std.mem.count(u8, texts.items, try std.fmt.allocPrint(arena, "{s}{c}", .{ turn.known, letters[0] }));
        try std.testing.expect(times >= 8 or turn.how == .list);
        for (letters) |letter| {
            try std.testing.expectEqual(times, std.mem.count(u8, texts.items, try std.fmt.allocPrint(arena, "{s}{c}", .{ turn.known, letter })));
        }
    }
}

test "a file made by an older helper and removed by a newer one is gone from a diff, though its name holds a secret's value" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
    e.records = &records;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const scope = try e.rt.recording.scopeFor(1);
    // `/hunter2-x\xff`, stored as its bytes by an engine that left them.
    try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = "op=\"create\";path=[47,104,117,110,116,101,114,50,45,120,255];size=4" });
    try e.rt.vault.putSearched(@fromBackingInt(91), "hunter2-x");
    const cs = Engine.recordCounts(e, 1).?;
    const tap: recorder.counts.Origin = .{ .outside_fact = .disk_tap };
    try cs.hello(tap, 9, 1, null, 0);
    try cs.line(tap, 1, 1, "file_change", "{\"op\":\"unlink\",\"path\":\"/hunter2-x\\\\xff\",\"path_escaped\":true,\"size\":0}", 0);
    e.records.flushCounts(1, 0);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } }, api.version));
    try std.testing.expectEqual(@as(usize, 0), e.reply.read.checkpoints_diff.rows.len);
}

test "an export stays JSON where a value is taken out of a text longer than what is searched at once" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.out_queue_max = 16 << 20;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    const scope = try e.rt.recording.scopeFor(1);
    // Backslashes, two letters each as JSON writes them, then a text that spells the value only as
    // Markdown writes it, `\u003c5tok-secret`: with every number of letters after it, so that what is
    // held is written out up to each place in the pairs.
    const pairs: [26_000]u8 = @splat('\\');
    for (0..24) |i| {
        const fields = try std.fmt.allocPrint(arena, "op=\"create\";path=\"/{s}/{s}<5tok-secret{s}\";size=1", .{ "abc"[0 .. i % 4], &pairs, "xyz"[0 .. i / 4 % 4] });
        try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = fields });
    }
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try e.rt.vault.putSearched(@fromBackingInt(91), "c5tok-secret");
    const bytes = try answerBytes(e, &.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(2) }, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } });
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "c5tok-secret") == null);
    var blocks: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var in_block = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "```")) {
            in_block = !in_block;
            continue;
        }
        if (!in_block) continue;
        blocks += 1;
        _ = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| {
            std.debug.print("line {d} of the blocks is no JSON\n", .{blocks});
            return err;
        };
    }
    try std.testing.expect(blocks > 24);
    try std.testing.expect(std.mem.count(u8, bytes, "ravine-secret-") >= 3 * 24);
}

test "a list of hosts and a diff are answered whatever secret there is, one of a single letter too" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "e", "(", "2", "\\", "x", "f", "s", "-", "0", "\u{2026}", "escaped", " " }) |value| {
        errdefer std.debug.print("value {s}\n", .{value});
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var h = try openForReads(e, gpa, &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        e.opts.driver.supports_diff = true;
        try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        const main: api.ComputerId = @fromBackingInt(1);
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        const scope = try e.rt.recording.scopeFor(1);
        // Names held as their bytes, two of them reading alike once each is escaped.
        for ([_][]const u8{ "104,255,255", "104,255,254", "104,255", "254" }) |list| {
            var buf: [96]u8 = undefined;
            try scope.append(1_800_000_000_000_000_000, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = try std.fmt.bufPrint(&buf, "host=[{s}]", .{list}) });
        }
        for ([_][]const u8{ "[47,104,255]", "[47,104,92,120,102,102]", "[47,255,104]", "[47,255,103]" }) |list| {
            var buf: [96]u8 = undefined;
            try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, RawFields{ .text = try std.fmt.bufPrint(&buf, "op=\"create\";path={s};size=1", .{list}) });
        }
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        try e.rt.vault.putSearched(@fromBackingInt(91), value);
        try expectReply(try e.answerFor(&.{ .network = .{ .list_hosts = .{ .computer = main } } }, api.version));
        const seen = e.reply.read.network_list_hosts.seen.constSlice();
        try std.testing.expect(seen.len > 0);
        // A placeholder that holds the value is searched again: a name of many stays of a size to answer.
        const many = try gpa.alloc(u8, 300 * value.len);
        defer gpa.free(many);
        for (many, 0..) |*b, at| b.* = value[at % value.len];
        const guarded = e.guard().?;
        const left = (try guarded.clean(many, .{})).?;
        defer gpa.free(left);
        try std.testing.expect(!guarded.finds(left) and left.len < 512 << 10);
        try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } }, api.version));
        switch (e.reply.read) {
            .checkpoints_diff => |*page| try std.testing.expectEqual(@as(usize, 4), page.rows.len),
            // The word is one of the lines' own, as their check has always had it.
            .refused => |code| try std.testing.expectEqual(api.ErrorCode.not_allowed, code),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "a name cut to fit is cut between its escapes, never in one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each of its bytes takes two or four letters: whatever the room, what is shown reads back.
    for ([_][]const u8{ "\xff", "\\\xff", "\\\\\xff", "a\xfe\\\u{e9}" }) |part| for (40..60) |max| {
        const key = try std.mem.concat(arena, u8, &@as([64][]const u8, @splat(part)));
        var names: Engine.Names = .{ .arena = arena, .guard = null, .max = max };
        const text = try names.give(&try recorder.named.shown(arena, key), true);
        const end = "\u{2026} (escaped)";
        try std.testing.expect(text.len <= max and text.len + 4 > max);
        try std.testing.expect(std.mem.endsWith(u8, text, end));
        try std.testing.expect(recorder.named.isEscaped(text[0 .. text.len - end.len]));
    };
}

test "a host whose shown name is longer than the list holds is in the list, cut" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const scope = try e.rt.recording.scopeFor(1);
    // 60 bytes that are no characters, 61, two of 70 that begin alike, and a text of 300.
    for ([_]struct { usize, u8 }{ .{ 60, 255 }, .{ 61, 255 }, .{ 70, 255 }, .{ 70, 254 } }) |host| {
        var list: std.ArrayList(u8) = .empty;
        for (0..host[0] - 1) |_| try list.appendSlice(arena, "255,");
        try scope.append(1_800_000_000_000_000_000, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = try std.fmt.allocPrint(arena, "host=[{s}{d}]", .{ list.items, host[1] }) });
    }
    const long: [300]u8 = @splat('a');
    try scope.append(1_800_000_000_000_000_000, "host_reached", .{ .outside_fact = .boundary }, RawFields{ .text = try std.fmt.allocPrint(arena, "host=\"{s}\"", .{&long}) });
    try expectReply(try e.answerFor(&.{ .network = .{ .list_hosts = .{ .computer = @fromBackingInt(1) } } }, api.version));
    const seen = e.reply.read.network_list_hosts.seen.constSlice();
    try std.testing.expectEqual(@as(usize, 5), seen.len);
    try std.testing.expect(std.mem.endsWith(u8, seen[0].slice(), "\\xff (escaped)"));
    for (seen[1..4], [_][]const u8{ "\u{2026} (escaped)", "\u{2026} (escaped, 2)", "\u{2026} (escaped, 3)" }) |*host, end| {
        try std.testing.expect(std.mem.startsWith(u8, host.slice(), "\\xff\\xff") and std.mem.endsWith(u8, host.slice(), end));
    }
    try std.testing.expect(std.mem.endsWith(u8, seen[4].slice(), "a\u{2026}"));
}

test "an export of a record costs no more memory where a secret's value is a word of the engine's own than where it is nowhere" {
    const gpa = std.testing.allocator;
    var used: [2]struct { calls: usize, bytes: usize } = undefined;
    var sizes: [2]usize = undefined;
    for ([_][]const u8{ "nowhere-in-it", "computer" }, &used, &sizes) |last, *u, *size| {
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var h = try openForReadsWith(e, gpa, counting.allocator(), &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        const main: api.ComputerId = @fromBackingInt(1);
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        const scope = try e.rt.recording.scopeFor(1);
        for (0..200) |i| {
            var buf: [96]u8 = undefined;
            try scope.append(1_800_000_000_000_000_000, "tool_call", .{ .outside_fact = .boundary }, RawFields{ .text = try std.fmt.bufPrint(&buf, "tool=\"bash\";command=\"make -j{d}\";ok=true", .{i}) });
        }
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        for (0..49) |i| {
            var buf: [32]u8 = undefined;
            try e.rt.vault.putSearched(@fromBackingInt(100 + i), try std.fmt.bufPrint(&buf, "a-secret-of-{d}-letters", .{i}));
        }
        try e.rt.vault.putSearched(@fromBackingInt(200), last);
        sim.mkdirDurable("/out");
        const calls = counting.allocations;
        const bytes = counting.allocated_bytes;
        try expectReply(try e.answerFor(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(2) }, .format = .jsonl, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init("/out/r.jsonl") } } }, api.version));
        try std.testing.expect(e.reply.read == .receipts_export);
        u.* = .{ .calls = counting.allocations - calls, .bytes = counting.allocated_bytes - bytes };
        const text = sim.contents("/out/r.jsonl").?;
        size.* = text.len;
        try std.testing.expect(std.mem.count(u8, text, "\"computer\"") >= 2 * 200);
    }
    try std.testing.expectEqual(sizes[0], sizes[1]);
    try std.testing.expect(used[1].calls <= 3 * used[0].calls and used[1].bytes <= 3 * used[0].bytes);
}

/// The ways a program may spell a value it knows in the name of a file or a host, as bytes: some
/// hold it, some only spell it once they are written.
fn spelled(arena: std.mem.Allocator, r: std.Random, value: []const u8, secret: api.SecretId) ![]const u8 {
    const hex = "0123456789abcdef";
    var forms: secret_vault.Forms = undefined;
    forms.fill(value);
    defer forms.wipe();
    // The value, or its base64, or as JSON writes it.
    const form = try arena.dupe(u8, forms.slices()[r.uintLessThan(usize, 6)]);
    const bad = "\xc0\xfe\xff\x80\xe9"[r.uintLessThan(usize, 5)];
    return switch (r.uintLessThan(u8, 13)) {
        0 => form,
        1 => std.mem.concat(arena, u8, &.{ form, &.{bad} }),
        2 => std.mem.concat(arena, u8, &.{ form[0 .. form.len / 2], &.{bad}, form[form.len / 2 ..] }),
        // The letters an escape ends with begin it: `\xfe`, a line's end, `\u202e`, `\u003c`, `\u007c`.
        3 => blk: {
            const digit = std.mem.indexOfScalar(u8, hex, form[0]) orelse break :blk form[1..];
            break :blk std.mem.concat(arena, u8, &.{ value, &.{0xf0 | @as(u8, @intCast(digit))}, form[1..] });
        },
        4 => std.mem.concat(arena, u8, &.{ "\n", form[1..], &.{bad} }),
        5 => std.mem.concat(arena, u8, &.{ "\u{202e}", form[1..] }),
        6 => std.mem.concat(arena, u8, &.{ "<", form[1..] }),
        7 => std.mem.concat(arena, u8, &.{ "|", form[1..], &.{bad} }),
        // What is left once it is taken out goes on from the placeholder's end.
        8 => blk: {
            const placeholder = api.placeholder(secret);
            const end = placeholder.slice();
            var n: usize = @min(end.len, value.len - 1);
            while (n > 0 and !std.mem.endsWith(u8, end, value[0..n])) n -= 1;
            break :blk std.mem.concat(arena, u8, &.{ value, value[n..], value[n..], value[n..], &.{bad} });
        },
        9 => std.mem.concat(arena, u8, &.{ form, form, "\\", form }),
        10 => std.fmt.allocPrint(arena, "{x}", .{value}),
        11 => blk: {
            // As an escaped name writes it.
            var out: std.ArrayList(u8) = .empty;
            for (value) |b| if (b == '\\') try out.appendSlice(arena, "\\\\") else if (b >= 0x80) try out.print(arena, "\\x{x:0>2}", .{b}) else try out.append(arena, b);
            break :blk out.items;
        },
        else => blk: {
            const any = try arena.alloc(u8, r.intRangeAtMost(usize, 1, 40));
            for (any) |*b| b.* = if (r.boolean()) r.intRangeAtMost(u8, 1, 255) else form[r.uintLessThan(usize, form.len)];
            break :blk any;
        },
    };
}

/// The fields of a line that holds the name `bytes` as `field`: as the list of its bytes, or as
/// text, escaped when it is none, as an older helper and a newer one write it.
fn namedField(arena: std.mem.Allocator, field: []const u8, bytes: []const u8, as_list: bool) ![]const u8 {
    if (as_list) {
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "\"{s}\":[", .{field});
        for (bytes, 0..) |b, i| try out.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", b });
        try out.append(arena, ']');
        return out.items;
    }
    if (std.unicode.utf8ValidateSlice(bytes)) return std.fmt.allocPrint(arena, "\"{s}\":{f}", .{ field, std.json.fmt(bytes, .{}) });
    var text: std.ArrayList(u8) = .empty;
    var it: io.printable.Iterator = .{ .bytes = bytes };
    while (it.next()) |item| switch (item) {
        .byte => |b| try text.print(arena, "\\x{x:0>2}", .{b}),
        .char => |c| try text.appendSlice(arena, if (c.cp == '\\') "\\\\" else c.bytes),
    };
    return std.fmt.allocPrint(arena, "\"{s}\":{f},\"{s}_escaped\":true", .{ field, std.json.fmt(text.items, .{}), field });
}

test "no name a program chooses puts a secret's value in the record, a page, a diff, a receipt or an export, in any form it is searched in, and none refuses one" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5ea4c4);
    const r = prng.random();
    // Hex letters and others to begin with, a quote and a backslash, a byte that is no character,
    // the end of a placeholder, the words an export puts after a name; then random ones.
    const fixed = [_][]const u8{ "e5tok-secret", "c5tok-secret", "n5tok-secret", "xfe-tok-secret", "u202e-token", "a\"b\\c-token", "tok\xfe\\srv\xff", "\\\\srv-token", "5b-token-of-it", "\\xff (escaped", "\\xff` (escaped)", "hunter2-hunter2" };
    for (0..30) |round| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const value = if (round < fixed.len) fixed[round] else blk: {
            const v = try arena.alloc(u8, r.intRangeAtMost(usize, 8, 24));
            for (v) |*b| b.* = "0123456789abcdefnrtux\\\"'<|`-_ZQ\xfe\xff"[r.uintLessThan(usize, 34)];
            break :blk v;
        };
        errdefer std.debug.print("round {d}, value {f}\n", .{ round, std.ascii.hexEscape(value, .lower) });
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var h = try openForReads(e, gpa, &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        e.opts.driver.supports_diff = true;
        e.opts.out_queue_max = 4 << 20;
        var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
        e.records = &records;
        try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        const main: api.ComputerId = @fromBackingInt(1);
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        const secret: api.SecretId = @fromBackingInt(91);
        const scope = try e.rt.recording.scopeFor(1);
        const before = scope.next_seq - 1;
        // Lines written before the value is known, whose texts do not hold it; then others through
        // the recorder, which takes it out.
        const tap: recorder.counts.Origin = .{ .outside_fact = .disk_tap };
        const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
        const known_from = 12;
        var forms: secret_vault.Forms = undefined;
        forms.fill(value);
        defer forms.wipe();
        var counted: u64 = 0;
        for (0..30) |i| {
            const bytes = try spelled(arena, r, value, secret);
            const known = i >= known_from;
            if (i == known_from) {
                try e.rt.vault.putSearched(secret, value);
                const cs = Engine.recordCounts(e, 1).?;
                try cs.hello(tap, 9, 1, null, 0);
                try cs.hello(boundary, 9, 1, null, 0);
            }
            const path = try std.mem.concat(arena, u8, &.{ "/", bytes });
            const path_field = try namedField(arena, "path", path, !known or r.boolean());
            const host_field = try namedField(arena, "host", bytes, !known or r.boolean());
            if (known) {
                counted += 1;
                const cs = Engine.recordCounts(e, 1).?;
                try cs.line(tap, 1, counted, "file_change", try std.fmt.allocPrint(arena, "{{\"op\":\"create\",{s},\"size\":1}}", .{path_field}), 0);
                try cs.line(boundary, 2, counted, "host_reached", try std.fmt.allocPrint(arena, "{{{s},\"bytes_out\":7,\"bytes_in\":8}}", .{host_field}), 0);
                try std.testing.expectEqual(@as(u64, 0), cs.violations);
            } else {
                const Whole = struct {
                    text: []const u8,
                    pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                        try jw.objectField("op");
                        try jw.write("create");
                        try jw.writer.writeByte(',');
                        try jw.writer.writeAll(f.text);
                    }
                };
                try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, Whole{ .text = path_field });
                try scope.append(1_800_000_000_000_000_000, "host_reached", .{ .outside_fact = .boundary }, Whole{ .text = host_field });
            }
        }
        e.records.flushCounts(1, 0);
        try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });

        const Check = struct {
            fn clean(f: *const secret_vault.Forms, what: []const u8, text: []const u8) !void {
                if (!f.foundIn(text)) return;
                std.debug.print("{s} holds it: {s}\n", .{ what, text[0..@min(text.len, 6000)] });
                return error.TestUnexpectedResult;
            }

            fn cleanJson(f: *const secret_vault.Forms, a: std.mem.Allocator, what: []const u8, text: []const u8) !void {
                try clean(f, what, text);
                var lines = std.mem.tokenizeScalar(u8, text, '\n');
                while (lines.next()) |line| try cleanValue(f, what, try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}));
            }

            fn cleanValue(f: *const secret_vault.Forms, what: []const u8, v: std.json.Value) !void {
                switch (v) {
                    .string => |s| if (recorder.search.textHolds(s, f, secret_vault.Forms.foundIn)) return clean(f, what, s),
                    .array => |a| {
                        for (a.items) |item| try cleanValue(f, what, item);
                    },
                    .object => |o| for (o.values()) |item| try cleanValue(f, what, item),
                    .null, .bool, .integer, .float, .number_string => {},
                }
            }
        };
        // The record: what the recorder wrote with the value known, then every page.
        var stored: std.ArrayList(u8) = .empty;
        _ = try scope.query(arena, .{ .after_seq = before + 2 * known_from }, &stored);
        try Check.cleanJson(&forms, arena, "the record", stored.items);
        var after: ?u64 = before;
        while (true) {
            try expectReply(try e.answerFor(&.{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = after } } }, api.version));
            try Check.cleanJson(&forms, arena, "a page", e.reply.read.record_query.lines.slice());
            after = e.reply.read.record_query.next_seq orelse break;
        }
        const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
        try expectReply(try e.answerFor(&.{ .receipts = .{ .get = by_id } }, api.version));
        for (e.reply.read.receipts_get.facts.constSlice()) |*fact| try Check.clean(&forms, "a fact", fact.text.slice());
        for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
            const bytes = try answerBytes(e, &.{ .receipts = .{ .@"export" = .{ .target = by_id, .format = format, .include_record = true, .include_diffs = true, .dest_path = null } } });
            defer gpa.free(bytes);
            switch (format) {
                .markdown => try Check.clean(&forms, "Markdown", bytes),
                .jsonl, .bundle => try Check.cleanJson(&forms, arena, "JSON", bytes),
            }
        }
        sim.mkdirDurable("/out");
        try expectReply(try e.answerFor(&.{ .receipts = .{ .@"export" = .{ .target = by_id, .format = .bundle, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init("/out/b") } } }, api.version));
        try Check.clean(&forms, "a bundle's Markdown", sim.contents("/out/b/receipt.md").?);
        try Check.cleanJson(&forms, arena, "a bundle's record", sim.contents("/out/b/record.jsonl").?);
        try Check.cleanJson(&forms, arena, "a bundle's diffs", sim.contents("/out/b/diffs.json").?);
        var row: ?u32 = null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        while (true) {
            try expectReply(try e.answerFor(&.{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = row } } }, api.version));
            for (e.reply.read.checkpoints_diff.rows.constSlice()) |*one| {
                try Check.clean(&forms, "a row", one.path.slice());
                try std.testing.expect(!(try seen.getOrPut(arena, try arena.dupe(u8, one.path.slice()))).found_existing);
            }
            row = e.reply.read.checkpoints_diff.next orelse break;
        }
        try expectReply(try e.answerFor(&.{ .network = .{ .list_hosts = .{ .computer = main } } }, api.version));
        for (e.reply.read.network_list_hosts.seen.constSlice()) |*host| try Check.clean(&forms, "a host", host.slice());
        try expectReply(try e.answerFor(&.{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } }, api.version));
    }
}

test "two names are one file of a diff only when their bytes are: an escaped name is never the text that spells it, and a cut one is known by its digest" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"disk_tap\"},\"is\":\"fact\",\"kind\":\"file_change\",";
    // The file named by the four characters `\xff`, the one named by the byte, as an older helper
    // writes it and as one that escapes it does.
    const text = "\"path\":\"/w/\\\\xff\"";
    const list = "\"path\":[47,119,47,255]";
    const escaped = "\"path\":\"/w/\\\\xff\",\"path_escaped\":true";
    const create = "\"op\":\"create\",";
    const unlink = "\"op\":\"unlink\",";
    const cut = "\"path\":\"/long\",\"path_cut\":true,\"path_bytes\":9000";
    const Case = struct { before: []const []const u8 = &.{}, span: []const []const u8, want: []const u8 };
    var cases: std.ArrayList(Case) = .empty;
    for ([_][]const u8{ list, escaped }) |bytes| {
        const made = try std.mem.concat(arena, u8, &.{ create, bytes, ",\"size\":4" });
        const gone = try std.mem.concat(arena, u8, &.{ unlink, bytes, ",\"size\":0" });
        const text_made = create ++ text ++ ",\"size\":3";
        try cases.appendSlice(arena, &.{
            // The four histories of a file and of one that looks like it.
            .{ .span = try arena.dupe([]const u8, &.{ text_made, made, gone }), .want = "+/w/\\xff null 3;" },
            .{ .before = try arena.dupe([]const u8, &.{text_made}), .span = try arena.dupe([]const u8, &.{ made, gone }), .want = "" },
            .{ .before = try arena.dupe([]const u8, &.{text_made}), .span = try arena.dupe([]const u8, &.{made}), .want = "+/w/\\xff null 4;" },
            .{ .span = try arena.dupe([]const u8, &.{ made, text_made }), .want = "+/w/\\xff null 3;+/w/\\xff (escaped) null 4;" },
            // And the other way: the text made and taken away hides nothing.
            .{ .span = try arena.dupe([]const u8, &.{ made, text_made, unlink ++ text ++ ",\"size\":0" }), .want = "+/w/\\xff null 4;" },
        });
    }
    try cases.appendSlice(arena, &.{
        // An older helper's name and a newer one's are one name.
        .{ .before = &.{create ++ list ++ ",\"size\":4"}, .span = &.{"\"op\":\"write\"," ++ escaped ++ ",\"size\":5"}, .want = "~/w/\\xff 4 5;" },
        .{ .before = &.{create ++ escaped ++ ",\"size\":4"}, .span = &.{"\"op\":\"rename\",\"path\":\"/b\",\"old_path\":[47,119,47,255],\"size\":4"}, .want = "+/b null 4;-/w/\\xff 4 null;" },
        // A backslash is written twice in an escaped name.
        .{ .before = &.{create ++ "\"path\":[47,92,255],\"size\":4"}, .span = &.{unlink ++ "\"path\":\"/\\\\\\\\\\\\xff\",\"path_escaped\":true,\"size\":0"}, .want = "-/\\\\\\xff 4 null;" },
        // Said to be escaped, and not as a name is: a name of its own.
        .{ .span = &.{ create ++ "\"path\":\"/w/\\\\q\",\"path_escaped\":true,\"size\":4", create ++ "\"path\":\"/w/\\\\q\",\"size\":3" }, .want = "+/w/\\q null 3;+/w/\\q (escaped) null 4;" },
        // A name that is the text another is given with its note.
        .{ .span = &.{ create ++ list ++ ",\"size\":4", create ++ text ++ ",\"size\":3", create ++ "\"path\":\"/w/\\\\xff (escaped)\",\"size\":5" }, .want = "+/w/\\xff null 3;+/w/\\xff (escaped, 2) null 4;+/w/\\xff (escaped) null 5;" },
        .{ .span = &.{ create ++ cut ++ ",\"path_digest\":\"00112233aabbccdd\",\"size\":4", create ++ cut ++ ",\"path_digest\":\"ffeeddcc00112233\",\"size\":5", create ++ "\"path\":\"/long\u{2026} (00112233aabbccdd)\",\"size\":6" }, .want = "+/long\u{2026} (00112233aabbccdd, 2) null 4;+/long\u{2026} (ffeeddcc00112233) null 5;+/long\u{2026} (00112233aabbccdd) null 6;" },
        // Cut names that say they are escaped and are not written so, as one a value was taken from
        // in the middle of an escape: their lengths and digests tell them apart all the same.
        .{ .span = &.{ create ++ "\"path\":\"/caf\\\\PLACE\",\"path_escaped\":true,\"path_cut\":true,\"path_bytes\":5000,\"path_digest\":\"00112233aabbccdd\",\"size\":4", create ++ "\"path\":\"/caf\\\\PLACE\",\"path_escaped\":true,\"path_cut\":true,\"path_bytes\":5000,\"path_digest\":\"ffeeddcc00112233\",\"size\":5", create ++ "\"path\":\"/caf\\\\PLACE\",\"path_escaped\":true,\"size\":6" }, .want = "+/caf\\PLACE null 6;+/caf\\PLACE\u{2026} (00112233aabbccdd, escaped) null 4;+/caf\\PLACE\u{2026} (ffeeddcc00112233, escaped) null 5;" },
        // Two paths cut alike, of one length: the digest tells them apart, and says a third line
        // is of the first.
        .{ .span = &.{ create ++ cut ++ ",\"path_digest\":\"00112233aabbccdd\",\"size\":4", unlink ++ cut ++ ",\"path_digest\":\"ffeeddcc00112233\",\"size\":0", "\"op\":\"write\"," ++ cut ++ ",\"path_digest\":\"00112233aabbccdd\",\"size\":7" }, .want = "+/long\u{2026} (00112233aabbccdd) null 7;-/long\u{2026} (ffeeddcc00112233) null null;" },
        // Without one, its length; and a whole path that reads as the cut one is another file.
        .{ .span = &.{ create ++ cut ++ ",\"size\":4", create ++ "\"path\":\"/long\",\"path_cut\":true,\"path_bytes\":9001,\"size\":5", create ++ "\"path\":\"/long\",\"size\":6" }, .want = "+/long null 6;+/long\u{2026} null 4;+/long\u{2026} (2) null 5;" },
    });
    for (cases.items, 0..) |c, i| {
        var fold: DiffFolder = .init(arena, std.testing.allocator);
        defer fold.deinit();
        for (c.before) |fields| try fold.before(&(try receipts.parseLines(arena, try std.mem.concat(arena, u8, &.{ head, fields, "}" })))[0]);
        for (c.span) |fields| try fold.inSpan(&(try receipts.parseLines(arena, try std.mem.concat(arena, u8, &.{ head, fields, "}" })))[0]);
        const got = try rowsText(arena, try fold.rows());
        std.testing.expectEqualStrings(c.want, got) catch |err| {
            std.debug.print("case {d}, first line of the span: {s}\n", .{ i, c.span[0] });
            return err;
        };
    }
}

test "the sizes a diff keeps before its span hold only the paths there: a path made and removed again and again holds nothing" {
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var fold: DiffFolder = .init(arena.allocator(), counting.allocator());
    defer fold.deinit();
    const made = try receipts.parseLines(arena.allocator(),
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"create","path":"/work/a-rather-long-name-for-a-temporary-file.tmp","size":3}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:01.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"unlink","path":"/work/a-rather-long-name-for-a-temporary-file.tmp","size":0}
        \\
    );
    try fold.before(&made[0]);
    try fold.before(&made[1]);
    const after_one = counting.allocated_bytes - counting.freed_bytes;
    for (0..1000) |_| {
        try fold.before(&made[0]);
        try fold.before(&made[1]);
    }
    try std.testing.expectEqual(@as(usize, 0), fold.files.count());
    try std.testing.expectEqual(after_one, counting.allocated_bytes - counting.freed_bytes);
}

test "a change said of an inode with no name is the change of the file the span names, and one no line names has a row of its own" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var fold: DiffFolder = .init(arena.allocator(), gpa);
    defer fold.deinit();
    // The other of two branches compared, on which nothing changed.
    var none = try fold.branch();
    defer none.deinit();
    const lines = try receipts.parseLines(arena.allocator(),
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"change","path":"<orphan 13>","ino":13,"gen":5,"size":10}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"create","path":"/work/kept.txt","ino":13,"gen":5,"size":10}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"change","path":"<orphan 13>","ino":13,"gen":5,"size":12}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"create","path":"/tmp/gone.tmp","ino":14,"gen":5,"size":1}
        \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"unlink","path":"/tmp/gone.tmp","ino":14,"gen":5,"size":1}
        \\{"v":1,"seq":6,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"change","path":"<orphan 14>","ino":14,"gen":5,"size":0}
        \\{"v":1,"seq":7,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"change","path":"<orphan 15>","ino":15,"gen":5,"size":7}
        \\{"v":1,"seq":8,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"change","path":"<orphan 16>","ino":16,"gen":5,"size":3}
        \\{"v":1,"seq":9,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"unlink","path":"/etc/old.conf","ino":16,"gen":5,"size":3}
        \\
    );
    for (lines) |*l| try fold.inSpan(l);
    const Want = struct { path: []const u8, kind: api.DiffKind, after: ?u64 };
    const want = [_]Want{
        .{ .path = "/etc/old.conf", .kind = .removed, .after = null },
        .{ .path = "/work/kept.txt", .kind = .added, .after = 12 },
        .{ .path = "<orphan 15>", .kind = .changed, .after = 7 },
    };
    const rows = try fold.rows();
    try std.testing.expectEqual(want.len, rows.len);
    for (want) |w| {
        const row = for (rows) |*r| {
            if (std.mem.eql(u8, r.path, w.path)) break r;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(w.kind, row.kind);
        try std.testing.expectEqual(w.after, row.size_after);
    }
    // Two branches compared leave out the same one.
    for (try none.rowsAcross(&fold)) |row| {
        try std.testing.expect(!std.mem.eql(u8, row.path, "<orphan 13>") and !std.mem.eql(u8, row.path, "<orphan 14>") and !std.mem.eql(u8, row.path, "<orphan 16>"));
    }
}

/// The lines the boundary writes of model calls on `computer`, as `managed_record.zig` maps
/// them: the line of each request, which names the reading map that read it, then the facts the
/// map read of it, as `facts.asText` writes them. Two calls to Anthropic on one connection, one
/// turning on web search and the other web fetch, and one to OpenAI's Responses.
fn writeModelCalls(e: *Engine, computer: u64, model: []const u8) !void {
    const scope = try e.rt.recording.scopeFor(computer);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    var model_buf: [128]u8 = undefined;
    const lines = [_][2][]const u8{
        .{ "request", "method=\"POST\";path=\"/v1/messages\";format=\"anthropic-messages\";id=1;request=1;host=\"api.anthropic.com\"" },
        .{ "model_call", "id=1;request=1;side=\"request\";fact=\"model_asked=claude-fable-5-2\"" },
        .{ "model_call", "id=1;request=1;side=\"request\";fact=\"tool_declared index=0 runs=provider kind=web_search_20250305 name=web_search\"" },
        .{ "model_call", "id=1;request=1;side=\"reply\";fact=\"model_answered=claude-fable-5-2-20261101\"" },
        .{ "model_call", "id=1;request=1;side=\"reply\";fact=\"tokens.input=1200\"" },
        .{ "model_call", "id=1;request=1;side=\"reply\";fact=\"tokens.cache_read=800\"" },
        .{ "model_call", "id=1;request=1;side=\"reply\";fact=\"tokens.output=340\"" },
        .{ "tool_call", "id=1;request=1;side=\"reply\";fact=\"tool_call index=0 runs=provider kind=server_tool_use id=srvtoolu_01 name=web_search\"" },
        .{ "model_call", "id=1;request=1;side=\"reply\";fact=\"stop=end_turn\"" },
        .{ "request", "method=\"POST\";path=\"/v1/messages\";format=\"anthropic-messages\";id=1;request=2;host=\"api.anthropic.com\"" },
        .{ "model_call", "id=1;request=2;side=\"request\";fact=\"tool_declared index=0 runs=provider kind=web_fetch_20250910 name=web_fetch\"" },
        .{ "model_call", "id=1;request=2;side=\"reply\";fact=\"model_answered=" ++ "{model}" ++ "\"" },
        .{ "model_call", "id=1;request=2;side=\"reply\";fact=\"tokens.input=100\"" },
        .{ "model_call", "id=1;request=2;side=\"reply\";fact=\"tokens.output=20\"" },
        .{ "tool_call", "id=1;request=2;side=\"reply\";fact=\"tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read_file\"" },
        .{ "model_call", "id=1;request=2;side=\"reply\";fact=\"stop=tool_use\"" },
        .{ "request", "method=\"POST\";path=\"/v1/responses\";format=\"openai-responses\";id=2;request=1;host=\"api.openai.com\"" },
        .{ "model_call", "id=2;request=1;side=\"reply\";fact=\"model_answered=gpt-6\"" },
        .{ "model_call", "id=2;request=1;side=\"reply\";fact=\"tokens.output=999\"" },
    };
    for (lines) |l| {
        const fields = if (std.mem.indexOf(u8, l[1], "{model}")) |at|
            try std.fmt.bufPrint(&model_buf, "{s}{s}{s}", .{ l[1][0..at], model, l[1][at + "{model}".len ..] })
        else
            l[1];
        try scope.append(t, l[0], boundary, RawFields{ .text = fields });
    }
    try scope.commit();
}

fn panelShow(computer: u64, extension: []const u8, panel: []const u8) !api.ReadCall {
    return .{ .panels = .{ .show = .{ .computer = @fromBackingInt(computer), .extension = try api.ExtensionId.init(extension), .panel = try api.PanelId.init(panel) } } };
}

/// The JSON text a panels read answers with, which the caller frees; null for a refusal, which
/// `e.reply` holds.
fn panelAnswer(e: *Engine, call: *const api.ReadCall) !?[]u8 {
    return switch (try e.answerFor(call, api.version)) {
        .chunks => |ch| switch (ch.kind) {
            .panels_list, .panels_show => ch.bytes,
            else => {
                e.gpa.free(ch.bytes);
                return error.TestUnexpectedResult;
            },
        },
        .reply => null,
        .snapshot => error.TestUnexpectedResult,
    };
}

fn expectPanelRefused(e: *Engine, call: api.ReadCall, code: api.ErrorCode) !void {
    if (try panelAnswer(e, &call)) |text| {
        e.gpa.free(text);
        std.debug.print("{any} answered, not refused with {t}\n", .{ call, code });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(code, e.reply.read.refused);
}

/// The value of item `item` of widget `widget` of a panel's output.
fn panelItem(out: std.json.Value, widget: []const u8, item: []const u8) ?std.json.Value {
    for (out.object.get("widgets").?.array.items) |w| {
        const id = w.object.get("id") orelse continue;
        if (!std.mem.eql(u8, id.string, widget)) continue;
        for (w.object.get("items").?.array.items) |i| {
            if (std.mem.eql(u8, i.object.get("id").?.string, item)) return i.object.get("value");
        }
    }
    return null;
}

test "a panel over a text that holds the character that stands for a value is shown when it holds none" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try shippedExtensionsOnly(e, gpa);
    defer e.registry.deinit();
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try h.run(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init("another-value-47") } } });
    try writeModelCalls(e, 1, "model-\u{E0FF}-x");
    const text = try panelAnswer(e, &try panelShow(1, "anthropic", "anthropic-traffic"));
    try std.testing.expect(text != null);
    gpa.free(text.?);
}

test "a panel folds a computer's record a line at a time, as the evaluator folds the record read whole" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try shippedExtensionsOnly(e, gpa);
    defer e.registry.deinit();
    try writeModelCalls(e, 1, "claude-sonnet-5-5");

    const shown = (try panelAnswer(e, &try panelShow(1, "anthropic", "anthropic-traffic"))).?;
    defer gpa.free(shown);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, shown, .{});
    defer parsed.deinit();
    const out = parsed.value;
    try std.testing.expectEqual(@as(i64, 0), out.object.get("skipped").?.integer);
    try std.testing.expectEqual(@as(i64, 2), out.object.get("counted").?.integer);
    const want = [_]struct { []const u8, []const u8, i64 }{
        .{ "totals", "calls", 2 },         .{ "totals", "input", 1300 },     .{ "totals", "cache-read", 800 },
        .{ "totals", "output", 360 },      .{ "tools", "web-search", 1 },    .{ "tools", "web-fetch", 1 },
        .{ "tools", "provider-calls", 1 }, .{ "tools", "program-calls", 1 }, .{ "tools", "unknown-tools", 0 },
    };
    for (want) |w| {
        const got = panelItem(out, w[0], w[1]) orelse return error.TestUnexpectedResult;
        std.testing.expectEqual(w[2], got.integer) catch |err| {
            std.debug.print("{s}.{s}: {s}\n", .{ w[0], w[1], shown });
            return err;
        };
    }
    try std.testing.expect(std.mem.indexOf(u8, shown, "\"rows\":[[\"claude-fable-5-2-20261101\",1,1200,800,340,1],[\"claude-sonnet-5-5\",1,100,0,20,0]]") != null);

    // The same panel over the record read whole, folded by the evaluator.
    const scope = e.rt.recording.existingScope(1).?;
    var whole: SpanText = .{ .gpa = gpa, .upto = std.math.maxInt(u64) };
    defer whole.text.deinit(gpa);
    try scope.walk(gpa, 1, .{}, &whole, SpanText.take);
    const panel = try gpa.create(panels.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, panels.spec.scratch_min);
    defer gpa.free(scratch);
    try panels.parse(extensions.registry.shippedFile("anthropic", "traffic.json").?, scratch, panel);
    const ev = try gpa.create(panels.Evaluator);
    defer gpa.destroy(ev);
    ev.init(panel);
    var it = std.mem.splitScalar(u8, whole.text.items, '\n');
    while (it.next()) |l| ev.line(l);
    ev.finish();
    var folded: std.Io.Writer.Allocating = .init(gpa);
    defer folded.deinit();
    try ev.write(&folded.writer);
    try std.testing.expectEqualStrings(folded.written(), shown);

    // Named by its file, it is the same panel; read again, the same bytes.
    for ([_][]const u8{ "traffic.json", "anthropic-traffic" }) |name| {
        const again = (try panelAnswer(e, &try panelShow(1, "anthropic", name))).?;
        defer gpa.free(again);
        try std.testing.expectEqualStrings(shown, again);
    }
    // Another extension's panel keeps its own format's call.
    const openai = (try panelAnswer(e, &try panelShow(1, "openai", "openai-responses-traffic"))).?;
    defer gpa.free(openai);
    try std.testing.expect(std.mem.indexOf(u8, openai, "\"counted\":1,") != null);
    // A computer whose record holds no call shows the panel over its lines, counting none.
    const later = (try panelAnswer(e, &try panelShow(5, "anthropic", "anthropic-traffic"))).?;
    defer gpa.free(later);
    try std.testing.expect(std.mem.indexOf(u8, later, "\"skipped\":0,\"counted\":0,") != null);

    try expectPanelRefused(e, try panelShow(99, "anthropic", "anthropic-traffic"), .unknown_computer);
    try expectPanelRefused(e, try panelShow(1, "nobody", "anthropic-traffic"), .unknown_panel);
    try expectPanelRefused(e, try panelShow(1, "anthropic", "openai-chat-traffic"), .unknown_panel);

    // The list names every panel the engine serves, and none of a screen with none.
    const all = (try panelAnswer(e, &.{ .panels = .{ .list = .{ .where = null } } })).?;
    defer gpa.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "{\"panels\":[{\"extension\":\"anthropic\",\"panel\":\"anthropic-traffic\","));
    const none = (try panelAnswer(e, &.{ .panels = .{ .list = .{ .where = .overview } } })).?;
    defer gpa.free(none);
    try std.testing.expectEqualStrings("{\"panels\":[]}", none);
}

test "a panel that would hand out a part of a secret's value, where a text is cut, is refused" {
    const gpa = std.testing.allocator;
    // The value begins before the byte a panel cuts a text at, and ends after it.
    const before = comptime &@as([56]u8, @splat('m'));
    for ([_]bool{ true, false }) |held| {
        var sim: io.sim_sys.SimSys = .init(gpa, .{});
        defer sim.deinit();
        const ops = sim.ops();
        const e = try gpa.create(Engine);
        defer gpa.destroy(e);
        var h = try openForReads(e, gpa, &ops);
        defer {
            e.dropIndexes();
            e.rt.close(.crash);
            gpa.destroy(e.reply);
        }
        try shippedExtensionsOnly(e, gpa);
        defer e.registry.deinit();
        try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init("api.github.com"));
        const value = if (held) "panel-cut-value-47" else "another-value-47";
        try h.run(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } });
        try writeModelCalls(e, 1, before ++ "panel-cut-value-47");
        const show = try panelShow(1, "anthropic", "anthropic-traffic");
        if (held) {
            try expectPanelRefused(e, show, .not_allowed);
        } else {
            const text = (try panelAnswer(e, &show)).?;
            defer gpa.free(text);
            // It is there that it is cut.
            try std.testing.expect(std.mem.indexOf(u8, text, before ++ "panel-c") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "panel-cut-value-47") == null);
        }
    }
}

test "a panel that would hand out a secret's value is refused, and none is read while the vault lacks a value" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try shippedExtensionsOnly(e, gpa);
    defer e.registry.deinit();
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try h.run(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init("panel-gate-value-31") } } });
    // A model's name that holds the value, as a bug in what wrote the record would leave it.
    try writeModelCalls(e, 1, "x-panel-gate-value-31-x");
    const show = try panelShow(1, "anthropic", "anthropic-traffic");
    try expectPanelRefused(e, show, .not_allowed);
    // The extension's own words are not the record's: a value that is a label refuses nothing.
    const plain = try panelShow(1, "openai", "openai-responses-traffic");
    try e.rt.vault.put(@fromBackingInt(77), "Calls");
    defer e.rt.vault.remove(@fromBackingInt(77));
    const answered = (try panelAnswer(e, &plain)).?;
    defer gpa.free(answered);
    try std.testing.expect(std.mem.indexOf(u8, answered, "panel-gate-value-31") == null);

    // A secret of the state whose value the vault does not hold: no record text is read.
    e.rt.vault.remove(e.rt.state().secrets.items[0].id);
    try std.testing.expect(!e.rt.vaultComplete());
    try expectPanelRefused(e, plain, .not_allowed);
    // The list reads no record.
    const listed = (try panelAnswer(e, &.{ .panels = .{ .list = .{ .where = .traffic } } })).?;
    gpa.free(listed);
}

/// A small manifest of someone else's, for the store's tests.
const store_test_manifest =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme API",
    \\ "presets":{"hosts":["api.acme.dev"],"read":[],"secrets":[]},
    \\ "rules":[],"decoders":[],"panels":[],"tools":[]}
;

fn failingDirSync(_: extensions.registry.Store) extensions.registry.StoreError!void {
    return error.InputOutput;
}

/// Fails the directory's sync after making it read-only, so an import's file can be neither
/// synced into it nor taken back out.
fn lockingDirSync(s: extensions.registry.Store) extensions.registry.StoreError!void {
    s.dir.setPermissions(s.io, .fromMode(0o555)) catch return error.AccessDenied;
    return error.InputOutput;
}

test "a store whose directory does not sync: an import it keeps is answered imported, and a remove whose file is gone is done" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tio = std.testing.io;
    var e: Engine = undefined;
    e.registry = .init(std.testing.allocator);
    defer e.registry.deinit();
    e.store_refused = null;
    e.reply = try std.testing.allocator.create(api.ReplyBody);
    defer std.testing.allocator.destroy(e.reply);

    // The import's file stays in the store, and the registry holds it: imported, as a second
    // import would say.
    e.registry.store = .{ .io = tio, .dir = tmp.dir, .sync_dir = lockingDirSync };
    const q = try std.testing.allocator.create(api.ExtensionImport);
    defer std.testing.allocator.destroy(q);
    q.* = .{ .manifest = try api.ManifestBytes.init(store_test_manifest) };
    _ = try e.extensionImport(q);
    try tmp.dir.setPermissions(tio, .fromMode(0o755));
    switch (e.reply.read.extensions_import) {
        .imported => |*x| try std.testing.expectEqualStrings("acme", x.id.slice()),
        .refused => return error.TestUnexpectedResult,
    }
    try std.testing.expect(e.registry.find("acme") != null);

    // The remove's file is gone though its directory did not sync: the registry let it go, and
    // the remove is done, not a failure a retry could never undo.
    e.registry.store.?.sync_dir = failingDirSync;
    try e.letGo("acme");
    try std.testing.expect(e.registry.find("acme") == null);
}

test "hello negotiates highest shared version in Hello.versions, enforces negotiated version on later frames, and refuses non-overlapping versions" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    e.stats = .{};
    e.stop_requested = .init(false);
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    e.read_request = try gpa.create(api.Read);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.out_buf);
        gpa.destroy(e.read_request);
        gpa.destroy(e.reply);
    }
    const peer_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(peer_buf);

    // Case 1: client offers [7, 8] with header version 8 -> negotiates 8 and replies with Welcome v8.
    {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer sys.close(fds[1]);
        const in_buf = try gpa.create(socket.FrameBuf);
        var c: Conn = .{ .fd = fds[0], .in = in_buf };
        defer e.closeConn(&c);
        try socket.setNonBlocking(c.fd);

        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(7);
        try h.versions.append(8);
        try socket.sendMessageVersioned(fds[1], peer_buf, 8, .hello, 0, 0, &socket.no_nonce, &h);
        try e.onReadable(&c);
        try std.testing.expect(c.live());
        try std.testing.expect(c.ready);
        try std.testing.expectEqual(@as(u16, 8), c.negotiated_version);

        var count: u64 = 0;
        const got = socket.readFrame(fds[1], peer_buf, &count);
        try std.testing.expectEqual(@as(u16, 8), got.message.header.version);
        var w: api.Welcome = undefined;
        try socket.decodeBody(.welcome, &got.message, &w);
        try std.testing.expectEqual(@as(u16, 8), w.version);

        // A post-handshake frame sent with mismatched version 9 is refused with version_unsupported and closed.
        const rcall: api.ReadCall = .{ .engine = .status };
        const rbody = try api.encodeRead(w.history, &rcall, peer_buf[api.header_size..]);
        try socket.sendRawVersioned(fds[1], peer_buf, 9, .read, 0, 0, &w.nonce, rbody.len);
        try e.onReadable(&c);
        try std.testing.expect(!c.live());
        const err_got = socket.readFrame(fds[1], peer_buf, &count);
        var em: api.ErrorMsg = undefined;
        try socket.decodeBody(.error_msg, &err_got.message, &em);
        try std.testing.expectEqual(api.ErrorCode.version_unsupported, em.code);
    }

    // Case 2: client offers [8, 9] with header version 9 -> negotiates 9.
    {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer sys.close(fds[1]);
        const in_buf = try gpa.create(socket.FrameBuf);
        var c: Conn = .{ .fd = fds[0], .in = in_buf };
        defer e.closeConn(&c);
        try socket.setNonBlocking(c.fd);

        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(8);
        try h.versions.append(9);
        try socket.sendMessageVersioned(fds[1], peer_buf, 9, .hello, 0, 0, &socket.no_nonce, &h);
        try e.onReadable(&c);
        try std.testing.expectEqual(@as(u16, 9), c.negotiated_version);
        var count: u64 = 0;
        const got = socket.readFrame(fds[1], peer_buf, &count);
        var w: api.Welcome = undefined;
        try socket.decodeBody(.welcome, &got.message, &w);
        try std.testing.expectEqual(@as(u16, 9), w.version);
    }

    // Case 3: non-overlapping [7] or [11] fails closed with ErrorMsg.version_unsupported.
    for ([_]u16{ 7, 11 }) |bad_ver| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer sys.close(fds[1]);
        const in_buf = try gpa.create(socket.FrameBuf);
        var c: Conn = .{ .fd = fds[0], .in = in_buf };
        defer e.closeConn(&c);
        try socket.setNonBlocking(c.fd);

        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(bad_ver);
        try socket.sendMessageVersioned(fds[1], peer_buf, bad_ver, .hello, 0, 0, &socket.no_nonce, &h);
        try e.onReadable(&c);
        try std.testing.expect(!c.live());
        var count: u64 = 0;
        const got = socket.readFrame(fds[1], peer_buf, &count);
        var em: api.ErrorMsg = undefined;
        try socket.decodeBody(.error_msg, &got.message, &em);
        try std.testing.expectEqual(api.ErrorCode.version_unsupported, em.code);
    }
}

test "hello frames post-negotiation error_msg with chosen protocol version for v8 clients" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    e.stats = .{};
    e.stop_requested = .init(false);
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    e.read_request = try gpa.create(api.Read);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.out_buf);
        gpa.destroy(e.read_request);
        gpa.destroy(e.reply);
    }
    const peer_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(peer_buf);

    // Force Challenge.begin to fail with EntropyFailed after version negotiation succeeds.
    const failRandom = struct {
        fn f(_: *anyopaque, _: []u8) sys.EntropyError!void {
            return error.EntropyFailed;
        }
    }.f;
    var fail_vt = ops.vtable.*;
    fail_vt.randomBytes = failRandom;
    const fail_ops: sys.Sys = .{ .ctx = ops.ctx, .vtable = &fail_vt };
    e.ops = &fail_ops;

    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer sys.close(fds[1]);
    const in_buf = try gpa.create(socket.FrameBuf);
    var c: Conn = .{ .fd = fds[0], .in = in_buf };
    defer e.closeConn(&c);
    try socket.setNonBlocking(c.fd);

    var h: api.Hello = .{ .versions = .{}, .role = .command };
    try h.versions.append(7);
    try h.versions.append(8);
    try socket.sendMessageVersioned(fds[1], peer_buf, 8, .hello, 0, 0, &socket.no_nonce, &h);
    try e.onReadable(&c);
    try std.testing.expect(!c.live());
    var count: u64 = 0;
    const got = socket.readFrame(fds[1], peer_buf, &count);
    try std.testing.expectEqual(@as(u16, 8), got.message.header.version);
    var em: api.ErrorMsg = undefined;
    try socket.decodeBody(.error_msg, &got.message, &em);
    try std.testing.expectEqual(api.ErrorCode.engine_unreachable, em.code);
}

test "B1 and B2: recordOpinions rejects duplicate fields, deep nesting, number_string leaks, oversized splicing, and handles EOF" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    const num_secret = "99999999999999999999999999999999";
    try e.rt.vault.put(@fromBackingInt(91), num_secret);
    defer e.rt.vault.remove(@fromBackingInt(91));
    const op_path = "/data/computers/c-0000000000000001/opinions.jsonl";

    // B1a: duplicate keys rejected as log_damaged.
    sim.writeDurable(op_path, "{\"a\":\"ok\",\"a\":\"dup\"}\n");
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = null, .limit = null } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.log_damaged, e.reply.read.refused);

    // B1b: nesting depth > 32 rejected as log_damaged (no stack overflow).
    var deep_buf: [512]u8 = undefined;
    var dp: usize = 0;
    @memcpy(deep_buf[dp..][0..5], "{\"a\":");
    dp += 5;
    for (0..40) |_| {
        deep_buf[dp] = '[';
        dp += 1;
    }
    deep_buf[dp] = '1';
    dp += 1;
    for (0..40) |_| {
        deep_buf[dp] = ']';
        dp += 1;
    }
    @memcpy(deep_buf[dp..][0..2], "}\n");
    dp += 2;
    sim.writeDurable(op_path, deep_buf[0..dp]);
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = null, .limit = null } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.log_damaged, e.reply.read.refused);

    // B1c: huge number_string secret rejected as not_allowed.
    sim.writeDurable(op_path, "{\"n\":" ++ num_secret ++ "}\n");
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = null, .limit = null } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);

    // B2a: oversized line spanning multiple 8 KiB chunks before cursor is skipped cleanly without
    // splicing into the following line; B2b: final line without trailing newline is still returned.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "{\"k\":\"");
    try big.appendNTimes(gpa, 'x', @as(usize, api.RecordText.capacity) + 20_000);
    try big.appendSlice(gpa, "\"}\n{\"line\":2}");
    sim.writeDurable(op_path, big.items);
    // Asking from line 1 refuses oversized line 1 as source_full.
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = null, .limit = null } } }, api.version));
    try std.testing.expectEqual(api.ErrorCode.source_full, e.reply.read.refused);
    // Skipping past oversized line 1 returns the unterminated EOF line 2 intact.
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = 1, .limit = null } } }, api.version));
    try std.testing.expectEqualStrings("{\"line\":2}\n", e.reply.read.record_opinions.lines.slice());
    try std.testing.expectEqual(@as(?u64, null), e.reply.read.record_opinions.next_seq);
}

test "a computer's opinions page by page are its file's lines, whatever ends a page" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    // Lines of many lengths, over several of one answer's texts, an empty one among them, then
    // one longer than an answer's text, and one after it.
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    var n: u64 = 0;
    while (file.items.len < 3 * @as(usize, api.RecordText.capacity)) : (n += 1) {
        if (n == 7) {
            try file.append(gpa, '\n');
            continue;
        }
        try file.print(gpa, "{{\"n\":{d},\"text\":\"", .{n});
        try file.appendNTimes(gpa, 'x', @intCast(n * 37 % 900));
        try file.appendSlice(gpa, "\"}\n");
    }
    const readable = file.items.len;
    try file.appendSlice(gpa, "{\"text\":\"");
    try file.appendNTimes(gpa, 'y', api.RecordText.capacity);
    try file.appendSlice(gpa, "\"}\n{\"after\":1}\n");
    sim.writeDurable("/data/computers/c-0000000000000001/opinions.jsonl", file.items);

    for ([_]?u32{ null, 1000, 7 }) |limit| {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var after: ?u64 = null;
        while (true) {
            try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = after, .limit = limit } } }, api.version));
            switch (e.reply.read) {
                .record_opinions => |*page| {
                    try got.appendSlice(gpa, page.lines.slice());
                    after = page.next_seq.?;
                },
                // The long line is the first of a page: no page can hold it.
                .refused => |code| {
                    try std.testing.expectEqual(api.ErrorCode.source_full, code);
                    break;
                },
                else => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expectEqual(@as(?u64, n), after);
        const want = try std.mem.replaceOwned(u8, gpa, file.items[0..readable], "\n\n", "\n");
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, got.items);
    }
    try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = n + 1, .limit = 1 } } }, api.version));
    try std.testing.expectEqualStrings("{\"after\":1}\n", e.reply.read.record_opinions.lines.slice());
    try std.testing.expectEqual(@as(?u64, null), e.reply.read.record_opinions.next_seq);
}

/// The system's calls with the bytes read counted.
const CountedReads = struct {
    inner: sys.Sys,
    vtable: sys.Sys.VTable,
    bytes: u64 = 0,

    fn init(inner: sys.Sys) CountedReads {
        var vtable = inner.vtable.*;
        vtable.readFull = readFull;
        vtable.preadFull = preadFull;
        // The rest go to the machine itself, whose context is the first field's.
        return .{ .inner = inner, .vtable = vtable };
    }

    threadlocal var counted: ?*CountedReads = null;

    fn ops(self: *CountedReads) sys.Sys {
        counted = self;
        return .{ .ctx = self.inner.ctx, .vtable = &self.vtable };
    }

    fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
        const n = try counted.?.inner.vtable.readFull(ctx, fd, buf);
        counted.?.bytes += n;
        return n;
    }

    fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        const n = try counted.?.inner.vtable.preadFull(ctx, fd, buf, offset);
        counted.?.bytes += n;
        return n;
    }
};

test "opinions read page by page read the file about once" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    var counted: CountedReads = .init(sim.ops());
    const ops = counted.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    var n: u64 = 0;
    while (file.items.len < 3 << 20) : (n += 1) {
        try file.print(gpa, "{{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":{d},\"fact_line\":{d},\"fact_count\":3,\"fact_source\":\"disk_tap\",\"opinion\":{{\"matched\":1}}}}\n", .{ n, n + 1 });
    }
    sim.writeDurable("/data/computers/c-0000000000000001/opinions.jsonl", file.items);
    counted.bytes = 0;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var after: ?u64 = null;
    var pages: u64 = 0;
    while (true) : (pages += 1) {
        try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = after, .limit = null } } }, api.version));
        switch (e.reply.read) {
            .record_opinions => |*page| {
                try got.appendSlice(gpa, page.lines.slice());
                after = page.next_seq orelse break;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqualStrings(file.items, got.items);
    // Each page starts at most a place's distance before its lines, and reads a little past them.
    try std.testing.expect(counted.bytes <= file.items.len + (pages + 1) * 74 * 1024);
}

/// Runs a random history of a computer's opinions, as their helper writes them and dies, with two
/// readers and an engine that starts again. Whether every page was the one an engine that knows no
/// place of the file makes; places are noted `end_kept` bytes from the file's end.
fn opinionsReadRight(seed: u64, end_kept: u64) !bool {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const Helper = struct {
        random: std.Random,
        file: std.ArrayList(u8) = .empty,
        lines: u64 = 0,
        written: u64 = 0,

        /// Appends whole lines, as many as one append of the helper holds. Lengths that share a
        /// measure end lines at the same bytes though their numbers differ.
        fn append(h: *@This(), most: usize) !void {
            const end = h.file.items.len + most;
            while (true) {
                const len = @as(usize, 64) << h.random.uintLessThan(u3, 4);
                if (h.file.items.len + len > end) return;
                const from = h.file.items.len;
                h.written += 1;
                try h.file.print(gpa, "{{\"n\":{d},\"x\":\"", .{h.written});
                try h.file.appendNTimes(gpa, 'x', from + len - 3 - h.file.items.len);
                try h.file.appendSlice(gpa, "\"}\n");
                h.lines += 1;
            }
        }
    };
    var h: Helper = .{ .random = random };
    defer h.file.deinit(gpa);
    // An append is bounded by the helper's own room for it.
    const append_max = 8 * 1024;
    while (h.file.items.len < 60 * 1024) try h.append(append_max);
    var readers = [2]u64{ 0, 0 };
    for (0..60) |_| {
        const before = h.file.items.len;
        const lines_before = h.lines;
        const was: enum { whole, cut, torn } = switch (random.uintLessThan(u8, 8)) {
            0, 1, 2 => .cut,
            3 => .torn,
            else => .whole,
        };
        try h.append(append_max);
        switch (was) {
            .whole, .cut => {},
            // Part of the last line is there when the helper dies at it.
            .torn => h.file.items.len -= random.uintLessThan(usize, 60) + 1,
        }
        if (random.uintLessThan(u8, 20) == 0) e.dropIndexes();
        sim.writeDurable("/data/computers/c-0000000000000001/opinions.jsonl", h.file.items);
        for (&readers) |*at| {
            const places = try e.opinion_places.getOrPut(gpa, 1);
            if (!places.found_existing) places.value_ptr.* = .{};
            places.value_ptr.end_kept = end_kept;
            // Reads on from where it is, or from somewhere near the end.
            if (random.boolean()) at.* = h.lines -| random.uintLessThan(u64, 200);
            const call: api.ReadCall = .{ .record = .{ .opinions = .{ .computer = @fromBackingInt(1), .after_line = at.*, .limit = if (random.boolean()) null else random.intRangeAtMost(u32, 1, 60) } } };
            const kept = try answerBytes(e, &call);
            defer gpa.free(kept);
            const next = e.reply.read.record_opinions.next_seq;
            const held = e.opinion_places;
            e.opinion_places = .empty;
            const anew = answerBytes(e, &call);
            e.opinion_places.getPtr(1).?.list.deinit(gpa);
            e.opinion_places.deinit(gpa);
            e.opinion_places = held;
            const want = try anew;
            defer gpa.free(want);
            if (!std.mem.eql(u8, want, kept)) return false;
            at.* = next orelse 0;
        }
        switch (was) {
            .whole => {},
            // Cut back, then written again with what else came meanwhile.
            .cut => {
                h.file.items.len = before;
                h.lines = lines_before;
            },
            // The next helper takes off the line without its newline.
            .torn => {
                h.file.items.len = std.mem.lastIndexOfScalar(u8, h.file.items, '\n').? + 1;
                h.lines = std.mem.countScalar(u8, h.file.items, '\n');
            },
        }
    }
    return true;
}

test "opinions stay right while the helper appends, fails and dies" {
    for (0..6) |seed| try std.testing.expect(try opinionsReadRight(seed, Engine.OpinionPlaces.apart));
    // Planted fault `place_near_the_end`: a place that the helper can still take back.
    for (0..40) |seed| {
        if (!try opinionsReadRight(seed, 0)) return;
    }
    return error.TestUnexpectedResult;
}

test "opinions whose last line was cut short read up to it, page by page, and the line is handed out once it is whole" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: api.ComputerId = @fromBackingInt(1);
    const op_path = "/data/computers/c-0000000000000001/opinions.jsonl";
    const secret = "s3cret-value";
    try e.rt.vault.put(@fromBackingInt(91), secret);
    defer e.rt.vault.remove(@fromBackingInt(91));

    const whole = "{\"n\":1}\n{\"n\":2}\n";
    const last = "{\"n\":3,\"text\":\"ab\"}";
    var file: [whole.len + last.len + 1]u8 = undefined;
    @memcpy(file[0..whole.len], whole);
    @memcpy(file[whole.len..][0..last.len], last);
    file[whole.len + last.len] = '\n';
    for (0..last.len + 2) |cut| {
        sim.writeDurable(op_path, file[0 .. whole.len + cut]);
        // A line whose newline alone is missing reads whole.
        const want: []const u8 = if (cut >= last.len) &file else whole;
        for ([_]?u32{ null, 1, 2 }) |limit| {
            var got: std.ArrayList(u8) = .empty;
            defer got.deinit(gpa);
            var after: ?u64 = null;
            while (true) {
                try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = after, .limit = limit } } }, api.version));
                switch (e.reply.read) {
                    .record_opinions => |*page| {
                        try got.appendSlice(gpa, page.lines.slice());
                        after = page.next_seq orelse break;
                    },
                    else => return error.TestUnexpectedResult,
                }
            }
            try std.testing.expectEqualStrings(want, got.items);
        }
    }

    // The same bytes with a line after them are damage, and a whole line that holds a secret's
    // value is refused with its newline or without.
    const refused = [_]struct { text: []const u8, code: api.ErrorCode }{
        .{ .text = whole ++ "{\"n\":3,\"te\n{\"n\":4}\n", .code = .log_damaged },
        .{ .text = whole ++ "{\"n\":3,\"te\n", .code = .log_damaged },
        .{ .text = whole ++ "{\"text\":\"" ++ secret ++ "\"}", .code = .not_allowed },
    };
    for (refused) |c| {
        sim.writeDurable(op_path, c.text);
        try expectReply(try e.answerFor(&.{ .record = .{ .opinions = .{ .computer = main, .after_line = null, .limit = null } } }, api.version));
        try std.testing.expectEqual(c.code, e.reply.read.refused);
    }
}

test "an export tells a connection refused as refused, and counts none among the hosts reached" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=1;host=\"evil.example\";address=\"203.0.113.9:443\";way=\"refused\";why=\"denied-by-rule\";denied=true");
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=2;host=\"\";address=\"192.168.1.10:22\";way=\"refused\";why=\"destination-is-a-private-address\";denied=true");
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=3;host=\"pypi.org\";address=\"198.51.100.4:443\";way=\"ended\";bytes_out=7;bytes_in=8");
    try a.checkpoint();
    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        const text = switch (try a.e.answerFor(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(1) }, .format = format, .include_record = false, .include_diffs = false, .dest_path = null } } }, api.version)) {
            .chunks => |ch| ch.bytes,
            .reply, .snapshot => return error.TestUnexpectedResult,
        };
        defer std.testing.allocator.free(text);
        for ([_][]const u8{ "evil.example", "denied-by-rule", "192.168.1.10:22", "destination-is-a-private-address" }) |said| {
            try std.testing.expectEqual(1, std.mem.count(u8, text, said));
        }
        const hosts = if (format == .jsonl)
            "\"hosts\":[{\"host\":\"pypi.org\",\"bytes_out\":7,\"bytes_in\":8}]"
        else
            "| --- | --- | --- |\n| `pypi.org` | 7 | 8 |\n\n";
        try std.testing.expect(std.mem.indexOf(u8, text, hosts) != null);
    }
}

test "the check of a stored line finds what reading it whole finds, on lines of every shape, with a secret's value anywhere" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    // A value of letters, and one that reads as a number past what JSON's integers hold.
    const word = "s3cret-value";
    const number = "99999999999999999999999999999999";
    try e.rt.vault.put(@fromBackingInt(91), word);
    defer e.rt.vault.remove(@fromBackingInt(91));
    try e.rt.vault.put(@fromBackingInt(92), number);
    defer e.rt.vault.remove(@fromBackingInt(92));

    const envelope = [_][2][]const u8{
        .{ "v", "1" },             .{ "seq", "5" },
        .{ "prev", "\"00\"" },     .{ "time", "\"2026-11-28T10:00:00.000000000Z\"" },
        .{ "computer", "\"c1\"" }, .{ "source", "{\"outside\":\"boundary\"}" },
        .{ "is", "\"fact\"" },     .{ "kind", "\"tool_call\"" },
    };
    const engine_sources = [_][]const u8{
        "{\"engine_event\":3}",                   "{\"engine_event\":3,\"history\":\"00112233445566778899aabbccddeeff\"}",
        "{\"engine_event\":-3}",                  "{\"engine_event\":3,\"history\":\"short\"}",
        "{\"engine_event\":3,\"outside\":\"x\"}", "[3]",
    };
    const keys = [_][]const u8{ "tool", "host", "state", "checkpoint", "bytes_out", "count", "seq", "text", word, "a\\nb" };
    const values = [_][]const u8{
        "1",                          "0",                  "-7",                   "1.5e3",                                                "null",
        "true",                       "\"idle\"",           "\"\"",                 number,                                                 "\"" ++ word ++ "\"",
        "\"x s3cret\\u002dvalue y\"", "{\"id\":1,\"n\":2}", "[]",                   "[1,\"" ++ word ++ "\"]",                               "{\"state\":\"" ++ word ++ "\"}",
        "{\"name\":[{\"a\":\"b\"}]}", "{\"a\":1,\"a\":2}",  "\"" ++ number ++ "\"",
            // The bytes of a text: one that holds the value, and one that does not.
        "[47,115,51,99,114,101,116,45,118,97,108,117,101,255]", "[47,255]",
        "[1,300]",
    };
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var scratch = Engine.LeakScratch.init(gpa);
    defer scratch.deinit(gpa);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var found: std.EnumArray(Engine.LineVerdict, usize) = .initFill(0);
    for (0..20_000) |_| {
        _ = arena.reset(.retain_capacity);
        line.clearRetainingCapacity();
        var fields: std.ArrayList([2][]const u8) = .empty;
        const from_engine = r.boolean();
        for (envelope) |f| {
            var field = f;
            if (from_engine and std.mem.eql(u8, f[0], "source")) field[1] = engine_sources[if (r.uintLessThan(u8, 4) > 0) r.uintLessThan(usize, 2) else r.uintLessThan(usize, engine_sources.len)];
            if (std.mem.eql(u8, f[0], "kind")) field[1] = ([_][]const u8{ "\"tool_call\"", "\"computer_checkpoint\"", "\"" ++ word ++ "\"" })[r.uintLessThan(usize, 3)];
            if (r.uintLessThan(u8, 60) == 0) field[1] = values[r.uintLessThan(usize, values.len)];
            if (r.uintLessThan(u8, 100) != 0) try fields.append(arena.allocator(), field);
        }
        // More names than the check keeps in a list, now and then.
        if (r.uintLessThan(u8, 10) == 0) for (0..20) |i| try fields.append(arena.allocator(), .{ try std.fmt.allocPrint(arena.allocator(), "f{d}", .{i}), "1" });
        for (0..r.uintLessThan(usize, 4)) |_| try fields.append(arena.allocator(), .{ keys[r.uintLessThan(usize, keys.len)], values[r.uintLessThan(usize, values.len)] });
        if (r.uintLessThan(u8, 6) == 0) r.shuffle([2][]const u8, fields.items);
        try line.append(gpa, '{');
        for (fields.items, 0..) |f, i| try line.print(gpa, "{s}\"{s}\":{s}", .{ if (i == 0) "" else ",", f[0], f[1] });
        try line.append(gpa, '}');
        if (r.uintLessThan(u8, 60) == 0) line.shrinkRetainingCapacity(r.uintLessThan(usize, line.items.len) + 1);

        const want: Engine.LineVerdict = if (receipts.parseLines(arena.allocator(), line.items)) |lines|
            (if (e.linesLeak(lines)) .leaked else .clean)
        else |err| switch (err) {
            error.OutOfMemory => return err,
            error.Damaged => .damaged,
        };
        found.getPtr(want).* += 1;
        const got = try e.checkLineStreaming(&scratch, line.items, false, null, gpa);
        // A line that does not read may be refused for a value it holds before its end is found.
        const same = got == want or (want == .damaged and got == .leaked);
        if (!same) {
            std.debug.print("{t}, read whole {t}: {s}\n", .{ got, want, line.items });
            return error.TestUnexpectedResult;
        }
    }
    for (std.enums.values(Engine.LineVerdict)) |v| try std.testing.expect(found.get(v) > 1000);
}

/// An engine on a simulated machine with one computer, whose record a test writes lines into.
const RecordOfOne = struct {
    sim: io.sim_sys.SimSys,
    ops: sys.Sys,
    e: *Engine,
    h: HostCalls,
    scope: *recorder.Scope,

    const id: api.ComputerId = @fromBackingInt(1);

    fn open(a: *RecordOfOne) !void {
        const gpa = std.testing.allocator;
        a.sim = .init(gpa, .{});
        errdefer a.sim.deinit();
        a.ops = a.sim.ops();
        a.e = try gpa.create(Engine);
        errdefer gpa.destroy(a.e);
        a.h = try openForReads(a.e, gpa, &a.ops);
        a.e.opts.driver.supports_diff = true;
        try a.h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        a.scope = try a.e.rt.recording.scopeFor(1);
    }

    fn close(a: *RecordOfOne) void {
        a.e.dropIndexes();
        a.e.rt.close(.crash);
        std.testing.allocator.destroy(a.e.reply);
        std.testing.allocator.destroy(a.e);
        a.sim.deinit();
    }

    fn line(a: *RecordOfOne, kind: []const u8, source: recorder.Source, text: []const u8) !void {
        try a.scope.append(1_800_000_000_000_000_000, kind, source, RawFields{ .text = text });
    }

    fn checkpoint(a: *RecordOfOne) !void {
        try a.h.run(.{ .checkpoints = .{ .create = .{ .computer = id, .label = null } } });
    }

    fn hosts(a: *RecordOfOne) !*const api.HostLists {
        try expectReply(try a.e.answerFor(&.{ .network = .{ .list_hosts = .{ .computer = id } } }, api.version));
        return &a.e.reply.read.network_list_hosts;
    }

    /// Past the check of the numbers the engine gave: a test's own lines name others.
    fn diff(a: *RecordOfOne, from: u64, to: u64, after: ?u32) !*const api.ReadReply {
        try expectReply(try a.e.checkpointDiff(&.{ .computer = id, .from = @fromBackingInt(from), .to = @fromBackingInt(to), .after = after }));
        return &a.e.reply.read;
    }

    /// The line a start writes in place of lines a record lost (`recorder.Scope.mend`).
    const mended = "missing=412;first_line=9;cause=\"not_on_disk\";named={\"seq\":420,\"hash\":\"00\"};kept=\"000001.lost-9\"";
};

fn holdsHost(list: []const api.Host, name: []const u8) bool {
    for (list) |*host| if (std.mem.eql(u8, host.slice(), name)) return true;
    return false;
}

test "a host reached or refused again by the last line of the record is in its list" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    for ([_][]const u8{ "passed", "refused" }) |way| {
        var buf: [96]u8 = undefined;
        const first = try std.fmt.bufPrint(&buf, "host=\"{s}.daily.example\";way=\"{s}\"", .{ way, way });
        try a.line("host_reached", boundary, first);
        for (0..64) |i| {
            var other: [96]u8 = undefined;
            try a.line("host_reached", boundary, try std.fmt.bufPrint(&other, "host=\"n{d}.example\";way=\"{s}\"", .{ i, way }));
        }
        try a.line("host_reached", boundary, first);
    }
    const lists = try a.hosts();
    try std.testing.expect(holdsHost(lists.seen.constSlice(), "passed.daily.example"));
    try std.testing.expect(holdsHost(lists.denied.constSlice(), "refused.daily.example"));
}

test "the host refused last is in the list after more hosts than are kept" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    for (0..receipt_index.hosts_max + 4) |i| {
        var buf: [96]u8 = undefined;
        try a.line("host_reached", boundary, try std.fmt.bufPrint(&buf, "host=\"n{d}.example\";way=\"refused\"", .{i}));
    }
    try a.line("host_reached", boundary, "host=\"collector.attacker.example\";way=\"refused\"");
    const lists = try a.hosts();
    const denied = lists.denied.constSlice();
    try std.testing.expect(holdsHost(denied, "collector.attacker.example"));
}

test "the receipts of a removed computer are listed when its record lost its first lines" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    // The record of a computer no longer in the state, with no line that says where it came from.
    a.scope = try a.e.rt.recording.scopeFor(7);
    try a.line("gap", .{ .outside_fact = .recorder }, RecordOfOne.mended);
    try a.line("computer_checkpoint", engineSource(a.e), "checkpoint=30;parent=29;taken=true;label=null;written_again=true");
    try a.line("computer_checkpoint", engineSource(a.e), "checkpoint=31;parent=30;taken=true;label=null;written_again=true");
    try a.scope.commit();
    const how = try a.e.answerFor(&.{ .receipts = .{ .list = .{ .computer = @fromBackingInt(7), .since_ns = null, .until_ns = null, .after = null } } }, api.version);
    try expectReply(how);
    try std.testing.expect(a.e.reply.read == .receipts_list);
    const rows = a.e.reply.read.receipts_list.rows.constSlice();
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqual(29, @backingInt(rows[0].from.?));
    try expectReply(try a.e.answerFor(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(30) } } }, api.version));
    try std.testing.expectEqual(29, @backingInt(a.e.reply.read.receipts_get.summary.from.?));
    // Both ways to them start after what was lost, so they are compared as those of a computer there is.
    try expectReply(try a.e.checkpointDiff(&.{ .computer = @fromBackingInt(7), .from = @fromBackingInt(30), .to = @fromBackingInt(31), .after = null }));
}

test "the list of hosts holds the host reached last and the one refused last, whatever came before them" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    for ([_][]const u8{ "passed", "refused" }) |way| {
        for (0..200) |i| {
            var buf: [96]u8 = undefined;
            try a.line("host_reached", .{ .outside_fact = .boundary }, try std.fmt.bufPrint(&buf, "host=\"junk{d}.example\";way=\"{s}\"", .{ i, way }));
        }
        var buf: [96]u8 = undefined;
        try a.line("host_reached", .{ .outside_fact = .boundary }, try std.fmt.bufPrint(&buf, "host=\"{s}.paste.example\";way=\"{s}\"", .{ way, way }));
    }
    const lists = try a.hosts();
    try std.testing.expect(holdsHost(lists.seen.constSlice(), "passed.paste.example"));
    try std.testing.expect(holdsHost(lists.denied.constSlice(), "refused.paste.example"));
    // It says how many it leaves out: those named first.
    for ([_]*const api.List(api.Host, 64){ &lists.seen, &lists.denied }, [_]u32{ lists.seen_left_out, lists.denied_left_out }) |list, left_out| {
        try std.testing.expectEqual(@as(u32, 201 - 64), left_out);
        try std.testing.expectEqual(@as(usize, 64), list.len);
        try std.testing.expectEqualStrings("junk137.example", list.items[0].slice());
        try std.testing.expectEqualStrings("junk199.example", list.items[62].slice());
    }
}

test "a connection refused before it named a host is no host of the list" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=1;host=\"\";address=\"203.0.113.7:123\";way=\"refused\";why=\"udp-refused\";denied=true");
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=2;host=\"\";address=\"203.0.113.7:443\";way=\"passed\"");
    const lists = try a.hosts();
    try std.testing.expectEqual(@as(usize, 0), lists.denied.len);
    try std.testing.expectEqual(@as(usize, 0), lists.seen.len);
}

test "a host that did not answer is in neither list of hosts: nobody refused it, and it was not reached" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    // One that answered at first, and one a rule refused at first: each stays in its list.
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=1;host=\"api.example.com\";way=\"passed\"");
    try a.line("host_reached", .{ .outside_fact = .boundary }, "id=2;host=\"evil.example\";way=\"refused\";why=\"denied-by-rule\";denied=true");
    for ([_][]const u8{ "db.example.com", "api.example.com", "evil.example" }) |host| {
        var buf: [128]u8 = undefined;
        try a.line("host_reached", .{ .outside_fact = .boundary }, try std.fmt.bufPrint(&buf, "id=3;host=\"{s}\";way=\"refused\";why=\"host-out-of-reach\";denied=true", .{host}));
    }
    const lists = try a.hosts();
    try std.testing.expectEqual(@as(usize, 1), lists.seen.len);
    try std.testing.expect(holdsHost(lists.seen.constSlice(), "api.example.com"));
    try std.testing.expectEqual(@as(usize, 1), lists.denied.len);
    try std.testing.expect(holdsHost(lists.denied.constSlice(), "evil.example"));
}

test "a diff over lines a mended record lost says that changes may be missing" {
    for ([_][]const u8{ "1", "2" }) |version| for ([_]bool{ false, true }) |stops| {
        var a: RecordOfOne = undefined;
        try a.open();
        defer a.close();
        try a.h.run(.{ .computers = .{ .start = .{ .computer = RecordOfOne.id } } });
        var buf: [160]u8 = undefined;
        try a.line("mark", .{ .outside_fact = .recorder }, try std.fmt.bufPrint(&buf, "mark=\"count_open\";count={{\"id\":9,\"source\":{{\"outside\":\"disk_tap\"}}}};process=7;source_version={s}", .{version}));
        try a.checkpoint();
        try a.line("gap", .{ .outside_fact = .recorder }, RecordOfOne.mended);
        try a.checkpoint();
        if (stops) try a.h.run(.{ .computers = .{ .stop = .{ .computer = RecordOfOne.id } } });
        const facts = (try a.diff(1, 2, api.diff_gaps)).receipts_get.facts.constSlice();
        for (facts) |*f| {
            if (std.mem.indexOf(u8, f.text.slice(), "\"missing\":412") != null) break;
        } else {
            std.debug.print("a helper of version {s}, stopped after: {}: {d} gaps told, none of the lines lost\n", .{ version, stops, facts.len });
            return error.TestUnexpectedResult;
        }
    };
}

test "each checkpoint written again after lines were lost, and the next one, says that changes may be missing" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    try a.line("mark", .{ .outside_fact = .recorder }, "mark=\"count_open\";count={\"id\":9,\"source\":{\"outside\":\"disk_tap\"}};process=7;source_version=1");
    try a.checkpoint();
    try a.line("gap", .{ .outside_fact = .recorder }, RecordOfOne.mended);
    for (2..6) |id| {
        var buf: [96]u8 = undefined;
        const again = if (id < 4) ";written_again=true" else "";
        try a.line("computer_checkpoint", engineSource(a.e), try std.fmt.bufPrint(&buf, "checkpoint={d};parent={d};taken=true;label=null{s}", .{ id, id - 1, again }));
    }
    // The files changed until the engine stopped, after checkpoint 3 too.
    for ([_][3]u64{ .{ 1, 2, 1 }, .{ 2, 3, 1 }, .{ 3, 4, 1 }, .{ 4, 5, 0 }, .{ 1, 5, 1 } }) |c| {
        var told: u64 = 0;
        for ((try a.diff(c[0], c[1], api.diff_gaps)).receipts_get.facts.constSlice()) |*f| {
            told += @intFromBool(std.mem.indexOf(u8, f.text.slice(), "\"missing\":412") != null);
        }
        std.testing.expectEqual(c[2], told) catch |err| {
            std.debug.print("from {d} to {d}\n", .{ c[0], c[1] });
            return err;
        };
    }
}

test "a diff across a checkpoint whose line is lost says of no file that it was removed, and its receipt says what is missing" {
    var a: RecordOfOne = undefined;
    try a.open();
    defer a.close();
    try a.line("mark", .{ .outside_fact = .recorder }, "mark=\"count_open\";count={\"id\":9,\"source\":{\"outside\":\"disk_tap\"}};process=7;source_version=2");
    try a.checkpoint();
    try a.line("file_change", .{ .outside_fact = .disk_tap }, "count={\"id\":9,\"n\":1};op=\"create\";path=\"/project/a.js\";size=3;since=1");
    try a.checkpoint();
    // Checkpoints 3 to 29 are among the lines lost; 30 and 31 were written again.
    try a.line("gap", .{ .outside_fact = .recorder }, RecordOfOne.mended);
    try a.line("computer_checkpoint", engineSource(a.e), "checkpoint=30;parent=29;taken=true;label=null");
    try a.line("computer_checkpoint", engineSource(a.e), "checkpoint=31;parent=30;taken=true;label=null");
    // The way from 2 to 31 is not in the record: it is refused, as the receipt of it is.
    try std.testing.expectError(error.Damaged, a.e.checkpointDiff(&.{ .computer = RecordOfOne.id, .from = @fromBackingInt(2), .to = @fromBackingInt(31), .after = null }));
    // Its receipt says which checkpoint it comes after, and begins where the record says that lines
    // are missing.
    {
        const how = try a.e.answerFor(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(30) } } }, api.version);
        try expectReply(how);
        const r = &a.e.reply.read.receipts_get;
        try std.testing.expectEqual(29, @backingInt(r.summary.from.?));
        try std.testing.expect(r.summary.started_ns <= r.summary.ended_ns);
        try std.testing.expectEqual(1, r.facts.len);
        try std.testing.expect(std.mem.indexOf(u8, r.facts.items[0].text.slice(), "\"missing\":412") != null);
        try expectReply(try a.e.answerFor(&.{ .receipts = .{ .list = .{ .computer = RecordOfOne.id, .since_ns = null, .until_ns = null, .after = null } } }, api.version));
        const rows = a.e.reply.read.receipts_list.rows.constSlice();
        try std.testing.expectEqual(4, rows.len);
        try std.testing.expectEqual(null, rows[0].from);
        try std.testing.expectEqual(29, @backingInt(rows[2].from.?));
        try std.testing.expectEqual(30, @backingInt(rows[3].from.?));
        const text = switch (try a.e.answerFor(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(30) }, .format = .markdown, .include_record = false, .include_diffs = false, .dest_path = null } } }, api.version)) {
            .chunks => |ch| ch.bytes,
            .reply, .snapshot => return error.TestUnexpectedResult,
        };
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "- From checkpoint 29, whose line the record lost\n") != null);
    }
    // One that does not cross what is missing is as it was.
    _ = try a.diff(30, 31, null);
    _ = try a.diff(1, 2, null);
}

test "a removal of an extension sent again leaves the one imported since" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    const h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.sink = .{};
    e.conns = @splat(.{});
    e.let_go = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    e.registry = .init(gpa);
    defer e.registry.deinit();
    e.store_refused = null;
    e.registry.store = .{ .io = std.testing.io, .dir = tmp.dir };
    const q = try gpa.create(api.ExtensionImport);
    defer gpa.destroy(q);
    q.* = .{ .manifest = try api.ManifestBytes.init(store_test_manifest) };
    _ = try e.extensionImport(q);
    try std.testing.expect(e.registry.find("acme") != null);

    const acme = try api.ExtensionId.init("acme");
    const body = try gpa.create([api.body_size_max]u8);
    defer gpa.destroy(body);
    const request: api.Request = .{ .history = e.rt.state().history, .call = .{ .extensions = .{ .remove = .{ .id = acme } } } };
    const bytes = try api.encodeToBuffer(api.Request, &request, body);
    const msg: socket.Message = .{ .header = HostCalls.header(.request, h.session, h.number, bytes), .body = bytes };
    // Its caller is gone before the answer.
    var gone: Conn = .{};
    try e.extensionRemove(&gone, &msg, request.history, &acme);
    try std.testing.expect(e.reply.call == .accepted);
    try std.testing.expect(e.registry.find("acme") == null);
    // Someone imports it again, and then the first caller sends its removal again.
    _ = try e.extensionImport(q);
    try e.extensionRemove(&gone, &msg, request.history, &acme);
    try std.testing.expect(e.reply.call == .accepted);
    try std.testing.expect(e.registry.find("acme") != null);
    // A removal of its own takes that one out too.
    const later: socket.Message = .{ .header = HostCalls.header(.request, h.session, h.number + 1, bytes), .body = bytes };
    try e.extensionRemove(&gone, &later, request.history, &acme);
    try std.testing.expect(e.reply.call == .accepted);
    try std.testing.expect(e.registry.find("acme") == null);
}

test "a removal of an extension is refused, and not said to be of none, while the imports cannot be read" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    const h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.sink = .{};
    e.let_go = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.registry = .init(gpa);
    defer e.registry.deinit();
    const acme = try api.ExtensionId.init("acme");
    var gone: Conn = .{};
    for ([_]?[]const u8{ "AccessDenied", null }, [_]api.ErrorCode{ .write_failed, .unknown_extension }) |refused, code| {
        e.store_refused = refused;
        const msg: socket.Message = .{ .header = HostCalls.header(.request, h.session, h.number, ""), .body = "" };
        try e.extensionRemove(&gone, &msg, e.rt.state().history, &acme);
        try std.testing.expectEqual(code, e.reply.call.refused);
    }
}

test "a report too long for a page of the record is said missing, and hides nothing that comes after it" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var records: record_server.Server = .{ .gpa = gpa, .target = e.recordTarget(), .listen_fd = -1, .io_timeout_ns = 0, .idle_timeout_ns = 0 };
    e.records = &records;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    // As short as the helper takes them, and six times as long as the record writes them.
    var fields: std.Io.Writer.Allocating = .init(gpa);
    defer fields.deinit();
    try fields.writer.writeAll("{\"op\":\"exec\",\"pid\":7,\"pser\":7,\"thread\":false,\"argv\":[\"");
    for (0..12_000) |_| try fields.writer.writeByte(0x7f);
    try fields.writer.writeAll("\"]}");
    const cs = Engine.recordCounts(e, 1).?;
    const boundary: recorder.counts.Origin = .{ .outside_fact = .boundary };
    const kernel: recorder.counts.Origin = .{ .inside_report = .kernel_ring };
    try cs.hello(boundary, 9, 1, null, 0);
    try cs.hello(kernel, 9, 1, null, 0);
    try cs.line(boundary, 1, 1, "host_reached", "{\"host\":\"before.org\"}", 0);
    try cs.line(kernel, 2, 1, "process", fields.written(), 0);
    try cs.line(kernel, 2, 2, "process", "{\"op\":\"exit\",\"pid\":7}", 0);
    try cs.line(boundary, 1, 2, "host_reached", "{\"host\":\"after.org\",\"denied\":true}", 0);
    e.records.flushCounts(1, 0);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var after: ?u64 = null;
    while (true) {
        try expectReply(try e.answerFor(&.{ .record = .{ .query = .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = after } } }, api.version));
        const page = switch (e.reply.read) {
            .record_query => |*page| page,
            else => return error.TestUnexpectedResult,
        };
        try text.appendSlice(gpa, page.lines.slice());
        after = page.next_seq orelse break;
    }
    for ([_][]const u8{ "before.org", "after.org", "\"op\":\"exit\"", "\"kind\":\"gap\"" }) |said| {
        try std.testing.expect(std.mem.indexOf(u8, text.items, said) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, text.items, "\"op\":\"exec\"") == null);
}

test "HIGH-1: receiptExport pins parent_fd against parent symlink swap into data dir for file and bundle exports" {
    const gpa = std.testing.allocator;
    const c = std.c;
    var rnd: [8]u8 = undefined;
    try sys.randomBytes(&rnd);
    var raw_root_buf: sys.PathBuf = undefined;
    const raw_root = try sys.pathZ(&raw_root_buf, "/tmp/ravine-high1-{x}", .{std.mem.readInt(u64, &rnd, .little)});
    try sys.mkdirExclusive(raw_root);
    defer sys.removeTreeQuiet(gpa, raw_root, 8);
    var real_buf: [sys.path_max]u8 = undefined;
    const root_slice = try sys.realpath(raw_root, &real_buf);
    var root_buf: sys.PathBuf = undefined;
    const root = try sys.pathZ(&root_buf, "{s}", .{root_slice});

    var data_buf: sys.PathBuf = undefined;
    const data_dir = try sys.pathZ(&data_buf, "{s}/data", .{root});
    try sys.mkdirExclusive(data_dir);
    var ext_dir_buf: sys.PathBuf = undefined;
    const ext_dir = try sys.pathZ(&ext_dir_buf, "{s}/extensions", .{data_dir});
    try sys.mkdirExclusive(ext_dir);

    const SwapHook = struct {
        vtable: sys.Sys.VTable,
        armed: bool = false,
        fired: bool = false,
        parent: [:0]const u8 = "",
        moved: [:0]const u8 = "",
        target: [:0]const u8 = "",

        fn ops(self: *@This()) sys.Sys {
            return .{ .ctx = self, .vtable = &self.vtable };
        }

        fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!sys.Fd {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.armed and !self.fired and std.mem.indexOf(u8, path, "/record/") != null) {
                self.fired = true;
                _ = c.rename(self.parent.ptr, self.moved.ptr);
                _ = c.symlink(self.target.ptr, self.parent.ptr);
            }
            return sys.real.open(path, mode);
        }
    };

    var hook: SwapHook = .{ .vtable = sys.real.vtable.* };
    hook.vtable.open = SwapHook.open;
    const ops = hook.ops();

    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.ops = &ops;
    e.now_ns = 0;
    e.accept_paused_until = null;
    e.indexes = .empty;
    e.opinion_places = .empty;
    e.block_cache = .{};
    e.kept_diffs = @splat(null);
    e.asking = null;
    e.diff_turns = 0;
    e.preview_ports = .{};
    e.opts = .{ .data = data_dir, .driver = test_mock.driver(), .ops = &ops };
    e.reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(e.reply);
    try e.rt.open(gpa, &ops, .{ .data = data_dir, .segment_size_max = 700 });
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
    }
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    var h: HostCalls = .{ .e = e, .setup_gpa = gpa, .session = @backingInt(sink.answered.?.registered) };
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("cp1") } } });

    var seal_buf: sys.PathBuf = undefined;
    const seal_path = try sys.pathZ(&seal_buf, "{s}/engine/seal.key", .{data_dir});
    const seal_before = try sys.readFileAlloc(gpa, seal_path, 4096);
    defer gpa.free(seal_before);

    // Direct destination inside data dir and symlink destinations are refused.
    try std.testing.expectEqual(api.ErrorCode.not_allowed, switch (try e.receiptExport(&.{
        .target = .{ .by_id = @fromBackingInt(1) },
        .format = .markdown,
        .include_record = false,
        .include_diffs = false,
        .dest_path = try api.Path.init(seal_path),
    })) {
        .reply => e.reply.read.refused,
        else => return error.TestUnexpectedResult,
    });
    var slink_buf: sys.PathBuf = undefined;
    const slink = try sys.pathZ(&slink_buf, "{s}/link-to-data", .{root});
    try std.testing.expectEqual(@as(c_int, 0), c.symlink(data_dir.ptr, slink.ptr));
    var slink_dest_buf: sys.PathBuf = undefined;
    const slink_dest = try sys.pathZ(&slink_dest_buf, "{s}/out.md", .{slink});
    try std.testing.expectEqual(api.ErrorCode.not_allowed, switch (try e.receiptExport(&.{
        .target = .{ .by_id = @fromBackingInt(1) },
        .format = .markdown,
        .include_record = false,
        .include_diffs = false,
        .dest_path = try api.Path.init(slink_dest),
    })) {
        .reply => e.reply.read.refused,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqual(api.ErrorCode.not_allowed, switch (try e.receiptExport(&.{
        .target = .{ .by_id = @fromBackingInt(1) },
        .format = .markdown,
        .include_record = false,
        .include_diffs = false,
        .dest_path = try api.Path.init(slink),
    })) {
        .reply => e.reply.read.refused,
        else => return error.TestUnexpectedResult,
    });

    // Subcase A: markdown export with parent directory swapped to symlink -> <data>/engine.
    var pmd_buf: sys.PathBuf = undefined;
    const pmd = try sys.pathZ(&pmd_buf, "{s}/parent-md", .{root});
    var mmd_buf: sys.PathBuf = undefined;
    const mmd = try sys.pathZ(&mmd_buf, "{s}/moved-md", .{root});
    var eng_buf: sys.PathBuf = undefined;
    const eng_dir = try sys.pathZ(&eng_buf, "{s}/engine", .{data_dir});
    try sys.mkdirExclusive(pmd);
    var md_dest_buf: sys.PathBuf = undefined;
    const md_dest = try sys.pathZ(&md_dest_buf, "{s}/seal.key", .{pmd});
    hook.armed = true;
    hook.fired = false;
    hook.parent = pmd;
    hook.moved = mmd;
    hook.target = eng_dir;
    e.dropIndexes();
    try expectReply(try e.receiptExport(&.{
        .target = .{ .by_id = @fromBackingInt(1) },
        .format = .markdown,
        .include_record = false,
        .include_diffs = false,
        .dest_path = try api.Path.init(md_dest),
    }));
    try std.testing.expect(hook.fired);
    hook.armed = false;

    const seal_after = try sys.readFileAlloc(gpa, seal_path, 4096);
    defer gpa.free(seal_after);
    try std.testing.expectEqualSlices(u8, seal_before, seal_after);
    var written_md_buf: sys.PathBuf = undefined;
    const written_md = try sys.readFileAlloc(gpa, try sys.pathZ(&written_md_buf, "{s}/seal.key", .{mmd}), 65536);
    defer gpa.free(written_md);
    try std.testing.expect(std.mem.indexOf(u8, written_md, "# Receipt 1") != null);

    // Subcase B: bundle export with parent directory swapped to symlink -> <data>.
    var pb_buf: sys.PathBuf = undefined;
    const pb = try sys.pathZ(&pb_buf, "{s}/parent-bundle", .{root});
    var mb_buf: sys.PathBuf = undefined;
    const mb = try sys.pathZ(&mb_buf, "{s}/moved-bundle", .{root});
    try sys.mkdirExclusive(pb);
    var b_dest_buf: sys.PathBuf = undefined;
    const b_dest = try sys.pathZ(&b_dest_buf, "{s}/extensions", .{pb});
    hook.armed = true;
    hook.fired = false;
    hook.parent = pb;
    hook.moved = mb;
    hook.target = data_dir;
    e.dropIndexes();
    try expectReply(try e.receiptExport(&.{
        .target = .{ .by_id = @fromBackingInt(1) },
        .format = .bundle,
        .include_record = false,
        .include_diffs = false,
        .dest_path = try api.Path.init(b_dest),
    }));
    try std.testing.expect(hook.fired);
    hook.armed = false;

    // <data>/extensions must still be empty, and the bundle must be in moved-bundle/extensions.
    const ext_entries = try sys.listDir(gpa, ext_dir);
    defer sys.freeNames(gpa, ext_entries);
    try std.testing.expectEqual(@as(usize, 0), ext_entries.len);
    var mb_md_buf: sys.PathBuf = undefined;
    const mb_md = try sys.readFileAlloc(gpa, try sys.pathZ(&mb_md_buf, "{s}/extensions/receipt.md", .{mb}), 65536);
    defer gpa.free(mb_md);
    try std.testing.expect(std.mem.indexOf(u8, mb_md, "# Receipt 1") != null);
}

test "MEDIUM-4: Engine.extensionImport refuses inline panels with BiDi/invisible spoofing in lookups or labels" {
    const gpa = std.testing.allocator;
    var e: Engine = undefined;
    e.registry = .init(gpa);
    defer e.registry.deinit();
    e.store_refused = null;
    e.reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(e.reply);
    const q = try gpa.create(api.ExtensionImport);
    defer gpa.destroy(q);

    const bad_lookup =
        \\{"v":1,"kind":"declarative","id":"bidi-lookup","name":"Bidi Lookup",
        \\ "panels":[{"id":"p","title":"P","where":"traffic",
        \\  "lookups":{"t":{"k":{"label":"\u202eDENIED\u202c"}}},
        \\  "widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}}]}]}]}
    ;
    q.* = .{ .manifest = try api.ManifestBytes.init(bad_lookup) };
    _ = try e.extensionImport(q);
    switch (e.reply.read.extensions_import) {
        .refused => |r| try std.testing.expectEqual(api.ErrorCode.manifest_refused, r.code),
        .imported => return error.TestUnexpectedResult,
    }
    try std.testing.expect(e.registry.find("bidi-lookup") == null);

    const bad_label =
        \\{"v":1,"kind":"declarative","id":"bidi-label","name":"Bidi Label",
        \\ "panels":[{"id":"p","title":"P","where":"traffic",
        \\  "widgets":[{"kind":"summary","items":[{"label":"a\u202eb","value":{"op":"count"}}]}]}]}
    ;
    q.* = .{ .manifest = try api.ManifestBytes.init(bad_label) };
    _ = try e.extensionImport(q);
    switch (e.reply.read.extensions_import) {
        .refused => |r| try std.testing.expectEqual(api.ErrorCode.manifest_refused, r.code),
        .imported => return error.TestUnexpectedResult,
    }
    try std.testing.expect(e.registry.find("bidi-label") == null);
}
