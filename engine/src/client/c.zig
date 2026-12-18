//! The C interface of the client (`engine-client`, `mvp-api`), as `include/ravine_client.h`
//! declares it: handles are ids checked on every call, never pointers; every buffer handed out
//! is an owned copy, registered here and freed once with `ravine_buf_free`; every call returns its
//! own status. The root of `libravine_client`.

const std = @import("std");
const build_info = @import("build_info");
const engine = @import("engine");
const io = @import("io");
const ssh = @import("ssh");
const client_mod = @import("client");
/// Data-only extensions, read by `ravine_extension_manifest_read`; public for its tests, which
/// hold its answers to the manifests Ravine ships and to every refusal.
pub const extensions = @import("extensions");
pub const build_version: []const u8 = build_info.version;

const api = engine.api;
const sys = io.sys;
const json = io.json;
const Client = client_mod.Client;
const ReadClient = client_mod.ReadClient;
const Follower = client_mod.Follower;

pub const RavineStr = extern struct { ptr: ?[*]const u8, len: usize };
pub const RavineBuf = extern struct { ptr: ?[*]u8, len: usize };
pub const RavineStatus = extern struct { code: i32, message: RavineBuf };
/// What to copy from your Mac into a computer, once: `source` an absolute path on your Mac,
/// `dest` a path relative to the computer's home.
pub const RavineImportSpec = extern struct {
    source: RavineStr,
    dest: RavineStr,
    include_ignored: bool,
    include_env: bool,
    https_remotes: bool,
};
pub const RavineAccepted = extern struct {
    op: u64,
    computer: u64,
    secret: u64,
    checkpoint: u64,
    link: u64,
    port: u64,
    host_port: u16,
    /// For `secrets.add` and `secrets.attach`: what the engine holds of the secret, as
    /// `{"v":9,...}`, owned by the caller; `{NULL, 0}` for the other calls.
    details_json: RavineBuf,
};
pub const RavineClient = u64;
pub const RavineOptI64 = extern struct { present: bool, value: i64 };
pub const RavineOptU32 = extern struct { present: bool, value: u32 };
pub const RavineOptU64 = extern struct { present: bool, value: u64 };
pub const RavineFollow = extern struct {
    kind: i32,
    history_hi: u64,
    history_lo: u64,
    seq: u64,
    events: u32,
    events_json: RavineBuf,
};

/// The client's own failures, after the engine's (`api.ErrorCode`), which keep their numbers.
pub const Code = enum(i32) {
    ok = 0,
    invalid_handle = 1001,
    handle_closed = 1002,
    invalid_argument = 1003,
    out_of_memory = 1004,
    not_initialized = 1005,
    already_initialized = 1006,
    left_open = 1007,
    protocol_violation = 1008,
    invalid_buffer = 1009,
    socket_path_too_long = 1010,
    /// The engine was rebuilt with another history than the one the handle opened on. The
    /// handle stays open and fails every call but a follow or a snapshot: the caller closes it
    /// with `ravine_client_close` and opens a new one, which works in the new history.
    history_changed = 1011,
};

pub const follow_none: i32 = 0;
pub const follow_events: i32 = 1;
pub const follow_resync: i32 = 2;

const Entry = struct {
    refs: u32 = 0,
    closed: bool = false,
    call_mutex: sys.Mutex = .{},
    /// Guards `follower` being set, `shown` and `owes_resync`; never held while waiting for the
    /// engine.
    follow_mutex: sys.Mutex = .{},
    /// Lets one `ravine_engine_follow` at a time use the follower: wait on its connection, connect
    /// it again and apply what came, all without `follow_mutex`.
    wait_mutex: sys.Mutex = .{},
    where: Where,
    client: *Client,
    follower: ?*Follower = null,
    /// What `ravine_engine_snapshot` hands out: the state the follower showed when the last follow
    /// ended, or when it was made, taken by the core's follower as every state a client shows
    /// is. Set with `follower`.
    shown: ?*engine.core.projection.Follower = null,
    /// Events were applied that the caller was not handed: the next follow says `RESYNC`.
    owes_resync: bool = false,
    /// The followers calls are making for this entry and have not set as `follower` yet, so
    /// that a close wakes them while they connect. Guarded by `g.mutex`.
    connecting: ?*Connecting = null,
};

/// Where a handle's engine is, in texts the handle owns: its follower is opened there too.
const Where = union(enum) {
    /// The data directory of an engine on this machine.
    local: []u8,
    /// The ssh target of another machine, the engine's data directory there, and optional absolute
    /// `ravine` binary path there.
    ssh: struct { target: []u8, remote_data: ?[]u8, remote_ravine: ?[]u8 },

    fn target(self: *const Where) client_mod.Target {
        return switch (self.*) {
            .local => |data| .{ .local = data },
            .ssh => |s| .{ .ssh = .{ .target = s.target, .remote_data = s.remote_data, .remote_ravine = s.remote_ravine } },
        };
    }

    fn free(self: *const Where, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .local => |data| gpa.free(data),
            .ssh => |s| {
                gpa.free(s.target);
                if (s.remote_data) |d| gpa.free(d);
                if (s.remote_ravine) |p| gpa.free(p);
            },
        }
    }
};

/// A follower a call is making, listed in its entry while it connects.
const Connecting = struct {
    f: *Follower,
    next: ?*Connecting = null,
};

const Global = struct {
    mutex: sys.Mutex = .{},
    initialized: bool = false,
    /// `ravine_client_deinit` is under way: no handle is opened or used.
    shutting_down: bool = false,
    gpa: std.mem.Allocator = undefined,
    /// Handles are never issued twice, across every `init` and `deinit`.
    next_handle: u64 = 1,
    /// Moves on at every `init` and `deinit`: an `open` that began before either never puts its
    /// handle in the table after it.
    epoch: u64 = 0,
    handles: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
    /// Entries closed whose last call has not returned yet.
    draining: u32 = 0,
    buffers: std.AutoHashMapUnmanaged(usize, usize) = .empty,
};

var g: Global = .{};
var allocator_override: ?std.mem.Allocator = null;
/// The ssh `ravine_client_open_ssh` runs, when a test names one.
var ssh_override: ?[:0]const u8 = null;

/// The buffers of the calls that need no `ravine_client_init` (`ravine_extension_manifest_read`),
/// apart from `g.buffers`: `ravine_client_deinit` neither frees nor counts them, so a stop on
/// another thread never frees one its caller still reads, and `ravine_buf_free` takes them back
/// whether the library is started or not. Each keeps the allocator it was made with. Guarded by
/// `g.mutex`.
const Loose = struct {
    buffers: std.AutoHashMapUnmanaged(usize, LooseBuf) = .empty,
    /// The allocator of the table itself. The table is freed when its last buffer is, so a test
    /// that checks every byte is freed sees it freed too.
    gpa: std.mem.Allocator = undefined,
};

const LooseBuf = struct { len: usize, gpa: std.mem.Allocator };

var loose: Loose = .{};

/// Makes the next `ravine_client_init` use `a`, for tests that check every byte is freed.
pub fn useAllocator(a: ?std.mem.Allocator) void {
    allocator_override = a;
}

/// Makes `ravine_client_open_ssh` run `path` in place of the system's ssh, for tests.
pub fn useSsh(path: ?[:0]const u8) void {
    g.mutex.lock();
    defer g.mutex.unlock();
    ssh_override = path;
}

/// How the handles' clients and followers connect: as the app, through the system's ssh unless
/// a test named another.
fn clientOptions() client_mod.Options {
    g.mutex.lock();
    defer g.mutex.unlock();
    var opts: client_mod.Options = .{ .role = .app };
    if (ssh_override) |path| opts.ssh_path = path;
    return opts;
}

/// How many calls hold the handle `h` now, for tests: 0 for a handle the table does not hold.
pub fn callsIn(h: RavineClient) u32 {
    g.mutex.lock();
    defer g.mutex.unlock();
    const e = g.handles.get(h) orelse return 0;
    return e.refs;
}

/// Buffers handed out and not yet freed, for tests.
pub fn liveBuffers() usize {
    g.mutex.lock();
    defer g.mutex.unlock();
    return g.buffers.count();
}

/// Buffers handed out by the calls that need no `ravine_client_init` and not yet freed, for
/// tests.
pub fn looseBuffers() usize {
    g.mutex.lock();
    defer g.mutex.unlock();
    return loose.buffers.count();
}

// ---------------------------------------------------------------------------------------------
// Statuses and buffers
// ---------------------------------------------------------------------------------------------

const empty_buf: RavineBuf = .{ .ptr = null, .len = 0 };

fn ok() RavineStatus {
    return .{ .code = 0, .message = empty_buf };
}

/// Copies `bytes` into a buffer the caller owns.
fn newBuf(bytes: []const u8) error{OutOfMemory}!RavineBuf {
    g.mutex.lock();
    defer g.mutex.unlock();
    return newBufLocked(bytes);
}

fn newBufLocked(bytes: []const u8) error{OutOfMemory}!RavineBuf {
    // A stopping library frees every buffer it holds before a call it woke returns: a buffer
    // made then would reach its caller freed. The call's status goes without a message.
    if (!g.initialized or g.shutting_down) return error.OutOfMemory;
    // A buffer of length 0 still gets one byte, so that every buffer has its own address.
    const mem = try g.gpa.alloc(u8, @max(bytes.len, 1));
    errdefer g.gpa.free(mem);
    @memcpy(mem[0..bytes.len], bytes);
    try g.buffers.put(g.gpa, @intFromPtr(mem.ptr), mem.len);
    return .{ .ptr = mem.ptr, .len = bytes.len };
}

/// Hands `owned`, allocated with the library's allocator, to the caller.
fn adoptBuf(owned: []u8) error{OutOfMemory}!RavineBuf {
    defer g.gpa.free(owned);
    return newBuf(owned);
}

/// The status of a failure of the library itself, with no message: for a moment when a message
/// cannot be made, the library's lock being held or the library stopped.
fn bare(code: Code) RavineStatus {
    return .{ .code = @backingInt(code), .message = empty_buf };
}

const out_of_memory = "out_of_memory";

fn noMemory() RavineStatus {
    return failCode(.out_of_memory, out_of_memory);
}

fn fail(code: i32, text: []const u8) RavineStatus {
    const message = newBuf(text) catch |err| switch (err) {
        error.OutOfMemory => empty_buf,
    };
    return .{ .code = code, .message = message };
}

fn failCode(code: Code, text: []const u8) RavineStatus {
    return fail(@backingInt(code), text);
}

/// The allocator of a call that needs no `ravine_client_init`.
fn looseAllocator() std.mem.Allocator {
    g.mutex.lock();
    defer g.mutex.unlock();
    return allocator_override orelse std.heap.c_allocator;
}

/// Copies `bytes` into a buffer the caller owns and frees with `ravine_buf_free`, made with
/// `gpa` and held apart from the library's start and stop (`Loose`).
fn looseBuf(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!RavineBuf {
    // A buffer of length 0 still gets one byte, so that every buffer has its own address.
    const mem = try gpa.alloc(u8, @max(bytes.len, 1));
    errdefer gpa.free(mem);
    @memcpy(mem[0..bytes.len], bytes);
    g.mutex.lock();
    defer g.mutex.unlock();
    if (loose.buffers.count() == 0) loose.gpa = gpa;
    loose.buffers.put(loose.gpa, @intFromPtr(mem.ptr), .{ .len = mem.len, .gpa = gpa }) catch |err| switch (err) {
        error.OutOfMemory => {
            dropLooseTableIfEmpty();
            return error.OutOfMemory;
        },
    };
    return .{ .ptr = mem.ptr, .len = bytes.len };
}

/// Frees the table of loose buffers once it holds none. Called with `g.mutex` held.
fn dropLooseTableIfEmpty() void {
    if (loose.buffers.count() != 0) return;
    loose.buffers.deinit(loose.gpa);
    loose.buffers = .empty;
}

/// The status of a failure of a call that needs no `ravine_client_init`, its message a loose
/// buffer.
fn looseFail(gpa: std.mem.Allocator, code: i32, text: []const u8) RavineStatus {
    const message = looseBuf(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => empty_buf,
    };
    return .{ .code = code, .message = message };
}

fn refused(code: api.ErrorCode) RavineStatus {
    return fail(@intCast(@backingInt(code)), @tagName(code));
}

/// Every way a call of the client fails before the engine answers it.
const CallError = client_mod.Error || error{HandleClosed};

/// The status of each failure. One the engine also names keeps the engine's number.
fn fromError(err: CallError) RavineStatus {
    return switch (err) {
        error.EngineUnreachable => refused(.engine_unreachable),
        error.VersionUnsupported => refused(.version_unsupported),
        error.Unauthenticated => refused(.unauthenticated),
        error.OutcomeUnknown => refused(.outcome_unknown),
        error.ProtocolViolation => failCode(.protocol_violation, "protocol_violation"),
        error.OutOfMemory => noMemory(),
        error.SocketPathTooLong => failCode(.socket_path_too_long, "socket_path_too_long"),
        error.HandleClosed => failCode(.handle_closed, "handle_closed"),
        error.HistoryChanged => failCode(.history_changed, "history_changed"),
    };
}

/// Takes `e`'s call lock for a call. A call that waited for it behind a close fails here, before
/// it reaches the client, whose connection the close cancelled. Unlocked by the caller.
fn lockCall(e: *Entry) error{HandleClosed}!void {
    e.call_mutex.lock();
    if (@atomicLoad(bool, &e.closed, .acquire)) {
        e.call_mutex.unlock();
        return error.HandleClosed;
    }
}

fn invalidArg(text: []const u8) RavineStatus {
    return failCode(.invalid_argument, text);
}

/// The text of a borrowed string, or null when it points nowhere but says it has bytes.
fn strOf(s: RavineStr) ?[]const u8 {
    const p = s.ptr orelse return if (s.len == 0) "" else null;
    return p[0..s.len];
}

// ---------------------------------------------------------------------------------------------
// Handles
// ---------------------------------------------------------------------------------------------

fn acquire(h: u64, status: *RavineStatus) ?*Entry {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) {
        status.* = .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
        return null;
    }
    const e = g.handles.get(h) orelse {
        status.* = unknownHandleLocked(h);
        return null;
    };
    e.refs += 1;
    return e;
}

/// The status for a handle the table does not hold: one the library closed, or one it never
/// issued. Called with `g.mutex` held.
fn unknownHandleLocked(h: u64) RavineStatus {
    const code: Code = if (h != 0 and h < g.next_handle) .handle_closed else .invalid_handle;
    const message = newBufLocked(@tagName(code)) catch |err| switch (err) {
        error.OutOfMemory => empty_buf,
    };
    return .{ .code = @backingInt(code), .message = message };
}

