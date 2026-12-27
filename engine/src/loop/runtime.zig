//! The engine without its sockets (`core-and-its-loop-simulated`): the data directory, the
//! store, the secret vault and the record, and the one order every input goes through. The
//! server runs it behind its socket and its driver; the loop's simulator runs the same code on a
//! simulated machine. An input that changed the state is applied, its slot written and flushed,
//! the vault follows its secrets, its record lines are written and flushed, and only then is its
//! caller answered, its events and effects handed out, and a save made when one is due.
//!
//! What leaves the engine goes through a sink, a value whose type has three methods, called in
//! this order for each input:
//!
//! - `applied(state)`: the core changed the state, and nothing of it is durable yet. The server
//!   does nothing; the simulator takes note of the state each input makes;
//! - `answer(answer)`: the caller's answer, once its input is durable, or its refusal before the
//!   core saw it;
//! - `publish(outputs)`: the input's events and effects, once its caller is answered.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const datadir = @import("datadir.zig");
const store_mod = @import("store.zig");
const secret_vault = @import("secret_vault.zig");
const recording_mod = @import("recording.zig");
const inputs = @import("inputs.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const keychain = io.keychain;

/// Caller-owned reusable buffers for `Runtime.open`, avoiding repeated multi-MB `mmap`/`munmap`
/// cycles across thousands of simulated restarts. `Store.openWithBuffers` and `Runtime.open`
/// poison reused `state`, `outputs`, `body_buf` and `request` with `0xAA` on open so un-decoded
/// or uninitialized fields still fail recovery checks as on fresh safe-mode allocations.
pub const Buffers = struct {
    store: store_mod.Store.Buffers,
    vault_base: []secret_vault.Entry,
    outputs: *core.Outputs,
    body_buf: *[api.body_size_max]u8,
    request: *api.Request,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Buffers {
        const st = try gpa.create(core.State);
        errdefer gpa.destroy(st);
        const sb = try gpa.alloc(u8, core.codec.state_size_max);
        errdefer gpa.free(sb);
        const vb = try secret_vault.Vault.allocBase(gpa);
        errdefer gpa.free(vb);
        const outputs = try gpa.create(core.Outputs);
        errdefer gpa.destroy(outputs);
        const body_buf = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(body_buf);
        const request = try gpa.create(api.Request);
        return .{
            .store = .{ .state = st, .state_buf = sb },
            .vault_base = vb,
            .outputs = outputs,
            .body_buf = body_buf,
            .request = request,
        };
    }

    pub fn deinit(self: Buffers, gpa: std.mem.Allocator) void {
        gpa.destroy(self.request);
        gpa.destroy(self.body_buf);
        gpa.destroy(self.outputs);
        gpa.free(self.vault_base);
        gpa.free(self.store.state_buf);
        gpa.destroy(self.store.state);
    }
};

pub const Options = struct {
    data: []const u8,
    save_every: u32 = 512,
    /// The size past which a scope of the record begins a new segment.
    segment_size_max: u64 = recorder.segment_size_max_default,
    /// For tests: stop as a crash would, right after this many inputs were flushed, before the
    /// last one's answer leaves and before its record lines are written.
    crash_after_flushes: ?u64 = null,
    /// A fault planted for the loop's simulator, to show its check of stops catches it: see
    /// `Recording.Options`. Never set in the engine.
    unlabelled_catch_up: bool = false,
    /// A fault planted for the loop's simulator: a Keychain value is taken on its item's own
    /// digest alone, without the core's, so its check of a value swapped under a secret's name is
    /// shown to catch what the core's digest keeps out.
    item_digest_only: bool = false,
    /// Where the values of secrets are kept across restarts: the Mac's Keychain for
    /// `ravine-engine`, or, when null, a Keychain in the runtime's memory that lives as long as it
    /// does, for tests.
    keychain: ?*const keychain.Keychain = null,
    /// Optional caller-owned buffers (`Buffers`) reused across simulated restarts.
    buffers: ?Buffers = null,
};

/// `KeychainLocked` and `KeychainUnavailable`: the Keychain did not hand back the values of
/// secrets, so the engine cannot tell what to take out of text from a computer, and does not
/// start (`VaultGate`). A locked Keychain may be tried again.
pub const OpenError = store_mod.OpenError || recorder.OpenError || error{ OutOfMemory, RecordAheadOfEngine, RecordLinesLost, KeychainLocked, KeychainUnavailable };
/// `DataDirectoryGone` and `ReadFailed`: the data directory was moved or removed, or its path could
/// not be read (`DataDir.checkInPlace`).
pub const InputError = error{ WriteFailed, CountersExhausted, OutOfMemory, Crashed, DataDirectoryGone, ReadFailed };

/// Why a call is not answered: the input it became failed on its way to disk, which stops the
/// engine, or it could not be checked, for want of memory (`CallNotTaken`) or of a record that
/// reads (`RecordUnreadable`). Nothing of it was then taken, and the engine goes on: whoever hands
/// calls in answers the caller.
pub const CallError = InputError || error{ CallNotTaken, RecordUnreadable };

/// The secret a reply says was added.
fn addedBy(reply: api.Reply) ?api.SecretId {
    return switch (reply) {
        .accepted => |acc| switch (acc) {
            .secret => |added| added.secret,
            .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => null,
        },
        .refused => null,
    };
}

/// Whether the state holds the secret `id`.
fn rowOf(state: *const core.State, id: api.SecretId) bool {
    return digestOf(state, id) != null;
}

/// The digest the core keeps of secret `id`'s value, when the state holds the secret.
fn digestOf(state: *const core.State, id: api.SecretId) ?*const [32]u8 {
    for (state.secret_digests.constSlice()) |*row| if (row.id == id) return &row.value_digest;
    return null;
}

/// What a caller is told.
pub const Answer = union(enum) {
    /// Refused before the core saw the call: the core did not take its number.
    refused: api.ErrorCode,
    registered: api.SessionId,
    reply: api.Reply,
};

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    ops: *const sys.Sys,
    dir: datadir.DataDir,
    store: store_mod.Store,
    vault: secret_vault.Vault,
    /// Where the vault's values are kept across restarts.
    keychain: *const keychain.Keychain,
    /// The Keychain of a runtime given none.
    own_keychain: keychain.Memory,
    own_keychain_iface: keychain.Keychain,
    recording: recording_mod.Recording,
    /// The key of `api.secretValueDigest`, kept in `engine/seal.key` so that a `secrets.add`
    /// sent again after a restart is the same call.
    seal_key: [32]u8,
    /// `Options.item_digest_only`: a fault planted for the loop's simulator.
    item_digest_only: bool,
    outputs: *core.Outputs,
    body_buf: *[api.body_size_max]u8,
    request: *api.Request,
    /// True when the runtime allocated `outputs`, `body_buf`, and `request` itself.
    owns_buffers: bool = true,
    /// Awake time is counted from the state's last clock, across restarts and reboots.
    awake_base: u64,
    awake_at_start: u64,
    /// The machine's awake time at which the core asked for the clock, when it asked since this
    /// was last taken: a pending link due to expire.
    clock_due: ?u64 = null,
    crash_after_flushes: ?u64,
    /// An input's record lines could not be written for want of memory, after the input was
    /// durable: the record catches up from the ring, from the last event each scope holds,
    /// before the next input is taken. The ring holds two inputs' events, so nothing is lost.
    record_behind: bool = false,
    /// The start could not set aside the value of a secret this state has not numbered yet
    /// (`loadVault`): a secret added now first does it for the item whose place it takes.
    later_unkept: bool = false,
    /// What helpers said that the engine has, by the names they gave it.
    had: Had = .{},
    stats: Stats = .{},

    /// The last names given to `fromHelper` that the engine is done with. A helper that did not hear
    /// so, its connection lost, says the same again: a link answered since is not shown again.
    const Had = struct {
        names: [room]input.Said = undefined,
        len: usize = 0,
        next: usize = 0,

        /// More than the helpers that lost their connections at once are likely to say again.
        const room = 256;

        fn holds(h: *const Had, said: input.Said) bool {
            for (h.names[0..h.len]) |x| if (std.meta.eql(x, said)) return true;
            return false;
        }

        fn add(h: *Had, said: input.Said) void {
            h.names[h.next] = said;
            h.next = (h.next + 1) % room;
            h.len = @max(h.len, if (h.next == 0) room else h.next);
        }
    };

    pub const Stats = struct {
        inputs_flushed: u64 = 0,
        /// Calls refused before the core saw them.
        calls_refused: u64 = 0,
        /// Driver's words dropped, and wiped, because they held a secret's value.
        dropped: u64 = 0,
        saves: u64 = 0,
        /// Inputs whose record lines were written late, by a catch-up, for want of memory.
        record_caught_up: u64 = 0,
        /// URLs a program asked to open, dropped because a secret of the state had no value in
        /// the vault to take out of them (`VaultGate`).
        gated: u64 = 0,
        /// Secrets of the state the Keychain gave no value of their own at start.
        missing_at_start: u64 = 0,
        /// Values the Keychain gave at start to search for only: tombstones and orphans.
        searched_at_start: u64 = 0,
    };

    /// Opens the data directory, loads and replays the state, and catches the record up. The
    /// runtime is opened in place: the store and the record hold pointers into it.
    pub fn open(rt: *Runtime, gpa: std.mem.Allocator, ops: *const sys.Sys, opts: Options) OpenError!void {
        rt.gpa = gpa;
        rt.ops = ops;
        rt.clock_due = null;
        rt.crash_after_flushes = opts.crash_after_flushes;
        rt.record_behind = false;
        rt.later_unkept = false;
        rt.had = .{};
        rt.stats = .{};
        rt.dir = try datadir.openWithSys(ops, opts.data);
        errdefer rt.dir.release();
        // With the lock held, before anything there is read or written again.
        try datadir.removeNewFiles(&rt.dir, gpa);
        rt.seal_key = try datadir.loadSealKey(&rt.dir);
        rt.item_digest_only = opts.item_digest_only;
        errdefer std.crypto.secureZero(u8, &rt.seal_key);
        rt.store = try store_mod.Store.openWithBuffers(gpa, &rt.dir, opts.save_every, if (opts.buffers) |b| b.store else null);
        errdefer rt.store.deinit();
        rt.vault = try secret_vault.Vault.initWithBase(gpa, if (opts.buffers) |b| b.vault_base else null);
        errdefer rt.vault.deinit();
        // The Keychain stands for one outside the engine: its memory is not the engine's.
        rt.own_keychain = .init(std.heap.c_allocator);
        errdefer rt.own_keychain.deinit();
        rt.own_keychain_iface = rt.own_keychain.keychain();
        rt.keychain = opts.keychain orelse &rt.own_keychain_iface;
        // Every value comes back before any text is written or handed out: the record's
        // catch-up below writes text from the state's events through the vault.
        try rt.loadVault();
        rt.recording = try recording_mod.Recording.openWithOptions(gpa, &rt.dir, &rt.vault, @backingInt(rt.store.state.history), .{ .segment_size_max = opts.segment_size_max, .unlabelled_catch_up = opts.unlabelled_catch_up, .name_key = datadir.nameKey(&rt.seal_key) });
        errdefer rt.recording.close();
        rt.refreshGate();
        try rt.recording.catchUp(rt.store.state, rt.store.last_wall_ns);
        switch (rt.keychain.store()) {
            // Anywhere but where a signed build on a Mac keeps them: said in the record.
            .login, .linux_file => |where| rt.recording.recordKeychainStore(try ops.wallNs(), where) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.OutOfMemory => return error.OutOfMemory,
            },
            .memory, .data_protection => {},
        }
        rt.awake_base = rt.store.state.awake_ns;
        rt.awake_at_start = try ops.awakeNs();
        if (opts.buffers) |b| {
            rt.owns_buffers = false;
            @memset(std.mem.asBytes(b.outputs), 0xAA);
            @memset(b.body_buf, 0xAA);
            @memset(std.mem.asBytes(b.request), 0xAA);
            rt.outputs = b.outputs;
            rt.body_buf = b.body_buf;
            rt.request = b.request;
        } else {
            rt.owns_buffers = true;
            rt.outputs = try gpa.create(core.Outputs);
            errdefer gpa.destroy(rt.outputs);
            rt.body_buf = try gpa.create([api.body_size_max]u8);
            errdefer gpa.destroy(rt.body_buf);
            rt.request = try gpa.create(api.Request);
        }
    }

    /// Closes the runtime: a clean stop saves the state; a crash leaves the log to replay. A save
    /// that fails loses nothing, for the log replays it. Every secret value is wiped.
    pub fn close(rt: *Runtime, how: enum { clean, crash }) void {
        switch (how) {
            // A save is written by path: once the data directory left it, none is made, and the
            // log the directory took with it replays what the save would hold.
            .clean => if (rt.dir.checkInPlace()) |_| {
                rt.store.saveNow() catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else |err| switch (err) {
                error.DataDirectoryGone, error.ReadFailed => {},
            },
            .crash => {},
        }
        std.crypto.secureZero(u8, rt.body_buf);
        std.crypto.secureZero(u8, std.mem.asBytes(rt.request));
        std.crypto.secureZero(u8, &rt.seal_key);
        if (rt.owns_buffers) {
            rt.gpa.destroy(rt.request);
            rt.gpa.destroy(rt.body_buf);
            rt.gpa.destroy(rt.outputs);
        }
        rt.recording.close();
        rt.vault.deinit();
        rt.own_keychain.deinit();
        rt.store.deinit();
        rt.dir.release();
    }

    /// The account of the item of `id` in this history.
    fn accountOf(rt: *const Runtime, buf: *[keychain.account_max]u8, id: api.SecretId) []const u8 {
        return secret_vault.accountOf(buf, @backingInt(rt.store.state.history), id);
    }

    /// Fills the vault from every item of Ravine's in the Keychain (`VaultGate`, `OrphanSearch`).
    /// An item of this history whose secret the state holds, whose own digest holds
    /// (`DigestCheck`), and whose value is the one the core recorded the secret was added with,
    /// gives the secret its live value; every other value,
    /// of a secret deleted since, of a lost history, of an add that did not finish, or that is
    /// not its secret's own, is kept to search for only. An item Ravine did not write is left.
    fn loadVault(rt: *Runtime) OpenError!void {
        const items = rt.keychain.list(rt.gpa) catch |err| switch (err) {
            error.Locked => return error.KeychainLocked,
            error.Unavailable => return error.KeychainUnavailable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer keychain.freeItems(rt.gpa, items);
        const st = rt.store.state;
        const history: u128 = @backingInt(st.history);
        for (items) |it| {
            const item = secret_vault.decodeItem(it.data) orelse continue;
            if (item.value.len == 0) continue;
            // An item of this history names a secret of it; any other is a lost history's.
            var id: ?api.SecretId = if (secret_vault.parseAccount(it.account)) |a| (if (a.history == history) a.id else null) else null;
            // A number the state has not given yet: an add whose item was written and whose
            // slot was not. Its value is searched for, and its item set aside under a name of
            // its own too, so that it is still searched for once the state gives that number to
            // another secret, whose item then takes its place. It stays under this name: the state
            // may be an earlier copy, and the secret one a later state holds.
            if (id) |own| if (@backingInt(own) >= st.next.secret) {
                if (!rt.setAside(item.value)) rt.later_unkept = true;
                id = null;
            };
            if (id) |own| if (digestOf(st, own)) |recorded| {
                const own_value = std.crypto.timing_safe.eql([32]u8, item.digest, secret_vault.itemDigest(&rt.seal_key, it.account, item.value)) and
                    (rt.item_digest_only or secret_vault.coreRecorded(&rt.seal_key, recorded, item.value));
                if (own_value and !rt.vault.has(own)) {
                    // The items read before this one may have taken every place.
                    try rt.vault.reserve();
                    rt.vault.put(own, item.value) catch |err| switch (err) {
                        error.Full, error.TooLong => return error.KeychainUnavailable,
                    };
                    continue;
                }
            };
            // A tombstone of this history keeps its secret's number; any other value is an orphan.
            const searched_as: ?api.SecretId = if (id) |own| (if (rowOf(st, own)) null else own) else null;
            rt.vault.putSearched(searched_as, item.value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLong => continue,
            };
            rt.stats.searched_at_start += 1;
        }
        for (st.secrets.constSlice()) |*row| {
            if (!rt.vault.has(row.id)) try rt.takeBack(row.id, items);
            rt.stats.missing_at_start += @intFromBool(!rt.vault.has(row.id));
        }
    }

    /// Looks for the value of secret `id`, which has none under its name, among `items`: a start on
    /// an earlier copy of the state takes a later secret's for one never added, and sets it aside.
    /// The state's own digest says whether a value is this secret's. An item under its name that does not
    /// hold it is another secret's, as one added on a copy of the state under the same number: its value,
    /// which may be nowhere else, is set aside before the item is written over.
    fn takeBack(rt: *Runtime, id: api.SecretId, items: []const keychain.Item) error{ OutOfMemory, KeychainUnavailable }!void {
        if (rt.item_digest_only) return;
        const recorded = digestOf(rt.store.state, id) orelse return;
        for (items) |it| {
            const item = secret_vault.decodeItem(it.data) orelse continue;
            if (item.value.len == 0 or !secret_vault.coreRecorded(&rt.seal_key, recorded, item.value)) continue;
            try rt.vault.reserve();
            rt.vault.put(id, item.value) catch |err| switch (err) {
                error.Full, error.TooLong => return error.KeychainUnavailable,
            };
            var acc_buf: [keychain.account_max]u8 = undefined;
            const account = rt.accountOf(&acc_buf, id);
            for (items) |under_name| {
                if (!std.mem.eql(u8, under_name.account, account)) continue;
                const other = secret_vault.decodeItem(under_name.data) orelse return;
                if (other.value.len > 0 and !rt.setAside(other.value)) return;
            }
            rt.keepFirst(id, item.value) catch |err| switch (err) {
                // It is found again at the next start.
                error.Locked, error.Unavailable => {},
            };
            return;
        }
    }

    /// Writes an item of the value `v` under the name `asideAccount` gives it, and says whether it did.
    /// The value is searched for all the same when the Keychain refuses, from the vault.
    fn setAside(rt: *Runtime, v: []const u8) bool {
        var acc_buf: [keychain.account_max]u8 = undefined;
        const aside = secret_vault.asideAccount(&acc_buf, @backingInt(rt.store.state.history), v);
        var buf: [secret_vault.item_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const digest = secret_vault.itemDigest(&rt.seal_key, aside, v);
        rt.keychain.put(aside, secret_vault.encodeItem(&buf, .tombstone, &digest, v)) catch |err| switch (err) {
            error.Locked, error.Unavailable => return false,
        };
        return true;
    }

    /// Sets aside the value under the name of `id`, the secret about to be added, as the start was to.
    /// Returns whether the new secret's item can take that place with nothing lost.
    fn setAsideUnder(rt: *Runtime, id: api.SecretId) error{CallNotTaken}!bool {
        const items = rt.keychain.list(rt.gpa) catch |err| switch (err) {
            error.Locked, error.Unavailable => return false,
            error.OutOfMemory => return error.CallNotTaken,
        };
        defer keychain.freeItems(rt.gpa, items);
        var acc_buf: [keychain.account_max]u8 = undefined;
        const account = rt.accountOf(&acc_buf, id);
        for (items) |it| {
            if (!std.mem.eql(u8, it.account, account)) continue;
            const item = secret_vault.decodeItem(it.data) orelse continue;
            if (item.value.len > 0 and !rt.setAside(item.value)) return false;
        }
        return true;
    }

    /// Refuses the lines of computers' sources while the vault is not complete (`VaultGate`).
    fn refreshGate(rt: *Runtime) void {
        rt.recording.gated = !rt.vaultComplete();
    }

    /// Whether every secret of the state has its value in the vault (`VaultGate`). While one
    /// has none, no URL a program asked to open is taken, and no record text is handed out.
    pub fn vaultComplete(rt: *const Runtime) bool {
        return rt.vault.completeFor(rt.store.state.secrets.constSlice());
    }

    /// Writes the Keychain item of a secret about to be added, before the call's slot is
    /// flushed (`KcFirst`): a crash between the two leaves an item with no secret, searched for
    /// at the next start, never a secret with no value anywhere.
    fn keepFirst(rt: *Runtime, id: api.SecretId, value: []const u8) keychain.Error!void {
        var acc_buf: [keychain.account_max]u8 = undefined;
        var buf: [secret_vault.item_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const account = rt.accountOf(&acc_buf, id);
        const digest = secret_vault.itemDigest(&rt.seal_key, account, value);
        try rt.keychain.put(account, secret_vault.encodeItem(&buf, .live, &digest, value));
    }

    /// Marks the items of the secrets an input deleted as tombstones. The item keeps the value
    /// either way, and an item with no secret is searched for at the next start: a Keychain that
    /// refuses the change loses nothing.
    fn buryItems(rt: *Runtime, buried: *const inputs.Buried) void {
        for (buried.items[0..buried.len]) |b| {
            var acc_buf: [keychain.account_max]u8 = undefined;
            var buf: [secret_vault.item_max]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const account = rt.accountOf(&acc_buf, b.id);
            const digest = secret_vault.itemDigest(&rt.seal_key, account, b.value);
            rt.keychain.put(account, secret_vault.encodeItem(&buf, .tombstone, &digest, b.value)) catch |err| switch (err) {
                error.Locked, error.Unavailable => {},
            };
        }
    }

    /// Lets the value of the deleted secret `id` go, once you say it is revoked: its tombstone
    /// leaves the vault and the Keychain. A Keychain that refuses keeps the item, and the value
    /// is searched for again from the next start.
    pub fn eraseTombstone(rt: *Runtime, id: api.SecretId) keychain.Error!void {
        if (rowOf(rt.store.state, id)) return;
        var acc_buf: [keychain.account_max]u8 = undefined;
        try rt.keychain.remove(rt.accountOf(&acc_buf, id));
        rt.vault.erase(id);
    }

    pub fn state(rt: *const Runtime) *core.State {
        return rt.store.state;
    }

    /// The awake time the core counts in, at the machine's awake time `now`: from the state's
    /// last clock, across restarts and reboots.
    pub fn awakeOf(rt: *const Runtime, now: u64) u64 {
        return rt.awake_base +| (now -| rt.awake_at_start);
    }

    /// The machine's awake time at which the core asked for the clock, once.
    pub fn takeClockDue(rt: *Runtime) ?u64 {
        defer rt.clock_due = null;
        return rt.clock_due;
    }

    /// A register or a request, as it came on a socket of `origin`: a request's secret value is
    /// taken out, the call sealed, validated and guarded, then applied.
    pub fn call(rt: *Runtime, origin: api.CallerOrigin, header: api.Header, body: []const u8, sink: anytype) CallError!void {
        return rt.callStaged(origin, header, body, 0, sink);
    }

    /// `call`, for an extension's install or enable whose `staged` parts the engine staged just
    /// before it (`stage`): the count is sealed into the call, so the core takes the change only
    /// with exactly those parts.
    pub fn callStaged(rt: *Runtime, origin: api.CallerOrigin, header: api.Header, body: []const u8, staged: u16, sink: anytype) CallError!void {
        var frame: input.Frame = .{ .origin = origin, .header = header, .sealed = "" };
        // A secret's value is taken out of `secrets.add` before the core sees the call. It
        // points into `body`, which its owner wipes after the call.
        var secret_value: ?[]const u8 = null;
        const is_request = switch (header.kind) {
            .request => true,
            .register => false,
            .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg, .stop_engine => false,
        };
        defer if (is_request) {
            const wipe_len = @min(rt.body_buf.len, @max(frame.sealed.len, body.len +| 64));
            std.crypto.secureZero(u8, rt.body_buf[0..wipe_len]);
            std.crypto.secureZero(u8, std.mem.asBytes(rt.request));
        };
        if (is_request) switch (inputs.seal(&rt.seal_key, origin, header, body, rt.body_buf, rt.request, staged)) {
            .refused => |code| return rt.refuse(code, sink),
            .ok => |sealed| {
                frame = sealed.frame;
                secret_value = sealed.secret_value;
            },
        };
        const raw: input.Raw = .{ .frame = frame };
        const in = input.validate(&raw) catch |err| return rt.refuse(input.refusal(err), sink);
        if (is_request and inputs.refused(rt.store.state, &rt.vault, &in, secret_value)) {
            return rt.refuse(.invalid_input, sink);
        }
        if (is_request) if (inputs.pastShare(rt.store.state, &in)) |code| return rt.refuse(code, sink);
        if (secret_value) |value| {
            if (inputs.isFreshRequest(rt.store.state, &in)) {
                const present = rt.recording.holdsValue(value) catch |err| switch (err) {
                    error.OutOfMemory => return error.CallNotTaken,
                    error.ReadFailed => return error.RecordUnreadable,
                    error.Damaged, error.NameTooLong => return rt.refuse(.log_damaged, sink),
                    error.VersionUnsupported => return rt.refuse(.version_unsupported, sink),
                };
                if (present) return rt.refuse(.invalid_input, sink);
            }
            // Room in the vault for the value, before the call can be durable; given back
            // once the call is done if the value did not take it.
            rt.vault.reserve() catch |err| switch (err) {
                error.OutOfMemory => return error.CallNotTaken,
            };
        }
        // The item of the secret the call would add, before its slot is flushed (`KcFirst`):
        // the core numbers it with the state's next secret number.
        defer if (secret_value != null) rt.vault.trim();
        const first_id: ?api.SecretId = if (secret_value != null and inputs.isFreshRequest(rt.store.state, &in)) @fromBackingInt(rt.store.state.next.secret) else null;
        if (first_id) |id| {
            if (rt.later_unkept and !try rt.setAsideUnder(id)) return rt.refuse(.write_failed, sink);
            rt.keepFirst(id, secret_value.?) catch |err| switch (err) {
                error.Locked, error.Unavailable => return rt.refuse(.write_failed, sink),
            };
        }
        try rt.applyInput(&in, secret_value, sink);
        if (first_id) |id| try rt.settleFirst(id, secret_value.?);
        const core_answer = rt.outputs.answer orelse return;
        switch (core_answer) {
            .registered => |id| sink.answer(.{ .registered = id }),
            .reply => |reply| {
                const had = if (addedBy(reply)) |id| rt.vault.has(id) else true;
                inputs.keepRepeatedValue(rt.store.state, &rt.vault, &rt.recording, reply, secret_value) catch |err| switch (err) {
                    error.WriteFailed => return error.WriteFailed,
                    error.OutOfMemory => return error.CallNotTaken,
                    error.ReadFailed => return error.RecordUnreadable,
                    error.Damaged, error.NameTooLong => return rt.refuse(.log_damaged, sink),
                    error.VersionUnsupported => return rt.refuse(.version_unsupported, sink),
                };
                rt.refreshGate();
                // A repeat that gave a missing value back writes its item too.
                if (addedBy(reply)) |id| if (!had and rt.vault.has(id)) rt.keepFirst(id, secret_value.?) catch |err| switch (err) {
                    // The value is in the vault until the engine stops; the next start finds it
                    // missing again, and the same call sent again gives it back.
                    error.Locked, error.Unavailable => {},
                };
                sink.answer(.{ .reply = reply });
            },
        }
        try rt.publish(sink);
    }

    /// After a `secrets.add` whose item was written first as `id`: the item stays when the core
    /// added `id`; it is removed when the core refused the call. Were the core to number the
    /// secret otherwise, its own item is written too, and a Keychain that refuses stops the
    /// engine rather than hold a secret with no value anywhere.
    fn settleFirst(rt: *Runtime, id: api.SecretId, value: []const u8) InputError!void {
        const added = if (rt.outputs.answer) |a| switch (a) {
            .reply => |reply| addedBy(reply),
            .registered => null,
        } else null;
        if (added) |got| {
            if (got == id) return;
            rt.keepFirst(got, value) catch |err| switch (err) {
                error.Locked, error.Unavailable => return error.WriteFailed,
            };
        }
        if (rowOf(rt.store.state, id)) return;
        var acc_buf: [keychain.account_max]u8 = undefined;
        rt.keychain.remove(rt.accountOf(&acc_buf, id)) catch |err| switch (err) {
            // The item stays, with no secret: searched for from the next start, never used.
            error.Locked, error.Unavailable => {},
        };
    }

    fn refuse(rt: *Runtime, code: api.ErrorCode, sink: anytype) void {
        rt.stats.calls_refused += 1;
        sink.answer(.{ .refused = code });
    }

    /// A driver's result or observation. A URL a program asked to open loses any secret's value
    /// before validation; a word that fails validation is dropped: nothing it said reaches the
    /// core.
    pub fn fromDriver(rt: *Runtime, raw_in: input.Raw, sink: anytype) InputError!void {
        var raw = raw_in;
        if (!rt.vaultComplete() and inputs.dropWhileGated(&raw)) {
            rt.stats.gated += 1;
            return;
        }
        switch (inputs.redactObservation(&rt.vault, &raw)) {
            .keep => {},
            .drop => {
                rt.stats.dropped += 1;
                return;
            },
        }
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => {
                rt.stats.dropped += 1;
                return;
            },
        };
        try rt.applyInput(&in, null, sink);
        try rt.publish(sink);
    }

    /// Takes in what a helper says until it is told that the engine has it (`helper_runner.owed`).
    /// Returns whether it is to be told now: what it said is in the log, was there already, or will
    /// never be taken. False when it cannot be taken yet, for the vault's gate or the state its
    /// computer is in: the helper says it again.
    pub fn fromHelper(rt: *Runtime, observation: input.RawObservation, said: input.Said, sink: anytype) InputError!bool {
        if (rt.had.holds(said)) return true;
        var raw: input.Raw = .{ .observation = observation };
        if (!rt.vaultComplete() and inputs.dropWhileGated(&raw)) {
            rt.stats.gated += 1;
            return false;
        }
        const fate: core.Fate = fate: {
            switch (inputs.redactObservation(&rt.vault, &raw)) {
                .keep => {},
                .drop => {
                    rt.stats.dropped += 1;
                    break :fate .settled;
                },
            }
            const in = input.validate(&raw) catch |err| switch (err) {
                error.InvalidInput, error.InvalidHost, error.VersionUnsupported => break :fate .settled,
            };
            const fate = core.fateOf(rt.store.state, &in.body.observation);
            switch (fate) {
                .now => {
                    try rt.applyInput(&in, null, sink);
                    try rt.publish(sink);
                },
                .later, .settled => {},
            }
            break :fate fate;
        };
        switch (fate) {
            .later => return false,
            .now, .settled => {
                rt.had.add(said);
                return true;
            },
        }
    }

    /// Stages one part of an extension's install or enable, made by the engine from a manifest it
    /// holds: validated, applied and logged as any input, answered to nobody. A part refused by
    /// validation is not staged, and the install that follows finds its parts short.
    pub fn stage(rt: *Runtime, part: *const input.ExtensionPart, sink: anytype) InputError!void {
        const raw: input.Raw = .{ .extension_part = part.* };
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try rt.applyInput(&in, null, sink);
        try rt.publish(sink);
    }

    /// A tick of the clock, at the machine's awake time `now`. Each tick, idle or not, first checks
    /// that the data directory is still in place: an engine whose directory was moved or removed
    /// stops, rather than run on where no client finds it.
    pub fn tick(rt: *Runtime, now: u64, sink: anytype) InputError!void {
        try rt.dir.checkInPlace();
        const raw: input.Raw = .{ .clock = .{ .awake_ns = rt.awakeOf(now) } };
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try rt.applyInput(&in, null, sink);
        try rt.publish(sink);
    }

    /// Applies one validated input and, when it changed the state, makes it durable: its slot,
    /// then its record lines, both flushed. Nothing it produced has left the engine yet.
    /// `secret_value` is the value of a `secrets.add`: it goes into the vault before the input's
    /// record lines are written, so they are written with it known.
    fn applyInput(rt: *Runtime, in: *const input.Input, secret_value: ?[]const u8, sink: anytype) InputError!void {
        const st = rt.store.state;
        try rt.catchUpRecord();
        core.apply(st, in, rt.outputs) catch |err| switch (err) {
            error.CountersExhausted => return error.CountersExhausted,
        };
        // The core asks for the clock when a pending link is due to expire.
        if (rt.outputs.deadline_awake_ns) |due| {
            const local = rt.awake_at_start +| (due -| rt.awake_base);
            if (rt.clock_due == null or local < rt.clock_due.?) rt.clock_due = local;
        }
        if (!rt.outputs.changed) return;
        // Nothing is written once the data directory left its path: what is written by path would
        // land in whatever is there now, perhaps another engine's files.
        try rt.dir.checkInPlace();
        sink.applied(st);
        const wall_ns = try rt.store.append(&in.body, rt.outputs.by_new_rule);
        rt.stats.inputs_flushed += 1;
        if (rt.crash_after_flushes) |n| {
            if (rt.stats.inputs_flushed >= n) return error.Crashed;
        }
        var buried: inputs.Buried = .{};
        inputs.followAndRecord(st, &rt.vault, &rt.recording, rt.outputs.events, secret_value, wall_ns, &buried) catch |err| switch (err) {
            // The input is durable and its events are in the ring: its lines are written by the
            // catch-up before the next input, rather than the engine stopping.
            error.OutOfMemory => rt.record_behind = true,
            error.WriteFailed => return error.WriteFailed,
        };
        rt.buryItems(&buried);
        rt.refreshGate();
    }

    /// Writes the lines a want of memory kept from the record, from the ring. A second want of
    /// memory stops the engine, as the ring would otherwise drop events the record never held.
    fn catchUpRecord(rt: *Runtime) InputError!void {
        if (!rt.record_behind) return;
        rt.recording.catchUp(rt.store.state, rt.store.last_wall_ns) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed, error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => return error.WriteFailed,
            error.RecordAheadOfEngine, error.RecordLinesLost => return error.WriteFailed,
        };
        rt.record_behind = false;
        rt.stats.record_caught_up += 1;
    }

    /// Once an input is durable and its caller answered: its events and effects, and a save when
    /// one is due.
    fn publish(rt: *Runtime, sink: anytype) InputError!void {
        sink.publish(rt.outputs);
        const saves = rt.store.save;
        try rt.store.saveIfDue();
        rt.stats.saves += rt.store.save - saves;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

/// A caller of a runtime on a simulated machine, which keeps the last answer.
const Caller = struct {
    sim: SimSys,
    ops: sys.Sys,
    rt: Runtime,
    /// The Keychain, kept across the runtime's restarts.
    kc: keychain.Memory,
    kc_iface: keychain.Keychain,
    session: u64 = 0,
    number: u64 = 1,
    answered: ?Answer = null,
    /// Whether a fork starts in its source's network mode, as in an engine that writes format 7
    /// of a slot (`forkAsItsSource`).
    forks_as_source: bool = false,
    body: [api.body_size_max]u8 = undefined,

    fn open(c: *Caller) !void {
        return c.openWith(testing.allocator);
    }

    /// `open`, with the runtime's memory taken from `gpa`.
    fn openWith(c: *Caller, gpa: std.mem.Allocator) !void {
        c.session = 0;
        c.number = 1;
        c.answered = null;
        c.forks_as_source = false;
        c.sim = .init(testing.allocator, .{});
        c.ops = c.sim.ops();
        c.kc = .init(testing.allocator);
        c.kc_iface = c.kc.keychain();
        try c.rt.open(gpa, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
        try c.rt.call(.host, header(.register, 0, 0, ""), "", c.sink());
        c.session = @backingInt(c.answered.?.registered);
    }

    fn close(c: *Caller) void {
        c.rt.close(.clean);
        c.sim.deinit();
        c.kc.deinit();
    }

    /// Starts the engine again after a stop. When it does not start, `running` is cleared and what
    /// `close` gives back is given back here: there is no engine to close.
    fn startAgain(c: *Caller, running: *bool) !void {
        c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface }) catch |err| {
            running.* = false;
            c.sim.deinit();
            c.kc.deinit();
            return err;
        };
    }

    fn sink(c: *Caller) Sink {
        return .{ .c = c };
    }

    const Sink = struct {
        c: *Caller,
        pub fn applied(s: Sink, _: *const core.State) void {
            if (s.c.forks_as_source) forkAsItsSource(&s.c.rt);
        }
        pub fn answer(s: Sink, a: Answer) void {
            s.c.answered = a;
        }
        pub fn publish(_: Sink, _: *const core.Outputs) void {}
    };

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    /// Sends `call` and returns its answer; a call the core took moves the number on.
    fn send(c: *Caller, call: api.MutationCall) !Answer {
        const request: api.Request = .{ .history = c.rt.state().history, .call = call };
        const body = try api.encodeToBuffer(api.Request, &request, &c.body);
        c.answered = null;
        try c.rt.call(.host, header(.request, c.session, c.number, body), body, c.sink());
        const a = c.answered.?;
        switch (a) {
            .reply => c.number += 1,
            .refused, .registered => {},
        }
        return a;
    }

    /// The driver answers every effect under way: done.
    fn drive(c: *Caller) !void {
        var rows: [core.limits.operations]core.EffectRow = undefined;
        var n: usize = 0;
        for (c.rt.state().operations.constSlice()) |*op| {
            rows[n] = op.effectRow();
            n += 1;
        }
        for (rows[0..n]) |*row| try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, c.sink());
    }

    fn accepted(c: *Caller, call: api.MutationCall) !api.Accepted {
        return switch (try c.send(call)) {
            .reply => |r| switch (r) {
                .accepted => |acc| acc,
                .refused => |code| {
                    std.debug.print("refused by the core: {t}\n", .{code});
                    return error.TestUnexpectedResult;
                },
            },
            .refused => |code| {
                std.debug.print("refused before the core: {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
            .registered => error.TestUnexpectedResult,
        };
    }

    /// Fails unless `call` is refused before the core sees it.
    fn expectRefused(c: *Caller, call: api.MutationCall) !void {
        switch (try c.send(call)) {
            .refused => |code| try testing.expectEqual(api.ErrorCode.invalid_input, code),
            .reply, .registered => return error.TestUnexpectedResult,
        }
    }
};

fn hostsOf(names: []const []const u8) !api.SecretHosts {
    var hosts: api.SecretHosts = .{};
    for (names) |n| try hosts.append(try api.Host.init(n));
    return hosts;
}

fn addSecret(name: []const u8, hosts: []const []const u8, value: []const u8) !api.MutationCall {
    return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = try hostsOf(hosts), .value = try api.SecretValue.init(value) } } };
}

