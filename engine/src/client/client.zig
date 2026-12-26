//! The client of the engine (`engine-client`), in Zig: the app links it through its C interface
//! and the `ravine` command uses it as it is. It speaks the protocol of `protocol/api.zig` on the
//! engine's socket.
//!
//! A mutating call carries its session and the next number. When the connection drops before the
//! reply, the client connects again and sends the same call with the same number: the engine,
//! which keeps sessions in its saved state, answers with the first reply and does nothing twice
//! (`call-ids`), even across a restart. A client is pinned to the history of the engine it opened
//! on: once the engine is rebuilt with another history, none of its calls or reads is carried out
//! there, and every one fails with `HistoryChanged` until it is closed. A follower holds the state
//! the engine had at one event number and applies the events after it, a whole input at a time,
//! so it never holds a state the engine never had (`numbered-events`): it is the core's own
//! follower, the one the simulator holds to that, fed from the socket. The root of the `client`
//! module.
//!
//! The engine is on this machine, behind the socket of its data directory, or on another one the
//! user reaches over ssh (`reaching-a-host`): then each connection is an ssh session that runs
//! `ravine engine relay` there, one end of a socket pair as its standard input and output, and
//! the same frames go over the other end. No port is opened and no socket file is forwarded.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;
const remote = io.remote;
const host_words = io.hosts;

pub const Projection = core.projection.Projection;

fn mapDecodeError(err: api.DecodeError) error{ProtocolViolation} {
    return switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => error.ProtocolViolation,
    };
}

/// Reads a message's body, as `kind` expects. A body that does not read is one the protocol does
/// not allow.
fn decode(comptime kind: api.Kind, msg: *const socket.Message, out: *api.Body(kind)) error{ProtocolViolation}!void {
    socket.decodeBody(kind, msg, out) catch |err| return mapDecodeError(err);
}

fn refuseToError(code: api.ErrorCode) Error {
    return if (std.meta.eql(code, api.ErrorCode.version_unsupported))
        error.VersionUnsupported
    else
        error.ProtocolViolation;
}

fn decodeVersioned(comptime kind: api.Kind, version: u16, msg: *const socket.Message, out: *api.Body(kind)) error{ProtocolViolation}!void {
    const decodeV8, const decodeV9 = switch (kind) {
        .reply => .{ api.decodeReplyBodyV8, api.decodeReplyBodyV9 },
        .events => .{ api.decodeEventsV8, api.decodeEventsV9 },
        .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .resync, .error_msg, .stop_engine => @compileError("no decoder of an older version"),
    };
    if (version != 8 and version != 9) return decode(kind, msg, out);
    if (!std.meta.eql(msg.header.kind, kind)) return error.ProtocolViolation;
    (if (version == 8) decodeV8(msg.body, out) else decodeV9(msg.body, out)) catch |err| return mapDecodeError(err);
}

pub const Error = error{
    /// No engine answers on the socket.
    EngineUnreachable,
    /// The engine speaks no version this client speaks.
    VersionUnsupported,
    /// The engine sent something the protocol does not allow.
    ProtocolViolation,
    /// The call was sent and may or may not have been carried out: the connection dropped every
    /// time before its reply came, or the engine, when the call was sent again after a drop, had
    /// evicted its session or taken a later number of it. Its number is used for no other call:
    /// the next call goes in a new session.
    OutcomeUnknown,
    OutOfMemory,
    SocketPathTooLong,
    /// The socket's other end is not the user this client runs as: it is not this user's engine,
    /// and nothing is sent to it.
    Unauthenticated,
    /// The engine was rebuilt with a history other than the one this client opened on. Nothing
    /// of this client is carried out or read in that history, ever: the caller closes it, and a
    /// client opened again works in the new history.
    HistoryChanged,
};

/// A value, or the engine's named refusal.
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        refused: api.ErrorCode,
    };
}

pub const Options = struct {
    role: api.ClientRole = .command,
    /// How many times a call, a read or the register of a new session is sent again after the
    /// connection drops, and how many times a connection that fails to open is tried again.
    retries: u32 = 50,
    retry_delay_ms: u32 = 100,
    /// How long connecting again is tried at the most, whatever tries are left: none begins past it.
    /// Null for no limit but the tries.
    reconnect_ms: ?u32 = null,
    io_timeout_ms: u32 = 30_000,
    /// The user the engine must run as; this client's own when null.
    expected_uid: ?sys.Uid = null,
    /// The ssh that reaches an engine on another machine.
    ssh_path: [:0]const u8 = remote.ssh_default,
    /// How long that ssh may take to connect to the other machine, in seconds.
    ssh_connect_timeout_s: u16 = 10,
    /// How long an engine on another machine is silent before its follower asks it for a sign of life.
    /// It has `io_timeout_ms` to give one, as for any read.
    follow_quiet_ms: u32 = 30_000,
    /// Protocol versions offered in `Hello.versions`; null offers every version in
    /// `api.versions_read`.
    offered_versions: ?[]const u16 = null,
};

/// Where an engine is.
pub const Target = union(enum) {
    /// On this machine: its data directory, whose socket the client connects to.
    local: []const u8,
    /// On another machine, reached by `ravine engine relay` run there over ssh.
    ssh: Ssh,

    pub const Ssh = struct {
        /// What ssh is given to reach the machine: `host` or `user@host` (`io.hosts.validSshTarget`).
        target: []const u8,
        /// The engine's data directory there (`io.hosts.validRemoteData`); null for the default one.
        remote_data: ?[]const u8 = null,
        /// The `ravine` binary's absolute path there (`io.hosts.validRemoteData`); null runs bare `ravine`.
        remote_ravine: ?[]const u8 = null,
    };
};

/// A target as a client holds it, past the texts it was opened with.
const Route = union(enum) {
    local: struct { buf: sys.PathBuf, len: usize },
    ssh: struct {
        target: [host_words.target_max]u8,
        target_len: usize,
        data: [host_words.remote_data_max]u8,
        /// 0 for the default data directory of the other machine.
        data_len: usize,
        ravine: [host_words.remote_data_max]u8,
        /// 0 for bare `ravine` on PATH.
        ravine_len: usize,
    },

    /// Holds `target`. A target or a data directory that ssh or the other machine's shell would
    /// read as more than one word reaches no engine: `EngineUnreachable`, with nothing run.
    fn init(self: *Route, target: Target) Error!void {
        switch (target) {
            .local => |data| {
                self.* = .{ .local = .{ .buf = undefined, .len = 0 } };
                self.local.len = (try dataSocketPath(&self.local.buf, data)).len;
            },
            .ssh => |s| {
                if (!host_words.validSshTarget(s.target)) return error.EngineUnreachable;
                self.* = .{ .ssh = .{ .target = undefined, .target_len = s.target.len, .data = undefined, .data_len = 0, .ravine = undefined, .ravine_len = 0 } };
                @memcpy(self.ssh.target[0..s.target.len], s.target);
                if (s.remote_data) |d| {
                    if (!host_words.validRemoteData(d)) return error.EngineUnreachable;
                    @memcpy(self.ssh.data[0..d.len], d);
                    self.ssh.data_len = d.len;
                }
                if (s.remote_ravine) |p| {
                    if (!host_words.validRemoteData(p)) return error.EngineUnreachable;
                    @memcpy(self.ssh.ravine[0..p.len], p);
                    self.ssh.ravine_len = p.len;
                }
            },
        }
    }

    /// The engine's socket on this machine; empty for an engine on another.
    fn path(self: *const Route) []const u8 {
        return switch (self.*) {
            .local => |*l| l.buf[0..l.len],
            .ssh => "",
        };
    }
};