fn release(e: *Entry) void {
    g.mutex.lock();
    defer g.mutex.unlock();
    e.refs -= 1;
    if (e.closed and e.refs == 0) {
        destroyEntry(e);
        g.draining -= 1;
    }
}

/// Wakes every call waiting on the engine for `e`, from any thread. Called with `g.mutex` held.
fn interrupt(e: *Entry) void {
    e.client.cancel();
    // Read without the follower's lock, which a call may hold while it reads: the follower is
    // set once, and freed only with the entry.
    if (@atomicLoad(?*Follower, &e.follower, .acquire)) |f| f.cancel();
    // A follower still connecting waits for the engine's welcome and its whole state, each up
    // to the client's I/O time limit: it is woken too.
    var it = e.connecting;
    while (it) |n| : (it = n.next) n.f.cancel();
}

/// Closes `e`, taken out of the table: freed now if no call holds it, else when the last one
/// returns. Called with `g.mutex` held.
fn closeEntry(e: *Entry) void {
    @atomicStore(bool, &e.closed, true, .release);
    if (e.refs == 0) {
        destroyEntry(e);
    } else {
        g.draining += 1;
        interrupt(e);
    }
}

fn destroyEntry(e: *Entry) void {
    // A call making a follower holds the entry until it returns.
    std.debug.assert(e.connecting == null);
    if (e.follower) |f| f.close();
    if (e.shown) |p| g.gpa.destroy(p);
    e.client.close();
    e.where.free(g.gpa);
    g.gpa.destroy(e);
}

// ---------------------------------------------------------------------------------------------
// Start, stop, buffers and handles
// ---------------------------------------------------------------------------------------------

pub export fn ravine_client_init() RavineStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (g.initialized) return .{ .code = @backingInt(Code.already_initialized), .message = empty_buf };
    g.gpa = allocator_override orelse std.heap.c_allocator;
    g.epoch += 1;
    g.initialized = true;
    g.shutting_down = false;
    g.handles = .empty;
    g.buffers = .empty;
    g.draining = 0;
    return ok();
}

pub export fn ravine_client_deinit() RavineStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    g.shutting_down = true;
    g.epoch += 1;
    const left = g.handles.count() + g.buffers.count();
    var it = g.handles.valueIterator();
    while (it.next()) |e| closeEntry(e.*);
    g.handles.deinit(g.gpa);
    g.handles = .empty;
    // A call still running on another thread holds its entry: it was woken above, and the
    // library waits for it to return before it frees anything.
    while (g.draining > 0) {
        g.mutex.unlock();
        sys.sleepMs(1);
        g.mutex.lock();
    }
    var bit = g.buffers.iterator();
    while (bit.next()) |b| {
        const p: [*]u8 = @ptrFromInt(b.key_ptr.*);
        g.gpa.free(p[0..b.value_ptr.*]);
    }
    g.buffers.deinit(g.gpa);
    g.initialized = false;
    g.shutting_down = false;
    // The library is stopped: a message could not be freed, so this status has none.
    if (left != 0) return .{ .code = @backingInt(Code.left_open), .message = empty_buf };
    return ok();
}

pub export fn ravine_buf_free(buf: ?*RavineBuf) RavineStatus {
    const b = buf orelse return invalidArg("buf is NULL");
    const p = b.ptr orelse {
        if (b.len == 0) return ok();
        return failCode(.invalid_buffer, "invalid_buffer");
    };
    g.mutex.lock();
    // A loose buffer is taken back whether the library is started or not.
    if (loose.buffers.get(@intFromPtr(p))) |lb| {
        if (lb.len != @max(b.len, 1)) {
            g.mutex.unlock();
            return looseFail(lb.gpa, @backingInt(Code.invalid_buffer), "invalid_buffer");
        }
        _ = loose.buffers.remove(@intFromPtr(p));
        lb.gpa.free(p[0..lb.len]);
        dropLooseTableIfEmpty();
        g.mutex.unlock();
        b.* = empty_buf;
        return ok();
    }
    if (!g.initialized) {
        g.mutex.unlock();
        // A stopped library holds no buffer of its own, and every loose one was looked for
        // above: this one was never issued, or was freed already. Its status has no message,
        // since a stopped library makes none.
        return bare(.invalid_buffer);
    }
    // The buffer leaves the table only once it is known to be the one handed out: a length that
    // does not match keeps it there, whole, for the free that names it right.
    const len = g.buffers.get(@intFromPtr(p)) orelse {
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    };
    if (len != @max(b.len, 1)) {
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    }
    _ = g.buffers.remove(@intFromPtr(p));
    g.gpa.free(p[0..len]);
    g.mutex.unlock();
    b.* = empty_buf;
    return ok();
}

pub export fn ravine_client_open(data_dir: RavineStr, out: ?*RavineClient) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = 0;
    const data = strOf(data_dir) orelse return invalidArg("data_dir");
    if (data.len == 0) return invalidArg("data_dir is empty");
    g.mutex.lock();
    const usable = g.initialized and !g.shutting_down;
    const gpa = g.gpa;
    const epoch = g.epoch;
    g.mutex.unlock();
    if (!usable) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };

    const data_copy = gpa.dupe(u8, data) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return openAt(gpa, epoch, .{ .local = data_copy }, o);
}

pub export fn ravine_client_open_ssh(ssh_target: RavineStr, remote_data_dir: RavineStr, out: ?*RavineClient) RavineStatus {
    return ravine_client_open_ssh_at(ssh_target, remote_data_dir, .{ .ptr = null, .len = 0 }, out);
}

pub export fn ravine_client_open_ssh_at(ssh_target: RavineStr, remote_data_dir: RavineStr, remote_ravine_path: RavineStr, out: ?*RavineClient) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = 0;
    const target = strOf(ssh_target) orelse return invalidArg("ssh_target");
    // Held to the words ssh and the other machine's shell read as one word each, before
    // anything is run: nothing is quoted.
    if (!io.hosts.validSshTarget(target)) return invalidArg("ssh_target is not host or user@host");
    const remote_data = strOf(remote_data_dir) orelse return invalidArg("remote_data_dir");
    if (remote_data.len != 0 and !io.hosts.validRemoteData(remote_data)) return invalidArg("remote_data_dir is not a plain absolute path");
    const remote_ravine = strOf(remote_ravine_path) orelse return invalidArg("remote_ravine_path");
    if (remote_ravine.len != 0 and !io.hosts.validRemoteData(remote_ravine)) return invalidArg("remote_ravine_path is not a plain absolute path");
    g.mutex.lock();
    const usable = g.initialized and !g.shutting_down;
    const gpa = g.gpa;
    const epoch = g.epoch;
    g.mutex.unlock();
    if (!usable) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };

    const target_copy = gpa.dupe(u8, target) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    const data_copy: ?[]u8 = if (remote_data.len == 0) null else gpa.dupe(u8, remote_data) catch |err| switch (err) {
        error.OutOfMemory => {
            gpa.free(target_copy);
            return noMemory();
        },
    };
    const ravine_copy: ?[]u8 = if (remote_ravine.len == 0) null else gpa.dupe(u8, remote_ravine) catch |err| switch (err) {
        error.OutOfMemory => {
            if (data_copy) |d| gpa.free(d);
            gpa.free(target_copy);
            return noMemory();
        },
    };
    return openAt(gpa, epoch, .{ .ssh = .{ .target = target_copy, .remote_data = data_copy, .remote_ravine = ravine_copy } }, o);
}

/// Connects to the engine at `where`, whose texts it takes, and hands out its handle in `o`. A
/// handle whose library was stopped, or stopped and started, since `epoch` is not handed out.
fn openAt(gpa: std.mem.Allocator, epoch: u64, where: Where, o: *RavineClient) RavineStatus {
    // The C interface is how the app links the client: its calls carry the app's role.
    const client = Client.openAt(gpa, where.target(), clientOptions()) catch |err| {
        where.free(gpa);
        return fromError(err);
    };
    const e = gpa.create(Entry) catch |err| switch (err) {
        error.OutOfMemory => {
            client.close();
            where.free(gpa);
            return noMemory();
        },
    };
    e.* = .{ .where = where, .client = client };
    g.mutex.lock();
    defer g.mutex.unlock();
    // A stop, or a stop and a start, that came while the client connected gets no handle from
    // it: the handle would outlive the library it was opened in.
    if (!g.initialized or g.shutting_down or g.epoch != epoch) {
        destroyEntry(e);
        return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    }
    const h = g.next_handle;
    g.handles.put(g.gpa, h, e) catch |err| switch (err) {
        error.OutOfMemory => {
            destroyEntry(e);
            return bare(.out_of_memory);
        },
    };
    g.next_handle += 1;
    o.* = h;
    return ok();
}

pub export fn ravine_client_close(h: RavineClient) RavineStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    const kv = g.handles.fetchRemove(h) orelse return unknownHandleLocked(h);
    closeEntry(kv.value);
    return ok();
}

/// Returns the protocol version negotiated on a live client handle, or 0 if the handle is
/// invalid, closed, or the library is not initialized.
pub export fn ravine_client_protocol_version(h: RavineClient) u16 {
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse {
        _ = ravine_buf_free(&st.message);
        return 0;
    };
    defer release(e);
    lockCall(e) catch |err| switch (err) {
        error.HandleClosed => return 0,
    };
    defer e.call_mutex.unlock();
    return e.client.negotiatedVersion();
}

fn minProtocolVersion() u16 {
    var min_v: u16 = api.version;
    for (api.versions_read) |v| {
        if (v < min_v) min_v = v;
    }
    return min_v;
}

/// Reports the built Ravine version and supported protocol versions. Needs no engine, no handle
/// and no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_version_info(out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeVersionInfoJson(&jw) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeVersionInfoJson(jw: *json.Stringify) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("version");
    try jw.write(build_info.version);
    try jw.objectField("protocol");
    try jw.write(api.version);
    try jw.objectField("min_protocol");
    try jw.write(minProtocolVersion());
    try jw.objectField("versions");
    try jw.beginArray();
    for (api.versions_read) |v| try jw.write(v);
    try jw.endArray();
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Calls
// ---------------------------------------------------------------------------------------------

fn idOf(comptime Id: type, raw: u64) Id {
    return @fromBackingInt(raw);
}

fn optId(raw: anytype) u64 {
    return if (raw) |id| @backingInt(id) else 0;
}

/// What an accepted call returned, as the fields of `RavineAccepted`: each absent unless the call
/// names it. `details_json` is this, written out, for the calls about a secret.
const Details = struct {
    op: ?api.OperationId = null,
    computer: ?api.ComputerId = null,
    secret: ?api.SecretId = null,
    checkpoint: ?api.CheckpointId = null,
    link: ?api.LinkId = null,
    port: ?api.PortId = null,
    host_port: ?u16 = null,
    name: ?api.SecretName = null,
    allowed_hosts: ?api.SecretHosts = null,
    placeholder: ?api.Placeholder = null,
};

fn detailsOf(a: *const api.Accepted) Details {
    return switch (a.*) {
        .unchanged => .{},
        .op => |op| .{ .op = op },
        .computer => |x| .{ .op = x.op, .computer = x.computer },
        .secret => |*x| .{ .secret = x.secret, .name = x.name, .allowed_hosts = x.allowed_hosts },
        .attachment => |x| .{ .op = x.op, .secret = x.secret, .computer = x.computer, .placeholder = x.placeholder },
        .checkpoint => |x| .{ .op = x.op, .checkpoint = x.checkpoint },
        .link => |x| .{ .op = x.op, .link = x.link },
        .link_callback => |x| .{ .op = x.op, .link = x.link, .port = x.port, .host_port = x.host_port },
        .link_denied => |link| .{ .link = link },
        .port => |x| .{ .op = x.op, .port = x.port, .host_port = x.host_port },
        .ask_dismissed => |x| .{ .computer = x.computer },
        .extension_removed => .{},
        .ports_granted, .ports_revoked => |x| .{ .computer = x.computer },
    };
}

/// Whether an accepted call is about a secret, and so says what the engine holds of it.
fn aboutSecret(a: *const api.Accepted) bool {
    return switch (a.*) {
        .secret, .attachment => true,
        .unchanged, .op, .computer, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => false,
    };
}

fn acceptedOf(d: *const Details) RavineAccepted {
    return .{
        .op = optId(d.op),
        .computer = optId(d.computer),
        .secret = optId(d.secret),
        .checkpoint = optId(d.checkpoint),
        .link = optId(d.link),
        .port = optId(d.port),
        .host_port = d.host_port orelse 0,
        .details_json = empty_buf,
    };
}

/// Clears `out` before a call checks what it was given: a call refused before it reaches the
/// engine leaves it as `mutate` leaves every other failed call, with no field filled and no
/// buffer handed out.
fn clearAccepted(out: ?*RavineAccepted) void {
    if (out) |o| o.* = std.mem.zeroes(RavineAccepted);
}

/// Fills `o` from an accepted reply in a frame of its own so `Details` (which holds
/// `SecretHosts`) never sits on `mutate`'s stack during `callReply`.
noinline fn fillAccepted(o: *RavineAccepted, a: *const api.Accepted) RavineStatus {
    const details = detailsOf(a);
    o.* = acceptedOf(&details);
    if (aboutSecret(a)) {
        o.details_json = jsonBuf(Details, &details) catch |err| switch (err) {
            error.OutOfMemory => return noMemory(),
        };
    }
    return ok();
}

fn mutate(h: RavineClient, out: ?*RavineAccepted, c: *const api.MutationCall) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = std.mem.zeroes(RavineAccepted);
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    return switch (e.client.callReply(c) catch |err| return fromError(err)) {
        .accepted => |a| fillAccepted(o, a),
        .refused => |code| refused(code),
    };
}

fn jsonBuf(comptime T: type, v: *const T) error{OutOfMemory}!RavineBuf {
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    json.writeVersioned(&jw, T, v) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return error.OutOfMemory,
    };
    return newBuf(aw.written());
}

/// Hands `v` to the caller as JSON.
fn handOut(o: *RavineBuf, comptime T: type, v: *const T) RavineStatus {
    o.* = jsonBuf(T, v) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// Hands `text` to the caller as it is.
fn handOutText(o: *RavineBuf, text: []const u8) RavineStatus {
    o.* = newBuf(text) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// A read answered with one reply, handed out as the JSON of the reply's value.
fn readJson(h: RavineClient, out: ?*RavineBuf, c: *const api.ReadCall) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const r = e.client.readReply(c) catch |err| return fromError(err);
    defer g.gpa.destroy(r);
    // The reply's case is read apart, so the reply is never copied onto the caller's stack.
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => refused(api.caseOf(api.ReadReply, "refused", r).*),
        inline .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks, .secrets_list => |tag| replyOut(o, r, tag),
        inline .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => |tag| replyOut(o, r, tag),
        inline .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => |tag| replyOut(o, r, tag),
        inline .extensions_list, .extensions_inspect, .extensions_import => |tag| replyOut(o, r, tag),
        // The panels' JSON text comes in parts, which `readText` puts together: one part alone
        // answers no read of one reply.
        .panels_list, .panels_show => failCode(.protocol_violation, "protocol_violation"),
    };
}

