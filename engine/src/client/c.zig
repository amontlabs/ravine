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
/// What the hosts of a window share beside the client; public for the test that holds the header's
/// numbers to its own.
pub const appcore = @import("appcore");
const Live = @import("live.zig").Live;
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
    /// `{"v":10,...}`, owned by the caller; `{NULL, 0}` for the other calls.
    details_json: RavineBuf,
};
pub const RavineClient = u64;
pub const RavineOptI64 = extern struct { present: bool, value: i64 };
pub const RavineOptU32 = extern struct { present: bool, value: u32 };
pub const RavineOptU64 = extern struct { present: bool, value: u64 };
/// A window's presenter, a handle as `RavineClient` is, and what it writes into memory the window keeps.
pub const RavinePresenter = u64;
pub const RavineGrainReq = appcore.presenter.GrainRequest;
pub const RavineGrainCol = appcore.grain.Column;
pub const RavineStratumCounts = appcore.stratum.Counts;
pub const RavineApertureParticle = appcore.stratum.Particle;
pub const RavineReceiptSlot = appcore.stratum.Slot;
pub const RavineFeedMeta = appcore.feed.Meta;
pub const RavineVersions = appcore.presenter.Versions;
pub const RavineFollow = extern struct {
    kind: i32,
    history_hi: u64,
    history_lo: u64,
    seq: u64,
    events: u32,
    events_json: RavineBuf,
};

/// The client's own failures, after the engine's (`api.ErrorCode`), which keep their numbers.
pub const Code = appcore.presenter_engine.Code;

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
    /// Entries closed whose last call has not returned yet, plus in-flight `open` calls.
    draining: u32 = 0,
    drain_cond: sys.Cond = .{},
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
    g.mutex.lock();
    defer g.mutex.unlock();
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

/// How long a handle tries to reach another machine again after its connection dropped. Each try is
/// an ssh session, which takes as long as the machine takes to answer or not to: as many as for an
/// engine of this machine would keep a call waiting for minutes on a server that is gone.
const remote_reconnect_ms = 30_000;

/// How the client and the follower of a handle to the engine at `where` connect.
fn optionsAt(where: *const Where) client_mod.Options {
    var opts = clientOptions();
    switch (where.*) {
        .local => {},
        .ssh => opts.reconnect_ms = remote_reconnect_ms,
    }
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
    errdefer wipeAndFree(g.gpa, mem);
    @memcpy(mem[0..bytes.len], bytes);
    try g.buffers.put(g.gpa, @intFromPtr(mem.ptr), mem.len);
    return .{ .ptr = mem.ptr, .len = bytes.len };
}

/// Transfers ownership of `owned` (an exact-length allocation from `g.gpa`) to the caller without
/// copying. Empty slices receive a unique 1-byte allocation so `ravine_buf_free`'s invariant holds.
fn adoptOwnedBuf(owned: []u8) error{OutOfMemory}!RavineBuf {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) {
        wipeAndFree(g.gpa, owned);
        return error.OutOfMemory;
    }
    if (owned.len == 0) {
        g.gpa.free(owned);
        return newBufLocked("");
    }
    errdefer wipeAndFree(g.gpa, owned);
    try g.buffers.put(g.gpa, @intFromPtr(owned.ptr), owned.len);
    return .{ .ptr = owned.ptr, .len = owned.len };
}

/// Frees `mem`, a buffer handed out, wiped first: it may hold the key of a preview. Not through
/// `Allocator.free`, which fills the memory with a pattern of its own before it lets go of it.
fn wipeAndFree(gpa: std.mem.Allocator, mem: []u8) void {
    if (mem.len == 0) return;
    std.crypto.secureZero(u8, mem);
    gpa.rawFree(mem, .of(u8), @returnAddress());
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

/// Registers an already-allocated non-empty slice `mem` (with visible length `len`) in `loose`.
fn registerLooseBuf(gpa: std.mem.Allocator, mem: []u8, len: usize) error{OutOfMemory}!RavineBuf {
    errdefer wipeAndFree(gpa, mem);
    g.mutex.lock();
    defer g.mutex.unlock();
    if (loose.buffers.count() == 0) loose.gpa = gpa;
    loose.buffers.put(loose.gpa, @intFromPtr(mem.ptr), .{ .len = mem.len, .gpa = gpa }) catch |err| switch (err) {
        error.OutOfMemory => {
            dropLooseTableIfEmpty();
            return error.OutOfMemory;
        },
    };
    return .{ .ptr = mem.ptr, .len = len };
}

/// Copies `bytes` into a buffer the caller owns and frees with `ravine_buf_free`, made with
/// `gpa` and held apart from the library's start and stop (`Loose`).
fn looseBuf(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!RavineBuf {
    // A buffer of length 0 still gets one byte, so that every buffer has its own address.
    const mem = try gpa.alloc(u8, @max(bytes.len, 1));
    @memcpy(mem[0..bytes.len], bytes);
    return registerLooseBuf(gpa, mem, bytes.len);
}

/// Transfers ownership of `owned` (an exact-length allocation from `gpa`) into `loose` without
/// copying. Empty slices receive a unique 1-byte allocation so `ravine_buf_free`'s invariant holds.
fn adoptLooseBuf(gpa: std.mem.Allocator, owned: []u8) error{OutOfMemory}!RavineBuf {
    if (owned.len == 0) {
        gpa.free(owned);
        return looseBuf(gpa, "");
    }
    return registerLooseBuf(gpa, owned, owned.len);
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

fn looseArg(gpa: std.mem.Allocator, text: []const u8) RavineStatus {
    return looseFail(gpa, @backingInt(Code.invalid_argument), text);
}

fn looseOom(gpa: std.mem.Allocator) RavineStatus {
    return looseFail(gpa, @backingInt(Code.out_of_memory), out_of_memory);
}

/// Serializes `value` as JSON and hands its exact buffer to the caller as a loose buffer without
/// copying.
fn looseJsonOut(gpa: std.mem.Allocator, o: *RavineBuf, value: anytype) RavineStatus {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    jw.write(value) catch |err| switch (err) {
        error.WriteFailed => return looseOom(gpa),
    };
    const owned = aw.toOwnedSlice() catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    o.* = adoptLooseBuf(gpa, owned) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return ok();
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

/// A call under way on a handle: the entry is held, and its client is this call's alone.
const Call = struct {
    e: *Entry,
    client: *Client,

    /// Null when the call ends here, with `status`.
    fn begin(h: RavineClient, status: *RavineStatus) ?Call {
        const e = acquire(h, status) orelse return null;
        lockCall(e) catch |err| {
            // Made while the entry is held: once it is let go, `ravine_client_deinit` can end and
            // the message would be made in the library started next.
            status.* = fromError(err);
            release(e);
            return null;
        };
        return .{ .e = e, .client = e.client };
    }

    fn end(self: Call) void {
        self.e.call_mutex.unlock();
        release(self.e);
    }
};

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

fn endDrainLocked() void {
    g.draining -= 1;
    if (g.draining == 0) g.drain_cond.broadcast();
}

fn release(e: *Entry) void {
    g.mutex.lock();
    defer g.mutex.unlock();
    e.refs -= 1;
    if (e.closed and e.refs == 0) {
        destroyEntry(e, g.gpa);
        endDrainLocked();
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
        destroyEntry(e, g.gpa);
    } else {
        g.draining += 1;
        interrupt(e);
    }
}

fn destroyEntry(e: *Entry, gpa: std.mem.Allocator) void {
    // A call making a follower holds the entry until it returns.
    std.debug.assert(e.connecting == null);
    if (e.follower) |f| f.close();
    if (e.shown) |p| gpa.destroy(p);
    e.client.close();
    e.where.free(gpa);
    gpa.destroy(e);
}

// ---------------------------------------------------------------------------------------------
// Start, stop, buffers and handles
// ---------------------------------------------------------------------------------------------

pub export fn ravine_client_init() RavineStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (g.initialized) return bare(.already_initialized);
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
    if (!g.initialized or g.shutting_down) return bare(.not_initialized);
    g.shutting_down = true;
    g.epoch += 1;
    const left = g.handles.count() + g.buffers.count();
    var it = g.handles.valueIterator();
    while (it.next()) |e| closeEntry(e.*);
    g.handles.deinit(g.gpa);
    g.handles = .empty;
    // Wait on condvar until every woken call and in-flight open returns before freeing buffers.
    while (g.draining > 0) g.drain_cond.wait(&g.mutex);
    var bit = g.buffers.iterator();
    while (bit.next()) |b| {
        const p: [*]u8 = @ptrFromInt(b.key_ptr.*);
        wipeAndFree(g.gpa, p[0..b.value_ptr.*]);
    }
    g.buffers.deinit(g.gpa);
    g.initialized = false;
    g.shutting_down = false;
    // The library is stopped: a message could not be freed, so this status has none.
    if (left != 0) return bare(.left_open);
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
        wipeAndFree(lb.gpa, p[0..lb.len]);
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
    wipeAndFree(g.gpa, p[0..len]);
    g.mutex.unlock();
    b.* = empty_buf;
    return ok();
}

const OpenCtx = struct { gpa: std.mem.Allocator, epoch: u64 };

fn beginOpen() ?OpenCtx {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return null;
    g.draining += 1;
    return .{ .gpa = g.gpa, .epoch = g.epoch };
}

fn finishOpen() void {
    g.mutex.lock();
    defer g.mutex.unlock();
    endDrainLocked();
}

pub export fn ravine_client_open(data_dir: RavineStr, out: ?*RavineClient) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = 0;
    const data = strOf(data_dir) orelse return invalidArg("data_dir");
    if (data.len == 0) return invalidArg("data_dir is empty");
    const ctx = beginOpen() orelse return bare(.not_initialized);
    defer finishOpen();
    const data_copy = ctx.gpa.dupe(u8, data) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return openAt(ctx, .{ .local = data_copy }, o);
}

pub export fn ravine_client_open_ssh(ssh_target: RavineStr, remote_data_dir: RavineStr, out: ?*RavineClient) RavineStatus {
    return ravine_client_open_ssh_at(ssh_target, remote_data_dir, .{ .ptr = null, .len = 0 }, out);
}

pub export fn ravine_client_open_ssh_at(ssh_target: RavineStr, remote_data_dir: RavineStr, remote_ravine_path: RavineStr, out: ?*RavineClient) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = 0;
    const target = strOf(ssh_target) orelse return invalidArg("ssh_target");
    if (!io.hosts.validSshTarget(target)) return invalidArg("ssh_target is not host or user@host");
    const remote_data = strOf(remote_data_dir) orelse return invalidArg("remote_data_dir");
    if (remote_data.len != 0 and !io.hosts.validRemoteData(remote_data)) return invalidArg("remote_data_dir is not a plain absolute path");
    const remote_ravine = strOf(remote_ravine_path) orelse return invalidArg("remote_ravine_path");
    if (remote_ravine.len != 0 and !io.hosts.validRemoteData(remote_ravine)) return invalidArg("remote_ravine_path is not a plain absolute path");
    const ctx = beginOpen() orelse return bare(.not_initialized);
    defer finishOpen();

    const target_copy = ctx.gpa.dupe(u8, target) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    const data_copy: ?[]u8 = if (remote_data.len == 0) null else ctx.gpa.dupe(u8, remote_data) catch |err| switch (err) {
        error.OutOfMemory => {
            ctx.gpa.free(target_copy);
            return noMemory();
        },
    };
    const ravine_copy: ?[]u8 = if (remote_ravine.len == 0) null else ctx.gpa.dupe(u8, remote_ravine) catch |err| switch (err) {
        error.OutOfMemory => {
            if (data_copy) |d| ctx.gpa.free(d);
            ctx.gpa.free(target_copy);
            return noMemory();
        },
    };
    return openAt(ctx, .{ .ssh = .{ .target = target_copy, .remote_data = data_copy, .remote_ravine = ravine_copy } }, o);
}

/// Connects to the engine at `where`, whose texts it takes, and hands out its handle in `o`.
/// Tracked in `g.draining` by `beginOpen`/`finishOpen` so `ravine_client_deinit` waits for it.
fn openAt(ctx: OpenCtx, where: Where, o: *RavineClient) RavineStatus {
    const client = Client.openAt(ctx.gpa, where.target(), optionsAt(&where)) catch |err| {
        where.free(ctx.gpa);
        return fromError(err);
    };
    const e = ctx.gpa.create(Entry) catch |err| switch (err) {
        error.OutOfMemory => {
            client.close();
            where.free(ctx.gpa);
            return noMemory();
        },
    };
    e.* = .{ .where = where, .client = client };
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down or g.epoch != ctx.epoch) {
        destroyEntry(e, ctx.gpa);
        return bare(.not_initialized);
    }
    const h = g.next_handle;
    g.handles.put(g.gpa, h, e) catch |err| switch (err) {
        error.OutOfMemory => {
            destroyEntry(e, ctx.gpa);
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
    if (!g.initialized or g.shutting_down) return bare(.not_initialized);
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
    // No status is handed out for a closed handle, so none is made.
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
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .version = build_info.version,
        .protocol = api.version,
        .min_protocol = minProtocolVersion(),
        .versions = api.versions_read,
    });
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
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    return switch (call.client.callReply(c) catch |err| return fromError(err)) {
        .accepted => |a| fillAccepted(o, a),
        .refused => |code| refused(code),
    };
}

fn jsonBuf(comptime T: type, v: *const T) error{OutOfMemory}!RavineBuf {
    const Versioned = struct {
        fn write(jw: *json.Stringify, value: *const T) json.Error!void {
            return json.writeVersioned(jw, T, value);
        }
    };
    return jsonBufWith(v, Versioned.write);
}