test "a call whose text holds a secret's value is refused before the core sees it, whatever the call" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    const tok = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "hunter22"))).secret.secret;
    _ = try c.accepted(try addSecret("env", &.{"api.example.com"}, "HUNTER_ENV"));
    const checkpoint: api.CheckpointId = @fromBackingInt(1);
    for ([_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("hunter22"), .network_mode = .closed } } },
        .{ .checkpoints = .{ .fork = .{ .computer = main, .checkpoint = checkpoint, .name = try api.ComputerName.init("x-hunter22") } } },
        .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("hunter22.example.com") } } },
        .{ .network = .{ .revoke_host = .{ .computer = main, .host = try api.Host.init("hunter22.example.com") } } },
        .{ .secrets = .{ .attach = .{ .secret = tok, .computer = main, .env_var = try api.EnvVar.init("HUNTER_ENV") } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("before hunter22") } } },
        try addSecret("hunter22", &.{"api.example.com"}, "another1"),
        try addSecret("other", &.{"hunter22.example.com"}, "another1"),
    }) |call| try c.expectRefused(call);
    // The same calls with no value in them reach the core.
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
}

test "a secret whose value is already in text the state holds is refused" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("hunter22"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi-hunter33.org") } } });
    try c.drive();
    const s4 = (try c.accepted(try addSecret("name-hunter44", &.{"hunter55.example.com"}, "first-value"))).secret.secret;
    _ = try c.accepted(.{ .secrets = .{ .attach = .{ .secret = s4, .computer = main, .env_var = try api.EnvVar.init("HUNTER_SIX") } } });
    try c.drive();
    try askToOpen(c, main, "https://login.example.com/?code=hunter77");
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
    // A host allowed and revoked since: gone from the computer, still in the ring's events.
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("hunter99.example.com") } } });
    try c.drive();
    _ = try c.accepted(.{ .network = .{ .revoke_host = .{ .computer = main, .host = try api.Host.init("hunter99.example.com") } } });
    try c.drive();
    for ([_][]const u8{ "hunter22", "hunter33", "hunter44", "hunter55", "HUNTER_SIX", "hunter77", "hunter99" }) |value| {
        try c.expectRefused(try addSecret("s", &.{"api.example.com"}, value));
    }
    // A value in no text of the state is kept.
    _ = try c.accepted(try addSecret("s", &.{"api.example.com"}, "hunter88"));
    try testing.expectEqual(@as(usize, 2), c.rt.vault.count());
}