/// The read `action` of `group` with `payload`, carried out by `how`. The read is built on the
/// heap: an `api.ReadCall` is the size of its largest case, an extension's manifest, more of the
/// stack of a thread an app starts than a call may take in a debug build.
fn readOf(
    comptime how: fn (RavineClient, ?*RavineBuf, *const api.ReadCall) RavineStatus,
    h: RavineClient,
    out: ?*RavineBuf,
    comptime group: []const u8,
    comptime action: []const u8,
    payload: client_mod.ReadPayload(group, action),
) RavineStatus {
    const c = client_mod.newReadOf(g.gpa, group, action, payload) catch return noMemory();
    defer g.gpa.destroy(c);
    return how(h, out, c);
}

/// The reads that carry nothing, built once: never on a caller's stack.
const engine_status_call: api.ReadCall = .{ .engine = .status };
const computers_list_call: api.ReadCall = .{ .computers = .list };
const extensions_list_call: api.ReadCall = .{ .extensions = .list };

/// Hands the value of the reply `r`, of case `tag`, to the caller as JSON.
fn replyOut(o: *RavineBuf, r: *api.ReadReply, comptime tag: std.meta.Tag(api.ReadReply)) RavineStatus {
    return handOut(o, @FieldType(api.ReadReply, @tagName(tag)), api.caseOf(api.ReadReply, @tagName(tag), r));
}

/// Writes every page of a paged read as `{"v":9,"rows":[...]}`. Returns the status to hand
/// back when the engine or the protocol stops the read, null once every page is written.
fn writeAllRows(reads: *ReadClient, jw: *json.Stringify, comptime tag: std.meta.Tag(api.ReadReply), first: client_mod.Pages(tag).Query) json.Error!?RavineStatus {
    const P = client_mod.Pages(tag);
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("rows");
    try jw.beginArray();
    var pages = P.init(reads, first);
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |page| for (page.rows.constSlice()) |*row| try json.write(jw, P.Row, row),
        .refused => |code| return refused(code),
    };
    try jw.endArray();
    try jw.endObject();
    return null;
}

/// A paged read, every page of it, handed out as `{"v":9,"rows":[...]}`.
fn readAllRows(h: RavineClient, out: ?*RavineBuf, comptime tag: std.meta.Tag(api.ReadReply), first: client_mod.Pages(tag).Query) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    const stopped = writeAllRows(&e.client.reads, &jw, tag, first) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return noMemory(),
    };
    if (stopped) |status| return status;
    return handOutText(o, aw.written());
}

fn nameOf(s: RavineStr) ?api.ComputerName {
    return api.ComputerName.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

fn modeOf(raw: i32) ?api.NetworkMode {
    return std.enums.fromInt(api.NetworkMode, raw);
}

// engine ---------------------------------------------------------------------------------------

pub export fn ravine_engine_status(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readJson(h, out, &engine_status_call);
}

pub export fn ravine_engine_stop(h: RavineClient, force: bool, app_managed_only: bool) RavineStatus {
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const reply = e.client.stopEngine(force, app_managed_only) catch |err| return fromError(err);
    return switch (reply) {
        .stopping => ok(),
        .refused => |code| refused(code),
    };
}

/// The follower of `e`, made at once if it has none: it reads the whole state and follows from
/// its number. It is made without `e.follow_mutex`, which a snapshot takes: making it waits for
/// the engine. A follower another call made meanwhile is the one kept.
fn followerOf(e: *Entry) (client_mod.Error || error{HandleClosed})!struct { f: *Follower, made: bool } {
    {
        e.follow_mutex.lock();
        defer e.follow_mutex.unlock();
        if (e.follower) |f| return .{ .f = f, .made = false };
    }
    if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
    const f = try Follower.createAt(g.gpa, e.where.target(), clientOptions());
    // Listed in the entry before it connects, and until it connected: a close from here on
    // cancels it, and the connection ends at once.
    var node: Connecting = .{ .f = f };
    {
        g.mutex.lock();
        defer g.mutex.unlock();
        if (@atomicLoad(bool, &e.closed, .acquire)) {
            f.close();
            return error.HandleClosed;
        }
        node.next = e.connecting;
        e.connecting = &node;
    }
    const connected = f.connect();
    {
        g.mutex.lock();
        defer g.mutex.unlock();
        var at = &e.connecting;
        while (at.*) |n| : (at = &n.next) {
            if (n == &node) {
                at.* = n.next;
                break;
            }
        }
    }
    connected catch |err| {
        f.close();
        if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
        return err;
    };
    const shown = g.gpa.create(engine.core.projection.Follower) catch |err| switch (err) {
        error.OutOfMemory => {
            f.close();
            return error.OutOfMemory;
        },
    };
    shown.resetTo(f.view());
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    // A close that came once the follower had connected found it no longer listed: it is
    // closed here instead.
    g.mutex.lock();
    defer g.mutex.unlock();
    if (@atomicLoad(bool, &e.closed, .acquire) or e.follower != null) {
        g.gpa.destroy(shown);
        f.close();
        if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
        return .{ .f = e.follower.?, .made = false };
    }
    e.shown = shown;
    @atomicStore(?*Follower, &e.follower, f, .release);
    return .{ .f = f, .made = true };
}

/// The whole state the client holds, at the history and number its follower is at: what
/// `ravine_engine_follow` then hands out is every event after it. It is always a state the engine
/// had: the follower never shows part of an input, even after one it could not apply. Once the
/// follower is made, it waits for no engine: a follow that connects again holds it up for nothing.
pub export fn ravine_engine_snapshot(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    _ = followerOf(e) catch |err| return fromError(err);
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    o.* = jsonBuf(client_mod.Projection, e.shown.?.view()) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    // The caller now holds this state: nothing it was not handed is owed. If the follower can
    // no longer follow from it, its next poll starts again and the follow says `RESYNC`.
    e.owes_resync = false;
    return ok();
}

pub export fn ravine_engine_follow(h: RavineClient, timeout_ms: i32, out: ?*RavineFollow) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = .{ .kind = follow_none, .history_hi = 0, .history_lo = 0, .seq = 0, .events = 0, .events_json = empty_buf };
    // -1 waits for ever; a time below it is none a wait can have.
    if (timeout_ms < -1) return invalidArg("timeout_ms is below -1");
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.wait_mutex.lock();
    defer e.wait_mutex.unlock();

    // Everything that waits for the engine runs without `follow_mutex`, so a snapshot, or a
    // close on another thread, is never held up by it: the wait, a connection made again, and
    // the reads. Under `wait_mutex`, the follower is this call's alone.
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    const got = followerOf(e) catch |err| return fromError(err);
    if (!got.made) {
        if (got.f.waitFd()) |wfd| {
            // What the wait found is read below by the follower's own poll, which finds a
            // connection that cannot be waited on broken and starts again from the whole state.
            _ = io.socket.pollReadable(wfd, timeout_ms) catch |err| switch (err) {
                error.PollFailed => false,
                // Refused above: nothing is waited for.
                error.InvalidTimeout => false,
            };
        }
    }

    // A close on another thread woke the wait: the call ends with it.
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    const f = got.f;
    const polled = f.poll(0);
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    // What a snapshot hands out from here is what the follower shows: after a poll that failed,
    // the last whole state it showed.
    e.shown.?.resetTo(f.view());
    const update = polled catch |err| {
        e.owes_resync = true;
        return fromError(err);
    };
    const history: u128 = @backingInt(f.view().history);
    o.history_hi = @intCast(history >> 64);
    o.history_lo = @truncate(history);
    o.seq = @backingInt(f.view().seq);
    // A follower just made, or events the caller was not handed, mean the caller does not hold
    // this state: it reads it again with `ravine_engine_snapshot`.
    if (got.made or e.owes_resync) {
        o.kind = follow_resync;
        e.owes_resync = true;
        return ok();
    }
    switch (update) {
        .none => o.kind = follow_none,
        .resynced => {
            o.kind = follow_resync;
            e.owes_resync = true;
        },
        .events => |n| {
            var aw: std.Io.Writer.Allocating = .init(g.gpa);
            defer aw.deinit();
            var jw: json.Stringify = .{ .writer = &aw.writer };
            const buf = if (writeRecords(&jw, f.applied.items)) |_| newBuf(aw.written()) else |werr| werr;
            o.events_json = buf catch |err| switch (err) {
                // The events were applied and cannot be handed out: the caller is told to read
                // the whole state again, never left without them.
                error.WriteFailed, error.OutOfMemory => {
                    e.owes_resync = true;
                    o.kind = follow_resync;
                    return ok();
                },
            };
            o.kind = follow_events;
            o.events = @intCast(n);
        },
    }
    return ok();
}

/// `{"v":9,"events":[...]}`.
fn writeRecords(jw: *json.Stringify, records: []const api.EventRecord) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("events");
    try jw.beginArray();
    for (records) |*r| try json.write(jw, api.EventRecord, r);
    try jw.endArray();
    try jw.endObject();
}

// computers ------------------------------------------------------------------------------------

pub export fn ravine_computers_setup(h: RavineClient, name: RavineStr, mode: i32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const n = nameOf(name) orelse return refused(.invalid_input);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = n, .network_mode = m } } };
    return mutate(h, out, &c);
}

pub export fn ravine_computers_list(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readJson(h, out, &computers_list_call);
}

pub export fn ravine_computers_get(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "computers", "get", .{ .computer = idOf(api.ComputerId, computer) });
}

fn importSpecOf(spec: *const RavineImportSpec) ?api.ImportSpec {
    return .{
        .source = textOf(api.Path, spec.source) orelse return null,
        .dest = textOf(api.GuestPath, spec.dest) orelse return null,
        .include_ignored = spec.include_ignored,
        .include_env = spec.include_env,
        .https_remotes = spec.https_remotes,
    };
}

/// Sets a computer up, then starts it and copies `copy_in` from your Mac into it, once. The
/// copy's end is told by a `files_imported` event.
pub export fn ravine_computers_setup_with_copy_in(h: RavineClient, name: RavineStr, mode: i32, copy_in: ?*const RavineImportSpec, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const n = nameOf(name) orelse return refused(.invalid_input);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const spec = importSpecOf(copy_in orelse return invalidArg("copy_in is null")) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = n, .network_mode = m, .copy_in = spec } } };
    return mutate(h, out, &c);
}

/// Copies a file or a folder of your Mac into a running computer, once. The import holds the
/// computer until it ends, which a `files_imported` event tells.
pub export fn ravine_computers_import(h: RavineClient, computer: u64, spec: ?*const RavineImportSpec, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const s = importSpecOf(spec orelse return invalidArg("spec is null")) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .computers = .{ .import = .{ .computer = idOf(api.ComputerId, computer), .spec = s } } };
    return mutate(h, out, &c);
}

fn computerCall(h: RavineClient, out: ?*RavineAccepted, comptime action: std.meta.Tag(api.ComputersMutation), computer: u64) RavineStatus {
    const c: api.MutationCall = .{ .computers = @unionInit(api.ComputersMutation, @tagName(action), .{ .computer = idOf(api.ComputerId, computer) }) };
    return mutate(h, out, &c);
}

pub export fn ravine_computers_start(h: RavineClient, computer: u64, out: ?*RavineAccepted) RavineStatus {
    return computerCall(h, out, .start, computer);
}
pub export fn ravine_computers_stop(h: RavineClient, computer: u64, out: ?*RavineAccepted) RavineStatus {
    return computerCall(h, out, .stop, computer);
}
pub export fn ravine_computers_pause(h: RavineClient, computer: u64, out: ?*RavineAccepted) RavineStatus {
    return computerCall(h, out, .pause, computer);
}
pub export fn ravine_computers_resume(h: RavineClient, computer: u64, out: ?*RavineAccepted) RavineStatus {
    return computerCall(h, out, .@"resume", computer);
}
pub export fn ravine_computers_drop(h: RavineClient, computer: u64, out: ?*RavineAccepted) RavineStatus {
    return computerCall(h, out, .drop, computer);
}

pub export fn ravine_computers_ssh_info(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "computers", "ssh_info", .{ .computer = idOf(api.ComputerId, computer) });
}

// network --------------------------------------------------------------------------------------

pub export fn ravine_network_set_mode(h: RavineClient, computer: u64, mode: i32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = idOf(api.ComputerId, computer), .mode = m } } };
    return mutate(h, out, &c);
}

fn hostOf(s: RavineStr) ?api.Host {
    return api.Host.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

pub export fn ravine_network_allow_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_revoke_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .revoke_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_read_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .read_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_unread_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .unread_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_list_hosts(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "network", "list_hosts", .{ .computer = idOf(api.ComputerId, computer) });
}

fn textOf(comptime T: type, s: RavineStr) ?T {
    return T.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

/// Adds a rule to a computer: `action` 1 allows, 2 holds for your answer, 3 denies. `method`,
/// `path` and `reason` may be empty.
pub export fn ravine_network_add_rule(
    h: RavineClient,
    computer: u64,
    id: RavineStr,
    action: i32,
    host: RavineStr,
    method: RavineStr,
    path: RavineStr,
    reason: RavineStr,
    out: ?*RavineAccepted,
) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const rule: api.Rule = .{
        .id = textOf(api.RuleId, id) orelse return refused(.invalid_input),
        .action = std.enums.fromInt(api.RuleAction, action) orelse return refused(.invalid_input),
        .host = hv,
        .method = textOf(api.RuleMethod, method) orelse return refused(.invalid_input),
        .path = textOf(api.RulePath, path) orelse return refused(.invalid_input),
        .reason = textOf(api.RuleReason, reason) orelse return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .network = .{ .add_rule = .{ .computer = idOf(api.ComputerId, computer), .rule = rule } } };
    return mutate(h, out, &c);
}