/// One connection to the engine, after its handshake.
const Conn = struct {
    fd: sys.Fd = -1,
    buf: *socket.FrameBuf,
    history: api.HistoryId = @fromBackingInt(0),
    last_event: api.EventSeq = @fromBackingInt(0),
    /// The nonce the engine's welcome gave: every message after it echoes it.
    nonce: [api.nonce_size]u8 = @splat(0),
    /// The protocol version negotiated with the engine during `hello`.
    negotiated_version: u16 = api.version,
    /// The ssh session the connection goes through, for an engine on another machine.
    session: ?remote.Pid = null,
    /// Guards `fd` and `session` against `cancel` from another thread, and `cancelled`.
    fd_mutex: sys.Mutex = .{},
    cancelled: bool = false,

    /// Closes the connection. Its ssh session, if it has one, is ended and its exit taken, so
    /// that none is left behind, running or as a zombie.
    fn close(c: *Conn) void {
        const session = blk: {
            c.fd_mutex.lock();
            defer c.fd_mutex.unlock();
            if (c.fd >= 0) sys.close(c.fd);
            c.fd = -1;
            const pid = c.session;
            c.session = null;
            break :blk pid;
        };
        if (session) |pid| remote.reap(pid);
    }

    fn isCancelled(c: *Conn) bool {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        return c.cancelled;
    }

    /// Waits `ms` before the next try to connect, and less once the connection is cancelled: a
    /// client being closed waits for no engine. It sleeps in slices, and sees a cancel within one.
    fn pause(c: *Conn, ms: u32) void {
        const slice_ms = 5;
        var waited: u32 = 0;
        while (waited < ms and !c.isCancelled()) {
            const slice = @min(slice_ms, ms - waited);
            sys.sleepMs(slice);
            waited += slice;
        }
    }

    /// Wakes whatever waits on the connection, from any thread, and keeps it from opening again.
    fn cancel(c: *Conn) void {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        c.cancelled = true;
        if (c.fd >= 0) _ = std.c.shutdown(c.fd, std.c.SHUT.RDWR);
    }

    /// The one version the engine of v0.1.0-preview.1 reads in a header.
    const preview1_version: u16 = 9;

    /// The words `ravine engine relay` is run with on the other machine.
    fn relayCommand(buf: *[5][]const u8, ravine: []const u8, data: []const u8) []const []const u8 {
        buf[0..3].* = .{ if (ravine.len == 0) "ravine" else ravine, "engine", "relay" };
        if (data.len == 0) return buf[0..3];
        buf[3] = "--data";
        buf[4] = data;
        return buf[0..5];
    }

    fn open(c: *Conn, route: *const Route, opts: Options) Error!void {
        c.close();
        // A cancelled connection never reaches the engine again, not even to connect. A cancel
        // that comes during the connect is seen below, under the lock.
        if (c.isCancelled()) return error.EngineUnreachable;
        var session: ?remote.Pid = null;
        const fd = switch (route.*) {
            .local => |*l| socket.connectTimeout(l.buf[0..l.len], opts.io_timeout_ms) catch |err| switch (err) {
                error.SocketPathTooLong => return error.SocketPathTooLong,
                error.EngineUnreachable => return error.EngineUnreachable,
            },
            .ssh => |*s| blk: {
                var words: [5][]const u8 = undefined;
                const started = remote.spawn(opts.ssh_path, s.target[0..s.target_len], relayCommand(&words, s.ravine[0..s.ravine_len], s.data[0..s.data_len]), opts.ssh_connect_timeout_s) catch |err| switch (err) {
                    error.BadWord, error.SpawnFailed => return error.EngineUnreachable,
                };
                session = started.pid;
                break :blk started.fd;
            },
        };
        const taken = blk: {
            c.fd_mutex.lock();
            defer c.fd_mutex.unlock();
            if (c.cancelled) break :blk false;
            c.fd = fd;
            c.session = session;
            break :blk true;
        };
        if (!taken) {
            sys.close(fd);
            if (session) |pid| remote.reap(pid);
            return error.EngineUnreachable;
        }
        errdefer c.close();
        errdefer std.crypto.secureZero(u8, c.buf);
        switch (route.*) {
            // The engine is checked, from the kernel, before one byte is sent to it.
            .local => if (!socket.peerIs(c.fd, opts.expected_uid orelse sys.geteuid())) return error.Unauthenticated,
            // The other end is this client's own ssh. Who the engine is, ssh settled: it signed
            // in to the other machine with the user's key, and the relay there checks the engine
            // it connects to as a client on that machine does.
            .ssh => {},
        }
        const timeout_ms = opts.io_timeout_ms;
        socket.setTimeouts(c.fd, timeout_ms);
        const offered = opts.offered_versions orelse &api.versions_read;
        var hello: api.Hello = .{ .versions = .{}, .role = opts.role };
        var highest_offered: u16 = 0;
        for (offered) |v| {
            hello.versions.append(v) catch |err| switch (err) {
                error.Full => return error.ProtocolViolation,
            };
            if (v > highest_offered) highest_offered = v;
        }
        // The version of the hello's header says nothing of what is offered: an engine chooses
        // from the list. Those built since take any there; that of v0.1.0-preview.1 reads no
        // header but version 9's, and refuses any other before it reads the list.
        const hello_header_ver: u16 = if (std.mem.indexOfScalar(u16, offered, preview1_version) != null)
            preview1_version
        else if (highest_offered > 0) highest_offered else api.version;
        socket.sendMessageVersioned(c.fd, c.buf, hello_header_ver, .hello, 0, 0, &socket.no_nonce, &hello) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        switch (route.*) {
            .local => {},
            .ssh => if (!remote.passGreeting(c.fd, &api.magic, timeout_ms)) return error.EngineUnreachable,
        }
        var count: u64 = 0;
        switch (socket.readFrame(c.fd, c.buf, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .welcome => {
                    var w: api.Welcome = undefined;
                    try decode(.welcome, &msg, &w);
                    if (msg.header.version != w.version) return error.VersionUnsupported;
                    if (std.mem.indexOfScalar(u16, offered, w.version) == null) return error.VersionUnsupported;
                    if (std.mem.indexOfScalar(u16, &api.versions_read, w.version) == null) return error.VersionUnsupported;
                    c.negotiated_version = w.version;
                    c.history = w.history;
                    c.last_event = w.last_event;
                    c.nonce = w.nonce;
                },
                .error_msg => {
                    var e: api.ErrorMsg = undefined;
                    try decode(.error_msg, &msg, &e);
                    // Only a version the engine does not speak is refused before the welcome.
                    if (std.meta.eql(e.code, api.ErrorCode.version_unsupported)) return error.VersionUnsupported;
                    return error.ProtocolViolation;
                },
                .hello, .register, .registered, .request, .reply, .read, .state, .follow, .events, .resync, .stop_engine => return error.ProtocolViolation,
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => |code| return refuseToError(code),
        }
    }
};

fn dataSocketPath(buf: *sys.PathBuf, data: []const u8) Error![]const u8 {
    const p = sys.pathZ(buf, "{s}/run/engine.sock", .{std.mem.trimEnd(u8, data, "/")}) catch |err| switch (err) {
        error.NameTooLong => return error.SocketPathTooLong,
    };
    if (p.len > socket.path_len_max) return error.SocketPathTooLong;
    return p;
}

/// The reading half of a client: a connection to the engine, pinned to the history it opened on,
/// that reads and never opens a session. A read takes none of the sessions the engine holds, so
/// it evicts no caller's session and leaves no event in the engine's record. The `ravine` command
/// reads through one; a `Client` holds one for its own reads and the connection of its calls.
pub const ReadClient = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    route: Route,
    conn: Conn,
    /// The history the client opened on: the only one it ever reads in, and the one a `Client`'s
    /// sessions belong to. Set by `connect`, never changed.
    pinned: api.HistoryId,
    /// The engine was found in another history: every read, and every call of the `Client` that
    /// holds this, fails with `HistoryChanged`.
    history_changed: bool = false,
    /// Reusable reply decode buffer, allocated lazily on first single-reply read (or eagerly by
    /// `Client.openAt` so mutating calls never fail for want of memory after the engine took them).
    reply: ?*api.ReplyBody = null,

    /// Connects to the engine whose data is at `data`, and opens no session.
    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*ReadClient {
        return openAt(gpa, .{ .local = data }, opts);
    }

    /// Connects to the engine of another machine through `ravine engine relay` run there over
    /// ssh, and opens no session.
    pub fn connectSsh(gpa: std.mem.Allocator, ssh_target: []const u8, remote_data_dir: ?[]const u8, opts: Options) Error!*ReadClient {
        return openAt(gpa, .{ .ssh = .{ .target = ssh_target, .remote_data = remote_data_dir } }, opts);
    }

    /// Connects to the engine at `target`, and opens no session.
    pub fn openAt(gpa: std.mem.Allocator, target: Target, opts: Options) Error!*ReadClient {
        const self = try gpa.create(ReadClient);
        errdefer gpa.destroy(self);
        try self.init(gpa, target, opts);
        errdefer self.deinit();
        try self.connect();
        return self;
    }

    pub fn close(self: *ReadClient) void {
        const gpa = self.gpa;
        self.deinit();
        gpa.destroy(self);
    }

    /// Sets the client up and holds its connection's buffer, without connecting.
    fn init(self: *ReadClient, gpa: std.mem.Allocator, target: Target, opts: Options) Error!void {
        self.gpa = gpa;
        self.opts = opts;
        self.history_changed = false;
        self.pinned = @fromBackingInt(0);
        self.reply = null;
        try self.route.init(target);
        self.conn = .{ .buf = try gpa.create(socket.FrameBuf) };
    }

    /// Connects, and pins the client to the history the engine welcomes it with.
    fn connect(self: *ReadClient) Error!void {
        try self.conn.open(&self.route, self.opts);
        self.pinned = self.conn.history;
    }

    fn deinit(self: *ReadClient) void {
        self.conn.close();
        if (self.reply) |r| {
            std.crypto.secureZero(u8, std.mem.asBytes(r));
            self.gpa.destroy(r);
            self.reply = null;
        }
        std.crypto.secureZero(u8, self.conn.buf);
        self.gpa.destroy(self.conn.buf);
    }

    fn ensureReply(self: *ReadClient) error{OutOfMemory}!*api.ReplyBody {
        return ensureReplySlot(self.gpa, &self.reply);
    }

    /// Wakes a read waiting on the engine in another thread, and keeps the client from
    /// connecting again: for closing it while a read runs.
    pub fn cancel(self: *ReadClient) void {
        self.conn.cancel();
    }

    /// The engine's socket on this machine; empty for an engine reached over ssh.
    pub fn path(self: *const ReadClient) []const u8 {
        return self.route.path();
    }

    /// The history the client opened on: the only one it ever works in.
    pub fn history(self: *const ReadClient) api.HistoryId {
        return self.pinned;
    }

    /// The protocol version negotiated with the engine on the current connection.
    pub fn negotiatedVersion(self: *const ReadClient) u16 {
        return self.conn.negotiated_version;
    }

    /// Finds the engine in another history than the client's: the connection goes, and every
    /// later read, and call of a `Client`, fails at once.
    fn historyChanged(self: *ReadClient) Error {
        self.conn.close();
        self.history_changed = true;
        return error.HistoryChanged;
    }

    /// Opens the connection again after it dropped. An engine rebuilt since, with a history of
    /// its own, may name other rows by the same ids: the client works in it no more, and says so
    /// with `HistoryChanged`.
    fn reconnect(self: *ReadClient) Error!void {
        const until: ?socket.Deadline = if (self.opts.reconnect_ms) |ms| socket.Deadline.afterMs(ms) catch null else null;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (self.conn.open(&self.route, self.opts)) |_| break else |err| switch (err) {
                // A client cancelled by a close never connects again: it stops trying at once.
                error.EngineUnreachable => if (attempt >= self.opts.retries or self.conn.isCancelled() or (until != null and until.?.expired())) return error.EngineUnreachable,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
            // A close on another thread ends the wait, and the client connects no more.
            self.conn.pause(self.opts.retry_delay_ms);
            if (self.conn.isCancelled()) return error.EngineUnreachable;
        }
        if (self.conn.history != self.pinned) return self.historyChanged();
    }

    /// Shared retry loop for pinned read-channel operations.
    fn retryPinned(self: *ReadClient, comptime T: type, once_only: bool, op: anytype) Error!T {
        if (self.history_changed) return error.HistoryChanged;
        var sent = false;
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (once_only and sent) return error.OutcomeUnknown;
            if (self.conn.fd < 0) try self.reconnect();
            if (op.run(self, &sent)) |r| return r else |err| switch (err) {
                error.EngineUnreachable => {
                    self.conn.close();
                    continue;
                },
                error.OutOfMemory, error.ProtocolViolation, error.VersionUnsupported => {
                    self.conn.close();
                    return err;
                },
                error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
        }
        return if (once_only and sent) error.OutcomeUnknown else error.EngineUnreachable;
    }

    fn readWith(self: *ReadClient, writes_files: bool, allows_preview_key: bool, encoder: anytype) Error!BorrowedAnswer {
        const Op = struct {
            enc: @TypeOf(encoder),
            allows_preview_key: bool,
            fn run(op: @This(), rc: *ReadClient, sent: *bool) Error!BorrowedAnswer {
                const body = op.enc.encode(rc.pinned, rc.conn.buf[api.header_size..]) catch |err| switch (err) {
                    error.NoSpace => return error.ProtocolViolation,
                };
                return readBodyOn(rc.gpa, &rc.conn, &rc.reply, body.len, sent, op.allows_preview_key);
            }
        };
        return self.retryPinned(BorrowedAnswer, writes_files, Op{ .enc = encoder, .allows_preview_key = allows_preview_key });
    }

    fn expectReplyBorrowed(self: *ReadClient, ans: BorrowedAnswer) Error!*api.ReadReply {
        return switch (ans) {
            .reply => |r| r,
            .bytes => |b| {
                self.gpa.free(b);
                return error.ProtocolViolation;
            },
        };
    }

    fn cloneBorrowed(self: *ReadClient, ans: BorrowedAnswer) Error!Answer {
        return switch (ans) {
            .bytes => |b| .{ .bytes = b },
            .reply => |r| {
                defer wipeReadReplyPreviewKey(r);
                const moved = try self.gpa.create(api.ReadReply);
                @memcpy(std.mem.asBytes(moved), std.mem.asBytes(r));
                return .{ .reply = moved };
            },
        };
    }

    /// Carries out a read, borrowing any single-reply payload from `self.reply` until the next
    /// read, call, or close on this client.
    pub fn readBorrowed(self: *ReadClient, c: *const api.ReadCall) Error!BorrowedAnswer {
        const Enc = struct {
            call: *const api.ReadCall,
            fn encode(e: @This(), history_id: api.HistoryId, out: []u8) api.EncodeError![]u8 {
                return api.encodeRead(history_id, e.call, out);
            }
        };
        return self.readWith(writesFiles(c), isPreviewKeyRead(c), Enc{ .call = c });
    }

    /// Carries out a typed read action without materializing a 64 KiB `api.ReadCall`, borrowing
    /// any single-reply payload from `self.reply`.
    pub fn readActionBorrowed(
        self: *ReadClient,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!BorrowedAnswer {
        const Payload = api.ReadActionPayload(group, action);
        const Enc = struct {
            p: *const Payload,
            fn encode(e: @This(), history_id: api.HistoryId, out: []u8) api.EncodeError![]u8 {
                return api.encodeReadAction(history_id, group, action, e.p, out);
            }
        };
        return self.readWith(writesFilesAction(group, action, payload), comptime isPreviewKeyAction(group, action), Enc{ .p = payload });
    }

    /// Carries out a typed read action and returns its borrowed single reply.
    pub fn readActionReplyBorrowed(
        self: *ReadClient,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!*api.ReadReply {
        return self.expectReplyBorrowed(try self.readActionBorrowed(group, action, payload));
    }

    /// Carries out an `extensions.import` read directly from raw `manifest` bytes without
    /// materializing a 64 KiB `ManifestBytes` or `ReadCall`.
    pub fn readExtensionImportBorrowed(self: *ReadClient, manifest: []const u8) (Error || error{TooLong})!*api.ReadReply {
        if (manifest.len > api.ManifestBytes.capacity) return error.TooLong;
        const Enc = struct {
            bytes: []const u8,
            fn encode(e: @This(), history_id: api.HistoryId, out: []u8) api.EncodeError![]u8 {
                return api.encodeReadExtensionImport(history_id, e.bytes, out) catch |err| switch (err) {
                    error.NoSpace, error.TooLong => return error.NoSpace,
                };
            }
        };
        return self.expectReplyBorrowed(try self.readWith(true, false, Enc{ .bytes = manifest }));
    }

    /// Carries out a typed read action, returning an owned `Answer`.
    pub fn readAction(
        self: *ReadClient,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!Answer {
        return self.cloneBorrowed(try self.readActionBorrowed(group, action, payload));
    }

    /// Carries out a read. A read is sent again after a drop, but for an export the engine
    /// writes to a file: whether it was written is then unknown, and the caller decides.
    pub fn read(self: *ReadClient, c: *const api.ReadCall) Error!Answer {
        return self.cloneBorrowed(try self.readBorrowed(c));
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *ReadClient, c: *const api.ReadCall) Error!*api.ReadReply {
        const r = try self.expectReplyBorrowed(try self.readBorrowed(c));
        defer wipeReadReplyPreviewKey(r);
        const moved = try self.gpa.create(api.ReadReply);
        // Copied byte for byte: an assignment would go through the stack in a debug build.
        @memcpy(std.mem.asBytes(moved), std.mem.asBytes(r));
        return moved;
    }

    /// The whole state the clients see, as of the engine's last flushed input.
    pub fn snapshot(self: *ReadClient) Error!Result(*Projection) {
        const got = try self.readActionBorrowed(.engine, .snapshot, &{});
        return snapshotFromBorrowed(self.gpa, self.conn.negotiated_version, got);
    }

    /// Asks the engine process to stop cleanly (`quitting-the-mac-app`). Pinned to `self.pinned`:
    /// a rebuilt engine refuses with `session_evicted`, latching `HistoryChanged`. Never resent
    /// after the frame was written whole, so a post-send drop yields `OutcomeUnknown`.
    pub fn stopEngine(self: *ReadClient, force: bool, app_managed_only: bool) Error!api.EngineStopReply {
        const Op = struct {
            force: bool,
            app_managed_only: bool,
            fn run(op: @This(), rc: *ReadClient, sent: *bool) Error!api.EngineStopReply {
                return stopEngineOn(rc.gpa, &rc.conn, &rc.reply, rc.pinned, op.force, op.app_managed_only, sent);
            }
        };
        const reply = try self.retryPinned(api.EngineStopReply, true, Op{ .force = force, .app_managed_only = app_managed_only });
        return switch (reply) {
            .stopping => reply,
            .refused => |code| if (std.meta.eql(code, api.ErrorCode.session_evicted)) self.historyChanged() else reply,
        };
    }
};

// A read client carries out no call: it has no session, and offers nothing that would open one
// or send a call in it. `@hasDecl` sees public declarations; the tests that count the sessions a
// read client registers, none, see the rest.
comptime {
    if (@hasField(ReadClient, "session")) @compileError("a read client carries out no call");
    for ([_][]const u8{ "call", "callReply", "send", "sendReply", "encodeRequest", "register", "newSession" }) |name| {
        if (@hasDecl(ReadClient, name)) @compileError("a read client carries out no call");
    }
}

pub const Client = struct {
    /// The reading half: the connection, the history the client opened on, and its latch.
    reads: ReadClient,
    session: api.SessionId,
    next_number: u64,
    /// Whether the last call's outcome is unknown: its number is not used again.
    unresolved: bool = false,
    /// How many times the last call was written whole to the engine.
    last_sends: u32 = 0,
    /// Whether the engine took the last call's number: false for a refusal made before the core.
    number_taken: bool = true,
    scratch: *[api.body_size_max]u8,
    /// Where a call is sealed to be validated before it is sent: off the stack, which is only
    /// 512 KiB on a thread an app starts.
    check: *Check,

    /// Connects to the engine whose data is at `data`, and opens a session.
    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Client {
        return openAt(gpa, .{ .local = data }, opts);
    }

    /// Connects to the engine of another machine, and opens a session: ssh runs `ravine engine
    /// relay` on `ssh_target`, for the data directory `remote_data_dir` or the default one
    /// there, and the protocol goes through it as it does on the engine's own socket. Every
    /// connection the client makes again is a session of its own, and each is ended, its exit
    /// taken, when it drops and when the client is closed.
    pub fn connectSsh(gpa: std.mem.Allocator, ssh_target: []const u8, remote_data_dir: ?[]const u8, opts: Options) Error!*Client {
        return openAt(gpa, .{ .ssh = .{ .target = ssh_target, .remote_data = remote_data_dir } }, opts);
    }

    /// Connects to the engine at `target`, and opens a session.
    pub fn openAt(gpa: std.mem.Allocator, target: Target, opts: Options) Error!*Client {
        const self = try createAt(gpa, target, opts);
        errdefer self.close();
        try self.connect();
        return self;
    }

    /// A client that has not connected yet. `cancel` reaches it from here on: a cancel before or
    /// during `connect` ends it at once.
    pub fn createAt(gpa: std.mem.Allocator, target: Target, opts: Options) Error!*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        try self.reads.init(gpa, target, opts);
        errdefer self.reads.deinit();
        // Hold the reply decode buffer from the start so a call the engine took never fails for
        // want of memory before its reply is read.
        _ = try self.reads.ensureReply();
        self.scratch = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(self.scratch);
        self.check = try gpa.create(Check);
        errdefer gpa.destroy(self.check);
        self.next_number = 1;
        self.unresolved = false;
        self.last_sends = 0;
        self.number_taken = true;
        return self;
    }

    /// Connects, pins the client to the history the engine is in, and opens a session.
    pub fn connect(self: *Client) Error!void {
        try self.reads.connect();
        try self.register();
    }

    pub fn close(self: *Client) void {
        const gpa = self.reads.gpa;
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, std.mem.asBytes(self.check));
        gpa.destroy(self.check);
        gpa.destroy(self.scratch);
        self.reads.deinit();
        gpa.destroy(self);
    }

    /// Wakes a call waiting on the engine in another thread, and keeps the client from
    /// connecting again: for closing it while a call runs.
    pub fn cancel(self: *Client) void {
        self.reads.cancel();
    }

    pub fn path(self: *const Client) []const u8 {
        return self.reads.path();
    }

    /// The history the client opened on: the only one it ever works in.
    pub fn history(self: *const Client) api.HistoryId {
        return self.reads.history();
    }

    /// The protocol version negotiated with the engine on the current connection.
    pub fn negotiatedVersion(self: *const Client) u16 {
        return self.reads.negotiatedVersion();
    }

    /// Asks the engine process to stop cleanly (`quitting-the-mac-app`).
    pub fn stopEngine(self: *Client, force: bool, app_managed_only: bool) Error!api.EngineStopReply {
        return self.reads.stopEngine(force, app_managed_only);
    }

    /// Opens a session on the connection, which is of the history the client opened on. A
    /// connection whose register fails is closed: an answer may still come on it, and it is not
    /// used again.
    fn register(self: *Client) Error!void {
        const conn = &self.reads.conn;
        errdefer conn.close();
        errdefer std.crypto.secureZero(u8, conn.buf);
        if (conn.history != self.reads.pinned) return self.reads.historyChanged();
        socket.sendRawVersioned(conn.fd, conn.buf, conn.negotiated_version, .register, 0, 0, &conn.nonce, 0) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        var count: u64 = 0;
        switch (socket.readFrameVersioned(conn.fd, conn.buf, conn.negotiated_version, &count)) {
            .message => |msg| {
                var r: api.Registered = undefined;
                try decode(.registered, &msg, &r);
                self.session = r.session;
                self.next_number = 1;
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => |code| return refuseToError(code),
        }
    }

    /// Encodes `c` as the body of a request of this session: the call and the history the
    /// session belongs to. The engine refuses a session of another history, so a call sent
    /// again into a rebuilt engine is never carried out there.
    pub fn encodeRequest(self: *Client, c: *const api.MutationCall) Error![]u8 {
        const secret = isSecretCall(c);
        defer if (secret) scrubStack();
        return encodeRequestInto(self.scratch, self.reads.pinned, c) catch |err| switch (err) {
            // A request fits in a frame: the protocol checks it when compiling.
            error.NoSpace => return error.ProtocolViolation,
        };
    }

    /// The refusal the engine's validation gives `c`, found here without sending it and without
    /// taking a number of the session: `invalid_input` or `invalid_host`. Null when validation
    /// takes it. The encoded call, which can hold a secret's value, is wiped before it returns.
    pub fn refusedBeforeSending(self: *Client, c: *const api.MutationCall) ?api.ErrorCode {
        const secret = isSecretCall(c);
        // Looking for the value in the name and the hosts leaves it on the stack too: the stack
        // is wiped on every way out, a refusal found there included.
        defer if (secret) scrubStack();
        if (secret and secretInMeta(c)) return .invalid_input;
        const body = encodeRequestInto(self.scratch, self.reads.pinned, c) catch |err| switch (err) {
            error.NoSpace => {
                if (secret) std.crypto.secureZero(u8, self.scratch);
                return .invalid_input;
            },
        };
        defer std.crypto.secureZero(u8, body);
        // Validation reads the session and the number only to see that they are not zero.
        return refusedLocally(body, 1, 1, self.check);
    }

    /// The reply to a mutating call, borrowing an accepted payload from `self.reads.reply` until
    /// the next call, read, or `close` on this client so callers on small stacks do not copy
    /// `api.Reply` by value.
    pub const CallReply = union(enum) {
        accepted: *const api.Accepted,
        refused: api.ErrorCode,

        fn isRefused(self: CallReply, code: api.ErrorCode) bool {
            return switch (self) {
                .accepted => false,
                .refused => |got| std.meta.eql(got, code),
            };
        }
    };

    /// Carries out a mutating call and returns its reply without copying `api.Reply` onto the
    /// stack. Encodes once, validates in place before sending, and wipes only the bytes written.
    pub fn callReply(self: *Client, c: *const api.MutationCall) Error!CallReply {
        if (self.reads.history_changed) return error.HistoryChanged;
        const secret = isSecretCall(c);
        defer if (secret) scrubStack();
        if (secret and secretInMeta(c)) return .{ .refused = .invalid_input };
        const body = encodeRequestInto(self.scratch, self.reads.pinned, c) catch |err| switch (err) {
            error.NoSpace => {
                if (secret) std.crypto.secureZero(u8, self.scratch);
                return .{ .refused = .invalid_input };
            },
        };
        defer std.crypto.secureZero(u8, body);
        if (refusedLocally(body, 1, 1, self.check)) |code| return .{ .refused = code };
        // A number whose outcome is unknown is never used for another call: the next call goes
        // in a session of its own.
        if (self.unresolved) try self.newSession();
        var reply = self.sendReply(body, self.next_number) catch |err| {
            self.noteUnresolved(err);
            return err;
        };
        // A session the engine evicted before it read this call: the call was not carried out,
        // and is sent once in a new session using the already-encoded `body` in `self.scratch`.
        if (self.last_sends == 1 and reply.isRefused(.session_evicted)) {
            self.unresolved = true;
            try self.newSession();
            reply = self.sendReply(body, self.next_number) catch |err| {
                self.noteUnresolved(err);
                return err;
            };
        }
        // A session the engine evicted, or of which it took a later number, is used no more,
        // and the number goes to no other call. A call sent more than once may have been carried
        // out when it was first sent, and the engine cannot give that first reply: the outcome is
        // unknown, never a refusal.
        if (reply.isRefused(.session_evicted) or reply.isRefused(.number_too_low)) {
            self.unresolved = true;
            if (self.last_sends > 1) return error.OutcomeUnknown;
            return reply;
        }
        if (self.number_taken) self.next_number += 1;
        return reply;
    }

    /// Carries out a mutating call. A call that validation refuses is refused here, before it is
    /// sent, so that it takes no number of the session.
    pub fn call(self: *Client, c: *const api.MutationCall) Error!api.Reply {
        return switch (try self.callReply(c)) {
            .accepted => |a| .{ .accepted = a.* },
            .refused => |code| .{ .refused = code },
        };
    }

    /// Opens a new session, on a new connection if the last one dropped: always in the history
    /// the client opened on. A connection that looks open may be one the engine closed while it
    /// sat idle: its register fails, and is sent again on a new connection, as a call is after a
    /// drop. A new connection to an engine of another history registers nothing, and is never
    /// tried again.
    fn newSession(self: *Client) Error!void {
        if (self.reads.history_changed) return error.HistoryChanged;
        const conn = &self.reads.conn;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const was_open = conn.fd >= 0;
            if (!was_open) try self.reads.reconnect();
            if (self.register()) |_| break else |err| switch (err) {
                // `register` closed the connection: the next turn opens a new one, unless the
                // client is being closed.
                error.EngineUnreachable => if (attempt >= self.reads.opts.retries or conn.isCancelled()) return err,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
            // A connection left idle that the engine closed is opened again at once. A new one
            // that drops too is an engine that welcomes and then fails: it is waited for, as a
            // connect that fails is, and a close on another thread ends the wait.
            if (attempt > 0 or !was_open) {
                conn.pause(self.reads.opts.retry_delay_ms);
                if (conn.isCancelled()) return error.EngineUnreachable;
            }
        }
        self.unresolved = false;
    }

    /// Sends the request `body` with `number`, and sends it again after every drop of the
    /// connection, until its reply comes. With no reply, `OutcomeUnknown` once a try wrote it
    /// whole, and `EngineUnreachable` when none did.
    pub fn send(self: *Client, body: []const u8, number: u64) Error!api.Reply {
        return switch (try self.sendReply(body, number)) {
            .accepted => |a| .{ .accepted = a.* },
            .refused => |code| .{ .refused = code },
        };
    }

    /// Sends the request `body` with `number`, borrowing an accepted payload from `self.reply`
    /// without copying `api.Reply` onto the stack.
    fn sendReply(self: *Client, body: []const u8, number: u64) Error!CallReply {
        if (self.reads.history_changed) return error.HistoryChanged;
        const conn = &self.reads.conn;
        // A send that fails may leave the rest of a frame, or a frame of no call, on the
        // connection, where the next register, call or read would take it for its own: the
        // connection goes.
        errdefer conn.close();
        var attempt: u32 = 0;
        // The frame bytes in the connection's buffer hold the call (maybe a secret's value): wipe
        // the exact bytes written however sending ends. On any error wipe the whole buffer too so
        // an unexpected or truncated reply holding a preview key cannot linger in `conn.buf`.
        defer std.crypto.secureZero(u8, conn.buf[api.header_size..][0..body.len]);
        errdefer std.crypto.secureZero(u8, conn.buf);
        self.last_sends = 0;
        while (attempt <= self.reads.opts.retries) : (attempt += 1) {
            if (conn.fd < 0) self.reads.reconnect() catch |err| switch (err) {
                // Sent whole before, the call may have been carried out. Never sent whole, the
                // engine never read it as a request: it was not.
                error.EngineUnreachable => return if (self.last_sends > 0) error.OutcomeUnknown else error.EngineUnreachable,
                // The call is never carried out in the new history, where its ids may name other
                // rows. Sent before, it may have been carried out in the old one before the
                // rebuild: its outcome is unknown. Never sent, it was not.
                error.HistoryChanged => return if (self.last_sends > 0) error.OutcomeUnknown else error.HistoryChanged,
                // What the engine now at the socket is, another version, another user's, or one
                // that breaks the protocol, says nothing of the engine that read the call whole
                // and went away: that one may have carried it out.
                error.VersionUnsupported, error.ProtocolViolation, error.Unauthenticated => |e| return if (self.last_sends > 0) error.OutcomeUnknown else e,
                error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => |e| return e,
            };
            @memcpy(conn.buf[api.header_size..][0..body.len], body);
            // A write that fails left at most part of the frame, which the engine never reads as
            // a request: only a whole frame written counts as sent.
            socket.sendRawVersioned(conn.fd, conn.buf, conn.negotiated_version, .request, @backingInt(self.session), number, &conn.nonce, body.len) catch |err| switch (err) {
                error.SendFailed => {
                    conn.close();
                    continue;
                },
            };
            self.last_sends += 1;
            std.crypto.secureZero(u8, conn.buf[api.header_size..][0..body.len]);
            var count: u64 = 0;
            switch (socket.readFrameVersioned(conn.fd, conn.buf, conn.negotiated_version, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .reply => {
                        defer if (holdsPreviewKey(msg.body)) std.crypto.secureZero(u8, msg.body);
                        if (holdsPreviewKey(msg.body)) return error.ProtocolViolation;
                        // The number 0 is a refusal made before the core: the number is not
                        // taken, and the next call uses it.
                        if (msg.header.number != number and msg.header.number != 0) return error.ProtocolViolation;
                        const r = try self.reads.ensureReply();
                        errdefer std.crypto.secureZero(u8, std.mem.asBytes(r));
                        try decodeVersioned(.reply, conn.negotiated_version, &msg, r);
                        const reply = switch (api.tagOf(api.ReplyBody, r)) {
                            .call => api.caseOf(api.ReplyBody, "call", r),
                            .read, .stop_engine => return error.ProtocolViolation,
                        };
                        self.number_taken = msg.header.number != 0;
                        return switch (api.tagOf(api.Reply, reply)) {
                            .accepted => blk: {
                                if (!self.number_taken) return error.ProtocolViolation;
                                break :blk .{ .accepted = api.constCaseOf(api.Reply, "accepted", reply) };
                            },
                            .refused => .{ .refused = api.constCaseOf(api.Reply, "refused", reply).* },
                        };
                    },
                    .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => return error.ProtocolViolation,
                },
                .closed, .bad => {
                    std.crypto.secureZero(u8, conn.buf);
                    conn.close();
                    continue;
                },
                .refuse => |code| return refuseToError(code),
            }
        }
        // Every try ended: the call is unknown only if one of them wrote it whole.
        return if (self.last_sends > 0) error.OutcomeUnknown else error.EngineUnreachable;
    }

    /// Carries out a read, as `ReadClient.read` does, on the client's connection.
    pub fn read(self: *Client, c: *const api.ReadCall) Error!Answer {
        return self.reads.read(c);
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *Client, c: *const api.ReadCall) Error!*api.ReadReply {
        return self.reads.readReply(c);
    }

    /// Carries out a typed read action, borrowing any single reply from `self.reads.reply`.
    pub fn readActionBorrowed(
        self: *Client,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!BorrowedAnswer {
        return self.reads.readActionBorrowed(group, action, payload);
    }

    /// Carries out a typed read action and returns its borrowed single reply.
    pub fn readActionReplyBorrowed(
        self: *Client,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!*api.ReadReply {
        return self.reads.readActionReplyBorrowed(group, action, payload);
    }

    /// Carries out an `extensions.import` read directly from raw `manifest` bytes.
    pub fn readExtensionImportBorrowed(self: *Client, manifest: []const u8) (Error || error{TooLong})!*api.ReadReply {
        return self.reads.readExtensionImportBorrowed(manifest);
    }

    /// Carries out a typed read action, returning an owned `Answer`.
    pub fn readAction(
        self: *Client,
        comptime group: std.meta.Tag(api.ReadCall),
        comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
        payload: *const api.ReadActionPayload(group, action),
    ) Error!Answer {
        return self.reads.readAction(group, action, payload);
    }

    /// A call whose outcome is unknown leaves its number unresolved: the next call goes in a
    /// session of its own. Whatever the failure, once the request left whole, the engine may
    /// have carried it out under that number.
    fn noteUnresolved(self: *Client, err: Error) void {
        switch (err) {
            error.OutcomeUnknown => self.unresolved = true,
            // A failure before the request left leaves the number to the next call.
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => {
                if (self.last_sends > 0) self.unresolved = true;
            },
            // The request never left (`send` says `OutcomeUnknown` for one that did), and a client
            // in another history sends nothing again.
            error.HistoryChanged => {},
        }
    }

    /// The whole state the clients see, as of the engine's last flushed input.
    pub fn snapshot(self: *Client) Error!Result(*Projection) {
        return self.reads.snapshot();
    }
};

/// What a read brings back: one reply, or the bytes of an answer sent in several messages (the
/// whole state, or an export's text), put together.
pub const Answer = union(enum) {
    reply: *api.ReadReply,
    bytes: []u8,

    pub fn deinit(self: Answer, gpa: std.mem.Allocator) void {
        switch (self) {
            .reply => |r| {
                wipeReadReplyPreviewKey(r);
                gpa.destroy(r);
            },
            .bytes => |b| gpa.free(b),
        }
    }
};

/// A read result whose `.reply` borrows the client's reusable reply buffer (valid until the next
/// read, call, or close) while `.bytes` is an owned slice.
pub const BorrowedAnswer = union(enum) {
    reply: *api.ReadReply,
    bytes: []u8,

    pub fn deinit(self: BorrowedAnswer, gpa: std.mem.Allocator) void {
        switch (self) {
            .reply => |r| wipeReadReplyPreviewKey(r),
            .bytes => |b| gpa.free(b),
        }
    }
};

fn snapshotFromBorrowed(gpa: std.mem.Allocator, version: u16, got: BorrowedAnswer) Error!Result(*Projection) {
    defer got.deinit(gpa);
    switch (got) {
        // The whole state comes in `state` messages, never as the answer to another read.
        .reply => |r| return .{ .refused = refusalOf(r) orelse return error.ProtocolViolation },
        .bytes => |bytes| {
            const out = try gpa.create(Projection);
            errdefer gpa.destroy(out);
            (if (version == 8)
                core.codec.decodeProjectionV8(bytes, out)
            else if (version == 9)
                core.codec.decodeProjectionV9(bytes, out)
            else
                api.decodeAll(Projection, bytes, out)) catch |err| return mapDecodeError(err);
            // A state that does not hold together is not one the engine was ever in.
            if (!core.invariants.projectionHolds(out)) return error.ProtocolViolation;
            return .{ .ok = out };
        },
    }
}

fn writesFilesAction(
    comptime group: std.meta.Tag(api.ReadCall),
    comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
    payload: *const api.ReadActionPayload(group, action),
) bool {
    return switch (group) {
        .receipts => switch (action) {
            .@"export" => payload.dest_path != null,
            .list, .get => false,
        },
        .extensions => switch (action) {
            .import => true,
            .list, .inspect => false,
        },
        .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .record, .panels => false,
    };
}

/// Whether the engine keeps something of the read `c`, which it would then do again were `c`
/// sent again after a drop. Each case is read apart (`api.tagOf`, `api.constCaseOf`): a switch on
/// the call would copy it, the size of its largest case, onto the stack in a debug build.
fn writesFiles(c: *const api.ReadCall) bool {
    return switch (api.tagOf(api.ReadCall, c)) {
        .receipts => {
            const r = api.constCaseOf(api.ReadCall, "receipts", c);
            return switch (api.tagOf(api.ReceiptsRead, r)) {
                // An export to a file writes the file.
                .@"export" => api.constCaseOf(api.ReceiptsRead, "export", r).dest_path != null,
                .list, .get => false,
            };
        },
        // An import keeps the manifest in the engine's store: sent again after a drop, it would
        // be refused as one already made.
        .extensions => switch (api.tagOf(api.ExtensionsRead, api.constCaseOf(api.ReadCall, "extensions", c))) {
            .import => true,
            .list, .inspect => false,
        },
        .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .record, .panels => false,
    };
}

fn isSecretCall(c: *const api.MutationCall) bool {
    return switch (api.tagOf(api.MutationCall, c)) {
        .secrets => true,
        .computers, .network, .checkpoints, .links, .ports, .extensions => false,
    };
}

/// Whether a `secrets.add` names its own value in its name or its hosts, or has no value: the
/// engine refuses it, before its name and hosts are written down. Never inlined, so its frame
/// lies below its caller's, where `scrubStack` writes.
noinline fn secretInMeta(c: *const api.MutationCall) bool {
    switch (c.*) {
        .secrets => |*s| switch (s.*) {
            .add => |*a| {
                const value = a.value.slice();
                if (value.len == 0) return true;
                if (std.mem.indexOf(u8, a.name.slice(), value) != null) return true;
                for (a.allowed_hosts.constSlice()) |*h| {
                    if (std.mem.indexOf(u8, h.slice(), value) != null) return true;
                }
                return false;
            },
            .attach, .detach, .delete => return false,
        },
        .computers, .network, .checkpoints, .links, .ports, .extensions => return false,
    }
}

/// Encodes an `api.Request` of `history` and `c` into `buf`, as `api.encode` writes one: its
/// fields in order, each from where it is. The call, which can hold a secret's value, is never
/// copied into a `Request` to be encoded.
noinline fn encodeRequestInto(buf: []u8, history: api.HistoryId, c: *const api.MutationCall) api.EncodeError![]u8 {
    comptime {
        const fields = @typeInfo(api.Request).@"struct".field_names;
        if (fields.len != 2 or !std.mem.eql(u8, fields[0], "history") or !std.mem.eql(u8, fields[1], "call")) {
            @compileError("a request is its history, then its call");
        }
    }
    var w: api.BufferWriter = .{ .buf = buf };
    try api.encode(&w, api.HistoryId, &history);
    try api.encode(&w, api.MutationCall, c);
    return w.written();
}

/// How many bytes of the stack `scrubStack` writes over: more than encoding and validating a call
/// take, including debug-build stack frames for `api.Request` and `input.validate`.
const scrub_size = 64 * 1024;

/// Writes zeros over the stack below its caller's frame, where encoding or validating a call ran.
/// Copying a secret's value into the encoding passes it through the stack in a debug build, and
/// validating it computes its digest in frames of the standard library: both leave it there, and
/// no later frame of the call is sure to write over it.
noinline fn scrubStack() void {
    var area: [scrub_size]u8 = undefined;
    std.crypto.secureZero(u8, &area);
}

/// What validating a call before it is sent works in: its sealed body, and the call decoded.
const Check = struct {
    sealed: [api.body_size_max]u8,
    request: api.Request,
};

/// The refusal the engine's validation gives the request `body`, found before sending it.
noinline fn refusedLocally(body: []const u8, session: u64, number: u64, check: *Check) ?api.ErrorCode {
    const header: api.Header = .{
        .version = api.version,
        .kind = .request,
        .body_size = @intCast(body.len),
        .body_crc = io.crc32c.of(body),
        .session = session,
        .number = number,
    };
    // Validation reads the call as the engine seals it; the key only changes the digest.
    const key: [32]u8 = @splat(0);
    // `seal` wipes the decoded request; wipe only the sealed slice written into `check.sealed`.
    var sealed_len: usize = @min(check.sealed.len, body.len + 64);
    defer std.crypto.secureZero(u8, check.sealed[0..sealed_len]);
    const sealed = api.seal(&key, header, body, &check.sealed, &check.request, 0) catch |err| switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .invalid_input,
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .invalid_input,
        error.NoSpace => return .invalid_input,
    };
    sealed_len = sealed.body.len;
    const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header, .sealed = sealed.body } };
    _ = input.validate(&raw) catch |err| switch (err) {
        error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return input.refusal(err),
    };
    return null;
}

const ChunkStream = enum {
    state,
    receipts_export,
    extensions_list,
    extensions_inspect,
    panels_list,
    panels_show,
};

const SliceChunk = struct { index: u16, count: u16, bytes: []const u8 };

comptime {
    const sc = @typeInfo(api.StateChunk).@"struct".field_names;
    if (sc.len != 5 or !std.mem.eql(u8, sc[0], "history") or !std.mem.eql(u8, sc[1], "event_seq") or
        !std.mem.eql(u8, sc[2], "index") or !std.mem.eql(u8, sc[3], "count") or !std.mem.eql(u8, sc[4], "bytes"))
    {
        @compileError("StateChunk wire layout changed");
    }
    const ch = @typeInfo(api.Chunk).@"struct".field_names;
    if (ch.len != 3 or !std.mem.eql(u8, ch[0], "index") or !std.mem.eql(u8, ch[1], "count") or !std.mem.eql(u8, ch[2], "bytes")) {
        @compileError("Chunk wire layout changed");
    }
}

fn ensureReplySlot(gpa: std.mem.Allocator, slot: *?*api.ReplyBody) error{OutOfMemory}!*api.ReplyBody {
    if (slot.*) |r| return r;
    const r = try gpa.create(api.ReplyBody);
    slot.* = r;
    return r;
}

fn decodeChunkTail(r: *api.Reader) error{ProtocolViolation}!SliceChunk {
    const index = r.int(u16) catch |err| return mapDecodeError(err);
    const count = r.int(u16) catch |err| return mapDecodeError(err);
    const len = r.int(u16) catch |err| return mapDecodeError(err);
    if (len > api.ChunkBytes.capacity) return error.ProtocolViolation;
    const bytes = r.take(len) catch |err| return mapDecodeError(err);
    r.finish() catch |err| return mapDecodeError(err);
    return .{ .index = index, .count = count, .bytes = bytes };
}

fn decodeStateChunkSlice(body: []const u8) error{ProtocolViolation}!SliceChunk {
    var r: api.Reader = .{ .bytes = body };
    _ = r.int(u128) catch |err| return mapDecodeError(err);
    _ = r.int(u64) catch |err| return mapDecodeError(err);
    return decodeChunkTail(&r);
}

const ReplyChunk = struct { stream: ChunkStream, chunk: SliceChunk };

/// Parses a chunked `.reply` directly out of `body` without allocating or decoding `api.ReplyBody`.
/// Returns `null` when the reply is a single non-chunked `ReadReply`.
fn decodeReplyChunkSlice(body: []const u8) error{ProtocolViolation}!?ReplyChunk {
    var r: api.Reader = .{ .bytes = body };
    const top = std.enums.fromInt(std.meta.Tag(api.ReplyBody), r.int(u8) catch |err| return mapDecodeError(err)) orelse return error.ProtocolViolation;
    switch (top) {
        .read => {},
        .call, .stop_engine => return error.ProtocolViolation,
    }
    const rtag = std.enums.fromInt(std.meta.Tag(api.ReadReply), r.int(u8) catch |err| return mapDecodeError(err)) orelse return error.ProtocolViolation;
    const stream: ChunkStream = switch (rtag) {
        .receipts_export => blk: {
            const etag = std.enums.fromInt(std.meta.Tag(api.ExportResult), r.int(u8) catch |err| return mapDecodeError(err)) orelse return error.ProtocolViolation;
            switch (etag) {
                .text => break :blk .receipts_export,
                .written => return null,
            }
        },
        .extensions_list => .extensions_list,
        .extensions_inspect => .extensions_inspect,
        .panels_list => .panels_list,
        .panels_show => .panels_show,
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => return null,
        .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .ports_preview_key => return null,
        .record_query, .record_browse, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .extensions_import, .refused => return null,
    };
    return .{ .stream = stream, .chunk = try decodeChunkTail(&r) };
}

/// Whether `body`, of a `.reply`, answers a read of a preview's key.
fn holdsPreviewKey(body: []const u8) bool {
    var r: api.Reader = .{ .bytes = body };
    const top = std.enums.fromInt(std.meta.Tag(api.ReplyBody), r.int(u8) catch return false) orelse return false;
    switch (top) {
        .read => {},
        .call, .stop_engine => return false,
    }
    const read = std.enums.fromInt(std.meta.Tag(api.ReadReply), r.int(u8) catch return false) orelse return false;
    return switch (read) {
        .ports_preview_key => true,
        .refused, .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_browse, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export, .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => false,
    };
}

fn wipeReadReplyPreviewKey(rr: *api.ReadReply) void {
    switch (api.tagOf(api.ReadReply, rr)) {
        .ports_preview_key => std.crypto.secureZero(u8, std.mem.asBytes(api.caseOf(api.ReadReply, "ports_preview_key", rr))),
        .refused, .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_browse, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export, .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => {},
    }
}

fn isPreviewKeyAction(
    comptime group: std.meta.Tag(api.ReadCall),
    comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
) bool {
    return switch (group) {
        .ports => switch (action) {
            .preview_key => true,
            .list => false,
        },
        .engine, .computers, .network, .secrets, .checkpoints, .links, .record, .receipts, .extensions, .panels => false,
    };
}

fn isPreviewKeyRead(c: *const api.ReadCall) bool {
    return switch (api.tagOf(api.ReadCall, c)) {
        .ports => switch (api.tagOf(api.PortsRead, api.constCaseOf(api.ReadCall, "ports", c))) {
            .preview_key => true,
            .list => false,
        },
        .engine, .computers, .network, .secrets, .checkpoints, .links, .record, .receipts, .extensions, .panels => false,
    };
}

fn appendChunk(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    stream: *?ChunkStream,
    expected: *u16,
    index: *u16,
    kind: ChunkStream,
    chunk: SliceChunk,
) Error!?[]u8 {
    if (chunk.index != index.*) return error.ProtocolViolation;
    if (index.* == 0) {
        stream.* = kind;
        expected.* = chunk.count;
    } else {
        const prev = stream.* orelse return error.ProtocolViolation;
        if (!std.meta.eql(prev, kind)) return error.ProtocolViolation;
    }
    if (chunk.count != expected.* or expected.* == 0) return error.ProtocolViolation;
    if (out.items.len + chunk.bytes.len > api.answer_size_max) return error.ProtocolViolation;
    if (index.* == 0 and expected.* == 1) return try gpa.dupe(u8, chunk.bytes);
    try out.appendSlice(gpa, chunk.bytes);
    index.* += 1;
    if (index.* == expected.*) return try out.toOwnedSlice(gpa);
    return null;
}

/// Sends an already-encoded `.read` body in `conn.buf[api.header_size..][0..body_len]` and reads
/// its answer. Single replies are decoded in place into `reply_slot.*`; chunked replies and `.state`
/// chunks are sliced directly from `conn.buf` without allocating `ReplyBody` or `StateChunk`.
/// The key of a preview is wiped from `conn.buf` once its reply is read. So is the whole buffer when
/// the read fails, since what it holds then may be part of one.
fn readBodyOn(
    gpa: std.mem.Allocator,
    conn: *Conn,
    reply_slot: *?*api.ReplyBody,
    body_len: usize,
    sent: ?*bool,
    allows_preview_key: bool,
) Error!BorrowedAnswer {
    socket.sendRawVersioned(conn.fd, conn.buf, conn.negotiated_version, .read, 0, 0, &conn.nonce, body_len) catch |err| switch (err) {
        error.SendFailed => return error.EngineUnreachable,
    };
    if (sent) |flag| flag.* = true;
    errdefer std.crypto.secureZero(u8, conn.buf);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var stream: ?ChunkStream = null;
    var expected: u16 = 0;
    var index: u16 = 0;
    while (true) {
        var count: u64 = 0;
        switch (socket.readFrameVersioned(conn.fd, conn.buf, conn.negotiated_version, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .reply => {
                    const has_key = holdsPreviewKey(msg.body);
                    defer if (has_key) std.crypto.secureZero(u8, msg.body);
                    if (has_key and !allows_preview_key) return error.ProtocolViolation;
                    if (try decodeReplyChunkSlice(msg.body)) |rc| {
                        if (try appendChunk(gpa, &out, &stream, &expected, &index, rc.stream, rc.chunk)) |done| {
                            return .{ .bytes = done };
                        }
                        continue;
                    }
                    if (index != 0) return error.ProtocolViolation;
                    const r = try ensureReplySlot(gpa, reply_slot);
                    errdefer std.crypto.secureZero(u8, std.mem.asBytes(r));
                    try decodeVersioned(.reply, conn.negotiated_version, &msg, r);
                    const rr = switch (api.tagOf(api.ReplyBody, r)) {
                        .read => api.caseOf(api.ReplyBody, "read", r),
                        .call, .stop_engine => return error.ProtocolViolation,
                    };
                    switch (api.tagOf(api.ReadReply, rr)) {
                        .ports_preview_key => {
                            std.crypto.secureZero(u8, conn.buf[api.header_size..][0..msg.body.len]);
                            if (!allows_preview_key) return error.ProtocolViolation;
                        },
                        .refused, .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_browse, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export, .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => {},
                    }
                    out.deinit(gpa);
                    return .{ .reply = rr };
                },
                .state => {
                    const chunk = try decodeStateChunkSlice(msg.body);
                    if (try appendChunk(gpa, &out, &stream, &expected, &index, .state, chunk)) |done| {
                        return .{ .bytes = done };
                    }
                },
                .hello, .welcome, .register, .registered, .request, .read, .follow, .events, .resync, .error_msg, .stop_engine => return error.ProtocolViolation,
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => |code| return refuseToError(code),
        }
    }
}

/// Sends a `stop_engine` request pinned to `history` on `conn`. Sets `sent.*` once the whole
/// frame has been written to the socket.
fn stopEngineOn(
    gpa: std.mem.Allocator,
    conn: *Conn,
    reply_slot: *?*api.ReplyBody,
    history: api.HistoryId,
    force: bool,
    app_managed_only: bool,
    sent: *bool,
) Error!api.EngineStopReply {
    const req: api.EngineStop = .{ .history = history, .force = force, .app_managed_only = app_managed_only };
    const body = api.encodeToBuffer(api.EngineStop, &req, conn.buf[api.header_size..]) catch |err| switch (err) {
        error.NoSpace => return error.ProtocolViolation,
    };
    socket.sendRawVersioned(conn.fd, conn.buf, conn.negotiated_version, .stop_engine, 0, 0, &conn.nonce, body.len) catch |err| switch (err) {
        error.SendFailed => return error.EngineUnreachable,
    };
    sent.* = true;
    errdefer std.crypto.secureZero(u8, conn.buf);
    var count: u64 = 0;
    return switch (socket.readFrameVersioned(conn.fd, conn.buf, conn.negotiated_version, &count)) {
        .message => |msg| switch (msg.header.kind) {
            .reply => {
                defer if (holdsPreviewKey(msg.body)) std.crypto.secureZero(u8, msg.body);
                if (holdsPreviewKey(msg.body)) return error.ProtocolViolation;
                const r = try ensureReplySlot(gpa, reply_slot);
                errdefer std.crypto.secureZero(u8, std.mem.asBytes(r));
                try decodeVersioned(.reply, conn.negotiated_version, &msg, r);
                return switch (api.tagOf(api.ReplyBody, r)) {
                    .stop_engine => api.caseOf(api.ReplyBody, "stop_engine", r).*,
                    .call, .read => error.ProtocolViolation,
                };
            },
            .error_msg => {
                var e: api.ErrorMsg = undefined;
                try decode(.error_msg, &msg, &e);
                if (std.meta.eql(e.code, api.ErrorCode.unauthenticated)) return error.Unauthenticated;
                if (std.meta.eql(e.code, api.ErrorCode.version_unsupported)) return error.VersionUnsupported;
                return error.ProtocolViolation;
            },
            .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .events, .resync, .stop_engine => error.ProtocolViolation,
        },
        .closed, .bad => error.EngineUnreachable,
        .refuse => |code| refuseToError(code),
    };
}

// ---------------------------------------------------------------------------------------------
// Reads answered a page at a time
// ---------------------------------------------------------------------------------------------

/// The most pages a read of a list's rows takes. Each page is also held to be a step past the one
/// before, so the pages end; this bounds an engine that would hand out pages for ever.
pub const pages_max = 1 << 16;

/// What a reply of the kind `tag` holds.
pub fn PageOf(comptime tag: std.meta.Tag(api.ReadReply)) type {
    switch (tag) {
        .refused => @compileError("a refusal is no answer to a read"),
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list => {},
        .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .ports_preview_key, .record_query, .record_browse, .record_head => {},
        .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => {},
        .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => {},
    }
    return @FieldType(api.ReadReply, @tagName(tag));
}

/// A reply read as the answer `tag` names: that answer, the engine's refusal, or another answer,
/// which answers no read that asked for `tag`.
pub fn ReplyAs(comptime tag: std.meta.Tag(api.ReadReply)) type {
    return union(enum) { answer: *PageOf(tag), refused: api.ErrorCode, other };
}

/// Reads the reply `r` as the answer `tag` names. Its case is read apart (`api.tagOf`), so a
/// reply, up to a frame's body, is never copied onto the stack.
pub fn replyAs(comptime tag: std.meta.Tag(api.ReadReply), r: *api.ReadReply) ReplyAs(tag) {
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => .{ .refused = api.caseOf(api.ReadReply, "refused", r).* },
        inline .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .ports_preview_key, .record_query, .record_browse, .record_head => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .extensions_list, .extensions_inspect, .extensions_import => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .panels_list, .panels_show => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
    };
}

/// The engine's refusal in the reply `r`, or null when it is an answer.
pub fn refusalOf(r: *api.ReadReply) ?api.ErrorCode {
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => api.caseOf(api.ReadReply, "refused", r).*,
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => null,
        .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .ports_preview_key, .record_query, .record_browse, .record_head, .record_verify => null,
        .record_opinions, .receipts_list, .receipts_get, .receipts_export, .extensions_list, .extensions_inspect, .extensions_import => null,
        .panels_list, .panels_show => null,
    };
}