test "a secret past those one computer holds is refused by its limit, before the call reaches the log" {
    // The tiny limits hold fewer secrets than one computer may.
    if (core.limits.secrets <= core.limits.secrets_per_computer) return;
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    const other = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("other"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    var secrets: [core.limits.secrets_per_computer + 1]api.SecretId = undefined;
    var buf: [24]u8 = undefined;
    for (&secrets, 0..) |*id, i| id.* = (try c.accepted(try addSecret(try std.fmt.bufPrint(&buf, "s{d}", .{i}), &.{"api.example.com"}, try std.fmt.bufPrint(buf[8..], "value-{d:0>4}", .{i})))).secret.secret;
    const attach = struct {
        fn call(secret: api.SecretId, computer: api.ComputerId, n: usize) !api.MutationCall {
            var name: [8]u8 = undefined;
            return .{ .secrets = .{ .attach = .{ .secret = secret, .computer = computer, .env_var = try api.EnvVar.init(try std.fmt.bufPrint(&name, "K{d}", .{n})) } } };
        }
    }.call;
    const last = secrets.len - 1;
    for (secrets[0..last], 0..) |id, i| {
        _ = try c.accepted(try attach(id, main, i));
        // The last one that fits is still under way: it takes its place all the same.
        if (i + 1 < last) try c.drive();
    }
    for (0..2) |_| {
        const inputs_before = c.rt.state().last_input;
        try testing.expectEqualDeep(Answer{ .refused = .table_full }, try c.send(try attach(secrets[last], main, last)));
        try testing.expectEqual(inputs_before, c.rt.state().last_input);
        try c.drive();
    }
    // A call refused for another reason says that one.
    try testing.expectEqualDeep(Answer{ .reply = .{ .refused = .invalid_input } }, try c.send(try attach(secrets[0], main, 0)));
    try testing.expectEqualDeep(Answer{ .reply = .{ .refused = .unknown_secret } }, try c.send(try attach(@fromBackingInt(999), main, last)));
    // The limit is each computer's own, and a secret detached leaves its place.
    _ = try c.accepted(try attach(secrets[last], other, last));
    _ = try c.accepted(.{ .secrets = .{ .detach = .{ .secret = secrets[0], .computer = main } } });
    try c.drive();
    _ = try c.accepted(try attach(secrets[last], main, last));
}

test "a value only the engine's own words hold is kept" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    const tok = (try c.accepted(try addSecret("github", &.{"api.github.com"}, "a-long-secret-value"))).secret.secret;
    _ = try c.accepted(.{ .secrets = .{ .attach = .{ .secret = tok, .computer = main, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } });
    try c.drive();
    for ([_][2][]const u8{ .{ "kind", "computer_added" }, .{ "state", "setting_up" } }) |sv| _ = try c.accepted(try addSecret(sv[0], &.{"pypi.org"}, sv[1]));
    try testing.expectEqual(@as(usize, 3), c.rt.vault.count());
}

/// Makes the engine stop as a crash would, right after the next input's slot is flushed and
/// before its record lines are written.
fn crashAfterNextFlush(c: *Caller) void {
    c.rt.crash_after_flushes = c.rt.stats.inputs_flushed + 1;
}

/// The machine stops with the engine, then the engine starts again and catches its record up.
fn restartAfterCrash(c: *Caller) !void {
    c.sim.crash();
    c.rt.close(.crash);
    c.sim.restart();
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
}

/// The lines of the record of `computer` that hold `needle`.
fn countLines(c: *Caller, computer: api.ComputerId, needle: []const u8) !usize {
    var buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&buf, "{s}/c{d}", .{ c.rt.recording.rootZ(), @backingInt(computer) });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &c.ops, dir, @backingInt(computer), .{}, &out);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, out.items, '\n');
    while (it.next()) |line| n += @intFromBool(std.mem.indexOf(u8, line, needle) != null);
    return n;
}