/// What `write(jw, ctx)` writes, in a buffer the caller owns.
fn jsonBufWith(ctx: anytype, comptime write: anytype) error{OutOfMemory}!RavineBuf {
    return adoptOwnedBuf(try jsonWith(ctx, write));
}

/// What `write(jw, ctx)` writes, of `g.gpa`.
fn jsonWith(ctx: anytype, comptime write: anytype) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    write(&jw, ctx) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

fn writeAnything(jw: *json.Stringify, value: anytype) json.Error!void {
    return jw.write(value);
}

/// Hands `v` to the caller as JSON.
fn handOut(o: *RavineBuf, comptime T: type, v: *const T) RavineStatus {
    o.* = jsonBuf(T, v) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// Hands a small sensitive value (`api.PreviewKey`) to the caller as JSON via a fixed stack
/// buffer wiped with `std.crypto.secureZero` before return, avoiding intermediate heap copies
/// from `std.Io.Writer.Allocating` reallocations.
fn handOutSensitive(o: *RavineBuf, comptime T: type, v: *const T) RavineStatus {
    // Each byte of a key is written as six at most, as `\u0000` is.
    var stack_buf: [64 + 6 * api.PreviewKeyText.capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &stack_buf);
    var w: std.Io.Writer = .fixed(&stack_buf);
    var jw: json.Stringify = .{ .writer = &w };
    json.writeVersioned(&jw, T, v) catch |err| switch (err) {
        error.WriteFailed => return fromError(error.ProtocolViolation),
    };
    o.* = newBuf(w.buffered()) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// Transfers ownership of an exact `g.gpa` slice to the caller without copying.
fn handOutOwned(o: *RavineBuf, owned: []u8) RavineStatus {
    o.* = adoptOwnedBuf(owned) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// Hands the refusal in `r`, or `protocol_violation` for a single reply where bytes answer.
fn refusalFromReply(r: *api.ReadReply) RavineStatus {
    return refused(client_mod.refusalOf(r) orelse return fromError(error.ProtocolViolation));
}

/// A typed read answered with one reply, encoded directly without materializing a 64 KiB
/// `ReadCall` and decoded in place into the client's reusable reply buffer.
fn readActionJson(
    h: RavineClient,
    out: ?*RavineBuf,
    comptime group: std.meta.Tag(api.ReadCall),
    comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
    payload: *const api.ReadActionPayload(group, action),
) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const r = call.client.readActionReplyBorrowed(group, action, payload) catch |err| return fromError(err);
    // The reply that answers a read is named after it.
    const tag = comptime @field(std.meta.Tag(api.ReadReply), @tagName(group) ++ "_" ++ @tagName(action));
    return switch (client_mod.replyAs(tag, r)) {
        .answer => |answer| handOut(o, client_mod.PageOf(tag), answer),
        .refused => |code| refused(code),
        .other => fromError(error.ProtocolViolation),
    };
}

/// A typed read answered with chunked text bytes (panels or extensions), handed out zero-copy.
fn readActionBytes(
    h: RavineClient,
    out: ?*RavineBuf,
    comptime out_null_msg: []const u8,
    comptime group: std.meta.Tag(api.ReadCall),
    comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
    payload: *const api.ReadActionPayload(group, action),
) RavineStatus {
    const o = out orelse return invalidArg(out_null_msg);
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const got = call.client.readActionBorrowed(group, action, payload) catch |err| return fromError(err);
    return switch (got) {
        .bytes => |owned| handOutOwned(o, owned),
        .reply => |r| refusalFromReply(r),
    };
}

/// Writes every page of a paged read as `{"v":10,"rows":[...]}`. Returns the status to hand
/// back when the engine or the protocol stops the read, null once every page is written. Pages that
/// come to more than `api.answer_size_max` are a `protocol_violation`, whatever is still to come.
fn writeAllRows(reads: *ReadClient, aw: *std.Io.Writer.Allocating, comptime tag: std.meta.Tag(api.ReadReply), first: client_mod.Pages(tag).Query) json.Error!?RavineStatus {
    const P = client_mod.Pages(tag);
    var stringify: json.Stringify = .{ .writer = &aw.writer };
    const jw = &stringify;
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    if (comptime P.Row == api.DiffRow) switch (client_mod.diffGaps(reads, &first) catch |err| return fromError(err)) {
        // Before the rows (`api.diff_gaps`), and left out when the engine cannot say.
        .ok => |found| if (found) |gaps| {
            try jw.objectField("gaps");
            try jw.beginArray();
            for (gaps.facts.constSlice()) |*f| try json.write(jw, api.Fact, f);
            try jw.endArray();
            try jw.objectField("omitted_gaps");
            try jw.write(gaps.omitted_facts);
        },
        .refused => |code| return refused(code),
    };
    try jw.objectField("rows");
    try jw.beginArray();
    var pages = P.init(reads, first);
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |page| {
            for (page.rows.constSlice()) |*row| try json.write(jw, P.Row, row);
            if (aw.written().len > api.answer_size_max) return fromError(error.ProtocolViolation);
        },
        .refused => |code| return refused(code),
    };
    try jw.endArray();
    try jw.endObject();
    if (aw.written().len > api.answer_size_max) return fromError(error.ProtocolViolation);
    return null;
}

/// A paged read, every page of it, handed out as `{"v":10,"rows":[...]}`.
fn readAllRows(h: RavineClient, out: ?*RavineBuf, comptime tag: std.meta.Tag(api.ReadReply), first: client_mod.Pages(tag).Query) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    const stopped = writeAllRows(&call.client.reads, &aw, tag, first) catch |err| switch (err) {
        error.WriteFailed => return noMemory(),
    };
    if (stopped) |status| return status;
    const owned = aw.toOwnedSlice() catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return handOutOwned(o, owned);
}

fn textOf(comptime T: type, s: RavineStr) ?T {
    return T.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

fn hex32Of(s: RavineStr) ?[32]u8 {
    const hex = strOf(s) orelse return null;
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return null,
    };
    return out;
}

fn modeOf(raw: i32) ?api.NetworkMode {
    return std.enums.fromInt(api.NetworkMode, raw);
}

// engine ---------------------------------------------------------------------------------------

pub export fn ravine_engine_status(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .engine, .status, &{});
}

pub export fn ravine_engine_stop(h: RavineClient, force: bool, app_managed_only: bool) RavineStatus {
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const reply = call.client.stopEngine(force, app_managed_only) catch |err| return fromError(err);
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
    const f = try Follower.createAt(g.gpa, e.where.target(), optionsAt(&e.where));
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
    // What the wait found is read below by the follower's own poll, which finds a connection that is
    // broken, or was given up, and starts again from the whole state.
    if (!got.made) got.f.wait(timeout_ms);

    // A close on another thread woke the wait: the call ends with it.
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    const f = got.f;
    const polled = f.poll(0);
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    const shown = e.shown.?;
    const update = polled catch |err| {
        if (shown.view().history != f.view().history or shown.view().seq != f.view().seq) {
            shown.resetTo(f.view());
        }
        e.owes_resync = true;
        return fromError(err);
    };
    switch (update) {
        .none => {
            if (shown.view().history != f.view().history or shown.view().seq != f.view().seq) {
                shown.resetTo(f.view());
            }
        },
        .resynced => shown.resetTo(f.view()),
        .events => {
            const h_cur = f.view().history;
            var ok_inc = shown.view().history == h_cur;
            if (ok_inc) {
                for (f.applied.items) |*rec| {
                    shown.receive(h_cur, rec) catch |err| switch (err) {
                        error.HistoryMismatch, error.Gap, error.UnknownRow, error.IdNotNew, error.TableFull => {
                            ok_inc = false;
                            break;
                        },
                    };
                }
            }
            if (!ok_inc or shown.view().history != h_cur or shown.view().seq != f.view().seq) {
                shown.resetTo(f.view());
            }
        },
    }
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
            o.events_json = eventsJson(e.where, f.applied.items) catch |err| switch (err) {
                // The events were applied and cannot be handed out: the caller is told to read
                // the whole state again, never left without them.
                error.OutOfMemory => {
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

const Told = struct { records: []const api.EventRecord, ignored: []const u64, notes: []const Note };

/// The words kept of the import of operation `op`, as a person reads them.
const Note = struct { op: u64, words: []const u8 };

/// What a follow hands out of `records`, with the imports among them that copied a folder Git
/// ignores, and with why one stopped or what it went on without: the engine's driver leaves that
/// beside the computer (`io.import_notes`), where only a program of the same machine reads it.
fn eventsJson(where: Where, records: []const api.EventRecord) error{OutOfMemory}!RavineBuf {
    var ignored: std.ArrayList(u64) = .empty;
    defer ignored.deinit(g.gpa);
    var words: std.heap.ArenaAllocator = .init(g.gpa);
    defer words.deinit();
    var told: std.ArrayList(Note) = .empty;
    switch (where) {
        .ssh => {},
        .local => |data| for (records) |*r| {
            const line = client_mod.eventCase("files_imported", &r.event) orelse continue;
            const notes = try io.import_notes.read(g.gpa, data, line);
            defer notes.deinit(g.gpa);
            if (notes.ignored) try ignored.append(g.gpa, @backingInt(line.op));
            if (notes.words.len == 0) continue;
            // The words name files, whose names can be bytes that are no text.
            var shown: std.Io.Writer.Allocating = .init(words.allocator());
            io.printable.writeEscaped(&shown.writer, std.mem.trimEnd(u8, notes.words, "\n")) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            try told.append(words.allocator(), .{ .op = @backingInt(line.op), .words = shown.written() });
        },
    }
    return jsonBufWith(Told{ .records = records, .ignored = ignored.items, .notes = told.items }, writeRecords);
}

/// `{"v":10,"events":[...]}`, with `"ignored_folders_copied":[...]` and `"import_notes":[...]` when
/// there is one.
fn writeRecords(jw: *json.Stringify, told: Told) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("events");
    try jw.beginArray();
    for (told.records) |*r| try json.write(jw, api.EventRecord, r);
    try jw.endArray();
    if (told.ignored.len > 0) {
        try jw.objectField("ignored_folders_copied");
        try jw.write(told.ignored);
    }
    if (told.notes.len > 0) {
        try jw.objectField("import_notes");
        try jw.write(told.notes);
    }
    try jw.endObject();
}

// computers ------------------------------------------------------------------------------------

pub export fn ravine_computers_setup(h: RavineClient, name: RavineStr, mode: i32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const n = textOf(api.ComputerName, name) orelse return refused(.invalid_input);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = n, .network_mode = m } } };
    return mutate(h, out, &c);
}

pub export fn ravine_computers_list(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .computers, .list, &{});
}

pub export fn ravine_computers_get(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .computers, .get, &.{ .computer = idOf(api.ComputerId, computer) });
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
    const n = textOf(api.ComputerName, name) orelse return refused(.invalid_input);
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
    return readActionJson(h, out, .computers, .ssh_info, &.{ .computer = idOf(api.ComputerId, computer) });
}

// network --------------------------------------------------------------------------------------

pub export fn ravine_network_set_mode(h: RavineClient, computer: u64, mode: i32, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = idOf(api.ComputerId, computer), .mode = m } } };
    return mutate(h, out, &c);
}

fn hostCall(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted, comptime action: std.meta.Tag(api.NetworkMutation)) RavineStatus {
    clearAccepted(out);
    const hv = textOf(api.Host, host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = @unionInit(api.NetworkMutation, @tagName(action), .{ .computer = idOf(api.ComputerId, computer), .host = hv }) };
    return mutate(h, out, &c);
}

pub export fn ravine_network_allow_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return hostCall(h, computer, host, out, .allow_host);
}
pub export fn ravine_network_revoke_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return hostCall(h, computer, host, out, .revoke_host);
}
pub export fn ravine_network_read_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return hostCall(h, computer, host, out, .read_host);
}
pub export fn ravine_network_unread_host(h: RavineClient, computer: u64, host: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return hostCall(h, computer, host, out, .unread_host);
}

pub export fn ravine_network_list_hosts(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .network, .list_hosts, &.{ .computer = idOf(api.ComputerId, computer) });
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
    const hv = textOf(api.Host, host) orelse return refused(.invalid_host);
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
    const hv = textOf(api.Host, host) orelse return refused(.invalid_host);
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
    return readActionJson(h, out, .network, .list_rules, &.{ .computer = idOf(api.ComputerId, computer) });
}

/// The open lines of one computer's ask, or of every computer's when `computer` is 0.
pub export fn ravine_network_list_asks(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .network, .list_asks, &.{ .computer = recordOf(computer) });
}

/// Answers line `line` of the ask line whose fingerprint is `fingerprint`, 64 hex digits, given
/// on the ask at `revision`: `action` 1 allows once, 2 allows and adds a rule, 3 denies, 4
/// always denies.
pub export fn ravine_network_answer_ask(h: RavineClient, computer: u64, fingerprint: RavineStr, line: u32, action: i32, revision: u64, out: ?*RavineAccepted) RavineStatus {
    clearAccepted(out);
    const fp = hex32Of(fingerprint) orelse return refused(.invalid_input);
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
    const fp = hex32Of(fingerprint) orelse return refused(.invalid_input);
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
            const hv = textOf(api.Host, s) orelse return refused(.invalid_host);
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
    const n = textOf(api.ComputerName, name) orelse return refused(.invalid_input);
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
    return readActionJson(h, out, .ports, .list, &.{ .computer = recordOf(computer) });
}