/// The number a page's `next` stands for, whichever kind of id or position it is.
fn positionOf(next: anytype) u64 {
    return switch (@typeInfo(@TypeOf(next))) {
        .@"enum" => @backingInt(next),
        .int => next,
        .type, .void, .bool, .noreturn, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => @compileError("a page's next is an id or a position"),
        .undefined, .null, .optional, .error_union, .error_set, .@"union", .@"fn", .@"opaque", .frame => @compileError("a page's next is an id or a position"),
        .@"anyframe", .vector, .enum_literal, .spirv => @compileError("a page's next is an id or a position"),
    };
}

/// The group and the action of the read a reply of the kind `tag` answers: the reply is named
/// `<group>_<action>`.
fn readNameOf(comptime tag: std.meta.Tag(api.ReadReply)) struct { []const u8, []const u8 } {
    const name = @tagName(tag);
    const cut = comptime std.mem.indexOfScalar(u8, name, '_') orelse @compileError("no read answers " ++ name);
    return .{ name[0..cut], name[cut + 1 ..] };
}

/// Every page of a read answered a page at a time, in order: `secrets.list`, `checkpoints.list`,
/// `checkpoints.diff`, `links.list_pending` and `receipts.list`, from the first. Each page's
/// `next` goes into the read of the page after, and must be a step past the one before. The C
/// interface and the `ravine` command both read pages through it, so they hand out the same rows.
pub fn Pages(comptime tag: std.meta.Tag(api.ReadReply)) type {
    const names = comptime readNameOf(tag);
    const group_tag = comptime @field(std.meta.Tag(api.ReadCall), names[0]);
    const action_tag = comptime @field(std.meta.Tag(@FieldType(api.ReadCall, names[0])), names[1]);
    return struct {
        const Self = @This();
        pub const Page = PageOf(tag);
        pub const Row = @FieldType(Page, "rows").Item;
        /// What the read of the first page asks: its `after` is null. Each page's `next` goes
        /// into the `after` of the read of the page after.
        pub const Query = api.ReadActionPayload(group_tag, action_tag);

        reads: *ReadClient,
        query: Query,
        pages: usize = 0,
        last: ?u64 = null,
        ended: bool = false,

        /// The pages of `first`, which asks for the first page: its `after` is null.
        pub fn init(reads: *ReadClient, first: Query) Self {
            std.debug.assert(first.after == null);
            return .{ .reads = reads, .query = first };
        }

        pub fn deinit(_: *Self) void {}

        /// The next page, borrowed from `reads.reply` until the next call or `reads` operation;
        /// null after the last one. A refusal of the engine ends the pages. A reply that is not a
        /// page of this read, a page that does not move past the one before, or more than
        /// `pages_max` pages, is `ProtocolViolation`.
        pub fn next(self: *Self) Error!?Result(*const Page) {
            if (self.ended) return null;
            if (self.pages == pages_max) return error.ProtocolViolation;
            self.pages += 1;
            const r = try self.reads.readActionReplyBorrowed(group_tag, action_tag, &self.query);
            const page = switch (replyAs(tag, r)) {
                .answer => |p| p,
                .refused => |code| {
                    self.ended = true;
                    return .{ .refused = code };
                },
                .other => return error.ProtocolViolation,
            };
            if (page.next) |n| {
                // A page that does not move past the one before would be asked for again for ever.
                const position = positionOf(n);
                if (self.last) |before| {
                    if (position <= before) return error.ProtocolViolation;
                }
                self.last = position;
                self.query.after = n;
            } else self.ended = true;
            return .{ .ok = page };
        }
    };
}