test "a checkpoint taken keeps its label when the engine stops between its slot and its lines" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("before tests") } } });
    crashAfterNextFlush(c);
    try testing.expectError(error.Crashed, c.drive());
    try restartAfterCrash(c);
    const want = "\"kind\":\"computer_checkpoint\",\"computer_id\":1,\"checkpoint\":1,\"parent\":null,\"taken\":true,\"label\":\"before tests\",\"trigger\":\"asked\"";
    if (try countLines(c, main, want) != 1) {
        std.debug.print("no line `{s}` in the record of main\n", .{want});
        return error.TestUnexpectedResult;
    }
}

test "a checkpoint taken is told taken, in its computer's record, when its start left the ring before a stop" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    // While the checkpoint is being made, the ring turns over: its `operation_started` leaves it.
    const started = c.rt.state().ring.last;
    while (c.rt.state().ring.last - started <= core.events.capacity) {
        try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    }
    crashAfterNextFlush(c);
    try testing.expectError(error.Crashed, c.drive());
    try restartAfterCrash(c);
    const taken = "\"kind\":\"computer_checkpoint\",\"computer_id\":1,\"checkpoint\":1,\"parent\":null,\"taken\":true";
    const finished = "\"kind\":\"operation_finished\"";
    const got = .{ try countLines(c, main, taken), try countLines(c, main, finished) };
    // The setup's operation and the checkpoint's each finished once.
    if (got[0] != 1 or got[1] != 2) {
        std.debug.print("main's record holds {d} checkpoint taken and {d} operations finished, of 1 and 2\n", .{ got[0], got[1] });
        return error.TestUnexpectedResult;
    }
}

test "a stop between a file written whole and its rename leaves no copy once the engine started again, the seal key's among them" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    // Every start writes the seal key again, beside it, then renames it into place. The machine
    // stops before that rename, keeping every change: the copy is on disk under its own name.
    c.rt.close(.clean);
    c.sim.fault = .{ .at = c.sim.op_calls.get(.rename) + 1, .op = .rename, .effect = .torn };
    try testing.expectError(error.WriteFailed, c.rt.open(testing.allocator, &c.ops, .{ .data = "/data" }));
    try testing.expect(c.sim.struck);
    c.sim.restart();
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data" });
    // Every input with lines writes its scopes' `head` the same way: the machine stops before
    // the rename of one.
    c.sim.fault = .{ .at = c.sim.op_calls.get(.rename) + 1, .op = .rename, .effect = .torn };
    try testing.expectError(error.WriteFailed, c.send(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } }));
    try testing.expect(c.sim.struck);
    c.rt.close(.crash);
    c.sim.restart();
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data" });
    const files = try c.sim.files(testing.allocator);
    defer {
        for (files) |f| testing.allocator.free(f.path);
        testing.allocator.free(files);
    }
    var left: usize = 0;
    for (files) |f| {
        if (!std.mem.startsWith(u8, std.fs.path.basenamePosix(f.path), ".new-")) continue;
        left += 1;
        const what = if (std.mem.eql(u8, f.bytes, &c.rt.seal_key)) "a copy of the seal key" else "a copy";
        std.debug.print("\n{s} is left, {d} bytes: {s}\n", .{ f.path, f.bytes.len, what });
    }
    try testing.expectEqual(@as(usize, 0), left);
}

/// A digest of every file under `prefix`, its path and its bytes, as reads see them.
fn filesUnder(sim: *const SimSys, prefix: []const u8) ![32]u8 {
    const files = try sim.files(testing.allocator);
    defer {
        for (files) |f| testing.allocator.free(f.path);
        testing.allocator.free(files);
    }
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files) |f| {
        if (!std.mem.startsWith(u8, f.path, prefix)) continue;
        h.update(f.path);
        h.update(&.{0});
        h.update(f.bytes);
        h.update(&.{0});
    }
    return h.finalResult();
}

test "W4C-2: a runtime whose data directory was moved or removed stops at its next tick or input, and writes nothing there after" {
    // What a user does to the data directory while its engine runs. `replaced`: it is moved
    // away, and a second engine starts on its path, on fresh files.
    const Change = enum { moved, removed, replaced };
    var ran_on: usize = 0;
    for (std.enums.values(Change)) |change| {
        const c = try testing.allocator.create(Caller);
        defer testing.allocator.destroy(c);
        try c.open();
        defer c.sim.deinit();
        _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        var second: ?*Runtime = null;
        defer if (second) |s| {
            s.close(.clean);
            testing.allocator.destroy(s);
        };
        switch (change) {
            .moved => c.sim.moveDurable("/data", "/data.moved"),
            .removed => c.sim.removeDurable("/data"),
            .replaced => {
                c.sim.moveDurable("/data", "/data.moved");
                const s = try testing.allocator.create(Runtime);
                errdefer testing.allocator.destroy(s);
                try s.open(testing.allocator, &c.ops, .{ .data = "/data" });
                second = s;
            },
        }
        const before = try filesUnder(&c.sim, "/data/");
        var went_on = false;
        if (c.rt.tick(try c.ops.awakeNs(), c.sink())) |_| {
            went_on = true;
        } else |err| if (@as(anyerror, err) != error.DataDirectoryGone) {
            std.debug.print("{t}: the tick failed with {t}\n", .{ change, err });
            went_on = true;
        }
        if (c.send(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("other"), .network_mode = .limited } } })) |_| {
            went_on = true;
        } else |err| if (@as(anyerror, err) != error.DataDirectoryGone) {
            std.debug.print("{t}: the call failed with {t}\n", .{ change, err });
            went_on = true;
        }
        // A clean stop saves by path: never into what is at the path now.
        c.rt.close(.clean);
        const after = try filesUnder(&c.sim, "/data/");
        if (!std.mem.eql(u8, &before, &after)) {
            std.debug.print("{t}: the first runtime wrote under the path it no longer owns\n", .{change});
            went_on = true;
        }
        if (went_on) {
            std.debug.print("{t}: the runtime went on after its data directory left its path\n", .{change});
            ran_on += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), ran_on);
}

test "once the engine runs, writing an input's record lines allocates nothing, and a want of memory there is caught up before the next input" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var c: Caller = undefined;
    try c.openWith(failing.allocator());
    defer c.close();
    _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try c.drive();
    const main: api.ComputerId = c.rt.state().computers.constSlice()[0].id;
    // From here on, every allocation fails: registers, which write the engine's scope, and
    // calls about a computer whose scope is open, write their lines all the same.
    failing.fail_index = failing.alloc_index;
    const before = c.rt.recording.engine_scope.head().?.seq;
    const main_before = c.rt.recording.existingScope(@backingInt(main)).?.head().?.seq;
    // As many as leave the caller's own session in place: one more would evict it.
    const registers = @min(4, core.limits.sessions - 1);
    for (0..registers) |_| {
        try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
        try testing.expect(c.answered.? == .registered);
    }
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    try testing.expect(!c.rt.record_behind);
    // The host's call puts out two events: the computer's next policy number, and the operation.
    try testing.expectEqual(before + registers + 2, c.rt.recording.engine_scope.head().?.seq);
    try testing.expectEqual(main_before + 2, c.rt.recording.existingScope(@backingInt(main)).?.head().?.seq);
    try testing.expectEqual(c.rt.state().ring.last, c.rt.recording.engine_scope.last_engine_event);

    // A new computer's scope is made when its first line is written, which takes memory: with
    // none, the input stays durable and answered, and the next input finds the record caught
    // up first, whole.
    _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("second"), .network_mode = .limited } } });
    try testing.expect(c.rt.record_behind);
    failing.fail_index = std.math.maxInt(usize);
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    try testing.expect(!c.rt.record_behind);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.record_caught_up);
    try testing.expectEqual(c.rt.state().ring.last, c.rt.recording.engine_scope.last_engine_event);
    try testing.expectEqual(recorder.Outcome.intact, (try c.rt.recording.engine_scope.verify()).outcome);
}

test "once the record is caught up no record of it waits to be made durable" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var c: Caller = undefined;
    try c.openWith(failing.allocator());
    defer c.close();
    const main = try setupMain(&c);
    failing.fail_index = failing.alloc_index;
    _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("second"), .network_mode = .limited } } });
    try testing.expect(c.rt.record_behind);
    failing.fail_index = std.math.maxInt(usize);
    // A line of the record of a computer the input was not of, written and not yet flushed.
    const Nothing = struct {
        pub fn writeFields(_: @This(), _: *io.json.Stringify) io.json.Error!void {}
    };
    const scope = c.rt.recording.existingScope(@backingInt(main)).?;
    try scope.append(1_800_000_000_000_000_000, "gap", .{ .outside_fact = .recorder }, Nothing{});
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    try testing.expect(!c.rt.record_behind and !scope.dirty);
    const head = (try recorder.readHeadFileWithSys(testing.allocator, &c.ops, scope.dirZ())).?;
    try testing.expectEqual(scope.head().?.seq, head.seq);
}

test "a record that has a line to make durable keeps its file open, however many are written after it" {
    // An engine of fewer computers never has more files open than it may.
    if (core.limits.computers < recording_mod.open_scopes_max + 2) return;
    var c: Caller = undefined;
    try c.open();
    defer c.close();
    const main = try setupMain(&c);
    const Nothing = struct {
        pub fn writeFields(_: @This(), _: *io.json.Stringify) io.json.Error!void {}
    };
    const scope = c.rt.recording.existingScope(@backingInt(main)).?;
    try scope.append(1_800_000_000_000_000_000, "gap", .{ .outside_fact = .recorder }, Nothing{});
    for (0..recording_mod.open_scopes_max + 1) |i| {
        var name_buf: [16]u8 = undefined;
        _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "other{d}", .{i})), .network_mode = .limited } } });
        try c.drive();
    }
    try testing.expect(scope.dirty and scope.fd >= 0);
    try scope.commit();
    // Nothing waits: it is the one written longest ago.
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = c.rt.state().computers.constSlice()[1].id, .host = try api.Host.init("pypi.org") } } });
    try testing.expect(scope.fd < 0);
}