pub export fn ravine_ports_preview_key(h: RavineClient, port: u64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const r = call.client.readActionReplyBorrowed(.ports, .preview_key, &.{ .port = idOf(api.PortId, port) }) catch |err| return fromError(err);
    defer std.crypto.secureZero(u8, std.mem.asBytes(r));
    return switch (client_mod.replyAs(.ports_preview_key, r)) {
        .answer => |answer| handOutSensitive(o, api.PreviewKey, answer),
        .refused => |code| refused(code),
        .other => fromError(error.ProtocolViolation),
    };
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

fn portAccessCall(h: RavineClient, computer: u64, first: u16, last: u16, comptime action: std.meta.Tag(api.PortsMutation)) RavineStatus {
    const c: api.MutationCall = .{ .ports = @unionInit(api.PortsMutation, @tagName(action), .{ .computer = idOf(api.ComputerId, computer), .first = first, .last = last }) };
    var accepted: RavineAccepted = undefined;
    return mutate(h, &accepted, &c);
}

pub export fn ravine_ports_grant(h: RavineClient, computer: u64, first: u16, last: u16) RavineStatus {
    return portAccessCall(h, computer, first, last, .grant);
}

pub export fn ravine_ports_revoke(h: RavineClient, computer: u64, first: u16, last: u16) RavineStatus {
    return portAccessCall(h, computer, first, last, .revoke);
}

// record ---------------------------------------------------------------------------------------

/// The record a call names: a computer's, or the engine's own for 0.
fn recordOf(computer: u64) ?api.ComputerId {
    return if (computer == 0) null else idOf(api.ComputerId, computer);
}

fn optI64(v: RavineOptI64) ?i64 {
    return if (v.present) v.value else null;
}

fn readAllLines(h: RavineClient, out: ?*RavineBuf, comptime PagesT: type, query: PagesT.QueryType) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    var pages = PagesT.init(&call.client.reads, query);
    defer pages.deinit();
    while (pages.next() catch |err| return fromError(err)) |got| switch (got) {
        .ok => |lines| text.appendSlice(g.gpa, lines) catch |err| switch (err) {
            error.OutOfMemory => return noMemory(),
        },
        .refused => |code| return refused(code),
    };
    const owned = text.toOwnedSlice(g.gpa) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return handOutOwned(o, owned);
}

/// Every matching line, page after page, as JSON lines.
pub export fn ravine_record_query(h: RavineClient, computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, kinds: RavineOptU64, is: i32, limit: RavineOptU32, after_seq: RavineOptU64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    const which = std.enums.fromInt(api.RecordIs, is) orelse {
        // Said before the handle is let go: the library may be shut down right after.
        const status = refused(.invalid_input);
        release(e);
        return status;
    };
    release(e);
    return readAllLines(h, o, client_mod.RecordPages, recordQueryOf(computer, since_ns, until_ns, kinds, which, limit, after_seq));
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

pub export fn ravine_record_browse(
    h: RavineClient,
    computer: u64,
    since_ns: RavineOptI64,
    until_ns: RavineOptI64,
    kinds: RavineOptU64,
    is: i32,
    limit: RavineOptU32,
    after_seq: RavineOptU64,
    before_seq: RavineOptU64,
    search: RavineStr,
    out_jsonl: ?*RavineBuf,
    out_next_before_seq: ?*RavineOptU64,
    out_total_lines: ?*u64,
    out_report_count: ?*u64,
) RavineStatus {
    const o = out_jsonl orelse return invalidArg("out_jsonl is NULL");
    o.* = empty_buf;
    if (out_next_before_seq) |p| p.* = .{ .present = false, .value = 0 };
    if (out_total_lines) |p| p.* = 0;
    if (out_report_count) |p| p.* = 0;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    if (call.client.reads.negotiatedVersion() < 10) return refused(.not_supported_in_mvp);
    const which = std.enums.fromInt(api.RecordIs, is) orelse return refused(.invalid_input);
    const search_slice = strOf(search) orelse return invalidArg("search is NULL with non-zero length");
    const search_opt: ?api.RecordSearchText = if (search_slice.len > 0)
        api.RecordSearchText.init(search_slice) catch return refused(.invalid_input)
    else
        null;
    const query: api.RecordBrowse = .{
        .computer = recordOf(computer),
        .since_ns = optI64(since_ns),
        .until_ns = optI64(until_ns),
        .kinds = if (kinds.present) kinds.value else null,
        .is = which,
        .limit = if (limit.present) limit.value else null,
        .after_seq = if (after_seq.present) after_seq.value else null,
        .before_seq = if (before_seq.present) before_seq.value else null,
        .search = search_opt,
    };
    const reply = call.client.reads.readActionReplyBorrowed(.record, .browse, &query) catch |err| return fromError(err);
    const page = switch (client_mod.replyAs(.record_browse, reply)) {
        .answer => |p| p,
        .refused => |code| return refused(code),
        .other => return fromError(error.ProtocolViolation),
    };
    const copied = g.gpa.dupe(u8, page.lines.slice()) catch return noMemory();
    if (out_next_before_seq) |p| p.* = if (page.next_before_seq) |n| .{ .present = true, .value = n } else .{ .present = false, .value = 0 };
    if (out_total_lines) |p| p.* = page.total_lines;
    if (out_report_count) |p| p.* = page.report_count;
    return handOutOwned(o, copied);
}

pub export fn ravine_record_head(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .record, .head, &.{ .computer = recordOf(computer) });
}

pub export fn ravine_record_verify(h: RavineClient, computer: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .record, .verify, &.{ .computer = recordOf(computer) });
}

/// How often opinions are read again whose file was cut meanwhile, before what was read of it stands.
const opinions_tries = 3;

pub export fn ravine_record_opinions(h: RavineClient, computer: u64, limit: RavineOptU32, after_line: RavineOptU64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const query: api.OpinionsQuery = .{
        .computer = idOf(api.ComputerId, computer),
        .limit = if (limit.present) limit.value else null,
        .after_line = if (after_line.present) after_line.value else null,
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    for (0..opinions_tries) |_| switch (readOpinions(&call.client.reads, &query, &text) catch |err| return fromError(err)) {
        .ok => |of_one_file| if (of_one_file) break,
        .refused => |code| return refused(code),
    };
    const owned = text.toOwnedSlice(g.gpa) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return handOutOwned(o, owned);
}

/// Reads the opinions `first` asks for into `text`, page after page. The helper takes back the end of
/// their file when it could not write it whole, and may have written others there before the next page
/// is asked for: each page begins with the last line of the one before. False when that line is there
/// no more; `text` then holds what came before.
fn readOpinions(reads: *ReadClient, first: *const api.OpinionsQuery, text: *std.ArrayList(u8)) client_mod.Error!client_mod.Result(bool) {
    text.clearRetainingCapacity();
    var query = first.*;
    var lines: u32 = 0;
    // The number of the last line read, and whether the next page begins with it.
    var last: ?u64 = null;
    var again = false;
    for (0..client_mod.pages_max) |_| {
        const page = switch (client_mod.replyAs(.record_opinions, try reads.readActionReplyBorrowed(.record, .opinions, &query))) {
            .answer => |p| p,
            .refused => |code| return .{ .refused = code },
            .other => return error.ProtocolViolation,
        };
        var got = page.lines.slice();
        if (again) {
            const held = text.items[if (std.mem.findScalarLast(u8, text.items[0 .. text.items.len - 1], '\n')) |nl| nl + 1 else 0..];
            if (!std.mem.startsWith(u8, got, held)) return .{ .ok = false };
            got = got[held.len..];
        }
        try text.appendSlice(g.gpa, got);
        lines +|= @intCast(std.mem.countScalar(u8, got, '\n'));
        const next = page.next_seq orelse return .{ .ok = true };
        if (first.limit) |max| if (lines >= max) return .{ .ok = true };
        // A page with room for the line before alone: the next goes on past it.
        const stays = again and got.len == 0 and next == last.?;
        if (next <= (last orelse first.after_line orelse 0) and !stays) return error.ProtocolViolation;
        last = next;
        again = !stays and text.items.len > 0;
        query.after_line = if (again) next - 1 else next;
        if (first.limit) |max| query.limit = max - lines + @intFromBool(again);
    }
    return error.ProtocolViolation;
}

// receipts -------------------------------------------------------------------------------------

pub export fn ravine_receipts_list(h: RavineClient, computer: u64, since_ns: RavineOptI64, until_ns: RavineOptI64, out: ?*RavineBuf) RavineStatus {
    return readAllRows(h, out, .receipts_list, .{ .computer = idOf(api.ComputerId, computer), .since_ns = optI64(since_ns), .until_ns = optI64(until_ns), .after = null });
}

pub export fn ravine_receipts_get(h: RavineClient, receipt: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .receipts, .get, &.{ .by_id = idOf(api.ReceiptId, receipt) });
}

pub export fn ravine_receipts_get_between(h: RavineClient, computer: u64, from: u64, to: u64, out: ?*RavineBuf) RavineStatus {
    return readActionJson(h, out, .receipts, .get, &.{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } });
}

pub export fn ravine_receipts_export(h: RavineClient, receipt: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: RavineStr, out: ?*RavineBuf) RavineStatus {
    return exportReceipt(h, .{ .by_id = idOf(api.ReceiptId, receipt) }, format, include_record, include_diffs, dest_path, out);
}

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
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const payload: api.ReceiptExport = .{
        .target = target,
        .format = f,
        .include_record = include_record,
        .include_diffs = include_diffs,
        .dest_path = dest_text,
    };
    const got = call.client.readActionBorrowed(.receipts, .@"export", &payload) catch |err| return fromError(err);
    return switch (got) {
        .bytes => |owned| handOutOwned(o, owned),
        .reply => |r| switch (client_mod.replyAs(.receipts_export, r)) {
            .answer => |written| handOut(o, api.ExportResult, written),
            .refused => |code| refused(code),
            .other => fromError(error.ProtocolViolation),
        },
    };
}

// panels ---------------------------------------------------------------------------------------

pub export fn ravine_panels_list(h: RavineClient, where: i32, out_json: ?*RavineBuf) RavineStatus {
    const o = out_json orelse return invalidArg("out_json is NULL");
    o.* = empty_buf;
    const w: ?api.PanelWhere = if (where == 0) null else std.enums.fromInt(api.PanelWhere, where) orelse return refused(.invalid_input);
    return readActionBytes(h, o, "out_json is NULL", .panels, .list, &.{ .where = w });
}

pub export fn ravine_panels_show(h: RavineClient, computer: u64, extension: RavineStr, panel: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const o = out_json orelse return invalidArg("out_json is NULL");
    o.* = empty_buf;
    const ext = api.ExtensionId.init(strOf(extension) orelse return invalidArg("extension")) catch |err| switch (err) {
        error.TooLong => return refused(.unknown_panel),
    };
    const id = api.PanelId.init(strOf(panel) orelse return invalidArg("panel")) catch |err| switch (err) {
        error.TooLong => return refused(.unknown_panel),
    };
    return readActionBytes(h, o, "out_json is NULL", .panels, .show, &.{ .computer = idOf(api.ComputerId, computer), .extension = ext, .panel = id });
}

// ---------------------------------------------------------------------------------------------
// Extensions on the engine (`importing-an-extension`)
// ---------------------------------------------------------------------------------------------

pub export fn ravine_extensions_list(h: RavineClient, out: ?*RavineBuf) RavineStatus {
    return readActionBytes(h, out, "out is NULL", .extensions, .list, &{});
}

pub export fn ravine_extensions_inspect(h: RavineClient, id: RavineStr, computer: u64, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    const ext = textOf(api.ExtensionId, id) orelse return refused(.invalid_input);
    return readActionBytes(h, o, "out is NULL", .extensions, .inspect, &.{ .id = ext, .computer = recordOf(computer) });
}

/// What a manifest refused for its size says, as the engine says it of any refused manifest.
const too_large = "{\"error\":\"tooLarge\",\"field\":\"\"}";

/// Imports a manifest into the engine directly from raw bytes without materializing `ReadCall`.
pub export fn ravine_extensions_import(h: RavineClient, manifest_json: RavineStr, out: ?*RavineBuf) RavineStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    const bytes = strOf(manifest_json) orelse return invalidArg("manifest_json");
    if (bytes.len > api.ManifestBytes.capacity) return fail(@intCast(@backingInt(api.ErrorCode.manifest_refused)), too_large);
    var st: RavineStatus = undefined;
    const call = Call.begin(h, &st) orelse return st;
    defer call.end();
    const r = call.client.readExtensionImportBorrowed(bytes) catch |err| switch (err) {
        error.TooLong => return fail(@intCast(@backingInt(api.ErrorCode.manifest_refused)), too_large),
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |ce| return fromError(ce),
    };
    return switch (client_mod.replyAs(.extensions_import, r)) {
        .answer => |answer| switch (answer.*) {
            .imported => |*x| handOut(o, api.ExtensionImported, x),
            .refused => |*x| blk: {
                const said = .{
                    .@"error" = if (x.reason.len == 0) @tagName(x.code) else x.reason.slice(),
                    .field = x.field.slice(),
                };
                const reason = jsonWith(said, writeAnything) catch |err| switch (err) {
                    error.OutOfMemory => break :blk noMemory(),
                };
                // A library that is stopping hands out no message: the refusal goes without one.
                const message = adoptOwnedBuf(reason) catch |err| switch (err) {
                    error.OutOfMemory => empty_buf,
                };
                break :blk .{ .code = @intCast(@backingInt(x.code)), .message = message };
            },
        },
        .refused => |code| refused(code),
        .other => fromError(error.ProtocolViolation),
    };
}