/// Adds a tool rule to a computer: `match` 2 matches every tool of a model call the provider
/// runs, 3 a tool whose kind equals `kind`, 4 one whose kind starts with it; `kind` is empty
/// for 2. `reason` may be empty.
pub export fn ravine_network_add_tool_rule(
    h: RavineClient,
    computer: u64,
    id: RavineStr,
    action: i32,
    host: RavineStr,
    match: i32,
    kind: RavineStr,
    reason: RavineStr,
    out: ?*RavineAccepted,
) RavineStatus {
    clearAccepted(out);
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const kv = textOf(api.ToolKind, kind) orelse return refused(.invalid_input);
    const tool: api.ToolMatch = switch (std.enums.fromInt(std.meta.Tag(api.ToolMatch), match) orelse return refused(.invalid_input)) {
        // A rule that matches no tool is added by `ravine_network_add_rule`.
        .none => return refused(.invalid_input),
        .any => if (kv.len > 0) return refused(.invalid_input) else .any,
        .equals => .{ .equals = kv },
        .versioned_prefix => .{ .versioned_prefix = kv },
    };
    const rule: api.Rule = .{
        .id = textOf(api.RuleId, id) orelse return refused(.invalid_input),
        .action = std.enums.fromInt(api.RuleAction, action) orelse return refused(.invalid_input),
        .host = hv,
        .method = .{},
        .path = .{},
        .reason = textOf(api.RuleReason, reason) orelse return refused(.invalid_input),
        .tool = tool,
    };
    const c: api.MutationCall = .{ .network = .{ .add_rule = .{ .computer = idOf(api.ComputerId, computer), .rule = rule } } };
    return mutate(h, out, &c);
}

/// Adds a rule on a service of the Mac, the port `port` a computer is granted: `action` 1 allows,
/// 2 holds for your answer, 3 denies. `method`, `path` and `reason` may be empty. A field match
/// names a top-level key of the call's JSON body in `field_key`, how it is compared in
/// `field_op` (1 equals, 2 starts with, 3 ends with) and one to eight values; with no key, `field_op`
/// is 0 and there are no values.
pub export fn ravine_network_add_service_rule(
    h: RavineClient,
    computer: u64,
    id: RavineStr,
    action: i32,
    port: u16,
    method: RavineStr,
    path: RavineStr,
    field_key: RavineStr,
    field_op: i32,
    field_values: ?[*]const RavineStr,
    field_values_len: usize,
    reason: RavineStr,
    out: ?*RavineAccepted,
) RavineStatus {
    clearAccepted(out);
    const key = strOf(field_key) orelse return invalidArg("field_key");
    var field: ?api.FieldMatch = null;
    if (key.len == 0) {
        if (field_op != 0 or field_values_len != 0) return refused(.invalid_input);
    } else {
        if (field_values_len == 0 or field_values_len > api.field_values_max) return refused(.invalid_input);
        var m: api.FieldMatch = .{
            .key = textOf(api.FieldKey, field_key) orelse return refused(.invalid_input),
            .op = std.enums.fromInt(api.FieldOp, field_op) orelse return refused(.invalid_input),
            .values = .{},
        };
        const given = (field_values orelse return invalidArg("field_values"))[0..field_values_len];
        for (given) |v| {
            m.values.append(textOf(api.FieldValue, v) orelse return refused(.invalid_input)) catch |err| switch (err) {
                error.Full => return refused(.invalid_input),
            };
        }
        field = m;
    }
    const rule: api.Rule = .{
        .id = textOf(api.RuleId, id) orelse return refused(.invalid_input),
        .action = std.enums.fromInt(api.RuleAction, action) orelse return refused(.invalid_input),
        .host = .{},
        .method = textOf(api.RuleMethod, method) orelse return refused(.invalid_input),
        .path = textOf(api.RulePath, path) orelse return refused(.invalid_input),
        .reason = textOf(api.RuleReason, reason) orelse return refused(.invalid_input),
        .service = port,
        .field = field,
    };
    const c: api.MutationCall = .{ .network = .{ .add_rule = .{ .computer = idOf(api.ComputerId, computer), .rule = rule } } };
    return mutate(h, out, &c);
}

/// Lets a computer reach the port `port` of the Mac's loopback, under the label `name`.
pub export fn ravine_network_grant_service(h: RavineClient, computer: u64, port: u16, name: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const label = textOf(api.ServiceName, name) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .network = .{ .grant_service = .{ .computer = idOf(api.ComputerId, computer), .port = port, .name = label } } };
    return mutate(h, out, &c);
}

/// Takes a computer's channel to the port `port` away.
pub export fn ravine_network_revoke_service(h: RavineClient, computer: u64, port: u16, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .network = .{ .revoke_service = .{ .computer = idOf(api.ComputerId, computer), .port = port } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_remove_rule(h: RavineClient, computer: u64, id: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const rule_id = textOf(api.RuleId, id) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .network = .{ .remove_rule = .{ .computer = idOf(api.ComputerId, computer), .id = rule_id } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_ask_unlisted(h: RavineClient, computer: u64, on: bool, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .network = .{ .ask_unlisted = .{ .computer = idOf(api.ComputerId, computer), .on = on } } };
    return mutate(h, out, &c);
}

pub export fn ravine_network_list_rules(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "network", "list_rules", .{ .computer = idOf(api.ComputerId, computer) });
}

/// The open lines of one computer's ask, or of every computer's when `computer` is 0.
pub export fn ravine_network_list_asks(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    const filter: ?api.ComputerId = if (computer == 0) null else idOf(api.ComputerId, computer);
    return readOf(readJson, h, out, "network", "list_asks", .{ .computer = filter });
}

/// Answers line `line` of the ask line whose fingerprint is `fingerprint`, 64 hex digits, given
/// on the ask at `revision`: `action` 1 allows once, 2 allows and adds a rule, 3 denies, 4
/// always denies.
pub export fn ravine_network_answer_ask(h: RavineClient, computer: u64, fingerprint: RavineStr, line: u32, action: i32, revision: u64, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hex = strOf(fingerprint) orelse return refused(.invalid_input);
    var fp: [32]u8 = undefined;
    if (hex.len != 64) return refused(.invalid_input);
    _ = std.fmt.hexToBytes(&fp, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .network = .{ .answer_ask = .{
        .computer = idOf(api.ComputerId, computer),
        .fingerprint = fp,
        .line = line,
        .action = std.enums.fromInt(api.AskAction, action) orelse return refused(.invalid_input),
        .revision = revision,
    } } };
    return mutate(h, out, &c);
}

/// Sets aside line `line` of the ask line whose fingerprint is `fingerprint`, 64 hex digits: one
/// whose request ended unanswered, or whose answer was never confirmed spent.
pub export fn ravine_network_dismiss_ask(h: RavineClient, computer: u64, fingerprint: RavineStr, line: u32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const hex = strOf(fingerprint) orelse return refused(.invalid_input);
    var fp: [32]u8 = undefined;
    if (hex.len != 64) return refused(.invalid_input);
    _ = std.fmt.hexToBytes(&fp, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .network = .{ .dismiss_ask = .{ .computer = idOf(api.ComputerId, computer), .fingerprint = fp, .line = line } } };
    return mutate(h, out, &c);
}

// secrets --------------------------------------------------------------------------------------

pub export fn ravine_secrets_add(
    h: RavineClient,
    name: RavineStr,
    allowed_hosts: ?[*]const RavineStr,
    allowed_hosts_len: usize,
    value: ?[*]u8,
    value_len: usize,
    out: ?*RavineAccepted,
) RavineStatus {
    clearAccepted(out);
    // The caller's copy of the value is wiped, whatever happens: as soon as it
    // has been copied into the call, or on any early return before that.
    var none: [0]u8 = .{};
    const given: []u8 = if (value) |v| v[0..value_len] else &none;
    var caller_wiped = false;
    defer if (!caller_wiped) std.crypto.secureZero(u8, given);
    if (value == null and value_len != 0) return invalidArg("value");
    if (given.len > api.SecretValue.capacity) return refused(.invalid_input);

    const n = api.SecretName.init(strOf(name) orelse return invalidArg("name")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    if (allowed_hosts_len > api.secret_hosts_max) return refused(.invalid_input);
    var hosts: api.SecretHosts = .{};
    if (allowed_hosts_len > 0) {
        const list = (allowed_hosts orelse return invalidArg("allowed_hosts"))[0..allowed_hosts_len];
        for (list) |s| {
            const hv = hostOf(s) orelse return refused(.invalid_host);
            hosts.append(hv) catch |err| switch (err) {
                error.Full => return refused(.invalid_input),
            };
        }
    }
    var c: api.MutationCall = .{ .secrets = .{ .add = .{ .name = n, .allowed_hosts = hosts, .value = .{} } } };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    // The value goes from the caller's bytes straight into the call, which is wiped: no other
    // copy of it is made on the way.
    const slot = &api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", &c)).value;
    @memcpy(slot.bytes[0..given.len], given);
    slot.len = @intCast(given.len);
    std.crypto.secureZero(u8, given);
    caller_wiped = true;
    return mutate(h, out, &c);
}

pub export fn ravine_secrets_list(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .secrets_list, .{ .after = null });
}

pub export fn ravine_secrets_attach(h: RavineClient, secret: u64, computer: u64, env_var: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const ev = api.EnvVar.init(strOf(env_var) orelse return invalidArg("env_var")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .secrets = .{ .attach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer), .env_var = ev } } };
    return mutate(h, out, &c);
}

pub export fn ravine_secrets_detach(h: RavineClient, secret: u64, computer: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .secrets = .{ .detach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer) } } };
    return mutate(h, out, &c);
}

pub export fn ravine_secrets_delete(h: RavineClient, secret: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .secrets = .{ .delete = .{ .secret = idOf(api.SecretId, secret) } } };
    return mutate(h, out, &c);
}

// checkpoints ----------------------------------------------------------------------------------

pub export fn ravine_checkpoints_create(h: RavineClient, computer: u64, label: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const l: ?api.Label = if (label.ptr == null and label.len == 0) null else api.Label.init(strOf(label) orelse return invalidArg("label")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = idOf(api.ComputerId, computer), .label = l } } };
    return mutate(h, out, &c);
}

pub export fn ravine_checkpoints_list(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .checkpoints_list, .{ .computer = idOf(api.ComputerId, computer), .after = null });
}

pub export fn ravine_checkpoints_restore(h: RavineClient, computer: u64, checkpoint: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .checkpoints = .{ .restore = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint) } } };
    return mutate(h, out, &c);
}

pub export fn ravine_checkpoints_fork(h: RavineClient, computer: u64, checkpoint: u64, name: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const n = nameOf(name) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .checkpoints = .{ .fork = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint), .name = n } } };
    return mutate(h, out, &c);
}

pub export fn ravine_checkpoints_diff(h: RavineClient, computer: u64, from: u64, to: u64, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .checkpoints_diff, .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to), .after = null });
}

// links ----------------------------------------------------------------------------------------

pub export fn ravine_links_list_pending(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .links_list_pending, .{ .after = null });
}

pub export fn ravine_links_approve(h: RavineClient, link: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .links = .{ .approve = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

pub export fn ravine_links_deny(h: RavineClient, link: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .links = .{ .deny = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

// ports ----------------------------------------------------------------------------------------

pub export fn ravine_ports_list(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    const filter: ?api.ComputerId = if (computer == 0) null else idOf(api.ComputerId, computer);
    return readOf(readJson, h, out, "ports", "list", .{ .computer = filter });
}

pub export fn ravine_ports_open(h: RavineClient, computer: u64, guest_port: u16, kind: i32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const k = std.enums.fromInt(api.PortKind, kind) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .ports = .{ .open = .{ .computer = idOf(api.ComputerId, computer), .guest_port = guest_port, .kind = k } } };
    return mutate(h, out, &c);
}

pub export fn ravine_ports_close(h: RavineClient, port: u64, out: ?*RavineAccepted) RavineStatus {
    const c: api.MutationCall = .{ .ports = .{ .close = .{ .port = idOf(api.PortId, port) } } };
    return mutate(h, out, &c);
}

pub export fn ravine_ports_grant(h: RavineClient, computer: u64, first: u16, last: u16) RavineStatus {
    const c: api.MutationCall = .{ .ports = .{ .grant = .{ .computer = idOf(api.ComputerId, computer), .first = first, .last = last } } };
    // The range is all it answers: no buffer is handed out.
    var accepted: RavineAccepted = undefined;
    return mutate(h, &accepted, &c);
}

pub export fn ravine_ports_revoke(h: RavineClient, computer: u64, first: u16, last: u16) RavineStatus {
    const c: api.MutationCall = .{ .ports = .{ .revoke = .{ .computer = idOf(api.ComputerId, computer), .first = first, .last = last } } };
    // The range is all it answers: no buffer is handed out.
    var accepted: RavineAccepted = undefined;
    return mutate(h, &accepted, &c);
}

// record ---------------------------------------------------------------------------------------

/// The record a call names: a computer's, or the engine's own for 0.
fn recordOf(computer: u64) ?api.ComputerId {
    return if (computer == 0) null else idOf(api.ComputerId, computer);
}

fn optI64(v: RavineOptI64) ?i64 {
    return if (v.present) v.value else null;
}

/// Every matching line, page after page, as JSON lines. A limit of 0 is asked of the engine
/// like any other: it answers with no line, and still names a computer it does not hold or a
/// record that does not read. `after_seq` starts the pages after that line, so a reader that
/// holds a record up to one line reads only the lines past it, whatever their times say.
pub export fn ravine_record_query(h: RavineClient, computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, kinds: RavineOptU64, is: i32, limit: RavineOptU32, after_seq: RavineOptU64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    const which = std.enums.fromInt(api.RecordIs, is) orelse return refused(.invalid_input);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    const query = recordQueryOf(computer, since_ns, until_ns, kinds, which, limit, after_seq);
    var pages = client_mod.RecordPages.init(&e.client.reads, query);
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |lines| text.appendSlice(g.gpa, lines) catch |err| switch (err) {
            error.OutOfMemory => return noMemory(),
        },
        .refused => |code| return refused(code),
    };
    return handOutText(o, text.items);
}

fn recordQueryOf(computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, kinds: RavineOptU64, which: api.RecordIs, limit: RavineOptU32, after_seq: RavineOptU64) api.RecordQuery {
    return .{
        .computer = recordOf(computer),
        .since_ns = optI64(since_ns),
        .until_ns = optI64(until_ns),
        .kinds = if (kinds.present) kinds.value else null,
        .is = which,
        .limit = if (limit.present) limit.value else null,
        .after_seq = if (after_seq.present) after_seq.value else null,
    };
}

/// What `ravine_record_query_pages` hands each page to: the page's lines, borrowed for the call
/// only, and the caller's `ctx`.
pub const RavineRecordPageFn = *const fn (lines: [*c]const u8, len: usize, ctx: ?*anyopaque) callconv(.c) void;

/// `ravine_record_query`, page by page: each page of lines the engine answers is handed to
/// `on_page` as it comes, and dropped before the next is read, so a caller that keeps only what
/// it needs holds one page at a time, never the whole record. A page that holds no line is not
/// handed out. A failure after some pages ends the read with its status: the pages handed out
/// before it are part of no whole answer. `on_page` runs while the call holds the handle: it
/// must not call the library with the same handle.
pub export fn ravine_record_query_pages(h: RavineClient, computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, kinds: RavineOptU64, is: i32, limit: RavineOptU32, after_seq: RavineOptU64, on_page: ?RavineRecordPageFn, ctx: ?*anyopaque) RavineStatus {
    const call_page = on_page orelse return invalidArg("on_page is NULL");
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    const which = std.enums.fromInt(api.RecordIs, is) orelse return refused(.invalid_input);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var pages = client_mod.RecordPages.init(&e.client.reads, recordQueryOf(computer, since_ns, until_ns, kinds, which, limit, after_seq));
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |lines| if (lines.len > 0) call_page(lines.ptr, lines.len, ctx),
        .refused => |code| return refused(code),
    };
    return ok();
}

pub export fn ravine_record_head(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "record", "head", .{ .computer = recordOf(computer) });
}