test "lines written once memory came back are at the time of their input, and durable in every record it wrote" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var c: Caller = undefined;
    try c.openWith(failing.allocator());
    defer c.close();
    const main = try setupMain(&c);
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try c.drive();
    const checkpoint = c.rt.state().computers.constSlice()[0].last_checkpoint.?;

    // A fork's lines go to three records: the engine's, the source's, and the new computer's,
    // which has none yet and takes memory to begin.
    c.sim.advance(1_000_000_000);
    const forked_at = c.sim.wall_ns;
    failing.fail_index = failing.alloc_index;
    _ = try c.accepted(.{ .checkpoints = .{ .fork = .{ .computer = main, .checkpoint = checkpoint, .name = try api.ComputerName.init("second") } } });
    try testing.expect(c.rt.record_behind);
    failing.fail_index = std.math.maxInt(usize);
    c.sim.advance(3_600_000_000_000);
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    try testing.expect(!c.rt.record_behind);

    const second = c.rt.state().computers.constSlice()[1].id;
    for ([_]*const recorder.Scope{ &c.rt.recording.engine_scope, c.rt.recording.existingScope(@backingInt(main)).?, c.rt.recording.existingScope(@backingInt(second)).? }) |scope| {
        const head = (try recorder.readHeadFileWithSys(testing.allocator, &c.ops, scope.dirZ())).?;
        try testing.expectEqual(scope.head().?.seq, head.seq);
    }
    var time_buf: [30]u8 = undefined;
    var needle_buf: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_buf, "\"time\":\"{s}\"", .{io.json.rfc3339(&time_buf, forked_at)});
    try testing.expect(try countLines(&c, second, needle) > 0);
}

test "a secret's value that cannot be looked for in the record refuses its call, and the engine goes on" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var c: Caller = undefined;
    try c.openWith(failing.allocator());
    defer c.close();
    _ = try setupMain(&c);
    const add = try addSecret("tok", &.{"api.example.com"}, "looked-for-31");
    // A record that cannot be read now.
    c.sim.fault = .{ .at = c.sim.op_calls.get(.pread) + 1, .op = .pread, .effect = .fail };
    try testing.expectError(error.RecordUnreadable, c.send(add));
    try testing.expect(c.sim.struck);
    // No memory to read it with, at each allocation the search makes.
    var allocations: usize = 0;
    while (true) : (allocations += 1) {
        failing.fail_index = failing.alloc_index + allocations;
        const answer = c.send(add) catch |err| {
            try testing.expectEqual(error.CallNotTaken, err);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(answer == .reply);
        break;
    }
    try testing.expect(allocations > 0);
    try testing.expectEqual(@as(usize, 1), c.rt.state().secrets.constSlice().len);
}

test "a start goes on without the lines a power cut took from a record, for the engine's own and a computer's, and finds a value in what it set aside" {
    for ([_]bool{ true, false }) |engine_scope| {
        const c = try testing.allocator.create(Caller);
        defer testing.allocator.destroy(c);
        try c.open();
        defer c.close();
        const main = try setupMain(c);
        const Text = struct {
            pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
                try jw.objectField("path");
                try jw.write("/work/kept-aside-77");
            }
        };
        const written = if (engine_scope) &c.rt.recording.engine_scope else c.rt.recording.existingScope(@backingInt(main)).?;
        try written.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, Text{});
        try written.commit();
        // The events of the lines lost leave the ring: only the record held them.
        while (c.rt.state().ring.oldest() <= 8) try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}", .{written.dirZ()});
        const computer = written.computer;
        c.rt.close(.clean);

        // The bytes of the engine's second line, or of the computer's first, never reached the disk;
        // the whole of the record after them did.
        var path_buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&path_buf, "{s}/000001.ravinerec", .{dir});
        const bytes = try testing.allocator.dupe(u8, c.sim.contents(path).?);
        defer testing.allocator.free(bytes);
        var frames: recorder.segment.Frames = .{ .bytes = bytes };
        if (engine_scope) _ = frames.next();
        @memset(@constCast(frames.next().line.bytes), 0);
        c.sim.writeDurable(path, bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, "kept-aside-77") != null);

        // Once mended, and again: the record then ends in lines of events.
        for (0..2) |_| {
            try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
            const scope = if (engine_scope) &c.rt.recording.engine_scope else c.rt.recording.existingScope(@backingInt(main)).?;
            try testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            _ = try recorder.queryWithSys(testing.allocator, &c.ops, dir, computer, .{}, &out);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\"cause\":\"not_on_disk\""));
            try testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "kept-aside-77"));
            if (engine_scope) try testing.expectEqual(c.rt.state().ring.last, scope.last_engine_event);
            try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
            c.session = @backingInt(c.answered.?.registered);
            c.number = 1;
            // A value that is in the bytes set aside is in the record.
            try c.expectRefused(try addSecret("late", &.{"api.example.com"}, "kept-aside-77"));
            try testing.expect(try c.send(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } }) == .reply);
            c.rt.close(.crash);
        }
        try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    }
}

/// A machine with a part of one file its disk does not give, by whatever name the file has then.
/// Every other call is the simulated machine's.
const BadSector = struct {
    var under: sys.Sys = undefined;
    var vtable: sys.Sys.VTable = undefined;
    var ino: u64 = 0;
    var from: u64 = 0;
    /// Where the next `readFull` of each file reads.
    var places: std.AutoArrayHashMapUnmanaged(sys.Fd, u64) = .empty;

    const size = 4096;

    /// The sector `at` is in, of the file at `path`, is not given by the machine returned.
    fn over(machine: sys.Sys, path: [:0]const u8, at: u64) !sys.Sys {
        under = machine;
        vtable = machine.vtable.*;
        vtable.close = close;
        vtable.readFull = readFull;
        vtable.preadFull = preadFull;
        ino = (try machine.stat(path)).ino;
        from = at - at % size;
        return .{ .ctx = machine.ctx, .vtable = &vtable };
    }

    fn deinit() void {
        places.deinit(testing.allocator);
        places = .empty;
    }

    fn hits(fd: sys.Fd, at: u64, len: usize) bool {
        if (at >= from + size or at + len <= from) return false;
        return (under.fstat(fd) catch return false).ino == ino;
    }

    fn close(ctx: *anyopaque, fd: sys.Fd) void {
        _ = places.swapRemove(fd);
        under.vtable.close(ctx, fd);
    }

    fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
        const got = try under.vtable.readFull(ctx, fd, buf);
        const place = places.getOrPutValue(testing.allocator, fd, 0) catch return error.ReadFailed;
        const at = place.value_ptr.*;
        place.value_ptr.* += got;
        return if (hits(fd, at, got)) error.ReadFailed else got;
    }

    fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        const got = try under.vtable.preadFull(ctx, fd, buf, offset);
        return if (hits(fd, offset, got)) error.ReadFailed else got;
    }
};

test "a start goes on though the disk does not give a part of one computer's record, there or removed, and the record says so" {
    defer BadSector.deinit();
    for ([_]bool{ false, true }) |removed| {
        const c = try testing.allocator.create(Caller);
        defer testing.allocator.destroy(c);
        try c.open();
        var running = true;
        defer if (running) c.close();
        const main = try setupMain(c);
        const Text = struct {
            n: usize,
            pub fn writeFields(t: @This(), jw: *io.json.Stringify) io.json.Error!void {
                try jw.objectField("path");
                try jw.print("\"/work/file-{d:0>3}\"", .{t.n});
            }
        };
        {
            const scope = c.rt.recording.existingScope(@backingInt(main)).?;
            for (0..200) |n| try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, Text{ .n = n });
            try scope.commit();
        }
        _ = try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("other"), .network_mode = .limited } } });
        try c.drive();
        if (removed) {
            _ = try c.accepted(.{ .computers = .{ .drop = .{ .computer = main } } });
            while (c.rt.state().operations.len > 0) try c.drive();
        }
        var buf: sys.PathBuf = undefined;
        const path = try sys.pathZ(&buf, "{s}/c{d}/000001.ravinerec", .{ c.rt.recording.rootZ(), @backingInt(main) });
        c.rt.close(.clean);
        const whole = try testing.allocator.dupe(u8, c.sim.contents(path).?);
        defer testing.allocator.free(whole);
        c.ops = try BadSector.over(c.sim.ops(), path, whole.len / 2);

        for (0..2) |_| {
            try c.startAgain(&running);
            const scope = c.rt.recording.existingScope(@backingInt(main)).?;
            try testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            _ = try recorder.queryWithSys(testing.allocator, &c.ops, scope.dirZ(), scope.computer, .{}, &out);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\"cause\":\"unreadable\""));
            // The lines before that part are there, and those after it are set aside with it.
            try testing.expect(std.mem.indexOf(u8, out.items, "/work/file-050") != null);
            try testing.expect(std.mem.indexOf(u8, out.items, "/work/file-150") == null);
            var kept_buf: sys.PathBuf = undefined;
            const at = std.mem.indexOf(u8, out.items, "\"kept\":\"").? + "\"kept\":\"".len;
            const name = out.items[at..][0..std.mem.indexOfScalar(u8, out.items[at..], '"').?];
            try testing.expectEqualStrings(whole, c.sim.contents(try sys.pathZ(&kept_buf, "{s}/{s}", .{ scope.dirZ(), name })).?);
            // Secrets are added as ever, but for one whose value is in what is read of that file.
            try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
            c.session = @backingInt(c.answered.?.registered);
            c.number = 1;
            try c.expectRefused(try addSecret("late", &.{"api.example.com"}, "/work/file-199"));
            const added = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "of-no-record-9"))).secret.secret;
            _ = try c.accepted(.{ .secrets = .{ .delete = .{ .secret = added } } });
            try c.drive();
            c.rt.close(.crash);
        }
        try c.startAgain(&running);
    }
}

test "a history an older engine wrote has each of its records written again once, at a later start when the first could not" {
    var c: Caller = undefined;
    try c.open();
    defer c.close();
    _ = try setupMain(&c);
    var buf: sys.PathBuf = undefined;
    const settled = try sys.pathZ(&buf, "{s}/settled", .{c.rt.recording.rootZ()});
    try testing.expect(c.sim.exists(settled));
    const Start = struct {
        /// Starts the engine again; the files put in place of others by its start.
        fn renames(caller: *Caller, fault: ?io.sim_sys.Fault) !u64 {
            caller.rt.close(.clean);
            const before = caller.sim.op_calls.get(.rename);
            caller.sim.fault = fault;
            if (caller.sim.fault) |*f| f.at += before;
            try caller.rt.open(testing.allocator, &caller.ops, .{ .data = "/data", .keychain = &caller.kc_iface });
            try testing.expect(caller.sim.fault == null);
            for ([_]*const recorder.Scope{ &caller.rt.recording.engine_scope, caller.rt.recording.computers.values()[0] }) |scope| {
                try testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
            }
            return caller.sim.op_calls.get(.rename) - before;
        }
    };
    const plain = try Start.renames(&c, null);
    c.sim.removeDurable(settled);
    // Two records, each its last segment and its head, and the file that says so. The first
    // rename the start makes fails: what it was of is left as it was, and the file is not written.
    try testing.expectEqual(plain + 4, try Start.renames(&c, .{ .at = plain + 1, .op = .rename, .effect = .fail }));
    try testing.expect(!c.sim.exists(settled));
    try testing.expectEqual(plain + 5, try Start.renames(&c, null));
    try testing.expect(c.sim.exists(settled));
    try testing.expectEqual(plain, try Start.renames(&c, null));
}

test "a checkpoint's line names, for each count of its computer's sources, the last line before its moment" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    const counts = try c.rt.recording.countsFor(@backingInt(main));
    const origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
    try counts.counts.hello(origin, 9, 1, null, 0);
    try counts.counts.line(origin, 1, 1, "host_reached", "{\"host\":\"pypi.org\"}", 1);
    try counts.counts.line(origin, 1, 2, "host_reached", "{\"host\":\"pypi.org\"}", 2);
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    // The checkpoint is taken when its driver says so.
    try c.drive();
    // A line after the moment is not before it.
    try counts.counts.line(origin, 1, 3, "host_reached", "{\"host\":\"pypi.org\"}", 3);
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    try testing.expectEqual(@as(usize, 1), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":2}]"));
    try testing.expectEqual(@as(usize, 0), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":3}]"));
    // The engine's own scope holds no source's count.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try c.rt.recording.engine_scope.query(testing.allocator, .{}, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "source_counts") == null);
}

test "a secret value present only in a stored record is refused" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const fields = struct {
        pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
            try jw.objectField("text");
            try jw.write("an old observation naming example-record-value");
        }
    };
    const scope = &c.rt.recording.engine_scope;
    try scope.append(1_800_000_000_000_000_000, "test_observation", .{ .outside_fact = .boundary }, fields{});
    try scope.commit();
    try c.expectRefused(try addSecret("archived", &.{"api.example.com"}, "example-record-value"));
    try testing.expectEqual(@as(usize, 0), c.rt.vault.count());
}

test "a secret whose value a record holds as the bytes of a name, or escaped in one, is refused, whether the record reads or not" {
    // `/s3cret-v\xff`, and a value with a byte that is no character, as a newer helper writes it.
    const cases = [_]struct { field: []const u8, value: []const u8 }{
        .{ .field = "[47,115,51,99,114,101,116,45,118,255]", .value = "s3cret-v" },
        .{ .field = "\"/s3cr\\\\xfet-v\"", .value = "s3cr\xfet-v" },
    };
    for (cases) |case| for ([_]bool{ true, false }) |reads| {
        const c = try testing.allocator.create(Caller);
        defer testing.allocator.destroy(c);
        try c.open();
        defer c.close();
        const Fields = struct {
            path: []const u8,

            pub fn writeFields(f: @This(), jw: *io.json.Stringify) io.json.Error!void {
                try jw.objectField("path");
                try jw.beginWriteRaw();
                try jw.writer.writeAll(f.path);
                jw.endWriteRaw();
            }
        };
        const scope = &c.rt.recording.engine_scope;
        try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, Fields{ .path = case.field });
        try scope.commit();
        if (!reads) {
            // Text in the record's first line is another: its files are searched as they are.
            var buf: [sys.path_max]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "{s}/000001.ravinerec", .{scope.dirZ()});
            const bytes = try testing.allocator.dupe(u8, c.sim.contents(path).?);
            defer testing.allocator.free(bytes);
            bytes[std.mem.indexOf(u8, bytes, "\"time\"").? + 1] = 'T';
            c.sim.writeDurable(path, bytes);
        }
        try c.expectRefused(try addSecret("late", &.{"api.example.com"}, case.value));
        // Another value is taken.
        try testing.expect(try c.send(try addSecret("other", &.{"api.example.com"}, "s3cret-w")) == .reply);
        try testing.expectEqual(@as(usize, 1), c.rt.vault.count());
    };
}