fn extensionIdCall(h: RavineClient, computer: u64, id: RavineStr, shown_digest: ?RavineStr, out: ?*RavineAccepted, comptime action: std.meta.Tag(api.ExtensionsMutation)) RavineStatus {
    clearAccepted(out);
    const ext = textOf(api.ExtensionId, id) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .extensions = switch (action) {
        .install => .{ .install = .{
            .computer = idOf(api.ComputerId, computer),
            .id = ext,
            .shown_digest = hex32Of(shown_digest orelse return refused(.invalid_input)) orelse return refused(.invalid_input),
        } },
        .enable => .{ .enable = .{
            .computer = idOf(api.ComputerId, computer),
            .id = ext,
            .shown_digest = hex32Of(shown_digest orelse return refused(.invalid_input)) orelse return refused(.invalid_input),
        } },
        .disable => .{ .disable = .{ .computer = idOf(api.ComputerId, computer), .id = ext } },
        .remove => .{ .remove = .{ .id = ext } },
    } };
    return mutate(h, out, &c);
}

pub export fn ravine_extensions_install(h: RavineClient, computer: u64, id: RavineStr, shown_digest: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return extensionIdCall(h, computer, id, shown_digest, out, .install);
}

pub export fn ravine_extensions_enable(h: RavineClient, computer: u64, id: RavineStr, shown_digest: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return extensionIdCall(h, computer, id, shown_digest, out, .enable);
}

pub export fn ravine_extensions_disable(h: RavineClient, computer: u64, id: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return extensionIdCall(h, computer, id, null, out, .disable);
}

pub export fn ravine_extensions_remove(h: RavineClient, id: RavineStr, out: ?*RavineAccepted) RavineStatus {
    return extensionIdCall(h, 0, id, null, out, .remove);
}

// ---------------------------------------------------------------------------------------------
// Extensions: read with no engine, no handle and no `ravine_client_init`
// ---------------------------------------------------------------------------------------------

pub export fn ravine_extension_manifest_read(manifest_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const bytes = strOf(manifest_json) orelse return looseArg(gpa, "manifest_json");
    const reply = extensions.manifest.answer(gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return switch (reply) {
        .manifest => |text| blk: {
            o.* = adoptLooseBuf(gpa, text) catch |err| switch (err) {
                error.OutOfMemory => break :blk looseOom(gpa),
            };
            break :blk ok();
        },
        .refused => |text| blk: {
            const message = adoptLooseBuf(gpa, text) catch |err| switch (err) {
                error.OutOfMemory => break :blk looseOom(gpa),
            };
            break :blk .{ .code = @intCast(@backingInt(api.ErrorCode.invalid_input)), .message = message };
        },
    };
}

/// A message on the caller's own buffer, for a function that needs no library started.
fn looseMessage(gpa: std.mem.Allocator, code: api.ErrorCode, said: anytype) RavineStatus {
    const text = std.json.Stringify.valueAlloc(gpa, said, .{}) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    const message = adoptLooseBuf(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return .{ .code = @intCast(@backingInt(code)), .message = message };
}

pub export fn ravine_extension_files_check(manifest_path: RavineStr, manifest_json: RavineStr) RavineStatus {
    const gpa = looseAllocator();
    const path = strOf(manifest_path) orelse return looseArg(gpa, "manifest_path");
    const bytes = strOf(manifest_json) orelse return looseArg(gpa, "manifest_json");
    const refused_file = extensions.refusal.checkFiles(gpa, path, bytes) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    } orelse return ok();
    var buf: [extensions.refusal.text_max]u8 = undefined;
    return looseMessage(gpa, .invalid_input, .{
        .@"error" = refused_file.reason,
        .field = refused_file.field(),
        .file = refused_file.file(),
        .about = refused_file.text(&buf, std.fs.path.basename(path)),
    });
}

pub export fn ravine_record_disk_gap_is_loss(reason: RavineStr, out_loss: ?*bool) RavineStatus {
    const gpa = looseAllocator();
    const o = out_loss orelse return looseArg(gpa, "out_loss is NULL");
    o.* = true;
    o.* = api.StoredKind.diskGapIsLoss(strOf(reason) orelse return looseArg(gpa, "reason"));
    return ok();
}

pub export fn ravine_record_read(lines: RavineStr, after_seq: RavineOptU64, out_jsonl: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_jsonl orelse return looseArg(gpa, "out_jsonl is NULL");
    o.* = empty_buf;
    const text = strOf(lines) orelse return looseArg(gpa, "lines");
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    appcore.record_rows.write(gpa, &aw.writer, text, if (after_seq.present) after_seq.value else null) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.OutOfMemory, error.WriteFailed => return looseOom(gpa),
    };
    const owned = aw.toOwnedSlice() catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    o.* = adoptLooseBuf(gpa, owned) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return ok();
}

/// Answers `req_json`, a request that `Answer.of` reads, with what it answers.
fn looseAnswer(comptime Answer: type, req_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const request = strOf(req_json) orelse return looseArg(gpa, "req_json");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const answer = Answer.of(arena.allocator(), request) catch |err| return switch (err) {
        error.OutOfMemory => looseOom(gpa),
        error.Damaged => looseArg(gpa, "req_json"),
    };
    return looseJsonOut(gpa, o, answer);
}

pub export fn ravine_line_places(req_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return looseAnswer(appcore.line_places.Files, req_json, out_json);
}

pub export fn ravine_receipt_cut(req_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return looseAnswer(appcore.receipt_cut.Answer, req_json, out_json);
}

pub export fn ravine_extension_refusal_about(manifest_path: RavineStr, manifest_json: RavineStr, reason: RavineStr, field: RavineStr, out_text: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_text orelse return looseArg(gpa, "out_text is NULL");
    o.* = empty_buf;
    const path = strOf(manifest_path) orelse return looseArg(gpa, "manifest_path");
    const bytes = strOf(manifest_json) orelse return looseArg(gpa, "manifest_json");
    const why = strOf(reason) orelse return looseArg(gpa, "reason");
    const where = strOf(field) orelse return looseArg(gpa, "field");
    const said = extensions.refusal.manifestRefused(gpa, bytes, why, where) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    } orelse return ok();
    var buf: [extensions.refusal.text_max]u8 = undefined;
    const text = gpa.dupe(u8, said.text(&buf, std.fs.path.basename(path))) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    o.* = adoptLooseBuf(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return ok();
}

/// The name an answer gives a failure; null when there is no memory to answer with.
fn includeErrorName(err: ssh.include.Error, is_symlink: bool) ?[]const u8 {
    return switch (err) {
        error.OutOfMemory => null,
        error.NotRegular => if (is_symlink) "symlink" else "not_regular",
        error.BadPath => "bad_path",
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

/// Strips trailing `/` while preserving root `"/"`.
fn trimTrailingSlashes(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0 and path.len > 0) "/" else trimmed;
}

/// Prefix for joining `"{s}/..."` so `"/"` does not produce `"//..."`.
fn joinPrefix(path: []const u8) []const u8 {
    return if (std.mem.eql(u8, path, "/")) "" else path;
}

const ResolvedData = struct { path: []const u8, trimmed: []const u8, resolved: bool };

/// Resolves `raw_data` into `real_buf` in its own frame so `given_buf` does not sit on the
/// caller's stack. Falls back to the trimmed path when `realpath` fails (`resolved == false`).
noinline fn resolveDataPath(raw_data: []const u8, real_buf: *[sys.path_max]u8) error{NameTooLong}!ResolvedData {
    const trimmed = trimTrailingSlashes(raw_data);
    var given_buf: sys.PathBuf = undefined;
    const given = try sys.pathZ(&given_buf, "{s}", .{trimmed});
    if (sys.realpath(given, real_buf)) |p| {
        return .{ .path = p, .trimmed = trimmed, .resolved = true };
    } else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return .{ .path = trimmed, .trimmed = trimmed, .resolved = false },
    }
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

/// What `ravine_ssh_include_{state,install,uninstall}` answer, field by field.
const IncludeAnswer = struct {
    v: u16 = json.form_version,
    /// Null for a look, whose answer has no such field.
    changed: ?bool,
    state: ssh.include.State = .absent,
    is_symlink: bool = false,
    include_line: []const u8 = "",
    ravine_conf_path: []const u8,
    local: ssh.include.State = .absent,
    remote: ssh.include.State = .absent,
    @"error": ?[]const u8 = null,
    local_config_path: []const u8,
    remote_config_path: []const u8,

    pub fn jsonStringify(self: *const IncludeAnswer, jw: *json.Stringify) json.Error!void {
        try jw.beginObject();
        inline for (@typeInfo(IncludeAnswer).@"struct".field_names) |name| {
            const left_out = comptime std.mem.eql(u8, name, "changed");
            if (!left_out or self.changed != null) {
                try jw.objectField(name);
                try jw.write(@field(self, name));
            }
        }
        try jw.endObject();
    }

    /// Reads where the includes of `data` stand in the settings `cfg`, and of the path it was given
    /// under when that is another: whichever applies more is said.
    fn inspect(self: *IncludeAnswer, gpa: std.mem.Allocator, cfg: [:0]const u8, data: ResolvedData) ssh.include.Error!void {
        var st = try ssh.include.ravineState(gpa, cfg, data.path);
        defer st.deinit(gpa);
        self.state = st.state;
        self.local = st.local;
        self.remote = st.remote;
        self.is_symlink = st.is_symlink;
        if (std.mem.eql(u8, data.path, data.trimmed)) return;
        var given = ssh.include.ravineState(gpa, cfg, data.trimmed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The first answer stands.
            error.BadPath, error.NotRegular, error.NotYours, error.WritableByOthers, error.TooLarge, error.Busy, error.AliasCollision, error.ReadFailed, error.WriteFailed, error.NameTooLong => return,
        };
        defer given.deinit(gpa);
        self.state = ssh.include.betterState(self.state, given.state);
        self.local = ssh.include.betterState(self.local, given.local);
        self.remote = ssh.include.betterState(self.remote, given.remote);
    }
};

/// Shared implementation for `ravine_ssh_include_{state,install,uninstall}`.
fn sshIncludeOp(op: IncludeOp, data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const raw_data = strOf(data_dir) orelse return looseArg(gpa, "data_dir");
    if (raw_data.len == 0) return looseArg(gpa, "data_dir is empty");
    const raw_cfg = strOf(user_ssh_config) orelse return looseArg(gpa, "user_ssh_config");

    var real_buf: [sys.path_max]u8 = undefined;
    const data = resolveDataPath(raw_data, &real_buf) catch |err| switch (err) {
        error.NameTooLong => return looseArg(gpa, "data_dir is too long"),
    };
    var path_bufs: [3]sys.PathBuf = undefined;
    var paths: [3][:0]const u8 = undefined;
    for (&paths, &path_bufs, [_][]const u8{ ssh.include.ravine_conf_name, ssh.include.local_conf_name, ssh.include.remote_conf_name }) |*path, *buf, name| {
        path.* = sys.pathZ(buf, "{s}/ssh/{s}", .{ joinPrefix(data.path), name }) catch |err| switch (err) {
            error.NameTooLong => return looseArg(gpa, "data_dir is too long"),
        };
    }
    const looks = switch (op) {
        .state => true,
        .install, .uninstall => false,
    };
    var answer: IncludeAnswer = .{
        .changed = if (looks) null else false,
        .ravine_conf_path = paths[0],
        .local_config_path = paths[1],
        .remote_config_path = paths[2],
    };
    var line_buf: [ssh.include.line_max]u8 = undefined;
    if (ssh.include.lineOf(&line_buf, paths[0])) |line| {
        answer.include_line = line;
    } else |err| switch (err) {
        error.BadPath => answer.@"error" = "bad_path",
    }

    var cfg_buf: sys.PathBuf = undefined;
    const cfg_z = resolveUserSshConfig(&cfg_buf, raw_cfg) catch |err| switch (err) {
        error.NameTooLong => null: {
            answer.@"error" = "name_too_long";
            break :null null;
        },
    };
    if (cfg_z) |cfg| {
        answer.is_symlink = isSymlinkPath(cfg);
        const changed: ssh.include.Error!bool = switch (op) {
            .state => false,
            .install => ssh.include.installRavine(gpa, cfg, data.path),
            // Under the path it was given, and the one that leads to.
            .uninstall => ssh.include.uninstallRavine(gpa, cfg, data.trimmed),
        };
        if (changed) |did| {
            if (!looks) answer.changed = did;
        } else |err| {
            answer.@"error" = includeErrorName(err, answer.is_symlink) orelse return looseOom(gpa);
        }
        // Settings that are a link are never rewritten, and are still said to include it or not.
        if (answer.@"error" == null or (!looks and answer.is_symlink)) {
            answer.inspect(gpa, cfg, data) catch |err| {
                const name = includeErrorName(err, false) orelse return looseOom(gpa);
                if (answer.@"error" == null) answer.@"error" = name;
            };
        }
    } else if (!looks and answer.@"error" == null) {
        answer.@"error" = "bad_path";
    }
    return looseJsonOut(gpa, o, answer);
}

pub export fn ravine_ssh_include_state(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.state, data_dir, user_ssh_config, out_json);
}
pub export fn ravine_ssh_include_install(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.install, data_dir, user_ssh_config, out_json);
}
pub export fn ravine_ssh_include_uninstall(data_dir: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return sshIncludeOp(.uninstall, data_dir, user_ssh_config, out_json);
}

const CliLinkOp = enum { state, install, remove };

fn failCliLinkError(gpa: std.mem.Allocator, err: io.cli_link.Error) RavineStatus {
    return switch (err) {
        error.InvalidAppPath => looseArg(gpa, "invalid_app_path"),
        error.InvalidHomeDir => looseArg(gpa, "invalid_home_dir"),
        error.AccessDenied => looseFail(gpa, @backingInt(api.ErrorCode.not_allowed), "access_denied"),
        error.NameTooLong => looseArg(gpa, "name_too_long"),
        error.ReadFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "read_failed"),
        error.WriteFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "write_failed"),
        error.OutOfMemory => looseOom(gpa),
    };
}