pub export fn ravine_record_verify(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "record", "verify", .{ .computer = recordOf(computer) });
}

pub export fn ravine_record_opinions(h: RavineClient, computer: u64, limit: RavineOptU32, after_line: RavineOptU64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    const query: api.OpinionsQuery = .{
        .computer = idOf(api.ComputerId, computer),
        .limit = if (limit.present) limit.value else null,
        .after_line = if (after_line.present) after_line.value else null,
    };
    var pages = client_mod.OpinionsPages.init(&e.client.reads, query);
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |lines| text.appendSlice(g.gpa, lines) catch |err| switch (err) {
            error.OutOfMemory => return noMemory(),
        },
        .refused => |code| return refused(code),
    };
    return handOutText(o, text.items);
}

// receipts -------------------------------------------------------------------------------------

pub export fn ravine_receipts_list(h: RavineClient, computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .receipts_list, .{ .computer = idOf(api.ComputerId, computer), .since_ns = optI64(since_ns), .until_ns = optI64(until_ns), .after = null });
}

pub export fn ravine_receipts_get(h: RavineClient, receipt: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "receipts", "get", .{ .by_id = idOf(api.ReceiptId, receipt) });
}

pub export fn ravine_receipts_get_between(h: RavineClient, computer: u64, from: u64, to: u64, out: ?*RavineBuf) RavineStatus {
    return readOf(readJson, h, out, "receipts", "get", .{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } });
}

/// The receipt as the engine renders it: its text in `out`, or, given `dest_path`, written there
/// by the engine and `out` naming where.
pub export fn ravine_receipts_export(h: RavineClient, receipt: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: RavineStr, out: ?*RavineBuf) RavineStatus {
    return exportReceipt(h, .{ .by_id = idOf(api.ReceiptId, receipt) }, format, include_record, include_diffs, dest_path, out);
}

/// `ravine_receipts_export` of the span `ravine_receipts_get_between` reads.
pub export fn ravine_receipts_export_between(h: RavineClient, computer: u64, from: u64, to: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: RavineStr, out: ?*RavineBuf) RavineStatus {
    return exportReceipt(h, .{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } }, format, include_record, include_diffs, dest_path, out);
}

fn exportReceipt(h: RavineClient, target: api.ReceiptGet, format: i32, include_record: bool, include_diffs: bool, dest_path: RavineStr, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    const f = std.enums.fromInt(api.ExportFormat, format) orelse return refused(.invalid_input);
    const dest = strOf(dest_path) orelse return invalidArg("dest_path");
    const dest_text: ?api.Path = if (dest.len == 0) null else api.Path.init(dest) catch |err| switch (err) {
        error.TooLong => return invalidArg("dest_path is too long"),
    };
    switch (f) {
        .bundle => if (dest_text == null) return invalidArg("a bundle needs dest_path"),
        .markdown, .jsonl => {},
    }
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const c = client_mod.newReadOf(g.gpa, "receipts", "export", .{
        .target = target,
        .format = f,
        .include_record = include_record,
        .include_diffs = include_diffs,
        .dest_path = dest_text,
    }) catch return noMemory();
    defer g.gpa.destroy(c);
    const got = e.client.read(c) catch |err| return fromError(err);
    defer got.deinit(g.gpa);
    switch (got) {
        .bytes => |text| return handOutText(o, text),
        .reply => |r| switch (api.tagOf(api.ReadReply, r)) {
            .refused => return refused(api.caseOf(api.ReadReply, "refused", r).*),
            .receipts_export => return handOut(o, api.ExportResult, api.caseOf(api.ReadReply, "receipts_export", r)),
            // No other reply answers an export.
            .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => return failCode(.protocol_violation, "protocol_violation"),
            .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => return failCode(.protocol_violation, "protocol_violation"),
            .record_query, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get => return failCode(.protocol_violation, "protocol_violation"),
            .extensions_list, .extensions_inspect, .extensions_import => return failCode(.protocol_violation, "protocol_violation"),
            .panels_list, .panels_show => return failCode(.protocol_violation, "protocol_violation"),
        },
    }
}

// panels ---------------------------------------------------------------------------------------

/// The panels of every extension the engine knows, as the JSON text the engine writes
/// (`loop/panels_read.zig`): `where` 0 for every screen, else a `RavinePanelWhere`.
pub export fn ravine_panels_list(h: RavineClient, where: i32, out_json: ?*RavineBuf) RavineStatus {
    const o = out_json orelse return invalidArg("out_json is NULL");
    o.* = empty_buf;
    const w: ?api.PanelWhere = if (where == 0) null else std.enums.fromInt(api.PanelWhere, where) orelse return refused(.invalid_input);
    return readOf(readText, h, o, "panels", "list", .{ .where = w });
}

/// What panel `panel` of extension `extension` shows of the record of `computer`, as the JSON
/// text the engine's evaluator writes (`panels.eval`), byte for byte.
pub export fn ravine_panels_show(h: RavineClient, computer: u64, extension: RavineStr, panel: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const o = out_json orelse return invalidArg("out_json is NULL");
    o.* = empty_buf;
    const ext = api.ExtensionId.init(strOf(extension) orelse return invalidArg("extension")) catch |err| switch (err) {
        error.TooLong => return refused(.unknown_panel),
    };
    const id = api.PanelId.init(strOf(panel) orelse return invalidArg("panel")) catch |err| switch (err) {
        error.TooLong => return refused(.unknown_panel),
    };
    return readOf(readText, h, o, "panels", "show", .{ .computer = idOf(api.ComputerId, computer), .extension = ext, .panel = id });
}

/// A read answered with text in several replies, handed out as the engine wrote it.
fn readText(h: RavineClient, out: ?*RavineBuf, c: *const api.ReadCall) RavineStatus {
    const o = out orelse return invalidArg("out_json is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const got = e.client.read(c) catch |err| return fromError(err);
    defer got.deinit(g.gpa);
    switch (got) {
        .bytes => |text| return handOutText(o, text),
        .reply => |r| switch (api.tagOf(api.ReadReply, r)) {
            .refused => return refused(api.caseOf(api.ReadReply, "refused", r).*),
            // Text comes in parts: any other reply answers no such read.
            .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => return failCode(.protocol_violation, "protocol_violation"),
            .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => return failCode(.protocol_violation, "protocol_violation"),
            .record_query, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => return failCode(.protocol_violation, "protocol_violation"),
            .panels_list, .panels_show, .extensions_list, .extensions_inspect, .extensions_import => return failCode(.protocol_violation, "protocol_violation"),
        },
    }
}

// ---------------------------------------------------------------------------------------------
// Extensions on the engine (`importing-an-extension`)
// ---------------------------------------------------------------------------------------------

/// A read whose answer is JSON text in parts: an extension's list or inspection.
fn extensionText(h: RavineClient, out: ?*RavineBuf, c: *const api.ReadCall) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const got = e.client.read(c) catch |err| return fromError(err);
    defer got.deinit(g.gpa);
    switch (got) {
        .bytes => |text| return handOutText(o, text),
        .reply => |r| switch (api.tagOf(api.ReadReply, r)) {
            .refused => return refused(api.caseOf(api.ReadReply, "refused", r).*),
            .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => return failCode(.protocol_violation, "protocol_violation"),
            .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => return failCode(.protocol_violation, "protocol_violation"),
            .record_query, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => return failCode(.protocol_violation, "protocol_violation"),
            .extensions_list, .extensions_inspect, .extensions_import, .panels_list, .panels_show => return failCode(.protocol_violation, "protocol_violation"),
        },
    }
}

/// Every extension the engine holds, shipped and imported, with what each brings and the
/// computers it is installed on, as JSON.
pub export fn ravine_extensions_list(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return extensionText(h, out, &extensions_list_call);
}

/// An extension's manifest, its grants, as JSON and as the lines a person reads, its digest and
/// its files; with `computer` not 0, what installing or enabling it there would change.
pub export fn ravine_extensions_inspect(h: RavineClient, id: RavineStr, computer: u64, out: ?*RavineBuf) RavineStatus {
    if (out) |o| o.* = empty_buf;
    const ext = textOf(api.ExtensionId, id) orelse return refused(.invalid_input);
    return readOf(extensionText, h, out, "extensions", "inspect", .{ .id = ext, .computer = if (computer == 0) null else idOf(api.ComputerId, computer) });
}

/// What a manifest refused for its size says, as the engine says it of any refused manifest.
const too_large = "{\"error\":\"tooLarge\",\"field\":\"\"}";

/// Imports a manifest into the engine: it changes no computer. On RAVINE_OK, `out` holds the
/// extension's id and digest. A refusal is its code with `{"error":"<reason>","field":"<path>"}`
/// as its message; a refused manifest's code is RAVINE_MANIFEST_REFUSED.
pub export fn ravine_extensions_import(h: RavineClient, manifest_json: RavineStr, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    const bytes = strOf(manifest_json) orelse return invalidArg("manifest_json");
    if (bytes.len > api.ManifestBytes.capacity) return fail(@intCast(@backingInt(api.ErrorCode.manifest_refused)), too_large);
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    // A manifest is up to a frame's body: it is built in place, never on the stack.
    const c = client_mod.newRead(g.gpa, "extensions", "import") catch return noMemory();
    defer g.gpa.destroy(c);
    const m = &client_mod.readPayload("extensions", "import", c).manifest;
    m.* = .{};
    @memcpy(m.bytes[0..bytes.len], bytes);
    m.len = @intCast(bytes.len);
    const r = e.client.readReply(c) catch |err| return fromError(err);
    defer g.gpa.destroy(r);
    switch (api.tagOf(api.ReadReply, r)) {
        .refused => return refused(api.caseOf(api.ReadReply, "refused", r).*),
        .extensions_import => switch (api.constCaseOf(api.ReadReply, "extensions_import", r).*) {
            .imported => |*x| return handOut(o, api.ExtensionImported, x),
            .refused => |*x| {
                var aw: std.Io.Writer.Allocating = .init(g.gpa);
                defer aw.deinit();
                var jw: json.Stringify = .{ .writer = &aw.writer };
                writeImportRefusal(&jw, x) catch |err| switch (err) {
                    error.WriteFailed => return noMemory(),
                };
                return fail(@intCast(@backingInt(x.code)), aw.written());
            },
        },
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .network_list_rules, .network_list_asks => return failCode(.protocol_violation, "protocol_violation"),
        .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => return failCode(.protocol_violation, "protocol_violation"),
        .record_query, .record_head, .record_verify, .record_opinions, .receipts_list, .receipts_get, .receipts_export => return failCode(.protocol_violation, "protocol_violation"),
        .extensions_list, .extensions_inspect, .panels_list, .panels_show => return failCode(.protocol_violation, "protocol_violation"),
    }
}

fn writeImportRefusal(jw: *json.Stringify, x: *const api.ImportRefusal) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("error");
    try jw.write(if (x.reason.len == 0) @tagName(x.code) else x.reason.slice());
    try jw.objectField("field");
    try jw.write(x.field.slice());
    try jw.endObject();
}

/// The digest an install or an enable confirms: 64 hex digits, as the grants show it.
fn digestOf(s: RavineStr) ?[32]u8 {
    const hex = strOf(s) orelse return null;
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return null,
    };
    return out;
}

/// Installs an extension on a computer, confirming the grants shown under `shown_digest`.
pub export fn ravine_extensions_install(h: RavineClient, computer: u64, id: RavineStr, shown_digest: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .extensions = .{ .install = .{
        .computer = idOf(api.ComputerId, computer),
        .id = textOf(api.ExtensionId, id) orelse return refused(.invalid_input),
        .shown_digest = digestOf(shown_digest) orelse return refused(.invalid_input),
    } } };
    return mutate(h, out, &c);
}

/// Enables an extension installed and disabled on a computer, confirming the grants shown.
pub export fn ravine_extensions_enable(h: RavineClient, computer: u64, id: RavineStr, shown_digest: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .extensions = .{ .enable = .{
        .computer = idOf(api.ComputerId, computer),
        .id = textOf(api.ExtensionId, id) orelse return refused(.invalid_input),
        .shown_digest = digestOf(shown_digest) orelse return refused(.invalid_input),
    } } };
    return mutate(h, out, &c);
}

/// Takes an extension's rules out of a computer; its hosts stay.
pub export fn ravine_extensions_disable(h: RavineClient, computer: u64, id: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .extensions = .{ .disable = .{
        .computer = idOf(api.ComputerId, computer),
        .id = textOf(api.ExtensionId, id) orelse return refused(.invalid_input),
    } } };
    return mutate(h, out, &c);
}

/// Removes an imported extension that no computer has enabled.
pub export fn ravine_extensions_remove(h: RavineClient, id: RavineStr, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const c: api.MutationCall = .{ .extensions = .{ .remove = .{ .id = textOf(api.ExtensionId, id) orelse return refused(.invalid_input) } } };
    return mutate(h, out, &c);
}

// ---------------------------------------------------------------------------------------------
// Extensions: read with no engine, no handle and no `ravine_client_init`
// ---------------------------------------------------------------------------------------------

/// Reads `manifest_json` as the engine reads a data-only extension's manifest
/// (`extensions.manifest.parseAndValidate`) and hands the app the manifest read, as
/// `Manifest.writeJson` writes it. A refused manifest is `invalid_input`, its message the
/// refusal as `writeRefusal` writes it. It needs no handle and no started library: its buffers
/// are loose ones (`Loose`).
pub export fn ravine_extension_manifest_read(manifest_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;
    const bytes = strOf(manifest_json) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "manifest_json");
    const reply = extensions.manifest.answer(gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    switch (reply) {
        .manifest => |text| {
            defer gpa.free(text);
            o.* = looseBuf(gpa, text) catch |err| switch (err) {
                error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
            };
            return ok();
        },
        .refused => |text| {
            defer gpa.free(text);
            // A refusal whose reason cannot be handed out is no refusal the app can read: it is
            // the memory that ran out.
            const message = looseBuf(gpa, text) catch |err| switch (err) {
                error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
            };
            return .{ .code = @intCast(@backingInt(api.ErrorCode.invalid_input)), .message = message };
        },
    }
}