/// A program inside `computer` asks to open `url`.
/// The computer is started first when it does not run: only a computer that runs asks.
fn askToOpen(c: *Caller, computer: api.ComputerId, url: []const u8) !void {
    if (!core.moves.listens(callerRow(c, computer).state)) {
        _ = try c.accepted(.{ .computers = .{ .start = .{ .computer = computer } } });
        try c.drive();
    }
    const gen = callerRow(c, computer).helper_gen;
    try c.rt.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = gen, .url = try api.Url.init(url) } } }, c.sink());
}

fn callerRow(c: *Caller, computer: api.ComputerId) *const api.ComputerRow {
    for (c.rt.state().computers.constSlice()) |*row| {
        if (row.id == computer) return row;
    }
    unreachable;
}

/// The item of `id` in the Caller's history, read back.
fn itemOf(c: *Caller, id: api.SecretId) ?secret_vault.Item {
    var buf: [keychain.account_max]u8 = undefined;
    return secret_vault.decodeItem(c.kc.get(c.rt.accountOf(&buf, id)) orelse return null);
}

fn setupMain(c: *Caller) !api.ComputerId {
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    return main;
}

test "a secret's value is kept in the Keychain, named by its history, and comes back before any text after a restart" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "kc-value-0042"))).secret.secret;
    const item = itemOf(c, id).?;
    try testing.expectEqual(secret_vault.ItemKind.live, item.kind);
    try testing.expectEqualStrings("kc-value-0042", item.value);
    var acc_buf: [keychain.account_max]u8 = undefined;
    try testing.expectEqualSlices(u8, &secret_vault.itemDigest(&c.rt.seal_key, c.rt.accountOf(&acc_buf, id), "kc-value-0042"), &item.digest);
    try restartAfterCrash(c);
    try testing.expectEqualStrings("kc-value-0042", c.rt.vault.value(id).?);
    try testing.expect(c.rt.vaultComplete());
    try askToOpen(c, main, "https://x.example.com/?t=kc-value-0042");
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.dropped);
}

test "a Keychain item whose value is not the one the core recorded is only searched for, never handed out" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "recorded-value-7"))).secret.secret;
    // Another value under the secret's own name, with an item digest that holds: what a write of
    // another program, or a Keychain put back from elsewhere, can leave.
    var acc_buf: [keychain.account_max]u8 = undefined;
    const account = c.rt.accountOf(&acc_buf, id);
    var item_buf: [secret_vault.item_max]u8 = undefined;
    const digest = secret_vault.itemDigest(&c.rt.seal_key, account, "swapped-value-9");
    try c.rt.keychain.put(account, secret_vault.encodeItem(&item_buf, .live, &digest, "swapped-value-9"));
    try restartAfterCrash(c);
    try testing.expect(c.rt.vault.value(id) == null);
    try testing.expect(!c.rt.vaultComplete());
    // It is searched for all the same: no text that holds it is kept as it is.
    try testing.expect(c.rt.vault.appearsIn("x swapped-value-9 x"));
}

test "a Keychain that refuses or is locked fails the add before the core sees it, and leaves no item" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    for ([_]enum { refuse, lock }{ .refuse, .lock }) |how| {
        switch (how) {
            .refuse => c.kc.refuse_writes = true,
            .lock => c.kc.locked = true,
        }
        switch (try c.send(try addSecret("tok", &.{"api.example.com"}, "never-kept-1"))) {
            .refused => |code| try testing.expectEqual(api.ErrorCode.write_failed, code),
            .reply, .registered => return error.TestUnexpectedResult,
        }
        c.kc.refuse_writes = false;
        c.kc.locked = false;
        try testing.expectEqual(@as(usize, 0), c.rt.state().secrets.len);
        try testing.expectEqual(@as(usize, 0), c.kc.count());
    }
    // An add the core refuses leaves no item: its number goes to the next secret.
    _ = try c.accepted(try addSecret("tok", &.{"api.example.com"}, "first-value-1"));
    switch (try c.send(try addSecret("tok", &.{"api.example.com"}, "second-value-2"))) {
        .reply => |r| try testing.expect(r == .refused),
        .refused, .registered => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, 1), c.kc.count());
}

test "what a helper says is told taken once it is in the log, never before, and changes nothing said again" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    _ = try c.accepted(.{ .computers = .{ .start = .{ .computer = main } } });
    try c.drive();
    const gen = callerRow(c, main).helper_gen;
    const link: input.RawObservation = .{ .link_requested = .{ .computer = main, .helper_gen = gen, .url = try api.Url.init("https://example.com/login") } };
    const said: input.Said = .{ .computer = main, .helper_gen = gen, .n = 1 };
    // The machine stops before the slot is durable: nothing is told, and the next engine takes it.
    c.sim.fault = .{ .at = c.sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash };
    try testing.expectError(error.WriteFailed, c.rt.fromHelper(link, said, c.sink()));
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expect(try c.rt.fromHelper(link, said, c.sink()));
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
    // The word was lost with the engine: its log has the link.
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
    try testing.expect(try c.rt.fromHelper(link, said, c.sink()));
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
    // The word was lost with the connection, and the link answered meanwhile: it is not asked again.
    _ = try c.accepted(.{ .links = .{ .deny = .{ .link = c.rt.state().links.items[0].id } } });
    try testing.expect(try c.rt.fromHelper(link, said, c.sink()));
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    // The program asks for the same link once more: it is another one.
    var next = said;
    next.n = 2;
    try testing.expect(try c.rt.fromHelper(link, next, c.sink()));
    try testing.expectEqual(@as(usize, 1), c.rt.state().links.len);
}

test "an add whose item is written and whose slot is lost leaves the value searched for, and the call sent again adds it" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const call = try addSecret("tok", &.{"api.example.com"}, "half-added-77");
    // The item is written, then the machine stops before the slot is durable.
    c.sim.fault = .{ .at = c.sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash };
    if (c.send(call)) |_| return error.TestUnexpectedResult else |_| {}
    c.sim.fault = null;
    try testing.expectEqual(@as(usize, 1), c.kc.count());
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 0), c.rt.state().secrets.len);
    // The value is searched for, though no secret holds it.
    try testing.expectEqual(@as(usize, 1), c.rt.vault.searched());
    try askToOpen(c, main, "https://x.example.com/?t=half-added-77");
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.dropped);
    const id = (try c.accepted(call)).secret.secret;
    try testing.expectEqualStrings("half-added-77", c.rt.vault.value(id).?);
    try testing.expectEqual(secret_vault.ItemKind.live, itemOf(c, id).?.kind);
}

test "a deleted secret's value is a tombstone: never handed out, still taken out, across a restart, until it is erased" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "buried-value-9"))).secret.secret;
    _ = try c.accepted(.{ .secrets = .{ .delete = .{ .secret = id } } });
    try c.drive();
    try testing.expectEqual(@as(usize, 0), c.rt.state().secrets.len);
    try testing.expect(c.rt.vault.value(id) == null);
    try testing.expectEqual(secret_vault.ItemKind.tombstone, itemOf(c, id).?.kind);
    try askToOpen(c, main, "https://x.example.com/?t=buried-value-9");
    try restartAfterCrash(c);
    try testing.expect(c.rt.vault.value(id) == null);
    try testing.expectEqual(@as(usize, 1), c.rt.vault.searched());
    try askToOpen(c, main, "https://y.example.com/?t=buried-value-9");
    for (c.rt.state().links.constSlice()) |*l| try testing.expect(std.mem.indexOf(u8, l.url.slice(), "buried-value-9") == null);
    // Calls holding it are refused, as for a live secret.
    try c.expectRefused(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("buried-value-9.example.com") } } });
    try c.rt.eraseTombstone(id);
    try testing.expect(itemOf(c, id) == null);
    try testing.expectEqual(@as(usize, 0), c.rt.vault.searched());
}

test "an item whose value is not its secret's own is never handed out: the vault is incomplete and a program's URL is dropped" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "own-value-1"))).secret.secret;
    // Another value under the secret's account, as a lost history's would be (`DigestCheck`).
    var acc_buf: [keychain.account_max]u8 = undefined;
    var buf: [secret_vault.item_max]u8 = undefined;
    const other_digest = api.secretValueDigest(&@as([32]u8, @splat(9)), "swapped-value-2");
    try c.kc_iface.put(c.rt.accountOf(&acc_buf, id), secret_vault.encodeItem(&buf, .live, &other_digest, "swapped-value-2"));
    try restartAfterCrash(c);
    try testing.expect(c.rt.vault.value(id) == null);
    try testing.expect(!c.rt.vaultComplete());
    try testing.expectEqual(@as(u64, 1), c.rt.stats.missing_at_start);
    try askToOpen(c, main, "https://x.example.com/?t=own-value-1");
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.gated);
    // The value it held is still searched for.
    try testing.expect(c.rt.vault.appearsIn("swapped-value-2"));
}

test "a value of another history is searched for and never handed out (KcUnique, OrphanSearch)" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "this-history-1"))).secret.secret;
    var acc_buf: [keychain.account_max]u8 = undefined;
    var buf: [secret_vault.item_max]u8 = undefined;
    const other = secret_vault.accountOf(&acc_buf, @backingInt(c.rt.state().history) +% 1, id);
    const digest = secret_vault.itemDigest(&c.rt.seal_key, other, "lost-history-2");
    try c.kc_iface.put(other, secret_vault.encodeItem(&buf, .live, &digest, "lost-history-2"));
    try restartAfterCrash(c);
    try testing.expectEqualStrings("this-history-1", c.rt.vault.value(id).?);
    try testing.expect(c.rt.vaultComplete());
    try askToOpen(c, main, "https://x.example.com/?t=lost-history-2");
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.dropped);
}

test "a locked or refusing Keychain at start: the engine does not start" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer {
        c.sim.deinit();
        c.kc.deinit();
    }
    c.rt.close(.clean);
    c.kc.locked = true;
    try testing.expectError(error.KeychainLocked, c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface }));
    c.kc.locked = false;
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    c.rt.close(.clean);
}

test "an add whose slot was lost leaves no tombstone under the number the next secret takes: that secret's value stays searched for after it is deleted" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    // 1. An add whose item is written under the next number, then the machine stops before
    // its slot is durable.
    c.sim.fault = .{ .at = c.sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash };
    if (c.send(try addSecret("first", &.{"api.example.com"}, "lost-add-value-1"))) |_| return error.TestUnexpectedResult else |_| {}
    c.sim.fault = null;
    try restartAfterCrash(c);
    // 2. Another secret takes that number, and is deleted.
    const id = (try c.accepted(try addSecret("second", &.{"api.example.com"}, "kept-value-2"))).secret.secret;
    _ = try c.accepted(.{ .secrets = .{ .delete = .{ .secret = id } } });
    try c.drive();
    try testing.expectEqualStrings("kept-value-2", itemOf(c, id).?.value);
    // 3. After a start, its value is still searched for, and so is the lost add's.
    try restartAfterCrash(c);
    try testing.expect(c.rt.vault.appearsIn("x kept-value-2 y"));
    try testing.expect(c.rt.vault.appearsIn("x lost-add-value-1 y"));
    try askToOpen(c, main, "https://x.example.com/?a=kept-value-2&b=lost-add-value-1");
    try testing.expectEqual(@as(usize, 0), c.rt.state().links.len);
    try testing.expectEqual(@as(u64, 1), c.rt.stats.dropped);
}

test "an item moved to another secret's name is not that secret's value, though its digest was made with the seal key" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const a = (try c.accepted(try addSecret("a", &.{"api.example.com"}, "value-of-a-1"))).secret.secret;
    const b = (try c.accepted(try addSecret("b", &.{"api.example.com"}, "value-of-b-2"))).secret.secret;
    // a's item, whole, under b's name.
    var acc_buf: [keychain.account_max]u8 = undefined;
    const a_item = c.kc.get(c.rt.accountOf(&acc_buf, a)).?;
    const copy = try testing.allocator.dupe(u8, a_item);
    defer testing.allocator.free(copy);
    try c.kc_iface.put(c.rt.accountOf(&acc_buf, b), copy);
    try restartAfterCrash(c);
    try testing.expectEqualStrings("value-of-a-1", c.rt.vault.value(a).?);
    try testing.expect(c.rt.vault.value(b) == null);
    try testing.expect(!c.rt.vaultComplete());
}

test "an engine whose secrets' values are in the login Keychain says so in its record, at every start" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    try testing.expectEqual(@as(usize, 0), try countEngineLines(c, "keychain_store"));
    c.kc.said_store = .login;
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 1), try countEngineLines(c, "\"kind\":\"keychain_store\",\"store\":\"login\""));
}

test "an engine whose secrets' values are in an encrypted file on a Linux host says so in its record, at every start" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    c.kc.said_store = .linux_file;
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 1), try countEngineLines(c, "\"kind\":\"keychain_store\",\"store\":\"linux_file\""));
    // The line says who can read the values, and names no Keychain as where they are.
    try testing.expectEqual(@as(usize, 1), try countEngineLines(c, "whoever is root on it can read"));
    try testing.expectEqual(@as(usize, 0), try countEngineLines(c, "\"store\":\"login\""));
    try testing.expectEqual(@as(usize, 0), try countEngineLines(c, "\"store\":\"data_protection\""));
    try restartAfterCrash(c);
    try testing.expectEqual(@as(usize, 2), try countEngineLines(c, "\"store\":\"linux_file\""));
}