fn cliLinkOp(op: CliLinkOp, app_ravine_path: RavineStr, path_env: RavineStr, home_dir: RavineStr, include_macos_standard_dirs: bool, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;

    const app_path = strOf(app_ravine_path) orelse return looseArg(gpa, "app_ravine_path");
    const opt_path_env: ?[]const u8 = if (path_env.ptr) |p|
        p[0..path_env.len]
    else if (path_env.len != 0)
        return looseArg(gpa, "path_env")
    else
        null;
    const raw_home = strOf(home_dir) orelse return looseArg(gpa, "home_dir");
    const resolved_home: []const u8 = if (raw_home.len > 0)
        raw_home
    else
        sys.getenv("HOME") orelse return looseArg(gpa, "invalid_home_dir");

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
    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .status = @tagName(st.status),
        .link_path = st.link_path,
        .target_path = st.target_path,
        .dir_on_path = st.dir_on_path,
    });
}

pub export fn ravine_cli_link_state(app_ravine_path: RavineStr, path_env: RavineStr, home_dir: RavineStr, include_macos_standard_dirs: bool, out_json: ?*RavineBuf) RavineStatus {
    return cliLinkOp(.state, app_ravine_path, path_env, home_dir, include_macos_standard_dirs, out_json);
}
pub export fn ravine_cli_link_install(app_ravine_path: RavineStr, path_env: RavineStr, home_dir: RavineStr, include_macos_standard_dirs: bool, out_json: ?*RavineBuf) RavineStatus {
    return cliLinkOp(.install, app_ravine_path, path_env, home_dir, include_macos_standard_dirs, out_json);
}
pub export fn ravine_cli_link_remove(app_ravine_path: RavineStr, path_env: RavineStr, home_dir: RavineStr, include_macos_standard_dirs: bool, out_json: ?*RavineBuf) RavineStatus {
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
    ravine_path: []const u8,
    user_cfg: ?[:0]const u8,
) error{OutOfMemory}!ConfWriteOutcome {
    const written = ssh.sync.writeRemoteConf(gpa, real_data, registry, null, ravine_path, user_cfg) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AliasCollision => .{ .err_tag = "alias_collision", .message = "A Host line of your SSH settings names one of these computers: the entries were not written. Rename the host there or the computer." },
        error.UserConfigUnsafe => .{ .err_tag = "user_config_unsafe", .message = "Your SSH settings could not be read as yours alone to write, so the entries were not written." },
        error.TooManyEntries => .{ .err_tag = "too_many_entries", .message = "The servers hold more computers than one file of entries takes: the entries were not written." },
        error.BadAlias, error.BadUser, error.BadPath, error.DuplicateAlias, error.BadComputer, error.TooLarge => .{ .err_tag = "bad_entries", .message = "What is kept of the servers' computers is not what SSH entries are written from: the entries were not written." },
        error.WriteFailed, error.NameTooLong => .{ .err_tag = "write_failed", .message = "ssh/remote.conf could not be written in the data directory." },
    };
    return .{ .entries = written.entries };
}

/// What `ravine_host_sync_ssh` answers.
const SyncAnswer = struct {
    v: u16 = json.form_version,
    ok: bool = false,
    computers: usize = 0,
    pinned: usize = 0,
    entries: usize = 0,
    @"error": ?[]const u8 = null,
    message: ?[]const u8 = null,
    cert_signed: bool = false,
};

/// What `ravine_host_drop_ssh` answers.
const DropAnswer = struct {
    v: u16 = json.form_version,
    ok: bool = false,
    entries: usize = 0,
    @"error": ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// The answer, of type `Answer`, of a call that failed as `name` and `message` say.
fn failedAnswer(comptime Answer: type, gpa: std.mem.Allocator, o: *RavineBuf, name: []const u8, message: []const u8) RavineStatus {
    return looseJsonOut(gpa, o, Answer{ .@"error" = name, .message = message });
}

fn pathExists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    };
    return true;
}

const HostSshArgs = struct {
    o: *RavineBuf,
    raw_data: []const u8,
    host: []const u8,
    ravine_p: []const u8,
    raw_cfg: []const u8,
};

/// The arguments, or what is wrong with the first bad one.
fn hostSshArgs(data_dir: RavineStr, host_name: RavineStr, ravine_path: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) union(enum) { args: HostSshArgs, bad: []const u8 } {
    const o = out_json orelse return .{ .bad = "out_json is NULL" };
    o.* = empty_buf;
    const raw_data = strOf(data_dir) orelse return .{ .bad = "data_dir" };
    if (raw_data.len == 0) return .{ .bad = "data_dir is empty" };
    const host = strOf(host_name) orelse return .{ .bad = "host_name" };
    if (!io.hosts.validName(host)) return .{ .bad = "host_name is invalid" };
    const ravine_p = strOf(ravine_path) orelse return .{ .bad = "ravine_path" };
    if (!ssh.names.validPath(ravine_p)) return .{ .bad = "ravine_path is invalid" };
    const raw_cfg = strOf(user_ssh_config) orelse return .{ .bad = "user_ssh_config" };
    return .{ .args = .{ .o = o, .raw_data = raw_data, .host = host, .ravine_p = ravine_p, .raw_cfg = raw_cfg } };
}

pub export fn ravine_host_sync_ssh(data_dir: RavineStr, host_name: RavineStr, ravine_path: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const a = switch (hostSshArgs(data_dir, host_name, ravine_path, user_ssh_config, out_json)) {
        .args => |args| args,
        .bad => |text| return looseArg(gpa, text),
    };

    var real_buf: [sys.path_max]u8 = undefined;
    const resolved = resolveDataPath(a.raw_data, &real_buf) catch |err| switch (err) {
        error.NameTooLong => return looseArg(gpa, "data_dir is too long"),
    };
    if (!resolved.resolved) return failedAnswer(SyncAnswer, gpa, a.o, "data_dir_unreadable", "The data directory could not be read.");
    const real_data = resolved.path;
    if (!ssh.names.validPath(real_data)) return failedAnswer(SyncAnswer, gpa, a.o, "bad_path", "The data directory path holds a character SSH settings cannot quote.");

    var cfg_buf: sys.PathBuf = undefined;
    const user_cfg = resolveUserSshConfig(&cfg_buf, a.raw_cfg) catch |err| switch (err) {
        error.NameTooLong => return failedAnswer(SyncAnswer, gpa, a.o, "bad_path", "The path of your SSH settings is too long."),
    };

    var registry = io.hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.Damaged, error.ReadFailed, error.NameTooLong => return failedAnswer(SyncAnswer, gpa, a.o, "hosts_unreadable", "hosts.json in the data directory could not be read."),
    };
    defer registry.deinit();
    const h = registry.find(a.host) orelse return failedAnswer(SyncAnswer, gpa, a.o, "unknown_host", "No server is registered under this name.");

    var key_buf: [ssh.clients.line_len + 1]u8 = undefined;
    const key_line = ssh.sync.ensureIdentityLine(gpa, real_data, &key_buf) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.Busy => return failedAnswer(SyncAnswer, gpa, a.o, "busy", "This Mac is preparing its base image, which makes its SSH key."),
        error.Damaged => return failedAnswer(SyncAnswer, gpa, a.o, "damaged_key", "base/id_ed25519 has no readable public half beside it."),
        error.EntropyFailed => return failedAnswer(SyncAnswer, gpa, a.o, "entropy_failed", "The system gave no randomness to make this Mac's SSH key."),
        error.WriteFailed, error.NameTooLong => return failedAnswer(SyncAnswer, gpa, a.o, "write_failed", "This Mac's SSH key could not be written in base/."),
    };

    const opts = clientOptions();
    const synced = ssh.sync.syncHost(gpa, .{ .ssh_path = opts.ssh_path, .connect_timeout_s = opts.ssh_connect_timeout_s }, real_data, h, key_line) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    var answer: SyncAnswer = .{};
    const failure: struct { ?[]const u8, ?[]const u8 } = switch (synced) {
        .done => |done| done: {
            gpa.free(done.authorize_text);
            answer.computers = done.kept.computers;
            answer.pinned = done.kept.pinned;
            answer.cert_signed = done.cert_signed;
            break :done .{ null, null };
        },
        .spawn_failed => .{ "spawn_failed", "The SSH session to the server could not be started." },
        .unreachable_host => .{ "unreachable", "The server did not answer over SSH or refused your key." },
        .authorize_failed => .{ "authorize_failed", "ravine on the server did not sign or authorize this Mac's key." },
        .entries_failed => .{ "entries_failed", "ravine on the server did not list its computers." },
        .unknown_form => .{ "unknown_form", "ravine on the server listed computers in a form this version does not read." },
        .damaged_listing => .{ "damaged_listing", "What the server printed is not a valid list of computers." },
        .write_failed => .{ "write_failed", "Could not keep what the server listed under ssh/remote/." },
        .unregistered => .{ "unknown_host", "The server was removed or replaced while it was synced: nothing of it was kept." },
    };
    // The entries of every server are written also when this one failed: what is kept of it stands.
    const conf = writeRemoteConfOutcome(gpa, real_data, &registry, a.ravine_p, user_cfg) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    answer.entries = conf.entries;
    answer.@"error", answer.message = if (conf.err_tag) |tag| .{ tag, conf.message } else failure;
    answer.ok = answer.@"error" == null;
    return looseJsonOut(gpa, a.o, answer);
}

pub export fn ravine_host_drop_ssh(data_dir: RavineStr, host_name: RavineStr, ravine_path: RavineStr, user_ssh_config: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const a = switch (hostSshArgs(data_dir, host_name, ravine_path, user_ssh_config, out_json)) {
        .args => |args| args,
        .bad => |text| return looseArg(gpa, text),
    };

    var real_buf: [sys.path_max]u8 = undefined;
    var scratch: sys.PathBuf = undefined;
    const trimmed = trimTrailingSlashes(a.raw_data);
    const given = sys.pathZ(&scratch, "{s}", .{trimmed}) catch |err| switch (err) {
        error.NameTooLong => return looseArg(gpa, "data_dir is too long"),
    };
    const real_data = sys.realpath(given, &real_buf) catch |err| switch (err) {
        error.NotFound => return looseJsonOut(gpa, a.o, DropAnswer{ .ok = true }),
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return failedAnswer(DropAnswer, gpa, a.o, "data_dir_unreadable", "The data directory could not be read."),
    };
    if (!ssh.names.validPath(real_data)) return failedAnswer(DropAnswer, gpa, a.o, "bad_path", "The data directory path holds a character SSH settings cannot quote.");

    // Held to the end: the name can be registered again, by `ravine` too, and what is kept under it
    // is then the new server's. None is registered while it is held, so the list read here is still
    // whole when the entries are written from it.
    const lock = io.hosts.Lock.acquire(real_data) catch |err| switch (err) {
        error.WriteFailed, error.NameTooLong => return failedAnswer(DropAnswer, gpa, a.o, "write_failed", "The lock of hosts.json in the data directory could not be taken."),
    };
    defer lock.release();
    var registry = io.hosts.Registry.load(gpa, real_data) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.Damaged, error.ReadFailed, error.NameTooLong => return failedAnswer(DropAnswer, gpa, a.o, "hosts_unreadable", "hosts.json in the data directory could not be read."),
    };
    defer registry.deinit();
    if (registry.find(a.host) != null) return looseJsonOut(gpa, a.o, DropAnswer{ .ok = true });

    const prefix = joinPrefix(real_data);
    const had_kept = if (sys.pathZ(&scratch, "{s}/ssh/remote/{s}", .{ prefix, a.host })) |p| pathExists(p) else |err| switch (err) {
        error.NameTooLong => false,
    };
    const had_conf = if (sys.pathZ(&scratch, "{s}/ssh/{s}", .{ prefix, ssh.fleet.conf_name })) |p| pathExists(p) else |err| switch (err) {
        error.NameTooLong => false,
    };

    ssh.fleet.forget(gpa, real_data, a.host) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.BadHost, error.WriteFailed, error.ReadFailed, error.NameTooLong => return failedAnswer(DropAnswer, gpa, a.o, "write_failed", "What was kept of the host in ssh/remote/ could not be removed."),
    };
    if (!had_kept and !had_conf) return looseJsonOut(gpa, a.o, DropAnswer{ .ok = true });

    const user_cfg = resolveUserSshConfig(&scratch, a.raw_cfg) catch |err| switch (err) {
        error.NameTooLong => return failedAnswer(DropAnswer, gpa, a.o, "bad_path", "The path of your SSH settings is too long."),
    };
    const conf = writeRemoteConfOutcome(gpa, real_data, &registry, a.ravine_p, user_cfg) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return looseJsonOut(gpa, a.o, DropAnswer{ .ok = conf.err_tag == null, .entries = conf.entries, .@"error" = conf.err_tag, .message = conf.message });
}

/// The data directory `text` names; null for none. What comes after a 0 is no part of a path opened.
fn dataDirOf(text: RavineStr) ?[]const u8 {
    const data = strOf(text) orelse return null;
    return if (data.len == 0 or std.mem.indexOfScalar(u8, data, 0) != null) null else data;
}

/// What `ravine_hosts_read` answers.
const HostsAnswer = struct {
    v: u16 = json.form_version,
    /// Whether `hosts` are all the hosts the file names.
    whole: bool = false,
    hosts: []const io.hosts.Host = &.{},
    @"error": ?[]const u8 = null,
};

/// What `ravine_hosts_change` answers.
const HostsChangeAnswer = struct { v: u16 = json.form_version, @"error": ?[]const u8 = null };