/// What the record is missing of the diff `d` asks for (`api.diff_gaps`), borrowed as a page of
/// `Pages` is: facts of the kind `gap`, and how many more there are. Null from an engine from
/// before it was asked, which cannot say. Read before the diff's rows.
pub fn diffGaps(reads: *ReadClient, d: *const api.Diff) Error!Result(?*const api.Receipt) {
    var asked = d.*;
    asked.after = api.diff_gaps;
    const r = try reads.readActionReplyBorrowed(.checkpoints, .diff, &asked);
    switch (replyAs(.receipts_get, r)) {
        .answer => |gaps| return .{ .ok = gaps },
        .refused => |code| return .{ .refused = code },
        .other => {},
    }
    return switch (replyAs(.checkpoints_diff, r)) {
        .answer => .{ .ok = null },
        .refused, .other => error.ProtocolViolation,
    };
}

const LinePageKind = enum { record_query, record_opinions };

/// Line-paged reads (`record.query` and `record.opinions`), page after page, advancing the cursor
/// after each page until EOF or `limit` is reached. A record has no greatest size, so neither has
/// the number of pages (`pages_max` is for lists of rows): each page must go past the one before, and
/// hold a line, so a read with a limit ends within as many pages as lines.
pub fn LinePages(comptime kind: LinePageKind) type {
    const action: std.meta.Tag(api.RecordRead) = switch (kind) {
        .record_query => .query,
        .record_opinions => .opinions,
    };
    const reply_tag: std.meta.Tag(api.ReadReply) = switch (kind) {
        .record_query => .record_query,
        .record_opinions => .record_opinions,
    };
    const cursor_field = switch (kind) {
        .record_query => "after_seq",
        .record_opinions => "after_line",
    };
    const Query = api.ReadActionPayload(.record, action);
    return struct {
        const Self = @This();
        pub const QueryType = Query;

        reads: *ReadClient,
        query: Query,
        limit: ?u32,
        lines: u64 = 0,
        ended: bool = false,

        pub fn init(reads: *ReadClient, query: Query) Self {
            return .{ .reads = reads, .query = query, .limit = query.limit };
        }

        pub fn deinit(_: *Self) void {}

        pub fn next(self: *Self) Error!?Result([]const u8) {
            if (self.ended) return null;
            const r = try self.reads.readActionReplyBorrowed(.record, action, &self.query);
            const page = switch (replyAs(reply_tag, r)) {
                .answer => |p| p,
                .refused => |code| {
                    self.ended = true;
                    return .{ .refused = code };
                },
                .other => return error.ProtocolViolation,
            };
            const text = page.lines.slice();
            const held = std.mem.count(u8, text, "\n");
            self.lines += held;
            const n = page.next_seq orelse {
                self.ended = true;
                return .{ .ok = text };
            };
            if (self.limit) |lim| {
                if (self.lines >= lim) {
                    self.ended = true;
                    return .{ .ok = text };
                }
            }
            // An engine names a page after this one only when this one holds a line. Pages that hold none
            // would go on for ever, whatever the limit.
            if (held == 0) return error.ProtocolViolation;
            const cursor = &@field(self.query, cursor_field);
            if (cursor.*) |before| {
                if (n <= before) return error.ProtocolViolation;
            }
            cursor.* = n;
            if (self.limit) |lim| self.query.limit = lim - @as(u32, @intCast(self.lines));
            return .{ .ok = text };
        }
    };
}

/// The lines of a record query, page after page.
pub const RecordPages = LinePages(.record_query);

/// The lines of a matcher opinions query, page after page.
pub const OpinionsPages = LinePages(.record_opinions);

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

pub const Update = union(enum) {
    /// Nothing new before the time ran out.
    none,
    /// Whole inputs' events were applied; the records are in `Follower.applied`.
    events: usize,
    /// The follower started again from the whole state.
    resynced,
};

/// Extracts the payload pointer of `event` when its active tag is `name`, or null otherwise.
pub fn eventCase(comptime name: []const u8, event: *const api.Event) ?*const @FieldType(api.Event, name) {
    if (!std.mem.eql(u8, @tagName(api.tagOf(api.Event, event)), name)) return null;
    return api.constCaseOf(api.Event, name, event);
}

/// A client that follows the engine. What it shows is the core's follower: the state the
/// engine had at one event number, never part of an input.
pub const Follower = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    route: Route,
    conn: Conn,
    /// The state shown, and the events of an input not yet whole. It holds at most the events
    /// of one input: one that never ends is refused.
    following: *core.projection.Follower,
    /// The events the last `poll` applied: whole inputs, in order.
    applied: std.ArrayList(api.EventRecord) = .empty,
    /// One `events` message, decoded.
    events: *api.Events,
    /// When an engine on another machine is asked for a sign of life, or has had its time to give one.
    /// Null for one on this machine, whose end closes its socket. A connection to another ends by
    /// itself only when ssh sees that machine go, which it does not over a connection the user shares.
    due: ?socket.Deadline = null,
    /// It was asked, and has not answered.
    owes_answer: bool = false,

    /// The most records one message adds to `applied`: its own, and those staged of the input
    /// its first records end.
    const per_message_max = api.events_per_message_max + core.limits.events_per_input_max;
    /// The most events one `poll` applies. What came after waits in the socket for the next.
    pub const applied_max = 4 * per_message_max;

    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Follower {
        return openAt(gpa, .{ .local = data }, opts);
    }

    /// Follows the engine at `target`.
    pub fn openAt(gpa: std.mem.Allocator, target: Target, opts: Options) Error!*Follower {
        const self = try createAt(gpa, target, opts);
        errdefer self.close();
        try self.connect();
        return self;
    }

    /// A follower that has not connected yet. `cancel` reaches it from here on: a cancel before
    /// or during `connect` ends it at once.
    pub fn create(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Follower {
        return createAt(gpa, .{ .local = data }, opts);
    }

    /// As `create`, for the engine at `target`.
    pub fn createAt(gpa: std.mem.Allocator, target: Target, opts: Options) Error!*Follower {
        const self = try gpa.create(Follower);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .opts = opts,
            .route = undefined,
            .conn = .{ .buf = try gpa.create(socket.FrameBuf) },
            .following = undefined,
            .events = undefined,
        };
        errdefer gpa.destroy(self.conn.buf);
        try self.route.init(target);
        self.following = try gpa.create(core.projection.Follower);
        errdefer gpa.destroy(self.following);
        self.events = try gpa.create(api.Events);
        errdefer gpa.destroy(self.events);
        try self.applied.ensureTotalCapacityPrecise(gpa, applied_max);
        return self;
    }

    /// Connects, reads the whole state, and follows from its number.
    pub fn connect(self: *Follower) Error!void {
        try self.conn.open(&self.route, self.opts);
        errdefer self.conn.close();
        // What was asked on the connection before went with it.
        self.owes_answer = false;
        try self.resync();
    }

    pub fn close(self: *Follower) void {
        self.conn.close();
        self.applied.deinit(self.gpa);
        self.gpa.destroy(self.events);
        self.gpa.destroy(self.following);
        std.crypto.secureZero(u8, self.conn.buf);
        self.gpa.destroy(self.conn.buf);
        self.gpa.destroy(self);
    }

    /// Wakes a `poll` in another thread, and keeps the follower from connecting again.
    pub fn cancel(self: *Follower) void {
        self.conn.cancel();
    }

    /// The connection to wait on for the next events, or null when it dropped.
    pub fn waitFd(self: *const Follower) ?sys.Fd {
        return if (self.conn.fd >= 0) self.conn.fd else null;
    }

    /// The state the follower shows: the engine's, at one event number.
    pub fn view(self: *const Follower) *const Projection {
        return self.following.view();
    }

    /// The protocol version negotiated with the engine on the current connection.
    pub fn negotiatedVersion(self: *const Follower) u16 {
        return self.conn.negotiated_version;
    }

    /// Takes the whole state again, then follows from its number. A failure drops the
    /// connection, so the next `poll` starts again; what the follower shows stays as it was.
    fn resync(self: *Follower) Error!void {
        errdefer self.conn.close();
        // An answer still owed comes before the state's: the engine answers in the order it is asked.
        if (self.owes_answer) try self.takeAnswer();
        const body = api.encodeReadAction(self.conn.history, .engine, .snapshot, &{}, self.conn.buf[api.header_size..]) catch |err| switch (err) {
            error.NoSpace => return error.ProtocolViolation,
        };
        var tmp_reply: ?*api.ReplyBody = null;
        defer if (tmp_reply) |r| {
            std.crypto.secureZero(u8, std.mem.asBytes(r));
            self.gpa.destroy(r);
        };
        const got = try readBodyOn(self.gpa, &self.conn, &tmp_reply, body.len, null, false);
        const snap = switch (try snapshotFromBorrowed(self.gpa, self.conn.negotiated_version, got)) {
            .ok => |p| p,
            .refused => return error.ProtocolViolation,
        };
        defer self.gpa.destroy(snap);
        self.following.resetTo(snap);
        const f: api.Follow = .{ .history = snap.history, .after = snap.seq };
        socket.sendMessageVersioned(self.conn.fd, self.conn.buf, self.conn.negotiated_version, .follow, 0, 0, &self.conn.nonce, &f) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        self.heard();
    }

    /// Reads the answer to `askForLife`, from an engine that sends no events meanwhile.
    fn takeAnswer(self: *Follower) Error!void {
        errdefer std.crypto.secureZero(u8, self.conn.buf);
        var count: u64 = 0;
        switch (socket.readFrameVersioned(self.conn.fd, self.conn.buf, self.conn.negotiated_version, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .reply => {
                    defer if (holdsPreviewKey(msg.body)) std.crypto.secureZero(u8, msg.body);
                    if (holdsPreviewKey(msg.body)) return error.ProtocolViolation;
                    self.owes_answer = false;
                },
                .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => return error.ProtocolViolation,
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => |code| return refuseToError(code),
        }
    }

    /// The engine sent something: it is there.
    fn heard(self: *Follower) void {
        self.dueIn(switch (self.route) {
            .local => return,
            .ssh => self.opts.follow_quiet_ms,
        });
    }

    fn dueIn(self: *Follower, ms: u32) void {
        self.due = socket.Deadline.afterMs(ms) catch |err| switch (err) {
            // Without a clock nothing can be said to have taken too long.
            error.ClockFailed => null,
        };
    }

    /// Asks an engine that was silent for a sign of life: a read it answers at once, among the events.
    fn askForLife(self: *Follower) error{ EngineUnreachable, ProtocolViolation }!void {
        const body = api.encodeReadAction(self.conn.history, .engine, .status, &{}, self.conn.buf[api.header_size..]) catch |err| switch (err) {
            error.NoSpace => return error.ProtocolViolation,
        };
        socket.sendRawVersioned(self.conn.fd, self.conn.buf, self.conn.negotiated_version, .read, 0, 0, &self.conn.nonce, body.len) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        self.owes_answer = true;
        self.dueIn(self.opts.io_timeout_ms);
    }

    /// Waits up to `timeout_ms`, -1 for ever, until something came or the connection is no more: what
    /// it is, `poll` finds. An engine on another machine that gives no sign of life when asked is gone,
    /// and its connection is closed.
    pub fn wait(self: *Follower, timeout_ms: i32) void {
        const end: ?socket.Deadline = if (timeout_ms < 0) null else socket.Deadline.afterMs(@intCast(timeout_ms)) catch return;
        while (self.conn.fd >= 0) {
            const left = if (end) |e| e.remainingMs() catch return else -1;
            const until_due = if (self.due) |due| due.remainingMs() catch return else -1;
            const first = if (left < 0) until_due else if (until_due < 0) left else @min(left, until_due);
            const came = socket.pollReadable(self.conn.fd, first) catch |err| switch (err) {
                // A wait on a connection that cannot be waited on finds it broken, as a read would.
                error.PollFailed => return self.conn.close(),
                // Neither time is below -1.
                error.InvalidTimeout => return,
            };
            if (came) return;
            if (self.due != null and self.due.?.expired()) {
                if (self.owes_answer) return self.conn.close();
                self.askForLife() catch return self.conn.close();
            }
            if (left == 0) return;
        }
    }

    /// The engine sent what this follower cannot follow. It keeps the last whole state it
    /// showed and drops the connection: its next `poll` starts again from the whole state.
    fn lost(self: *Follower) Error {
        std.crypto.secureZero(u8, self.conn.buf);
        self.conn.close();
        return error.ProtocolViolation;
    }

    /// Waits up to `timeout_ms` for events, and applies every whole input that came. The time is
    /// never negative: a wait for ever is the caller's own, on `waitFd`.
    pub fn poll(self: *Follower, timeout_ms: u31) Error!Update {
        self.applied.clearRetainingCapacity();
        if (self.conn.fd < 0) {
            try self.connect();
            return .resynced;
        }
        self.wait(timeout_ms);
        while (self.conn.fd >= 0 and self.applied.capacity - self.applied.items.len >= per_message_max) {
            // What is there already, and no more of it than fits: the rest is for the next `poll`.
            const readable = socket.pollReadable(self.conn.fd, 0) catch |err| switch (err) {
                error.PollFailed => {
                    self.conn.close();
                    break;
                },
                error.InvalidTimeout => break,
            };
            if (!readable) break;
            var count: u64 = 0;
            switch (socket.readFrameVersioned(self.conn.fd, self.conn.buf, self.conn.negotiated_version, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .events => {
                        self.heard();
                        try self.receive(&msg);
                    },
                    // Whatever it says of itself, a refusal too, it is there.
                    .reply => {
                        defer if (holdsPreviewKey(msg.body)) std.crypto.secureZero(u8, msg.body);
                        if (holdsPreviewKey(msg.body)) return self.lost();
                        if (!self.owes_answer) return self.lost();
                        self.owes_answer = false;
                        self.heard();
                    },
                    .resync => {
                        var rs: api.Resync = undefined;
                        decode(.resync, &msg, &rs) catch |err| switch (err) {
                            error.ProtocolViolation => return self.lost(),
                        };
                        self.conn.history = rs.history;
                        try self.resync();
                        return .resynced;
                    },
                    .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .error_msg, .stop_engine => return self.lost(),
                },
                .closed, .bad => {
                    // The engine went away: start again from its state when it is back.
                    std.crypto.secureZero(u8, self.conn.buf);
                    self.conn.close();
                    break;
                },
                .refuse => |code| {
                    std.crypto.secureZero(u8, self.conn.buf);
                    self.conn.close();
                    return refuseToError(code);
                },
            }
        }
        if (self.applied.items.len == 0) return .none;
        return .{ .events = self.applied.items.len };
    }

    /// Takes the events of one message. Each goes to the core's follower, which applies an
    /// input only once it is whole and leaves the state as it was when any of it fails.
    fn receive(self: *Follower, msg: *const socket.Message) Error!void {
        decodeVersioned(.events, self.conn.negotiated_version, msg, self.events) catch |err| switch (err) {
            error.ProtocolViolation => return self.lost(),
        };
        for (self.events.records.constSlice()) |*record| {
            const staged = self.following.staged.len;
            self.following.receive(self.events.history, record) catch |err| switch (err) {
                // An event of another history, one that does not follow the last, one about a
                // row the follower does not hold, one that adds a row under an id given before, or
                // more events than an input has.
                error.HistoryMismatch, error.Gap, error.UnknownRow, error.IdNotNew, error.TableFull => return self.lost(),
            };
            // The input's events are still where they were staged, this one after them.
            if (record.ends_input) self.applied.appendSliceAssumeCapacity(self.following.staged.items[0 .. staged + 1]);
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The forms this file never uses to take a failure or a case without naming it.
const unnamed_forms = [_][]const u8{ "catch " ++ "{}", "catch " ++ "unreachable", "else " ++ "=>" };

test "every failure caught and every case read in this file is named" {
    const source = @embedFile("client.zig");
    for (unnamed_forms) |form| {
        if (std.mem.indexOf(u8, source, form)) |at| {
            std.debug.print("client.zig: `{s}` at line {d}\n", .{ form, std.mem.count(u8, source[0..at], "\n") + 1 });
            return error.TestUnexpectedResult;
        }
    }
}

/// Base directory for test sockets: `$ATELIER_TMP` when short enough to keep Unix domain socket
/// paths well under macOS's 104-byte `sun_path` limit (matching `test/support.zig`), else `/tmp`.
fn testTmpBase() []const u8 {
    if (sys.getenv("ATELIER_TMP")) |t| {
        const trimmed = std.mem.trimEnd(u8, t, "/");
        if (trimmed.len > 0 and trimmed.len < 40) return trimmed;
    }
    return "/tmp";
}

/// A socket that takes one connection and keeps the role its `hello` gives.
const HelloListener = struct {
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    role: ?api.ClientRole = null,

    fn start(self: *HelloListener) !std.Thread {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "{s}/ravine-client-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
        self.dir_len = dir.len;
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{dir}));
        self.listen_fd = try socket.listen(try dataSocketPath(&buf, dir));
        return std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *HelloListener) void {
        const ready = socket.pollReadable(self.listen_fd, 5000) catch return;
        if (!ready) return;
        const fd = (socket.acceptNext(self.listen_fd) catch return) orelse return;
        defer sys.close(fd);
        socket.setTimeouts(fd, 2000);
        const buf = testing.allocator.create(socket.FrameBuf) catch return;
        defer testing.allocator.destroy(buf);
        var count: u64 = 0;
        switch (socket.readFrame(fd, buf, &count)) {
            .message => |msg| {
                var hello: api.Hello = undefined;
                socket.decodeBody(.hello, &msg, &hello) catch return;
                self.role = hello.role;
            },
            .closed, .bad, .refuse => {},
        }
    }

    fn stop(self: *HelloListener) void {
        sys.close(self.listen_fd);
        const dir = self.dir[0..self.dir_len :0];
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "run/engine.sock", "run" }) |rel| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, rel }) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            // Whichever of the two removes it: one is a socket, the other a directory.
            _ = std.c.unlink(p.ptr);
            _ = std.c.rmdir(p.ptr);
        }
        _ = std.c.rmdir(dir.ptr);
    }
};