fn countEngineLines(c: *Caller, needle: []const u8) !usize {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &c.ops, c.rt.recording.engine_scope.dirZ(), 0, .{}, &out);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, out.items, '\n');
    while (it.next()) |line| n += @intFromBool(std.mem.indexOf(u8, line, needle) != null);
    return n;
}

test "while a secret's value is missing, no line from a computer's sources is written, and none is acknowledged" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const id = (try c.accepted(try addSecret("tok", &.{"api.example.com"}, "gated-value-77"))).secret.secret;
    // The item gone, as on a Mac this data directory was copied to.
    var acc_buf: [keychain.account_max]u8 = undefined;
    try c.kc_iface.remove(c.rt.accountOf(&acc_buf, id));
    try restartAfterCrash(c);
    try testing.expect(!c.rt.vaultComplete());
    const counts = try c.rt.recording.countsFor(@backingInt(main));
    const origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
    try counts.counts.hello(origin, 9, 1, null, 0);
    if (counts.counts.line(origin, 1, 1, "host_reached", "{\"host\":\"gated-value-77.example\"}", 1)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    var buf: [recorder.counts.replies_max]recorder.counts.Reply = undefined;
    var replies: recorder.counts.Replies = .initBuffer(&buf);
    try counts.counts.flush(&replies);
    for (replies.items) |r| switch (r.what) {
        .ack => return error.TestUnexpectedResult,
        .welcome, .ended, .stale => {},
    };
    try testing.expectEqual(@as(usize, 0), try countLines(c, main, "gated-value-77"));
}

test "a line of the record that does not read is searched as it is stored: a value it holds is refused, and one it does not hold is taken" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    // A line that holds a field twice: the chain takes it, a reading of it does not.
    const Twice = struct {
        pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
            try jw.objectField("text");
            try jw.write("an old note naming twice-stored-value");
            try jw.objectField("text");
            try jw.write("again");
        }
    };
    const scope = &c.rt.recording.engine_scope;
    try scope.append(1_800_000_000_000_000_000, "test_observation", .{ .outside_fact = .boundary }, Twice{});
    try scope.commit();
    switch (try c.send(try addSecret("held", &.{"api.example.com"}, "twice-stored-value"))) {
        .refused => |code| try testing.expectEqual(api.ErrorCode.invalid_input, code),
        .reply, .registered => return error.TestUnexpectedResult,
    }
    _ = try c.accepted(try addSecret("other", &.{"api.example.com"}, "never-stored-value"));
}

test "a checkpoint's cutoffs are taken when its operation starts: a line written while it is taken is after it" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const counts = try c.rt.recording.countsFor(@backingInt(main));
    const origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
    try counts.counts.hello(origin, 9, 1, null, 0);
    try counts.counts.line(origin, 1, 1, "host_reached", "{\"host\":\"pypi.org\"}", 1);
    try counts.counts.line(origin, 1, 2, "host_reached", "{\"host\":\"pypi.org\"}", 2);
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    // Written after the operation started, before the driver says the checkpoint is taken.
    try counts.counts.line(origin, 1, 3, "host_reached", "{\"host\":\"pypi.org\"}", 3);
    try c.drive();
    try testing.expectEqual(@as(usize, 1), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":2}]"));
    try testing.expectEqual(@as(usize, 0), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":3}]"));
}

/// The driver answers every effect under way: failed.
fn driveFailing(c: *Caller) !void {
    var rows: [core.limits.operations]core.EffectRow = undefined;
    var n: usize = 0;
    for (c.rt.state().operations.constSlice()) |*op| {
        rows[n] = op.effectRow();
        n += 1;
    }
    for (rows[0..n]) |*row| try c.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .{ .failed = .failed } } }, c.sink());
}

test "cutoffs held for a checkpoint that failed, or for a computer dropped, are given back: later checkpoints still hold theirs" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
    var name_buf: [32]u8 = undefined;
    for (0..core.limits.computers + 2) |i| {
        const id = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "c{d}", .{i})), .network_mode = .limited } } })).computer.computer;
        try c.drive();
        const counts = try c.rt.recording.countsFor(@backingInt(id));
        try counts.counts.hello(origin, 9, 1, null, 0);
        // A checkpoint whose driver fails, then the computer dropped.
        _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = id, .label = null } } });
        try driveFailing(c);
        _ = try c.accepted(.{ .computers = .{ .drop = .{ .computer = id } } });
        try c.drive();
    }
    const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } })).computer.computer;
    try c.drive();
    const counts = try c.rt.recording.countsFor(@backingInt(main));
    try counts.counts.hello(origin, 9, 1, null, 0);
    try counts.counts.line(origin, 1, 1, "host_reached", "{\"host\":\"pypi.org\"}", 1);
    try counts.counts.line(origin, 1, 2, "host_reached", "{\"host\":\"pypi.org\"}", 2);
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try counts.counts.line(origin, 1, 3, "host_reached", "{\"host\":\"pypi.org\"}", 3);
    try c.drive();
    try testing.expectEqual(@as(usize, 1), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":2}]"));
}

test "an operation that ends while a checkpoint is being taken leaves the checkpoint its cutoffs" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const counts = try c.rt.recording.countsFor(@backingInt(main));
    const origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
    try counts.counts.hello(origin, 9, 1, null, 0);
    try counts.counts.line(origin, 1, 1, "host_reached", "{\"host\":\"pypi.org\"}", 1);
    try counts.counts.line(origin, 1, 2, "host_reached", "{\"host\":\"pypi.org\"}", 2);
    // A host allowed, then a checkpoint asked for, both under way at once.
    _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } });
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try counts.counts.line(origin, 1, 3, "host_reached", "{\"host\":\"pypi.org\"}", 3);
    // The host's operation ends first.
    try c.drive();
    try testing.expectEqual(@as(usize, 1), try countLines(c, main, "\"source_counts\":[{\"count\":1,\"last\":2}]"));
}

/// A token renewed `times` times, each value deleted before the next is added: the engine starts
/// again, and hands out the value of the one that is left.
fn startsAfterRenewals(times: usize) !void {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    var running = true;
    defer if (running) c.close();
    var buf: [32]u8 = undefined;
    for (0..times) |i| {
        const old = (try c.accepted(try addSecret("token", &.{"api.example.com"}, try std.fmt.bufPrint(&buf, "short-lived-{d:0>4}", .{i})))).secret.secret;
        _ = try c.accepted(.{ .secrets = .{ .delete = .{ .secret = old } } });
        try c.drive();
    }
    const live = (try c.accepted(try addSecret("token", &.{"api.example.com"}, "the-token-of-today"))).secret.secret;
    try testing.expect(c.rt.vaultComplete());
    c.sim.crash();
    c.rt.close(.crash);
    c.sim.restart();
    try c.startAgain(&running);
    try testing.expectEqualStrings("the-token-of-today", c.rt.vault.value(live).?);
    // Every value deleted is still searched for.
    try testing.expectEqual(times + 1, c.rt.vault.searched());
    for (0..times) |i| try testing.expect(c.rt.vault.appearsIn(try std.fmt.bufPrint(&buf, "short-lived-{d:0>4}", .{i})));
}

test "the engine starts however many values were deleted before" {
    for ([_]usize{ core.limits.secrets - 1, core.limits.secrets, core.limits.secrets + 1, 3 * core.limits.secrets }) |times| try startsAfterRenewals(times);
}

const engine_files = [_][]const u8{ "/data/engine/state.a", "/data/engine/state.b", "/data/engine/log", "/data/engine/seal.key" };

/// A Mac whose data was copied after its first secret was added, and then given a second one:
/// returns the copy, and the second secret.
fn copiedBefore(c: *Caller) !struct { copy: SimSys, later: api.SecretId } {
    _ = try c.accepted(try addSecret("first", &.{"api.example.com"}, "value-of-monday"));
    var copy = try c.sim.clone(testing.allocator);
    errdefer copy.deinit();
    copy.crash();
    copy.restart();
    const later = (try c.accepted(try addSecret("later", &.{"api.example.com"}, "value-of-tuesday"))).secret.secret;
    c.sim.crash();
    c.rt.close(.crash);
    c.sim.restart();
    return .{ .copy = copy, .later = later };
}

test "a start on an earlier copy of the whole data directory leaves the secrets added since their values" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    var was = try copiedBefore(c);
    defer was.copy.deinit();
    {
        const other = try testing.allocator.create(Runtime);
        defer testing.allocator.destroy(other);
        const copy_ops = was.copy.ops();
        try other.open(testing.allocator, &copy_ops, .{ .data = "/data", .keychain = &c.kc_iface });
        defer other.close(.clean);
        // There, the value belongs to no secret yet, and is searched for all the same.
        try testing.expect(!other.vault.has(was.later));
        try testing.expect(other.vault.appearsIn("value-of-tuesday"));
    }
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    defer c.close();
    try testing.expectEqualStrings("value-of-tuesday", c.rt.vault.value(was.later) orelse return error.TestUnexpectedResult);
}

test "a secret that takes its value back leaves the value another copy of the data has under its number" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    var was = try copiedBefore(c);
    defer was.copy.deinit();
    const open = struct {
        fn open(caller: *Caller) !void {
            try caller.rt.open(testing.allocator, &caller.ops, .{ .data = "/data", .keychain = &caller.kc_iface });
        }
    }.open;
    // On the copy, a secret of its own takes the number of the later one.
    std.mem.swap(SimSys, &c.sim, &was.copy);
    try open(c);
    defer c.close();
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    c.session = @backingInt(c.answered.?.registered);
    c.number = 1;
    try testing.expectEqual(was.later, (try c.accepted(try addSecret("own", &.{"api.example.com"}, "value-of-wednesday"))).secret.secret);
    // Today's data, twice.
    c.rt.close(.clean);
    std.mem.swap(SimSys, &c.sim, &was.copy);
    for (0..2) |n| {
        if (n > 0) c.rt.close(.clean);
        try open(c);
    }
    const searched = c.rt.vault.appearsIn("value-of-wednesday");
    try testing.expectEqualStrings("value-of-tuesday", c.rt.vault.value(was.later).?);
    // The copy again.
    c.rt.close(.clean);
    std.mem.swap(SimSys, &c.sim, &was.copy);
    try open(c);
    try testing.expectEqualStrings("value-of-wednesday", c.rt.vault.value(was.later) orelse return error.TestUnexpectedResult);
    try testing.expect(searched);
}

test "a new secret takes the place of a later one only once that one's value is set aside" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    var was = try copiedBefore(c);
    defer was.copy.deinit();
    // On the copy, the Keychain gives its items and lets them be written over, and takes no new one.
    std.mem.swap(SimSys, &c.sim, &was.copy);
    c.kc.refuse_new = true;
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    defer c.close();
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    c.session = @backingInt(c.answered.?.registered);
    c.number = 1;
    const add = try addSecret("own", &.{"api.example.com"}, "value-of-wednesday");
    const first = try c.send(add);
    c.kc.refuse_new = false;
    const second = try c.send(add);
    // Today's data still has the value of its own secret.
    c.rt.close(.clean);
    std.mem.swap(SimSys, &c.sim, &was.copy);
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    try testing.expectEqualStrings("value-of-tuesday", c.rt.vault.value(was.later) orelse return error.TestUnexpectedResult);
    try testing.expect(first == .refused and first.refused == .write_failed);
    try testing.expect(second == .reply and second.reply == .accepted);
}

/// A machine whose disk gives nothing of one file, and counts how often it is asked.
const NothingGiven = struct {
    var under: sys.Sys = undefined;
    var vtable: sys.Sys.VTable = undefined;
    var ino: u64 = 0;
    var asked: u64 = 0;

    fn over(machine: sys.Sys, path: [:0]const u8) !sys.Sys {
        under = machine;
        vtable = machine.vtable.*;
        vtable.readFull = readFull;
        vtable.preadFull = preadFull;
        ino = (try machine.stat(path)).ino;
        asked = 0;
        return .{ .ctx = machine.ctx, .vtable = &vtable };
    }

    fn refused(fd: sys.Fd) bool {
        if ((under.fstat(fd) catch return false).ino != ino) return false;
        asked += 1;
        return true;
    }

    fn readFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8) sys.ReadError!usize {
        return if (refused(fd)) error.ReadFailed else under.vtable.readFull(ctx, fd, buf);
    }

    fn preadFull(ctx: *anyopaque, fd: sys.Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        return if (refused(fd)) error.ReadFailed else under.vtable.preadFull(ctx, fd, buf, offset);
    }
};

test "a new secret asks a disk that gives nothing of a file set aside a few times, whatever its size" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    const Text = struct {
        pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
            try jw.objectField("note");
            try jw.print("\"{s}\"", .{&@as([16_000]u8, @splat('x'))});
        }
    };
    const scope = c.rt.recording.existingScope(@backingInt(main)).?;
    for (0..256) |_| try scope.append(1_800_000_000_000_000_000, "file_change", .{ .outside_fact = .disk_tap }, Text{});
    try scope.commit();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/c{d}/000001.ravinerec", .{ c.rt.recording.rootZ(), @backingInt(main) });
    c.rt.close(.clean);
    const size = c.sim.contents(path).?.len;
    c.ops = try NothingGiven.over(c.sim.ops(), path);
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    const at_start = NothingGiven.asked;
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    c.session = @backingInt(c.answered.?.registered);
    c.number = 1;
    _ = try c.accepted(try addSecret("tok", &.{"api.example.com"}, "of-no-record-9"));
    const asked = NothingGiven.asked - at_start;
    try testing.expect(asked <= 33 + size / (1 << 20) + 1);
}