const IncludeCheckError = error{
    BadPath,
    NotRegular,
    NotYours,
    WritableByOthers,
    TooLarge,
    Busy,
    AliasCollision,
    ReadFailed,
    WriteFailed,
    NameTooLong,
};

fn includeErrorName(err: IncludeCheckError) []const u8 {
    return switch (err) {
        error.BadPath => "bad_path",
        error.NotRegular => "not_regular",
        error.NotYours => "not_yours",
        error.WritableByOthers => "writable_by_others",
        error.TooLarge => "too_large",
        error.Busy => "busy",
        error.AliasCollision => "alias_collision",
        error.ReadFailed => "read_failed",
        error.WriteFailed => "write_failed",
        error.NameTooLong => "name_too_long",
    };
}

fn sshIncludeStateStr(s: ssh.include.State) []const u8 {
    return switch (s) {
        .absent => "absent",
        .first => "first",
        .misplaced => "misplaced",
    };
}

fn isSymlinkPath(path: [:0]const u8) bool {
    const info = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return switch (info.kind) {
        .symlink => true,
        .file, .directory, .socket, .other => false,
    };
}

const IncludeOp = enum { state, install, uninstall };

/// Shared implementation for `ravine_ssh_include_state`, `ravine_ssh_include_install`, and
/// `ravine_ssh_include_uninstall`. Needs no engine, no handle and no `ravine_client_init`: its
/// buffers are loose ones (`Loose`).
fn sshIncludeOp(op: IncludeOp, data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;
    const raw_data = strOf(data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir");
    if (raw_data.len == 0) return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is empty");
    const raw_cfg = strOf(user_ssh_config) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "user_ssh_config");

    const trimmed = std.mem.trimEnd(u8, raw_data, "/");
    var given_buf: sys.PathBuf = undefined;
    var real_buf: [sys.path_max]u8 = undefined;
    const data_path: []const u8 = if (sys.pathZ(&given_buf, "{s}", .{trimmed})) |given|
        sys.realpath(given, &real_buf) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => trimmed,
        }
    else |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };

    var local_buf: sys.PathBuf = undefined;
    const local_path = sys.pathZ(&local_buf, "{s}/ssh/config", .{data_path}) catch |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };
    var remote_buf: sys.PathBuf = undefined;
    const remote_path = sys.pathZ(&remote_buf, "{s}/ssh/{s}", .{ data_path, ssh.fleet.conf_name }) catch |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };
    var ravine_buf: sys.PathBuf = undefined;
    const ravine_conf_path = sys.pathZ(&ravine_buf, "{s}/ssh/{s}", .{ data_path, ssh.include.ravine_conf_name }) catch |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };
    var line_buf: [ssh.include.line_max]u8 = undefined;
    var err_name: ?[]const u8 = null;
    const include_line: []const u8 = ssh.include.lineOf(&line_buf, ravine_conf_path) catch |err| switch (err) {
        error.BadPath => blk: {
            err_name = "bad_path";
            break :blk "";
        },
    };

    var cfg_buf: sys.PathBuf = undefined;
    const cfg_z: ?[:0]const u8 = resolveUserSshConfig(&cfg_buf, raw_cfg) catch |err| switch (err) {
        error.NameTooLong => blk: {
            err_name = "name_too_long";
            break :blk null;
        },
    };

    var overall_state: ssh.include.State = .absent;
    var local_state: ssh.include.State = .absent;
    var remote_state: ssh.include.State = .absent;
    var is_symlink = false;
    var changed = false;

    if (cfg_z) |cfg| {
        is_symlink = isSymlinkPath(cfg);
        switch (op) {
            .state => {},
            .install => {
                if (ssh.include.installRavine(gpa, cfg, data_path)) |did_change| {
                    changed = did_change;
                } else |err| switch (err) {
                    error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
                    error.NotRegular => err_name = if (is_symlink) "symlink" else "not_regular",
                    error.BadPath,
                    error.NotYours,
                    error.WritableByOthers,
                    error.TooLarge,
                    error.Busy,
                    error.AliasCollision,
                    error.ReadFailed,
                    error.WriteFailed,
                    error.NameTooLong,
                    => |e| err_name = includeErrorName(e),
                }
            },
            .uninstall => {
                if (ssh.include.uninstallRavine(gpa, cfg, data_path)) |did_change| {
                    changed = did_change;
                } else |err| switch (err) {
                    error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
                    error.NotRegular => err_name = if (is_symlink) "symlink" else "not_regular",
                    error.BadPath,
                    error.NotYours,
                    error.WritableByOthers,
                    error.TooLarge,
                    error.Busy,
                    error.AliasCollision,
                    error.ReadFailed,
                    error.WriteFailed,
                    error.NameTooLong,
                    => |e| err_name = includeErrorName(e),
                }
            },
        }

        const should_inspect = switch (op) {
            .state => err_name == null,
            .install, .uninstall => err_name == null or is_symlink,
        };
        if (should_inspect) {
            if (ssh.include.ravineState(gpa, cfg, data_path)) |st_val| {
                var rstate = st_val;
                defer rstate.deinit(gpa);
                overall_state = rstate.state;
                local_state = rstate.local;
                remote_state = rstate.remote;
                is_symlink = rstate.is_symlink;
                // On macOS, callers may pass a symlinked path (such as /var/... or /tmp/...) that
                // differs from realpath (/private/...): if not already .first on realpath, also
                // check the un-resolved path written by `ravine ssh-install --data`.
                if (!std.mem.eql(u8, data_path, trimmed)) {
                    if (ssh.include.ravineState(gpa, cfg, trimmed)) |alt_val| {
                        var alt = alt_val;
                        defer alt.deinit(gpa);
                        overall_state = betterIncludeState(overall_state, alt.state);
                        local_state = betterIncludeState(local_state, alt.local);
                        remote_state = betterIncludeState(remote_state, alt.remote);
                    } else |err| switch (err) {
                        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
                        error.BadPath, error.NotRegular, error.NotYours, error.WritableByOthers, error.TooLarge, error.Busy, error.AliasCollision, error.ReadFailed, error.WriteFailed, error.NameTooLong => {},
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
                error.BadPath,
                error.NotRegular,
                error.NotYours,
                error.WritableByOthers,
                error.TooLarge,
                error.Busy,
                error.AliasCollision,
                error.ReadFailed,
                error.WriteFailed,
                error.NameTooLong,
                => |e| if (err_name == null) {
                    err_name = includeErrorName(e);
                },
            }
        }
    } else switch (op) {
        .state => {},
        .install, .uninstall => if (err_name == null) {
            err_name = "bad_path";
        },
    }

    const with_changed: ?bool = switch (op) {
        .state => null,
        .install, .uninstall => changed,
    };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeSshIncludeJson(&jw, with_changed, overall_state, is_symlink, include_line, ravine_conf_path, local_state, remote_state, err_name, local_path, remote_path) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

/// Reports where this machine's SSH settings (`user_ssh_config`, or `$HOME/.ssh/config` when
/// empty) include `{data_dir}/ssh/ravine.conf` (and legacy `config` + `remote.conf`). Needs no
/// engine, no handle and no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_ssh_include_state(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.state, data_dir, user_ssh_config, out_json);
}

/// Installs `Include "{data_dir}/ssh/ravine.conf"` at the top of `user_ssh_config` (or
/// `$HOME/.ssh/config` when empty), ensuring `{data_dir}/ssh/ravine.conf` exists. If the config
/// is a symlink, leaves it untouched and returns `RAVINE_OK` with `"is_symlink":true,"error":"symlink"`.
pub export fn ravine_ssh_include_install(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.install, data_dir, user_ssh_config, out_json);
}

/// Removes Ravine's include lines from `user_ssh_config` (or `$HOME/.ssh/config` when empty). If
/// the config is a symlink, leaves it untouched and returns `RAVINE_OK` with `"is_symlink":true,"error":"symlink"`.
pub export fn ravine_ssh_include_uninstall(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.uninstall, data_dir, user_ssh_config, out_json);
}

fn betterIncludeState(a: ssh.include.State, b: ssh.include.State) ssh.include.State {
    return switch (a) {
        .first => .first,
        .misplaced => switch (b) {
            .first => .first,
            .misplaced, .absent => .misplaced,
        },
        .absent => b,
    };
}

fn writeSshIncludeJson(
    jw: *json.Stringify,
    changed: ?bool,
    overall_state: ssh.include.State,
    is_symlink: bool,
    include_line: []const u8,
    ravine_conf_path: []const u8,
    local_state: ssh.include.State,
    remote_state: ssh.include.State,
    err_name: ?[]const u8,
    local_path: []const u8,
    remote_path: []const u8,
) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    if (changed) |c| {
        try jw.objectField("changed");
        try jw.write(c);
    }
    try jw.objectField("state");
    try jw.write(sshIncludeStateStr(overall_state));
    try jw.objectField("is_symlink");
    try jw.write(is_symlink);
    try jw.objectField("include_line");
    try jw.write(include_line);
    try jw.objectField("ravine_conf_path");
    try jw.write(ravine_conf_path);
    try jw.objectField("local");
    try jw.write(sshIncludeStateStr(local_state));
    try jw.objectField("remote");
    try jw.write(sshIncludeStateStr(remote_state));
    try jw.objectField("error");
    try jw.write(err_name);
    try jw.objectField("local_config_path");
    try jw.write(local_path);
    try jw.objectField("remote_config_path");
    try jw.write(remote_path);
    try jw.endObject();
}

const CliLinkOp = enum { state, install, remove };

fn cliLinkStatusStr(s: io.cli_link.Status) []const u8 {
    return switch (s) {
        .absent => "absent",
        .linked => "linked",
        .file_in_way => "file_in_way",
    };
}

fn failCliLinkError(gpa: std.mem.Allocator, err: io.cli_link.Error) RavineStatus {
    return switch (err) {
        error.InvalidAppPath => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_app_path"),
        error.InvalidHomeDir => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_home_dir"),
        error.AccessDenied => looseFail(gpa, @backingInt(api.ErrorCode.not_allowed), "access_denied"),
        error.NameTooLong => looseFail(gpa, @backingInt(Code.invalid_argument), "name_too_long"),
        error.ReadFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "read_failed"),
        error.WriteFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "write_failed"),
        error.OutOfMemory => looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
}

fn cliLinkOp(
    op: CliLinkOp,
    app_ravine_path: RavineStr,
    path_env: RavineStr,
    home_dir: RavineStr,
    include_macos_standard_dirs: bool,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;

    const app_path = strOf(app_ravine_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "app_ravine_path");
    const opt_path_env: ?[]const u8 = if (path_env.ptr) |p|
        p[0..path_env.len]
    else if (path_env.len != 0)
        return looseFail(gpa, @backingInt(Code.invalid_argument), "path_env")
    else
        null;
    const raw_home = strOf(home_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "home_dir");
    const resolved_home: []const u8 = if (raw_home.len > 0)
        raw_home
    else
        sys.getenv("HOME") orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_home_dir");

    const opts: io.cli_link.Options = .{
        .app_ravine_path = app_path,
        .path_env = opt_path_env,
        .home_dir = resolved_home,
        .include_macos_standard_dirs = include_macos_standard_dirs,
    };

    var st: io.cli_link.State = switch (op) {
        .state => io.cli_link.state(gpa, opts) catch |err| return failCliLinkError(gpa, err),
        .install => io.cli_link.install(gpa, opts) catch |err| return failCliLinkError(gpa, err),
        .remove => io.cli_link.remove(gpa, opts) catch |err| return failCliLinkError(gpa, err),
    };
    defer st.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeCliLinkJson(&jw, &st) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeCliLinkJson(jw: *json.Stringify, st: *const io.cli_link.State) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("status");
    try jw.write(cliLinkStatusStr(st.status));
    try jw.objectField("link_path");
    try jw.write(st.link_path);
    try jw.objectField("target_path");
    try jw.write(st.target_path);
    try jw.objectField("dir_on_path");
    try jw.write(st.dir_on_path);
    try jw.endObject();
}

/// Inspects candidate PATH directories for a `ravine` CLI symlink. Needs no engine, no handle and
/// no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_cli_link_state(
    app_ravine_path: RavineStr,
    path_env: RavineStr,
    home_dir: RavineStr,
    include_macos_standard_dirs: bool,
    out_json: ?*RavineBuf,
) RavineStatus {
    return cliLinkOp(.state, app_ravine_path, path_env, home_dir, include_macos_standard_dirs, out_json);
}

/// Links `ravine` to `app_ravine_path` in the highest-priority user-writable PATH directory (or
/// `~/.local/bin`), leaving regular files and foreign symlinks untouched. Needs no engine, no
/// handle and no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_cli_link_install(
    app_ravine_path: RavineStr,
    path_env: RavineStr,
    home_dir: RavineStr,
    include_macos_standard_dirs: bool,
    out_json: ?*RavineBuf,
) RavineStatus {
    return cliLinkOp(.install, app_ravine_path, path_env, home_dir, include_macos_standard_dirs, out_json);
}

/// Removes a Ravine-owned `ravine` symlink, leaving regular files and foreign symlinks untouched.
/// Needs no engine, no handle and no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_cli_link_remove(
    app_ravine_path: RavineStr,
    path_env: RavineStr,
    home_dir: RavineStr,
    include_macos_standard_dirs: bool,
    out_json: ?*RavineBuf,
) RavineStatus {
    return cliLinkOp(.remove, app_ravine_path, path_env, home_dir, include_macos_standard_dirs, out_json);
}

/// Resolves the user SSH config path: `raw_cfg` if non-empty, else `$HOME/.ssh/config`.
fn resolveUserSshConfig(buf: *sys.PathBuf, raw_cfg: []const u8) error{NameTooLong}!?[:0]const u8 {
    if (raw_cfg.len > 0) return try sys.pathZ(buf, "{s}", .{raw_cfg});
    const home = io.default_data.Env.process.get("HOME") orelse return null;
    return try sys.pathZ(buf, "{s}/.ssh/config", .{home});
}