test "a client says the role it was opened with" {
    for ([_]api.ClientRole{ .app, .recorder, .command }) |role| {
        var listener: HelloListener = .{};
        const thread = try listener.start();
        defer listener.stop();
        // The listener closes after the hello, so the client never gets its welcome.
        try testing.expectError(error.EngineUnreachable, Client.open(testing.allocator, listener.dir[0..listener.dir_len], .{ .role = role, .retries = 0, .io_timeout_ms = 2000 }));
        thread.join();
        if (listener.role == null or listener.role.? != role) {
            std.debug.print("opened as {s}, said hello as {?s}\n", .{ @tagName(role), if (listener.role) |r| @tagName(r) else null });
            return error.TestUnexpectedResult;
        }
    }
}

fn addCall(name: []const u8, host: []const u8, value: []const u8) !api.MutationCall {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } };
}

test "a secret whose name or host holds its value, or that has none, is refused before it is sent" {
    try testing.expect(!secretInMeta(&try addCall("github", "api.github.com", "ghp_value")));
    try testing.expect(secretInMeta(&try addCall("ghp_value", "api.github.com", "ghp_value")));
    try testing.expect(secretInMeta(&try addCall("github", "api.github.com", "github")));
    try testing.expect(secretInMeta(&try addCall("github", "api.github.com", "")));
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
    try testing.expect(!secretInMeta(&start));
}

/// `refusedLocally`, with what it works in.
fn refusedHere(body: []const u8, session: u64, number: u64) !?api.ErrorCode {
    const check = try testing.allocator.create(Check);
    defer testing.allocator.destroy(check);
    return refusedLocally(body, session, number, check);
}

test "a call the engine's validation refuses is refused here, and takes no number" {
    var buf: [1024]u8 = undefined;
    const history: api.HistoryId = @fromBackingInt(7);
    const local: api.Request = .{ .history = history, .call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("127.0.0.1") } } } };
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), try refusedHere(try api.encodeToBuffer(api.Request, &local, &buf), 1, 1));
    const public: api.Request = .{ .history = history, .call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } } };
    const body = try api.encodeToBuffer(api.Request, &public, &buf);
    try testing.expectEqual(@as(?api.ErrorCode, null), try refusedHere(body, 1, 1));
    // A request with no session or no number, and bytes that are no call.
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(body, 0, 1));
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(body, 1, 0));
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere("\xff\xff\xff", 1, 1));
    // A read sent as a request is no call either.
    const read: api.Read = .{ .history = history, .call = .{ .computers = .list } };
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(try api.encodeToBuffer(api.Read, &read, &buf), 1, 1));
}

test "a request is encoded field by field as the codec encodes it whole" {
    const history: api.HistoryId = @fromBackingInt(0x1234_5678_9abc_def0_1122_3344_5566_7788);
    const calls = [_]api.MutationCall{
        try addCall("github", "api.github.com", "ghp_value"),
        .{ .computers = .{ .start = .{ .computer = @fromBackingInt(3) } } },
        .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } },
    };
    const buf = try testing.allocator.alloc(u8, 2 * api.body_size_max);
    defer testing.allocator.free(buf);
    for (&calls) |*c| {
        const req: api.Request = .{ .history = history, .call = c.* };
        const whole = try api.encodeToBuffer(api.Request, &req, buf[0..api.body_size_max]);
        try testing.expectEqualSlices(u8, whole, try encodeRequestInto(buf[api.body_size_max..], history, c));
    }
}

test "a whole state that does not read, or does not hold together, is not taken" {
    const gpa = testing.allocator;
    const state = try gpa.create(core.State);
    defer gpa.destroy(state);
    core.invariants.fixture(state);
    const whole = try gpa.create(Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    const buf = try gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
    defer gpa.free(buf);

    const good = try snapshotFromBorrowed(gpa, api.version, .{ .bytes = try gpa.dupe(u8, try api.encodeToBuffer(Projection, whole, buf)) });
    try testing.expectEqualSlices(u8, &core.projection.digest(whole), &core.projection.digest(good.ok));
    gpa.destroy(good.ok);

    // Cut short.
    try testing.expectError(error.ProtocolViolation, snapshotFromBorrowed(gpa, api.version, .{ .bytes = try gpa.dupe(u8, buf[0..40]) }));
    // Two computers under one id: it reads, and is no state the engine was in.
    whole.computers.items[2].id = whole.computers.items[1].id;
    try testing.expectError(error.ProtocolViolation, snapshotFromBorrowed(gpa, api.version, .{ .bytes = try gpa.dupe(u8, try api.encodeToBuffer(Projection, whole, buf)) }));

    // The engine's refusal comes back as it is; any other reply is no answer to a snapshot.
    const refused = try gpa.create(api.ReadReply);
    defer gpa.destroy(refused);
    refused.* = .{ .refused = .session_evicted };
    try testing.expectEqual(Result(*Projection){ .refused = .session_evicted }, try snapshotFromBorrowed(gpa, api.version, .{ .reply = refused }));
    const other = try gpa.create(api.ReadReply);
    defer gpa.destroy(other);
    other.* = .{ .record_verify = .{ .ok = true, .checked_lines = 0, .first_bad_seq = null } };
    try testing.expectError(error.ProtocolViolation, snapshotFromBorrowed(gpa, api.version, .{ .reply = other }));
}

test "a paged read's position is the number of its id, or itself" {
    try testing.expectEqual(@as(u64, 9), positionOf(@as(api.CheckpointId, @fromBackingInt(9))));
    try testing.expectEqual(@as(u64, 4), positionOf(@as(u32, 4)));
}

test "a reply is read as the answer asked for, the engine's refusal, or another answer" {
    const r = try testing.allocator.create(api.ReadReply);
    defer testing.allocator.destroy(r);
    r.* = .{ .record_verify = .{ .ok = true, .checked_lines = 3, .first_bad_seq = null } };
    switch (replyAs(.record_verify, r)) {
        .answer => |v| try testing.expectEqual(@as(u64, 3), v.checked_lines),
        .refused, .other => return error.TestUnexpectedResult,
    }
    try testing.expect(replyAs(.record_head, r) == .other);
    r.* = .{ .refused = .unknown_computer };
    switch (replyAs(.record_verify, r)) {
        .refused => |code| try testing.expectEqual(api.ErrorCode.unknown_computer, code),
        .answer, .other => return error.TestUnexpectedResult,
    }
}

test "a data directory whose socket path is too long is refused by name" {
    var buf: sys.PathBuf = undefined;
    const long: [200]u8 = @splat('d');
    try testing.expectError(error.SocketPathTooLong, dataSocketPath(&buf, &long));
    try testing.expectEqualStrings("/data/run/engine.sock", try dataSocketPath(&buf, "/data/"));
}

// ---------------------------------------------------------------------------------------------
// A client pinned to its history, against an engine a test rebuilds
// ---------------------------------------------------------------------------------------------

/// An engine for the client's tests, on a socket of its own, one connection at a time. It checks
/// sessions and the history of each request and read as the real engine does, and numbers its
/// sessions from 1 again in each history, as a rebuilt engine does: a session id of one history
/// names another session in the next. A test arms a fault for the next request or read, or one
/// for each of the next few, refuses the next registers, or drops the connection, evicts the
/// sessions or rebuilds the engine between two calls.
const RebuiltEngine = struct {
    const histories_max = 64;
    const sessions_max = 64;

    const Fault = enum {
        none,
        /// The connection drops before the request is carried out.
        drop_before,
        /// The request is carried out, and the connection drops before its reply.
        drop_after,
        /// As `drop_before`, then the engine is rebuilt.
        rebuild_before,
        /// As `drop_after`, then the engine is rebuilt.
        rebuild_after,
        /// Every session is evicted before the request is read.
        evict,
        /// The request is not carried out, and its reply's header is one the protocol refuses,
        /// sent with a whole frame as its body: a client that reads the header alone leaves that
        /// frame on the connection.
        malformed_reply,
    };

    const faults_max = 4;

    fn rebuilds(fault: Fault) bool {
        return switch (fault) {
            .rebuild_before, .rebuild_after => true,
            .none, .drop_before, .drop_after, .evict, .malformed_reply => false,
        };
    }

    const Session = struct { id: u64, last: u64, reply: api.Reply };

    /// What the engine did in each history, by history number.
    const Counts = struct {
        connections: [histories_max]u32 = @splat(0),
        registered: [histories_max]u32 = @splat(0),
        carried_out: [histories_max]u32 = @splat(0),
        answered: [histories_max]u32 = @splat(0),
        /// Connections accepted, before any hello is read.
        accepted: u32 = 0,
        /// Registers answered by closing the connection.
        registers_refused: u32 = 0,

        fn connectionsTotal(self: *const Counts) u64 {
            var n: u64 = 0;
            for (self.connections) |c| n += c;
            return n;
        }
    };

    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    thread: ?std.Thread = null,
    buf: *socket.FrameBuf = undefined,
    request: *api.Request = undefined,
    read: *api.Read = undefined,
    reply: *api.ReplyBody = undefined,
    whole: *Projection = undefined,
    chunk: *api.StateChunk = undefined,
    encoded: []u8 = &.{},

    mutex: sys.Mutex = .{},
    stopping: bool = false,
    conn_fd: sys.Fd = -1,
    /// The history the engine is in: 1, then one more at each rebuild.
    history: u64 = 1,
    sessions: [sessions_max]Session = undefined,
    sessions_len: usize = 0,
    next_session: u64 = 1,
    next_op: u64 = 1,
    /// The faults of the next requests and reads, in order.
    faults: [faults_max]Fault = @splat(.none),
    /// How many of the next registers are answered by closing the connection.
    refuse_registers: u32 = 0,
    /// The lines of every record, each answered as a page of its own.
    record_lines: u64 = 0,
    /// The text of each of those pages.
    record_page: []const u8 = "x\n",
    counts: Counts = .{},

    fn historyId(n: u64) api.HistoryId {
        return @fromBackingInt(0x5110_0000_0000 + @as(u128, n));
    }

    fn start(self: *RebuiltEngine) !void {
        const gpa = testing.allocator;
        self.buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.buf);
        self.request = try gpa.create(api.Request);
        errdefer gpa.destroy(self.request);
        self.read = try gpa.create(api.Read);
        errdefer gpa.destroy(self.read);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.chunk = try gpa.create(api.StateChunk);
        errdefer gpa.destroy(self.chunk);
        self.encoded = try gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
        errdefer gpa.free(self.encoded);
        self.whole = try gpa.create(Projection);
        errdefer gpa.destroy(self.whole);
        // A whole state with no row: a client checks that it holds together, not what it holds.
        self.whole.history = historyId(1);
        self.whole.seq = @fromBackingInt(0);
        self.whole.computers.len = 0;
        self.whole.secrets.len = 0;
        self.whole.attachments.len = 0;
        self.whole.links.len = 0;
        self.whole.ports.len = 0;
        self.whole.operations.len = 0;
        self.whole.rules.len = 0;
        self.whole.ask_lines.len = 0;
        self.whole.extensions.len = 0;
        self.whole.listeners.len = 0;
        self.whole.port_grants.len = 0;

        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "{s}/ravine-pin-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
        self.dir_len = dir.len;
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{dir}));
        self.listen_fd = try socket.listen(try dataSocketPath(&buf, dir));
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.stopping = true;
        if (self.conn_fd >= 0) _ = std.c.shutdown(self.conn_fd, std.c.SHUT.RDWR);
        self.mutex.unlock();
        if (self.thread) |t| t.join();
        sys.close(self.listen_fd);
        const gpa = testing.allocator;
        gpa.destroy(self.whole);
        gpa.free(self.encoded);
        gpa.destroy(self.chunk);
        gpa.destroy(self.reply);
        gpa.destroy(self.read);
        gpa.destroy(self.request);
        gpa.destroy(self.buf);
        const dir = self.dir[0..self.dir_len :0];
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "run/engine.sock", "run" }) |rel| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, rel }) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            // Whichever of the two removes it: one is a socket, the other a directory.
            _ = std.c.unlink(p.ptr);
            _ = std.c.rmdir(p.ptr);
        }
        _ = std.c.rmdir(dir.ptr);
    }

    fn data(self: *const RebuiltEngine) []const u8 {
        return self.dir[0..self.dir_len];
    }

    fn open(self: *const RebuiltEngine, retries: u32) Error!*Client {
        return Client.open(testing.allocator, self.data(), .{ .retries = retries, .retry_delay_ms = 1, .io_timeout_ms = 5000 });
    }

    fn openReader(self: *const RebuiltEngine, retries: u32) Error!*ReadClient {
        return ReadClient.open(testing.allocator, self.data(), .{ .retries = retries, .retry_delay_ms = 1, .io_timeout_ms = 5000 });
    }

    fn currentHistory(self: *RebuiltEngine) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.history;
    }

    fn countsNow(self: *RebuiltEngine) Counts {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.counts;
    }

    fn canRebuild(self: *RebuiltEngine) bool {
        return self.currentHistory() + 1 < histories_max;
    }

    fn arm(self: *RebuiltEngine, fault: Fault) void {
        self.armEach(&.{fault});
    }

    /// Arms `faults[i]` for the request or read `i` after this one.
    fn armEach(self: *RebuiltEngine, faults: []const Fault) void {
        std.debug.assert(faults.len <= faults_max);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.faults = @splat(.none);
        @memcpy(self.faults[0..faults.len], faults);
    }

    /// Takes the fault of this request or read. Called with the mutex held.
    fn takeFaultLocked(self: *RebuiltEngine) Fault {
        const fault = self.faults[0];
        std.mem.copyForwards(Fault, self.faults[0 .. faults_max - 1], self.faults[1..]);
        self.faults[faults_max - 1] = .none;
        return fault;
    }

    /// Answers the next `n` registers by closing the connection, as an engine that welcomes a
    /// client and then fails does.
    fn refuseRegisters(self: *RebuiltEngine, n: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.refuse_registers = n;
    }

    /// Drops the connection between two calls, as an engine that stops and starts again does.
    fn dropNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.dropLocked();
        self.mutex.unlock();
        self.waitClosed();
    }

    /// Waits until the connection dropped is closed on the engine's side, so the client's next
    /// write finds it closed, as it finds an engine that stopped.
    fn waitClosed(self: *RebuiltEngine) void {
        while (true) {
            self.mutex.lock();
            const open_fd = self.conn_fd;
            self.mutex.unlock();
            if (open_fd < 0) return;
            sys.sleepMs(1);
        }
    }

    fn evictNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sessions_len = 0;
    }

    /// Rebuilds the engine from nothing between two calls: a new history, whose sessions are
    /// numbered from 1 again.
    fn rebuildNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.rebuildLocked();
        self.dropLocked();
        self.mutex.unlock();
        self.waitClosed();
    }

    fn dropLocked(self: *RebuiltEngine) void {
        if (self.conn_fd >= 0) _ = std.c.shutdown(self.conn_fd, std.c.SHUT.RDWR);
    }

    fn rebuildLocked(self: *RebuiltEngine) void {
        self.history += 1;
        self.sessions_len = 0;
        self.next_session = 1;
    }

    fn serve(self: *RebuiltEngine) void {
        while (true) {
            const ready = socket.pollReadable(self.listen_fd, 20) catch return;
            self.mutex.lock();
            const stopping = self.stopping;
            self.mutex.unlock();
            if (stopping) return;
            if (!ready) continue;
            const fd = (socket.acceptNext(self.listen_fd) catch return) orelse continue;
            socket.setTimeouts(fd, 5000);
            self.mutex.lock();
            self.counts.accepted += 1;
            self.conn_fd = fd;
            self.mutex.unlock();
            self.serveConn(fd);
            // Close under the lock before clearing `conn_fd`: `dropLocked` cannot `shutdown` a
            // reused descriptor, and `waitClosed` returns only once the peer sees the close.
            self.mutex.lock();
            sys.close(fd);
            self.conn_fd = -1;
            self.mutex.unlock();
        }
    }

    /// Serves one connection until it drops. Returns when the connection is to be closed.
    fn serveConn(self: *RebuiltEngine, fd: sys.Fd) void {
        var count: u64 = 0;
        switch (socket.readFrame(fd, self.buf, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .hello => {},
                .welcome, .register, .registered, .request, .read, .reply, .state, .follow, .events, .resync, .error_msg, .stop_engine => return,
            },
            .closed, .bad, .refuse => return,
        }
        self.mutex.lock();
        const h = self.history;
        self.counts.connections[h] += 1;
        self.mutex.unlock();
        const w: api.Welcome = .{ .version = api.version, .history = historyId(h), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        socket.sendMessage(fd, self.buf, .welcome, 0, 0, &socket.no_nonce, &w) catch return;
        while (true) {
            const msg = switch (socket.readFrame(fd, self.buf, &count)) {
                .message => |m| m,
                .closed, .bad, .refuse => return,
            };
            const go_on = switch (msg.header.kind) {
                .register => self.onRegister(fd),
                .request => self.onRequest(fd, &msg),
                .read => self.onRead(fd, &msg),
                .hello, .welcome, .registered, .reply, .state, .follow, .events, .resync, .error_msg, .stop_engine => false,
            };
            if (!go_on) return;
        }
    }

    fn onRegister(self: *RebuiltEngine, fd: sys.Fd) bool {
        self.mutex.lock();
        if (self.refuse_registers > 0) {
            self.refuse_registers -= 1;
            self.counts.registers_refused += 1;
            self.mutex.unlock();
            return false;
        }
        if (self.sessions_len == sessions_max) {
            self.mutex.unlock();
            return false;
        }
        const id = self.next_session;
        self.next_session += 1;
        self.sessions[self.sessions_len] = .{ .id = id, .last = 0, .reply = .{ .refused = .invalid_input } };
        self.sessions_len += 1;
        self.counts.registered[self.history] += 1;
        self.mutex.unlock();
        const r: api.Registered = .{ .session = @fromBackingInt(id) };
        socket.sendMessage(fd, self.buf, .registered, 0, 0, &socket.no_nonce, &r) catch return false;
        return true;
    }

    /// Takes the armed fault. Returns false when the connection drops before the frame is
    /// answered. Called with the mutex held.
    fn faultBefore(self: *RebuiltEngine, fault: Fault) bool {
        switch (fault) {
            .drop_before => return false,
            .rebuild_before => {
                self.rebuildLocked();
                return false;
            },
            .evict => self.sessions_len = 0,
            .none, .drop_after, .rebuild_after, .malformed_reply => {},
        }
        return true;
    }

    fn faultAfter(self: *RebuiltEngine, fault: Fault) bool {
        switch (fault) {
            .drop_after => return false,
            .rebuild_after => {
                self.rebuildLocked();
                return false;
            },
            .none, .drop_before, .rebuild_before, .evict, .malformed_reply => {},
        }
        return true;
    }

    fn onRequest(self: *RebuiltEngine, fd: sys.Fd, msg: *const socket.Message) bool {
        socket.decodeBody(.request, msg, self.request) catch return false;
        const session = msg.header.session;
        const number = msg.header.number;
        self.mutex.lock();
        const fault = self.takeFaultLocked();
        switch (fault) {
            .malformed_reply => {
                const h = self.history;
                self.mutex.unlock();
                return self.sendMalformed(fd, historyId(h + 1));
            },
            .none, .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict => {},
        }
        if (!self.faultBefore(fault)) {
            self.mutex.unlock();
            return false;
        }
        const reply = self.carryOutLocked(self.request.history, session, number);
        const go_on = self.faultAfter(fault);
        self.mutex.unlock();
        if (!go_on) return false;
        self.reply.* = .{ .call = reply };
        socket.sendMessage(fd, self.buf, .reply, session, number, &socket.no_nonce, self.reply) catch return false;
        return true;
    }

    /// As the engine's core: a session of another history, or one it does not hold, is evicted;
    /// the last number again gets its first reply; the next one is carried out.
    fn carryOutLocked(self: *RebuiltEngine, history: api.HistoryId, session: u64, number: u64) api.Reply {
        if (history != historyId(self.history)) return .{ .refused = .session_evicted };
        const s = for (self.sessions[0..self.sessions_len]) |*s| {
            if (s.id == session) break s;
        } else return .{ .refused = .session_evicted };
        if (number == s.last) return s.reply;
        if (number != s.last + 1) return .{ .refused = .invalid_input };
        self.counts.carried_out[self.history] += 1;
        s.last = number;
        s.reply = .{ .accepted = .{ .op = @fromBackingInt(self.next_op) } };
        self.next_op += 1;
        return s.reply;
    }

    fn onRead(self: *RebuiltEngine, fd: sys.Fd, msg: *const socket.Message) bool {
        socket.decodeBody(.read, msg, self.read) catch return false;
        self.mutex.lock();
        const fault = self.takeFaultLocked();
        if (!self.faultBefore(fault) or !self.faultAfter(fault)) {
            self.mutex.unlock();
            return false;
        }
        const h = self.history;
        // As the engine: a read of another history is refused.
        const mine = self.read.history == historyId(h);
        if (mine) self.counts.answered[h] += 1;
        self.mutex.unlock();
        if (!mine) return self.sendRead(fd, .{ .refused = .session_evicted });
        return switch (self.read.call) {
            .engine => |e| switch (e) {
                .status => self.sendRead(fd, .{ .engine_status = .{
                    .version = api.version,
                    .history = historyId(h),
                    .event_seq = @fromBackingInt(0),
                    .recorder_acked_seq = @fromBackingInt(0),
                    .recorder_state = .running,
                    .computers_count = 0,
                } }),
                .snapshot => self.sendWhole(fd, historyId(h)),
            },
            .record => |r| switch (r) {
                .query => |q| self.sendLine(fd, (q.after_seq orelse 0) + 1),
                .head, .verify, .opinions, .browse => self.sendRead(fd, .{ .refused = .not_supported_in_mvp }),
            },
            .computers, .network, .secrets, .checkpoints, .links, .ports, .receipts, .panels, .extensions => self.sendRead(fd, .{ .refused = .not_supported_in_mvp }),
        };
    }

    /// Answers a record query with its line `seq` alone.
    fn sendLine(self: *RebuiltEngine, fd: sys.Fd, seq: u64) bool {
        self.reply.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = if (seq < self.record_lines) seq else null } } };
        const page = &self.reply.read.record_query;
        page.lines.len = @intCast(self.record_page.len);
        @memcpy(page.lines.bytes[0..self.record_page.len], self.record_page);
        socket.sendMessage(fd, self.buf, .reply, 0, 0, &socket.no_nonce, self.reply) catch return false;
        return true;
    }

    /// A header the protocol refuses, its reserved bytes not zero, whose body is a whole frame:
    /// the answer to a status read, of history `h`. Read as a frame of its own, it answers the
    /// next read with a history the engine is not in.
    fn sendMalformed(self: *RebuiltEngine, fd: sys.Fd, h: api.HistoryId) bool {
        self.reply.* = .{ .read = .{ .engine_status = .{
            .version = api.version,
            .history = h,
            .event_seq = @fromBackingInt(0),
            .recorder_acked_seq = @fromBackingInt(0),
            .recorder_state = .running,
            .computers_count = 0,
        } } };
        const inner = socket.encodeMessage(self.buf, .reply, 0, 0, &socket.no_nonce, self.reply);
        const frame = self.encoded[0 .. api.header_size + inner.len];
        @memcpy(frame[api.header_size..], inner);
        api.encodeHeader(.{
            .version = api.version,
            .kind = .reply,
            .body_size = @intCast(inner.len),
            .body_crc = api.crc32c(inner),
            .session = 0,
            .number = 0,
        }, frame[0..api.header_size]);
        frame[api.header_size - 1] = 1;
        socket.sendAll(fd, frame) catch return false;
        return true;
    }

    fn sendRead(self: *RebuiltEngine, fd: sys.Fd, r: api.ReadReply) bool {
        self.reply.* = .{ .read = r };
        socket.sendMessage(fd, self.buf, .reply, 0, 0, &socket.no_nonce, self.reply) catch return false;
        return true;
    }

    /// The whole state, of history `h`, in `state` messages.
    fn sendWhole(self: *RebuiltEngine, fd: sys.Fd, h: api.HistoryId) bool {
        self.whole.history = h;
        const bytes = api.encodeToBuffer(Projection, self.whole, self.encoded) catch return false;
        const size = @FieldType(api.StateChunk, "bytes").capacity;
        const n = @max(1, (bytes.len + size - 1) / size);
        for (0..n) |i| {
            self.chunk.* = .{
                .history = h,
                .event_seq = self.whole.seq,
                .index = @intCast(i),
                .count = @intCast(n),
                .bytes = @FieldType(api.StateChunk, "bytes").init(bytes[i * size .. @min(bytes.len, (i + 1) * size)]) catch return false,
            };
            socket.sendMessage(fd, self.buf, .state, 0, 0, &socket.no_nonce, self.chunk) catch return false;
        }
        return true;
    }
};