test "a start refused on an earlier engine/ leaves the secrets added since their values" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    var was = try copiedBefore(c);
    defer was.copy.deinit();
    var now: [engine_files.len]?[]u8 = @splat(null);
    defer for (now) |b| if (b) |bytes| testing.allocator.free(bytes);
    for (engine_files, 0..) |path, i| {
        if (c.sim.contents(path)) |b| now[i] = try testing.allocator.dupe(u8, b);
        if (was.copy.contents(path)) |b| c.sim.writeDurable(path, b) else if (now[i] != null) c.sim.removeDurable(path);
    }
    try testing.expectError(error.RecordAheadOfEngine, c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface }));
    for (engine_files, 0..) |path, i| {
        if (now[i]) |b| c.sim.writeDurable(path, b) else if (c.sim.contents(path) != null) c.sim.removeDurable(path);
    }
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    defer c.close();
    try testing.expectEqualStrings("value-of-tuesday", c.rt.vault.value(was.later) orelse return error.TestUnexpectedResult);
}

test "a secret whose value was set aside under another name has it back at the next start" {
    var c: Caller = undefined;
    try c.open();
    defer c.close();
    const id = (try c.accepted(try addSecret("key", &.{"api.example.com"}, "value-set-aside"))).secret.secret;
    const other = (try c.accepted(try addSecret("other", &.{"api.example.com"}, "value-of-another"))).secret.secret;
    // As an engine started on an earlier copy of the state left it.
    try testing.expect(c.rt.setAside("value-set-aside"));
    var acc_buf: [keychain.account_max]u8 = undefined;
    try c.kc_iface.remove(c.rt.accountOf(&acc_buf, id));
    for (0..2) |_| {
        c.rt.close(.clean);
        try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
        try testing.expectEqualStrings("value-set-aside", c.rt.vault.value(id) orelse return error.TestUnexpectedResult);
        try testing.expectEqualStrings("value-of-another", c.rt.vault.value(other).?);
        try testing.expect(c.rt.vaultComplete());
    }
    // One whose value is nowhere has none.
    try c.kc_iface.remove(c.rt.accountOf(&acc_buf, other));
    c.rt.close(.clean);
    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    try testing.expect(!c.rt.vault.has(other));
}

test "a checkpoint written again after a record was mended keeps the time it was taken at" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);
    var times: [3]i64 = undefined;
    for (&times) |*t| {
        c.sim.advance(3_600_000_000_000);
        _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        try c.drive();
        t.* = c.sim.wall_ns;
    }
    c.sim.advance(600_000_000_000);
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());

    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}", .{c.rt.recording.existingScope(@backingInt(main)).?.dirZ()});
    c.rt.close(.clean);
    // One line before the first checkpoint's does not read any more.
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/000001.ravinerec", .{dir});
    const bytes = try testing.allocator.dupe(u8, c.sim.contents(path).?);
    defer testing.allocator.free(bytes);
    var frames: recorder.segment.Frames = .{ .bytes = bytes };
    var before = frames.next().line.bytes;
    while (true) {
        const at = frames.next().line.bytes;
        if (std.mem.indexOf(u8, at, "\"kind\":\"computer_checkpoint\"") != null) break;
        before = at;
    }
    @constCast(before)[before.len / 2] ^= 1;
    c.sim.writeDurable(path, bytes);

    try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &c.ops, dir, @backingInt(main), .{}, &out);
    var it = std.mem.tokenizeScalar(u8, out.items, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"kind\":\"computer_checkpoint\"") == null) continue;
        var time_buf: [30]u8 = undefined;
        const taken = io.json.rfc3339(&time_buf, times[n]);
        const at = std.mem.indexOf(u8, line, "\"time\":\"").? + 8;
        try testing.expectEqualStrings(taken, line[at..][0..30]);
        n += 1;
    }
    try testing.expectEqual(times.len, n);
}

/// When the last input made a fork, gives it its source's network mode, in its row and in its
/// `computer_added` event: what an engine that writes format 7 of a slot made. Run between the
/// core and the log, so that the log, the record and every later input are that engine's too.
fn forkAsItsSource(rt: *Runtime) void {
    const st = rt.state();
    const events = rt.outputs.events orelse return;
    const made = &st.ring.slots[@intCast(events.first % core.events.capacity)];
    switch (made.event) {
        .computer_added => |*added| {
            const source = added.parent_computer orelse return;
            for (st.computers.constSlice()) |*row| {
                if (row.id == source) added.network_mode = row.network_mode;
            }
            for (st.computers.slice()) |*row| {
                if (row.id == added.computer) row.network_mode = added.network_mode;
            }
        },
        else => {},
    }
}

/// Gives every slot of the log `format`, its checksum made again. Formats 7 and 8 hold the same
/// bytes otherwise.
fn stampLog(c: *Caller, format: u16) !void {
    const log = try testing.allocator.dupe(u8, c.sim.contents("/data/engine/log").?);
    defer testing.allocator.free(log);
    var at: usize = 0;
    while (at < log.len) : (at += core.limits.log_slot_size) {
        const size = std.mem.readInt(u32, log[at + 36 ..][0..4], .little);
        std.mem.writeInt(u16, log[at + 32 ..][0..2], format, .little);
        core.codec.resealSlot(log[at..][0..size]);
    }
    c.sim.writeDurable("/data/engine/log", log);
}

test "a log of format 7 replays a fork of an open computer as it was made, and its record is caught up" {
    // What follows the fork, and depends on the mode the fork starts in.
    const After = enum {
        /// The fork is limited: a narrowing, told at once.
        narrowed,
        /// The same while a host is being allowed, which only a narrowing does not wait for.
        narrowed_during_a_widening,
        /// The same, and the driver answers both.
        narrowed_and_answered,
    };
    for (std.enums.values(After)) |after| {
        errdefer std.debug.print("{t}\n", .{after});
        const c = try testing.allocator.create(Caller);
        defer testing.allocator.destroy(c);
        try c.open();
        var opened = true;
        defer if (opened) c.close() else {
            c.sim.deinit();
            c.kc.deinit();
        };
        // The saved state: an open computer with a checkpoint.
        const main = (try c.accepted(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .open } } })).computer.computer;
        try c.drive();
        _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
        try c.drive();
        try c.rt.store.saveNow();
        const checkpoint = callerRow(c, main).last_checkpoint.?;

        // The log and the record of an engine that writes format 7.
        c.forks_as_source = true;
        const fork = (try c.accepted(.{ .checkpoints = .{ .fork = .{ .computer = main, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } } })).computer.computer;
        try testing.expectEqual(api.NetworkMode.open, callerRow(c, fork).network_mode);
        try c.drive();
        switch (after) {
            .narrowed => {},
            .narrowed_during_a_widening, .narrowed_and_answered => _ = try c.accepted(.{ .network = .{ .allow_host = .{ .computer = fork, .host = try api.Host.init("pypi.org") } } }),
        }
        _ = try c.accepted(.{ .network = .{ .set_mode = .{ .computer = fork, .mode = .limited } } });
        switch (after) {
            .narrowed, .narrowed_during_a_widening => {},
            .narrowed_and_answered => try c.drive(),
        }
        const digest = api.digest(core.State, c.rt.state());
        const last_event = c.rt.state().ring.last;
        const written = c.rt.store.slots;
        try testing.expectEqual(last_event, c.rt.recording.engine_scope.last_engine_event);

        // It stops before its next save, and this engine starts on what it left.
        c.sim.crash();
        c.rt.close(.crash);
        opened = false;
        c.sim.restart();
        try stampLog(c, 7);
        c.forks_as_source = false;
        try c.rt.open(testing.allocator, &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
        opened = true;
        try testing.expectEqual(written, c.rt.store.replayed);
        try testing.expect(c.rt.store.migrated);
        try testing.expectEqualSlices(u8, &digest, &api.digest(core.State, c.rt.state()));
        try testing.expectEqual(last_event, c.rt.recording.engine_scope.last_engine_event);
        try testing.expectEqual(recorder.Outcome.intact, (try c.rt.recording.engine_scope.verify()).outcome);
        try testing.expectEqual(@as(usize, 1), try countLines(c, fork, "\"kind\":\"network_mode\""));

        // A fork made from here on is never open, and its slot, of this engine's format, replays so.
        const later = (try c.accepted(.{ .checkpoints = .{ .fork = .{ .computer = main, .checkpoint = checkpoint, .name = try api.ComputerName.init("later") } } })).computer.computer;
        try testing.expectEqual(api.NetworkMode.limited, callerRow(c, later).network_mode);
        try restartAfterCrash(c);
        try testing.expect(!c.rt.store.migrated);
        try testing.expectEqual(@as(usize, 1), c.rt.store.replayed);
        try testing.expectEqual(api.NetworkMode.limited, callerRow(c, later).network_mode);
    }
}

test "a repeated secrets.add stays out of the vault when the record holds its value after the ring moved on" {
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.open();
    defer c.close();
    const main = try setupMain(c);

    // Session 1 adds a secret, then keeps that call as its last request so it can be replayed.
    const secret_val = "repeat-leaked-42";
    const add_session = c.session;
    const add_number = c.number;
    const add_call = try addSecret("tok", &.{"api.example.com"}, secret_val);
    const id = (try c.accepted(add_call)).secret.secret;
    try testing.expect(c.rt.vault.has(id));
    try testing.expect(c.rt.vaultComplete());

    // Keychain loses the secret across a restart (`!vault.has(id)`).
    var acc_buf: [keychain.account_max]u8 = undefined;
    try c.kc_iface.remove(c.rt.accountOf(&acc_buf, id));
    try restartAfterCrash(c);
    try testing.expect(!c.rt.vault.has(id));
    try testing.expect(!c.rt.vaultComplete());

    // Another session writes the secret value into a checkpoint label (persisted plaintext into
    // `main`'s `.ravinerec` segment while the vault lacks `id`), then rolls `state.ring` past it
    // without evicting `add_session`.
    try c.rt.call(.host, Caller.header(.register, 0, 0, ""), "", c.sink());
    c.session = @backingInt(c.answered.?.registered);
    c.number = 1;
    _ = try c.accepted(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("before " ++ secret_val) } } });
    try c.drive();
    const label_event = @backingInt(c.rt.state().lastEvent());
    try testing.expectEqual(@as(usize, 1), try countLines(c, main, secret_val));

    var closed = true;
    while (c.rt.state().ring.oldest() <= label_event) {
        _ = try c.accepted(.{ .network = .{ .set_mode = .{ .computer = main, .mode = if (closed) .closed else .limited } } });
        try c.drive();
        closed = !closed;
    }
    try testing.expect(c.rt.state().ring.oldest() > label_event);
    try testing.expect(try c.rt.recording.holdsValue(secret_val));

    // Replaying session 1's `secrets.add` still returns its first reply, but MUST NOT re-admit
    // the value into `rt.vault` or Keychain because the on-disk record already holds it.
    c.session = add_session;
    c.number = add_number;
    const repeated = try c.send(add_call);
    switch (repeated) {
        .reply => |r| switch (r) {
            .accepted => |acc| switch (acc) {
                .secret => |s| try testing.expectEqual(id, s.secret),
                else => return error.TestUnexpectedResult,
            },
            .refused => return error.TestUnexpectedResult,
        },
        .refused, .registered => return error.TestUnexpectedResult,
    }
    try testing.expect(!c.rt.vault.has(id));
    try testing.expect(!c.rt.vaultComplete());
    try testing.expect(itemOf(c, id) == null);
    try testing.expect(!c.rt.vault.appearsIn(secret_val));
}

test "a repeated secrets.add checks the record on Keychain loss, fails closed when unreadable, and recovers when absent" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const c = try testing.allocator.create(Caller);
    defer testing.allocator.destroy(c);
    try c.openWith(failing.allocator());
    defer c.close();
    _ = try setupMain(c);

    const secret_val = "repeat-clean-77";
    const add_session = c.session;
    const add_number = c.number;
    const add_call = try addSecret("tok", &.{"api.example.com"}, secret_val);
    const id = (try c.accepted(add_call)).secret.secret;

    // Lose the Keychain item and restart (using `failing.allocator()` so OOM on repeat can be tested).
    var acc_buf: [keychain.account_max]u8 = undefined;
    try c.kc_iface.remove(c.rt.accountOf(&acc_buf, id));
    c.sim.crash();
    c.rt.close(.crash);
    c.sim.restart();
    try c.rt.open(failing.allocator(), &c.ops, .{ .data = "/data", .keychain = &c.kc_iface });
    try testing.expect(!c.rt.vault.has(id));
    try testing.expect(!c.rt.vaultComplete());

    // Record unreadable during repeat: fails closed without re-admitting `id`.
    c.session = add_session;
    c.number = add_number;
    c.sim.fault = .{ .at = c.sim.op_calls.get(.pread) + 1, .op = .pread, .effect = .fail };
    try testing.expectError(error.RecordUnreadable, c.send(add_call));
    try testing.expect(c.sim.struck);
    try testing.expect(!c.rt.vault.has(id));
    try testing.expect(itemOf(c, id) == null);
    c.sim.fault = null;

    // OOM during the record scan on repeat: returns CallNotTaken without re-admitting `id`,
    // and once memory is available, recovers `id` back into the vault and Keychain.
    var allocations: usize = 0;
    while (true) : (allocations += 1) {
        c.session = add_session;
        c.number = add_number;
        failing.fail_index = failing.alloc_index + allocations;
        const answer = c.send(add_call) catch |err| {
            try testing.expectEqual(error.CallNotTaken, err);
            try testing.expect(!c.rt.vault.has(id));
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(answer == .reply and answer.reply == .accepted);
        break;
    }
    try testing.expect(allocations > 0);
    try testing.expectEqualStrings(secret_val, c.rt.vault.value(id) orelse return error.TestUnexpectedResult);
    try testing.expect(c.rt.vaultComplete());
    try testing.expectEqualStrings(secret_val, itemOf(c, id).?.value);
}