const ConfWriteOutcome = struct {
    entries: usize = 0,
    err_tag: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

fn writeRemoteConfOutcome(
    gpa: std.mem.Allocator,
    real_data: []const u8,
    registry: *const io.hosts.Registry,
    skip_host: ?[]const u8,
    ravine_path: []const u8,
    user_cfg: ?[:0]const u8,
) error{OutOfMemory}!ConfWriteOutcome {
    const written = ssh.sync.writeRemoteConf(gpa, real_data, registry, skip_host, ravine_path, user_cfg) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AliasCollision => .{ .err_tag = "alias_collision", .message = "A Host line of your SSH settings names one of these computers: the entries were not written. Rename the host there or the computer." },
        error.UserConfigUnsafe => .{ .err_tag = "user_config_unsafe", .message = "Your SSH settings could not be read as yours alone to write, so the entries were not written." },
        error.TooManyEntries => .{ .err_tag = "too_many_entries", .message = "The servers hold more computers than one file of entries takes: the entries were not written." },
        error.BadAlias, error.BadUser, error.BadPath, error.DuplicateAlias, error.BadComputer, error.TooLarge => .{ .err_tag = "bad_entries", .message = "What is kept of the servers' computers is not what SSH entries are written from: the entries were not written." },
        error.WriteFailed, error.NameTooLong => .{ .err_tag = "write_failed", .message = "ssh/remote.conf could not be written in the data directory." },
    };
    return .{ .entries = written.entries };
}

fn finishSyncJson(
    gpa: std.mem.Allocator,
    o: *RavineBuf,
    is_ok: bool,
    computers: usize,
    pinned: usize,
    entries: usize,
    err_tag: ?[]const u8,
    message: ?[]const u8,
    cert_signed: bool,
) RavineStatus {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeSyncJson(&jw, is_ok, computers, pinned, entries, err_tag, message, cert_signed) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeSyncJson(
    jw: *json.Stringify,
    is_ok: bool,
    computers: usize,
    pinned: usize,
    entries: usize,
    err_tag: ?[]const u8,
    message: ?[]const u8,
    cert_signed: bool,
) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("ok");
    try jw.write(is_ok);
    try jw.objectField("computers");
    try jw.write(computers);
    try jw.objectField("pinned");
    try jw.write(pinned);
    try jw.objectField("entries");
    try jw.write(entries);
    try jw.objectField("error");
    try jw.write(err_tag);
    try jw.objectField("message");
    try jw.write(message);
    try jw.objectField("cert_signed");
    try jw.write(cert_signed);
    try jw.endObject();
}

pub export fn ravine_host_sync_ssh(
    data_dir: RavineStr,
    host_name: RavineStr,
    ravine_path: RavineStr,
    user_ssh_config: RavineStr,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;
    const raw_data = strOf(data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir");
    if (raw_data.len == 0) return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is empty");
    const host = strOf(host_name) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "host_name");
    if (!io.hosts.validName(host)) return looseFail(gpa, @backingInt(Code.invalid_argument), "host_name is invalid");
    const ravine_p = strOf(ravine_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ravine_path");
    if (!ssh.names.validPath(ravine_p)) return looseFail(gpa, @backingInt(Code.invalid_argument), "ravine_path is invalid");
    const raw_cfg = strOf(user_ssh_config) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "user_ssh_config");

    const trimmed = std.mem.trimEnd(u8, raw_data, "/");
    var given_buf: sys.PathBuf = undefined;
    const given = sys.pathZ(&given_buf, "{s}", .{trimmed}) catch |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };
    var real_buf: [sys.path_max]u8 = undefined;
    const real_data = sys.realpath(given, &real_buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return finishSyncJson(gpa, o, false, 0, 0, 0, "data_dir_unreadable", "The data directory could not be read.", false),
    };
    if (!ssh.names.validPath(real_data)) return finishSyncJson(gpa, o, false, 0, 0, 0, "bad_path", "The data directory path holds a character SSH settings cannot quote.", false);

    var cfg_buf: sys.PathBuf = undefined;
    const user_cfg = resolveUserSshConfig(&cfg_buf, raw_cfg) catch |err| switch (err) {
        error.NameTooLong => return finishSyncJson(gpa, o, false, 0, 0, 0, "bad_path", "The path of your SSH settings is too long.", false),
    };

    var registry = io.hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
        error.Damaged, error.ReadFailed, error.NameTooLong => return finishSyncJson(gpa, o, false, 0, 0, 0, "hosts_unreadable", "hosts.json in the data directory could not be read.", false),
    };
    defer registry.deinit();
    const h = registry.find(host) orelse return finishSyncJson(gpa, o, false, 0, 0, 0, "unknown_host", "No server is registered under this name.", false);

    var key_buf: [ssh.clients.line_len + 1]u8 = undefined;
    const key_line = ssh.sync.ensureIdentityLine(gpa, real_data, &key_buf) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
        error.Busy => return finishSyncJson(gpa, o, false, 0, 0, 0, "busy", "This Mac is preparing its base image, which makes its SSH key.", false),
        error.Damaged => return finishSyncJson(gpa, o, false, 0, 0, 0, "damaged_key", "base/id_ed25519 has no readable public half beside it.", false),
        error.EntropyFailed => return finishSyncJson(gpa, o, false, 0, 0, 0, "entropy_failed", "The system gave no randomness to make this Mac's SSH key.", false),
        error.WriteFailed, error.NameTooLong => return finishSyncJson(gpa, o, false, 0, 0, 0, "write_failed", "This Mac's SSH key could not be written in base/.", false),
    };

    const opts = clientOptions();
    const synced = ssh.sync.syncHost(gpa, .{ .ssh_path = opts.ssh_path, .connect_timeout_s = opts.ssh_connect_timeout_s }, real_data, h, key_line) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    var computers: usize = 0;
    var pinned: usize = 0;
    var cert_signed = false;
    var host_err: ?[]const u8 = null;
    var host_msg: ?[]const u8 = null;
    switch (synced) {
        .done => |done| {
            gpa.free(done.authorize_text);
            computers = done.kept.computers;
            pinned = done.kept.pinned;
            cert_signed = done.cert_signed;
        },
        .spawn_failed => {
            host_err = "spawn_failed";
            host_msg = "The SSH session to the server could not be started.";
        },
        .unreachable_host => {
            host_err = "unreachable";
            host_msg = "The server did not answer over SSH or refused your key.";
        },
        .authorize_failed => {
            host_err = "authorize_failed";
            host_msg = "ravine on the server did not sign or authorize this Mac's key.";
        },
        .entries_failed => {
            host_err = "entries_failed";
            host_msg = "ravine on the server did not list its computers.";
        },
        .unknown_form => {
            host_err = "unknown_form";
            host_msg = "ravine on the server listed computers in a form this version does not read.";
        },
        .damaged_listing => {
            host_err = "damaged_listing";
            host_msg = "What the server printed is not a valid list of computers.";
        },
        .write_failed => {
            host_err = "write_failed";
            host_msg = "Could not keep what the server listed under ssh/remote/.";
        },
    }

    const conf = writeRemoteConfOutcome(gpa, real_data, &registry, null, ravine_p, user_cfg) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    if (conf.err_tag) |tag| {
        return finishSyncJson(gpa, o, false, computers, pinned, 0, tag, conf.message, cert_signed);
    }
    if (host_err) |tag| {
        return finishSyncJson(gpa, o, false, computers, pinned, conf.entries, tag, host_msg, cert_signed);
    }
    return finishSyncJson(gpa, o, true, computers, pinned, conf.entries, null, null, cert_signed);
}

fn finishDropJson(
    gpa: std.mem.Allocator,
    o: *RavineBuf,
    is_ok: bool,
    entries: usize,
    err_tag: ?[]const u8,
    message: ?[]const u8,
) RavineStatus {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeDropJson(&jw, is_ok, entries, err_tag, message) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeDropJson(
    jw: *json.Stringify,
    is_ok: bool,
    entries: usize,
    err_tag: ?[]const u8,
    message: ?[]const u8,
) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("ok");
    try jw.write(is_ok);
    try jw.objectField("entries");
    try jw.write(entries);
    try jw.objectField("error");
    try jw.write(err_tag);
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
}

fn pathExists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return true;
}

pub export fn ravine_host_drop_ssh(
    data_dir: RavineStr,
    host_name: RavineStr,
    ravine_path: RavineStr,
    user_ssh_config: RavineStr,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;
    const raw_data = strOf(data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir");
    if (raw_data.len == 0) return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is empty");
    const host = strOf(host_name) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "host_name");
    if (!io.hosts.validName(host)) return looseFail(gpa, @backingInt(Code.invalid_argument), "host_name is invalid");
    const ravine_p = strOf(ravine_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ravine_path");
    if (!ssh.names.validPath(ravine_p)) return looseFail(gpa, @backingInt(Code.invalid_argument), "ravine_path is invalid");
    const raw_cfg = strOf(user_ssh_config) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "user_ssh_config");

    const trimmed = std.mem.trimEnd(u8, raw_data, "/");
    var given_buf: sys.PathBuf = undefined;
    const given = sys.pathZ(&given_buf, "{s}", .{trimmed}) catch |err| switch (err) {
        error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "data_dir is too long"),
    };
    var real_buf: [sys.path_max]u8 = undefined;
    const real_data = sys.realpath(given, &real_buf) catch |err| switch (err) {
        error.NotFound => return finishDropJson(gpa, o, true, 0, null, null),
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return finishDropJson(gpa, o, false, 0, "data_dir_unreadable", "The data directory could not be read."),
    };
    if (!ssh.names.validPath(real_data)) return finishDropJson(gpa, o, false, 0, "bad_path", "The data directory path holds a character SSH settings cannot quote.");

    var kept_buf: sys.PathBuf = undefined;
    const had_kept = if (sys.pathZ(&kept_buf, "{s}/ssh/remote/{s}", .{ real_data, host })) |p| pathExists(p) else |err| switch (err) {
        error.NameTooLong => false,
    };
    var conf_buf: sys.PathBuf = undefined;
    const had_conf = if (sys.pathZ(&conf_buf, "{s}/ssh/{s}", .{ real_data, ssh.fleet.conf_name })) |p| pathExists(p) else |err| switch (err) {
        error.NameTooLong => false,
    };

    ssh.fleet.forget(gpa, real_data, host) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
        error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => return finishDropJson(gpa, o, false, 0, "write_failed", "What was kept of the host in ssh/remote/ could not be removed."),
    };
    if (!had_kept and !had_conf) return finishDropJson(gpa, o, true, 0, null, null);

    var cfg_buf: sys.PathBuf = undefined;
    const user_cfg = resolveUserSshConfig(&cfg_buf, raw_cfg) catch |err| switch (err) {
        error.NameTooLong => return finishDropJson(gpa, o, false, 0, "bad_path", "The path of your SSH settings is too long."),
    };
    var registry = io.hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
        error.Damaged, error.ReadFailed, error.NameTooLong => return finishDropJson(gpa, o, false, 0, "hosts_unreadable", "hosts.json in the data directory could not be read."),
    };
    defer registry.deinit();
    const conf = writeRemoteConfOutcome(gpa, real_data, &registry, host, ravine_p, user_cfg) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    if (conf.err_tag) |tag| {
        return finishDropJson(gpa, o, false, 0, tag, conf.message);
    }
    return finishDropJson(gpa, o, true, conf.entries, null, null);
}