const start_one: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };

fn expectAccepted(got: Error!api.Reply) !void {
    const reply = try got;
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
}

/// The history an engine's status names, freed, read by a `Client` or a `ReadClient`.
fn statusHistory(c: anytype) Error!api.HistoryId {
    const r = try c.readReply(&.{ .engine = .status });
    defer testing.allocator.destroy(r);
    return switch (api.tagOf(api.ReadReply, r)) {
        .engine_status => api.caseOf(api.ReadReply, "engine_status", r).history,
        .refused, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list => error.ProtocolViolation,
        .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .ports_preview_key, .record_query, .record_browse, .record_head => error.ProtocolViolation,
        .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => error.ProtocolViolation,
        .panels_list, .panels_show, .extensions_list, .extensions_inspect, .extensions_import => error.ProtocolViolation,
    };
}

/// The history the whole state names, freed, read by a `Client` or a `ReadClient`.
fn snapshotHistory(c: anytype) Error!api.HistoryId {
    return switch (try c.snapshot()) {
        .ok => |whole| {
            defer testing.allocator.destroy(whole);
            return whole.history;
        },
        .refused => error.ProtocolViolation,
    };
}

/// Every call and read of a latched client fails at once, and none reaches the engine.
fn expectLatched(fake: *RebuiltEngine, c: *Client, opened: u64) !void {
    try testing.expect(c.reads.history_changed);
    try testing.expectEqual(RebuiltEngine.historyId(opened), c.history());
    const before = fake.countsNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectError(error.HistoryChanged, statusHistory(c));
    try testing.expectError(error.HistoryChanged, snapshotHistory(c));
    try testing.expectError(error.HistoryChanged, c.read(&.{ .computers = .list }));
    const after = fake.countsNow();
    try testing.expectEqual(before.connectionsTotal(), after.connectionsTotal());
    try testing.expectEqualDeep(before, after);
}

/// Nothing was registered, carried out or read in any history but `opened` since `since`.
fn expectOnlyIn(fake: *RebuiltEngine, opened: u64, since: *const RebuiltEngine.Counts) !void {
    const counts = fake.countsNow();
    for (0..RebuiltEngine.histories_max) |h| {
        if (h == opened) continue;
        const registered = counts.registered[h] - since.registered[h];
        const carried_out = counts.carried_out[h] - since.carried_out[h];
        const answered = counts.answered[h] - since.answered[h];
        if (registered + carried_out + answered != 0) {
            std.debug.print("history {d}, opened on {d}: {d} registered, {d} carried out, {d} read\n", .{ h, opened, registered, carried_out, answered });
            return error.TestUnexpectedResult;
        }
    }
}

test "a call sent before the engine was rebuilt has an unknown outcome, and nothing of the client reaches the new history" {
    for ([_]RebuiltEngine.Fault{ .rebuild_before, .rebuild_after }) |fault| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try expectAccepted(c.call(&start_one));
        fake.arm(fault);
        try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
        // Carried out in history 1 before the rebuild, or not at all; never in history 2, where
        // computer 1 and session 1 name other rows.
        try testing.expectEqual(@as(u32, if (fault == .rebuild_after) 2 else 1), fake.countsNow().carried_out[1]);
        try expectLatched(&fake, c, 1);
        try expectOnlyIn(&fake, 1, &.{});
    }
}

test "a call on an idle connection to an engine rebuilt since is never written, and fails with HistoryChanged" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    // The connection is open on the client's side, closed on the engine's: the write fails,
    // so the call never reached the engine.
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a call not yet sent when the engine was rebuilt fails with HistoryChanged" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    // No retry: a read that finds the connection dropped leaves it closed.
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.drop_before);
    try testing.expectError(error.EngineUnreachable, statusHistory(c));
    try testing.expect(!c.reads.history_changed);
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a new session after an unknown outcome is never opened in a rebuilt engine" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.drop_after);
    try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
    try testing.expect(c.unresolved and !c.reads.history_changed);
    fake.rebuildNow();
    // The next call needs a session of its own: the engine it finds is of another history.
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().registered[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a read, a reply and a whole state are never answered from a rebuilt engine" {
    const Read = enum { read, reply, snapshot };
    for ([_]Read{ .read, .reply, .snapshot }) |which| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(c));
        try testing.expectEqual(RebuiltEngine.historyId(1), try snapshotHistory(c));
        fake.rebuildNow();
        switch (which) {
            .read => try testing.expectError(error.HistoryChanged, c.read(&.{ .engine = .status })),
            .reply => try testing.expectError(error.HistoryChanged, statusHistory(c)),
            .snapshot => try testing.expectError(error.HistoryChanged, snapshotHistory(c)),
        }
        try testing.expectEqual(RebuiltEngine.historyId(1), c.history());
        try expectLatched(&fake, c, 1);
        try expectOnlyIn(&fake, 1, &.{});
        // A client opened again works in the new history.
        const again = try fake.open(3);
        defer again.close();
        try testing.expectEqual(RebuiltEngine.historyId(2), try statusHistory(again));
        try expectAccepted(again.call(&start_one));
    }
}

/// One random history of calls, reads, drops, evictions and rebuilds against `fake`, the client
/// checked after every step against what the model says (`NoCrossHistoryMutation`,
/// `NoCrossHistoryReadCommit` of the trial `client-history-pinning`):
///
/// - nothing is registered, carried out or read in a history but the one the client opened on;
/// - a read answers only of that history, and `history()` names it;
/// - a latched client fails every call and read at once and reaches the engine no more;
/// - in an engine still of that history, every call and read succeeds, through drops and
///   evictions, but a call sent again after a drop into a session evicted since, whose outcome
///   is unknown and whose number goes to no other call; an accepted call was carried out once,
///   a failed one at most once.
/// How often each way a step can end was seen, so a run shows it reached them.
const Seen = struct { outcome_unknown: u32 = 0, history_changed: u32 = 0, resent_evicted: u32 = 0, latched: u32 = 0, reopened: u32 = 0 };

fn randomPinning(seed: u64, steps: usize, seen: *Seen) !void {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    var c = try fake.open(3);
    defer c.close();
    var opened = fake.currentHistory();
    var since = fake.countsNow();
    const faults = [_]RebuiltEngine.Fault{ .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict };
    for (0..steps) |step| {
        errdefer std.debug.print("seed {d}, step {d}, opened on {d}, engine in {d}\n", .{ seed, step, opened, fake.currentHistory() });
        const latched = c.reads.history_changed;
        // A latched client is closed and opened again, as the app does, now and then.
        if (latched and rnd.uintLessThan(u8, 3) == 0) {
            c.close();
            c = try fake.open(3);
            opened = fake.currentHistory();
            since = fake.countsNow();
            seen.reopened += 1;
            continue;
        }
        const before = fake.countsNow();
        const Op = enum { call, status, snapshot, drop, evict, rebuild };
        const op = rnd.enumValue(Op);
        var fault: RebuiltEngine.Fault = .none;
        if (rnd.uintLessThan(u8, 3) == 0) fault = faults[rnd.uintLessThan(usize, faults.len)];
        if (RebuiltEngine.rebuilds(fault) and !fake.canRebuild()) fault = .none;
        var called = false;
        var result: Error!void = {};
        switch (op) {
            .call => {
                fake.arm(fault);
                called = true;
                result = acceptedOf(c.call(&start_one));
            },
            .status => {
                fake.arm(fault);
                if (statusHistory(c)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .snapshot => {
                fake.arm(fault);
                if (snapshotHistory(c)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .drop => fake.dropNow(),
            .evict => fake.evictNow(),
            .rebuild => if (fake.canRebuild()) fake.rebuildNow(),
        }
        fake.arm(.none);
        errdefer std.debug.print("{t} with fault {t}: {any}\n", .{ op, fault, result });
        const after = fake.countsNow();
        try testing.expectEqual(RebuiltEngine.historyId(opened), c.history());
        try expectOnlyIn(&fake, opened, &since);
        switch (op) {
            .drop, .evict, .rebuild => continue,
            .call, .status, .snapshot => {},
        }
        if (latched) {
            seen.latched += 1;
            try testing.expectError(error.HistoryChanged, result);
            try testing.expectEqualDeep(before, after);
            continue;
        }
        const carried = after.carried_out[opened] - before.carried_out[opened];
        const same_history = fake.currentHistory() == opened;
        if (result) |_| {
            try testing.expectEqual(@as(u32, if (called) 1 else 0), carried);
        } else |err| switch (err) {
            // Only a rebuild ends a call or a read of a client that retries, and latches it.
            error.HistoryChanged => {
                seen.history_changed += 1;
                try testing.expect(!same_history and c.reads.history_changed);
                try testing.expectEqual(@as(u32, 0), carried);
            },
            error.OutcomeUnknown => {
                try testing.expect(called and carried <= 1);
                if (same_history) {
                    // Sent again after a drop, the call found its session evicted: the first
                    // send may have been carried out before the eviction.
                    seen.resent_evicted += 1;
                    try testing.expect(c.unresolved and !c.reads.history_changed);
                } else {
                    seen.outcome_unknown += 1;
                    try testing.expect(c.reads.history_changed);
                }
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => return err,
        }
    }
}

/// A call of the random test that the engine accepted. It never refuses one: a call sent again
/// into a session evicted since ends with `OutcomeUnknown`, never with the eviction.
fn acceptedOf(got: Error!api.Reply) Error!void {
    switch (try got) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {t}\n", .{code});
            return error.ProtocolViolation;
        },
    }
}

test "a client never carries out a call or reads in a history it was not opened on, random drops, evictions and rebuilds" {
    var seed_bytes: [8]u8 = undefined;
    try sys.randomBytes(&seed_bytes);
    const random_seed = std.mem.readInt(u64, &seed_bytes, .little);
    var seen: Seen = .{};
    for ([_]u64{ 1, 2, 3, 4, 5, 6, 7, random_seed }) |seed| try randomPinning(seed, 300, &seen);
    // Every way a step ends was reached.
    inline for (@typeInfo(Seen).@"struct".field_names) |name| {
        if (@field(seen, name) == 0) {
            std.debug.print("never seen: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

/// Every read of a latched read client fails at once, and none reaches the engine.
fn expectReadLatched(fake: *RebuiltEngine, r: *ReadClient, opened: u64) !void {
    try testing.expect(r.history_changed);
    try testing.expectEqual(RebuiltEngine.historyId(opened), r.history());
    const before = fake.countsNow();
    try testing.expectError(error.HistoryChanged, statusHistory(r));
    try testing.expectError(error.HistoryChanged, snapshotHistory(r));
    try testing.expectError(error.HistoryChanged, r.read(&.{ .computers = .list }));
    try testing.expectEqualDeep(before, fake.countsNow());
}

/// No session was registered, in any history, since `since`.
fn expectNoSession(fake: *RebuiltEngine, since: *const RebuiltEngine.Counts) !void {
    const counts = fake.countsNow();
    for (0..RebuiltEngine.histories_max) |h| {
        const registered = counts.registered[h] - since.registered[h];
        if (registered != 0) {
            std.debug.print("history {d}: {d} sessions registered by reads\n", .{ h, registered });
            return error.TestUnexpectedResult;
        }
    }
}

/// A socket that takes a connection and says nothing on it.
const Silent = struct {
    fake: RebuiltEngine = .{},
    fd: sys.Fd = -1,

    fn cancelOnceTaken(s: *Silent, c: *Client) void {
        while (true) {
            const ready = socket.pollReadable(s.fake.listen_fd, 5000) catch return c.cancel();
            if (!ready) return c.cancel();
            s.fd = (socket.acceptNext(s.fake.listen_fd) catch return c.cancel()) orelse continue;
            return c.cancel();
        }
    }
};

test "a cancel ends a client before it connects, and while it does" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    const opts: Options = .{ .retries = 50, .retry_delay_ms = 100, .io_timeout_ms = 30_000 };
    {
        defer fake.stop();
        const c = try Client.createAt(testing.allocator, .{ .local = fake.data() }, opts);
        defer c.close();
        c.cancel();
        try testing.expectError(error.EngineUnreachable, c.connect());
        try testing.expectEqual(0, fake.countsNow().accepted);
        // One that is not is as one opened at once.
        const other = try Client.createAt(testing.allocator, .{ .local = fake.data() }, opts);
        defer other.close();
        try other.connect();
        try testing.expectEqual(RebuiltEngine.historyId(1), other.history());
        try testing.expectEqual(1, fake.countsNow().registered[1]);
    }

    var tmp = try io.testdir.make();
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{tmp.path()}));
    var silent: Silent = .{};
    silent.fake.listen_fd = try socket.listen(try dataSocketPath(&buf, tmp.path()));
    defer sys.close(silent.fake.listen_fd);
    const c = try Client.createAt(testing.allocator, .{ .local = tmp.path() }, opts);
    defer c.close();
    const canceller = try std.Thread.spawn(.{}, Silent.cancelOnceTaken, .{ &silent, c });
    const t0 = try sys.tryAwakeNs();
    try testing.expectError(error.EngineUnreachable, c.connect());
    // Long before the engine's time to answer ran out.
    try testing.expect(try sys.tryAwakeNs() - t0 < 10 * std.time.ns_per_s);
    canceller.join();
    if (silent.fd >= 0) sys.close(silent.fd);
}

test "a read client opens no session, and is pinned to the history it opened on" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const r = try fake.openReader(3);
    defer r.close();
    try testing.expectEqual(RebuiltEngine.historyId(1), r.history());
    try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(r));
    try testing.expectEqual(RebuiltEngine.historyId(1), try snapshotHistory(r));
    // A drop is read through, in the same history.
    fake.dropNow();
    try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(r));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().answered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().connections[1]);
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, statusHistory(r));
    try expectReadLatched(&fake, r, 1);
    try expectOnlyIn(&fake, 1, &.{});
    // A read client opened again reads in the new history.
    const again = try fake.openReader(3);
    defer again.close();
    try testing.expectEqual(RebuiltEngine.historyId(2), try statusHistory(again));
    try expectNoSession(&fake, &.{});
}