/// The answer, of type `Answer`, when the list could not be read.
fn hostsUnread(comptime Answer: type, gpa: std.mem.Allocator, o: *RavineBuf, err: io.hosts.LoadError) RavineStatus {
    return switch (err) {
        error.OutOfMemory => looseOom(gpa),
        error.Damaged => looseJsonOut(gpa, o, Answer{ .@"error" = "damaged" }),
        error.ReadFailed, error.NameTooLong => looseJsonOut(gpa, o, Answer{ .@"error" = "read_failed" }),
    };
}

pub export fn ravine_hosts_read(data_dir: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const data = dataDirOf(data_dir) orelse return looseArg(gpa, "data_dir");
    var registry = io.hosts.Registry.read(gpa, data) catch |err| return hostsUnread(HostsAnswer, gpa, o, err);
    defer registry.deinit();
    return looseJsonOut(gpa, o, HostsAnswer{ .whole = registry.whole, .hosts = registry.hosts.items });
}

/// The host `asked` names, unless another one has taken its name since: what was learned of the one
/// before is not that one's.
fn sameHost(registry: *const io.hosts.Registry, asked: *const io.hosts.Host) ?*io.hosts.Host {
    const held = registry.find(asked.name) orelse return null;
    return if (std.mem.eql(u8, held.ssh_target, asked.ssh_target)) held else null;
}

/// Carries out `change` on `registry`, which borrows its texts. Null once done, else the name the
/// answer gives what refuses it, and `registry` is then not to be saved.
fn changeHosts(gpa: std.mem.Allocator, data: []const u8, registry: *io.hosts.Registry, change: *const io.hosts.Change) error{ Damaged, OutOfMemory }!?[]const u8 {
    const asked = &change.host;
    switch (change.what) {
        .check, .add => {
            if (asked.fault()) |fault| return @tagName(fault);
            registry.add(asked.*) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Invalid => error.Damaged,
                error.Duplicate => "duplicate",
                error.Full => "full",
            };
            if (try ssh.shadowing.check(gpa, data, asked.name, asked.ssh_target)) |shadowing| return @tagName(shadowing);
        },
        .remove => if (!registry.remove(asked.name)) return "unknown",
        .seen => {
            if (sameHost(registry, asked) == null) return "unknown";
            try registry.seen(asked.name, asked.last_seen_ns.?, asked.os, asked.arch);
        },
        .update_path => {
            const held = sameHost(registry, asked) orelse return "unknown";
            if (asked.remote_ravine_path) |path| held.remote_ravine_path = path;
            if (asked.remote_data_dir) |dir| held.remote_data_dir = if (dir.len > 0) dir else null;
            if (held.fault()) |fault| return @tagName(fault);
        },
    }
    return null;
}

pub export fn ravine_hosts_change(data_dir: RavineStr, change_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const data = dataDirOf(data_dir) orelse return looseArg(gpa, "data_dir");
    const text = strOf(change_json) orelse return looseArg(gpa, "change_json");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const change = io.hosts.Change.parse(arena.allocator(), text) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.Damaged => return looseArg(gpa, "change_json"),
    };
    const writes = switch (change.what) {
        .check => false,
        .add, .remove, .seen, .update_path => true,
    };
    const lock: ?io.hosts.Lock = if (writes) io.hosts.Lock.acquire(data) catch |err| switch (err) {
        error.WriteFailed, error.NameTooLong => return looseJsonOut(gpa, o, HostsChangeAnswer{ .@"error" = "write_failed" }),
    } else null;
    defer if (lock) |held| held.release();
    var registry = io.hosts.Registry.read(gpa, data) catch |err| return hostsUnread(HostsChangeAnswer, gpa, o, err);
    defer registry.deinit();
    if (!registry.whole) return looseJsonOut(gpa, o, HostsChangeAnswer{ .@"error" = "not_whole" });

    const refusal = changeHosts(gpa, data, &registry, &change) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        error.Damaged => return looseArg(gpa, "change_json"),
    };
    if (refusal == null and writes) registry.save(gpa, data) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
        // The list is the new one, and the next save flushes the directory again.
        error.NotFlushed => {},
        error.WriteFailed, error.NameTooLong => return looseJsonOut(gpa, o, HostsChangeAnswer{ .@"error" = "write_failed" }),
    };
    return looseJsonOut(gpa, o, HostsChangeAnswer{ .@"error" = refusal });
}

pub export fn ravine_hosts_infer_name(ssh_target: RavineStr, out_name: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_name orelse return looseArg(gpa, "out_name is NULL");
    o.* = empty_buf;
    var buf: [io.hosts.name_max]u8 = undefined;
    o.* = looseBuf(gpa, appcore.hosts.inferName(&buf, strOf(ssh_target) orelse return looseArg(gpa, "ssh_target"))) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return ok();
}

/// What `ravine_recipes_list` answers.
const RecipesAnswer = struct {
    v: u16 = json.form_version,
    recipes: []const appcore.recipes.Recipe = &.{},
    earlier_ravine: []const []const u8 = &.{},
    @"error": ?[]const u8 = null,
};

pub export fn ravine_recipes_list(data_dir: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const data = dataDirOf(data_dir) orelse return looseArg(gpa, "data_dir");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = appcore.recipes.list(arena.allocator(), data) catch |err| return switch (err) {
        error.OutOfMemory => looseOom(gpa),
        error.IoFailed => looseJsonOut(gpa, o, RecipesAnswer{ .@"error" = "read_failed" }),
    };
    return looseJsonOut(gpa, o, RecipesAnswer{ .recipes = list.recipes, .earlier_ravine = list.earlier_ravine });
}

/// RAVINE_OK for no `refusal`, else RAVINE_INVALID_INPUT with its name as the message.
fn looseVerdict(gpa: std.mem.Allocator, refusal: ?appcore.validate.Refusal) RavineStatus {
    const why = refusal orelse return ok();
    return looseFail(gpa, @backingInt(api.ErrorCode.invalid_input), @tagName(why));
}

pub export fn ravine_text_check(kind: i32, text: RavineStr) RavineStatus {
    const gpa = looseAllocator();
    const as = std.enums.fromInt(appcore.validate.TextKind, kind) orelse return looseArg(gpa, "kind");
    return looseVerdict(gpa, appcore.validate.textRefusal(as, strOf(text) orelse return looseArg(gpa, "text")));
}

pub export fn ravine_attach_check(held: u32, attachments: u32, operations: u32) RavineStatus {
    return looseVerdict(looseAllocator(), appcore.validate.attachRefusal(held, attachments, operations));
}

pub export fn ravine_export_path(path: RavineStr, out_path: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_path orelse return looseArg(gpa, "out_path is NULL");
    o.* = empty_buf;
    var buf: sys.PathBuf = undefined;
    switch (appcore.validate.exportPath(&buf, strOf(path) orelse return looseArg(gpa, "path"))) {
        .refused => |why| return looseVerdict(gpa, why),
        .path => |at| o.* = looseBuf(gpa, at) catch |err| switch (err) {
            error.OutOfMemory => return looseOom(gpa),
        },
    }
    return ok();
}

pub export fn ravine_preview_check(req_json: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    return looseAnswer(appcore.validate.Preview, req_json, out_json);
}

const Presenter = appcore.presenter.Presenter;

/// The presenters open, by their handles, which are never issued twice. The lock is held for no call of one:
/// a close waits until those under way are over.
const Presenters = struct {
    mutex: sys.Mutex = .{},
    gpa: std.mem.Allocator = undefined,
    open: std.AutoHashMapUnmanaged(u64, *Open) = .empty,
    next: u64 = 1,
    unused: sys.Cond = .{},

    const Open = struct { p: *Presenter, uses: u32 = 0 };

    /// Puts `o` in the table, in memory of `gpa` when it is the first. Its handle.
    fn add(all: *Presenters, gpa: std.mem.Allocator, o: *Open) error{OutOfMemory}!RavinePresenter {
        all.mutex.lock();
        defer all.mutex.unlock();
        if (all.open.count() == 0) all.gpa = gpa;
        errdefer all.dropIfNone();
        try all.open.put(all.gpa, all.next, o);
        defer all.next += 1;
        return all.next;
    }

    /// The presenter `h` names, which `give` gives back.
    fn take(all: *Presenters, h: RavinePresenter) ?*Open {
        all.mutex.lock();
        defer all.mutex.unlock();
        const o = all.open.get(h) orelse return null;
        o.uses += 1;
        return o;
    }

    fn give(all: *Presenters, o: *Open) void {
        all.mutex.lock();
        defer all.mutex.unlock();
        o.uses -= 1;
        if (o.uses == 0) all.unused.broadcast();
    }

    /// Frees the table once it holds none, with the lock held: a test that checks every byte is freed sees it.
    fn dropIfNone(all: *Presenters) void {
        if (all.open.count() > 0) return;
        all.open.deinit(all.gpa);
        all.open = .empty;
    }
};

var presenters: Presenters = .{};

/// Runs `with` on the presenter `h` names, for a test that puts a record there.
pub fn withPresenter(h: RavinePresenter, ctx: anytype, comptime with: fn (@TypeOf(ctx), *Presenter) anyerror!void) !void {
    const o = presenters.take(h) orelse return error.InvalidHandle;
    defer presenters.give(o);
    return with(ctx, o.p);
}

fn presenterCode(err: appcore.presenter.Error) i32 {
    return switch (err) {
        error.OutOfMemory => @backingInt(Code.out_of_memory),
        error.UnknownComputer => @backingInt(api.ErrorCode.unknown_computer),
        error.UnknownReceipt => @backingInt(api.ErrorCode.unknown_receipt),
    };
}

/// Copies the first of `from` into the `cap` at `to`, and says in `len` how many there are.
fn copyOut(comptime T: type, from: []const T, to: ?[*]T, cap: usize, len: *usize) void {
    len.* = from.len;
    const n = @min(from.len, cap);
    if (to) |out| @memcpy(out[0..n], from[0..n]);
}

/// The connection to the engine `config` names, made by the worker that follows it.
fn connectionOf(_: ?*anyopaque, gpa: std.mem.Allocator, config: *const appcore.presenter_host.Config) error{OutOfMemory}!?appcore.presenter_engine.Engine {
    var opts = clientOptions();
    if (config.ssh) |s| {
        opts.reconnect_ms = remote_reconnect_ms;
        return try Live.create(gpa, .{ .ssh = .{ .target = s.target, .remote_data = s.remote_data, .remote_ravine = s.remote_ravine } }, opts);
    }
    return try Live.create(gpa, .{ .local = config.data_dir orelse return null }, opts);
}

/// What a presenter does of this Mac's own files, its settings and its servers, off the window's thread:
/// each as the function of the same name does, given its arguments by their names.
const local_ops = .{
    .{ "hosts_read", ravine_hosts_read, .{"data_dir"} },
    .{ "hosts_change", ravine_hosts_change, .{ "data_dir", "change" } },
    .{ "host_platform", ravine_host_platform, .{ "ssh_target", "ssh_path" } },
    .{ "host_sync_ssh", ravine_host_sync_ssh, .{ "data_dir", "host_name", "ravine_path", "user_ssh_config" } },
    .{ "host_drop_ssh", ravine_host_drop_ssh, .{ "data_dir", "host_name", "ravine_path", "user_ssh_config" } },
    .{ "ssh_include_state", ravine_ssh_include_state, .{ "data_dir", "user_ssh_config" } },
    .{ "ssh_include_install", ravine_ssh_include_install, .{ "data_dir", "user_ssh_config" } },
    .{ "ssh_include_uninstall", ravine_ssh_include_uninstall, .{ "data_dir", "user_ssh_config" } },
    .{ "cli_link_state", ravine_cli_link_state, .{ "app_ravine_path", "path_env", "home_dir", "include_macos_standard_dirs" } },
    .{ "cli_link_install", ravine_cli_link_install, .{ "app_ravine_path", "path_env", "home_dir", "include_macos_standard_dirs" } },
    .{ "cli_link_remove", ravine_cli_link_remove, .{ "app_ravine_path", "path_env", "home_dir", "include_macos_standard_dirs" } },
    .{ "server_check", ravine_server_check, .{ "ssh_target", "remote_data_dir", "local_version", "ssh_path" } },
    // A server is updated as it is installed: its data stays.
    .{ "server_install", ravine_server_install, .{ "ssh_target", "remote_data_dir", "version", "bundle_dir", "ssh_path" } },
    .{ "server_update", ravine_server_install, .{ "ssh_target", "remote_data_dir", "version", "bundle_dir", "ssh_path" } },
    .{ "server_uninstall", ravine_server_uninstall, .{ "ssh_target", "remote_data_dir", "ssh_path" } },
    .{ "recipes_list", ravine_recipes_list, .{"data_dir"} },
    .{ "base_image_status", ravine_base_image_status, .{ "data_dir", "since_ns" } },
};

const LocalAnswer = appcore.presenter.Local.Answer;
const LocalProgress = appcore.presenter.Local.Progress;

fn runLocal(gpa: std.mem.Allocator, op: []const u8, args: *const std.json.ObjectMap, progress: *const LocalProgress) error{OutOfMemory}!LocalAnswer {
    inline for (local_ops) |of| {
        if (std.mem.eql(u8, op, of[0])) return callLocal(gpa, of[1], of[2], args, progress);
    }
    return .{ .code = @backingInt(Code.invalid_argument), .text = &.{} };
}