pub export fn ravine_host_platform(ssh_target: RavineStr, ssh_path: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;
    const target = strOf(ssh_target) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_target");
    if (!io.hosts.validSshTarget(target)) return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_target is not host or user@host");
    const raw_ssh = strOf(ssh_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_path");

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_z: [:0]const u8 = if (raw_ssh.len > 0)
        sys.pathZ(&ssh_buf, "{s}", .{raw_ssh}) catch |err| switch (err) {
            error.NameTooLong => return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_path is too long"),
        }
    else
        clientOptions().ssh_path;

    const probed = ssh.sync.probePlatform(.{ .ssh_path = ssh_z, .connect_timeout_s = 10 }, target);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writePlatformJson(&jw, probed) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writePlatformJson(jw: *json.Stringify, probed: ?ssh.sync.Uname) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("ok");
    try jw.write(probed != null);
    try jw.objectField("os");
    try jw.write(if (probed) |*u| u.os() else null);
    try jw.objectField("arch");
    try jw.write(if (probed) |*u| u.arch() else null);
    try jw.endObject();
}

pub const RavineProgressCb = *const fn (ctx: ?*anyopaque, phase: [*c]const u8, bytes_sent: u64, bytes_total: u64) callconv(.c) void;

const InstallProgressBridge = struct {
    cb: RavineProgressCb,
    ctx: ?*anyopaque,

    fn onProgress(raw_ctx: ?*anyopaque, phase: io.server_setup.InstallPhase, bytes_sent: u64, bytes_total: u64) void {
        const self: *const InstallProgressBridge = @ptrCast(@alignCast(raw_ctx orelse return));
        const phase_z: [*:0]const u8 = switch (phase) {
            .programs => "programs",
            .runtime => "runtime",
            .service => "service",
        };
        self.cb(self.ctx, phase_z, bytes_sent, bytes_total);
    }
};

fn serverCheckOutcomeStr(o: io.server_setup.Outcome) []const u8 {
    return switch (o) {
        .unreachable_host => "unreachable",
        .root_needed => "root_needed",
        .ready => "ready",
        .installed => "installed",
        .older_installed => "older_installed",
        .newer_installed => "newer_installed",
        .unsupported_platform => "unsupported_platform",
    };
}

fn serverPlatformStr(p: io.server_setup.Platform) []const u8 {
    return switch (p) {
        .linux => "linux",
        .mac => "mac",
        .other => "other",
    };
}

fn serverInstallOutcomeStr(o: io.server_setup.InstallOutcome) []const u8 {
    return switch (o) {
        .ok => "ok",
        .hash_mismatch => "hash_mismatch",
        .service_start_failed => "service_start_failed",
        .unreachable_host => "unreachable",
        .failed => "failed",
    };
}

fn serverUninstallOutcomeStr(o: io.server_setup.UninstallOutcome) []const u8 {
    return switch (o) {
        .ok => "ok",
        .unreachable_host => "unreachable",
        .failed => "failed",
    };
}

fn failServerCheckError(gpa: std.mem.Allocator, err: io.server_setup.CheckError) RavineStatus {
    return switch (err) {
        error.InvalidTarget => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_target"),
        error.InvalidDataDir => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_data_dir"),
        error.InvalidVersion => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_version"),
        error.NameTooLong => looseFail(gpa, @backingInt(Code.invalid_argument), "name_too_long"),
        error.OutOfMemory => looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
}

fn failServerInstallError(gpa: std.mem.Allocator, err: io.server_setup.InstallError) RavineStatus {
    return switch (err) {
        error.InvalidTarget => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_target"),
        error.InvalidDataDir => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_data_dir"),
        error.InvalidVersion => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_version"),
        error.InvalidBundle => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_bundle"),
        error.MissingBundleFile => looseFail(gpa, @backingInt(Code.invalid_argument), "missing_bundle_file"),
        error.BundleReadFailed => looseFail(gpa, @backingInt(api.ErrorCode.source_unreadable), "bundle_read_failed"),
        error.NameTooLong => looseFail(gpa, @backingInt(Code.invalid_argument), "name_too_long"),
        error.OutOfMemory => looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
}

fn failServerUninstallError(gpa: std.mem.Allocator, err: io.server_setup.UninstallError) RavineStatus {
    return switch (err) {
        error.InvalidTarget => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_target"),
        error.InvalidDataDir => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_data_dir"),
        error.InvalidHomeDir => looseFail(gpa, @backingInt(Code.invalid_argument), "invalid_home_dir"),
        error.NameTooLong => looseFail(gpa, @backingInt(Code.invalid_argument), "name_too_long"),
        error.WriteFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "write_failed"),
        error.OutOfMemory => looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
}

/// Probes a remote server over SSH without writing anything on the host. Needs no engine, no
/// handle and no `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_server_check(
    ssh_target: RavineStr,
    remote_data_dir: RavineStr,
    local_version: RavineStr,
    ssh_path: RavineStr,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "remote_data_dir");
    const raw_ver = strOf(local_version) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "local_version");
    const raw_ssh = strOf(ssh_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_path");

    const ver = if (raw_ver.len > 0) raw_ver else build_info.version;
    const ssh_bin: []const u8 = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path;

    var res = io.server_setup.checkServer(gpa, .{
        .ssh_target = target,
        .remote_data_dir = if (raw_data.len > 0) raw_data else null,
        .local_version = ver,
        .local_protocol = api.version,
        .min_protocol = minProtocolVersion(),
        .ssh_path = ssh_bin,
    }) catch |err| return failServerCheckError(gpa, err);
    defer res.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeServerCheckJson(&jw, &res) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeServerCheckJson(jw: *json.Stringify, res: *const io.server_setup.CheckResult) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("outcome");
    try jw.write(serverCheckOutcomeStr(res.outcome));
    try jw.objectField("platform");
    try jw.write(serverPlatformStr(res.platform));
    try jw.objectField("os");
    try jw.write(res.os_name);
    try jw.objectField("arch");
    try jw.write(res.arch);
    try jw.objectField("distro");
    try jw.write(res.distro);
    try jw.objectField("home_dir");
    try jw.write(res.home_dir);
    try jw.objectField("data_dir");
    try jw.write(res.data_dir);
    try jw.objectField("kvm_ok");
    try jw.write(res.kvm_ok);
    try jw.objectField("kvm_detail");
    try jw.write(res.kvm_detail);
    try jw.objectField("cow_ok");
    try jw.write(res.cow_ok);
    try jw.objectField("cow_detail");
    try jw.write(res.cow_detail);
    try jw.objectField("linger_ok");
    try jw.write(res.linger_ok);
    try jw.objectField("linger_detail");
    try jw.write(res.linger_detail);
    try jw.objectField("installed_version");
    try jw.write(res.installed_version);
    try jw.objectField("installed_protocol");
    try jw.write(res.installed_protocol);
    try jw.objectField("installed_ravine_path");
    try jw.write(res.installed_ravine_path);
    try jw.objectField("service_active");
    try jw.write(res.service_active);
    try jw.objectField("lib_dir_exists");
    try jw.write(res.lib_dir_exists);
    try jw.objectField("root_command");
    try jw.write(res.root_command);
    try jw.objectField("install_paths");
    try jw.beginObject();
    try jw.objectField("lib_dir");
    try jw.write(res.install_paths.lib_dir);
    try jw.objectField("bin_link");
    try jw.write(res.install_paths.bin_link);
    try jw.objectField("service_unit");
    try jw.write(res.install_paths.service_unit);
    try jw.endObject();
    try jw.endObject();
}

/// Pushes and verifies all 6 bundled server files over SSH, installs into the user-owned fixed
/// paths, and starts the systemd user service. Needs no engine, no handle and no
/// `ravine_client_init`: its buffers are loose ones (`Loose`).
pub export fn ravine_server_install(
    ssh_target: RavineStr,
    remote_data_dir: RavineStr,
    version: RavineStr,
    bundle_dir: RavineStr,
    ssh_path: RavineStr,
    progress_cb: ?RavineProgressCb,
    progress_ctx: ?*anyopaque,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "remote_data_dir");
    const raw_ver = strOf(version) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "version");
    const bundle = strOf(bundle_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "bundle_dir");
    const raw_ssh = strOf(ssh_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_path");

    const ver = if (raw_ver.len > 0) raw_ver else build_info.version;
    const ssh_bin: []const u8 = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path;

    var bridge: InstallProgressBridge = undefined;
    var progress_fn: ?io.server_setup.ProgressFn = null;
    var progress_arg: ?*anyopaque = null;
    if (progress_cb) |cb| {
        bridge = .{ .cb = cb, .ctx = progress_ctx };
        progress_fn = InstallProgressBridge.onProgress;
        progress_arg = &bridge;
    }

    var res = io.server_setup.installServer(gpa, .{
        .ssh_target = target,
        .remote_data_dir = if (raw_data.len > 0) raw_data else null,
        .version = ver,
        .bundle_dir = bundle,
        .ssh_path = ssh_bin,
        .progress_fn = progress_fn,
        .progress_ctx = progress_arg,
    }) catch |err| return failServerInstallError(gpa, err);
    defer res.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeServerInstallJson(&jw, &res) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeServerInstallJson(jw: *json.Stringify, res: *const io.server_setup.InstallResult) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("outcome");
    try jw.write(serverInstallOutcomeStr(res.outcome));
    try jw.objectField("remote_ravine_path");
    try jw.write(res.remote_ravine_path);
    try jw.objectField("remote_data_dir");
    try jw.write(res.remote_data_dir);
    try jw.objectField("failed_file");
    try jw.write(res.failed_file);
    try jw.objectField("journal_command");
    try jw.write(res.journal_command);
    try jw.objectField("detail");
    try jw.write(res.detail);
    try jw.endObject();
}

/// Removes Ravine's user-owned install paths on a remote Linux server over SSH without sudo,
/// leaving `remote_data_dir` untouched. Needs no engine, no handle and no `ravine_client_init`:
/// its buffers are loose ones (`Loose`).
pub export fn ravine_server_uninstall(
    ssh_target: RavineStr,
    remote_data_dir: RavineStr,
    ssh_path: RavineStr,
    out_json: ?*RavineBuf,
) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "remote_data_dir");
    const raw_ssh = strOf(ssh_path) orelse return looseFail(gpa, @backingInt(Code.invalid_argument), "ssh_path");
    const ssh_bin: []const u8 = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path;

    var res = io.server_setup.uninstallServer(gpa, .{
        .ssh_target = target,
        .remote_data_dir = if (raw_data.len > 0) raw_data else null,
        .ssh_path = ssh_bin,
    }) catch |err| return failServerUninstallError(gpa, err);
    defer res.deinit(gpa);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeServerUninstallJson(&jw, &res) catch |err| switch (err) {
        error.WriteFailed => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    o.* = looseBuf(gpa, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory),
    };
    return ok();
}

fn writeServerUninstallJson(jw: *json.Stringify, res: *const io.server_setup.UninstallResult) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("outcome");
    try jw.write(serverUninstallOutcomeStr(res.outcome));
    try jw.objectField("kept_data_dir");
    try jw.write(res.kept_data_dir);
    try jw.objectField("removed_service");
    try jw.write(res.removed_service);
    try jw.objectField("removed_bin");
    try jw.write(res.removed_bin);
    try jw.objectField("removed_lib");
    try jw.write(res.removed_lib);
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The forms this file never uses to take a failure or a case without naming it.
const unnamed_forms = [_][]const u8{ "catch " ++ "{}", "catch " ++ "unreachable", "else " ++ "=>" };

test "every failure caught and every case read in this file is named" {
    const source = @embedFile("c.zig");
    for (unnamed_forms) |form| {
        if (std.mem.indexOf(u8, source, form)) |at| {
            std.debug.print("c.zig: `{s}` at line {d}\n", .{ form, std.mem.count(u8, source[0..at], "\n") + 1 });
            return error.TestUnexpectedResult;
        }
    }
}

fn beginForTest() !void {
    useAllocator(testing.allocator);
    try testing.expectEqual(@as(i32, 0), ravine_client_init().code);
}

fn endForTest() !void {
    try testing.expectEqual(@as(i32, 0), ravine_client_deinit().code);
    useAllocator(null);
}

test "every failure of the client has its own code" {
    try beginForTest();
    const cases = [_]struct { err: CallError, code: i32 }{
        .{ .err = error.EngineUnreachable, .code = @backingInt(api.ErrorCode.engine_unreachable) },
        .{ .err = error.VersionUnsupported, .code = @backingInt(api.ErrorCode.version_unsupported) },
        .{ .err = error.Unauthenticated, .code = @backingInt(api.ErrorCode.unauthenticated) },
        .{ .err = error.OutcomeUnknown, .code = @backingInt(api.ErrorCode.outcome_unknown) },
        .{ .err = error.ProtocolViolation, .code = @backingInt(Code.protocol_violation) },
        .{ .err = error.OutOfMemory, .code = @backingInt(Code.out_of_memory) },
        .{ .err = error.SocketPathTooLong, .code = @backingInt(Code.socket_path_too_long) },
        .{ .err = error.HandleClosed, .code = @backingInt(Code.handle_closed) },
        .{ .err = error.HistoryChanged, .code = @backingInt(Code.history_changed) },
    };
    // Every failure a call can end with is one of the cases.
    try testing.expectEqual(@typeInfo(CallError).error_set.error_names.?.len, cases.len);
    for (cases) |case| {
        var st = fromError(case.err);
        defer _ = ravine_buf_free(&st.message);
        if (st.code != case.code) {
            std.debug.print("{s} is reported as code {d}, not {d}\n", .{ @errorName(case.err), st.code, case.code });
            return error.TestUnexpectedResult;
        }
        // Its message is its name, as the header's `RAVINE_` name spells it.
        try testing.expect(st.message.len > 0);
    }
    try endForTest();
}

test "an accepted reply fills the fields its call names, and no other" {
    const id = struct {
        fn of(comptime Id: type, n: u64) Id {
            return @fromBackingInt(n);
        }
    }.of;
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const Case = struct { accepted: api.Accepted, c: RavineAccepted, about_secret: bool };
    const none: RavineAccepted = .{ .op = 0, .computer = 0, .secret = 0, .checkpoint = 0, .link = 0, .port = 0, .host_port = 0, .details_json = empty_buf };
    var with: RavineAccepted = none;
    const cases = [_]Case{
        .{ .accepted = .unchanged, .c = none, .about_secret = false },
        .{ .accepted = .{ .op = id(api.OperationId, 7) }, .c = blk: {
            with = none;
            with.op = 7;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .computer = .{ .op = id(api.OperationId, 7), .computer = id(api.ComputerId, 2) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.computer = 2;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .secret = .{ .secret = id(api.SecretId, 3), .name = try api.SecretName.init("github"), .allowed_hosts = hosts } }, .c = blk: {
            with = none;
            with.secret = 3;
            break :blk with;
        }, .about_secret = true },
        .{ .accepted = .{ .attachment = .{ .op = id(api.OperationId, 7), .secret = id(api.SecretId, 3), .computer = id(api.ComputerId, 2), .placeholder = api.placeholder(id(api.SecretId, 3)) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.secret = 3;
            with.computer = 2;
            break :blk with;
        }, .about_secret = true },
        .{ .accepted = .{ .checkpoint = .{ .op = id(api.OperationId, 7), .checkpoint = id(api.CheckpointId, 4) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.checkpoint = 4;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link = .{ .op = id(api.OperationId, 7), .link = id(api.LinkId, 5) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.link = 5;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link_callback = .{ .op = id(api.OperationId, 7), .link = id(api.LinkId, 5), .port = id(api.PortId, 6), .host_port = 50946 } }, .c = blk: {
            with = none;
            with.op = 7;
            with.link = 5;
            with.port = 6;
            with.host_port = 50946;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link_denied = id(api.LinkId, 5) }, .c = blk: {
            with = none;
            with.link = 5;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .port = .{ .op = id(api.OperationId, 7), .port = id(api.PortId, 6), .host_port = 20000 } }, .c = blk: {
            with = none;
            with.op = 7;
            with.port = 6;
            with.host_port = 20000;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .ask_dismissed = .{ .computer = id(api.ComputerId, 2), .fingerprint = @splat(7), .line = 3 } }, .c = blk: {
            with = none;
            with.computer = 2;
            break :blk with;
        }, .about_secret = false },
        // A removed extension names only itself, which the call named: no field is filled.
        .{ .accepted = .{ .extension_removed = .{ .id = try api.ExtensionId.init("acme") } }, .c = none, .about_secret = false },
        // A pre-grant made or revoked names its computer.
        .{ .accepted = .{ .ports_granted = .{ .computer = id(api.ComputerId, 2), .first = 3000, .last = 3009 } }, .c = blk: {
            with = none;
            with.computer = 2;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .ports_revoked = .{ .computer = id(api.ComputerId, 2), .first = 3000, .last = 3009 } }, .c = blk: {
            with = none;
            with.computer = 2;
            break :blk with;
        }, .about_secret = false },
    };
    // One case for each shape of an accepted reply.
    try testing.expectEqual(@typeInfo(api.Accepted).@"union".field_names.len, cases.len);
    for (&cases, 0..) |*case, i| {
        try testing.expectEqual(i, @as(usize, @backingInt(std.meta.activeTag(case.accepted))) - 1);
        const details = detailsOf(&case.accepted);
        try testing.expectEqualDeep(case.c, acceptedOf(&details));
        try testing.expectEqual(case.about_secret, aboutSecret(&case.accepted));
    }

    // What `details_json` says of a secret, in the form its first callers read.
    try beginForTest();
    const details = detailsOf(&cases[3].accepted);
    var buf = try jsonBuf(Details, &details);
    try testing.expectEqualStrings(
        "{\"v\":9,\"op\":null,\"computer\":null,\"secret\":3,\"checkpoint\":null,\"link\":null,\"port\":null,\"host_port\":null,\"name\":\"github\",\"allowed_hosts\":[\"api.github.com\"],\"placeholder\":null}",
        buf.ptr.?[0..buf.len],
    );
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&buf).code);
    try endForTest();
}

test "a buffer freed with another length stays whole, and is freed once named right" {
    try beginForTest();
    var buf = try newBuf("abc");
    var wrong: RavineBuf = .{ .ptr = buf.ptr, .len = 2 };
    var st = ravine_buf_free(&wrong);
    try testing.expectEqual(@as(i32, @backingInt(Code.invalid_buffer)), st.code);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&st.message).code);
    try testing.expectEqual(@as(usize, 1), liveBuffers());
    try testing.expectEqualStrings("abc", buf.ptr.?[0..buf.len]);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&buf).code);
    try testing.expectEqual(@as(usize, 0), liveBuffers());
    try endForTest();
}