/// How often each way a read of the random test can end was seen.
const ReadSeen = struct { through_drop: u32 = 0, history_changed: u32 = 0, latched: u32 = 0, reopened: u32 = 0 };

/// One random history of reads, drops, evictions and rebuilds against `fake`, a read client
/// checked after every step: nothing is registered in any history, nothing is read in a history
/// but the one it opened on, a read in that history succeeds through drops and evictions, and a
/// latched client reads no more.
fn randomReads(seed: u64, steps: usize, seen: *ReadSeen) !void {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    var r = try fake.openReader(3);
    defer r.close();
    var opened = fake.currentHistory();
    var since = fake.countsNow();
    const faults = [_]RebuiltEngine.Fault{ .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict };
    for (0..steps) |step| {
        errdefer std.debug.print("seed {d}, step {d}, opened on {d}, engine in {d}\n", .{ seed, step, opened, fake.currentHistory() });
        const latched = r.history_changed;
        if (latched and rnd.uintLessThan(u8, 3) == 0) {
            r.close();
            r = try fake.openReader(3);
            opened = fake.currentHistory();
            since = fake.countsNow();
            seen.reopened += 1;
            continue;
        }
        const before = fake.countsNow();
        const Op = enum { status, snapshot, drop, evict, rebuild };
        const op = rnd.enumValue(Op);
        var fault: RebuiltEngine.Fault = .none;
        if (rnd.uintLessThan(u8, 3) == 0) fault = faults[rnd.uintLessThan(usize, faults.len)];
        if (RebuiltEngine.rebuilds(fault) and !fake.canRebuild()) fault = .none;
        var result: Error!void = {};
        switch (op) {
            .status => {
                fake.arm(fault);
                if (statusHistory(r)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .snapshot => {
                fake.arm(fault);
                if (snapshotHistory(r)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .drop => fake.dropNow(),
            .evict => fake.evictNow(),
            .rebuild => if (fake.canRebuild()) fake.rebuildNow(),
        }
        fake.arm(.none);
        errdefer std.debug.print("{t} with fault {t}: {any}\n", .{ op, fault, result });
        try testing.expectEqual(RebuiltEngine.historyId(opened), r.history());
        try expectOnlyIn(&fake, opened, &since);
        try expectNoSession(&fake, &.{});
        switch (op) {
            .drop, .evict, .rebuild => continue,
            .status, .snapshot => {},
        }
        if (latched) {
            seen.latched += 1;
            try testing.expectError(error.HistoryChanged, result);
            try testing.expectEqualDeep(before, fake.countsNow());
            continue;
        }
        if (result) |_| {
            switch (fault) {
                .drop_before, .drop_after => seen.through_drop += 1,
                .none, .rebuild_before, .rebuild_after, .evict, .malformed_reply => {},
            }
        } else |err| switch (err) {
            // Only a rebuild ends a read of a client that retries, and latches it.
            error.HistoryChanged => {
                seen.history_changed += 1;
                try testing.expect(fake.currentHistory() != opened and r.history_changed);
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => return err,
        }
    }
}

test "a read client reads through drops, and never in a rebuilt engine, random drops and rebuilds" {
    var seed_bytes: [8]u8 = undefined;
    try sys.randomBytes(&seed_bytes);
    const random_seed = std.mem.readInt(u64, &seed_bytes, .little);
    var seen: ReadSeen = .{};
    for ([_]u64{ 1, 2, 3, 4, random_seed }) |seed| try randomReads(seed, 300, &seen);
    inline for (@typeInfo(ReadSeen).@"struct".field_names) |name| {
        if (@field(seen, name) == 0) {
            std.debug.print("never seen: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "a close ends a call that waits to connect again to an engine that is gone, at once" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    var stopped = false;
    defer if (!stopped) fake.stop();
    // Each try to connect again is followed by a long wait: a close must not sit it out.
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = 50, .retry_delay_ms = 10_000, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.stop();
    stopped = true;
    const Waiting = struct {
        fn run(cl: *Client, got: *?Error) void {
            _ = statusHistory(cl) catch |err| {
                got.* = err;
                return;
            };
        }
    };
    var got: ?Error = null;
    const t = try std.Thread.spawn(.{}, Waiting.run, .{ c, &got });
    // The read found the engine gone and waits to try again.
    sys.sleepMs(200);
    const t0 = try sys.tryAwakeNs();
    c.cancel();
    t.join();
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(?Error, error.EngineUnreachable), got);
    if (ms >= 1000) {
        std.debug.print("a cancel took {d} ms to end the call\n", .{ms});
        return error.TestUnexpectedResult;
    }
}

test "a send that fails on a frame it cannot read closes the connection, and the next call or read opens a new one" {
    const Next = enum { call, read };
    for ([_]Next{ .call, .read }) |next| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try expectAccepted(c.call(&start_one));
        // The header is refused, and the frame sent as its body is left unread.
        fake.arm(.malformed_reply);
        try testing.expectError(error.ProtocolViolation, c.call(&start_one));
        const closed = c.reads.conn.fd < 0;
        const before = fake.countsNow();
        switch (next) {
            .call => try expectAccepted(c.call(&start_one)),
            .read => try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(c)),
        }
        try testing.expect(closed);
        try testing.expectEqual(before.connections[1] + 1, fake.countsNow().connections[1]);
        const carried: u32 = switch (next) {
            .call => 2,
            .read => 1,
        };
        try testing.expectEqual(carried, fake.countsNow().carried_out[1]);
    }
}

test "a call whose new session is evicted too is refused, and its number and session are not used again" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.armEach(&.{ .evict, .evict });
    const reply = try c.call(&start_one);
    switch (reply) {
        .refused => |got| try testing.expectEqual(api.ErrorCode.session_evicted, got),
        .accepted => return error.TestUnexpectedResult,
    }
    // Sent once in each session, carried out in neither.
    try testing.expectEqual(@as(u32, 1), c.last_sends);
    try testing.expect(c.unresolved);
    try testing.expectEqual(@as(u64, 1), c.next_number);
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().registered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
}

test "a call sent again after a drop in the session that replaced an evicted one has an unknown outcome" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    // Evicted, sent in a new session and carried out, dropped before its reply, and sent again
    // into a session evicted since.
    fake.armEach(&.{ .evict, .drop_after, .evict });
    try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
    try testing.expectEqual(@as(u32, 2), c.last_sends);
    try testing.expect(c.unresolved);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().carried_out[1]);
}

test "a call whose session was evicted and whose new session failed to open leaves the next call a session of its own" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1);
    try testing.expectError(error.EngineUnreachable, c.call(&start_one));
    try testing.expect(c.unresolved);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 2), fake.countsNow().registered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
}

test "a new session on an engine that drops every register stops after its retries, waiting between them" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const retries = 3;
    const delay_ms = 20;
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = retries, .retry_delay_ms = delay_ms, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1000);
    const t0 = try sys.tryAwakeNs();
    try testing.expectError(error.EngineUnreachable, c.call(&start_one));
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(u32, retries + 1), fake.countsNow().registers_refused);
    try testing.expect(c.unresolved);
    // The connection left open is tried again at once; each new one after it is waited for.
    if (ms < (retries - 1) * delay_ms) {
        std.debug.print("{d} registers sent again in {d} ms\n", .{ retries, ms });
        return error.TestUnexpectedResult;
    }
}

test "a close ends a new session that waits to register again, at once" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = 50, .retry_delay_ms = 10_000, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1000);
    const Calling = struct {
        fn run(cl: *Client, got: *?Error) void {
            _ = cl.call(&start_one) catch |err| {
                got.* = err;
                return;
            };
        }
    };
    var got: ?Error = null;
    const t = try std.Thread.spawn(.{}, Calling.run, .{ c, &got });
    // The register on the open connection and the one on a new connection are dropped; the
    // next waits.
    var waited: u32 = 0;
    while (fake.countsNow().registers_refused < 2 and waited < 5000) : (waited += 1) sys.sleepMs(1);
    sys.sleepMs(50);
    const t0 = try sys.tryAwakeNs();
    c.cancel();
    t.join();
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(?Error, error.EngineUnreachable), got);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().registers_refused);
    if (ms >= 1000) {
        std.debug.print("a cancel took {d} ms to end the new session\n", .{ms});
        return error.TestUnexpectedResult;
    }
}

test "a cancelled client never connects again" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    c.cancel();
    const before = fake.countsNow().accepted;
    try testing.expectError(error.EngineUnreachable, statusHistory(c));
    // Long enough for the engine to accept a connection the client made.
    sys.sleepMs(100);
    try testing.expectEqual(before, fake.countsNow().accepted);
}

/// A private directory for the stand-in ssh of a test.
fn sshTestDir(buf: *sys.PathBuf) ![:0]const u8 {
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    const dir = try sys.pathZ(buf, "{s}/ravine-client-ssh-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
    try sys.mkdirPrivate(dir);
    return dir;
}

/// What the system answers when asked for a child of this process that ended: `CHILD` when it
/// has none left, running or waiting for its exit to be taken.
fn askForChild() std.c.E {
    var status: c_int = 0;
    return std.c.errno(std.c.waitpid(-1, &status, std.c.W.NOHANG));
}

test "a host that does not answer over ssh is an engine that is not reached, and no ssh is left behind" {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sshTestDir(&dir_buf);
    var ssh_buf: sys.PathBuf = undefined;
    // What ssh does for a host it cannot reach: it ends with 255 and carries nothing.
    const down = try remote.writeFakeSsh(dir, "ssh", "exit 255", &ssh_buf);
    defer {
        _ = std.c.unlink(down.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    const opts: Options = .{ .retries = 0, .io_timeout_ms = 5000, .ssh_path = down };
    try testing.expectError(error.EngineUnreachable, Client.connectSsh(testing.allocator, "me@devbox", null, opts));
    try testing.expectError(error.EngineUnreachable, ReadClient.connectSsh(testing.allocator, "me@devbox", "/srv/ravine", opts));
    try testing.expectError(error.EngineUnreachable, Follower.openAt(testing.allocator, .{ .ssh = .{ .target = "me@devbox" } }, opts));
    // Each session's exit was taken when its connection closed.
    try testing.expectEqual(std.c.E.CHILD, askForChild());
}

test "a line the server's shell prints for every command does not hide its engine" {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sshTestDir(&dir_buf);
    defer sys.removeTreeQuiet(testing.allocator, dir, 2);
    const frame = try testing.allocator.create(socket.FrameBuf);
    defer testing.allocator.destroy(frame);
    const welcome: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(7), .last_event = @fromBackingInt(1), .nonce = @splat(9) };
    try sys.writeFileAtomic(dir, "welcome", socket.encodeMessage(frame, .welcome, 0, 0, &socket.no_nonce, &welcome));
    for ([_][]const u8{ "", "echo 'Welcome to devbox'\n", "printf '\\033]0;devbox\\007'\n" }, 0..) |said, i| {
        var body_buf: [sys.path_max + 128]u8 = undefined;
        var name_buf: [16]u8 = undefined;
        var ssh_buf: sys.PathBuf = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{s}cat '{s}/welcome'\nexec cat >/dev/null", .{ said, dir });
        const fake = try remote.writeFakeSsh(dir, try std.fmt.bufPrint(&name_buf, "ssh-{d}", .{i}), body, &ssh_buf);
        const client = try ReadClient.connectSsh(testing.allocator, "me@devbox", null, .{ .retries = 0, .io_timeout_ms = 20_000, .ssh_path = fake });
        defer client.close();
        try testing.expectEqual(@as(u128, 7), @backingInt(client.history()));
    }
}

test "a read from a server that went away is given up in time, however many tries are left" {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sshTestDir(&dir_buf);
    defer sys.removeTreeQuiet(testing.allocator, dir, 2);
    const frame = try testing.allocator.create(socket.FrameBuf);
    defer testing.allocator.destroy(frame);
    const welcome: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(7), .last_event = @fromBackingInt(1), .nonce = @splat(9) };
    try sys.writeFileAtomic(dir, "welcome", socket.encodeMessage(frame, .welcome, 0, 0, &socket.no_nonce, &welcome));
    // It is reached once. After that ssh takes its time to say that it is not.
    var body_buf: [2 * sys.path_max + 128]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try remote.writeFakeSsh(dir, "ssh", try std.fmt.bufPrint(&body_buf, "cd '{s}'\nif mkdir reached 2>/dev/null; then exec cat welcome; fi\nsleep 0.3\nexit 255", .{dir}), &ssh_buf);
    const client = try ReadClient.connectSsh(testing.allocator, "me@devbox", null, .{ .retries = 200, .retry_delay_ms = 1, .reconnect_ms = 400, .io_timeout_ms = 20_000, .ssh_path = fake });
    defer client.close();
    const deadline = try socket.Deadline.afterMs(20_000);
    try testing.expectError(error.EngineUnreachable, client.readActionReplyBorrowed(.engine, .status, &{}));
    try testing.expect(!deadline.expired());
}

test "a target or a data directory ssh or a shell would read as more than a word runs no ssh" {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sshTestDir(&dir_buf);
    var ran_buf: sys.PathBuf = undefined;
    const ran = try sys.pathZ(&ran_buf, "{s}/ran", .{dir});
    var body: [sys.path_max + 32]u8 = undefined;
    var ssh_buf: sys.PathBuf = undefined;
    const marks = try remote.writeFakeSsh(dir, "ssh", try std.fmt.bufPrint(&body, "touch '{s}'\nexit 255", .{ran}), &ssh_buf);
    defer {
        _ = std.c.unlink(ran.ptr);
        _ = std.c.unlink(marks.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    const opts: Options = .{ .retries = 0, .io_timeout_ms = 5000, .ssh_path = marks };
    const hostile = [_]Target.Ssh{
        .{ .target = "-oProxyCommand=touch /tmp/owned" },
        .{ .target = "devbox; id" },
        .{ .target = "" },
        .{ .target = "devbox", .remote_data = "/srv/ravine; id" },
        .{ .target = "devbox", .remote_data = "$(id)" },
        .{ .target = "devbox", .remote_data = "--help" },
        .{ .target = "devbox", .remote_ravine = "/bin/ravine; id" },
        .{ .target = "devbox", .remote_ravine = "relative/ravine" },
    };
    for (hostile) |t| {
        try testing.expectError(error.EngineUnreachable, Client.openAt(testing.allocator, .{ .ssh = t }, opts));
        try testing.expectError(error.EngineUnreachable, ReadClient.openAt(testing.allocator, .{ .ssh = t }, opts));
        try testing.expectError(error.EngineUnreachable, Follower.createAt(testing.allocator, .{ .ssh = t }, opts));
    }
    try testing.expectError(error.NotFound, sys.stat(ran));
    // A valid remote_ravine_path is passed to ssh as the first word of the remote command.
    var cmd_buf: [5][]const u8 = undefined;
    const words = Conn.relayCommand(&cmd_buf, "/home/u/.local/bin/ravine", "/srv/ravine");
    try testing.expectEqual(@as(usize, 5), words.len);
    try testing.expectEqualStrings("/home/u/.local/bin/ravine", words[0]);
    try testing.expectEqualStrings("engine", words[1]);
    try testing.expectEqualStrings("relay", words[2]);
    try testing.expectEqualStrings("--data", words[3]);
    try testing.expectEqualStrings("/srv/ravine", words[4]);
    // The stand-in itself runs when the words are ones a session takes: the test tells the two apart.
    try testing.expectError(error.EngineUnreachable, Client.connectSsh(testing.allocator, "devbox", "/srv/ravine", opts));
    _ = try sys.stat(ran);
    try testing.expectEqual(std.c.E.CHILD, askForChild());
}

const VersionListener = struct {
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    reply_mode: enum { welcome_v8, released_v9, future_header_v11, error_version_unsupported },
    seen_header_version: u16 = 0,
    seen_versions: api.List(u16, 8) = .{},

    fn start(self: *VersionListener) !std.Thread {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "{s}/ravine-ver-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
        self.dir_len = dir.len;
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{dir}));
        self.listen_fd = try socket.listen(try dataSocketPath(&buf, dir));
        return std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *VersionListener) void {
        const ready = socket.pollReadable(self.listen_fd, 5000) catch return;
        if (!ready) return;
        const fd = (socket.acceptNext(self.listen_fd) catch return) orelse return;
        defer sys.close(fd);
        socket.setTimeouts(fd, 2000);
        const buf = testing.allocator.create(socket.FrameBuf) catch return;
        defer testing.allocator.destroy(buf);
        var count: u64 = 0;
        switch (socket.readFrame(fd, buf, &count)) {
            .message => |msg| {
                self.seen_header_version = msg.header.version;
                var hello: api.Hello = undefined;
                socket.decodeBody(.hello, &msg, &hello) catch return;
                self.seen_versions = hello.versions;
                switch (self.reply_mode) {
                    // The engine of v0.1.0-preview.1: it reads no header of a version but 9, that of a
                    // hello included, and answers such a hello before it reads what it offers.
                    .released_v9 => {
                        if (msg.header.version != 9 or std.mem.indexOfScalar(u16, hello.versions.constSlice(), 9) == null) {
                            const em: api.ErrorMsg = .{ .code = .version_unsupported };
                            socket.sendMessageVersioned(fd, buf, 9, .error_msg, 0, 0, &socket.no_nonce, &em) catch return;
                            return;
                        }
                        const w: api.Welcome = .{ .version = 9, .history = @fromBackingInt(77), .last_event = @fromBackingInt(0), .nonce = @splat(0x33) };
                        socket.sendMessageVersioned(fd, buf, 9, .welcome, 0, 0, &socket.no_nonce, &w) catch return;
                    },
                    .welcome_v8 => {
                        const w: api.Welcome = .{
                            .version = 8,
                            .history = @fromBackingInt(77),
                            .last_event = @fromBackingInt(0),
                            .nonce = @splat(0x33),
                        };
                        socket.sendMessageVersioned(fd, buf, 8, .welcome, 0, 0, &socket.no_nonce, &w) catch return;
                    },
                    .future_header_v11 => {
                        const em: api.ErrorMsg = .{ .code = .version_unsupported };
                        socket.sendMessageVersioned(fd, buf, 11, .error_msg, 0, 0, &socket.no_nonce, &em) catch return;
                    },
                    .error_version_unsupported => {
                        const em: api.ErrorMsg = .{ .code = .version_unsupported };
                        socket.sendMessageVersioned(fd, buf, api.version, .error_msg, 0, 0, &socket.no_nonce, &em) catch return;
                    },
                }
            },
            .closed, .bad, .refuse => {},
        }
    }

    fn stop(self: *VersionListener) void {
        sys.close(self.listen_fd);
        const dir = self.dir[0..self.dir_len :0];
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "run/engine.sock", "run" }) |rel| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, rel }) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            _ = std.c.unlink(p.ptr);
            _ = std.c.rmdir(p.ptr);
        }
        _ = std.c.rmdir(dir.ptr);
    }
};