fn callLocal(gpa: std.mem.Allocator, comptime function: anytype, comptime names: anytype, args: *const std.json.ObjectMap, progress: *const LocalProgress) error{OutOfMemory}!LocalAnswer {
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    // One it has no argument for is not passed over.
    var named_there: usize = 0;
    inline for (names) |name| named_there += @intFromBool(args.contains(name));
    if (named_there != args.count()) return .{ .code = @backingInt(Code.invalid_argument), .text = &.{} };
    var out = empty_buf;
    defer _ = ravine_buf_free(&out);
    var given: std.meta.ArgsTuple(@TypeOf(function)) = undefined;
    comptime var named = 0;
    inline for (&given) |*to| {
        const T = @TypeOf(to.*);
        if (T == ?*RavineBuf) {
            to.* = &out;
        } else if (T == ?RavineProgressCb) {
            to.* = localProgress;
        } else if (T == ?*anyopaque) {
            to.* = @constCast(progress);
        } else {
            to.* = try argOf(T, memory.allocator(), args.get(names[named])) orelse return .{ .code = @backingInt(Code.invalid_argument), .text = &.{} };
            named += 1;
        }
    }
    comptime std.debug.assert(named == names.len);
    var status = @call(.auto, function, given);
    defer _ = ravine_buf_free(&status.message);
    if (status.code == 0) return .{ .code = 0, .text = try gpa.dupe(u8, if (out.ptr) |text| text[0..out.len] else "") };
    // It may repeat what a server printed: no byte of it reaches the window as a command, or as no text.
    var said: std.Io.Writer.Allocating = .init(gpa);
    defer said.deinit();
    json.writeStringLiteral(&said.writer, if (status.message.ptr) |text| text[0..status.message.len] else "") catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .code = status.code, .text = try said.toOwnedSlice() };
}

/// The argument of type `T` that `value` is, which is empty when there is none; null for one of another type.
fn argOf(comptime T: type, arena: std.mem.Allocator, value: ?std.json.Value) error{OutOfMemory}!?T {
    const v = value orelse std.json.Value.null;
    if (T == RavineStr) return switch (v) {
        .null => .{ .ptr = null, .len = 0 },
        .string => |text| .{ .ptr = text.ptr, .len = text.len },
        .object => object: {
            const text = std.json.Stringify.valueAlloc(arena, v, .{}) catch return error.OutOfMemory;
            break :object .{ .ptr = text.ptr, .len = text.len };
        },
        .bool, .integer, .float, .number_string, .array => null,
    };
    if (T == bool) return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer, .float, .number_string, .string, .array, .object => null,
    };
    comptime std.debug.assert(T == RavineOptI64);
    return switch (v) {
        .null => .{ .present = false, .value = 0 },
        .integer => |n| .{ .present = true, .value = n },
        .bool, .float, .number_string, .string, .array, .object => null,
    };
}

fn localProgress(ctx: ?*anyopaque, phase: [*c]const u8, sent: u64, total: u64) callconv(.c) void {
    const progress: *const LocalProgress = @ptrCast(@alignCast(ctx.?));
    progress.say(if (phase == null) "" else std.mem.span(phase), sent, total);
}

pub export fn ravine_presenter_open(cfg_ptr: ?[*]const u8, cfg_len: usize, out: ?*RavinePresenter) i32 {
    const to = out orelse return @backingInt(Code.invalid_argument);
    to.* = 0;
    const config = strOf(.{ .ptr = cfg_ptr, .len = cfg_len }) orelse return @backingInt(Code.invalid_argument);
    const gpa = looseAllocator();
    const o = gpa.create(Presenters.Open) catch return @backingInt(Code.out_of_memory);
    const p = Presenter.open(gpa, config, .{ .connector = .{ .make = connectionOf }, .local = .{ .run = runLocal } }) catch |err| {
        gpa.destroy(o);
        return switch (err) {
            error.OutOfMemory, error.OpenFailed => @backingInt(Code.out_of_memory),
            error.Damaged => @backingInt(Code.invalid_argument),
        };
    };
    o.* = .{ .p = p };
    to.* = presenters.add(gpa, o) catch |err| switch (err) {
        error.OutOfMemory => {
            // Its workers end with the table free: the other presenters go on.
            _ = p.close(.detach, 0);
            gpa.destroy(o);
            return @backingInt(Code.out_of_memory);
        },
    };
    return 0;
}

pub export fn ravine_presenter_wake_fd(h: RavinePresenter) i32 {
    const o = presenters.take(h) orelse return -1;
    defer presenters.give(o);
    return o.p.wakeFd();
}

pub export fn ravine_presenter_close(h: RavinePresenter, quit_mode: i32, timeout_ms: u32) i32 {
    const quit = std.enums.fromInt(appcore.presenter.Quit, quit_mode) orelse return @backingInt(Code.invalid_argument);
    presenters.mutex.lock();
    const o = if (presenters.open.fetchRemove(h)) |of| of.value else {
        presenters.mutex.unlock();
        return @backingInt(Code.invalid_handle);
    };
    while (o.uses > 0) presenters.unused.wait(&presenters.mutex);
    presenters.dropIfNone();
    presenters.mutex.unlock();
    const gpa = o.p.gpa;
    defer gpa.destroy(o);
    return o.p.close(quit, timeout_ms);
}

pub export fn ravine_presenter_poll_versions(h: RavinePresenter, out: ?*RavineVersions) i32 {
    const to = out orelse return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    to.* = o.p.pollVersions();
    return 0;
}

pub export fn ravine_presenter_show(h: RavinePresenter, view_ptr: ?[*]const u8, view_len: usize) i32 {
    const view = strOf(.{ .ptr = view_ptr, .len = view_len }) orelse return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    o.p.show(view) catch |err| return switch (err) {
        error.Damaged => @backingInt(Code.invalid_argument),
        error.OutOfMemory => @backingInt(Code.out_of_memory),
    };
    return 0;
}

pub export fn ravine_presenter_act(h: RavinePresenter, action_ptr: ?[*]const u8, action_len: usize, secret_ptr: ?[*]u8, secret_len: usize, out_id: ?*u64) i32 {
    var none: [0]u8 = .{};
    const secret: []u8 = if (secret_ptr) |s| s[0..secret_len] else &none;
    // On every way out, those that never reach the presenter too.
    defer std.crypto.secureZero(u8, secret);
    const id = out_id orelse return @backingInt(Code.invalid_argument);
    id.* = 0;
    if (secret_ptr == null and secret_len != 0) return @backingInt(Code.invalid_argument);
    const action = strOf(.{ .ptr = action_ptr, .len = action_len }) orelse return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    return o.p.act(action, secret, id);
}

pub export fn ravine_presenter_read(h: RavinePresenter, query_ptr: ?[*]const u8, query_len: usize, out_ptr: ?[*]u8, out_cap: usize, out_len: ?*usize) i32 {
    const len = out_len orelse return @backingInt(Code.invalid_argument);
    len.* = 0;
    var none: [0]u8 = .{};
    const out: []u8 = if (out_ptr) |to| to[0..out_cap] else if (out_cap == 0) &none else return @backingInt(Code.invalid_argument);
    const query = strOf(.{ .ptr = query_ptr, .len = query_len }) orelse return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    return o.p.read(query, out, len);
}

pub export fn ravine_presenter_grain_project(h: RavinePresenter, req: ?*const RavineGrainReq, cols: ?[*]RavineGrainCol, cap: usize, out_len: ?*usize) i32 {
    const len = out_len orelse return @backingInt(Code.invalid_argument);
    len.* = 0;
    const asked = req orelse return @backingInt(Code.invalid_argument);
    const columns: []RavineGrainCol = if (cols) |c| c[0..cap] else if (cap == 0) &.{} else return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    o.p.project(asked, columns) catch |err| return presenterCode(err);
    len.* = cap;
    return 0;
}

pub export fn ravine_presenter_stratum_counts(h: RavinePresenter, host_idx: u32, computer: u64, now_ns: i64, out: ?*RavineStratumCounts, particles: ?[*]RavineApertureParticle, cap: usize, out_len: ?*usize) i32 {
    const counts = out orelse return @backingInt(Code.invalid_argument);
    const len = out_len orelse return @backingInt(Code.invalid_argument);
    len.* = 0;
    if (particles == null and cap > 0) return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    var shown: [appcore.stratum.slots_max]RavineApertureParticle = undefined;
    const n = o.p.live(host_idx, computer, now_ns, counts, &shown) catch |err| return presenterCode(err);
    copyOut(RavineApertureParticle, shown[0..n], particles, cap, len);
    return 0;
}

pub export fn ravine_presenter_receipt_aperture(h: RavinePresenter, host_idx: u32, computer: u64, from_checkpoint: u64, to_checkpoint: u64, out: ?*RavineStratumCounts, slots: ?[*]RavineReceiptSlot, cap: usize, out_len: ?*usize) i32 {
    const counts = out orelse return @backingInt(Code.invalid_argument);
    const len = out_len orelse return @backingInt(Code.invalid_argument);
    len.* = 0;
    if (slots == null and cap > 0) return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    var shown: [appcore.stratum.slots_max]RavineReceiptSlot = undefined;
    const n = o.p.receipt(host_idx, computer, from_checkpoint, to_checkpoint, counts, &shown) catch |err| return presenterCode(err);
    copyOut(RavineReceiptSlot, shown[0..n], slots, cap, len);
    return 0;
}

pub export fn ravine_presenter_feed_meta(h: RavinePresenter, host_idx: u32, computer: u64, out: ?*RavineFeedMeta) i32 {
    const to = out orelse return @backingInt(Code.invalid_argument);
    const o = presenters.take(h) orelse return @backingInt(Code.invalid_handle);
    defer presenters.give(o);
    to.* = o.p.meta(host_idx, computer) catch |err| return presenterCode(err);
    return 0;
}

pub export fn ravine_launcher_resolve(config_json: RavineStr, out_plan_json: ?*RavineBuf) RavineStatus {
    return looseAnswer(appcore.launch.Resolved, config_json, out_plan_json);
}

pub export fn ravine_launcher_spawn(plan_json: RavineStr, log_path: RavineStr, env_json: RavineStr, out_pid: ?*i32) RavineStatus {
    const gpa = looseAllocator();
    const o = out_pid orelse return looseArg(gpa, "out_pid is NULL");
    o.* = 0;
    const plan = strOf(plan_json) orelse return looseArg(gpa, "plan_json");
    const log = strOf(log_path) orelse return looseArg(gpa, "log_path");
    const env = strOf(env_json) orelse return looseArg(gpa, "env_json");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    o.* = appcore.launch.spawn(arena.allocator(), plan, if (log.len > 0) log else null, env) catch |err| return switch (err) {
        error.OutOfMemory => looseOom(gpa),
        error.Damaged => looseArg(gpa, "plan_json, log_path or env_json"),
        error.ExecFailed, error.SpawnFailed => looseFail(gpa, @backingInt(api.ErrorCode.engine_unreachable), "the engine could not be started"),
    };
    return ok();
}

pub export fn ravine_launcher_lock_free(data_dir: RavineStr, out_free: ?*bool) RavineStatus {
    const gpa = looseAllocator();
    const o = out_free orelse return looseArg(gpa, "out_free is NULL");
    o.* = false;
    const data = dataDirOf(data_dir) orelse return looseArg(gpa, "data_dir");
    o.* = appcore.launch.isLockFree(data);
    return ok();
}

/// What `ravine_base_image_status` answers.
const ImageAnswer = struct { v: u16 = json.form_version, status: ?io.image_status.Status };

pub export fn ravine_base_image_status(data_dir: RavineStr, since_ns: RavineOptI64, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const data = dataDirOf(data_dir) orelse return looseArg(gpa, "data_dir");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const status = io.image_status.Status.read(arena.allocator(), data, optI64(since_ns)) catch |err| switch (err) {
        error.OutOfMemory => return looseOom(gpa),
    };
    return looseJsonOut(gpa, o, ImageAnswer{ .status = status });
}

pub export fn ravine_host_platform(ssh_target: RavineStr, ssh_path: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;
    const target = strOf(ssh_target) orelse return looseArg(gpa, "ssh_target");
    if (!io.hosts.validSshTarget(target)) return looseArg(gpa, "ssh_target is not host or user@host");
    const raw_ssh = strOf(ssh_path) orelse return looseArg(gpa, "ssh_path");

    var ssh_buf: sys.PathBuf = undefined;
    const ssh_z: [:0]const u8 = if (raw_ssh.len > 0)
        sys.pathZ(&ssh_buf, "{s}", .{raw_ssh}) catch |err| switch (err) {
            error.NameTooLong => return looseArg(gpa, "ssh_path is too long"),
        }
    else
        clientOptions().ssh_path;

    const probed = ssh.sync.probePlatform(.{ .ssh_path = ssh_z, .connect_timeout_s = 10 }, target);
    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .ok = probed != null,
        .os = if (probed) |*u| u.os() else null,
        .arch = if (probed) |*u| u.arch() else null,
    });
}

pub const RavineProgressCb = *const fn (ctx: ?*anyopaque, phase: [*c]const u8, bytes_sent: u64, bytes_total: u64) callconv(.c) void;

const InstallProgressBridge = struct {
    cb: RavineProgressCb,
    ctx: ?*anyopaque,

    fn onProgress(raw_ctx: ?*anyopaque, phase: io.server_setup.InstallPhase, bytes_sent: u64, bytes_total: u64) void {
        const self: *const InstallProgressBridge = @ptrCast(@alignCast(raw_ctx orelse return));
        self.cb(self.ctx, @tagName(phase).ptr, bytes_sent, bytes_total);
    }
};

/// Wire string for server setup outcomes (`unreachable_host` -> `"unreachable"`, others `@tagName`).
fn serverOutcomeStr(o: anytype) []const u8 {
    const tag = @tagName(o);
    // The answer has no word for an install not known to have ended: its reason says so.
    if (std.mem.eql(u8, tag, "unfinished")) return "failed";
    return if (std.mem.eql(u8, tag, "unreachable_host")) "unreachable" else tag;
}