test "client handshake offers versions_read by default, accepts negotiated v8 welcome, and maps breaking v11 header or version_unsupported to error.VersionUnsupported" {
    // Negotiated v8 welcome succeeds and sets negotiatedVersion() == 8.
    {
        var listener: VersionListener = .{ .reply_mode = .welcome_v8 };
        const thread = try listener.start();
        defer listener.stop();
        const rc = try ReadClient.open(testing.allocator, listener.dir[0..listener.dir_len], .{
            .retries = 0,
            .io_timeout_ms = 2000,
        });
        defer rc.close();
        thread.join();
        try testing.expectEqual(@as(u16, 9), listener.seen_header_version);
        try testing.expectEqualSlices(u16, &api.versions_read, listener.seen_versions.constSlice());
        try testing.expectEqual(@as(u16, 8), rc.negotiatedVersion());
    }
    // Server replying with future header version 11 maps .refuse(.version_unsupported) to error.VersionUnsupported.
    {
        var listener: VersionListener = .{ .reply_mode = .future_header_v11 };
        const thread = try listener.start();
        defer listener.stop();
        try testing.expectError(error.VersionUnsupported, ReadClient.open(testing.allocator, listener.dir[0..listener.dir_len], .{
            .retries = 0,
            .io_timeout_ms = 2000,
        }));
        thread.join();
    }
    // Server replying ErrorMsg(.version_unsupported) fails closed with error.VersionUnsupported.
    {
        var listener: VersionListener = .{ .reply_mode = .error_version_unsupported };
        const thread = try listener.start();
        defer listener.stop();
        try testing.expectError(error.VersionUnsupported, ReadClient.open(testing.allocator, listener.dir[0..listener.dir_len], .{
            .retries = 0,
            .io_timeout_ms = 2000,
            .offered_versions = &.{11},
        }));
        thread.join();
        try testing.expectEqual(@as(u16, 11), listener.seen_header_version);
    }
}

test "an engine of the released preview.1, which reads version 9 headers only, welcomes this client" {
    var listener: VersionListener = .{ .reply_mode = .released_v9 };
    const thread = try listener.start();
    defer listener.stop();
    const opened = ReadClient.open(testing.allocator, listener.dir[0..listener.dir_len], .{ .retries = 0, .io_timeout_ms = 2000 });
    thread.join();
    const rc = try opened;
    defer rc.close();
    try testing.expectEqual(@as(u16, 9), rc.negotiatedVersion());
    // What it offers still ends with the newest, so an engine that speaks it chooses it.
    try testing.expectEqualSlices(u16, &api.versions_read, listener.seen_versions.constSlice());
}

test "a follower told to start again while a sign of life is owed takes the state, not that answer, for the state" {
    const gpa = testing.allocator;
    const state = try gpa.create(core.State);
    defer gpa.destroy(state);
    core.invariants.fixture(state);
    const whole = try gpa.create(Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    const bytes = try gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
    defer gpa.free(bytes);
    const chunk = try gpa.create(api.StateChunk);
    defer gpa.destroy(chunk);
    chunk.* = .{ .history = whole.history, .event_seq = whole.seq, .index = 0, .count = 1, .bytes = try .init(try api.encodeToBuffer(Projection, whole, bytes)) };
    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    reply.* = .{ .read = .{ .refused = .session_evicted } };
    const resync: api.Resync = .{ .history = whole.history, .last_event = whole.seq };

    var ends: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
    for (ends) |end| socket.makeRoom(end, 2 * socket.frame_size_max);
    defer sys.close(ends[1]);
    socket.setTimeouts(ends[1], 20_000);
    const f = try Follower.createAt(gpa, .{ .ssh = .{ .target = "me@devbox" } }, .{ .follow_quiet_ms = 0 });
    defer f.close();
    f.conn.fd = ends[0];
    socket.setTimeouts(ends[0], 20_000);
    f.heard();
    // The follower asks. The engine had already said to start again, and answers what it is asked in turn.
    try testing.expect(try f.poll(0) == .none);
    try testing.expect(f.owes_answer);
    const buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(buf);
    try socket.sendMessage(ends[1], buf, .resync, 0, 0, &socket.no_nonce, &resync);
    try socket.sendMessage(ends[1], buf, .reply, 0, 0, &socket.no_nonce, reply);
    try socket.sendMessage(ends[1], buf, .state, 0, 0, &socket.no_nonce, chunk);
    try testing.expect(try f.poll(1_000) == .resynced);
    try testing.expect(!f.owes_answer);
    try testing.expectEqualSlices(u8, &core.projection.digest(whole), &core.projection.digest(f.view()));
}

test "an event of a row the client holds already is not followed, and nothing of it is shown" {
    const gpa = testing.allocator;
    const state = try gpa.create(core.State);
    defer gpa.destroy(state);
    core.invariants.fixture(state);
    const whole = try gpa.create(Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    const f = try Follower.create(gpa, "/nowhere", .{});
    defer f.close();
    f.following.resetTo(whole);
    const row = &whole.computers.items[0];
    const sent = try gpa.create(api.Events);
    defer gpa.destroy(sent);
    sent.history = whole.history;
    sent.records.len = 0;
    try sent.records.append(.{
        .seq = @fromBackingInt(@backingInt(whole.seq) + 1),
        .ends_input = true,
        .event = .{ .computer_added = .{
            .computer = row.id,
            .name = row.name,
            .state = .running,
            .network_mode = row.network_mode,
            .parent_computer = null,
            .parent_checkpoint = null,
            .op = null,
        } },
    });
    const buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(buf);
    const frame = socket.encodeMessage(buf, .events, 0, 0, &socket.no_nonce, sent);
    const body = buf[api.header_size..frame.len];
    const got = f.receive(&.{
        .header = .{ .version = api.version, .kind = .events, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = 0, .number = 0 },
        .body = body,
    });
    try testing.expectError(error.ProtocolViolation, got);
    try testing.expectEqual(@as(usize, 0), f.applied.items.len);
    try testing.expectEqual(whole.computers.len, f.view().computers.len);
    try testing.expect(core.invariants.projectionHolds(f.view()));
}

test "a record of more pages than a list of rows may have is read to its end" {
    var fake: RebuiltEngine = .{ .record_lines = pages_max + 10 };
    try fake.start();
    defer fake.stop();
    const reader = try fake.openReader(0);
    defer reader.close();
    var pages: RecordPages = .init(reader, .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null });
    defer pages.deinit();
    var read: u64 = 0;
    while (try pages.next()) |page| switch (page) {
        .ok => read += 1,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(fake.record_lines, read);
}

test "appendChunk rejects mixed chunk stream kinds with ProtocolViolation" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var stream: ?ChunkStream = null;
    var expected: u16 = 0;
    var index: u16 = 0;
    try testing.expectEqual(@as(?[]u8, null), try appendChunk(testing.allocator, &out, &stream, &expected, &index, .state, .{ .index = 0, .count = 2, .bytes = "ab" }));
    try testing.expectError(error.ProtocolViolation, appendChunk(testing.allocator, &out, &stream, &expected, &index, .panels_list, .{ .index = 1, .count = 2, .bytes = "cd" }));
}

test "a page of a record that holds no line and says there is more ends the read" {
    var fake: RebuiltEngine = .{ .record_lines = std.math.maxInt(u64), .record_page = "x" };
    try fake.start();
    defer fake.stop();
    const reader = try fake.openReader(0);
    defer reader.close();
    var pages: RecordPages = .init(reader, .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 3, .after_seq = null });
    defer pages.deinit();
    try testing.expectError(error.ProtocolViolation, pages.next());
}

test "the key of a preview is left in no byte of the connection's buffer, whether its reply reads or not" {
    const key = "PREVIEW-KEY-7781-" ++ @as([47]u8, @splat('k'));
    const Sent = enum { whole, cut, trailing, bad_sum, other_version };
    const buf = try testing.allocator.create(socket.FrameBuf);
    defer testing.allocator.destroy(buf);
    const frame = try testing.allocator.create(socket.FrameBuf);
    defer testing.allocator.destroy(frame);
    const reply = try testing.allocator.create(api.ReplyBody);
    defer testing.allocator.destroy(reply);
    reply.* = .{ .read = .{ .ports_preview_key = .{ .key = try .init(key) } } };
    for (std.enums.values(Sent)) |sent| {
        errdefer std.debug.print("a reply sent {t}\n", .{sent});
        var ends: [2]c_int = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer for (ends) |fd| sys.close(fd);
        @memset(frame, 0);
        const body = try api.encodeToBuffer(api.ReplyBody, reply, frame[api.header_size..]);
        const len = switch (sent) {
            .whole, .bad_sum, .other_version => body.len,
            .cut => body.len - 1,
            .trailing => body.len + 1,
        };
        const version = if (sent == .other_version) api.version - 1 else api.version;
        const bytes = socket.encodeRawVersioned(frame, version, .reply, 0, 0, &socket.no_nonce, len);
        if (sent == .bad_sum) frame[bytes.len - 1] ^= 1;
        try testing.expectEqual(@as(isize, @intCast(bytes.len)), std.c.write(ends[1], bytes.ptr, bytes.len));

        @memset(buf, 0);
        var conn: Conn = .{ .fd = ends[0], .buf = buf };
        var slot: ?*api.ReplyBody = null;
        defer if (slot) |r| testing.allocator.destroy(r);
        const asked = try api.encodeReadAction(@fromBackingInt(1), .ports, .preview_key, &.{ .port = @fromBackingInt(3) }, buf[api.header_size..]);
        const got = readBodyOn(testing.allocator, &conn, &slot, asked.len, null, true);
        if (sent == .whole) {
            const answer = try got;
            try testing.expectEqualStrings(key, answer.reply.ports_preview_key.key.slice());
        } else try testing.expect(std.meta.isError(got));
        try testing.expect(std.mem.indexOf(u8, buf, key[0..8]) == null);
        try testing.expect(std.mem.indexOf(u8, buf, key[key.len - 8 ..]) == null);
    }
}

test "rogue ports_preview_key replies are rejected and wiped across readBodyOn, sendReply, stopEngineOn, and Follower.resync" {
    const gpa = testing.allocator;
    const key = "ROGUE-PREVIEW-CANARY-9912-" ++ @as([38]u8, @splat('q'));
    const frame = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(frame);
    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    reply.* = .{ .read = .{ .ports_preview_key = .{ .key = try .init(key) } } };
    const body = try api.encodeToBuffer(api.ReplyBody, reply, frame[api.header_size..]);
    const raw_reply = socket.encodeRawVersioned(frame, api.version, .reply, 0, 1, &socket.no_nonce, body.len);

    // 1. Unexpected ports_preview_key on non-preview_key read (record.query / engine.status) via readBodyOn:
    // must NOT leave canary in conn.buf OR reply_slot.*.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer for (ends) |fd| sys.close(fd);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const buf = try gpa.create(socket.FrameBuf);
        defer gpa.destroy(buf);
        @memset(buf, 0);
        var conn: Conn = .{ .fd = ends[0], .buf = buf };
        var slot: ?*api.ReplyBody = null;
        defer if (slot) |r| {
            std.crypto.secureZero(u8, std.mem.asBytes(r));
            gpa.destroy(r);
        };
        const asked = try api.encodeReadAction(@fromBackingInt(1), .engine, .status, &{}, buf[api.header_size..]);
        const got = readBodyOn(gpa, &conn, &slot, asked.len, null, false);
        try testing.expectError(error.ProtocolViolation, got);
        try testing.expect(std.mem.indexOf(u8, buf, key[0..16]) == null);
        if (slot) |r| try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(r), key[0..16]) == null);
    }

    // 2. Unexpected ports_preview_key on stopEngineOn: must wipe BOTH conn.buf and reply_slot.*.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer for (ends) |fd| sys.close(fd);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const buf = try gpa.create(socket.FrameBuf);
        defer gpa.destroy(buf);
        @memset(buf, 0);
        var conn: Conn = .{ .fd = ends[0], .buf = buf };
        var slot: ?*api.ReplyBody = null;
        defer if (slot) |r| {
            std.crypto.secureZero(u8, std.mem.asBytes(r));
            gpa.destroy(r);
        };
        var sent = false;
        try testing.expectError(error.ProtocolViolation, stopEngineOn(gpa, &conn, &slot, @fromBackingInt(1), false, true, &sent));
        try testing.expect(std.mem.indexOf(u8, buf, key[0..16]) == null);
        if (slot) |r| try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(r), key[0..16]) == null);
    }

    // 3. Unexpected ports_preview_key on Client.sendReply: must wipe BOTH conn.buf and reply_slot.*.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const c = try Client.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer c.close();
        c.reads.conn.fd = ends[0];
        c.session = @fromBackingInt(1);
        c.reads.pinned = @fromBackingInt(1);
        const call_req: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
        const req_body = try c.encodeRequest(&call_req);
        try testing.expectError(error.ProtocolViolation, c.sendReply(req_body, 1));
        try testing.expect(std.mem.indexOf(u8, c.reads.conn.buf, key[0..16]) == null);
        if (c.reads.reply) |r| try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(r), key[0..16]) == null);
    }

    // 4. Unexpected ports_preview_key during Follower.resync: freed tmp_reply must be wiped BEFORE free.
    {
        const WipeWatch = struct {
            inner: std.mem.Allocator,
            needle: []const u8,
            leaked_on_free: bool = false,

            fn allocator(self: *@This()) std.mem.Allocator {
                return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
            }
            fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.inner.rawAlloc(len, alignment, ra);
            }
            fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.inner.rawResize(memory, alignment, new_len, ra);
            }
            fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.inner.rawRemap(memory, alignment, new_len, ra);
            }
            fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (std.mem.indexOf(u8, memory, self.needle) != null) self.leaked_on_free = true;
                self.inner.rawFree(memory, alignment, ra);
            }
        };
        var watch: WipeWatch = .{ .inner = gpa, .needle = key[0..16] };
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const f = try Follower.createAt(watch.allocator(), .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer f.close();
        f.conn.fd = ends[0];
        try testing.expectError(error.ProtocolViolation, f.resync());
        try testing.expect(!watch.leaked_on_free);
        try testing.expect(std.mem.indexOf(u8, f.conn.buf, key[0..16]) == null);
    }
}

test "H-1a/H-1b: preview key wiped from borrowed reply and truncated/bad follower/sendReply buffers" {
    const gpa = testing.allocator;
    const key = "H1AB-PREVIEW-CANARY-7741-" ++ @as([39]u8, @splat('z'));
    const frame = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(frame);
    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    reply.* = .{ .read = .{ .ports_preview_key = .{ .key = try .init(key) } } };
    const body = try api.encodeToBuffer(api.ReplyBody, reply, frame[api.header_size..]);
    const raw_reply = socket.encodeRawVersioned(frame, api.version, .reply, 0, 1, &socket.no_nonce, body.len);

    // 1. ReadClient.readAction(.ports, .preview_key, ...) -> cloneBorrowed must wipe borrowed self.reply.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const c = try Client.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer c.close();
        c.reads.conn.fd = ends[0];
        c.reads.pinned = @fromBackingInt(1);
        const ans = try c.reads.readAction(.ports, .preview_key, &.{ .port = @fromBackingInt(3) });
        defer ans.deinit(gpa);
        try testing.expect(std.mem.indexOf(u8, c.reads.conn.buf, key[0..16]) == null);
        try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(c.reads.reply.?), key[0..16]) == null);
    }

    // 2. ReadClient.readReply on preview_key must wipe borrowed self.reply after cloning.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const c = try Client.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer c.close();
        c.reads.conn.fd = ends[0];
        c.reads.pinned = @fromBackingInt(1);
        const call_req = try gpa.create(api.ReadCall);
        defer gpa.destroy(call_req);
        call_req.* = .{ .ports = .{ .preview_key = .{ .port = @fromBackingInt(3) } } };
        const owned = try c.reads.readReply(call_req);
        defer {
            wipeReadReplyPreviewKey(owned);
            gpa.destroy(owned);
        }
        try testing.expect(std.mem.indexOf(u8, c.reads.conn.buf, key[0..16]) == null);
        try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(c.reads.reply.?), key[0..16]) == null);
    }

    // 3. BorrowedAnswer.deinit must wipe borrowed self.reply when holding ports_preview_key.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len));
        const c = try Client.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer c.close();
        c.reads.conn.fd = ends[0];
        c.reads.pinned = @fromBackingInt(1);
        const borrowed = try c.reads.readActionBorrowed(.ports, .preview_key, &.{ .port = @fromBackingInt(3) });
        borrowed.deinit(gpa);
        try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(c.reads.reply.?), key[0..16]) == null);
    }

    // 4. Follower.takeAnswer on truncated preview-key frame (.closed) must wipe conn.buf.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len - 2)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len - 2));
        sys.close(ends[1]);
        const f = try Follower.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer f.close();
        f.conn.fd = ends[0];
        try testing.expectError(error.EngineUnreachable, f.takeAnswer());
        try testing.expect(std.mem.indexOf(u8, f.conn.buf, key[0..16]) == null);
    }

    // 5. Follower.poll on truncated preview-key frame (.closed -> Ok(.none)) must wipe conn.buf.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len - 2)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len - 2));
        sys.close(ends[1]);
        const f = try Follower.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer f.close();
        f.conn.fd = ends[0];
        const upd = try f.poll(50);
        try testing.expectEqual(Update.none, upd);
        try testing.expect(std.mem.indexOf(u8, f.conn.buf, key[0..16]) == null);
    }

    // 6. Client.sendReply on truncated preview-key frame (.closed) must wipe conn.buf.
    {
        var ends: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
        defer sys.close(ends[1]);
        try testing.expectEqual(@as(isize, @intCast(raw_reply.len - 2)), std.c.write(ends[1], raw_reply.ptr, raw_reply.len - 2));
        try testing.expectEqual(@as(c_int, 0), std.c.shutdown(ends[1], std.c.SHUT.WR));
        const c = try Client.createAt(gpa, .{ .local = "/nowhere" }, .{ .retries = 0 });
        defer c.close();
        c.reads.conn.fd = ends[0];
        c.session = @fromBackingInt(1);
        c.reads.pinned = @fromBackingInt(1);
        const call_req: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
        const req_body = try c.encodeRequest(&call_req);
        try testing.expectError(error.OutcomeUnknown, c.sendReply(req_body, 1));
        try testing.expect(std.mem.indexOf(u8, c.reads.conn.buf, key[0..16]) == null);
    }
}

test "L3b: readBodyOn wipes conn.buf wire bytes after decoding a ports_preview_key reply" {
    const gpa = testing.allocator;
    var ends: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[0]);
    defer sys.close(ends[1]);

    const canary = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
    const send_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(send_buf);
    const reply = try gpa.create(api.ReplyBody);
    defer gpa.destroy(reply);
    reply.* = .{ .read = .{ .ports_preview_key = .{ .key = try api.PreviewKeyText.init(canary) } } };
    try socket.sendMessage(ends[1], send_buf, .reply, 0, 0, &socket.no_nonce, reply);

    const conn_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(conn_buf);
    var conn: Conn = .{
        .fd = ends[0],
        .buf = conn_buf,
        .history = @fromBackingInt(1),
        .nonce = socket.no_nonce,
        .negotiated_version = api.version,
    };
    const req_body = try api.encodeReadAction(conn.history, .ports, .preview_key, &.{ .port = @fromBackingInt(7) }, conn.buf[api.header_size..]);
    var reply_slot: ?*api.ReplyBody = null;
    defer if (reply_slot) |slot| {
        std.crypto.secureZero(u8, std.mem.asBytes(slot));
        gpa.destroy(slot);
    };
    const got = try readBodyOn(gpa, &conn, &reply_slot, req_body.len, null, true);
    switch (got) {
        .reply => |rr| switch (replyAs(.ports_preview_key, rr)) {
            .answer => |pk| switch (pk.*) {
                .key => |*k| try testing.expectEqualStrings(canary, k.slice()),
                .none, .forgotten => return error.TestUnexpectedResult,
            },
            .refused, .other => return error.TestUnexpectedResult,
        },
        .bytes => return error.TestUnexpectedResult,
    }
    try testing.expect(std.mem.indexOf(u8, conn.buf, canary) == null);
}