const ServerSetupError = io.server_setup.CheckError || io.server_setup.InstallError || io.server_setup.UninstallError;

fn failServerError(gpa: std.mem.Allocator, err: ServerSetupError) RavineStatus {
    return switch (err) {
        error.InvalidTarget => looseArg(gpa, "invalid_target"),
        error.InvalidDataDir => looseArg(gpa, "invalid_data_dir"),
        error.InvalidVersion => looseArg(gpa, "invalid_version"),
        error.InvalidBundle => looseArg(gpa, "invalid_bundle"),
        error.MissingBundleFile => looseArg(gpa, "missing_bundle_file"),
        error.InvalidHomeDir => looseArg(gpa, "invalid_home_dir"),
        error.NameTooLong => looseArg(gpa, "name_too_long"),
        error.BundleReadFailed => looseFail(gpa, @backingInt(api.ErrorCode.source_unreadable), "bundle_read_failed"),
        error.WriteFailed => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "write_failed"),
        error.DataUnknown => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "data_unknown"),
        error.InstallRunning => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "install_running"),
        error.EngineRunning => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "engine_running"),
        error.EngineUnknown => looseFail(gpa, @backingInt(api.ErrorCode.write_failed), "engine_unknown"),
        error.OutOfMemory => looseOom(gpa),
    };
}

pub export fn ravine_server_check(ssh_target: RavineStr, remote_data_dir: RavineStr, local_version: RavineStr, ssh_path: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseArg(gpa, "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseArg(gpa, "remote_data_dir");
    const raw_ver = strOf(local_version) orelse return looseArg(gpa, "local_version");
    const raw_ssh = strOf(ssh_path) orelse return looseArg(gpa, "ssh_path");

    var res = io.server_setup.checkServer(gpa, .{
        .ssh_target = target,
        .remote_data_dir = if (raw_data.len > 0) raw_data else null,
        .local_version = if (raw_ver.len > 0) raw_ver else build_info.version,
        .local_protocol = api.version,
        .min_protocol = minProtocolVersion(),
        .ssh_path = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path,
    }) catch |err| return failServerError(gpa, err);
    defer res.deinit(gpa);

    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .outcome = serverOutcomeStr(res.outcome),
        .platform = @tagName(res.platform),
        .os = res.os_name,
        .arch = res.arch,
        .distro = res.distro,
        .home_dir = res.home_dir,
        .data_dir = res.data_dir,
        .kvm_ok = res.kvm_ok,
        .kvm_detail = res.kvm_detail,
        .cow_ok = res.cow_ok,
        .cow_detail = res.cow_detail,
        .linger_ok = res.linger_ok,
        .linger_detail = res.linger_detail,
        .installed_version = res.installed_version,
        .installed_protocol = res.installed_protocol,
        .installed_ravine_path = res.installed_ravine_path,
        .service_active = res.service_active,
        .lib_dir_exists = res.lib_dir_exists,
        .root_command = res.root_command,
        .tells_running_engine = res.tells_running_engine,
        .engine_unknown = res.engine_unknown,
        .serves_data_dir = res.serves_data_dir,
        .kept_data_dir = res.kept_data_dir,
        .left_data_dir = res.left_data_dir,
        .relation = if (res.relation) |relation| @tagName(relation) else null,
        .cut_install = res.cut_install,
        .install_paths = .{
            .lib_dir = res.install_paths.lib_dir,
            .bin_link = res.install_paths.bin_link,
            .service_unit = res.install_paths.service_unit,
        },
    });
}

pub export fn ravine_server_install(ssh_target: RavineStr, remote_data_dir: RavineStr, version: RavineStr, bundle_dir: RavineStr, ssh_path: RavineStr, progress_cb: ?RavineProgressCb, progress_ctx: ?*anyopaque, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseArg(gpa, "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseArg(gpa, "remote_data_dir");
    const raw_ver = strOf(version) orelse return looseArg(gpa, "version");
    const bundle = strOf(bundle_dir) orelse return looseArg(gpa, "bundle_dir");
    const raw_ssh = strOf(ssh_path) orelse return looseArg(gpa, "ssh_path");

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
        .version = if (raw_ver.len > 0) raw_ver else build_info.version,
        .local_protocol = api.version,
        .min_protocol = minProtocolVersion(),
        .bundle_dir = bundle,
        .ssh_path = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path,
        .progress_fn = progress_fn,
        .progress_ctx = progress_arg,
    }) catch |err| return failServerError(gpa, err);
    defer res.deinit(gpa);

    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .outcome = serverOutcomeStr(res.outcome),
        .remote_ravine_path = res.remote_ravine_path,
        .remote_data_dir = res.remote_data_dir,
        .kept_data_dir = res.kept_data_dir,
        .failed_file = res.failed_file,
        .journal_command = res.journal_command,
        .detail = res.detail,
        .reason = if (res.reason) |reason| @tagName(reason) else null,
        .found_version = res.found_version,
    });
}

pub export fn ravine_server_uninstall(ssh_target: RavineStr, remote_data_dir: RavineStr, ssh_path: RavineStr, out_json: ?*RavineBuf) RavineStatus {
    const gpa = looseAllocator();
    const o = out_json orelse return looseArg(gpa, "out_json is NULL");
    o.* = empty_buf;

    const target = strOf(ssh_target) orelse return looseArg(gpa, "ssh_target");
    const raw_data = strOf(remote_data_dir) orelse return looseArg(gpa, "remote_data_dir");
    const raw_ssh = strOf(ssh_path) orelse return looseArg(gpa, "ssh_path");

    var res = io.server_setup.uninstallServer(gpa, .{
        .ssh_target = target,
        .remote_data_dir = if (raw_data.len > 0) raw_data else null,
        .ssh_path = if (raw_ssh.len > 0) raw_ssh else clientOptions().ssh_path,
    }) catch |err| return failServerError(gpa, err);
    defer res.deinit(gpa);

    return looseJsonOut(gpa, o, .{
        .v = json.form_version,
        .outcome = serverOutcomeStr(res.outcome),
        .kept_data_dir = res.kept_data_dir,
        .removed_service = res.removed_service,
        .removed_bin = res.removed_bin,
        .removed_lib = res.removed_lib,
        .detail = res.detail,
        .reason = if (res.reason) |reason| @tagName(reason) else null,
    });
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
        "{\"v\":10,\"op\":null,\"computer\":null,\"secret\":3,\"checkpoint\":null,\"link\":null,\"port\":null,\"host_port\":null,\"name\":\"github\",\"allowed_hosts\":[\"api.github.com\"],\"placeholder\":null}",
        buf.ptr.?[0..buf.len],
    );
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&buf).code);
    try endForTest();
}

/// The memory of the tests, and the fewest calls that held `entry` when any of it was taken.
const HeldAtAlloc = struct {
    entry: *const Entry,
    allocs: u32 = 0,
    fewest: u32 = std.math.maxInt(u32),

    fn allocator(self: *HeldAtAlloc) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *HeldAtAlloc = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        self.fewest = @min(self.fewest, self.entry.refs);
        return testing.allocator.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        return testing.allocator.rawResize(memory, alignment, len, ra);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(memory, alignment, len, ra);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(memory, alignment, ra);
    }
};

test "a call that waited behind a close makes its answer while it still holds its handle" {
    // Closed under a call that has not returned, which is the entry's first holder.
    var e: Entry = .{ .refs = 1, .closed = true, .where = .{ .local = &.{} }, .client = undefined };
    var memory: HeldAtAlloc = .{ .entry = &e };
    useAllocator(memory.allocator());
    try testing.expectEqual(@as(i32, 0), ravine_client_init().code);
    // Still in the table, as for a call that took the handle just before the close.
    const h: RavineClient = 1;
    try g.handles.put(g.gpa, h, &e);

    memory.allocs = 0;
    memory.fewest = std.math.maxInt(u32);
    var out: RavineBuf = undefined;
    var st = ravine_engine_status(h, &out);
    try testing.expectEqual(@as(i32, @backingInt(Code.handle_closed)), st.code);
    try testing.expectEqualStrings("handle_closed", st.message.ptr.?[0..st.message.len]);
    try testing.expect(memory.allocs > 0);
    try testing.expectEqual(@as(u32, 2), memory.fewest);
    try testing.expectEqual(@as(u32, 1), e.refs);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&st.message).code);

    // One that hands out no status makes no message for it.
    memory.allocs = 0;
    try testing.expectEqual(@as(u16, 0), ravine_client_protocol_version(h));
    try testing.expectEqual(@as(u32, 0), memory.allocs);

    try testing.expect(g.handles.remove(h));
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

test "uninitialized read returns NOT_INITIALIZED, inspect checks out before id, and trimTrailingSlashes keeps root" {
    // Bug #1: read calls before ravine_client_init must never dereference undefined g.gpa.
    var out: RavineBuf = empty_buf;
    try testing.expectEqual(@as(i32, @backingInt(Code.not_initialized)), ravine_computers_get(1, 1, &out).code);
    try testing.expectEqual(@as(i32, @backingInt(Code.not_initialized)), ravine_network_list_hosts(1, 1, &out).code);

    // Bug #8: ravine_extensions_inspect checks out == null before textOf(id).
    try beginForTest();
    var st = ravine_extensions_inspect(1, .{ .ptr = null, .len = 1 }, 0, null);
    try testing.expectEqual(@as(i32, @backingInt(Code.invalid_argument)), st.code);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&st.message).code);

    // Perf 1.3: adoptOwnedBuf handles empty and non-empty slices cleanly.
    var b0 = try adoptOwnedBuf(try g.gpa.alloc(u8, 0));
    var b1 = try adoptOwnedBuf(try g.gpa.dupe(u8, "hello"));
    try testing.expect(b0.ptr != null and b0.len == 0);
    try testing.expectEqualStrings("hello", b1.ptr.?[0..b1.len]);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&b0).code);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&b1).code);
    try testing.expectEqual(@as(usize, 0), liveBuffers());
    try endForTest();

    // Bug #8: trimTrailingSlashes preserves root "/".
    try testing.expectEqualStrings("/", trimTrailingSlashes("/"));
    try testing.expectEqualStrings("/", trimTrailingSlashes("///"));
    try testing.expectEqualStrings("/a/b", trimTrailingSlashes("/a/b///"));
    try testing.expectEqualStrings("", joinPrefix("/"));
    try testing.expectEqualStrings("/a/b", joinPrefix("/a/b"));
}

test "L1: ravine_buf_free zeroizes buffer bytes before freeing and preview key serialization makes a single allocation" {
    const Spy = struct {
        canary: []const u8,
        allocs: usize = 0,
        resizes: usize = 0,
        remaps: usize = 0,
        frees: usize = 0,
        unwiped_frees: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.resizes += 1;
            return testing.allocator.rawResize(memory, alignment, len, ra);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.remaps += 1;
            return testing.allocator.rawRemap(memory, alignment, len, ra);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.frees += 1;
            if (std.mem.indexOf(u8, memory, self.canary) != null) self.unwiped_frees += 1;
            testing.allocator.rawFree(memory, alignment, ra);
        }
    };

    const canary = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
    var spy: Spy = .{ .canary = canary };
    useAllocator(spy.allocator());
    try testing.expectEqual(@as(i32, 0), ravine_client_init().code);
    defer {
        _ = ravine_client_deinit();
        useAllocator(null);
    }

    var buf = try newBuf(canary);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&buf).code);
    try testing.expectEqual(@as(usize, 0), spy.unwiped_frees);

    var lbuf = try looseBuf(spy.allocator(), canary);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&lbuf).code);
    try testing.expectEqual(@as(usize, 0), spy.unwiped_frees);

    // Formatting a PreviewKey via handOutSensitive uses a fixed wiped stack buffer and makes
    // exactly one heap allocation (no Allocating reallocations/remaps).
    const pk: api.PreviewKey = .{ .key = try api.PreviewKeyText.init(canary) };
    // Prime g.buffers table capacity so only the output buffer itself allocates.
    var prime = try newBuf("x");
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&prime).code);
    spy.allocs = 0;
    spy.resizes = 0;
    spy.remaps = 0;
    spy.frees = 0;
    var out: RavineBuf = empty_buf;
    defer if (out.ptr != null) {
        _ = ravine_buf_free(&out);
    };
    try testing.expectEqual(@as(i32, 0), handOutSensitive(&out, api.PreviewKey, &pk).code);
    try testing.expectEqual(@as(usize, 1), spy.allocs);
    try testing.expectEqual(@as(usize, 0), spy.resizes);
    try testing.expectEqual(@as(usize, 0), spy.remaps);
    try testing.expectEqual(@as(usize, 0), spy.frees);
    try testing.expect(std.mem.indexOf(u8, out.ptr.?[0..out.len], canary) != null);
    try testing.expectEqual(@as(i32, 0), ravine_buf_free(&out).code);
    try testing.expectEqual(@as(usize, 0), spy.unwiped_frees);
}

test "wipeAndFree and adoptOwnedBuf handle zero-length slices safely during shutdown" {
    const empty = try testing.allocator.alloc(u8, 0);
    wipeAndFree(testing.allocator, empty);

    useAllocator(testing.allocator);
    try testing.expectEqual(@as(i32, 0), ravine_client_init().code);
    defer {
        _ = ravine_client_deinit();
        useAllocator(null);
    }

    g.mutex.lock();
    g.shutting_down = true;
    g.mutex.unlock();
    defer {
        g.mutex.lock();
        g.shutting_down = false;
        g.mutex.unlock();
    }

    const owned_empty = try g.gpa.alloc(u8, 0);
    try testing.expectError(error.OutOfMemory, adoptOwnedBuf(owned_empty));
}
