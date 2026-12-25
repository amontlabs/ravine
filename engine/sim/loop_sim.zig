//! The loop's simulator (`core-and-its-loop-simulated`): what the engine keeps on disk, driven
//! on a simulated machine (`io.sim_sys`) with no real disk and no real clock, the same by seed.
//! It runs the server's own runtime (`loop/runtime.zig`): the same data directory, store,
//! record, recorder, secret vault, core and codec, and the same order every input goes through,
//! only without the sockets. It stops the machine at every call the runtime makes: crashes that
//! keep nothing, part, zeros or any part in any order of what was not flushed, and calls that
//! fail, in whole, in part, or dropping what a flush would have made durable. After every stop it
//! starts again, on the same machine or after a crash, and checks:
//!
//! - the data directory, the store and the record open, and the state holds its invariants;
//! - an input fails only where a fault struck one of the machine's calls;
//! - every input acknowledged is there, at most the one in flight more, and the state is the one
//!   those inputs make, byte for byte;
//! - the engine's record holds every event of the state's ring, and the record of the engine and
//!   of every computer verifies whole, against the head its writer last wrote;
//! - no descriptor the stopped process opened stays open;
//! - no write the process makes holds a secret's value the process was given, in any form a
//!   vault looks for, even one a later write covers or a later cut takes away: while its secret
//!   exists, after it is deleted, after a restart and in another history (`secret-values-v2`);
//! - every secret of the state has its value back in the vault, from the simulated Keychain the
//!   machine keeps across stops, and it is the value that secret was added with, across an
//!   `engine/` lost and put back (`RavineBoundaryV2`);
//! - every line of a source's count the recorder acknowledged is in the record
//!   (`RavineRecordCounts`);
//! - every checkpoint names the one its computer stood on as its parent, and the receipt cut
//!   along those parents is the same at every later start (`ReceiptLineage`);
//! - each import whose end is in its computer's record is told there by exactly one line, none
//!   of an import still under way, and one told done says what was sent, across every stop
//!   (`RecordedOnce`).
//!
//! The same history is run with two values of each secret: no byte of either is anywhere on the
//! machine, and the record is the same byte for byte (`secret-values`): the value changes
//! nothing but its seal's digest.
//!
//! The same history is run again with the engine stopped, as by a crash, between the slot of an
//! input and its record lines, at every input: a register, a call, an answer of the driver, a
//! program's word and a tick of the clock. Once the record is caught up at the next start, every
//! scope holds the lines of the run with no stop, but for their times. A line is made from its
//! event alone, never from what the stopped process held.
//!
//! Each check has a fault planted for it (`caught_by`), and a test shows each caught by its own
//! check (`check-must-catch-a-fault`).
//!
//! ```
//! loop-sim [first seed] [seeds] [random steps] [sweep stride]
//! ```

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const loop = @import("loop");
const sim_args = @import("args.zig");
const sim_threads = @import("threads.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const sim_sys = io.sim_sys;
const SimSys = sim_sys.SimSys;
const Runtime = loop.runtime.Runtime;
const Answer = loop.runtime.Answer;
const Allocator = std.mem.Allocator;
const keychain = io.keychain;
const receipts = @import("receipts");
const secret_vault = loop.secret_vault;

pub const Property = enum {
    opens_after_every_stop,
    /// An input fails only where a fault struck one of the machine's calls.
    inputs_fail_only_by_fault,
    state_holds_its_invariants,
    acknowledged_inputs_survive,
    record_catches_up,
    /// The record reads whole after every start, and none ever had to mend it: every line a head
    /// names is on the disk before it.
    record_verifies,
    descriptors_closed,
    secret_never_written,
    record_independent_of_secret,
    /// A stop between an input's slot and its record lines changes no line of the record but its
    /// time, once the next start caught the record up.
    record_independent_of_stops,
    /// After every start, every secret of the state has its value in the vault, from the
    /// Keychain, before any word of a driver is applied (`VaultRefills`, `VaultGate`).
    vault_refills,
    /// The value the vault holds for a secret is the one it was added with, in its own history,
    /// across a lost `engine/` and one put back (`SwapOwnValue`, `KcUnique`, `DigestCheck`).
    value_is_its_own,
    /// Every line of a source's count the recorder acknowledged is in the record after every
    /// stop (`RavineRecordCounts`: `AckImpliesDurable`, `LinesDurableIfNoFault`).
    acked_lines_durable,
    /// A failure of the disk under a source's line does not stop the engine: the source says hello
    /// again, and every line acknowledged after it is in the record, which opens, after every
    /// stop.
    source_outlives_failure,
    /// Every checkpoint taken names as its parent the checkpoint its computer last took or went
    /// back to, and the receipt that ends at it, cut along those parents, is the same at every
    /// later start (`ReceiptLineage`: `CausalSpanExact`, `EndingAtExact`, `CrossForkMonotonic`).
    receipts_follow_lineage,
    /// Each import whose end is in its computer's record is told by exactly one `files_imported`
    /// line there, only once its operation ended, and one told done carries its summary, after
    /// every stop (`RecordedOnce`).
    imports_recorded_once,
};

pub const Violation = struct {
    property: Property,
    /// Where it was found: the action of the history, or the end.
    step: u64,
    detail: [160]u8 = @splat(0),
    detail_len: usize = 0,

    pub fn text(self: *const Violation) []const u8 {
        return self.detail[0..self.detail_len];
    }
};

/// A fault planted on purpose in the harness, to show a check catches it. None is in the
/// engine.
pub const Planted = enum {
    none,
    /// After every stop the layout file says another version: the next start fails.
    layout_damaged,
    /// Every positioned write fails, though no fault struck it.
    write_refused,
    /// The state each start finds holds a computer and says none was ever made.
    state_broken,
    /// No flush of a file or a directory makes anything durable.
    nothing_flushed,
    /// After every start an input is applied that the record never hears of.
    input_not_recorded,
    /// After every start a byte of a line of the engine's first record segment is changed.
    record_damaged,
    /// The engine's record writes its head with no flush of the lines it names. It is planted in the
    /// scope the process opens.
    head_unflushed,
    /// The same, from the first call of the machine that fails.
    head_unflushed_after_failure,
    /// Every start opens a file it never closes.
    descriptor_leaked,
    /// The vault is never told a secret's value, so nothing takes it out of what is written.
    vault_not_told,
    /// A checkpoint's label is made from a digest of the secret's value.
    label_from_value,
    /// A catch-up of the record writes each checkpoint's line without its label. It is planted in
    /// the recorder the process opens.
    unlabelled_catch_up,
    /// Each process is given a Keychain of its own, empty, that it loses when it stops: the
    /// vault held only in memory.
    memory_only_vault,
    /// After every stop, the Keychain items of the history's two secrets are swapped, each with
    /// a digest made with the history's seal key: item names that repeat and no check of the
    /// digest, together.
    values_swapped,
    /// The recorder acknowledges a source's lines before they are durable. It is planted in the
    /// counts the process opens.
    ack_before_flush,
    /// A flush of a source's lines that fails is forgotten: the record keeps them as if the next
    /// flush covered them. It is planted in the scope the process opens.
    failed_flush_forgotten,
    /// After every start a checkpoint's line is written to `main`'s record naming a parent that
    /// is not the checkpoint `main` stands on.
    parent_rewritten,
    /// After every start the line of an import is written to `main`'s record twice.
    import_told_twice,
    /// Every start writes the first secret's value to a file it then removes, before it is open.
    value_written_at_start,
};

/// The check that catches each planted fault. Every property has a fault planted for it.
pub const caught_by: std.EnumArray(Planted, ?Property) = .init(.{
    .none = null,
    .layout_damaged = .opens_after_every_stop,
    .write_refused = .inputs_fail_only_by_fault,
    .state_broken = .state_holds_its_invariants,
    .nothing_flushed = .acknowledged_inputs_survive,
    .input_not_recorded = .record_catches_up,
    .record_damaged = .record_verifies,
    .head_unflushed = .record_verifies,
    .head_unflushed_after_failure = .record_verifies,
    .descriptor_leaked = .descriptors_closed,
    .vault_not_told = .secret_never_written,
    .label_from_value = .record_independent_of_secret,
    .unlabelled_catch_up = .record_independent_of_stops,
    .memory_only_vault = .vault_refills,
    .values_swapped = .value_is_its_own,
    .ack_before_flush = .acked_lines_durable,
    .failed_flush_forgotten = .source_outlives_failure,
    .parent_rewritten = .receipts_follow_lineage,
    .import_told_twice = .imports_recorded_once,
    .value_written_at_start = .secret_never_written,
});

comptime {
    @setEvalBranchQuota(10_000);
    for (std.enums.values(Property)) |property| {
        for (std.enums.values(Planted)) |p| {
            if (caught_by.get(p) == property) break;
        } else @compileError("no fault is planted for a property: " ++ @tagName(property));
    }
}

pub const Stats = struct {
    runs: u64 = 0,
    faults_struck: u64 = 0,
    actions: u64 = 0,
    inputs_acked: u64 = 0,
    starts: u64 = 0,
    stops_by_fault: u64 = 0,
    /// Times the engine went on after a failure under a source's line.
    sources_went_on: u64 = 0,
    crashes: u64 = 0,
    warm_restarts: u64 = 0,
    calls_refused: u64 = 0,
    saves: u64 = 0,
    segments_rotated: u64 = 0,
    scopes_verified: u64 = 0,
    secrets_redacted: u64 = 0,
    wall_jumps: u64 = 0,
    files_compared: u64 = 0,
    bytes_scanned: u64 = 0,
    /// Stops between an input's slot and its record lines.
    stops_before_lines: u64 = 0,
    /// Of those, stops before the lines of a register, of a program's word, and of a tick that
    /// expired a link.
    stops_before_register: u64 = 0,
    stops_before_observation: u64 = 0,
    stops_before_expiry: u64 = 0,
    /// Lines of the record held to those of a run with no stop.
    lines_compared: u64 = 0,
    /// Values found back in the vault after a start, each checked to be its secret's own.
    values_refilled: u64 = 0,
    /// Lines of a source the recorder acknowledged, and found in the record after a start.
    acked_lines_checked: u64 = 0,
    /// Receipts cut along their checkpoints' parents and compared with their first cut.
    receipts_compared: u64 = 0,
    /// Lines of imports found once each in their computer's record after a start.
    imports_checked: u64 = 0,
    /// Times `engine/` was lost, and put back.
    engines_lost: u64 = 0,
    engines_put_back: u64 = 0,

    fn add(dst: *Stats, src: *const Stats) void {
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(dst, name) += @field(src, name);
        }
    }
};

const data_path = "/data";

/// The values a history's secrets hold. The first holds bytes JSON escapes, and bytes whose
/// base64 differs between the standard and the URL-safe alphabet; the second is lowercase
/// letters and digits, so a name or a host can hold it and reach the vault's check rather than
/// validation. The second starts inside the first: its first `overlap` bytes end the first.
pub const Values = struct {
    first: []const u8,
    second: []const u8,
    overlap: usize,
};

pub const values_a: Values = .{ .first = "TOP\"SECRET\\a+/-_~~~???alpha9", .second = "alpha9tailpiece", .overlap = 6 };
pub const values_b: Values = .{ .first = "OMEGA\"x\\y+/-_~?~?~?~?~omega77z", .second = "omega77ztailpiecelonger", .overlap = 8 };

/// The name of the secret each value is given to.
const value_names = [_][]const u8{ "github", "npm" };

pub const Options = struct {
    seed: u64,
    values: Values = values_a,
    planted: Planted = .none,
    /// Inputs between two saves: small, so saves go to `state.a` and `state.b` in turn.
    save_every: u32 = 3,
    /// Segments small enough that every history rotates them.
    segment_size_max: u64 = 1024,
    /// The engine stops, as by a crash, right after the first slot of every input is flushed,
    /// before its record lines are written.
    stop_before_lines: bool = false,
    /// The driver answers each effect by the action and the effect alone, the same however many
    /// times the action is done again after a stop: a run with stops answers as one without.
    keyed_answers: bool = false,
    /// A fault planted in the check of receipts, to show it catches a receipt that leaves out
    /// the line saying the computer went back to a checkpoint. Never set but by its test.
    drop_restore_notice: bool = false,
    /// Optional caller-owned runtime buffers (`runtime.Buffers`) reused across simulated restarts.
    buffers: ?loop.runtime.Buffers = null,
    /// Optional thread-safe cache of immutable verified scope states shared across `sweep` workers.
    scope_cache: ?*ScopeCheckCache = null,
    /// Optional thread-safe set of the stopped states already checked, shared across `sweep` workers.
    finish_dedup: ?*FinishDedup = null,
    /// The scripted history `runScenario` and `sweep` run.
    history: []const Action = &scenario,
};

/// Thread-safe mutex wrapper over an arbitrary `Allocator` so `sweep` can safely share
/// `gpa`-backed dedup maps and caches even when a caller supplies a non-thread-safe allocator.
const SyncAllocator = struct {
    mu: sys.Mutex = .{},
    child: Allocator,

    fn allocator(self: *SyncAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SyncAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SyncAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SyncAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SyncAllocator = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// The stopped states the last start of a history was already checked from, shared by the workers
/// of a sweep. The first history to reach one takes it, and checks it for every other.
const FinishDedup = struct {
    const shards = 16;
    const Shard = struct {
        mu: sys.Mutex = .{},
        taken: std.AutoHashMapUnmanaged([16]u8, void) = .empty,
    };

    gpa: Allocator,
    shard_arr: [shards]Shard = @splat(.{}),

    fn init(gpa: Allocator) FinishDedup {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FinishDedup) void {
        for (&self.shard_arr) |*s| s.taken.deinit(self.gpa);
    }

    /// Whether the caller is the first to reach `h`, and so the one that checks it.
    fn take(self: *FinishDedup, h: [16]u8) bool {
        const s = &self.shard_arr[h[0] & (shards - 1)];
        s.mu.lock();
        defer s.mu.unlock();
        const gop = s.taken.getOrPut(self.gpa, h) catch return true;
        return !gop.found_existing;
    }
};

/// Shared sharded cache of verified and parsed record-scope summaries keyed by exact
/// `SimSys` directory content digests, keeping zero JSON DOM allocations after first check.
const ScopeCheckCache = struct {
    const shard_count = 64;

    const VerifyCached = struct {
        segments: u32,
    };

    const CountEntry = struct {
        id: u64,
        n: u64,
    };

    const ReceiptDigest = struct {
        checkpoint: u64,
        md_hash: u64,
    };

    const ScopeAnalysis = struct {
        counts: []const CountEntry,
        receipts: []const ReceiptDigest,
        import_told: []const u64,
        import_count: u64,
    };

    const Shard = struct {
        mu: sys.Mutex = .{},
        arena: std.heap.ArenaAllocator,
        verify_map: std.AutoHashMapUnmanaged([16]u8, VerifyCached) = .empty,
        analysis_map: std.AutoHashMapUnmanaged([16]u8, ScopeAnalysis) = .empty,
    };

    shards: [shard_count]Shard,

    fn init(gpa: Allocator) ScopeCheckCache {
        var out: ScopeCheckCache = undefined;
        for (&out.shards) |*s| {
            s.* = .{ .arena = .init(gpa) };
        }
        return out;
    }

    fn create(gpa: Allocator) error{OutOfMemory}!*ScopeCheckCache {
        const ptr = try gpa.create(ScopeCheckCache);
        for (&ptr.shards) |*s| {
            s.* = .{ .arena = .init(gpa) };
        }
        return ptr;
    }

    fn destroy(self: *ScopeCheckCache, gpa: Allocator) void {
        self.deinit();
        gpa.destroy(self);
    }

    fn deinit(self: *ScopeCheckCache) void {
        for (&self.shards) |*s| {
            s.arena.deinit();
        }
    }

    fn lookupVerify(self: *ScopeCheckCache, key: [16]u8) ?VerifyCached {
        const s = &self.shards[key[0] & (shard_count - 1)];
        s.mu.lock();
        defer s.mu.unlock();
        return s.verify_map.get(key);
    }

    fn storeVerify(self: *ScopeCheckCache, key: [16]u8, val: VerifyCached) void {
        const s = &self.shards[key[0] & (shard_count - 1)];
        s.mu.lock();
        defer s.mu.unlock();
        const a = s.arena.allocator();
        s.verify_map.put(a, key, val) catch {};
    }

    fn lookupAnalysis(self: *ScopeCheckCache, key: [16]u8) ?ScopeAnalysis {
        const s = &self.shards[key[0] & (shard_count - 1)];
        s.mu.lock();
        defer s.mu.unlock();
        return s.analysis_map.get(key);
    }

    fn storeAnalysis(self: *ScopeCheckCache, key: [16]u8, src: ScopeAnalysis) void {
        const s = &self.shards[key[0] & (shard_count - 1)];
        s.mu.lock();
        defer s.mu.unlock();
        if (s.analysis_map.contains(key)) return;
        const a = s.arena.allocator();
        const counts = a.dupe(CountEntry, src.counts) catch return;
        const receipts_sl = a.dupe(ReceiptDigest, src.receipts) catch return;
        const import_told = a.dupe(u64, src.import_told) catch return;
        s.analysis_map.put(a, key, .{
            .counts = counts,
            .receipts = receipts_sl,
            .import_told = import_told,
            .import_count = src.import_count,
        }) catch {};
    }
};

// ---------------------------------------------------------------------------------------------
// The world: the machine, the process, the caller and the driver
// ---------------------------------------------------------------------------------------------

/// The port inside `main` a plain link's sign-in sends the browser back to.
const callback_port: u16 = 3000;

/// The extension the engine holds, as `loop/server.zig` reads it from its registry: it allows a
/// host, reads it and holds every tool a model call to it turns on.
const extension_id = "loop-ext";
const extension_host = "api.github.com";
/// The digest of its manifest, as `extensions.inspect` shows it.
const extension_digest: [32]u8 = @splat(7);

/// What a history does next.
const Action = union(enum) {
    register,
    call: CallFn,
    /// The driver answers the effects under way: done, or failed when the seed says. It answers
    /// each with a chance of `answer_percent`, so an operation can stay under way.
    drive: Drive,
    /// A program inside `main` asks to open a URL that holds the secrets' values in every form.
    link_requested,
    /// A program inside `main` asks to open a URL that holds the first secret's value
    /// percent-encoded, as a library that puts it in a query writes it.
    link_requested_escaped,
    /// A program inside `main` asks to open a URL that holds no secret's value, with the browser
    /// sent back to `callback_port`: approving it opens that port.
    link_requested_plain,
    /// A second plain callback link on another port (`3001`) so two callback ports can be open at once.
    link_requested_plain_second,
    /// The program behind the first port the engine holds says it is done with.
    port_finished,
    /// The awake clock moves on, and the engine reads it.
    tick: u64,
    /// The wall clock is set, forward or back, as by the user or the network.
    wall: i64,
    save,
    /// The boundary of `main` writes its next line through a count of its own, and the
    /// recorder answers once it is durable.
    source_line,
    /// A program inside `main` asks to open a URL that holds every value the world ever gave,
    /// whether a secret of this history holds it or not.
    link_requested_any,
    /// A program inside `main` sends a request its helper holds for your answer; one time in
    /// three to a path that holds the first secret's value as it is, and one in three
    /// percent-encoded: the engine never takes those in.
    held_request,
    /// The helper of `main` spends the yes of the first line of its ask.
    yes_spent,
    /// The helper of `main` reports the ports a program in it listens on: one a pre-grant
    /// covers, on loopback only, and one it does not.
    listeners_reported,
    /// A driver reports what it built from the state as it is; nothing when null.
    observe: ObserveFn,
    /// The process stops, and `engine/` is lost: moved aside, as a backup would keep it. The
    /// next start makes a new history.
    lose_engine,
    /// The process stops, and the `engine/` moved aside is put back in place of the new one.
    put_back,
};

/// Builds a call from the state as it is; null when what it needs is not there.
const CallFn = *const fn (w: *World) ?api.MutationCall;
/// Builds what a driver reports from the state as it is; null when what it needs is not there.
const ObserveFn = *const fn (st: *const core.State) ?input.RawObservation;

/// How the driver answers the effects under way.
const Drive = struct {
    fail_percent: u8 = 0,
    answer_percent: u8 = 100,
    /// The answer to a stop, in place of the one chosen.
    stop: ?core.effects.DriverOutcome = null,
    /// Whether the opens and the closes of ports are answered, or left under way.
    opens: bool = true,
    closes: bool = true,
};

const Owner = struct { history: api.HistoryId, id: api.SecretId, value: usize };
const ReceiptKey = struct { history: u128, computer: u64, checkpoint: u64 };

/// The source the world plays: the boundary of `main`, one process across the engine's restarts.
const src_origin: recorder.counts.Origin = .{ .outside_fact = .boundary };
const src_process: u64 = 7;

const Failed = error{Stopped};

/// Per-worker caching allocator backed by `DebugAllocator`, avoiding repeated kernel
/// `mmap`/`munmap` cycles for simulation buffers while keeping full leak checking on `deinit()`,
/// O(1) exact size/alignment and double-free checks, and undefined-memory poisoning.
const PoolAllocator = struct {
    backing: Allocator,
    small_buckets: [small_count][small_cap][*]u8 = undefined,
    med_buckets: [med_count][med_cap][*]u8 = undefined,
    large_buckets: [large_count][large_cap][*]u8 = undefined,
    counts: [bucket_count]usize = @splat(0),

    const min_size: usize = 64;
    const max_size: usize = 16 << 20;
    const small_count: usize = 4; // 64 B .. 512 B (total incl. 32 B header)
    const med_count: usize = 8; // 1 KiB .. 128 KiB
    const large_count: usize = 7; // 256 KiB .. 16 MiB
    const bucket_count: usize = small_count + med_count + large_count;
    const small_cap: usize = 2048;
    const med_cap: usize = 256;
    const large_cap: usize = 32;
    const huge_cap: usize = 4; // 2 MiB .. 16 MiB
    const pool_align: std.mem.Alignment = .@"32";
    const header_size: usize = 32;
    const live_magic: u64 = 0x504f_4f4c_4c49_5645;
    const freed_magic: u64 = 0x504f_4f4c_4652_4545;

    const Header = struct {
        magic: u64,
        len: usize,
        alignment: u8,
        bucket: u8,
    };

    comptime {
        if (@sizeOf(Header) > header_size) @compileError("PoolAllocator.Header exceeds header_size");
    }

    fn init(backing: Allocator) PoolAllocator {
        return .{ .backing = backing };
    }

    fn createOnHeap(backing: Allocator) error{OutOfMemory}!*PoolAllocator {
        const p = try backing.create(PoolAllocator);
        p.backing = backing;
        p.counts = @splat(0);
        return p;
    }

    fn destroyOnHeap(self: *PoolAllocator) void {
        const backing = self.backing;
        self.deinit();
        backing.destroy(self);
    }

    fn capFor(b: usize) usize {
        if (b < small_count) return small_cap;
        if (b < small_count + med_count) return med_cap;
        if (b < small_count + med_count + 3) return large_cap; // 256 KiB .. 1 MiB
        return huge_cap; // 2 MiB .. 16 MiB
    }

    fn bucketSlice(self: *PoolAllocator, b: usize) [][*]u8 {
        if (b < small_count) return &self.small_buckets[b];
        if (b < small_count + med_count) return &self.med_buckets[b - small_count];
        return &self.large_buckets[b - small_count - med_count];
    }

    fn headerOf(user_ptr: [*]u8) *Header {
        const base: [*]u8 = user_ptr - header_size;
        return @ptrCast(@alignCast(base));
    }

    fn deinit(self: *PoolAllocator) void {
        for (0..bucket_count) |b| {
            const csize = min_size << @intCast(b);
            const slice = self.bucketSlice(b);
            for (slice[0..self.counts[b]]) |base| {
                self.backing.rawFree(base[0..csize], pool_align, @returnAddress());
            }
            self.counts[b] = 0;
        }
    }

    fn allocator(self: *PoolAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn bucketFor(len: usize, alignment: std.mem.Alignment) ?usize {
        if (len == 0 or len > max_size - header_size) return null;
        if (@backingInt(alignment) > @backingInt(pool_align)) return null;
        const clamped = @max(len + header_size, min_size);
        const ceil = std.math.ceilPowerOfTwoAssert(usize, clamped);
        return @ctz(ceil) - @ctz(min_size);
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        const b = bucketFor(len, alignment) orelse return self.backing.rawAlloc(len, alignment, ret_addr);
        const csize = min_size << @intCast(b);
        const base = if (self.counts[b] > 0) blk: {
            self.counts[b] -= 1;
            const reused = self.bucketSlice(b)[self.counts[b]];
            const hdr: *Header = @ptrCast(@alignCast(reused));
            std.debug.assert(hdr.magic == freed_magic);
            std.debug.assert(hdr.bucket == b);
            break :blk reused;
        } else (self.backing.rawAlloc(csize, pool_align, ret_addr) orelse return null);
        const hdr: *Header = @ptrCast(@alignCast(base));
        hdr.* = .{
            .magic = live_magic,
            .len = len,
            .alignment = @backingInt(alignment),
            .bucket = @intCast(b),
        };
        const user_ptr = base + header_size;
        return user_ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        const old_b = bucketFor(memory.len, alignment);
        const new_b = bucketFor(new_len, alignment);
        if (old_b) |ob| {
            const hdr = headerOf(memory.ptr);
            std.debug.assert(hdr.magic == live_magic);
            std.debug.assert(hdr.len == memory.len);
            std.debug.assert(hdr.alignment == @backingInt(alignment));
            std.debug.assert(hdr.bucket == ob);
            const nb = new_b orelse return false;
            if (ob != nb) return false;
            if (new_len < memory.len) {
                @memset(memory[new_len..], undefined);
            } else if (new_len > memory.len) {
                @memset(memory.ptr[memory.len..new_len], undefined);
            }
            hdr.len = new_len;
            return true;
        }
        if (new_b == null) {
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        const old_b = bucketFor(memory.len, alignment);
        const new_b = bucketFor(new_len, alignment);
        if (old_b) |ob| {
            const hdr = headerOf(memory.ptr);
            std.debug.assert(hdr.magic == live_magic);
            std.debug.assert(hdr.len == memory.len);
            std.debug.assert(hdr.alignment == @backingInt(alignment));
            std.debug.assert(hdr.bucket == ob);
            const nb = new_b orelse return null;
            if (ob != nb) return null;
            if (new_len < memory.len) {
                @memset(memory[new_len..], undefined);
            } else if (new_len > memory.len) {
                @memset(memory.ptr[memory.len..new_len], undefined);
            }
            hdr.len = new_len;
            return memory.ptr;
        }
        if (new_b == null) {
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PoolAllocator = @ptrCast(@alignCast(ctx));
        const b = bucketFor(memory.len, alignment) orelse {
            self.backing.rawFree(memory, alignment, ret_addr);
            return;
        };
        const base: [*]u8 = memory.ptr - header_size;
        const hdr: *Header = @ptrCast(@alignCast(base));
        std.debug.assert(hdr.magic == live_magic);
        std.debug.assert(hdr.len == memory.len);
        std.debug.assert(hdr.alignment == @backingInt(alignment));
        std.debug.assert(hdr.bucket == b);
        hdr.magic = freed_magic;
        const slice = self.bucketSlice(b);
        if (self.counts[b] < capFor(b)) {
            slice[self.counts[b]] = base;
            self.counts[b] += 1;
            return;
        }
        const csize = min_size << @intCast(b);
        self.backing.rawFree(base[0..csize], pool_align, ret_addr);
    }
};

/// Worker-owned reusable `recorder.Scratch` for `RuntimeSnap.restore`. `Recording.close()`
/// still wipes `line` and poisons both `line` and `filter_bytes` via `std.mem.Allocator.free`,
/// while the backing buffers stay allocated across thousands of Stage-1 restores without repeating
/// a second 5 MiB `memset` on every `Scratch.init`.
const WorkerScratch = struct {
    scratch: *recorder.Scratch,
    line: []u8,
    filter_bytes: []u8,
    in_use: bool = false,

    const line_len = recorder.segment.line_size_max + 1;
    const filter_len = 4 * recorder.segment.line_size_max;

    fn init(gpa: Allocator) error{OutOfMemory}!*WorkerScratch {
        const self = try gpa.create(WorkerScratch);
        errdefer gpa.destroy(self);
        const scratch = try gpa.create(recorder.Scratch);
        errdefer gpa.destroy(scratch);
        const line = try gpa.alloc(u8, line_len);
        errdefer gpa.free(line);
        const filter_bytes = try gpa.alloc(u8, filter_len);
        self.* = .{
            .scratch = scratch,
            .line = line,
            .filter_bytes = filter_bytes,
            .in_use = false,
        };
        return self;
    }

    fn deinit(self: *WorkerScratch, gpa: Allocator) void {
        std.debug.assert(!self.in_use);
        gpa.free(self.filter_bytes);
        gpa.free(self.line);
        gpa.destroy(self.scratch);
        gpa.destroy(self);
    }

    const vtable: Allocator.VTable = .{
        .alloc = noopAlloc,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = noopFree,
    };

    fn noopAlloc(_: *anyopaque, _: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        unreachable;
    }

    fn noopFree(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *WorkerScratch = @ptrCast(@alignCast(ctx));
        if (memory.ptr == @as([*]u8, @ptrCast(self.scratch))) {
            std.debug.assert(self.in_use);
            self.in_use = false;
        }
    }

    fn acquire(self: *WorkerScratch) *recorder.Scratch {
        std.debug.assert(!self.in_use);
        self.in_use = true;
        self.scratch.* = .{
            .gpa = .{ .ptr = self, .vtable = &vtable },
            .line = self.line,
            .filter_bytes = self.filter_bytes,
            .fba = .init(self.filter_bytes),
        };
        return self.scratch;
    }
};

/// Single-pass Wu-Manber multi-pattern secret scanner for all forms of active secret values.
const SecretMatcher = struct {
    const max_needles = 64;
    const table_size = 4096;

    needles: [max_needles][]const u8 = undefined,
    count: usize = 0,
    min_len: usize = std.math.maxInt(usize),
    use_wu_manber: bool = false,
    shift: [table_size]u8 = undefined,
    mask: [table_size]u64 = undefined,

    inline fn hash2(a: u8, b: u8) u12 {
        return (@as(u12, a) << 4) ^ @as(u12, b);
    }

    fn initFromNeedles(m: *SecretMatcher, needles: []const []const u8) void {
        m.count = 0;
        m.min_len = std.math.maxInt(usize);
        m.use_wu_manber = false;
        std.debug.assert(needles.len <= max_needles);
        for (needles) |form| {
            m.needles[m.count] = form;
            m.count += 1;
            if (form.len < m.min_len) m.min_len = form.len;
        }
        m.buildTable();
    }

    fn initFromForms(m: *SecretMatcher, slices_list: []const []const []u8, active: []const bool) void {
        m.count = 0;
        m.min_len = std.math.maxInt(usize);
        m.use_wu_manber = false;
        for (slices_list, active) |forms_slice, on| {
            if (!on) continue;
            for (forms_slice) |form| {
                std.debug.assert(m.count < max_needles);
                m.needles[m.count] = form;
                m.count += 1;
                if (form.len < m.min_len) m.min_len = form.len;
            }
        }
        m.buildTable();
    }

    fn buildTable(m: *SecretMatcher) void {
        if (m.count == 0 or m.min_len < 2) return;
        m.use_wu_manber = true;
        const cap_shift: usize = @min(m.min_len - 1, 255);
        const eff_m: usize = cap_shift + 1;
        @memset(&m.shift, @intCast(cap_shift));
        @memset(&m.mask, 0);
        for (m.needles[0..m.count], 0..) |p, idx| {
            const bit: u64 = @as(u64, 1) << @intCast(idx);
            var j: usize = 0;
            while (j < eff_m - 1) : (j += 1) {
                const h = hash2(p[j], p[j + 1]);
                const dist: u8 = @intCast((eff_m - 2) - j);
                if (dist < m.shift[h]) m.shift[h] = dist;
            }
            const end_h = hash2(p[eff_m - 2], p[eff_m - 1]);
            m.shift[end_h] = 0;
            m.mask[end_h] |= bit;
        }
    }

    fn findFirst(self: *const SecretMatcher, bytes: []const u8) ?[]const u8 {
        if (self.count == 0) return null;
        if (!self.use_wu_manber) {
            for (self.needles[0..self.count]) |needle| {
                if (std.mem.indexOf(u8, bytes, needle) != null) return needle;
            }
            return null;
        }
        const cap_shift: usize = @min(self.min_len - 1, 255);
        const eff_m: usize = cap_shift + 1;
        if (bytes.len < eff_m) return null;
        var pos: usize = eff_m - 1;
        while (pos < bytes.len) {
            const h = hash2(bytes[pos - 1], bytes[pos]);
            const s = self.shift[h];
            if (s != 0) {
                pos += s;
                continue;
            }
            const start = pos - (eff_m - 1);
            var bits = self.mask[h];
            while (bits != 0) {
                const idx = @ctz(bits);
                bits &= bits - 1;
                const needle = self.needles[idx];
                if (start + needle.len <= bytes.len and std.mem.eql(u8, bytes[start .. start + needle.len], needle)) {
                    return needle;
                }
            }
            pos += 1;
        }
        return null;
    }
};

pub const World = struct {
    gpa: Allocator,
    machine: *SimSys,
    opts: Options,
    /// The machine as the process is given it: the simulated one, or a lying one for a plant.
    ops: sys.Sys,
    lying: sys.Sys.VTable,
    proc: ?*Runtime = null,
    rng: std.Random.DefaultPrng,
    stats: Stats = .{},
    violation: ?Violation = null,
    step: u64 = 0,
    /// The first effect a drive does not answer: those issued since it began. A drive sent again
    /// after a stop answers what the first try would have, never the next step of an operation
    /// one of its answers moved on.
    drive_limit: u64 = std.math.maxInt(u64),
    /// Calls the harness made through the machine while it checked what the process left, not
    /// the process's own.
    harness_calls: u64 = 0,
    /// A call's body, before the runtime seals it.
    body: *[api.body_size_max]u8,
    owns_body: bool = true,

    /// The history the caller and the model follow, and the state's digest after each input of
    /// it: `digests.items[n]` after input `n`.
    history: ?api.HistoryId = null,
    digests: std.ArrayList([32]u8) = .empty,
    /// The last input whose caller was answered, or whose events and effects left.
    acked: u64 = 0,
    /// The inputs the process applied in memory, acknowledged or not.
    applied: u64 = 0,
    /// The answer to the call in flight.
    answered: ?Answer = null,
    /// The value the `secrets.add` in flight carries, an index into `value_names`, and the
    /// largest secret id before the call: a call that adds no secret gives no value.
    adding: ?usize = null,
    secret_before: u64 = 0,
    /// Which values the process was given, by `value_names`, in any history and across stops:
    /// a write holding one is a leak, while its secret exists and after it is deleted, as its
    /// tombstone, and in a history that never had it, as an orphan (`secret-values-v2`).
    given: [value_names.len]bool = @splat(false),
    /// The value each secret was added with, by its history and number.
    owners: std.ArrayList(Owner) = .empty,
    /// The Keychain, kept across stops as the Mac's is.
    kc: keychain.Memory,
    kc_iface: keychain.Keychain = undefined,
    /// The boundary of `main`, as a source of the recorder: the count it writes in, the last
    /// number it sent and the last number the recorder acknowledged. It says hello again after
    /// every start of the engine.
    src_count: ?u64 = null,
    src_sent: u64 = 0,
    src_acked: u64 = 0,
    src_hello_owed: bool = true,
    /// A process went on after a failure under a source's line, since the data last opened.
    went_on: bool = false,
    /// A call of the machine failed since the history began.
    call_failed: bool = false,
    /// A hash of each receipt the first time it was cut, by history, computer and checkpoint.
    receipts_seen: std.AutoHashMapUnmanaged(ReceiptKey, u64) = .empty,
    /// The driver's catalog of the history moved aside by `lose_engine`.
    made_aside: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The stopped state `finish` made its last start from, when it looked it up in `finish_dedup`.
    finished_from: ?[16]u8 = null,
    /// Every form of each value the vault looks for.
    forms: [value_names.len][]const []u8,
    owns_forms: bool = true,
    shared_matchers: ?*const [4]SecretMatcher = null,
    own_matcher: ?*SecretMatcher = null,
    own_matcher_mask: u2 = 0,

    session: ?u64 = null,
    next_number: u64 = 1,
    /// The checkpoints the driver made, by number: its catalog on disk, kept across restarts.
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// A world on `machine`. It sees the machine's writes once `watch` is called on it, in the
    /// place it stays.
    pub fn init(gpa: Allocator, machine: *SimSys, opts: Options) !World {
        var w: World = .{
            .gpa = gpa,
            .machine = machine,
            .opts = opts,
            .ops = machine.ops(),
            .lying = undefined,
            .rng = .init(opts.seed ^ 0x5eed_10_0b),
            .body = try gpa.create([api.body_size_max]u8),
            .forms = undefined,
            .kc = .init(gpa),
        };
        errdefer gpa.destroy(w.body);
        w.forms[0] = try forms(gpa, opts.values.first);
        errdefer freeForms(gpa, w.forms[0]);
        w.forms[1] = try forms(gpa, opts.values.second);
        w.lying = w.ops.vtable.*;
        switch (opts.planted) {
            .nothing_flushed => {
                w.lying.flush = noFlush;
                w.lying.flushDir = noFlushDir;
                w.lying.handOver = null;
            },
            .write_refused => w.lying.pwriteAll = refusedWrite,
            .none, .layout_damaged, .state_broken, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => {},
        }
        return w;
    }

    /// Gives the process the machine, lying as the plant says, and shows the world every write
    /// the machine is asked for. The world must stay in place.
    pub fn watch(w: *World) void {
        w.ops = .{ .ctx = w.machine, .vtable = &w.lying };
        w.machine.write_hook = .{ .ctx = w, .see = seeWrite };
    }

    pub fn deinit(w: *World) void {
        if (w.proc) |p| w.closeProcess(p, .crash);
        w.proc = null;
        w.machine.write_hook = null;
        w.digests.deinit(w.gpa);
        w.made.deinit(w.gpa);
        w.made_aside.deinit(w.gpa);
        w.owners.deinit(w.gpa);
        w.receipts_seen.deinit(w.gpa);
        w.kc.deinit();
        if (w.own_matcher) |m| w.gpa.destroy(m);
        if (w.owns_forms) for (w.forms) |f| freeForms(w.gpa, f);
        if (w.owns_body) w.gpa.destroy(w.body);
    }

    fn noFlush(_: *anyopaque, _: sys.Fd) sys.WriteError!void {}
    fn noFlushDir(_: *anyopaque, _: [:0]const u8) sys.WriteError!void {}
    fn refusedWrite(_: *anyopaque, _: sys.Fd, _: []const u8, _: u64) sys.WriteError!void {
        return error.WriteFailed;
    }

    fn fail(w: *World, property: Property, comptime fmt: []const u8, args: anytype) void {
        if (w.violation != null) return;
        var v: Violation = .{ .property = property, .step = w.step };
        const written = std.fmt.bufPrint(&v.detail, fmt, args) catch v.detail[0..];
        v.detail_len = written.len;
        w.violation = v;
    }

    /// The process was given value `i` with the secret `id`, which `st` holds: the value is to
    /// be kept out of every write from now on, and is the one the vault holds for `id`.
    fn holdValue(w: *World, st: *const core.State, i: usize, id: api.SecretId) void {
        w.given[i] = true;
        // A number an add took that never became durable is given again: the add that holds it
        // now is its owner.
        for (w.owners.items) |*o| if (o.history == st.history and o.id == id) {
            o.value = i;
            return;
        };
        w.owners.append(w.gpa, .{ .history = st.history, .id = id, .value = i }) catch @panic("out of memory");
    }

    /// The value `id` of history `h` was added with, by `value_names`.
    fn ownerOf(w: *const World, h: api.HistoryId, id: api.SecretId) ?usize {
        for (w.owners.items) |o| if (o.history == h and o.id == id) return o.value;
        return null;
    }

    fn valueOf(w: *const World, i: usize) []const u8 {
        return if (i == 0) w.opts.values.first else w.opts.values.second;
    }

    fn givenMask(given: [value_names.len]bool) u2 {
        return @as(u2, @intFromBool(given[0])) | (@as(u2, @intFromBool(given[1])) << 1);
    }

    fn activeMatcher(w: *World) ?*const SecretMatcher {
        const mask = givenMask(w.given);
        if (w.shared_matchers) |shared| return &shared[mask];
        const m = w.own_matcher orelse blk: {
            const created = w.gpa.create(SecretMatcher) catch return null;
            w.own_matcher = created;
            w.own_matcher_mask = 0;
            break :blk created;
        };
        if (w.own_matcher_mask != mask) {
            m.initFromForms(&w.forms, &w.given);
            w.own_matcher_mask = mask;
        }
        return m;
    }

    /// Every write the process asks the machine for, from the first of its start, which replays the
    /// store and mends the record: none may hold a value it was given, while a secret it was given
    /// for exists.
    fn seeWrite(ctx: *anyopaque, bytes: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        const given_count: u64 = @as(u64, @intFromBool(w.given[0])) + @as(u64, @intFromBool(w.given[1]));
        if (given_count == 0) return;
        w.stats.bytes_scanned += bytes.len * given_count;
        const maybe_match = if (w.activeMatcher()) |matcher| matcher.findFirst(bytes) != null else true;
        if (maybe_match) {
            for (value_names, w.given, w.forms) |name, given, value_forms| {
                if (!given) continue;
                for (value_forms) |form| {
                    if (std.mem.indexOf(u8, bytes, form) != null) {
                        w.fail(.secret_never_written, "a write holds a form of the value of {s}: {s}", .{ name, form });
                    }
                }
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Starting and stopping
    // -----------------------------------------------------------------------------------------

    fn openProcess(w: *World) !*Runtime {
        const p = try w.gpa.create(Runtime);
        errdefer w.gpa.destroy(p);
        const unlabelled = switch (w.opts.planted) {
            .unlabelled_catch_up => true,
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .memory_only_vault, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => false,
        };
        w.kc_iface = w.kc.keychain();
        const kc: ?*const keychain.Keychain = switch (w.opts.planted) {
            .memory_only_vault => null,
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => &w.kc_iface,
        };
        // The values swapped under the secrets' names are taken only by an engine that trusts the
        // items' own digests alone: the core's keeps them out.
        const item_digest_only = switch (w.opts.planted) {
            .values_swapped => true,
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => false,
        };
        if (w.opts.planted == .value_written_at_start and w.given[0]) {
            const held = w.holdFault();
            defer w.releaseFault(held);
            const path = data_path ++ "/start.tmp";
            const fd = w.ops.open(path, .read_write_create) catch @panic("the plant's file does not open");
            w.ops.writeAll(fd, w.opts.values.first) catch @panic("the plant's file is not written");
            w.ops.close(fd);
            w.ops.unlink(path) catch @panic("the plant's file is not removed");
        }
        try p.open(w.gpa, &w.ops, .{ .data = data_path, .save_every = w.opts.save_every, .segment_size_max = w.opts.segment_size_max, .unlabelled_catch_up = unlabelled, .item_digest_only = item_digest_only, .keychain = kc, .buffers = w.opts.buffers });
        return p;
    }

    /// Moves what the running process counted into the world's counts.
    fn takeCounts(w: *World, p: *Runtime) void {
        w.stats.saves += p.stats.saves;
        w.stats.secrets_redacted += p.stats.dropped;
        p.stats.saves = 0;
        p.stats.dropped = 0;
    }

    fn closeProcess(w: *World, p: *Runtime, how: enum { clean, crash }) void {
        w.takeCounts(p);
        switch (how) {
            .clean => p.close(.clean),
            .crash => p.close(.crash),
        }
        w.gpa.destroy(p);
        // The source says hello to the next process.
        w.src_hello_owed = true;
    }

    /// Starts the process, after a stop or for the first time, and checks what it found. A
    /// start a fault stops is stopped as any other, and tried again; one that fails with no
    /// fault left is a violation.
    fn ensureStarted(w: *World) Failed!*Runtime {
        var tries: usize = 0;
        while (w.proc == null) : (tries += 1) {
            if (tries == 4) {
                w.fail(.opens_after_every_stop, "the data does not open after {d} tries", .{tries});
                return error.Stopped;
            }
            w.machine.struck = false;
            const p = w.openProcess() catch |err| {
                if (!w.machine.struck) {
                    w.fail(if (w.went_on and err == error.Damaged) .source_outlives_failure else .opens_after_every_stop, "the start failed with {t}, and no fault struck", .{err});
                    return error.Stopped;
                }
                w.stats.stops_by_fault += 1;
                w.call_failed = true;
                w.afterStop();
                continue;
            };
            w.proc = p;
            w.stats.starts += 1;
            w.plantAfterStart(p);
            w.checkStart(p);
            w.went_on = false;
        }
        return w.proc.?;
    }

    /// The process stopped by a fault: what it held is closed, the machine starts again if it
    /// crashed, and nothing the process opened stays open.
    fn afterStop(w: *World) void {
        w.afterStopWithGate(null);
    }

    fn afterStopWithGate(w: *World, pre_gate: ?*PreStartGate) void {
        if (w.proc) |p| w.closeProcess(p, .crash);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        } else {
            w.stats.warm_restarts += 1;
        }
        if (w.machine.openFds() != 0) w.fail(.descriptors_closed, "{d} descriptors open after the process stopped", .{w.machine.openFds()});
        w.applied = w.acked;
        if (pre_gate) |gate| {
            if (w.opts.planted == .values_swapped) {
                if (gate.pre_plant_kc) |*old| old.deinit();
                gate.pre_plant_kc = w.kc.clone(w.gpa) catch null;
            }
        }
        w.plantAfterStop();
    }

    /// Stops the machine between two calls, as `how` says.
    fn crash(w: *World, how: sim_sys.Crash) void {
        w.machine.crashAs(how);
        w.afterStop();
    }

    /// The fault, held aside while the simulator checks what the process left, so that it strikes
    /// only the process's own calls: still its `at`-th one.
    const Held = struct {
        fault: ?sim_sys.Fault,
        calls: u64,
        op_calls: std.EnumArray(sim_sys.Op, u64),
        trace_ops: ?*std.ArrayList(sim_sys.CallMeta),
    };

    fn holdFault(w: *World) Held {
        const held: Held = .{
            .fault = w.machine.fault,
            .calls = w.machine.calls,
            .op_calls = w.machine.op_calls,
            .trace_ops = w.machine.trace_ops,
        };
        w.machine.fault = null;
        w.machine.trace_ops = null;
        return held;
    }

    fn releaseFault(w: *World, held: Held) void {
        w.machine.trace_ops = held.trace_ops;
        w.harness_calls += w.machine.calls - held.calls;
        var f = held.fault orelse return;
        f.at += if (f.op) |op| w.machine.op_calls.get(op) - held.op_calls.get(op) else w.machine.calls - held.calls;
        w.machine.fault = f;
    }

    const ScopeLinesCache = struct {
        arena: std.heap.ArenaAllocator,
        entries: std.AutoHashMapUnmanaged(u64, []const receipts.Line) = .empty,
        analyses: std.AutoHashMapUnmanaged(u64, ScopeCheckCache.ScopeAnalysis) = .empty,

        fn init(gpa: Allocator) ScopeLinesCache {
            return .{ .arena = .init(gpa) };
        }

        fn deinit(c: *ScopeLinesCache) void {
            c.arena.deinit();
        }

        fn get(c: *ScopeLinesCache, w: *World, h: api.HistoryId, computer: u64) ![]const receipts.Line {
            if (c.entries.get(computer)) |cached| return cached;
            const lines = try w.scopeLines(c.arena.allocator(), h, computer);
            try c.entries.put(c.arena.allocator(), computer, lines);
            return lines;
        }

        fn getAnalysis(c: *ScopeLinesCache, w: *World, h: api.HistoryId, computer: u64) ?ScopeCheckCache.ScopeAnalysis {
            if (c.analyses.get(computer)) |cached| return cached;
            // Never bypass `SimSys` calls through the shared cache while a fault or call tracer
            // is armed: doing so would make call counts and fault striking depend on cache state.
            if (w.machine.fault != null or w.machine.trace_ops != null) return null;
            const sc = w.opts.scope_cache orelse return null;
            var buf: sys.PathBuf = undefined;
            const dir = sys.pathZ(&buf, "{s}/record/h{x:0>32}/c{d}", .{ data_path, @backingInt(h), computer }) catch return null;
            const dir_h = w.machine.dirContentHash(dir) orelse return null;
            var kh: sim_sys.StateHasher = .{};
            kh.update(&dir_h);
            kh.int(computer);
            kh.int(@backingInt(h));
            kh.int(@as(u8, @intFromBool(w.opts.drop_restore_notice)));
            const key = kh.final();
            if (sc.lookupAnalysis(key)) |hit| {
                c.analyses.put(c.arena.allocator(), computer, hit) catch {};
                return hit;
            }
            var tmp_state: std.heap.ArenaAllocator = .init(w.gpa);
            defer tmp_state.deinit();
            const tmp = tmp_state.allocator();
            const lines = w.scopeLines(tmp, h, computer) catch return null;
            var counts_list: std.ArrayList(ScopeCheckCache.CountEntry) = .empty;
            appendCountEntries(tmp, lines, &counts_list) catch return null;
            var receipts_list: std.ArrayList(ScopeCheckCache.ReceiptDigest) = .empty;
            if (!inspectScopeLineage(null, tmp, computer, lines, w.opts.drop_restore_notice, &receipts_list)) return null;
            var told_list: std.ArrayList(u64) = .empty;
            const told_res = analyzeImportsLines(tmp, lines, &.{}, &told_list) catch return null;
            const whole_n = switch (told_res) {
                .whole => |wn| wn,
                .broken => return null,
            };
            const val: ScopeCheckCache.ScopeAnalysis = .{
                .counts = counts_list.items,
                .receipts = receipts_list.items,
                .import_told = told_list.items,
                .import_count = whole_n,
            };
            sc.storeAnalysis(key, val);
            const stored = sc.lookupAnalysis(key) orelse return null;
            c.analyses.put(c.arena.allocator(), computer, stored) catch {};
            return stored;
        }
    };

    /// With no computer paused for its disk, the build before opens the directory: it refuses one
    /// where a saved file or any slot of the log is of a format it does not read (`OldOpens`).
    fn checkBuildBefore(w: *World) void {
        for ([_][]const u8{ "/data/engine/state.a", "/data/engine/state.b" }) |path| {
            const bytes = w.machine.contents(path) orelse continue;
            const format = core.codec.savedFormat(bytes);
            if (format > core.codec.state_format_uncaused) return w.fail(.opens_after_every_stop, "{s} is of format {d}, with no computer paused for its disk", .{ path, format });
        }
        const log = w.machine.contents("/data/engine/log") orelse return;
        const size = core.limits.log_slot_size;
        var at: usize = 0;
        while (at < log.len) : (at += size) {
            const slot = core.codec.decodeSlotHeader(log[at..@min(log.len, at + size)]) catch continue;
            if (slot.format_version > core.codec.slot_format_plain) return w.fail(.opens_after_every_stop, "slot {d} of the log is of format {d}, with no computer paused for its disk", .{ at / size, slot.format_version });
        }
    }

    /// What every start must find.
    fn checkStart(w: *World, p: *Runtime) void {
        const held = w.holdFault();
        defer w.releaseFault(held);
        const st = p.state();
        st.check() catch |err| w.fail(.state_holds_its_invariants, "the state the store opened breaks {t}", .{err});
        // The inputs acknowledged, and at most the one in flight.
        const n = st.last_input;
        if (w.history) |h| {
            if (st.history != h) {
                if (w.acked != 0) w.fail(.acknowledged_inputs_survive, "a new history after {d} inputs were acknowledged", .{w.acked});
                w.resetModel(st);
            } else if (n < w.acked or n > w.acked + 1) {
                w.fail(.acknowledged_inputs_survive, "{d} inputs found, {d} acknowledged", .{ n, w.acked });
            } else if (n < w.digests.items.len) {
                if (!std.mem.eql(u8, &w.digests.items[n], &core.codec.keptDigest(st))) {
                    w.fail(.acknowledged_inputs_survive, "the state after input {d} differs from the one its inputs make", .{n});
                }
                w.digests.shrinkRetainingCapacity(n + 1);
            } else {
                w.fail(.acknowledged_inputs_survive, "input {d} found, never applied", .{n});
            }
        } else w.resetModel(st);
        w.acked = n;
        w.applied = n;
        if (core.codec.formatOf(st) == core.codec.state_format_uncaused) w.checkBuildBefore();
        // The record holds every event of the ring, and reads whole.
        if (p.recording.engine_scope.last_engine_event != st.ring.last) {
            w.fail(.record_catches_up, "the record holds event {d}, the ring {d}", .{ p.recording.engine_scope.last_engine_event, st.ring.last });
        }
        var lines_cache: ScopeLinesCache = .init(w.gpa);
        defer lines_cache.deinit();
        w.verifyRecord(p);
        w.checkVault(p);
        w.checkAckedLines(p, &lines_cache);
        w.checkLineage(p, &lines_cache);
        w.checkImports(p, &lines_cache);
    }

    /// In every computer's record: each import whose end is there is told by exactly one line,
    /// none of an import still under way, and each told done carries its summary.
    fn checkImports(w: *World, p: *Runtime, cache: *ScopeLinesCache) void {
        const st = p.state();
        const arena = cache.arena.allocator();
        var under_way: std.ArrayList(u64) = .empty;
        for (st.operations.constSlice()) |*op| switch (op.work) {
            .import_files => under_way.append(arena, @backingInt(op.id)) catch @panic("out of memory"),
            else => {},
        };
        var id: u64 = 1;
        while (id < st.next.computer) : (id += 1) {
            if (cache.getAnalysis(w, st.history, id)) |cached| {
                for (cached.import_told) |op| {
                    if (std.mem.indexOfScalar(u64, under_way.items, op) != null) {
                        w.fail(.imports_recorded_once, "in the record of computer {d}, operation {d}: the import is told while it is under way", .{ id, op });
                        return;
                    }
                }
                w.stats.imports_checked += cached.import_count;
                continue;
            }
            const lines = cache.get(w, st.history, id) catch |err| {
                w.fail(.imports_recorded_once, "the record of computer {d} does not read: {t}", .{ id, err });
                return;
            };
            const told = importsTold(arena, lines, under_way.items) catch @panic("out of memory");
            switch (told) {
                .whole => |n| w.stats.imports_checked += n,
                .broken => |b| {
                    w.fail(.imports_recorded_once, "in the record of computer {d}, operation {d}: {s}", .{ id, b.op, b.why });
                    return;
                },
            }
        }
    }

    /// The plant `import_told_twice`: the line of an import, written to `main`'s record as the
    /// engine writes one, at the scope's last event.
    fn writeImportLine(w: *World, p: *Runtime) void {
        const main_id = computerNamed(p.state(), "main") orelse return;
        const scope = p.recording.scopeFor(@backingInt(main_id)) catch return;
        const Fields = struct {
            pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
                try jw.objectField("computer_id");
                try jw.write(@as(u64, 1));
                try jw.objectField("op");
                try jw.write(@as(u64, 9_999));
            }
        };
        const now = w.ops.wallNs() catch return;
        const source: recorder.Source = .{ .engine_event = .{ .seq = scope.last_engine_event, .history = @backingInt(p.state().history) } };
        scope.append(@max(now, scope.last_time_ns orelse now), "files_imported", source, Fields{}) catch return;
        scope.commit() catch return;
    }

    /// Every secret of the state has its value back, and it is its own.
    fn checkVault(w: *World, p: *Runtime) void {
        const st = p.state();
        for (st.secrets.constSlice()) |*sec| {
            const i = w.ownerOf(st.history, sec.id) orelse continue;
            const got = p.vault.value(sec.id) orelse {
                w.fail(.vault_refills, "secret {d} has no value after a start", .{@backingInt(sec.id)});
                return;
            };
            if (!std.mem.eql(u8, got, w.valueOf(i))) {
                w.fail(.value_is_its_own, "secret {d} holds the value of {s}, added with that of {s}", .{ @backingInt(sec.id), value_names[1 - i], value_names[i] });
                return;
            }
            w.stats.values_refilled += 1;
        }
    }

    /// The lines of `computer`'s record in this history, read through the machine.
    fn scopeLines(w: *World, arena: Allocator, h: api.HistoryId, computer: u64) ![]receipts.Line {
        var buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&buf, "{s}/record/h{x:0>32}/c{d}", .{ data_path, @backingInt(h), computer });
        if (!w.machine.exists(dir)) return &.{};
        var out: std.ArrayList(u8) = .empty;
        const ops = w.machine.ops();
        _ = try recorder.queryWithSys(arena, &ops, dir, computer, .{}, &out);
        return receipts.parseLines(arena, out.items);
    }

    /// Every number the recorder acknowledged to the source is a line of its count in `main`'s
    /// record.
    fn checkAckedLines(w: *World, p: *Runtime, cache: *ScopeLinesCache) void {
        const count = w.src_count orelse return;
        if (w.src_acked == 0) return;
        const main_id = computerNamed(p.state(), "main") orelse return;
        var held: std.DynamicBitSetUnmanaged = std.DynamicBitSetUnmanaged.initEmpty(cache.arena.allocator(), w.src_acked + 1) catch @panic("out of memory");
        if (cache.getAnalysis(w, p.state().history, @backingInt(main_id))) |cached| {
            for (cached.counts) |ce| {
                if (ce.id != count) continue;
                if (ce.n <= w.src_acked) held.set(ce.n);
            }
        } else {
            const lines = cache.get(w, p.state().history, @backingInt(main_id)) catch |err| {
                w.fail(.acked_lines_durable, "the record of main does not read: {t}", .{err});
                return;
            };
            var counts_list: std.ArrayList(ScopeCheckCache.CountEntry) = .empty;
            appendCountEntries(cache.arena.allocator(), lines, &counts_list) catch @panic("out of memory");
            for (counts_list.items) |ce| {
                if (ce.id != count) continue;
                if (ce.n <= w.src_acked) held.set(ce.n);
            }
        }
        var n: u64 = 1;
        while (n <= w.src_acked) : (n += 1) {
            if (!held.isSet(n)) {
                w.fail(if (w.went_on) .source_outlives_failure else .acked_lines_durable, "line {d} of count {d} was acknowledged and is not in the record", .{ n, count });
                return;
            }
            w.stats.acked_lines_checked += 1;
        }
    }

    fn appendCountEntries(
        arena: Allocator,
        lines: []const receipts.Line,
        out: *std.ArrayList(ScopeCheckCache.CountEntry),
    ) Allocator.Error!void {
        for (lines) |*l| {
            const c = switch (l.object.get("count") orelse continue) {
                .object => |o| o,
                else => continue,
            };
            const cid = receipts.intField(c, "id") orelse continue;
            const n = receipts.intField(c, "n") orelse continue;
            try out.append(arena, .{ .id = cid, .n = n });
        }
    }

    fn inspectScopeLineage(
        w: ?*World,
        arena: Allocator,
        id: u64,
        lines: []const receipts.Line,
        drop_restore_notice: bool,
        out_receipts: *std.ArrayList(ScopeCheckCache.ReceiptDigest),
    ) bool {
        // The model: the lines each checkpoint taken holds as its own, read in the order the
        // record holds them, whatever parent its line names. A checkpoint holds the lines
        // since the checkpoint before it, or since the line that says the computer went back,
        // with that line. The lines of a source's count are cut by numbers, and left out.
        var head: ?u64 = null;
        var stretch: std.ArrayList(u64) = .empty;
        var own: std.AutoHashMapUnmanaged(u64, []const u64) = .empty;
        for (lines) |*l| {
            const is_cp = receipts.fromEngine(l) and std.mem.eql(u8, l.kind, "computer_checkpoint");
            const cp = if (is_cp) receipts.intField(l.object, "checkpoint") else null;
            if (cp == null) {
                if (receipts.countedOf(l) == null) stretch.append(arena, l.seq) catch @panic("out of memory");
                continue;
            }
            const taken = if (l.object.get("taken")) |v| v == .bool and v.bool else false;
            if (!taken) {
                head = cp;
                stretch.clearRetainingCapacity();
                stretch.append(arena, l.seq) catch @panic("out of memory");
                continue;
            }
            // Once the computer stands on a checkpoint, the next names it as its parent.
            if (head) |h| {
                const named: ?u64 = if (l.object.get("parent")) |v| switch (v) {
                    .integer => |n| @intCast(n),
                    else => null,
                } else null;
                if (named != h) {
                    if (w) |world| world.fail(.receipts_follow_lineage, "checkpoint {d} of computer {d} names {?d} as its parent, and the computer stood on {d}", .{ cp.?, id, named, h });
                    return false;
                }
            }
            stretch.append(arena, l.seq) catch @panic("out of memory");
            own.put(arena, cp.?, stretch.toOwnedSlice(arena) catch @panic("out of memory")) catch @panic("out of memory");
            head = cp;
        }
        const causal = receipts.causalMarks(arena, lines) catch {
            if (w) |world| world.fail(.receipts_follow_lineage, "the checkpoints of computer {d} do not read", .{id});
            return false;
        };
        var name_buf: [24]u8 = undefined;
        const name = recorder.scopeName(&name_buf, id);
        for (causal) |c| {
            const r = receipts.receiptAlong(arena, name, lines, causal, null, c.mark.checkpoint) catch |err| {
                if (w) |world| world.fail(.receipts_follow_lineage, "the receipt ending at checkpoint {d} of computer {d}: {t}", .{ c.mark.checkpoint, id, err });
                return false;
            };
            const r_lines: []const receipts.Line = if (drop_restore_notice) blk: {
                var kept: std.ArrayList(receipts.Line) = .empty;
                for (r.lines) |*l| {
                    const notice = std.mem.eql(u8, l.kind, "computer_checkpoint") and !(if (l.object.get("taken")) |v| v == .bool and v.bool else false);
                    if (!notice) kept.append(arena, l.*) catch @panic("out of memory");
                }
                break :blk kept.items;
            } else r.lines;
            // `CausalSpanExact`: the lines it holds, but a source's, are those the model
            // says the checkpoint holds as its own.
            if (own.get(c.mark.checkpoint)) |want| {
                var at: usize = 0;
                for (r_lines) |*l| {
                    if (receipts.countedOf(l) != null) continue;
                    if (at == want.len or want[at] != l.seq) {
                        if (w) |world| world.fail(.receipts_follow_lineage, "the receipt ending at checkpoint {d} of computer {d} holds line {d}, which the checkpoint does not hold as its own", .{ c.mark.checkpoint, id, l.seq });
                        return false;
                    }
                    at += 1;
                }
                if (at != want.len) {
                    if (w) |world| world.fail(.receipts_follow_lineage, "the receipt ending at checkpoint {d} of computer {d} leaves out line {d}", .{ c.mark.checkpoint, id, want[at] });
                    return false;
                }
            }
            // `EndingAtExact`: it ends with the checkpoint's own line.
            if (r.lines.len == 0 or r.lines[r.lines.len - 1].object.get("checkpoint") == null or receipts.intField(r.lines[r.lines.len - 1].object, "checkpoint") != c.mark.checkpoint) {
                if (w) |world| world.fail(.receipts_follow_lineage, "the receipt ending at checkpoint {d} does not end with its line", .{c.mark.checkpoint});
                return false;
            }
            const md = receipts.render(arena, &r, .markdown, true, false) catch @panic("out of memory");
            const hash = std.hash.Wyhash.hash(0, md);
            out_receipts.append(arena, .{ .checkpoint = c.mark.checkpoint, .md_hash = hash }) catch @panic("out of memory");
        }
        return true;
    }

    /// In every computer's record: each checkpoint taken names the one its computer stood on,
    /// and each receipt cut along the parents is the one first cut.
    fn checkLineage(w: *World, p: *Runtime, cache: *ScopeLinesCache) void {
        const st = p.state();
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var id: u64 = 1;
        while (id < st.next.computer) : (id += 1) {
            const receipt_digests: []const ScopeCheckCache.ReceiptDigest = if (cache.getAnalysis(w, st.history, id)) |cached|
                cached.receipts
            else blk: {
                _ = arena_state.reset(.retain_capacity);
                const lines = cache.get(w, st.history, id) catch |err| {
                    w.fail(.receipts_follow_lineage, "the record of computer {d} does not read: {t}", .{ id, err });
                    return;
                };
                var receipts_list: std.ArrayList(ScopeCheckCache.ReceiptDigest) = .empty;
                if (!inspectScopeLineage(w, arena, id, lines, w.opts.drop_restore_notice, &receipts_list)) return;
                break :blk receipts_list.items;
            };
            for (receipt_digests) |rd| {
                const key: ReceiptKey = .{ .history = @backingInt(st.history), .computer = id, .checkpoint = rd.checkpoint };
                const got = w.receipts_seen.getOrPut(w.gpa, key) catch @panic("out of memory");
                if (got.found_existing and got.value_ptr.* != rd.md_hash) {
                    w.fail(.receipts_follow_lineage, "the receipt ending at checkpoint {d} of computer {d} changed", .{ rd.checkpoint, id });
                    return;
                }
                got.value_ptr.* = rd.md_hash;
                w.stats.receipts_compared += 1;
            }
        }
    }

    /// The plant `values_swapped`: every live item is made to hold the other value, with a
    /// digest made with the history's seal key, as an item a new history wrote under the same
    /// name would.
    fn swapValues(w: *World) void {
        const key_bytes = w.machine.contents(data_path ++ "/engine/seal.key") orelse return;
        if (key_bytes.len != 32) return;
        const key: [32]u8 = key_bytes[0..32].*;
        const items = w.kc.keychain().list(w.gpa) catch return;
        defer keychain.freeItems(w.gpa, items);
        for (items) |it| {
            const item = secret_vault.decodeItem(it.data) orelse continue;
            switch (item.kind) {
                .live => {},
                .tombstone => continue,
            }
            const vi = valueIndex(w.opts.values, item.value) orelse continue;
            var buf: [secret_vault.item_max]u8 = undefined;
            const v = w.valueOf(1 - vi);
            const digest = secret_vault.itemDigest(&key, it.account, v);
            w.kc.keychain().put(it.account, secret_vault.encodeItem(&buf, .live, &digest, v)) catch return;
        }
    }

    /// The plant `parent_rewritten`: a checkpoint's line in `main`'s record that names a parent
    /// `main` never stood on, written as the engine writes one, at the scope's last event.
    fn writeWrongParent(w: *World, p: *Runtime) void {
        const main_id = computerNamed(p.state(), "main") orelse return;
        const scope = p.recording.scopeFor(@backingInt(main_id)) catch return;
        const Fields = struct {
            pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
                try jw.objectField("computer_id");
                try jw.write(@as(u64, 1));
                try jw.objectField("checkpoint");
                try jw.write(@as(u64, 9_999));
                try jw.objectField("parent");
                try jw.write(@as(u64, 4_242));
                try jw.objectField("taken");
                try jw.write(true);
            }
        };
        const now = w.ops.wallNs() catch return;
        const source: recorder.Source = .{ .engine_event = .{ .seq = scope.last_engine_event, .history = @backingInt(p.state().history) } };
        scope.append(@max(now, scope.last_time_ns orelse now), "computer_checkpoint", source, Fields{}) catch return;
        scope.commit() catch return;
    }

    fn resetModel(w: *World, st: *const core.State) void {
        w.history = st.history;
        w.digests.clearRetainingCapacity();
        // Inputs before this start are not known to the model: their digests are left empty,
        // and the state found is taken as the one they make.
        w.digests.appendNTimes(w.gpa, @splat(0), st.last_input) catch @panic("out of memory");
        w.digests.append(w.gpa, core.codec.keptDigest(st)) catch @panic("out of memory");
        w.session = null;
        w.next_number = 1;
    }

    /// The model learns the state an input made: input `st.last_input`.
    fn learn(w: *World, st: *const core.State) void {
        w.applied = st.last_input;
        w.digests.shrinkRetainingCapacity(@min(w.digests.items.len, st.last_input));
        while (w.digests.items.len < st.last_input) w.digests.append(w.gpa, @splat(0)) catch @panic("out of memory");
        w.digests.append(w.gpa, core.codec.keptDigest(st)) catch @panic("out of memory");
    }

    fn verifyRecord(w: *World, p: *Runtime) void {
        const scopes = 1 + p.recording.computers.count();
        var i: usize = 0;
        while (i < scopes) : (i += 1) {
            const scope = if (i == 0) &p.recording.engine_scope else p.recording.computers.values()[i - 1];
            const cache_key: ?[16]u8 = if (w.opts.scope_cache != null and w.machine.fault == null and w.machine.trace_ops == null) blk: {
                const dir_h = w.machine.dirContentHash(scope.dirZ()) orelse break :blk null;
                var h: sim_sys.StateHasher = .{};
                h.update(&dir_h);
                h.int(scope.computer);
                const hd = scope.head();
                h.int(@as(u8, @intFromBool(hd != null)));
                if (hd) |m| {
                    h.int(m.seq);
                    h.int(m.segment);
                    h.update(&m.hash);
                }
                break :blk h.final();
            } else null;
            if (cache_key) |ck| {
                if (w.opts.scope_cache.?.lookupVerify(ck)) |hit| {
                    w.stats.scopes_verified += 1;
                    w.stats.segments_rotated += hit.segments -| 1;
                    continue;
                }
            }
            const report = scope.verify() catch |err| {
                w.fail(.record_verifies, "the record of {d} does not read: {t}", .{ scope.computer, err });
                return;
            };
            w.stats.scopes_verified += 1;
            w.stats.segments_rotated += report.segments -| 1;
            if (w.wasMended(scope)) {
                // The sources' lines are in the records of computers.
                w.fail(if (w.went_on and scope.computer != 0) .source_outlives_failure else .record_verifies, "a start found lines missing from the record of {d}", .{scope.computer});
                return;
            }
            switch (report.outcome) {
                .intact => if (cache_key) |ck| w.opts.scope_cache.?.storeVerify(ck, .{ .segments = report.segments }),
                .damaged, .torn_tail, .version_unsupported => w.fail(.record_verifies, "the record of {d} is {t} at segment {?d}", .{ scope.computer, report.outcome, report.bad_segment }),
            }
        }
    }

    /// Whether a line of `scope`'s record says that a start found lines missing from it.
    fn wasMended(w: *const World, scope: *const recorder.Scope) bool {
        var n: u32 = 1;
        while (n <= scope.segment) : (n += 1) {
            var name_buf: [32]u8 = undefined;
            var path_buf: sys.PathBuf = undefined;
            const path = sys.pathZ(&path_buf, "{s}/{s}", .{ scope.dirZ(), recorder.segment.segmentName(&name_buf, n) }) catch @panic("a path too long");
            const bytes = w.machine.contents(path) orelse continue;
            if (std.mem.indexOf(u8, bytes, recorder.mended_mark) != null) return true;
        }
        return false;
    }

    // -----------------------------------------------------------------------------------------
    // Plants
    // -----------------------------------------------------------------------------------------

    fn plantAfterStop(w: *World) void {
        switch (w.opts.planted) {
            .layout_damaged => w.machine.writeDurable(data_path ++ "/LAYOUT", "ravine-data 9\n"),
            .values_swapped => w.swapValues(),
            .none, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => {},
        }
    }

    fn plantAfterStart(w: *World, p: *Runtime) void {
        const held = w.holdFault();
        defer w.releaseFault(held);
        const st = p.state();
        switch (w.opts.planted) {
            .state_broken => if (st.computers.len > 0) {
                st.next.computer = 1;
            },
            .input_not_recorded => {
                const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
                const in = input.validate(&raw) catch @panic("a register does not validate");
                core.apply(st, &in, p.outputs) catch @panic("a register is not applied");
                if (w.history) |h| if (h == st.history) w.learn(st);
            },
            .record_damaged => {
                var buf: sys.PathBuf = undefined;
                const path = sys.pathZ(&buf, "{s}/engine/000001.ravinerec", .{p.recording.rootZ()}) catch @panic("a path too long");
                const bytes = w.machine.contents(path) orelse return;
                // A byte of the first line, past its frame's header.
                const at = recorder.segment.header_size + recorder.segment.frame_header_size + 8;
                if (bytes.len <= at) return;
                const changed = w.gpa.dupe(u8, bytes) catch @panic("out of memory");
                defer w.gpa.free(changed);
                changed[at] ^= 0x01;
                w.machine.writeDurable(path, changed);
            },
            .head_unflushed, .head_unflushed_after_failure => w.plantFlushes(p),
            .descriptor_leaked => _ = w.ops.open(data_path ++ "/LAYOUT", .read) catch return,
            .parent_rewritten => w.writeWrongParent(p),
            .import_told_twice => {
                w.writeImportLine(p);
                w.writeImportLine(p);
            },
            .none, .layout_damaged, .write_refused, .nothing_flushed, .vault_not_told, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .value_written_at_start => {},
        }
    }

    /// The plants that leave out the flush of the engine's record.
    fn plantFlushes(w: *const World, p: *Runtime) void {
        p.recording.engine_scope.skips_flush = w.opts.planted == .head_unflushed or
            (w.opts.planted == .head_unflushed_after_failure and w.call_failed);
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// What the runtime hands out, as the server's sockets and driver take it: the model learns
    /// the state each input made, and what was acknowledged.
    const Sink = struct {
        w: *World,

        pub fn applied(s: Sink, st: *const core.State) void {
            const w = s.w;
            w.learn(st);
            // From the moment the core took a secret, under any name, its value is the
            // process's to keep out of every write.
            if (w.adding) |i| for (st.secrets.constSlice()) |*sec| {
                if (@backingInt(sec.id) > w.secret_before) w.holdValue(st, i, sec.id);
            };
        }

        pub fn answer(s: Sink, a: Answer) void {
            const w = s.w;
            w.answered = a;
            switch (a) {
                .refused => w.stats.calls_refused += 1,
                .registered => {},
                .reply => |reply| switch (reply) {
                    .refused => w.stats.calls_refused += 1,
                    // A repeat answered with its first reply gives the value again.
                    .accepted => |acc| switch (acc) {
                        .secret => |added| if (w.adding) |i| {
                            if (w.proc) |p| w.holdValue(p.state(), i, added.secret);
                        },
                        .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => {},
                    },
                },
            }
            w.acknowledge();
        }

        pub fn publish(s: Sink, _: *const core.Outputs) void {
            s.w.acknowledge();
        }
    };

    /// The input applied last left the engine.
    fn acknowledge(w: *World) void {
        const p = w.proc.?;
        switch (w.opts.planted) {
            // The vault forgets every value an input gave it.
            .vault_not_told => for (p.state().secrets.constSlice()) |*s| p.vault.remove(s.id),
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => {},
        }
        if (w.acked < p.state().last_input) w.stats.inputs_acked += 1;
        w.acked = p.state().last_input;
    }

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn register(w: *World, p: *Runtime) !void {
        w.answered = null;
        try p.call(.host, header(.register, 0, 0, ""), "", Sink{ .w = w });
        switch (w.answered orelse return error.NotAnswered) {
            .registered => |id| {
                w.session = @backingInt(id);
                w.next_number = 1;
            },
            .reply, .refused => return error.NotRegistered,
        }
    }

    /// Sends a call as a client sends it on the socket: encoded, then sealed, guarded, validated
    /// and applied by the runtime. An extension's install or enable has its parts staged first,
    /// as the engine stages them (`Engine.extensionCall`).
    fn call(w: *World, p: *Runtime, c: api.MutationCall) !void {
        if (w.session == null) try w.register(p);
        const session = w.session.?;
        const staged: u16 = switch (c) {
            .extensions => |*e| switch (e.*) {
                .install, .enable => |*a| try w.stageParts(p, a, session),
                .disable, .remove => 0,
            },
            .computers, .network, .secrets, .checkpoints, .links, .ports => 0,
        };
        const request: api.Request = .{ .history = p.state().history, .call = c };
        defer std.crypto.secureZero(u8, w.body);
        const body = try api.encodeToBuffer(api.Request, &request, w.body);
        w.answered = null;
        w.adding = switch (c) {
            .secrets => |sc| switch (sc) {
                .add => |*a| valueIndex(w.opts.values, a.value.slice()),
                .attach, .detach, .delete => null,
            },
            .computers, .network, .checkpoints, .links, .ports, .extensions => null,
        };
        defer w.adding = null;
        w.secret_before = 0;
        for (p.state().secrets.constSlice()) |*sec| w.secret_before = @max(w.secret_before, @backingInt(sec.id));
        try p.callStaged(.host, header(.request, session, w.next_number, body), body, staged, Sink{ .w = w });
        switch (w.answered orelse return error.NotAnswered) {
            .refused => {},
            // The core took the number: the next call has the next one.
            .reply => w.next_number += 1,
            .registered => return error.NotAReply,
        }
    }

    /// Stages the parts of an install or an enable of the extension and gives how many the call
    /// counts, as the engine does: none for a call it sends again, for the reply it gave first,
    /// or of a computer the state does not hold, which the core refuses by name.
    fn stageParts(w: *World, p: *Runtime, a: *const api.ExtensionInstall, session: u64) !u16 {
        if (!freshNumber(p.state(), session, w.next_number)) return 0;
        var items: [3]input.ExtensionItem = undefined;
        const parts = extensionParts(p.state(), a.computer, &items) orelse return 0;
        for (parts, 0..) |item, i| {
            const part: input.ExtensionPart = .{ .computer = a.computer, .id = a.id, .digest = a.shown_digest, .index = @intCast(i), .total = @intCast(parts.len), .item = item };
            try p.stage(&part, Sink{ .w = w });
        }
        return @intCast(parts.len);
    }

    fn drive(w: *World, p: *Runtime, d: Drive) !void {
        const fail_percent = d.fail_percent;
        const answer_percent = d.answer_percent;
        // Every effect under way, as the engine hands them out after a start.
        var rows: std.ArrayList(core.EffectRow) = .empty;
        defer rows.deinit(w.gpa);
        for (p.state().operations.constSlice()) |*op| {
            if (@backingInt(op.effect) < w.drive_limit) try rows.append(w.gpa, op.effectRow());
        }
        for (rows.items) |*row| {
            if (answer_percent < 100 and w.roll(row.id, 0) >= answer_percent) continue;
            switch (row.effect) {
                .open_port => if (!d.opens) continue,
                .close_port => if (!d.closes) continue,
                else => {},
            }
            const outcome: core.effects.DriverOutcome = switch (row.effect) {
                // A secret whose value the engine does not hold cannot be handed out.
                .attach_secret => |e| if (!p.vault.has(e.change.secret)) .{ .failed = .failed } else w.chosen(row.id, fail_percent),
                .create_checkpoint => |e| blk: {
                    const o = w.chosen(row.id, fail_percent);
                    switch (o) {
                        .ok => try w.made.put(w.gpa, @backingInt(e.checkpoint), {}),
                        .failed, .gave_up => {},
                    }
                    break :blk o;
                },
                .restore_checkpoint => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(row.id, fail_percent) else .{ .failed = .unknown_checkpoint },
                .fork_computer => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(row.id, fail_percent) else .{ .failed = .unknown_checkpoint },
                .stop_computer => d.stop orelse w.chosen(row.id, fail_percent),
                .setup_computer, .start_computer, .pause_computer, .resume_computer, .drop_computer => w.chosen(row.id, fail_percent),
                .update_network_mode, .allow_host, .revoke_host, .read_host, .unread_host, .detach_secret, .delete_secret => w.chosen(row.id, fail_percent),
                .open_link, .open_port, .close_port, .change_rules, .answer_ask, .apply_extension, .grant_service, .revoke_service => w.chosen(row.id, fail_percent),
                // An import that fails finds its destination taken; one done sent a folder.
                .import_files => switch (w.chosen(row.id, fail_percent)) {
                    .ok => .ok,
                    .failed, .gave_up => .{ .failed = .destination_exists },
                },
            };
            const summary: ?api.ImportSummary = switch (row.effect) {
                .import_files => import_summary,
                else => null,
            };
            try p.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome, .summary = summary } }, Sink{ .w = w });
        }
    }

    fn chosen(w: *World, effect: core.ids.EffectId, fail_percent: u8) core.effects.DriverOutcome {
        if (fail_percent == 0 or w.roll(effect, 1) >= fail_percent) return .ok;
        return .{ .failed = .failed };
    }

    /// A number below 100 for the `which`-th choice the driver makes of `effect`: drawn from the
    /// world's seed in turn, or, with `keyed_answers`, made of the action and the effect alone.
    fn roll(w: *World, effect: core.ids.EffectId, which: u8) u8 {
        if (!w.opts.keyed_answers) return w.rng.random().uintLessThan(u8, 100);
        var h: std.hash.Wyhash = .init(w.opts.seed);
        h.update(std.mem.asBytes(&w.step));
        h.update(std.mem.asBytes(&effect));
        h.update(&.{which});
        return @intCast(h.final() % 100);
    }

    fn act(w: *World, p: *Runtime, action: Action) !void {
        switch (action) {
            .register => try w.register(p),
            .call => |f| if (f(w)) |c| try w.call(p, c),
            .drive => |d| try w.drive(p, d),
            .observe => |f| if (f(p.state())) |o| try p.fromDriver(.{ .observation = o }, Sink{ .w = w }),
            .link_requested_plain => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .helper_gen = helperGenOf(p.state(), main_id), .url = try api.Url.init("https://login.example.com/cb?x=1&redirect_uri=http://localhost:3000/cb") } } }, Sink{ .w = w });
            },
            .link_requested_plain_second => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                // As a helper says it until it is told that the engine has it: what is told is among
                // the inputs acknowledged from here on.
                const gen = helperGenOf(p.state(), main_id);
                const before = p.state().last_input;
                const told = try p.fromHelper(.{ .link_requested = .{ .computer = main_id, .helper_gen = gen, .url = try api.Url.init("https://login.example.com/cb?x=2&redirect_uri=http://localhost:3001/cb") } }, .{ .computer = main_id, .helper_gen = gen, .n = w.step + 1 }, Sink{ .w = w });
                if (!told and p.state().last_input != before) w.fail(.acknowledged_inputs_survive, "a link was taken and its helper is told to say it again", .{});
            },
            .link_requested => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                const url = linkUrl(w, &url_buf) catch return;
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .helper_gen = helperGenOf(p.state(), main_id), .url = try api.Url.init(url) } } }, Sink{ .w = w });
            },
            .link_requested_escaped => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                var out: std.Io.Writer = .fixed(&url_buf);
                out.writeAll("https://login.example.com/cb?x=1") catch return;
                if (secretValue(w, 0)) |first| {
                    out.writeAll("&p=") catch return;
                    percentEncode(first, &out) catch return;
                }
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .helper_gen = helperGenOf(p.state(), main_id), .url = try api.Url.init(out.buffered()) } } }, Sink{ .w = w });
            },
            .held_request => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var path_buf: [256]u8 = undefined;
                var out: std.Io.Writer = .fixed(&path_buf);
                out.writeAll("/v1/") catch return;
                if (secretValue(w, 0)) |first| switch (w.rng.random().uintLessThan(u8, 3)) {
                    0 => out.writeAll(first) catch return,
                    1 => percentEncode(first, &out) catch return,
                    else => {},
                };
                try p.fromDriver(.{ .observation = .{ .held = .{
                    .computer = main_id,
                    .helper_gen = helperGenOf(p.state(), main_id),
                    .fingerprint = @splat(@intCast(out.buffered().len % 3)),
                    .host = text(api.Host, "pypi.org"),
                    .port = 0,
                    .method = text(api.RuleMethod, "POST"),
                    .path = try api.RulePath.init(out.buffered()),
                    .body_sha256 = null,
                    .rule_version = 0,
                } } }, Sink{ .w = w });
            },
            .listeners_reported => {
                const st = p.state();
                const main_id = computerNamed(st, "main") orelse return;
                var seen: core.input.ListenersSeen = .{ .computer = main_id, .helper_gen = helperGenOf(st, main_id), .listeners = .{} };
                seen.listeners.appendAssumeCapacity(.{ .port = 3000, .loopback_only = true });
                if (!seen.listeners.isFull()) seen.listeners.appendAssumeCapacity(.{ .port = 5173, .loopback_only = false });
                try p.fromDriver(.{ .observation = .{ .listeners_seen = seen } }, Sink{ .w = w });
            },
            .yes_spent => {
                const st = p.state();
                const main_id = computerNamed(st, "main") orelse return;
                for (st.ask_lines.constSlice()) |*l| {
                    if (l.computer != main_id) continue;
                    try p.fromDriver(.{ .observation = .{ .yes_spent = .{ .computer = main_id, .helper_gen = helperGenOf(st, main_id), .fingerprint = l.fingerprint, .line = l.line } } }, Sink{ .w = w });
                    break;
                }
            },
            .port_finished => for (p.state().ports.constSlice()) |*port| {
                try p.fromDriver(.{ .observation = .{ .port_finished = .{ .port = port.id } } }, Sink{ .w = w });
                break;
            },
            .tick => |ns| {
                w.machine.advance(ns);
                try p.tick(try w.ops.awakeNs(), Sink{ .w = w });
            },
            .wall => |ns| {
                w.machine.setWall(ns);
                w.stats.wall_jumps += 1;
            },
            .save => {
                try p.store.saveNow();
                w.stats.saves += 1;
            },
            .source_line => try w.sourceLine(p),
            .link_requested_any => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                const url = std.fmt.bufPrint(&url_buf, "https://login.example.com/cb?a={s}&b={s}", .{ w.opts.values.first, w.opts.values.second }) catch return;
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .helper_gen = helperGenOf(p.state(), main_id), .url = try api.Url.init(url) } } }, Sink{ .w = w });
            },
            // Done by `run`, with the process stopped.
            .lose_engine, .put_back => {},
        }
    }

    /// The boundary of `main` says hello when it owes one, then writes its next line; the
    /// recorder answers what it made durable.
    fn sourceLine(w: *World, p: *Runtime) !void {
        const main_id = computerNamed(p.state(), "main") orelse return;
        const sc = try p.recording.countsFor(@backingInt(main_id));
        switch (w.opts.planted) {
            .ack_before_flush => sc.counts.planted = .answer_before_flush,
            .failed_flush_forgotten => p.recording.existingScope(@backingInt(main_id)).?.forgets_failed_flush = true,
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up, .memory_only_vault, .values_swapped, .parent_rewritten, .import_told_twice, .value_written_at_start => {},
        }
        const now = try w.ops.awakeNs();
        var replies_buf: [recorder.counts.replies_max]recorder.counts.Reply = undefined;
        if (w.src_hello_owed or w.src_count == null) {
            try sc.counts.hello(src_origin, src_process, 1, w.src_count, now);
            var replies: recorder.counts.Replies = .initBuffer(&replies_buf);
            try sc.counts.flush(&replies);
            w.takeReplies(replies.items);
            w.src_hello_owed = false;
        }
        const count = w.src_count orelse return;
        const n = w.src_sent + 1;
        var fields_buf: [64]u8 = undefined;
        const fields = std.fmt.bufPrint(&fields_buf, "{{\"host\":\"src.example\",\"nth\":{d}}}", .{n}) catch return;
        try sc.counts.line(src_origin, count, n, "host_reached", fields, now);
        w.src_sent = n;
        var replies: recorder.counts.Replies = .initBuffer(&replies_buf);
        try sc.counts.flush(&replies);
        w.takeReplies(replies.items);
    }

    /// What the recorder answers the source: a count to write in and the last number it holds,
    /// from which the source sends again; numbers it may forget.
    fn takeReplies(w: *World, replies: []const recorder.counts.Reply) void {
        for (replies) |r| switch (r.what) {
            .welcome => |wl| {
                if (w.src_count == wl.count and wl.last_held < w.src_acked) {
                    w.fail(if (w.went_on) .source_outlives_failure else .acked_lines_durable, "the recorder holds {d} of count {d}, and acknowledged {d}", .{ wl.last_held, wl.count, w.src_acked });
                }
                if (w.src_count != wl.count) w.src_acked = 0;
                w.src_count = wl.count;
                w.src_sent = wl.last_held;
            },
            .ack => |a| if (w.src_count == a.count) {
                w.src_acked = @max(w.src_acked, a.last);
            },
            .ended => {},
            // The count is no longer open: what it acknowledged must be in the record before the
            // source forgets it and opens another.
            .stale => {
                if (w.proc) |p| {
                    var lines_cache: ScopeLinesCache = .init(w.gpa);
                    defer lines_cache.deinit();
                    w.checkAckedLines(p, &lines_cache);
                }
                w.src_count = null;
                w.src_sent = 0;
                w.src_acked = 0;
            },
        };
    }

    /// `engine/` is lost, or put back: the process stops first, and the model starts over with
    /// the history the next start finds.
    fn moveEngine(w: *World, action: Action) void {
        w.stopClean();
        switch (action) {
            .lose_engine => {
                if (w.machine.exists(data_path ++ "/engine-aside")) w.machine.removeDurable(data_path ++ "/engine-aside");
                w.machine.moveDurable(data_path ++ "/engine", data_path ++ "/engine-aside");
                std.mem.swap(std.AutoHashMapUnmanaged(u64, void), &w.made, &w.made_aside);
                w.made.clearRetainingCapacity();
                w.stats.engines_lost += 1;
            },
            .put_back => {
                if (!w.machine.exists(data_path ++ "/engine-aside")) return;
                w.machine.removeDurable(data_path ++ "/engine");
                w.machine.moveDurable(data_path ++ "/engine-aside", data_path ++ "/engine");
                std.mem.swap(std.AutoHashMapUnmanaged(u64, void), &w.made, &w.made_aside);
                w.stats.engines_put_back += 1;
            },
            .register, .call, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .wall, .save, .source_line, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe => {},
        }
        w.history = null;
        w.acked = 0;
        w.applied = 0;
        w.digests.clearRetainingCapacity();
        w.session = null;
        w.next_number = 1;
        w.src_count = null;
        w.src_sent = 0;
        w.src_acked = 0;
    }

    const PreStartGate = struct {
        paused: bool = false,
        tries: usize = 0,
        is_made: bool = false,
        made: ?api.MutationCall = null,
        pre_plant_kc: ?keychain.Memory = null,

        fn deinit(self: *PreStartGate) void {
            if (self.pre_plant_kc) |*kc| kc.deinit();
            self.pre_plant_kc = null;
        }
    };

    /// Does `action`, starting the process first when it is stopped. A fault that stops it
    /// stops the process as the engine would stop, and the action is done again after the start:
    /// a caller sends its call again with the same number.
    pub fn run(w: *World, action: Action) Failed!void {
        return w.runWithPreGate(action, null);
    }

    fn runWithPreGate(w: *World, action: Action, pre_gate: ?*PreStartGate) Failed!void {
        w.step += 1;
        w.stats.actions += 1;
        switch (action) {
            .lose_engine, .put_back => {
                if (w.proc == null) _ = try w.ensureStarted();
                w.moveEngine(action);
                _ = try w.ensureStarted();
                if (w.violation != null) return error.Stopped;
                return;
            },
            .register, .call, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .wall, .save, .source_line, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe => {},
        }
        return w.runRetryLoop(action, 0, false, null, pre_gate);
    }

    fn runFromRetry(w: *World, action: Action, tries: usize, is_made: bool, made: ?api.MutationCall) Failed!void {
        return w.runRetryLoop(action, tries, is_made, made, null);
    }

    fn runRetryLoop(w: *World, action: Action, init_tries: usize, init_is_made: bool, init_made: ?api.MutationCall, pre_gate: ?*PreStartGate) Failed!void {
        // A call is made once: after a stop it is sent again as it was, with the same number.
        var made = init_made;
        var is_made = init_is_made;
        var tries = init_tries;
        while (tries < 4) : (tries += 1) {
            if (tries > init_tries and w.proc == null and w.machine.fault == null and w.history != null and w.violation == null) {
                if (pre_gate) |gate| {
                    gate.paused = true;
                    gate.tries = tries;
                    gate.is_made = is_made;
                    gate.made = made;
                    return;
                }
            }
            const p = try w.ensureStarted();
            if (w.violation != null) return error.Stopped;
            w.machine.struck = false;
            if (tries == 0) w.drive_limit = p.state().next.effect;
            const stops = w.opts.stop_before_lines and tries == 0 and w.stopsBeforeLines(action);
            if (stops) p.crash_after_flushes = p.stats.inputs_flushed + 1;
            const done = switch (action) {
                .call => |f| blk: {
                    if (!is_made) {
                        made = f(w);
                        is_made = true;
                    }
                    break :blk if (made) |c| w.call(p, c) else {};
                },
                .register, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .wall, .save, .source_line, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe, .lose_engine, .put_back => w.act(p, action),
            };
            done catch |err| {
                if (stops and err == error.Crashed) {
                    // The input's slot is flushed and its lines are not written: the machine
                    // stops with the engine, and the next start catches the record up.
                    w.countStop(p, action);
                    w.crash(.lose_all);
                    if (repeatsAfterStop(action)) continue;
                    // The input is in the log, which the start replays: it is not done again.
                    const started = try w.ensureStarted();
                    if (w.violation != null) return error.Stopped;
                    switch (action) {
                        // The caller takes the session its register opened, as if the answer had
                        // come: the run with stops then calls as the one without.
                        .register => {
                            w.session = started.state().next.session - 1;
                            w.next_number = 1;
                        },
                        .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .call, .drive, .wall, .save, .source_line, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe, .lose_engine, .put_back => {},
                    }
                    return;
                }
                if (!w.machine.struck) {
                    w.fail(.inputs_fail_only_by_fault, "{t} with no fault struck", .{err});
                    return error.Stopped;
                }
                w.call_failed = true;
                if (goesOn(action) and !w.machine.crashed) {
                    // The engine closes the source's link, and the source says hello again.
                    w.stats.sources_went_on += 1;
                    w.went_on = true;
                    w.src_hello_owed = true;
                    if (w.proc) |running| w.plantFlushes(running);
                    continue;
                }
                w.stats.stops_by_fault += 1;
                w.afterStopWithGate(pre_gate);
                continue;
            };
            if (stops) p.crash_after_flushes = null;
            if (w.violation != null) return error.Stopped;
            return;
        }
        w.fail(.opens_after_every_stop, "an action failed {d} times", .{tries});
        return error.Stopped;
    }

    /// Whether the engine goes on when a call of the machine fails under `action`: only a source's
    /// line is refused alone. An input that fails stops it.
    fn goesOn(action: Action) bool {
        return switch (action) {
            .source_line => true,
            .call, .register, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .wall, .save, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe, .lose_engine, .put_back => false,
        };
    }

    /// Whether `action` is stopped between its first slot and its lines, with
    /// `stop_before_lines`: every input is, but a call that opens its session first, whose
    /// register is the input stopped and would be opened again when the call is sent again.
    fn stopsBeforeLines(w: *const World, action: Action) bool {
        return switch (action) {
            .call => w.session != null,
            .register, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe => true,
            // None is an input.
            .wall, .save, .source_line, .lose_engine, .put_back => false,
        };
    }

    /// Whether `action`, stopped before its lines, is done again after the start: done again, it
    /// does nothing twice. A call is: sent again with its number, it gets its first reply. An
    /// answer of the driver is: the effects it answered are no longer under way. A register, a
    /// program's word or a tick would be applied twice.
    fn repeatsAfterStop(action: Action) bool {
        return switch (action) {
            .call, .drive => true,
            .register, .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .tick, .wall, .save, .source_line, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe, .lose_engine, .put_back => false,
        };
    }

    /// Counts a stop before the lines of `action`'s input, by the kind of input it is.
    fn countStop(w: *World, p: *const Runtime, action: Action) void {
        w.stats.stops_before_lines += 1;
        switch (action) {
            .register => w.stats.stops_before_register += 1,
            .link_requested, .link_requested_escaped, .link_requested_plain, .link_requested_plain_second, .port_finished, .link_requested_any, .held_request, .yes_spent, .listeners_reported, .observe => w.stats.stops_before_observation += 1,
            .tick => w.stats.stops_before_expiry += @intFromBool(expiredLink(p)),
            .call, .drive, .wall, .save, .source_line, .lose_engine, .put_back => {},
        }
    }

    /// Stops the process cleanly, or as the machine stopping `how` says, starts it again and
    /// checks what it finds, then stops it cleanly.
    pub fn finish(w: *World, how: ?sim_sys.Crash) void {
        if (w.violation != null) return;
        if (how) |c| {
            if (w.proc == null) _ = w.ensureStarted() catch return;
            w.crash(c);
        } else w.stopClean();
        if (w.opts.finish_dedup) |fd| {
            if (w.violation == null and w.machine.fault == null and w.machine.bad_closes == 0 and w.machine.openFds() == 0) {
                if (canonicalPreHash(w.gpa, w.machine, w, 0, false, null)) |h| {
                    w.finished_from = h;
                    if (!fd.take(h)) return;
                    reseed(w.machine, h);
                } else |_| {}
            }
        }
        _ = w.ensureStarted() catch return;
        w.stopClean();
        if (w.machine.openFds() != 0) w.fail(.descriptors_closed, "{d} descriptors open at the end", .{w.machine.openFds()});
    }

    /// Stops the process cleanly. A fault that strikes its save is one more stop: the machine
    /// starts again if it crashed.
    fn stopClean(w: *World) void {
        const p = w.proc orelse return;
        w.closeProcess(p, .clean);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        }
        w.plantAfterStop();
    }
};

/// Whether the input the process applied last expired a link.
fn expiredLink(p: *const Runtime) bool {
    const range = p.outputs.events orelse return false;
    for (range.first..range.last + 1) |seq| {
        const r = p.state().ring.get(seq) orelse continue;
        switch (r.event) {
            .link_resolved => |e| switch (e.outcome) {
                .expired => return true,
                .approved, .denied, .cancelled => {},
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished, .computer_epochs, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .ask_line_closed, .extension_row, .extension_row_removed, .files_imported, .service_granted, .service_revoked, .listeners_changed, .port_granted, .port_revoked => {},
        }
    }
    return false;
}

fn computerNamed(st: *const core.State, name: []const u8) ?api.ComputerId {
    for (st.computers.constSlice()) |*c| {
        if (std.mem.eql(u8, c.name.slice(), name)) return c.id;
    }
    return null;
}

/// Whether `number` is the next number of `session`: a call the core has not answered yet.
fn freshNumber(st: *const core.State, session: u64, number: u64) bool {
    for (st.sessions.constSlice()) |*row| {
        if (row.id != @as(api.SessionId, @fromBackingInt(session))) continue;
        const last = row.last orelse return number == 1;
        return last.number < std.math.maxInt(u64) and number == last.number + 1;
    }
    return false;
}

/// What the engine stages for an install or an enable of the extension on `computer`, as
/// `Engine.partsOf` reads it from the manifest: its host when the computer does not allow it, its
/// host to read when the computer does not read it, and its rule. Null for a computer the state
/// does not hold.
fn extensionParts(st: *const core.State, computer: api.ComputerId, out: *[3]input.ExtensionItem) ?[]const input.ExtensionItem {
    const row = for (st.computers.constSlice()) |*c| {
        if (c.id == computer) break c;
    } else return null;
    const host = text(api.Host, extension_host);
    var n: usize = 0;
    if (!hostIn(row.hosts.constSlice(), &host)) {
        out[n] = .{ .host = host };
        n += 1;
    }
    if (!hostIn(row.read_hosts.constSlice(), &host)) {
        out[n] = .{ .read_host = host };
        n += 1;
    }
    out[n] = .{ .rule = .{
        .id = text(api.RuleId, "loop-ext-hold"),
        .action = .hold,
        .host = host,
        .method = .{},
        .path = .{},
        .reason = text(api.RuleReason, "Allow this tool for this call?"),
        .tool = .any,
        .extension = text(api.ExtensionId, extension_id),
    } };
    n += 1;
    return out[0..n];
}

fn hostIn(hosts: []const api.Host, host: *const api.Host) bool {
    for (hosts) |*h| {
        if (h.eql(host)) return true;
    }
    return false;
}

fn secretNamed(st: *const core.State, name: []const u8) ?api.SecretId {
    for (st.secrets.constSlice()) |*s| {
        if (std.mem.eql(u8, s.name.slice(), name)) return s.id;
    }
    return null;
}

fn valueIndex(values: Values, value: []const u8) ?usize {
    if (std.mem.eql(u8, value, values.first)) return 0;
    if (std.mem.eql(u8, value, values.second)) return 1;
    return null;
}

/// The value of secret `i` of `value_names` while it is a secret: while the state holds it. Text
/// the caller or a program sends holds a value only then: before, or after it is deleted, a
/// value is text like any other, and would make the record differ by the value.
fn secretValue(w: *World, i: usize) ?[]const u8 {
    _ = secretNamed(w.proc.?.state(), value_names[i]) orelse return null;
    return if (i == 0) w.opts.values.first else w.opts.values.second;
}

/// A URL that holds the values of the secrets the state holds: as they are, in base64 of both
/// alphabets, padded and not, JSON-escaped, and the second starting inside the first. The first
/// value's base64 differs between the alphabets, and its unpadded forms stand alone, so each form
/// the vault looks for is the only one that finds its part of the URL.
fn linkUrl(w: *World, buf: []u8) error{NoSpaceLeft}![]const u8 {
    const values = w.opts.values;
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll("https://login.example.com/cb?x=1") catch return error.NoSpaceLeft;
    if (secretValue(w, 0)) |first| {
        var std_buf: [64]u8 = undefined;
        var url_buf: [64]u8 = undefined;
        out.print("&code={s}&s={s}&t={s}", .{ first, std.base64.standard.Encoder.encode(&std_buf, first), std.base64.url_safe_no_pad.Encoder.encode(&url_buf, first) }) catch return error.NoSpaceLeft;
        out.print("&u={s}&w={s}&j=", .{ std.base64.standard_no_pad.Encoder.encode(&std_buf, first), std.base64.url_safe.Encoder.encode(&url_buf, first) }) catch return error.NoSpaceLeft;
        std.json.Stringify.encodeJsonStringChars(first, .{}, &out) catch return error.NoSpaceLeft;
    }
    if (secretValue(w, 1)) |second| {
        out.print("&n={s}", .{second}) catch return error.NoSpaceLeft;
        if (secretValue(w, 0) != null) out.print("&both={s}{s}", .{ values.first, second[values.overlap..] }) catch return error.NoSpaceLeft;
    }
    return out.buffered();
}

// ---------------------------------------------------------------------------------------------
// The scripted history: every feature that writes to disk, in one history
// ---------------------------------------------------------------------------------------------

/// The generation of the helper `computer` runs under: a program inside it reports through it.
fn helperGenOf(st: *const core.State, computer: core.ids.ComputerId) u32 {
    for (st.computers.constSlice()) |*row| {
        if (row.id == computer) return row.helper_gen;
    }
    return 0;
}

fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch @panic("a scripted text is too long");
}

const script = struct {
    fn setupMain(_: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } } };
    }
    /// Main runs: a port forwards into it, and a program inside it asks for links.
    fn startMain(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .start = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null } } };
    }
    fn addFirst(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "api.github.com")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[0]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.first) } } };
    }
    fn addSecond(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "registry.npmjs.org")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[1]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    /// The first secret's name with the second value, and the second's with the first: what a
    /// new history after a lost `engine/` may hold under the same numbers.
    fn addFirstSwapped(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "api.github.com")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[0]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    fn addSecondSwapped(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "registry.npmjs.org")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[1]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.first) } } };
    }
    fn attachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .attach = .{ .secret = secretNamed(st, value_names[0]) orelse return null, .computer = computerNamed(st, "main") orelse return null, .env_var = text(api.EnvVar, "GITHUB_TOKEN") } } };
    }
    fn allowHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn readHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .read_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn checkpoint(w: *World, label: ?[]const u8) ?api.MutationCall {
        return .{ .checkpoints = .{ .create = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .label = if (label) |l| text(api.Label, l) else null } } };
    }
    fn checkpointFirst(w: *World) ?api.MutationCall {
        switch (w.opts.planted) {
            // A label made from a digest of the value: no form of the value, and yet not the
            // same whatever the value is.
            .label_from_value => {
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(w.opts.values.first, &digest, .{});
                const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
                return checkpoint(w, &hex);
            },
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .head_unflushed_after_failure, .descriptor_leaked, .vault_not_told, .unlabelled_catch_up, .memory_only_vault, .values_swapped, .ack_before_flush, .failed_flush_forgotten, .parent_rewritten, .import_told_twice, .value_written_at_start => {},
        }
        return checkpoint(w, "first");
    }
    fn checkpointSecond(w: *World) ?api.MutationCall {
        return checkpoint(w, "second");
    }
    fn checkpointPlain(w: *World) ?api.MutationCall {
        return checkpoint(w, null);
    }
    /// A label that holds a secret's value: refused before the core sees it.
    fn checkpointSecretLabel(w: *World) ?api.MutationCall {
        var buf: [63]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "before {s}", .{secretValue(w, 0) orelse return null}) catch return null;
        return checkpoint(w, label);
    }
    /// The oldest checkpoint the driver made of main.
    fn madeCheckpoint(w: *World, nth: usize) ?api.CheckpointId {
        var found: usize = 0;
        var n: u64 = 1;
        while (n < w.proc.?.state().next.checkpoint) : (n += 1) {
            if (!w.made.contains(n)) continue;
            if (found == nth) return @fromBackingInt(n);
            found += 1;
        }
        return null;
    }
    fn restoreFirst(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .restore = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 0) orelse return null } } };
    }
    fn forkSecond(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .fork = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 1) orelse return null, .name = text(api.ComputerName, "fork") } } };
    }
    /// A fork named with a secret's value: a valid name, refused by the vault's check.
    fn forkSecretName(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .fork = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 0) orelse return null, .name = api.ComputerName.init(secretValue(w, 1) orelse return null) catch return null } } };
    }
    /// A forward of a port of `main` no pre-grant covers.
    fn openPort(w: *World) ?api.MutationCall {
        return .{ .ports = .{ .open = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .guest_port = 5173, .kind = .forward } } };
    }
    /// The preview of `main`.
    fn openSecondPort(w: *World) ?api.MutationCall {
        return .{ .ports = .{ .open = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .guest_port = 0, .kind = .preview } } };
    }
    fn stopMain(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .stop = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null } } };
    }
    /// The close of `main`'s preview.
    fn closePreview(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.ports.constSlice()) |*port| if (port.kind == .preview) return .{ .ports = .{ .close = .{ .port = port.id } } };
        return null;
    }
    /// The helper `main` runs under exits: it crashed, and its ports went with it.
    fn helperExited(st: *const core.State) ?input.RawObservation {
        const main_id = computerNamed(st, "main") orelse return null;
        return .{ .computer_exited = .{ .computer = main_id, .helper_gen = helperGenOf(st, main_id) } };
    }
    /// The helper of `main` paused it, for a full disk or for none it names.
    fn pausedFull(st: *const core.State) ?input.RawObservation {
        const main_id = computerNamed(st, "main") orelse return null;
        return .{ .computer_paused = .{ .computer = main_id, .helper_gen = helperGenOf(st, main_id), .cause = .disk_full } };
    }
    fn pausedUncaused(st: *const core.State) ?input.RawObservation {
        const main_id = computerNamed(st, "main") orelse return null;
        return .{ .computer_paused = .{ .computer = main_id, .helper_gen = helperGenOf(st, main_id), .cause = null } };
    }
    fn resumeMain(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .@"resume" = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null } } };
    }
    /// Ports 3000 and 3001 of `main` pre-granted, and revoked.
    fn grantPorts(w: *World) ?api.MutationCall {
        return .{ .ports = .{ .grant = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .first = 3000, .last = 3001 } } };
    }
    fn revokePorts(w: *World) ?api.MutationCall {
        return .{ .ports = .{ .revoke = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .first = 3000, .last = 3001 } } };
    }
    fn closePort(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.ports.constSlice()) |*port| return .{ .ports = .{ .close = .{ .port = port.id } } };
        return null;
    }
    fn approveLink(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.links.constSlice()) |*link| return .{ .links = .{ .approve = .{ .link = link.id } } };
        return null;
    }
    /// A computer named with a secret's value: a valid name, refused by the vault's check.
    /// A folder of your Mac imported into main once it runs.
    fn importMain(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .import = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .spec = importSpec("/Users/me/app", "app") } } };
    }
    /// A source path that holds a secret's value: refused before the core sees it.
    fn importSecretPath(w: *World) ?api.MutationCall {
        var buf: [256]u8 = undefined;
        const source = std.fmt.bufPrint(&buf, "/Users/me/{s}", .{secretValue(w, 0) orelse return null}) catch return null;
        return .{ .computers = .{ .import = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .spec = importSpec(source, "app") } } };
    }
    /// A computer set up with a copy-in: set up, started and copied into, one after the other.
    fn setupCopyIn(_: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = text(api.ComputerName, "copied"), .network_mode = .limited, .copy_in = importSpec("/Users/me/notes", "notes") } } };
    }
    fn setupSecretName(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = api.ComputerName.init(secretValue(w, 1) orelse return null) catch return null, .network_mode = .closed } } };
    }
    /// A service granted under a label that is a secret's value: refused by the vault's check.
    fn grantSecretName(w: *World) ?api.MutationCall {
        const name = api.ServiceName.init(secretValue(w, 1) orelse return null) catch return null;
        return .{ .network = .{ .grant_service = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .port = 11434, .name = name } } };
    }
    /// A host that holds a secret's value: a valid host, refused by the vault's check.
    fn allowSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A host to read that holds a secret's value: refused by the vault's check.
    fn readSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .read_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A host to stop reading that holds a secret's value: refused by the vault's check.
    fn unreadSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .unread_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A host to revoke that holds a secret's value: refused by the vault's check.
    fn revokeSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .revoke_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A secret whose hosts hold its own value: refused before the core sees it.
    fn addSecretInHost(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{w.opts.values.second}) catch return null;
        hosts.append(api.Host.init(host) catch return null) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, "leaky"), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    /// A secret whose name holds its own value in base64, URL-safe and unpadded, which a secret's
    /// name may hold: refused before the core sees it, as a name holding the value as it is.
    fn addNamedByOwnBase64(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "example.com")) catch return null;
        var buf: [api.SecretName.capacity]u8 = undefined;
        const value = w.opts.values.second;
        if (std.base64.url_safe_no_pad.Encoder.calcSize(value.len) > buf.len) return null;
        const name = std.base64.url_safe_no_pad.Encoder.encode(&buf, value);
        return .{ .secrets = .{ .add = .{ .name = api.SecretName.init(name) catch return null, .allowed_hosts = hosts, .value = text(api.SecretValue, value) } } };
    }
    /// A secret whose name holds another secret's value: refused by the vault's check.
    fn addNamedLikeSecond(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "example.com")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = api.SecretName.init(secretValue(w, 1) orelse return null) catch return null, .allowed_hosts = hosts, .value = text(api.SecretValue, "an-unrelated-value") } } };
    }
    fn detachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .detach = .{ .secret = secretNamed(st, value_names[0]) orelse return null, .computer = computerNamed(st, "main") orelse return null } } };
    }
    fn deleteSecond(w: *World) ?api.MutationCall {
        return .{ .secrets = .{ .delete = .{ .secret = secretNamed(w.proc.?.state(), value_names[1]) orelse return null } } };
    }
    fn dropFork(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .drop = .{ .computer = computerNamed(w.proc.?.state(), "fork") orelse return null } } };
    }
    fn installExtension(w: *World) ?api.MutationCall {
        return extensionChange(.install, computerNamed(w.proc.?.state(), "main") orelse return null);
    }
    fn enableExtension(w: *World) ?api.MutationCall {
        return extensionChange(.enable, computerNamed(w.proc.?.state(), "main") orelse return null);
    }
    fn disableExtension(w: *World) ?api.MutationCall {
        return .{ .extensions = .{ .disable = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .id = text(api.ExtensionId, extension_id) } } };
    }
    fn removeExtension(_: *World) ?api.MutationCall {
        return .{ .extensions = .{ .remove = .{ .id = text(api.ExtensionId, extension_id) } } };
    }
};

/// An install or an enable of the extension on `computer`, as shown with its manifest's digest.
fn extensionChange(comptime which: enum { install, enable }, computer: api.ComputerId) api.MutationCall {
    const change: api.ExtensionInstall = .{ .computer = computer, .id = text(api.ExtensionId, extension_id), .shown_digest = extension_digest };
    return .{ .extensions = switch (which) {
        .install => .{ .install = change },
        .enable => .{ .enable = change },
    } };
}

/// What the driver says every import sent.
const import_summary: api.ImportSummary = .{ .files = 12, .dirs = 3, .links = 0, .bytes = 40_960, .skipped_ignored = 2, .skipped_env = 1, .skipped_links_outside = 0, .skipped_special = 0, .skipped_unreadable = 0, .repositories = 0, .ssh_remotes = 1, .remotes_rewritten = 0, .credentials_removed = 0, .attempts = 1 };

fn importSpec(source: []const u8, dest: []const u8) api.ImportSpec {
    return .{ .source = text(api.Path, source), .dest = text(api.GuestPath, dest), .include_ignored = false, .include_env = false, .https_remotes = false };
}

/// The scripted history.
const scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    // Ports pre-granted on a stopped computer; what its helper reports while it starts is
    // opened once the start ends, then a forward and the preview are opened by hand.
    .{ .call = script.grantPorts },
    .{ .call = script.startMain },
    .listeners_reported,
    .{ .drive = .{} },
    .{ .drive = .{} },
    .{ .call = script.openPort },
    .{ .call = script.openSecondPort },
    .{ .drive = .{} },
    .{ .call = script.importMain },
    .{ .drive = .{} },
    .{ .call = script.setupCopyIn },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .source_line,
    .source_line,
    .{ .call = script.addFirst },
    .{ .call = script.addSecond },
    .{ .call = script.addSecretInHost },
    .{ .call = script.addNamedByOwnBase64 },
    .{ .call = script.addNamedLikeSecond },
    .{ .call = script.attachFirst },
    .{ .drive = .{} },
    .{ .call = script.allowHost },
    .{ .drive = .{} },
    .{ .call = script.installExtension },
    .{ .drive = .{} },
    .{ .call = script.disableExtension },
    .{ .drive = .{} },
    .{ .call = script.enableExtension },
    .{ .drive = .{} },
    .{ .call = script.disableExtension },
    .{ .drive = .{} },
    .{ .call = script.removeExtension },
    .{ .call = script.checkpointFirst },
    .{ .drive = .{} },
    .{ .tick = 2 * std.time.ns_per_s },
    .{ .call = script.checkpointSecond },
    .{ .drive = .{} },
    .{ .call = script.checkpointSecretLabel },
    .{ .call = script.restoreFirst },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .save,
    .{ .call = script.checkpointPlain },
    .{ .drive = .{} },
    .source_line,
    .{ .call = script.forkSecretName },
    .{ .call = script.forkSecond },
    .{ .drive = .{} },
    .link_requested_plain,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .link_requested_plain_second,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .port_finished,
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .link_requested,
    .link_requested_escaped,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .call = script.setupSecretName },
    .{ .call = script.allowSecretHost },
    .{ .call = script.revokeSecretHost },
    .{ .wall = 1_700_000_000_000_000_000 },
    .{ .tick = 61 * std.time.ns_per_s },
    .{ .call = script.detachFirst },
    .{ .drive = .{} },
    .{ .call = script.deleteSecond },
    .{ .drive = .{} },
    .{ .call = script.dropFork },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .save,
};

/// The histories of ports reached from your Mac that the protocol's model names
/// (`PortsReached.tla`). `main` runs with the pre-granted 3000 and your forward of 5173 open.
const ports_open = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.grantPorts },
    .{ .call = script.startMain },
    .listeners_reported,
    .{ .drive = .{} },
    .{ .drive = .{} },
    .{ .call = script.openPort },
    .{ .drive = .{} },
};
/// A stop that fails with ports open (`HStopRefuse`): its closes, left out with their driver
/// while it fails, end after it; the computer runs on, and the pre-grant opens 3000 again.
const ports_stop_fails = [_]Action{
    .{ .call = script.stopMain },
    .{ .drive = .{ .stop = .{ .failed = .failed }, .closes = false } },
    .{ .drive = .{} },
    .{ .drive = .{} },
};
/// A stop that gives up with ports open (`DStopGiveUp`): the helper may live on, and its exit
/// then stops the computer, its listeners gone and its pre-grants kept.
const ports_stop_gives_up = [_]Action{
    .{ .call = script.openPort },
    .{ .drive = .{} },
    .{ .call = script.stopMain },
    .{ .drive = .{ .stop = .gave_up, .closes = false } },
    .{ .drive = .{} },
    .{ .observe = script.helperExited },
    .{ .drive = .{} },
};
/// Grant, listener, stop, start and the listener again while the row of the run before still
/// closes (`PreGrantRealisedIfNoFault`): the port opens once that row goes.
const ports_start_while_closing = [_]Action{
    .{ .call = script.startMain },
    .listeners_reported,
    .{ .drive = .{} },
    .{ .drive = .{} },
    .{ .call = script.stopMain },
    .{ .drive = .{ .closes = false } },
    .{ .call = script.startMain },
    .{ .drive = .{ .closes = false } },
    .listeners_reported,
};
const ports_old_row_closes = [_]Action{
    .{ .drive = .{} },
    .{ .drive = .{} },
};
/// The helper crashes with a port open, one opening and one closing (`HCrash`, then
/// `EObserveExit`): the engine learns it from the exit, and every row goes.
const ports_helper_crashes = [_]Action{
    .{ .call = script.openSecondPort },
    .{ .drive = .{} },
    .{ .call = script.closePreview },
    .{ .call = script.openPort },
    .{ .observe = script.helperExited },
    .{ .drive = .{} },
    .save,
};
const ports_scenario = ports_open ++ ports_stop_fails ++ ports_stop_gives_up ++ ports_start_while_closing ++ ports_old_row_closes ++ ports_helper_crashes;

/// `main` is paused for a full disk and saved so twice, resumed, which has both saves and the log
/// written anew in the older format, and paused again with no cause named (`OldOpens`).
const paused_scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.startMain },
    .{ .drive = .{} },
    .{ .observe = script.pausedFull },
    .save,
    .save,
    .link_requested_plain,
    .{ .call = script.resumeMain },
    .{ .drive = .{} },
    .link_requested_plain_second,
    .{ .observe = script.pausedUncaused },
    .{ .call = script.resumeMain },
    .{ .drive = .{} },
    .{ .observe = script.pausedFull },
    .{ .call = script.stopMain },
    .{ .drive = .{} },
};

/// The history the run with stops is held to: a checkpoint made while another is asked for and a
/// port opened; two ports open, one closed by what a program said and one by a call; a link
/// approved, which opens its callback port, one denied and one expired; a restore, a fork and a
/// drop; and no text that holds a secret's value, which a stop takes out of the vault until it is
/// given again. `stop_kinds` names the events whose lines it must write.
const stop_scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.grantPorts },
    .{ .call = script.startMain },
    .listeners_reported,
    .{ .drive = .{} },
    // The pre-granted port and a forward are being opened, then revoked and closing, while
    // the engine may stop at any call.
    .{ .call = script.openPort },
    .{ .drive = .{} },
    .{ .call = script.revokePorts },
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .{ .call = script.importMain },
    .{ .drive = .{} },
    .{ .call = script.allowHost },
    .{ .drive = .{} },
    .{ .call = script.checkpointFirst },
    .{ .drive = .{} },
    .{ .call = script.checkpointSecond },
    .link_requested_plain,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .link_requested_plain_second,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .drive = .{} },
    .port_finished,
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .link_requested_plain,
    .{ .call = script.approveLink },
    // The program says the callback port is done before the driver answers its opening: it
    // closes once the answer comes.
    .port_finished,
    .{ .drive = .{} },
    .link_requested_plain,
    .{ .call = random.denyLink },
    .{ .call = script.restoreFirst },
    .{ .drive = .{} },
    .{ .drive = .{} },
    // Asked after the restore, which cancels what the run before it asked: this one expires.
    .link_requested_plain,
    .{ .call = script.checkpointPlain },
    .{ .drive = .{ .answer_percent = 0 } },
    .{ .call = script.forkSecond },
    .{ .drive = .{} },
    .{ .tick = 61 * std.time.ns_per_s },
    .{ .tick = 11 * 60 * std.time.ns_per_s },
    .{ .call = script.dropFork },
    .{ .drive = .{} },
    .{ .drive = .{} },
};

/// A history whose `engine/` is lost and put back (`RavineBoundaryV2`): two secrets added; the
/// state lost, as a Mac restored without `engine/` would leave it; a new history in which a
/// program asks to open a URL holding both values before any secret holds them, then the same
/// names are added with each other's values, under the same numbers; then the first `engine/`
/// put back. Every secret only ever gets its own value, and no value is ever written.
const rebuild_scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.startMain },
    .{ .drive = .{} },
    .{ .call = script.addFirst },
    .{ .call = script.addSecond },
    .link_requested,
    .{ .call = script.checkpointFirst },
    .{ .drive = .{} },
    .lose_engine,
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.startMain },
    .{ .drive = .{} },
    .link_requested_any,
    .{ .call = script.addFirstSwapped },
    .{ .call = script.addSecondSwapped },
    .link_requested_any,
    .put_back,
    .link_requested_any,
    .{ .call = script.deleteSecond },
    .{ .drive = .{} },
    .link_requested_any,
    .lose_engine,
    .put_back,
    .link_requested_any,
};

/// The boundary of `main` writes lines, and nothing else is written after them.
const source_scenario = [_]Action{ .register, .{ .call = script.setupMain }, .{ .drive = .{} }, .source_line, .source_line };

/// Runs `actions` on a fresh machine, then stops it as `end` says and checks the next start.
pub fn runActions(gpa: Allocator, opts: Options, actions: []const Action, fault: ?sim_sys.Fault, end: ?sim_sys.Crash, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    machine.fault = fault;
    for (actions) |action| w.run(action) catch break;
    w.finish(end);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    return w.violation;
}

/// Runs the scripted history on a fresh machine, with a fault, then stops the machine as `end`
/// says and checks what the next start finds. A fault that struck no call of the history is
/// `FaultNotStruck`: the run would show nothing about it.
pub fn runScenario(gpa: Allocator, opts: Options, fault: ?sim_sys.Fault, end: ?sim_sys.Crash, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    machine.fault = fault;
    var struck = false;
    for (opts.history) |action| {
        w.run(action) catch break;
        struck = struck or machine.fault == null;
    }
    struck = struck or machine.fault == null;
    w.finish(end);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    if (fault != null) {
        if (!struck) return error.FaultNotStruck;
        stats.faults_struck += 1;
    }
    return w.violation;
}

const CompactState = struct {
    history: core.ids.HistoryId,
    last_input: u64,
    awake_ns: u64,
    next: @FieldType(core.State, "next"),
    next_ask_line: u32,
    ask_gather_ns: u64,
    realise_due: bool,
    host_port_from: u16,
    ring_last: u64,
    ring_clients_from: u64,
    list_lens: [list_fields.len]u16,
    payload: []u8,

    const list_fields = blk: {
        const s = @typeInfo(core.State).@"struct";
        var count: usize = 0;
        for (s.field_types) |F| {
            if (@typeInfo(F) == .@"struct" and @hasDecl(F, "Item")) count += 1;
        }
        var names: [count][]const u8 = undefined;
        var idx: usize = 0;
        for (s.field_names, s.field_types) |fname, F| {
            if (@typeInfo(F) == .@"struct" and @hasDecl(F, "Item")) {
                names[idx] = fname;
                idx += 1;
            }
        }
        break :blk names;
    };

    comptime {
        const handled = [_][]const u8{
            "history",
            "last_input",
            "awake_ns",
            "next",
            "next_ask_line",
            "ask_gather_ns",
            "realise_due",
            "host_port_from",
            "ring",
        };
        const s = @typeInfo(core.State).@"struct";
        for (s.field_names, s.field_types) |fname, F| {
            const is_list = @typeInfo(F) == .@"struct" and @hasDecl(F, "Item");
            var found = is_list;
            if (!found) {
                for (handled) |h| if (std.mem.eql(u8, fname, h)) {
                    found = true;
                    break;
                };
            }
            if (!found) @compileError("CompactState missing core.State field: " ++ fname);
        }
    }

    fn pack(gpa: Allocator, src: *const core.State) error{OutOfMemory}!CompactState {
        var list_lens: [list_fields.len]u16 = undefined;
        var total_bytes: usize = 0;
        inline for (list_fields, 0..) |fname, i| {
            const list = &@field(src.*, fname);
            list_lens[i] = list.len;
            total_bytes += @as(usize, list.len) * @sizeOf(@TypeOf(list.*).Item);
        }
        const ring_count: usize = if (src.ring.last == 0) 0 else @intCast(src.ring.last - src.ring.oldest() + 1);
        total_bytes += ring_count * @sizeOf(api.EventRecord);
        const payload = try gpa.alloc(u8, total_bytes);
        var off: usize = 0;
        inline for (list_fields, 0..) |fname, i| {
            const list = &@field(src.*, fname);
            const slice = list.items[0..list_lens[i]];
            const bytes = std.mem.sliceAsBytes(slice);
            @memcpy(payload[off..][0..bytes.len], bytes);
            off += bytes.len;
        }
        if (src.ring.last > 0) {
            var seq = src.ring.oldest();
            while (seq <= src.ring.last) : (seq += 1) {
                const slot = &src.ring.slots[@intCast(seq % core.events.capacity)];
                const bytes = std.mem.asBytes(slot);
                @memcpy(payload[off..][0..bytes.len], bytes);
                off += bytes.len;
            }
        }
        std.debug.assert(off == total_bytes);
        return .{
            .history = src.history,
            .last_input = src.last_input,
            .awake_ns = src.awake_ns,
            .next = src.next,
            .next_ask_line = src.next_ask_line,
            .ask_gather_ns = src.ask_gather_ns,
            .realise_due = src.realise_due,
            .host_port_from = src.host_port_from,
            .ring_last = src.ring.last,
            .ring_clients_from = src.ring.clients_from,
            .list_lens = list_lens,
            .payload = payload,
        };
    }

    fn deinit(self: *const CompactState, gpa: Allocator) void {
        gpa.free(self.payload);
    }

    fn unpack(self: *const CompactState, dst: *core.State) void {
        dst.history = self.history;
        dst.last_input = self.last_input;
        dst.awake_ns = self.awake_ns;
        dst.next = self.next;
        dst.next_ask_line = self.next_ask_line;
        dst.ask_gather_ns = self.ask_gather_ns;
        dst.realise_due = self.realise_due;
        dst.host_port_from = self.host_port_from;
        dst.ring.last = self.ring_last;
        dst.ring.clients_from = self.ring_clients_from;
        var off: usize = 0;
        inline for (list_fields, 0..) |fname, i| {
            const list = &@field(dst.*, fname);
            list.len = self.list_lens[i];
            const byte_len = @as(usize, self.list_lens[i]) * @sizeOf(@TypeOf(list.*).Item);
            @memcpy(std.mem.sliceAsBytes(list.items[0..list.len]), self.payload[off..][0..byte_len]);
            off += byte_len;
        }
        if (dst.ring.last > 0) {
            var seq = dst.ring.oldest();
            while (seq <= dst.ring.last) : (seq += 1) {
                const slot = &dst.ring.slots[@intCast(seq % core.events.capacity)];
                const byte_len = @sizeOf(api.EventRecord);
                @memcpy(std.mem.asBytes(slot), self.payload[off..][0..byte_len]);
                off += byte_len;
            }
        }
        std.debug.assert(off == self.payload.len);
    }
};

const ScopeSnap = struct {
    dir: sys.PathBuf,
    dir_len: usize,
    computer: u64,
    segment_size_max: u64,
    fd: sys.Fd,
    segment: u32,
    head_segment: u32,
    size: u64,
    next_seq: u64,
    prev: [32]u8,
    last_time_ns: ?i64,
    last_engine_event: u64,
    dirty: bool,
    head_file: ?recorder.Head,
    head_file_unsure: bool,
    cut_due: bool,
    mark: recorder.Scope.Mark,
    settled: bool,
    flushes: u64,
    backs: u64,
    forgets_failed_flush: bool,
    skips_flush: bool,
    blocks: []const recorder.Block,
    blocks_unreserved: u64,
    standing: ?recorder.counts.Standing,

    fn capture(gpa: Allocator, s: *const recorder.Scope) error{OutOfMemory}!ScopeSnap {
        var out: ScopeSnap = .{
            .dir = undefined,
            .dir_len = s.dir_len,
            .computer = s.computer,
            .segment_size_max = s.segment_size_max,
            .fd = s.fd,
            .segment = s.segment,
            .head_segment = s.head_segment,
            .size = s.size,
            .next_seq = s.next_seq,
            .prev = s.prev,
            .last_time_ns = s.last_time_ns,
            .last_engine_event = s.last_engine_event,
            .dirty = s.dirty,
            .head_file = s.head_file,
            .head_file_unsure = s.head_file_unsure,
            .cut_due = s.cut_due,
            .mark = s.mark,
            .settled = s.settled,
            .flushes = s.flushes,
            .backs = s.backs,
            .forgets_failed_flush = s.forgets_failed_flush,
            .skips_flush = s.skips_flush,
            .blocks = try gpa.dupe(recorder.Block, s.blocks.items),
            .blocks_unreserved = s.blocks_unreserved,
            .standing = if (s.standing) |st| st.* else null,
        };
        @memcpy(out.dir[0 .. s.dir_len + 1], s.dir[0 .. s.dir_len + 1]);
        return out;
    }

    fn deinit(self: *const ScopeSnap, gpa: Allocator) void {
        gpa.free(self.blocks);
    }

    fn restore(self: *const ScopeSnap, gpa: Allocator, ops: *const sys.Sys, scratch: *recorder.Scratch) error{OutOfMemory}!recorder.Scope {
        var blocks: std.ArrayList(recorder.Block) = .empty;
        errdefer blocks.deinit(gpa);
        // `Scope.appendLine` asserts `blocks.capacity > blocks.items.len`.
        try blocks.ensureTotalCapacity(gpa, @max(1024, self.blocks.len + 1));
        blocks.appendSliceAssumeCapacity(self.blocks);
        const standing: ?*recorder.counts.Standing = if (self.standing) |st| blk: {
            const p = try gpa.create(recorder.counts.Standing);
            p.* = st;
            break :blk p;
        } else null;
        var out: recorder.Scope = .{
            .gpa = gpa,
            .ops = ops,
            .dir = undefined,
            .dir_len = self.dir_len,
            .computer = self.computer,
            .segment_size_max = self.segment_size_max,
            .fd = self.fd,
            .segment = self.segment,
            .head_segment = self.head_segment,
            .size = self.size,
            .next_seq = self.next_seq,
            .prev = self.prev,
            .last_time_ns = self.last_time_ns,
            .last_engine_event = self.last_engine_event,
            .dirty = self.dirty,
            .head_file = self.head_file,
            .head_file_unsure = self.head_file_unsure,
            .cut_due = self.cut_due,
            .mark = self.mark,
            .settled = self.settled,
            .flushes = self.flushes,
            .backs = self.backs,
            .forgets_failed_flush = self.forgets_failed_flush,
            .skips_flush = self.skips_flush,
            .blocks = blocks,
            .scratch = scratch,
            .blocks_unreserved = self.blocks_unreserved,
            .standing = standing,
        };
        @memcpy(out.dir[0 .. self.dir_len + 1], self.dir[0 .. self.dir_len + 1]);
        return out;
    }
};

const VaultEntrySnap = struct {
    index: usize,
    kind: secret_vault.Kind,
    id: api.SecretId,
    bytes: []u8,
};

const ComputerScopeSnap = struct {
    computer: u64,
    scope: ScopeSnap,
};

const CountsSnap = struct {
    computer: u64,
    counts: recorder.counts.Counts(recorder.counts.ScopeLog),
    has_guard: bool,
};

const RuntimeSnap = struct {
    dir_root: sys.PathBuf,
    dir_root_len: usize,
    dir_lock_fd: sys.Fd,
    dir_locked: sys.Info,
    state: CompactState,
    store_save: u64,
    store_slots: u64,
    store_log_fd: sys.Fd,
    store_newest: @FieldType(loop.store_mod.Store, "newest"),
    store_save_every: u32,
    store_replayed: usize,
    store_last_wall_ns: i64,
    store_dropped_torn_tail: bool,
    store_migrated: bool,
    store_newest_format: bool,
    vault_entries: []VaultEntrySnap,
    vault_total_entries: usize,
    uses_own_keychain: bool,
    own_keychain: keychain.Memory,
    rec_history: u128,
    rec_root: sys.PathBuf,
    rec_root_len: usize,
    rec_engine_scope: ScopeSnap,
    rec_computers: []ComputerScopeSnap,
    rec_used: std.AutoHashMapUnmanaged(u64, u64),
    rec_tick: u64,
    rec_segment_size_max: u64,
    rec_unlabelled_catch_up: bool,
    rec_counts: []CountsSnap,
    rec_gated: bool,
    rec_pending_cuts: @FieldType(loop.recording.Recording, "pending_cuts"),
    seal_key: [32]u8,
    item_digest_only: bool,
    awake_base: u64,
    awake_at_start: u64,
    clock_due: ?u64,
    crash_after_flushes: ?u64,
    record_behind: bool,
    later_unkept: bool,
    had: @FieldType(Runtime, "had"),
    inputs_flushed: u64,

    fn capture(gpa: Allocator, rt: *Runtime) error{OutOfMemory}!RuntimeSnap {
        var state = try CompactState.pack(gpa, rt.store.state);
        errdefer state.deinit(gpa);

        var v_list: std.ArrayList(VaultEntrySnap) = .empty;
        errdefer {
            for (v_list.items) |ve| gpa.free(ve.bytes);
            v_list.deinit(gpa);
        }
        for (rt.vault.entries.items, 0..) |e, idx| {
            if (!e.used) continue;
            const copy = try gpa.dupe(u8, e.bytes[0..e.len]);
            v_list.append(gpa, .{ .index = idx, .kind = e.kind, .id = e.id, .bytes = copy }) catch |err| {
                gpa.free(copy);
                return err;
            };
        }
        const vault_entries = try v_list.toOwnedSlice(gpa);
        errdefer {
            for (vault_entries) |ve| gpa.free(ve.bytes);
            gpa.free(vault_entries);
        }

        var own_kc = try rt.own_keychain.clone(gpa);
        errdefer own_kc.deinit();

        const rec = &rt.recording;
        const engine_scope = try ScopeSnap.capture(gpa, &rec.engine_scope);
        errdefer engine_scope.deinit(gpa);

        var c_list = try gpa.alloc(ComputerScopeSnap, rec.computers.count());
        var c_built: usize = 0;
        errdefer {
            for (c_list[0..c_built]) |*cs| cs.scope.deinit(gpa);
            gpa.free(c_list);
        }
        for (rec.computers.keys(), rec.computers.values()) |cid, scope_ptr| {
            c_list[c_built] = .{ .computer = cid, .scope = try ScopeSnap.capture(gpa, scope_ptr) };
            c_built += 1;
        }

        var rec_used = try rec.used.clone(gpa);
        errdefer rec_used.deinit(gpa);

        var cnt_list = try gpa.alloc(CountsSnap, rec.counts.count());
        errdefer gpa.free(cnt_list);
        for (rec.counts.keys(), rec.counts.values(), 0..) |cid, sc_ptr, i| {
            cnt_list[i] = .{
                .computer = cid,
                .counts = sc_ptr.counts,
                .has_guard = sc_ptr.log.guard != null,
            };
        }

        var out: RuntimeSnap = .{
            .dir_root = undefined,
            .dir_root_len = rt.dir.root_len,
            .dir_lock_fd = rt.dir.lock_fd,
            .dir_locked = rt.dir.locked,
            .state = state,
            .store_save = rt.store.save,
            .store_slots = rt.store.slots,
            .store_log_fd = rt.store.log_fd,
            .store_newest = rt.store.newest,
            .store_save_every = rt.store.save_every,
            .store_replayed = rt.store.replayed,
            .store_last_wall_ns = rt.store.last_wall_ns,
            .store_dropped_torn_tail = rt.store.dropped_torn_tail,
            .store_migrated = rt.store.migrated,
            .store_newest_format = rt.store.newest_format,
            .vault_entries = vault_entries,
            .vault_total_entries = rt.vault.entries.items.len,
            .uses_own_keychain = rt.keychain == &rt.own_keychain_iface,
            .own_keychain = own_kc,
            .rec_history = rec.history,
            .rec_root = undefined,
            .rec_root_len = rec.root_len,
            .rec_engine_scope = engine_scope,
            .rec_computers = c_list,
            .rec_used = rec_used,
            .rec_tick = rec.tick,
            .rec_segment_size_max = rec.segment_size_max,
            .rec_unlabelled_catch_up = rec.unlabelled_catch_up,
            .rec_counts = cnt_list,
            .rec_gated = rec.gated,
            .rec_pending_cuts = rec.pending_cuts,
            .seal_key = rt.seal_key,
            .item_digest_only = rt.item_digest_only,
            .awake_base = rt.awake_base,
            .awake_at_start = rt.awake_at_start,
            .clock_due = rt.clock_due,
            .crash_after_flushes = rt.crash_after_flushes,
            .record_behind = rt.record_behind,
            .later_unkept = rt.later_unkept,
            .had = rt.had,
            .inputs_flushed = rt.stats.inputs_flushed,
        };
        @memcpy(out.dir_root[0 .. rt.dir.root_len + 1], rt.dir.root[0 .. rt.dir.root_len + 1]);
        @memcpy(out.rec_root[0 .. rec.root_len + 1], rec.root[0 .. rec.root_len + 1]);
        return out;
    }

    fn deinit(self: *RuntimeSnap, gpa: Allocator) void {
        self.state.deinit(gpa);
        for (self.vault_entries) |ve| gpa.free(ve.bytes);
        gpa.free(self.vault_entries);
        self.own_keychain.deinit();
        self.rec_engine_scope.deinit(gpa);
        for (self.rec_computers) |*cs| cs.scope.deinit(gpa);
        gpa.free(self.rec_computers);
        self.rec_used.deinit(gpa);
        gpa.free(self.rec_counts);
    }

    fn restore(self: *RuntimeSnap, gpa: Allocator, w: *World, buffers: loop.runtime.Buffers, worker_scratch: ?*WorkerScratch) error{OutOfMemory}!*Runtime {
        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);

        const slot_buf = try gpa.create([core.limits.log_slot_size]u8);
        errdefer gpa.destroy(slot_buf);

        var vault = try secret_vault.Vault.initWithBase(gpa, buffers.vault_base);
        errdefer vault.deinit();
        var target_entries = self.vault_total_entries;
        for (self.vault_entries) |ve| {
            if (ve.index + 1 > target_entries) target_entries = ve.index + 1;
        }
        try vault.entries.ensureTotalCapacity(gpa, target_entries);
        while (vault.entries.items.len < target_entries) {
            const extra = try gpa.create(secret_vault.Entry);
            extra.used = false;
            extra.len = 0;
            std.crypto.secureZero(u8, &extra.bytes);
            vault.entries.appendAssumeCapacity(extra);
        }
        for (self.vault_entries) |ve| {
            const e = vault.entries.items[ve.index];
            e.used = true;
            e.kind = ve.kind;
            e.id = ve.id;
            @memcpy(e.bytes[0..ve.bytes.len], ve.bytes);
            e.len = @intCast(ve.bytes.len);
            e.forms.fill(e.bytes[0..e.len]);
        }

        var own_kc = try self.own_keychain.clone(std.heap.c_allocator);
        errdefer own_kc.deinit();

        const scratch = if (worker_scratch) |ws| ws.acquire() else try recorder.Scratch.init(gpa);
        errdefer scratch.deinit();

        const engine_scope = try self.rec_engine_scope.restore(gpa, &w.ops, scratch);
        errdefer {
            var tmp_es = engine_scope;
            if (tmp_es.standing) |st| gpa.destroy(st);
            tmp_es.blocks.deinit(gpa);
        }

        var computers: std.AutoArrayHashMapUnmanaged(u64, *recorder.Scope) = .empty;
        errdefer {
            for (computers.values()) |s| {
                if (s.standing) |st| gpa.destroy(st);
                s.blocks.deinit(gpa);
                gpa.destroy(s);
            }
            computers.deinit(gpa);
        }
        try computers.ensureTotalCapacity(gpa, @max(core.limits.computers, self.rec_computers.len));
        for (self.rec_computers) |*cs| {
            const sp = try gpa.create(recorder.Scope);
            errdefer gpa.destroy(sp);
            sp.* = try cs.scope.restore(gpa, &w.ops, scratch);
            computers.putAssumeCapacity(cs.computer, sp);
        }

        var used = try self.rec_used.clone(gpa);
        errdefer used.deinit(gpa);
        if (used.capacity() < core.limits.computers) {
            try used.ensureTotalCapacity(gpa, core.limits.computers);
        }

        self.state.unpack(buffers.store.state);
        buffers.outputs.* = .{};

        rt.* = .{
            .gpa = gpa,
            .ops = &w.ops,
            .dir = .{
                .ops = &w.ops,
                .root = undefined,
                .root_len = self.dir_root_len,
                .lock_fd = self.dir_lock_fd,
                .locked = self.dir_locked,
            },
            .store = .{
                .gpa = gpa,
                .dir = &rt.dir,
                .ops = &w.ops,
                .state = buffers.store.state,
                .save = self.store_save,
                .slots = self.store_slots,
                .log_fd = self.store_log_fd,
                .newest = self.store_newest,
                .save_every = self.store_save_every,
                .state_buf = buffers.store.state_buf,
                .slot_buf = slot_buf,
                .owns_buffers = false,
                .replayed = self.store_replayed,
                .last_wall_ns = self.store_last_wall_ns,
                .dropped_torn_tail = self.store_dropped_torn_tail,
                .migrated = self.store_migrated,
                .newest_format = self.store_newest_format,
            },
            .vault = vault,
            .keychain = undefined,
            .own_keychain = own_kc,
            .own_keychain_iface = undefined,
            .recording = .{
                .gpa = gpa,
                .dir = &rt.dir,
                .vault = &rt.vault,
                .history = self.rec_history,
                .root = undefined,
                .root_len = self.rec_root_len,
                .engine_scope = engine_scope,
                .computers = computers,
                .used = used,
                .tick = self.rec_tick,
                .segment_size_max = self.rec_segment_size_max,
                .unlabelled_catch_up = self.rec_unlabelled_catch_up,
                .name_key = loop.datadir.nameKey(&self.seal_key),
                .scratch = scratch,
                .counts = .empty,
                .gated = self.rec_gated,
                .pending_cuts = self.rec_pending_cuts,
            },
            .seal_key = self.seal_key,
            .item_digest_only = self.item_digest_only,
            .outputs = buffers.outputs,
            .body_buf = buffers.body_buf,
            .request = buffers.request,
            .owns_buffers = false,
            .awake_base = self.awake_base,
            .awake_at_start = self.awake_at_start,
            .clock_due = self.clock_due,
            .crash_after_flushes = self.crash_after_flushes,
            .record_behind = self.record_behind,
            .later_unkept = self.later_unkept,
            .had = self.had,
            .stats = .{ .inputs_flushed = self.inputs_flushed },
        };
        @memcpy(rt.dir.root[0 .. self.dir_root_len + 1], self.dir_root[0 .. self.dir_root_len + 1]);
        @memcpy(rt.recording.root[0 .. self.rec_root_len + 1], self.rec_root[0 .. self.rec_root_len + 1]);
        rt.own_keychain_iface = rt.own_keychain.keychain();
        rt.keychain = if (self.uses_own_keychain) &rt.own_keychain_iface else &w.kc_iface;

        // `rt` is now at its final heap address, so `errdefer` can safely tear down `counts` without
        // leaving dangling `counts` entries.
        errdefer {
            for (rt.recording.counts.values()) |sc| gpa.destroy(sc);
            rt.recording.counts.deinit(gpa);
            if (rt.recording.counts_fields) |fields| gpa.free(fields);
        }
        try rt.recording.counts.ensureTotalCapacity(gpa, self.rec_counts.len);
        const fields: []u8 = if (self.rec_counts.len == 0) &.{} else blk: {
            rt.recording.counts_fields = try gpa.alloc(u8, 8 * recorder.counts.frame_size_max);
            break :blk rt.recording.counts_fields.?;
        };
        for (self.rec_counts) |*cs| {
            const sc = try gpa.create(loop.recording.ScopeCounts);
            errdefer gpa.destroy(sc);
            const scope_ptr = rt.recording.computers.get(cs.computer).?;
            sc.log = .{
                .scope = scope_ptr,
                .guard = if (cs.has_guard) rt.recording.guardIn(rt.recording.scratch.allocator()) else null,
                .gate = &rt.recording.gated,
            };
            sc.counts = cs.counts;
            sc.counts.log = &sc.log;
            sc.counts.fields_fba = .init(fields);
            rt.recording.counts.putAssumeCapacity(cs.computer, sc);
        }

        return rt;
    }
};

const ActionSnapshot = struct {
    action_idx: usize,
    start_call: u64,
    end_call: u64,
    machine: SimSys,
    lying: sys.Sys.VTable,
    rng: std.Random.DefaultPrng,
    step: u64,
    drive_limit: u64,
    harness_calls: u64,
    history: ?api.HistoryId,
    digests: [][32]u8,
    acked: u64,
    applied: u64,
    answered: ?Answer,
    adding: ?usize,
    secret_before: u64,
    given: [value_names.len]bool,
    owners: []Owner,
    kc: keychain.Memory,
    src_count: ?u64,
    src_sent: u64,
    src_acked: u64,
    src_hello_owed: bool,
    went_on: bool,
    call_failed: bool,
    receipts_seen: std.AutoHashMapUnmanaged(ReceiptKey, u64),
    made_aside: std.AutoHashMapUnmanaged(u64, void),
    made: std.AutoHashMapUnmanaged(u64, void),
    session: ?u64,
    next_number: u64,
    proc: ?RuntimeSnap,

    fn capture(gpa: Allocator, machine: *const SimSys, w: *World, action_idx: usize, start_call: u64) error{OutOfMemory}!ActionSnapshot {
        var cloned_machine = try machine.clone(gpa);
        errdefer cloned_machine.deinit();
        const digests = try gpa.dupe([32]u8, w.digests.items);
        errdefer gpa.free(digests);
        const owners = try gpa.dupe(Owner, w.owners.items);
        errdefer gpa.free(owners);
        var kc = try w.kc.clone(gpa);
        errdefer kc.deinit();
        var receipts_seen = try w.receipts_seen.clone(gpa);
        errdefer receipts_seen.deinit(gpa);
        var made_aside = try w.made_aside.clone(gpa);
        errdefer made_aside.deinit(gpa);
        var made = try w.made.clone(gpa);
        errdefer made.deinit(gpa);
        const proc: ?RuntimeSnap = if (w.proc) |p| try RuntimeSnap.capture(gpa, p) else null;

        return .{
            .action_idx = action_idx,
            .start_call = start_call,
            .end_call = start_call,
            .machine = cloned_machine,
            .lying = w.lying,
            .rng = w.rng,
            .step = w.step,
            .drive_limit = w.drive_limit,
            .harness_calls = w.harness_calls,
            .history = w.history,
            .digests = digests,
            .acked = w.acked,
            .applied = w.applied,
            .answered = w.answered,
            .adding = w.adding,
            .secret_before = w.secret_before,
            .given = w.given,
            .owners = owners,
            .kc = kc,
            .src_count = w.src_count,
            .src_sent = w.src_sent,
            .src_acked = w.src_acked,
            .src_hello_owed = w.src_hello_owed,
            .went_on = w.went_on,
            .call_failed = w.call_failed,
            .receipts_seen = receipts_seen,
            .made_aside = made_aside,
            .made = made,
            .session = w.session,
            .next_number = w.next_number,
            .proc = proc,
        };
    }

    fn deinit(self: *ActionSnapshot, gpa: Allocator) void {
        if (self.proc) |*ps| ps.deinit(gpa);
        self.made.deinit(gpa);
        self.made_aside.deinit(gpa);
        self.receipts_seen.deinit(gpa);
        self.kc.deinit();
        gpa.free(self.owners);
        gpa.free(self.digests);
        self.machine.deinit();
    }
};

const SweepSnapshots = struct {
    total: u64,
    snaps: []ActionSnapshot,
    call_meta: []sim_sys.CallMeta,

    fn deinit(self: *SweepSnapshots, gpa: Allocator) void {
        for (self.snaps) |*s| s.deinit(gpa);
        gpa.free(self.snaps);
        gpa.free(self.call_meta);
    }
};

fn buildSweepSnapshots(gpa: Allocator, opts: Options) !SweepSnapshots {
    const buffers = try loop.runtime.Buffers.init(gpa);
    defer buffers.deinit(gpa);
    var o = opts;
    o.buffers = buffers;

    var trace_ops: std.ArrayList(sim_sys.CallMeta) = .empty;
    errdefer trace_ops.deinit(gpa);

    var machine: SimSys = .init(gpa, .{ .seed = o.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, o);
    defer w.deinit();
    w.watch();
    machine.trace_ops = &trace_ops;

    var snaps: std.ArrayList(ActionSnapshot) = .empty;
    errdefer {
        for (snaps.items) |*s| s.deinit(gpa);
        snaps.deinit(gpa);
    }
    try snaps.ensureTotalCapacity(gpa, o.history.len);

    for (o.history, 0..) |action, action_idx| {
        const start_call = machine.calls - w.harness_calls;
        var snap = try ActionSnapshot.capture(gpa, &machine, &w, action_idx, start_call);
        var kept = false;
        errdefer if (!kept) snap.deinit(gpa);

        w.run(action) catch break;
        const end_call = machine.calls - w.harness_calls;
        if (end_call > start_call) {
            snap.end_call = end_call;
            snaps.appendAssumeCapacity(snap);
            kept = true;
        } else {
            snap.deinit(gpa);
        }
    }
    machine.trace_ops = null;
    if (w.violation) |v| {
        std.debug.print("the history with no fault breaks {t}: {s}\n", .{ v.property, v.text() });
        return error.TestUnexpectedResult;
    }

    const total = machine.calls - w.harness_calls;
    std.debug.assert(trace_ops.items.len == total);

    return .{
        .total = total,
        .snaps = try snaps.toOwnedSlice(gpa),
        .call_meta = try trace_ops.toOwnedSlice(gpa),
    };
}

fn isPureReadQuery(meta: sim_sys.CallMeta) bool {
    return switch (meta.op) {
        .read, .pread, .stat, .fstat, .list_dir, .files_among, .realpath, .wall_clock, .awake_clock, .open_dir, .lock => true,
        .open => meta.no_write,
        .write, .pwrite, .truncate, .unlink, .rmdir, .rename, .rename_or_swap, .mkdir, .flush, .flush_dir => false,
    };
}

fn tornActsAsPreCrash(meta: sim_sys.CallMeta) bool {
    return switch (meta.op) {
        .write, .pwrite, .open => meta.no_write,
        else => true,
    };
}

/// Maps `(meta, effect)` to a canonical representative whose `SimSys.enter` transition is identical.
fn canonicalEffect(meta: sim_sys.CallMeta, effect: sim_sys.Effect) sim_sys.Effect {
    return switch (effect) {
        .fail => .fail,
        .fail_partial => switch (meta.op) {
            .write, .pwrite => if (meta.no_write) .fail else .fail_partial,
            else => .fail,
        },
        .fail_dropping => switch (meta.op) {
            .flush, .flush_dir => .fail_dropping,
            else => .fail,
        },
        .crash => .crash,
        .crash_partial, .crash_zero_fill, .crash_out_of_order => if (meta.pending_len == 0) .crash else effect,
        .crash_after => if (isPureReadQuery(meta) or (meta.pending_len == 0 and (meta.op == .flush or meta.op == .flush_dir or ((meta.op == .write or meta.op == .pwrite) and meta.no_write)))) .crash else effect,
        .torn => if (meta.pending_len == 0 and tornActsAsPreCrash(meta)) .crash else effect,
    };
}

fn hashVal(h: *sim_sys.StateHasher, val: anytype) void {
    const T = @TypeOf(val);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => h.update(&.{@intFromBool(val)}),
        .int, .comptime_int => h.update(std.mem.asBytes(&val)),
        .@"enum" => |e| hashVal(h, @as(e.tag_type, @backingInt(val))),
        .optional => {
            if (val) |x| {
                h.update(&.{1});
                hashVal(h, x);
            } else {
                h.update(&.{0});
            }
        },
        .array => |a| {
            if (a.child == u8) {
                h.update(&val);
            } else {
                for (&val) |*elem| hashVal(h, elem.*);
            }
        },
        .@"struct" => |s| {
            if (comptime @hasDecl(T, "text_kind") and @hasDecl(T, "slice")) {
                const sl = val.slice();
                hashVal(h, sl.len);
                h.update(sl);
                return;
            }
            if (comptime @hasDecl(T, "Item") and @hasField(T, "items") and @hasField(T, "len")) {
                const sl = val.constSlice();
                hashVal(h, sl.len);
                for (sl) |*elem| hashVal(h, elem.*);
                return;
            }
            inline for (s.field_names) |fname| {
                hashVal(h, @field(val, fname));
            }
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("hashVal unsupported untagged union: " ++ @typeName(T));
            hashVal(h, std.meta.activeTag(val));
            switch (val) {
                inline else => |payload| hashVal(h, payload),
            }
        },
        else => @compileError("hashVal unsupported type: " ++ @typeName(T)),
    }
}

fn hashKeychainMemory(m: *const keychain.Memory, h: *sim_sys.StateHasher) void {
    hashVal(h, m.locked);
    hashVal(h, m.refuse_writes);
    hashVal(h, m.refuse_new);
    hashVal(h, m.said_store);
    hashVal(h, m.items.count());
    var mix: sim_sys.StateHasher.SetMixer = .{};
    for (m.items.keys(), m.items.values()) |k, v| {
        var eh: sim_sys.StateHasher = .{};
        eh.int(k.len);
        eh.update(k);
        eh.int(v.len);
        eh.update(v);
        mix.add(&eh);
    }
    mix.finish(h);
}

fn hashScopeCanonical(machine: *const SimSys, canon_map: []const u32, h: *sim_sys.StateHasher, s: *const recorder.Scope) void {
    hashVal(h, s.computer);
    hashVal(h, s.dir_len);
    h.update(s.dir[0..s.dir_len]);
    hashVal(h, s.segment_size_max);
    machine.hashFd(s.fd, canon_map, h);
    hashVal(h, s.segment);
    hashVal(h, s.head_segment);
    hashVal(h, s.size);
    hashVal(h, s.next_seq);
    h.update(&s.prev);
    hashVal(h, s.last_time_ns);
    hashVal(h, s.last_engine_event);
    hashVal(h, s.dirty);
    hashVal(h, s.head_file);
    hashVal(h, s.head_file_unsure);
    hashVal(h, s.cut_due);
    hashVal(h, s.mark);
    hashVal(h, s.settled);
    hashVal(h, if (s.standing) |st| @as(?recorder.counts.Standing, st.*) else null);
    hashVal(h, s.blocks_unreserved);
    hashVal(h, s.blocks.items.len);
    for (s.blocks.items) |*blk| hashVal(h, blk.*);
}

fn hashWorldBody(
    h: *sim_sys.StateHasher,
    gpa: Allocator,
    machine: *const SimSys,
    w: *const World,
) error{OutOfMemory}![]u32 {
    const canon_map = try machine.hashCanonical(gpa, false, h);
    errdefer gpa.free(canon_map);

    hashVal(h, w.opts.planted);
    hashVal(h, w.opts.save_every);
    hashVal(h, w.opts.segment_size_max);
    hashVal(h, w.opts.stop_before_lines);
    hashVal(h, w.opts.keyed_answers);
    hashVal(h, w.opts.drop_restore_notice);
    hashVal(h, w.rng.s);
    hashVal(h, w.step);
    hashVal(h, w.drive_limit);
    hashVal(h, w.history);
    hashVal(h, w.acked);
    hashVal(h, w.applied);
    hashVal(h, w.answered);
    hashVal(h, w.adding);
    hashVal(h, w.secret_before);
    hashVal(h, w.given);
    hashVal(h, w.digests.items.len);
    for (w.digests.items) |d| h.update(&d);
    hashVal(h, w.owners.items.len);
    for (w.owners.items) |ow| hashVal(h, ow);
    hashKeychainMemory(&w.kc, h);
    hashVal(h, w.src_count);
    hashVal(h, w.src_sent);
    hashVal(h, w.src_acked);
    hashVal(h, w.src_hello_owed);
    hashVal(h, w.went_on);
    // It changes what follows for one plant alone.
    hashVal(h, w.opts.planted == .head_unflushed_after_failure and w.call_failed);
    hashVal(h, w.session);
    hashVal(h, w.next_number);

    hashVal(h, w.receipts_seen.count());
    {
        var mix: sim_sys.StateHasher.SetMixer = .{};
        var it = w.receipts_seen.iterator();
        while (it.next()) |e| {
            var eh: sim_sys.StateHasher = .{};
            eh.int(e.key_ptr.history);
            eh.int(e.key_ptr.computer);
            eh.int(e.key_ptr.checkpoint);
            eh.int(e.value_ptr.*);
            mix.add(&eh);
        }
        mix.finish(h);
    }

    inline for (.{ w.made, w.made_aside }) |map| {
        hashVal(h, map.count());
        var mix: sim_sys.StateHasher.SetMixer = .{};
        var kit = map.keyIterator();
        while (kit.next()) |kp| {
            var eh: sim_sys.StateHasher = .{};
            eh.int(kp.*);
            mix.add(&eh);
        }
        mix.finish(h);
    }

    return canon_map;
}

/// Seeds the machine's random choices from the hash of the state it is in. A state many histories
/// reach is walked on once, by whichever of them comes first: what follows must depend on the
/// state alone, never on that history's own seed.
fn reseed(machine: *SimSys, h: [16]u8) void {
    machine.prng = .init(std.mem.readInt(u64, h[0..8], .little));
}

/// Computes a 128-bit digest of the stopped-process retry state before
/// `World.ensureStarted` reopens `Runtime`.
fn canonicalPreHash(
    gpa: Allocator,
    machine: *const SimSys,
    w: *const World,
    tries: usize,
    is_made: bool,
    made: ?api.MutationCall,
) error{OutOfMemory}![16]u8 {
    var h: sim_sys.StateHasher = .{};
    const canon_map = try hashWorldBody(&h, gpa, machine, w);
    gpa.free(canon_map);
    hashVal(&h, tries);
    hashVal(&h, is_made);
    hashVal(&h, made);
    return h.final();
}

/// Computes a 128-bit digest of every mutable byte affecting subsequent actions
/// or recovery verification (`SimSys`, `World`, `Runtime`).
fn canonicalStateHash(gpa: Allocator, machine: *const SimSys, w: *const World) error{OutOfMemory}![16]u8 {
    var h: sim_sys.StateHasher = .{};
    const canon_map = try hashWorldBody(&h, gpa, machine, w);
    defer gpa.free(canon_map);

    hashVal(&h, w.proc != null);
    if (w.proc) |rt| {
        hashVal(&h, rt.dir.root_len);
        h.update(rt.dir.root[0..rt.dir.root_len]);
        // Hash `rt.dir.locked` consistently with `hash_mtime = false` and canonicalized inode.
        hashVal(&h, rt.dir.locked.dev);
        if (rt.dir.locked.ino < canon_map.len and canon_map[@intCast(rt.dir.locked.ino)] != std.math.maxInt(u32)) {
            hashVal(&h, @as(u8, 1));
            hashVal(&h, canon_map[@intCast(rt.dir.locked.ino)]);
        } else {
            hashVal(&h, @as(u8, 0));
            hashVal(&h, rt.dir.locked.ino);
        }
        hashVal(&h, rt.dir.locked.uid);
        hashVal(&h, rt.dir.locked.mode);
        hashVal(&h, rt.dir.locked.size);
        hashVal(&h, rt.dir.locked.kind);
        machine.hashFd(rt.dir.lock_fd, canon_map, &h);

        hashVal(&h, rt.store.save);
        hashVal(&h, rt.store.slots);
        hashVal(&h, rt.store.newest);
        hashVal(&h, rt.store.save_every);
        machine.hashFd(rt.store.log_fd, canon_map, &h);
        hashVal(&h, rt.store.last_wall_ns);
        hashVal(&h, rt.store.dropped_torn_tail);
        hashVal(&h, rt.store.migrated);
        hashVal(&h, rt.store.newest_format);
        const st_digest = api.digest(core.State, rt.store.state);
        h.update(&st_digest);

        h.update(&rt.seal_key);
        hashVal(&h, rt.item_digest_only);
        hashVal(&h, rt.awake_base);
        hashVal(&h, rt.awake_at_start);
        hashVal(&h, rt.clock_due);
        hashVal(&h, rt.crash_after_flushes);
        hashVal(&h, rt.record_behind);
        hashVal(&h, rt.later_unkept);
        hashVal(&h, rt.had.next);

        hashVal(&h, rt.vault.entries.items.len);
        var active_vault: usize = 0;
        for (rt.vault.entries.items, 0..) |e, idx| {
            if (!e.used) continue;
            active_vault += 1;
            hashVal(&h, idx);
            hashVal(&h, e.kind);
            hashVal(&h, e.id);
            hashVal(&h, e.len);
            h.update(e.bytes[0..e.len]);
        }
        hashVal(&h, active_vault);

        const uses_own = rt.keychain == &rt.own_keychain_iface;
        hashVal(&h, uses_own);
        if (uses_own) hashKeychainMemory(&rt.own_keychain, &h);

        const rec = &rt.recording;
        hashVal(&h, rec.history);
        hashVal(&h, rec.root_len);
        h.update(rec.root[0..rec.root_len]);
        hashVal(&h, rec.tick);
        hashVal(&h, rec.segment_size_max);
        hashVal(&h, rec.unlabelled_catch_up);
        hashVal(&h, rec.gated);
        for (&rec.pending_cuts) |*pc| {
            hashVal(&h, pc.len);
            if (pc.len > 0) {
                hashVal(&h, pc.computer);
                hashVal(&h, pc.op);
                for (pc.cuts[0..pc.len]) |cut| hashVal(&h, cut);
            }
        }
        hashScopeCanonical(machine, canon_map, &h, &rec.engine_scope);

        hashVal(&h, rec.computers.count());
        {
            var mix: sim_sys.StateHasher.SetMixer = .{};
            for (rec.computers.keys(), rec.computers.values()) |cid, sp| {
                var sh: sim_sys.StateHasher = .{};
                hashVal(&sh, cid);
                hashScopeCanonical(machine, canon_map, &sh, sp);
                mix.add(&sh);
            }
            mix.finish(&h);
        }

        hashVal(&h, rec.used.count());
        {
            var mix: sim_sys.StateHasher.SetMixer = .{};
            var uit = rec.used.iterator();
            while (uit.next()) |e| {
                var eh: sim_sys.StateHasher = .{};
                eh.int(e.key_ptr.*);
                eh.int(e.value_ptr.*);
                mix.add(&eh);
            }
            mix.finish(&h);
        }

        hashVal(&h, rec.counts.count());
        {
            var mix: sim_sys.StateHasher.SetMixer = .{};
            for (rec.counts.keys(), rec.counts.values()) |cid, sc| {
                var ch: sim_sys.StateHasher = .{};
                hashVal(&ch, cid);
                hashVal(&ch, sc.log.guard != null);
                hashVal(&ch, sc.counts.next_count);
                hashVal(&ch, sc.counts.slots);
                hashVal(&ch, sc.counts.kept.next_count);
                hashVal(&ch, sc.counts.kept.slots);
                // Where the counts are behind their scope, whatever either has counted so far.
                hashVal(&ch, sc.log.scope.flushes - sc.counts.seen.flushes);
                hashVal(&ch, sc.log.scope.backs - sc.counts.seen.backs);
                hashVal(&ch, sc.counts.silence_after_ns);
                hashVal(&ch, sc.counts.stale_frames);
                hashVal(&ch, sc.counts.violations);
                hashVal(&ch, sc.counts.planted);
                mix.add(&ch);
            }
            mix.finish(&h);
        }
    }

    return h.final();
}

fn restoreWorldFromSnapshot(
    gpa: Allocator,
    snap: *ActionSnapshot,
    opts: Options,
    shared_forms: *const [value_names.len][]const []u8,
    shared_matchers: *const [4]SecretMatcher,
    worker_body: *[api.body_size_max]u8,
    worker_scratch: ?*WorkerScratch,
    machine: *SimSys,
    w: *World,
) !void {
    w.* = .{
        .gpa = gpa,
        .machine = machine,
        .opts = opts,
        .ops = machine.ops(),
        .lying = snap.lying,
        .rng = snap.rng,
        .step = snap.step,
        .drive_limit = snap.drive_limit,
        .harness_calls = snap.harness_calls,
        .body = worker_body,
        .owns_body = false,
        .history = snap.history,
        .acked = snap.acked,
        .applied = snap.applied,
        .answered = snap.answered,
        .adding = snap.adding,
        .secret_before = snap.secret_before,
        .given = snap.given,
        .kc = try snap.kc.clone(gpa),
        .src_count = snap.src_count,
        .src_sent = snap.src_sent,
        .src_acked = snap.src_acked,
        .src_hello_owed = snap.src_hello_owed,
        .went_on = snap.went_on,
        .call_failed = snap.call_failed,
        .forms = shared_forms.*,
        .owns_forms = false,
        .shared_matchers = shared_matchers,
        .session = snap.session,
        .next_number = snap.next_number,
    };
    errdefer w.deinit();

    try w.digests.appendSlice(gpa, snap.digests);
    try w.owners.appendSlice(gpa, snap.owners);
    w.receipts_seen = try snap.receipts_seen.clone(gpa);
    w.made_aside = try snap.made_aside.clone(gpa);
    w.made = try snap.made.clone(gpa);
    w.kc_iface = w.kc.keychain();
    if (snap.proc) |*ps| {
        w.proc = try ps.restore(gpa, w, opts.buffers.?, worker_scratch);
    }
    w.watch();
}

/// Transfers ownership of a stopped (`snap.proc == null`) `ActionSnapshot` directly into
/// `machine` and `w`, avoiding redundant `SimSys`, Keychain, and map clones during Stage 2.
fn takeWorldFromSnapshot(
    gpa: Allocator,
    snap: *ActionSnapshot,
    opts: Options,
    shared_forms: *const [value_names.len][]const []u8,
    shared_matchers: *const [4]SecretMatcher,
    worker_body: *[api.body_size_max]u8,
    machine: *SimSys,
    w: *World,
) void {
    std.debug.assert(snap.proc == null);
    machine.* = snap.machine;
    w.* = .{
        .gpa = gpa,
        .machine = machine,
        .opts = opts,
        .ops = machine.ops(),
        .lying = snap.lying,
        .rng = snap.rng,
        .step = snap.step,
        .drive_limit = snap.drive_limit,
        .harness_calls = snap.harness_calls,
        .body = worker_body,
        .owns_body = false,
        .history = snap.history,
        .digests = .fromOwnedSlice(snap.digests),
        .acked = snap.acked,
        .applied = snap.applied,
        .answered = snap.answered,
        .adding = snap.adding,
        .secret_before = snap.secret_before,
        .given = snap.given,
        .owners = .fromOwnedSlice(snap.owners),
        .kc = snap.kc,
        .src_count = snap.src_count,
        .src_sent = snap.src_sent,
        .src_acked = snap.src_acked,
        .src_hello_owed = snap.src_hello_owed,
        .went_on = snap.went_on,
        .call_failed = snap.call_failed,
        .receipts_seen = snap.receipts_seen,
        .made_aside = snap.made_aside,
        .made = snap.made,
        .forms = shared_forms.*,
        .owns_forms = false,
        .shared_matchers = shared_matchers,
        .session = snap.session,
        .next_number = snap.next_number,
    };
    w.kc_iface = w.kc.keychain();
    w.watch();
}

/// What one end of a history found, and the stopped state its last start was made from.
const Ended = struct { v: ?Violation, from: ?[16]u8 };

fn finishWorld(machine: *SimSys, w: *World, end: ?sim_sys.Crash, stats: *Stats) Ended {
    w.finish(end);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    return .{ .v = w.violation, .from = w.finished_from };
}

fn finishFromSnapshot(
    gpa: Allocator,
    snap: *ActionSnapshot,
    opts: Options,
    shared_forms: *const [value_names.len][]const []u8,
    shared_matchers: *const [4]SecretMatcher,
    worker_body: *[api.body_size_max]u8,
    worker_scratch: ?*WorkerScratch,
    end: ?sim_sys.Crash,
    stats: *Stats,
) !Ended {
    var machine = try snap.machine.clone(gpa);
    defer machine.deinit();

    var w: World = undefined;
    try restoreWorldFromSnapshot(gpa, snap, opts, shared_forms, shared_matchers, worker_body, worker_scratch, &machine, &w);
    defer w.deinit();

    return finishWorld(&machine, &w, end, stats);
}

const workers_max: usize = 16;

fn workerCount(tasks: usize) usize {
    return sim_threads.workerCount(tasks, workers_max, 1);
}

const sweep_ends = [_]?sim_sys.Crash{ null, .lose_all, .keep_first, .zero_fill, .out_of_order };
const sweep_effects = std.enums.values(sim_sys.Effect);

/// The first error that stopped a worker of a sweep, and the fault it came with.
const SweepWorkerFail = struct {
    idx: usize = std.math.maxInt(usize),
    err: ?anyerror = null,

    fn record(self: *SweepWorkerFail, stop_at: *std.atomic.Value(usize), idx: usize, err: anyerror) void {
        if (self.err == null or idx < self.idx) {
            self.idx = idx;
            self.err = err;
        }
        _ = stop_at.fetchMin(idx, .acq_rel);
    }
};

/// The states a sweep's histories reach, each walked on from once, and what each walk found.
///
/// A fault is a number: the slot of the call it strikes times the number of effects, plus its
/// effect. Two faults that lead to one state have one future, which the first worker there walks
/// for both. Which of them it is depends on the threads, so a violation is told of the lowest
/// fault that leads to it (`earliest`), and never of the one whose worker found it.
const Walks = struct {
    mu: sys.Mutex = .{},
    nodes: std.AutoArrayHashMapUnmanaged(Key, Node) = .empty,
    found: std.ArrayList(Found) = .empty,

    /// A state, and where in the history it is: `order` grows along every history.
    const Key = struct {
        order: u32,
        h: [16]u8,

        /// The state action `at` is about to run from; past the last action, the history's end.
        fn before(at: usize, h: [16]u8) Key {
            return .{ .order = @intCast(2 * at), .h = h };
        }

        /// The stopped state action `at` is tried again from.
        fn retrying(at: usize, h: [16]u8) Key {
            return .{ .order = @intCast(2 * at + 1), .h = h };
        }

        /// The stopped state the last start of a history is made from.
        fn stopped(h: [16]u8) Key {
            return .{ .order = std.math.maxInt(u32), .h = h };
        }
    };

    const Node = struct {
        /// The lowest fault that leads here.
        fault: usize = std.math.maxInt(usize),
        next: ?Key = null,
        ends: [sweep_ends.len]?Key = @splat(null),
    };

    /// What leads to a state: a fault itself, or the state before.
    const From = union(enum) { fault: usize, node: Key };

    const Found = struct {
        from: From,
        /// The index in `sweep_ends` of the end it was found after; null when found before any.
        end: ?usize,
        v: Violation,
    };

    fn deinit(self: *Walks, gpa: Allocator) void {
        self.nodes.deinit(gpa);
        self.found.deinit(gpa);
    }

    /// Notes that `from` leads to `key`. Whether the caller is the first there, and so the one
    /// that walks on from it.
    fn enter(self: *Walks, gpa: Allocator, from: From, key: Key) error{OutOfMemory}!bool {
        self.mu.lock();
        defer self.mu.unlock();
        const gop = try self.nodes.getOrPut(gpa, key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        switch (from) {
            .fault => |f| gop.value_ptr.fault = @min(gop.value_ptr.fault, f),
            .node => |n| self.nodes.getPtr(n).?.next = key,
        }
        return !gop.found_existing;
    }

    /// Notes that the history which reached its end in state `at`, ended as `end` says, makes its
    /// last start from `key`.
    fn endsIn(self: *Walks, gpa: Allocator, at: Key, end: usize, key: Key) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        const gop = try self.nodes.getOrPut(gpa, key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        self.nodes.getPtr(at).?.ends[end] = key;
    }

    fn fail(self: *Walks, gpa: Allocator, f: Found) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        try self.found.append(gpa, f);
    }

    fn any(self: *Walks) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.found.items.len > 0;
    }

    const Earliest = struct { fault: usize, end: ?usize, v: Violation };

    /// The violation of the lowest fault that leads to one, after the first end that does. Every
    /// worker is done.
    fn earliest(self: *Walks, gpa: Allocator) error{OutOfMemory}!?Earliest {
        if (self.found.items.len == 0) return null;
        const At = struct { fault: usize, end: usize };
        var stops: std.AutoHashMapUnmanaged(Key, At) = .empty;
        defer stops.deinit(gpa);
        const keys = try gpa.dupe(Key, self.nodes.keys());
        defer gpa.free(keys);
        std.mem.sort(Key, keys, {}, struct {
            fn less(_: void, a: Key, b: Key) bool {
                return a.order < b.order;
            }
        }.less);
        // Along `order`, every state before one has its lowest fault when that one is reached.
        for (keys) |key| {
            const node = self.nodes.get(key).?;
            if (node.next) |next| {
                const n = self.nodes.getPtr(next).?;
                n.fault = @min(n.fault, node.fault);
            }
            for (node.ends, 0..) |maybe, end| {
                const gop = try stops.getOrPut(gpa, maybe orelse continue);
                if (!gop.found_existing or node.fault < gop.value_ptr.fault) gop.value_ptr.* = .{ .fault = node.fault, .end = end };
            }
        }
        var best: ?Earliest = null;
        for (self.found.items) |*f| {
            const e: Earliest = switch (f.from) {
                .fault => |n| .{ .fault = n, .end = f.end, .v = f.v },
                .node => |k| if (stops.get(k)) |at|
                    .{ .fault = at.fault, .end = at.end, .v = f.v }
                else
                    .{ .fault = self.nodes.get(k).?.fault, .end = f.end, .v = f.v },
            };
            const b = best orelse {
                best = e;
                continue;
            };
            if (e.fault < b.fault or (e.fault == b.fault and (e.end orelse 0) < (b.end orelse 0))) best = e;
        }
        return best;
    }
};

const SweepJob = struct {
    const Chunk = struct {
        snap_idx: usize,
        slot_lo: usize,
        slot_hi: usize,
    };

    /// An action a fault stopped, to be tried again once its chunk's faults have struck.
    const Retry = struct {
        snap: ActionSnapshot,
        key: Walks.Key,
        tries: usize,
        is_made: bool,
        made: ?api.MutationCall,
        fault: usize,
    };

    gpa: Allocator,
    sync_gpa: SyncAllocator,
    opts: Options,
    stride: u64,
    shared_forms: [value_names.len][]const []u8,
    shared_matchers: [4]SecretMatcher,
    snap_pool: *PoolAllocator,
    snapshots: SweepSnapshots,
    total: u64,
    call_slots: usize,
    walks: Walks,
    scope_cache: ScopeCheckCache,
    finish_dedup: FinishDedup,
    chunks: []Chunk,
    next_chunk: std.atomic.Value(usize),
    stop_at: std.atomic.Value(usize),

    fn create(gpa: Allocator, opts: Options, stride: u64) !*SweepJob {
        const self = try gpa.create(SweepJob);
        errdefer gpa.destroy(self);
        try self.init(gpa, opts, stride);
        return self;
    }

    fn destroy(self: *SweepJob) void {
        const gpa = self.gpa;
        self.deinit();
        gpa.destroy(self);
    }

    fn init(self: *SweepJob, gpa: Allocator, opts: Options, stride: u64) !void {
        self.gpa = gpa;
        self.sync_gpa = .{ .child = gpa };
        const shared_gpa = self.sync_gpa.allocator();
        self.opts = opts;
        self.stride = stride;
        self.shared_forms[0] = try forms(gpa, opts.values.first);
        errdefer freeForms(gpa, self.shared_forms[0]);
        self.shared_forms[1] = try forms(gpa, opts.values.second);
        errdefer freeForms(gpa, self.shared_forms[1]);
        for (0..4) |mask| {
            const active = [2]bool{ mask & 1 != 0, mask & 2 != 0 };
            self.shared_matchers[mask].initFromForms(&self.shared_forms, &active);
        }

        const snap_pool = try PoolAllocator.createOnHeap(gpa);
        errdefer snap_pool.destroyOnHeap();
        self.snap_pool = snap_pool;

        self.snapshots = try buildSweepSnapshots(snap_pool.allocator(), opts);
        errdefer self.snapshots.deinit(snap_pool.allocator());
        self.total = self.snapshots.total;
        self.walks = .{};
        if (self.total == 0) {
            self.call_slots = 0;
            self.chunks = &.{};
            self.scope_cache = .init(shared_gpa);
            self.finish_dedup = .init(shared_gpa);
            self.next_chunk = .init(0);
            self.stop_at = .init(std.math.maxInt(usize));
            return;
        }

        self.call_slots = @intCast((self.total - 1) / stride + 1);
        self.scope_cache = .init(shared_gpa);
        errdefer self.scope_cache.deinit();

        self.finish_dedup = .init(shared_gpa);
        errdefer self.finish_dedup.deinit();

        const chunk_slots: usize = 64;
        var chunk_list: std.ArrayList(Chunk) = .empty;
        errdefer chunk_list.deinit(gpa);
        for (self.snapshots.snaps, 0..) |*s, si| {
            const first_slot: usize = @intCast((s.start_call + stride - 1) / stride);
            const end_slot: usize = @intCast((s.end_call - 1) / stride + 1);
            var lo = first_slot;
            while (lo < @min(end_slot, self.call_slots)) {
                const hi = @min(lo + chunk_slots, @min(end_slot, self.call_slots));
                try chunk_list.append(gpa, .{ .snap_idx = si, .slot_lo = lo, .slot_hi = hi });
                lo = hi;
            }
        }
        self.chunks = try chunk_list.toOwnedSlice(gpa);
        std.mem.sort(Chunk, self.chunks, self.snapshots.snaps, struct {
            fn less(snaps: []const ActionSnapshot, a: Chunk, b: Chunk) bool {
                const wa = a.slot_hi - a.slot_lo;
                const wb = b.slot_hi - b.slot_lo;
                if (wa != wb) return wa > wb;
                return snaps[a.snap_idx].action_idx < snaps[b.snap_idx].action_idx;
            }
        }.less);
        self.next_chunk = .init(0);
        self.stop_at = .init(std.math.maxInt(usize));
    }

    fn deinit(self: *SweepJob) void {
        const shared_gpa = self.sync_gpa.allocator();
        self.gpa.free(self.chunks);
        self.finish_dedup.deinit();
        self.scope_cache.deinit();
        self.walks.deinit(shared_gpa);
        self.snapshots.deinit(self.snap_pool.allocator());
        self.snap_pool.destroyOnHeap();
        freeForms(self.gpa, self.shared_forms[1]);
        freeForms(self.gpa, self.shared_forms[0]);
    }

    /// What a worker keeps from one history to the next.
    const Bench = struct {
        alloc: Allocator,
        opts: Options,
        body: *[api.body_size_max]u8,
        scratch: *WorkerScratch,
        stats: *Stats,
        fail: *SweepWorkerFail,
        retries: std.ArrayList(Retry) = .empty,
    };

    /// Whether a history looks up the state it is in after action `at`: seldom enough to be worth
    /// a hash of the whole state, and at the same actions for all, so two that meet go on alike.
    fn looksUpAfter(self: *const SweepJob, at: usize) bool {
        return at + 1 == self.opts.history.len or (at & 3) == 3 or self.opts.history[at] == .save;
    }

    fn violated(self: *SweepJob, fault: usize, found: Walks.Found) error{OutOfMemory}!void {
        try self.walks.fail(self.sync_gpa.allocator(), found);
        _ = self.stop_at.fetchMin(fault, .acq_rel);
    }

    /// Runs the history from action `first_at` on, from the state `machine` and `w` are in, then
    /// every end of it, unless another history did from a state on the way. A walk begun is never
    /// given up, as another worker may have left its own to it.
    fn walk(
        self: *SweepJob,
        b: *Bench,
        fault: usize,
        from: Walks.From,
        first_at: usize,
        machine: *SimSys,
        w: *World,
    ) !void {
        const shared_gpa = self.sync_gpa.allocator();
        var at = first_at;
        var key: Walks.Key = .before(at, try canonicalStateHash(b.alloc, machine, w));
        // What the process counted so far is this history's, whichever walks on.
        if (w.proc) |p| w.takeCounts(p);
        if (!try self.walks.enter(shared_gpa, from, key)) return add(b.stats, &w.stats);
        reseed(machine, key.h);
        while (at < self.opts.history.len) {
            const ran = w.run(self.opts.history[at]);
            if (w.violation) |v| {
                add(b.stats, &w.stats);
                return self.violated(fault, .{ .from = .{ .node = key }, .end = null, .v = v });
            }
            try ran;
            at += 1;
            if (!self.looksUpAfter(at - 1)) continue;
            const next: Walks.Key = .before(at, try canonicalStateHash(b.alloc, machine, w));
            if (w.proc) |p| w.takeCounts(p);
            if (!try self.walks.enter(shared_gpa, .{ .node = key }, next)) return add(b.stats, &w.stats);
            key = next;
            reseed(machine, key.h);
        }

        // With nothing left to flush, every crash leaves the same machine.
        const ends: usize = if (machine.pendingCount() == 0) 2 else sweep_ends.len;
        const ran_stats = w.stats;
        w.stats = .{};
        add(b.stats, &ran_stats);
        var snap = try ActionSnapshot.capture(b.alloc, machine, w, self.opts.history.len, 0);
        defer snap.deinit(b.alloc);
        for (sweep_ends[0..ends], 0..) |end, i| {
            const ended = if (i == 0)
                finishWorld(machine, w, end, b.stats)
            else
                try finishFromSnapshot(b.alloc, &snap, b.opts, &self.shared_forms, &self.shared_matchers, b.body, b.scratch, end, b.stats);
            if (ended.from) |h| try self.walks.endsIn(shared_gpa, key, i, .stopped(h));
            const v = ended.v orelse continue;
            try self.violated(fault, .{ .from = .{ .node = if (ended.from) |h| .stopped(h) else key }, .end = i, .v = v });
        }
    }

    /// Keeps the action a fault stopped, to be tried again, unless another fault led to the same
    /// state.
    fn keepRetry(self: *SweepJob, b: *Bench, fault: usize, at: usize, machine: *const SimSys, w: *World, gate: *const World.PreStartGate) !void {
        const key: Walks.Key = .retrying(at, try canonicalPreHash(b.alloc, machine, w, gate.tries, gate.is_made, gate.made));
        try b.retries.ensureUnusedCapacity(b.alloc, 1);
        if (!try self.walks.enter(self.sync_gpa.allocator(), .{ .fault = fault }, key)) return;
        b.retries.appendAssumeCapacity(.{
            .snap = try ActionSnapshot.capture(b.alloc, machine, w, at, 0),
            .key = key,
            .tries = gate.tries,
            .is_made = gate.is_made,
            .made = gate.made,
            .fault = fault,
        });
    }

    fn runWorker(
        self: *SweepJob,
        alloc: Allocator,
        buffers: loop.runtime.Buffers,
        worker_body: *[api.body_size_max]u8,
        worker_scratch: *WorkerScratch,
        local: *Stats,
        fail: *SweepWorkerFail,
    ) void {
        if (self.total == 0) return;
        var opts = self.opts;
        opts.buffers = buffers;
        opts.scope_cache = &self.scope_cache;
        opts.finish_dedup = &self.finish_dedup;
        var b: Bench = .{ .alloc = alloc, .opts = opts, .body = worker_body, .scratch = worker_scratch, .stats = local, .fail = fail };
        defer b.retries.deinit(alloc);

        while (true) {
            const ci = self.next_chunk.fetchAdd(1, .monotonic);
            if (ci >= self.chunks.len) return;
            const chunk = self.chunks[ci];
            const snap = &self.snapshots.snaps[chunk.snap_idx];

            var fault = chunk.slot_lo * sweep_effects.len;
            var slot = chunk.slot_lo;
            while (slot < chunk.slot_hi) : (slot += 1) {
                if (slot * sweep_effects.len >= self.stop_at.load(.acquire)) break;
                self.strike(&b, snap, slot, &fault) catch |err| return fail.record(&self.stop_at, fault, err);
            }
            defer b.retries.clearRetainingCapacity();
            for (b.retries.items, 0..) |*r, i| {
                self.retry(&b, r) catch |err| {
                    for (b.retries.items[i + 1 ..]) |*left| left.snap.deinit(alloc);
                    return fail.record(&self.stop_at, r.fault, err);
                };
            }
        }
    }

    /// Strikes the call of `slot` with every effect that differs there, and walks on from each
    /// state it leaves; an action stopped waits in `retries`. `fault` is the one being struck.
    fn strike(self: *SweepJob, b: *Bench, snap: *ActionSnapshot, slot: usize, fault: *usize) !void {
        const alloc = b.alloc;
        const k: u64 = 1 + @as(u64, @intCast(slot)) * self.stride;
        const meta = self.snapshots.call_meta[@intCast(k - 1)];
        // Of the effects that act alike on this call, the first stands for all.
        var first_of: [sweep_effects.len]?usize = @splat(null);
        for (sweep_effects, 0..) |eff, i| {
            const c = @backingInt(canonicalEffect(meta, eff));
            if (first_of[c] == null) first_of[c] = slot * sweep_effects.len + i;
        }

        var forked: [sweep_effects.len]bool = @splat(false);
        for (sweep_effects, 0..) |effect, c| {
            if (forked[c]) continue;
            fault.* = first_of[c] orelse continue;
            if (fault.* >= self.stop_at.load(.acquire)) continue;

            var machine = try snap.machine.clone(alloc);
            defer machine.deinit();
            machine.prng = .init(self.opts.seed *% 7919 +% k);
            var w: World = undefined;
            try restoreWorldFromSnapshot(alloc, snap, b.opts, &self.shared_forms, &self.shared_matchers, b.body, b.scratch, &machine, &w);
            defer w.deinit();

            const fork_torn = tornActsAsPreCrash(meta) and first_of[@backingInt(sim_sys.Effect.torn)] != null;
            var pre_crash_machine: SimSys = undefined;
            var pre_crash_armed = false;
            if (effect == .crash and meta.pending_len > 0 and
                (fork_torn or
                    first_of[@backingInt(sim_sys.Effect.crash_partial)] != null or
                    first_of[@backingInt(sim_sys.Effect.crash_zero_fill)] != null or
                    first_of[@backingInt(sim_sys.Effect.crash_out_of_order)] != null))
            {
                machine.crash_fork = &pre_crash_machine;
                pre_crash_armed = true;
            }

            machine.fault = .{ .at = k + snap.harness_calls, .effect = effect };
            var gate: World.PreStartGate = .{};
            defer gate.deinit();
            const ran = w.runWithPreGate(self.opts.history[snap.action_idx], &gate);
            const fork_captured = pre_crash_armed and machine.crash_fork == null;
            machine.crash_fork = null;
            defer if (fork_captured) pre_crash_machine.deinit();
            if (machine.fault != null) return error.FaultNotStruck;
            b.stats.runs += 1;
            b.stats.faults_struck += 1;

            if (w.violation) |v| {
                add(b.stats, &w.stats);
                try self.violated(fault.*, .{ .from = .{ .fault = fault.* }, .end = null, .v = v });
                continue;
            }
            try ran;
            if (!gate.paused) {
                try self.walk(b, fault.*, .{ .fault = fault.* }, snap.action_idx + 1, &machine, &w);
                continue;
            }

            const struck_stats = w.stats;
            add(b.stats, &struck_stats);
            try self.keepRetry(b, fault.*, snap.action_idx, &machine, &w, &gate);
            if (!fork_captured or w.proc != null or machine.fds.count() != 0) continue;
            if (self.opts.planted == .values_swapped and gate.pre_plant_kc == null) continue;
            for ([_]sim_sys.Effect{ .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order }) |variant| {
                if (variant == .torn and !fork_torn) continue;
                fault.* = first_of[@backingInt(variant)] orelse continue;
                if (fault.* >= self.stop_at.load(.acquire)) continue;
                forked[@backingInt(variant)] = true;

                var cm = try pre_crash_machine.clone(alloc);
                defer cm.deinit();
                switch (variant) {
                    .torn => cm.crashKeeping(cm.pending.items.len, 0),
                    .crash_partial => cm.crashTorn(),
                    .crash_zero_fill => cm.crashZeroFill(),
                    .crash_out_of_order => cm.crashOutOfOrder(cm.prng.random()),
                    else => unreachable,
                }
                cm.restart();
                cm.fds.clearRetainingCapacity();
                cm.bad_closes = machine.bad_closes;
                cm.next_fd = machine.next_fd;

                // The world stops on this machine as `World.afterStop` stops it on its own, and is
                // put back after.
                w.machine = &cm;
                defer w.machine = &machine;
                var held_kc: ?keychain.Memory = if (gate.pre_plant_kc) |*kc| try kc.clone(alloc) else null;
                if (held_kc) |*kc| std.mem.swap(keychain.Memory, &w.kc, kc);
                defer if (held_kc) |*kc| {
                    std.mem.swap(keychain.Memory, &w.kc, kc);
                    kc.deinit();
                };
                w.plantAfterStop();

                b.stats.runs += 1;
                b.stats.faults_struck += 1;
                add(b.stats, &struck_stats);
                try self.keepRetry(b, fault.*, snap.action_idx, &cm, &w, &gate);
            }
        }
    }

    /// Starts the process again and does the action a fault stopped, then walks on.
    fn retry(self: *SweepJob, b: *Bench, r: *Retry) !void {
        var machine: SimSys = undefined;
        var w: World = undefined;
        takeWorldFromSnapshot(b.alloc, &r.snap, b.opts, &self.shared_forms, &self.shared_matchers, b.body, &machine, &w);
        defer machine.deinit();
        defer w.deinit();
        reseed(&machine, r.key.h);
        const ran = w.runFromRetry(self.opts.history[r.snap.action_idx], r.tries, r.is_made, r.made);
        if (w.violation) |v| {
            add(b.stats, &w.stats);
            return self.violated(r.fault, .{ .from = .{ .node = r.key }, .end = null, .v = v });
        }
        try ran;
        try self.walk(b, r.fault, .{ .node = r.key }, r.snap.action_idx + 1, &machine, &w);
    }

    fn failed(self: *SweepJob) bool {
        return self.stop_at.load(.acquire) != std.math.maxInt(usize);
    }

    fn finishReport(self: *SweepJob, fails: []const SweepWorkerFail) !?Violation {
        var first: SweepWorkerFail = .{};
        for (fails) |f| {
            if (f.err != null and (first.err == null or f.idx < first.idx)) first = f;
        }
        const tell = self.opts.planted == .none;
        if (first.err) |err| {
            if (tell) std.debug.print("call {d} of {d}, {t}: {t}\n", .{ self.callOf(first.idx), self.total, sweep_effects[first.idx % sweep_effects.len], err });
            return err;
        }
        const e = try self.walks.earliest(self.gpa) orelse return null;
        if (tell) {
            std.debug.print("call {d} of {d}, {t}", .{ self.callOf(e.fault), self.total, sweep_effects[e.fault % sweep_effects.len] });
            if (e.end) |end| {
                if (sweep_ends[end]) |crash| std.debug.print(", then {t}", .{crash}) else std.debug.print(", then a clean stop", .{});
            }
            std.debug.print(": {t} at step {d}: {s}\n", .{ e.v.property, e.v.step, e.v.text() });
        }
        return e.v;
    }

    fn callOf(self: *const SweepJob, fault: usize) u64 {
        return 1 + @as(u64, @intCast(fault / sweep_effects.len)) * self.stride;
    }
};

/// Runs the scripted history once for every `stride`-th call the process makes and every effect,
/// the fault on that call; after the history, the machine stops again as each kind of crash, or
/// cleanly. Every fault must strike its call. Worker-shared allocations against `gpa` are
/// synchronized internally via `SyncAllocator`, so `gpa` need not be thread-safe.
pub fn sweep(gpa: Allocator, opts: Options, stride: u64, stats: *Stats) !?Violation {
    return sweepWith(gpa, opts, stride, workers_max, stats);
}

/// `sweep`, on at most `workers` threads: what it runs and what it finds are the same for any.
fn sweepWith(gpa: Allocator, opts: Options, stride: u64, workers: usize, stats: *Stats) !?Violation {
    const job = try SweepJob.create(gpa, opts, stride);
    defer job.destroy();
    if (job.total == 0) return null;

    const n_workers = @min(workers, workerCount(job.chunks.len));
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        local: Stats = .{},
        fail: SweepWorkerFail = .{},

        fn run(self: *@This(), j: *SweepJob) void {
            const pool = PoolAllocator.createOnHeap(self.dbg.allocator()) catch |err| {
                self.fail.record(&j.stop_at, 0, err);
                return;
            };
            defer pool.destroyOnHeap();
            const alloc = pool.allocator();
            const buffers = loop.runtime.Buffers.init(alloc) catch |err| {
                self.fail.record(&j.stop_at, 0, err);
                return;
            };
            defer buffers.deinit(alloc);
            const worker_body = alloc.create([api.body_size_max]u8) catch |err| {
                self.fail.record(&j.stop_at, 0, err);
                return;
            };
            defer alloc.destroy(worker_body);
            const worker_scratch = WorkerScratch.init(alloc) catch |err| {
                self.fail.record(&j.stop_at, 0, err);
                return;
            };
            defer worker_scratch.deinit(alloc);
            j.runWorker(alloc, buffers, worker_body, worker_scratch, &self.local, &self.fail);
        }
    };
    const states = try gpa.alloc(Worker, n_workers);
    defer gpa.free(states);
    for (states) |*s| s.* = .{};
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], job }) catch null;
    }
    states[0].run(job);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    // Deinit each worker's DebugAllocator serially after join so leak logging never races on the
    // test runner's error counter.
    var leaked = false;
    var fails: [workers_max]SweepWorkerFail = undefined;
    for (states, 0..) |*s, i| {
        if (s.dbg.deinit() == .leak) leaked = true;
        stats.add(&s.local);
        fails[i] = s.fail;
    }
    if (try job.finishReport(fails[0..n_workers])) |v| return v;
    if (leaked) return error.MemoryLeak;
    return null;
}

// ---------------------------------------------------------------------------------------------
// Random histories
// ---------------------------------------------------------------------------------------------

/// A call of a kind the world's seed picks: every kind of mutating call the protocol has. A call
/// added to the protocol does not compile until it is given one here.
fn randomCall(w: *World) ?api.MutationCall {
    const r = w.rng.random();
    return switch (randomTag(api.MutationCall, r)) {
        .computers => switch (randomTag(api.ComputersMutation, r)) {
            .setup => if (r.boolean()) script.setupMain(w) else script.setupSecretName(w),
            .start => random.ofAny(w, .start),
            .stop => random.ofAny(w, .stop),
            .pause => random.ofAny(w, .pause),
            .@"resume" => random.ofAny(w, .@"resume"),
            .drop => script.dropFork(w),
            .import => switch (r.uintLessThan(u8, 3)) {
                0 => script.importMain(w),
                1 => script.importSecretPath(w),
                else => script.setupCopyIn(w),
            },
        },
        .network => switch (randomTag(api.NetworkMutation, r)) {
            .set_mode => random.setMode(w),
            .allow_host => if (r.boolean()) script.allowHost(w) else script.allowSecretHost(w),
            .revoke_host => if (r.boolean()) random.revokeHost(w) else script.revokeSecretHost(w),
            .read_host => if (r.boolean()) script.readHost(w) else script.readSecretHost(w),
            .unread_host => if (r.boolean()) random.unreadHost(w) else script.unreadSecretHost(w),
            .add_rule => random.addRule(w),
            .remove_rule => random.removeRule(w),
            .ask_unlisted => random.askUnlisted(w),
            .answer_ask => random.answerAsk(w),
            .dismiss_ask => random.dismissAsk(w),
            .grant_service => if (r.boolean()) random.grantService(w) else script.grantSecretName(w),
            .revoke_service => random.revokeService(w),
        },
        .secrets => switch (randomTag(api.SecretsMutation, r)) {
            .add => switch (r.uintLessThan(u8, 5)) {
                0 => script.addFirst(w),
                1 => script.addSecond(w),
                2 => script.addSecretInHost(w),
                3 => script.addNamedByOwnBase64(w),
                else => script.addNamedLikeSecond(w),
            },
            .attach => script.attachFirst(w),
            .detach => script.detachFirst(w),
            .delete => script.deleteSecond(w),
        },
        .checkpoints => switch (randomTag(api.CheckpointsMutation, r)) {
            .create => switch (r.uintLessThan(u8, 3)) {
                0 => script.checkpointFirst(w),
                1 => script.checkpointPlain(w),
                else => script.checkpointSecretLabel(w),
            },
            .restore => script.restoreFirst(w),
            .fork => if (r.boolean()) script.forkSecond(w) else script.forkSecretName(w),
        },
        .links => switch (randomTag(api.LinksMutation, r)) {
            .approve => script.approveLink(w),
            .deny => random.denyLink(w),
        },
        .ports => switch (randomTag(api.PortsMutation, r)) {
            .open => script.openPort(w),
            .close => script.closePort(w),
            .grant => script.grantPorts(w),
            .revoke => script.revokePorts(w),
        },
        .extensions => switch (randomTag(api.ExtensionsMutation, r)) {
            .install => random.changeExtension(w, .install),
            .enable => random.changeExtension(w, .enable),
            .disable => random.disableExtension(w),
            .remove => script.removeExtension(w),
        },
    };
}

/// A call of a kind the world's seed picks, as `randomCall`, but none that adds a secret: with no
/// secret, no text holds a value, and a stop that empties the vault changes nothing.
fn plainCall(w: *World) ?api.MutationCall {
    const r = w.rng.random();
    return switch (randomTag(api.MutationCall, r)) {
        .computers => switch (randomTag(api.ComputersMutation, r)) {
            .setup => script.setupMain(w),
            .start => random.ofAny(w, .start),
            .stop => random.ofAny(w, .stop),
            .pause => random.ofAny(w, .pause),
            .@"resume" => random.ofAny(w, .@"resume"),
            .drop => script.dropFork(w),
            .import => if (r.boolean()) script.importMain(w) else script.setupCopyIn(w),
        },
        .network => switch (randomTag(api.NetworkMutation, r)) {
            .set_mode => random.setMode(w),
            .allow_host => script.allowHost(w),
            .revoke_host => random.revokeHost(w),
            .read_host => script.readHost(w),
            .unread_host => random.unreadHost(w),
            .add_rule => random.addRule(w),
            .remove_rule => random.removeRule(w),
            .ask_unlisted => random.askUnlisted(w),
            .answer_ask => random.answerAsk(w),
            .dismiss_ask => random.dismissAsk(w),
            .grant_service => random.grantService(w),
            .revoke_service => random.revokeService(w),
        },
        .secrets => null,
        .checkpoints => switch (randomTag(api.CheckpointsMutation, r)) {
            .create => if (r.boolean()) script.checkpointFirst(w) else script.checkpointPlain(w),
            .restore => script.restoreFirst(w),
            .fork => script.forkSecond(w),
        },
        .links => switch (randomTag(api.LinksMutation, r)) {
            .approve => script.approveLink(w),
            .deny => random.denyLink(w),
        },
        .ports => switch (randomTag(api.PortsMutation, r)) {
            .open => if (r.boolean()) script.openPort(w) else script.openSecondPort(w),
            .close => script.closePort(w),
            .grant => script.grantPorts(w),
            .revoke => script.revokePorts(w),
        },
        .extensions => switch (randomTag(api.ExtensionsMutation, r)) {
            .install => random.changeExtension(w, .install),
            .enable => random.changeExtension(w, .enable),
            .disable => random.disableExtension(w),
            .remove => script.removeExtension(w),
        },
    };
}

fn randomTag(comptime U: type, r: std.Random) std.meta.Tag(U) {
    const tags = comptime std.enums.values(std.meta.Tag(U));
    return tags[r.uintLessThan(usize, tags.len)];
}

const random = struct {
    fn anyComputer(w: *World) ?api.ComputerId {
        const st = w.proc.?.state();
        if (st.computers.len == 0) return null;
        return st.computers.items[w.rng.random().uintLessThan(usize, st.computers.len)].id;
    }
    fn ofAny(w: *World, comptime kind: std.meta.Tag(api.ComputersMutation)) ?api.MutationCall {
        const ref: api.ComputerRef = .{ .computer = anyComputer(w) orelse return null };
        return .{ .computers = @unionInit(api.ComputersMutation, @tagName(kind), ref) };
    }
    fn revokeHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .revoke_host = .{ .computer = anyComputer(w) orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn unreadHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .unread_host = .{ .computer = anyComputer(w) orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    /// A grant of one of two ports a service may be granted on, or of one below 1024.
    fn grantService(w: *World) ?api.MutationCall {
        const ports = [_]u16{ 11434, 5000, 80 };
        const port = ports[w.rng.random().uintLessThan(usize, ports.len)];
        return .{ .network = .{ .grant_service = .{ .computer = anyComputer(w) orelse return null, .port = port, .name = text(api.ServiceName, "ollama") } } };
    }
    fn revokeService(w: *World) ?api.MutationCall {
        const port: u16 = if (w.rng.random().boolean()) 11434 else 5000;
        return .{ .network = .{ .revoke_service = .{ .computer = anyComputer(w) orelse return null, .port = port } } };
    }
    fn setMode(w: *World) ?api.MutationCall {
        const modes = comptime std.enums.values(api.NetworkMode);
        return .{ .network = .{ .set_mode = .{ .computer = anyComputer(w) orelse return null, .mode = modes[w.rng.random().uintLessThan(usize, modes.len)] } } };
    }
    fn denyLink(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.links.constSlice()) |*link| return .{ .links = .{ .deny = .{ .link = link.id } } };
        return null;
    }
    /// A rule of one of two ids that holds, denies or allows the host the world's requests go to.
    fn changeExtension(w: *World, comptime which: enum { install, enable }) ?api.MutationCall {
        const computer = anyComputer(w) orelse return null;
        return switch (which) {
            .install => extensionChange(.install, computer),
            .enable => extensionChange(.enable, computer),
        };
    }
    fn disableExtension(w: *World) ?api.MutationCall {
        return .{ .extensions = .{ .disable = .{ .computer = anyComputer(w) orelse return null, .id = text(api.ExtensionId, extension_id) } } };
    }
    fn addRule(w: *World) ?api.MutationCall {
        const r = w.rng.random();
        const actions = comptime std.enums.values(api.RuleAction);
        return .{ .network = .{ .add_rule = .{ .computer = anyComputer(w) orelse return null, .rule = .{
            .id = text(api.RuleId, if (r.boolean()) "r1" else "r2"),
            .action = actions[r.uintLessThan(usize, actions.len)],
            .host = text(api.Host, "pypi.org"),
            .method = .{},
            .path = text(api.RulePath, if (r.boolean()) "" else "/v1/"),
            .reason = .{},
        } } } };
    }
    fn removeRule(w: *World) ?api.MutationCall {
        const id = if (w.rng.random().boolean()) "r1" else "r2";
        return .{ .network = .{ .remove_rule = .{ .computer = anyComputer(w) orelse return null, .id = text(api.RuleId, id) } } };
    }
    fn askUnlisted(w: *World) ?api.MutationCall {
        return .{ .network = .{ .ask_unlisted = .{ .computer = anyComputer(w) orelse return null, .on = w.rng.random().boolean() } } };
    }
    /// An answer to a line of an ask, on the ask as it is now.
    fn answerAsk(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        if (st.ask_lines.len == 0) return null;
        const r = w.rng.random();
        const l = &st.ask_lines.items[r.uintLessThan(usize, st.ask_lines.len)];
        const revision = for (st.computers.constSlice()) |*c| {
            if (c.id == l.computer) break c.ask_revision;
        } else 0;
        const actions = comptime std.enums.values(api.AskAction);
        return .{ .network = .{ .answer_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line, .action = actions[r.uintLessThan(usize, actions.len)], .revision = revision } } };
    }

    fn dismissAsk(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        if (st.ask_lines.len == 0) return null;
        const l = &st.ask_lines.items[w.rng.random().uintLessThan(usize, st.ask_lines.len)];
        return .{ .network = .{ .dismiss_ask = .{ .computer = l.computer, .fingerprint = l.fingerprint, .line = l.line } } };
    }
};

/// A random history of `steps` actions: calls of every kind, driver results that fail, the
/// clocks moving and the wall clock jumping, saves, crashes of every kind, and faults of every
/// effect on calls a few ahead.
pub fn runRandom(gpa: Allocator, opts: Options, steps: u64, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    var prng: std.Random.DefaultPrng = .init(opts.seed);
    const r = prng.random();
    var i: u64 = 0;
    while (i < steps and w.violation == null) : (i += 1) {
        const roll = r.uintLessThan(u16, 1000);
        const action: Action = if (roll < 550)
            .{ .call = randomCall }
        else if (roll < 780)
            .{ .drive = .{ .fail_percent = 20 } }
        else if (roll < 800)
            .link_requested
        else if (roll < 806)
            .held_request
        else if (roll < 810)
            (if (roll % 2 == 0) Action.yes_spent else Action.listeners_reported)
        else if (roll < 820)
            .link_requested_escaped
        else if (roll < 840)
            .port_finished
        else if (roll < 900)
            .{ .tick = r.uintLessThan(u64, 120 * std.time.ns_per_s) }
        else if (roll < 920)
            // The wall clock set anywhere from 1970 to 2100.
            .{ .wall = @intCast(r.uintLessThan(u64, 4_102_444_800) * std.time.ns_per_s) }
        else if (roll < 930)
            .save
        else if (roll < 940)
            .source_line
        else blk: {
            if (roll < 970) {
                // A fault on one of the next calls.
                const effects = comptime std.enums.values(sim_sys.Effect);
                machine.fault = .{ .at = machine.calls + 1 + r.uintLessThan(u64, 40), .effect = effects[r.uintLessThan(usize, effects.len)] };
            } else if (w.proc != null) {
                const crashes = comptime std.enums.values(sim_sys.Crash);
                w.crash(crashes[r.uintLessThan(usize, crashes.len)]);
            }
            break :blk .{ .tick = std.time.ns_per_ms };
        };
        w.run(action) catch break;
    }
    machine.fault = null;
    w.finish(if (w.violation == null) .out_of_order else null);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    return w.violation;
}

// ---------------------------------------------------------------------------------------------
// Secrets: never written, and the record the same whatever their value
// ---------------------------------------------------------------------------------------------

/// `value` as a URL's query holds it: every byte but a letter, a digit, `-`, `.`, `_` and `~` as
/// `%` and two uppercase hex digits.
fn percentEncode(value: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.writeByte(c);
        } else {
            try out.print("%{X:0>2}", .{c});
        }
    }
}

/// Every form of `value` the vault looks for: as it is, as JSON writes it in a string, in
/// base64, standard and URL-safe, with padding and without, and percent-encoded.
fn forms(gpa: Allocator, value: []const u8) ![]const []u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |f| gpa.free(f);
        out.deinit(gpa);
    }
    try out.append(gpa, try gpa.dupe(u8, value));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.encodeJsonStringChars(value, .{}, &aw.writer);
    try out.append(gpa, try gpa.dupe(u8, aw.written()));
    inline for (.{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad }) |codec| {
        const buf = try gpa.alloc(u8, codec.Encoder.calcSize(value.len));
        _ = codec.Encoder.encode(buf, value);
        try out.append(gpa, buf);
    }
    var pw: std.Io.Writer.Allocating = .init(gpa);
    defer pw.deinit();
    try percentEncode(value, &pw.writer);
    try out.append(gpa, try gpa.dupe(u8, pw.written()));
    return out.toOwnedSlice(gpa);
}

fn freeForms(gpa: Allocator, fs: []const []u8) void {
    for (fs) |f| gpa.free(f);
    gpa.free(fs);
}

const Scan = struct {
    matcher: *const SecretMatcher,
    found: ?[]const u8 = null,
    bytes: u64 = 0,

    fn visit(s: *Scan, bytes: []const u8) void {
        s.bytes += bytes.len;
        if (s.found == null) s.found = s.matcher.findFirst(bytes);
    }
};

/// Fails unless no form of any of `values` is in any byte the machine keeps, in a file or in a
/// file removed.
fn checkNoSecret(gpa: Allocator, machine: *const SimSys, values: []const Values, stats: *Stats) !?Violation {
    var needles: std.ArrayList([]const u8) = .empty;
    defer needles.deinit(gpa);
    var made: std.ArrayList([]const []u8) = .empty;
    defer {
        for (made.items) |f| freeForms(gpa, f);
        made.deinit(gpa);
    }
    for (values) |v| for ([_][]const u8{ v.first, v.second }) |value| {
        const fs = try forms(gpa, value);
        made.append(gpa, fs) catch |err| {
            freeForms(gpa, fs);
            return err;
        };
        for (fs) |f| try needles.append(gpa, f);
    };
    const matcher = try gpa.create(SecretMatcher);
    defer gpa.destroy(matcher);
    matcher.initFromNeedles(needles.items);
    var scan: Scan = .{ .matcher = matcher };
    machine.eachKeptBytes(&scan, Scan.visit);
    stats.bytes_scanned += scan.bytes;
    if (scan.found) |needle| {
        var v: Violation = .{ .property = .secret_never_written, .step = 0 };
        const written = std.fmt.bufPrint(&v.detail, "a form of a secret's value is on the machine: {s}", .{needle}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    return null;
}

/// Runs one history twice, its secrets holding `values_a` then `values_b`, and checks neither is
/// ever written and the record is the same byte for byte. Every write of both runs is searched;
/// what the machine keeps at the end is searched for every value after the scripted history,
/// where no secret is deleted before its value is seen. A random history may delete a secret
/// and then see its value, which is no secret then.
fn differential(gpa: Allocator, seed: u64, steps: ?u64, planted: Planted, buffers: ?loop.runtime.Buffers, scope_cache: ?*ScopeCheckCache, stats: *Stats) !?Violation {
    var machines: [2]SimSys = .{ .init(gpa, .{ .seed = seed }), .init(gpa, .{ .seed = seed }) };
    defer for (&machines) |*m| m.deinit();
    const runs = [2]Values{ values_a, values_b };
    for (&machines, runs) |*machine, values| {
        var w: World = try .init(gpa, machine, .{ .seed = seed, .values = values, .planted = planted, .buffers = buffers, .scope_cache = scope_cache });
        defer w.deinit();
        w.watch();
        if (steps) |n| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < n and w.violation == null) : (i += 1) {
                const action: Action = switch (r.uintLessThan(u8, 10)) {
                    0...5 => .{ .call = randomCall },
                    6, 7 => .{ .drive = .{ .fail_percent = 20 } },
                    8 => .link_requested,
                    else => .{ .tick = r.uintLessThan(u64, 90 * std.time.ns_per_s) },
                };
                w.run(action) catch break;
            }
        } else for (scenario) |action| w.run(action) catch break;
        w.finish(.lose_all);
        add(stats, &w.stats);
        stats.runs += 1;
        if (w.violation) |v| return v;
    }
    if (steps == null) {
        if (try checkNoSecret(gpa, &machines[0], &runs, stats)) |v| return v;
        if (try checkNoSecret(gpa, &machines[1], &runs, stats)) |v| return v;
    }
    // The record: every file under `record/`, the same in both, byte for byte.
    const a = try machines[0].files(gpa);
    defer freeFiles(gpa, a);
    const b = try machines[1].files(gpa);
    defer freeFiles(gpa, b);
    var compared: u64 = 0;
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        const fa = nextRecordFile(a, &ai);
        const fb = nextRecordFile(b, &bi);
        if (fa == null and fb == null) break;
        var v: Violation = .{ .property = .record_independent_of_secret, .step = 0 };
        if (fa == null or fb == null or !std.mem.eql(u8, fa.?.path, fb.?.path)) {
            const written = std.fmt.bufPrint(&v.detail, "the record holds other files: {s} and {s}", .{ if (fa) |f| f.path else "none", if (fb) |f| f.path else "none" }) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        if (!std.mem.eql(u8, fa.?.bytes, fb.?.bytes)) {
            const written = std.fmt.bufPrint(&v.detail, "{s} differs with the secret's value", .{fa.?.path}) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        compared += 1;
    }
    stats.files_compared += compared;
    if (compared == 0) {
        var v: Violation = .{ .property = .record_independent_of_secret, .step = 0 };
        const written = std.fmt.bufPrint(&v.detail, "no record to compare", .{}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Stops: the record the same whether the engine stopped before an input's lines or not
// ---------------------------------------------------------------------------------------------

/// Runs one history twice: as it is, then with the engine stopped, as by a crash, between the
/// slot of every input and its record lines. Once each stop's next start caught the record up,
/// every scope of the second run holds the lines of the first, in the same order, but for their
/// times and the hashes that chain them. The history is the scripted one of stops, which must
/// write a line of each of `stop_kinds`, or `steps` random actions, which make no call that adds
/// a secret; in those the driver answers some effects and leaves others under way. With the tiny
/// limits the ring turns over in either, so some operations end after the events that started
/// them left it; with the default ones it does not, and `runtime.zig` tests that case alone.
fn stopsDifferential(gpa: Allocator, seed: u64, steps: ?u64, planted: Planted, buffers: ?loop.runtime.Buffers, scope_cache: ?*ScopeCheckCache, stats: *Stats) !?Violation {
    var machines: [2]SimSys = .{ .init(gpa, .{ .seed = seed }), .init(gpa, .{ .seed = seed }) };
    defer for (&machines) |*m| m.deinit();
    for (&machines, [2]bool{ false, true }) |*machine, stops| {
        var w: World = try .init(gpa, machine, .{ .seed = seed, .planted = planted, .stop_before_lines = stops, .keyed_answers = true, .buffers = buffers, .scope_cache = scope_cache });
        defer w.deinit();
        w.watch();
        if (steps) |n| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < n and w.violation == null) : (i += 1) {
                const roll = r.uintLessThan(u8, 100);
                const action: Action = if (roll < 55)
                    .{ .call = plainCall }
                else if (roll < 80)
                    .{ .drive = .{ .fail_percent = 20, .answer_percent = 40 } }
                else if (roll < 88)
                    .link_requested_plain
                else if (roll < 92)
                    .port_finished
                else
                    .{ .tick = r.uintLessThan(u64, 120 * std.time.ns_per_s) };
                w.run(action) catch break;
            }
        } else for (stop_scenario) |action| w.run(action) catch break;
        w.finish(null);
        add(stats, &w.stats);
        stats.runs += 1;
        if (w.violation) |v| return v;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const clean = try recordByScope(arena, &machines[0]);
    const stopped = try recordByScope(arena, &machines[1]);
    var v: Violation = .{ .property = .record_independent_of_stops, .step = 0 };
    if (clean.len == 0) {
        const written = std.fmt.bufPrint(&v.detail, "no record to compare", .{}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    var kinds_written: [stop_kinds.len]u64 = @splat(0);
    for (0..@max(clean.len, stopped.len)) |i| {
        const a: ?ScopeLines = if (i < clean.len) clean[i] else null;
        const b: ?ScopeLines = if (i < stopped.len) stopped[i] else null;
        if (a == null or b == null or !std.mem.eql(u8, a.?.name, b.?.name)) {
            const written = std.fmt.bufPrint(&v.detail, "the record holds other scopes: {s} and {s}", .{ if (a) |x| x.name else "none", if (b) |x| x.name else "none" }) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        const la = a.?.lines;
        const lb = b.?.lines;
        for (0..@max(la.len, lb.len)) |j| {
            const x: []const u8 = if (j < la.len) la[j] else "none";
            const y: []const u8 = if (j < lb.len) lb[j] else "none";
            if (!std.mem.eql(u8, x, y)) {
                // From a little before the first byte that differs.
                const at = (std.mem.indexOfDiff(u8, x, y) orelse 0) -| 16;
                const name = a.?.name[std.mem.indexOfScalar(u8, a.?.name, '/').? + 1 ..];
                const written = std.fmt.bufPrint(&v.detail, "{s}, line {d}: ...{s} | after stops: ...{s}", .{ name, j + 1, x[at..@min(x.len, at + 56)], y[at..@min(y.len, at + 56)] }) catch v.detail[0..];
                v.detail_len = written.len;
                return v;
            }
            stats.lines_compared += 1;
            inline for (stop_kinds, &kinds_written) |kind, *n| {
                n.* += @intFromBool(std.mem.indexOf(u8, x, "\"is\":\"fact\",\"kind\":\"" ++ kind ++ "\"") != null);
            }
        }
    }
    if (steps == null) for (stop_kinds, kinds_written) |kind, n| {
        if (n > 0) continue;
        const written = std.fmt.bufPrint(&v.detail, "the scripted history of stops wrote no {s} line to compare", .{kind}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    };
    return null;
}

/// The events the scripted history of stops must write lines of: those whose lines a catch-up
/// once wrote from what the process held rather than from the event alone.
const stop_kinds = [_][]const u8{ "computer_checkpoint", "operation_finished", "link_resolved", "port_state", "port_closed", "files_imported" };

/// The lines of one scope of the record, each without its time and the hash of the line before.
const ScopeLines = struct { name: []const u8, lines: []const []const u8 };

/// Every scope of every history of the record on `machine`, by path, each with its lines.
fn recordByScope(arena: Allocator, machine: *SimSys) ![]ScopeLines {
    const ops = machine.ops();
    var out: std.ArrayList(ScopeLines) = .empty;
    const histories = try ops.listDir(arena, data_path ++ "/record");
    std.mem.sort([]u8, histories, {}, lessThan);
    for (histories) |h| {
        var hbuf: sys.PathBuf = undefined;
        const hdir = try sys.pathZ(&hbuf, "{s}/record/{s}", .{ data_path, h });
        const scopes = try ops.listDir(arena, hdir);
        std.mem.sort([]u8, scopes, {}, lessThan);
        for (scopes) |name| {
            const computer: u64 = if (std.mem.eql(u8, name, "engine")) 0 else loop.recording.computerOfScope(name) orelse continue;
            var sbuf: sys.PathBuf = undefined;
            const dir = try sys.pathZ(&sbuf, "{s}/{s}", .{ hdir, name });
            var stored: std.ArrayList(u8) = .empty;
            _ = try recorder.queryWithSys(arena, &ops, dir, computer, .{}, &stored);
            var lines: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, stored.items, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
                _ = parsed.object.orderedRemove("time");
                _ = parsed.object.orderedRemove("prev");
                var aw: std.Io.Writer.Allocating = .init(arena);
                try std.json.Stringify.value(parsed, .{}, &aw.writer);
                try lines.append(arena, aw.written());
            }
            try out.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ h, name }), .lines = lines.items });
        }
    }
    return out.items;
}

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn nextRecordFile(files: []const SimSys.File, at: *usize) ?SimSys.File {
    while (at.* < files.len) {
        const f = files[at.*];
        at.* += 1;
        if (std.mem.startsWith(u8, f.path, data_path ++ "/record/")) return f;
    }
    return null;
}

fn freeFiles(gpa: Allocator, files: []SimSys.File) void {
    for (files) |f| gpa.free(f.path);
    gpa.free(files);
}

fn add(total: *Stats, more: *const Stats) void {
    inline for (@typeInfo(Stats).@"struct".field_names) |name| @field(total, name) += @field(more, name);
}

/// Runs the history that shows the fault `planted` caught.
fn runPlanted(gpa: Allocator, planted: Planted, buffers: loop.runtime.Buffers, scope_cache: *ScopeCheckCache, stats: *Stats) !?Violation {
    const finish_dedup = try gpa.create(FinishDedup);
    finish_dedup.* = .init(gpa);
    defer {
        finish_dedup.deinit();
        gpa.destroy(finish_dedup);
    }
    return switch (planted) {
        .label_from_value => differential(gpa, 1, null, planted, buffers, scope_cache, stats),
        .unlabelled_catch_up => stopsDifferential(gpa, 1, null, planted, buffers, scope_cache, stats),
        // A descriptor left open shows when the process stops without a crash.
        .descriptor_leaked => runScenario(gpa, .{ .seed = 1, .planted = planted, .buffers = buffers, .scope_cache = scope_cache, .finish_dedup = finish_dedup }, null, null, stats),
        // The machine stops right after the source's lines, before any input flushes them.
        .ack_before_flush => runActions(gpa, .{ .seed = 1, .planted = planted, .buffers = buffers, .scope_cache = scope_cache, .finish_dedup = finish_dedup }, &source_scenario, null, .lose_all, stats),
        // One flush fails, each in turn, and the machine stops at the end.
        .failed_flush_forgotten => for (1..200) |at| {
            const fault: sim_sys.Fault = .{ .at = at, .op = .flush, .effect = .fail_dropping };
            if (try runActions(gpa, .{ .seed = 1, .planted = planted, .buffers = buffers, .scope_cache = scope_cache, .finish_dedup = finish_dedup }, &source_scenario, fault, .lose_all, stats)) |v| break v;
        } else null,
        // One call fails, and the machine stops at the end.
        .head_unflushed_after_failure => runScenario(gpa, .{ .seed = 1, .planted = planted, .buffers = buffers, .scope_cache = scope_cache, .finish_dedup = finish_dedup }, .{ .at = 100, .op = .flush, .effect = .fail }, .lose_all, stats),
        .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .head_unflushed, .vault_not_told, .memory_only_vault, .values_swapped, .parent_rewritten, .import_told_twice, .value_written_at_start => runScenario(gpa, .{ .seed = 1, .planted = planted, .buffers = buffers, .scope_cache = scope_cache, .finish_dedup = finish_dedup }, null, .lose_all, stats),
    };
}

// ---------------------------------------------------------------------------------------------
// The program
// ---------------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    sim_threads.configure(init.minimal.environ);
    const args = try sim_args.merged(init.arena.allocator(), try init.minimal.args.toSlice(init.arena.allocator()), 4) orelse usage();
    const number = struct {
        fn of(a: []const [:0]const u8, i: usize, default: u64) u64 {
            if (a.len <= i) return default;
            return std.fmt.parseInt(u64, a[i], 10) catch usage();
        }
    }.of;
    const first = number(args, 1, 1);
    const seeds = number(args, 2, 4);
    const steps = number(args, 3, 2000);
    const stride = number(args, 4, 1);
    if (seeds == 0 or steps == 0 or stride == 0 or !sim_args.seedsFit(first, seeds, 4)) usage();
    const gpa = init.gpa;
    var stats: Stats = .{};
    var failed = false;
    var job2_opt: ?*SweepJob = null;
    var job2_err: ?anyerror = null;
    const j2_thread = if (workerCount(2) > 1) std.Thread.spawn(.{}, struct {
        fn build(out: *?*SweepJob, alloc: Allocator, f: u64, st: u64, e: *?anyerror) void {
            out.* = SweepJob.create(alloc, .{ .seed = f, .history = &ports_scenario }, st) catch |err| {
                e.* = err;
                return;
            };
        }
    }.build, .{ &job2_opt, gpa, first, stride, &job2_err }) catch null else null;
    if (j2_thread == null) {
        job2_opt = SweepJob.create(gpa, .{ .seed = first, .history = &ports_scenario }, stride) catch |err| blk: {
            job2_err = err;
            break :blk null;
        };
    }
    const j1_res = SweepJob.create(gpa, .{ .seed = first }, stride);
    if (j2_thread) |t| t.join();
    if (job2_err) |err| {
        if (j1_res) |j1| j1.destroy() else |_| {}
        return err;
    }
    const job2 = job2_opt.?;
    defer job2.destroy();
    const job1 = try j1_res;
    defer job1.destroy();

    const TaskKind = enum { random, diff_random, stops_random, diff_script, stops_script, rebuild };
    const Task = struct { kind: TaskKind, seed: u64 };
    const tasks_len: usize = @intCast(seeds * 3 + 3);
    const tasks = try init.arena.allocator().alloc(Task, tasks_len);
    var ti: usize = 0;
    var seed = first;
    // Place the longest single-threaded `random` jobs at the front so they overlap with sweeps.
    while (seed < first + seeds) : (seed += 1) {
        tasks[ti] = .{ .kind = .random, .seed = seed };
        ti += 1;
    }
    const t_front_end = ti;
    seed = first;
    while (seed < first + seeds) : (seed += 1) {
        tasks[ti] = .{ .kind = .stops_random, .seed = seed };
        ti += 1;
        tasks[ti] = .{ .kind = .diff_random, .seed = seed };
        ti += 1;
    }
    tasks[ti] = .{ .kind = .stops_script, .seed = first };
    ti += 1;
    tasks[ti] = .{ .kind = .diff_script, .seed = first };
    ti += 1;
    tasks[ti] = .{ .kind = .rebuild, .seed = first };

    var t_sync_gpa: SyncAllocator = .{ .child = gpa };
    const t_scope_cache = try ScopeCheckCache.create(t_sync_gpa.allocator());
    defer t_scope_cache.destroy(t_sync_gpa.allocator());
    const total_work = job1.chunks.len + job2.chunks.len + tasks.len;
    const n_workers = workerCount(@max(total_work, 1));
    var t_front_next: std.atomic.Value(usize) = .init(0);
    var t_back_next: std.atomic.Value(usize) = .init(t_front_end);
    var t_stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));
    var sweep_abort: std.atomic.Value(bool) = .init(false);

    const UnifiedCtx = struct {
        steps: u64,
        job1: *SweepJob,
        job2: *SweepJob,
        tasks: []const Task,
        t_front_end: usize,
        t_front_next: *std.atomic.Value(usize),
        t_back_next: *std.atomic.Value(usize),
        t_stop_at: *std.atomic.Value(usize),
        t_scope_cache: *ScopeCheckCache,
        sweep_abort: *std.atomic.Value(bool),
    };
    const UnifiedWorker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        local: Stats = .{},
        fail1: SweepWorkerFail = .{},
        fail2: SweepWorkerFail = .{},
        t_fail_idx: usize = std.math.maxInt(usize),
        t_v: ?Violation = null,
        t_err: ?anyerror = null,

        fn recordSetupErr(self: *@This(), ctx: *const UnifiedCtx, err: anyerror) void {
            self.t_err = err;
            self.t_fail_idx = 0;
            _ = ctx.t_stop_at.fetchMin(0, .acq_rel);
            ctx.sweep_abort.store(true, .release);
            _ = ctx.job1.stop_at.fetchMin(0, .acq_rel);
            _ = ctx.job2.stop_at.fetchMin(0, .acq_rel);
        }

        fn runTask(self: *@This(), ctx: *const UnifiedCtx, alloc: Allocator, buffers: loop.runtime.Buffers, idx: usize) bool {
            const t = ctx.tasks[idx];
            const res: anyerror!?Violation = switch (t.kind) {
                .random => runRandom(alloc, .{ .seed = t.seed, .buffers = buffers, .scope_cache = ctx.t_scope_cache }, ctx.steps, &self.local),
                .diff_random => differential(alloc, t.seed, ctx.steps / 4, .none, buffers, ctx.t_scope_cache, &self.local),
                .stops_random => stopsDifferential(alloc, t.seed, ctx.steps / 4, .none, buffers, ctx.t_scope_cache, &self.local),
                .diff_script => differential(alloc, t.seed, null, .none, buffers, ctx.t_scope_cache, &self.local),
                .stops_script => stopsDifferential(alloc, t.seed, null, .none, buffers, ctx.t_scope_cache, &self.local),
                .rebuild => runActions(alloc, .{ .seed = t.seed, .buffers = buffers, .scope_cache = ctx.t_scope_cache }, &rebuild_scenario, null, .lose_all, &self.local),
            };
            const maybe_v = res catch |err| {
                self.t_err = err;
                self.t_fail_idx = idx;
                _ = ctx.t_stop_at.fetchMin(idx, .acq_rel);
                return false;
            };
            if (maybe_v) |v| {
                self.t_v = v;
                self.t_fail_idx = idx;
                _ = ctx.t_stop_at.fetchMin(idx, .acq_rel);
                return false;
            }
            return true;
        }

        fn run(self: *@This(), ctx: *const UnifiedCtx) void {
            const pool = PoolAllocator.createOnHeap(self.dbg.allocator()) catch |err| {
                self.recordSetupErr(ctx, err);
                return;
            };
            defer pool.destroyOnHeap();
            const alloc = pool.allocator();
            const buffers = loop.runtime.Buffers.init(alloc) catch |err| {
                self.recordSetupErr(ctx, err);
                return;
            };
            defer buffers.deinit(alloc);
            const worker_body = alloc.create([api.body_size_max]u8) catch |err| {
                self.recordSetupErr(ctx, err);
                return;
            };
            defer alloc.destroy(worker_body);
            const worker_scratch = WorkerScratch.init(alloc) catch |err| {
                self.recordSetupErr(ctx, err);
                return;
            };
            defer worker_scratch.deinit(alloc);

            while (true) {
                const idx = ctx.t_front_next.fetchAdd(1, .monotonic);
                if (idx >= ctx.t_front_end or ctx.sweep_abort.load(.acquire) or idx >= ctx.t_stop_at.load(.acquire)) break;
                if (!self.runTask(ctx, alloc, buffers, idx)) break;
            }

            if (!ctx.sweep_abort.load(.acquire)) {
                ctx.job1.runWorker(alloc, buffers, worker_body, worker_scratch, &self.local, &self.fail1);
                if (ctx.job1.failed()) {
                    ctx.sweep_abort.store(true, .release);
                }
            }

            if (!ctx.sweep_abort.load(.acquire)) {
                ctx.job2.runWorker(alloc, buffers, worker_body, worker_scratch, &self.local, &self.fail2);
                if (ctx.job2.failed()) {
                    ctx.sweep_abort.store(true, .release);
                }
            }

            while (true) {
                if (ctx.sweep_abort.load(.acquire)) break;
                const idx = ctx.t_back_next.fetchAdd(1, .monotonic);
                if (idx >= ctx.tasks.len or idx >= ctx.t_stop_at.load(.acquire)) break;
                if (!self.runTask(ctx, alloc, buffers, idx)) break;
            }
        }
    };

    const uctx: UnifiedCtx = .{
        .steps = steps,
        .job1 = job1,
        .job2 = job2,
        .tasks = tasks,
        .t_front_end = t_front_end,
        .t_front_next = &t_front_next,
        .t_back_next = &t_back_next,
        .t_stop_at = &t_stop_at,
        .t_scope_cache = t_scope_cache,
        .sweep_abort = &sweep_abort,
    };
    const wstates = try gpa.alloc(UnifiedWorker, n_workers);
    defer gpa.free(wstates);
    for (wstates) |*ws| ws.* = .{};
    var wthreads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        wthreads[i - 1] = std.Thread.spawn(.{}, UnifiedWorker.run, .{ &wstates[i], &uctx }) catch null;
    }
    wstates[0].run(&uctx);
    for (wthreads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }

    var leaked = false;
    var fails1: [workers_max]SweepWorkerFail = undefined;
    var fails2: [workers_max]SweepWorkerFail = undefined;
    for (wstates, 0..) |*s, i| {
        if (s.dbg.deinit() == .leak) leaked = true;
        stats.add(&s.local);
        fails1[i] = s.fail1;
        fails2[i] = s.fail2;
    }

    if ((try job1.finishReport(fails1[0..n_workers])) != null) {
        failed = true;
    } else if ((try job2.finishReport(fails2[0..n_workers])) != null) {
        failed = true;
    }

    if (!failed) {
        var best_idx: usize = std.math.maxInt(usize);
        var best_worker: ?usize = null;
        for (wstates, 0..) |*s, i| {
            if ((s.t_err != null or s.t_v != null) and s.t_fail_idx < best_idx) {
                best_idx = s.t_fail_idx;
                best_worker = i;
            }
        }
        if (best_worker) |bi| {
            const s = &wstates[bi];
            if (s.t_err) |err| return err;
            if (s.t_v) |v| {
                const t = tasks[s.t_fail_idx];
                switch (t.kind) {
                    .random => std.debug.print("seed {d}: {t} at step {d}: {s}\n", .{ t.seed, v.property, v.step, v.text() }),
                    .diff_random => std.debug.print("seed {d}, the secret's value changed: {t}: {s}\n", .{ t.seed, v.property, v.text() }),
                    .stops_random => std.debug.print("seed {d}, stops before the record's lines: {t}: {s}\n", .{ t.seed, v.property, v.text() }),
                    .diff_script => std.debug.print("the scripted history, the secret's value changed: {t}: {s}\n", .{ v.property, v.text() }),
                    .stops_script => std.debug.print("the scripted history of stops: {t}: {s}\n", .{ v.property, v.text() }),
                    .rebuild => std.debug.print("the history whose engine/ is lost and put back: {t}: {s}\n", .{ v.property, v.text() }),
                }
                failed = true;
            }
        }
    }
    for (wstates) |*s| {
        if (s.t_err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;
    // A failure stops the workers wherever they are: the counts of such a run say nothing.
    if (failed) std.process.exit(1);
    std.debug.print("loop-sim: {d} values refilled, {d} acknowledged lines checked, {d} failures a source outlived, {d} receipts compared, {d} import lines checked, {d} engine/ lost and {d} put back\n", .{ stats.values_refilled, stats.acked_lines_checked, stats.sources_went_on, stats.receipts_compared, stats.imports_checked, stats.engines_lost, stats.engines_put_back });
    std.debug.print("loop-sim: {d} runs, {d} faults struck, {d} actions, {d} inputs acknowledged, {d} starts, {d} stops by a fault, {d} crashes, {d} warm restarts, {d} saves, {d} segments rotated, {d} scopes verified, {d} calls refused, {d} values redacted, {d} wall jumps, {d} record files compared, {d} bytes scanned for secrets, {d} stops before lines ({d} of registers, {d} of programs' words, {d} of ticks that expired a link), {d} lines compared after them\n", .{
        stats.runs,            stats.faults_struck,      stats.actions,               stats.inputs_acked,             stats.starts,
        stats.stops_by_fault,  stats.crashes,            stats.warm_restarts,         stats.saves,                    stats.segments_rotated,
        stats.scopes_verified, stats.calls_refused,      stats.secrets_redacted,      stats.wall_jumps,               stats.files_compared,
        stats.bytes_scanned,   stats.stops_before_lines, stats.stops_before_register, stats.stops_before_observation, stats.stops_before_expiry,
        stats.lines_compared,
    });
}

fn usage() noreturn {
    std.debug.print("usage: loop-sim [first seed] [seeds] [random steps] [sweep stride]\n", .{});
    std.process.exit(2);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn expectNone(v: ?Violation) !void {
    if (v) |found| {
        std.debug.print("{t} at step {d}: {s}\n", .{ found.property, found.step, found.text() });
        return error.TestUnexpectedResult;
    }
}

/// What `importsTold` found in one computer's record.
const Told = union(enum) {
    /// Every import line holds; this many lines were read.
    whole: u64,
    broken: struct { op: u64, why: []const u8 },
};

/// Reads one computer's record `lines` for its imports: each import whose `operation_finished`
/// is there is told by exactly one `files_imported` line; no import of `under_way` is told; and
/// a line told done carries the summary of what was sent.
fn importsTold(arena: Allocator, lines: []const receipts.Line, under_way: []const u64) Allocator.Error!Told {
    return analyzeImportsLines(arena, lines, under_way, null);
}

fn analyzeImportsLines(
    arena: Allocator,
    lines: []const receipts.Line,
    under_way: []const u64,
    out_told: ?*std.ArrayList(u64),
) Allocator.Error!Told {
    var told: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var started: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var ended: std.ArrayList(u64) = .empty;
    var n: u64 = 0;
    for (lines) |*l| {
        if (!receipts.fromEngine(l)) continue;
        if (std.mem.eql(u8, l.kind, "operation_started")) {
            const kind = receipts.strField(l.object, "operation_kind") orelse continue;
            if (!std.mem.eql(u8, kind, "import_files")) continue;
            const op = receipts.intField(l.object, "op") orelse return .{ .broken = .{ .op = 0, .why = "an import's start names no operation" } };
            try started.put(arena, op, {});
            continue;
        }
        if (std.mem.eql(u8, l.kind, "operation_finished")) {
            const op = receipts.intField(l.object, "op") orelse continue;
            try ended.append(arena, op);
            continue;
        }
        if (!std.mem.eql(u8, l.kind, "files_imported")) continue;
        const op = receipts.intField(l.object, "op") orelse return .{ .broken = .{ .op = 0, .why = "a line of an import names no operation" } };
        if ((try told.fetchPut(arena, op, {})) != null) return .{ .broken = .{ .op = op, .why = "the import is told twice" } };
        if (out_told) |ot| try ot.append(arena, op);
        if (std.mem.indexOfScalar(u64, under_way, op) != null) return .{ .broken = .{ .op = op, .why = "the import is told while it is under way" } };
        const outcome = switch (l.object.get("outcome") orelse return .{ .broken = .{ .op = op, .why = "an import's line says no outcome" } }) {
            .object => |o| o,
            else => return .{ .broken = .{ .op = op, .why = "an import's line says no outcome" } },
        };
        const kind = receipts.strField(outcome, "kind") orelse return .{ .broken = .{ .op = op, .why = "an import's line says no outcome" } };
        if (std.mem.eql(u8, kind, "done")) switch (l.object.get("summary") orelse .null) {
            .object => {},
            else => return .{ .broken = .{ .op = op, .why = "an import told done says nothing of what was sent" } },
        };
        n += 1;
    }
    for (ended.items) |op| {
        if (started.contains(op) and !told.contains(op)) return .{ .broken = .{ .op = op, .why = "the import ended with no line" } };
    }
    return .{ .whole = n };
}

test "the check of a record's import lines catches a line told twice, one missing, one under way and a done one with no summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { lines: []const []const u8, under_way: []const u64 = &.{}, broken: ?[]const u8 };
    const started = "operation_started|{\"op\":7,\"computer_id\":1,\"operation_kind\":\"import_files\",\"holds_computer\":true}";
    const finished = "operation_finished|{\"op\":7,\"outcome\":{\"kind\":\"done\"},\"computer_id\":1}";
    const done = "files_imported|{\"computer_id\":1,\"op\":7,\"outcome\":{\"kind\":\"done\"},\"summary\":{\"files\":1}}";
    const bare = "files_imported|{\"computer_id\":1,\"op\":7,\"outcome\":{\"kind\":\"done\"},\"summary\":null}";
    const failed = "files_imported|{\"computer_id\":1,\"op\":7,\"outcome\":{\"kind\":\"failed\",\"data\":\"destination_exists\"},\"summary\":null}";
    const cases = [_]Case{
        .{ .lines = &.{ started, done, finished }, .broken = null },
        .{ .lines = &.{ started, failed, finished }, .broken = null },
        // Started and not yet ended: no line is owed.
        .{ .lines = &.{started}, .broken = null },
        .{ .lines = &.{ started, done, done, finished }, .broken = "the import is told twice" },
        .{ .lines = &.{ started, finished }, .broken = "the import ended with no line" },
        .{ .lines = &.{ started, done }, .under_way = &.{7}, .broken = "the import is told while it is under way" },
        .{ .lines = &.{ started, bare, finished }, .broken = "an import told done says nothing of what was sent" },
    };
    for (cases) |c| {
        var lines: std.ArrayList(receipts.Line) = .empty;
        for (c.lines) |spec| {
            const bar = std.mem.indexOfScalar(u8, spec, '|').?;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, spec[bar + 1 ..], .{});
            var object = parsed.object;
            try object.put(arena, "source", .{ .object = blk: {
                var src: std.json.ObjectMap = .empty;
                try src.put(arena, "engine_event", .{ .integer = 1 });
                break :blk src;
            } });
            try lines.append(arena, .{ .raw = spec, .seq = 0, .time = "", .time_ns = 0, .is_fact = true, .kind = spec[0..bar], .object = object });
        }
        const told = try importsTold(arena, lines.items, c.under_way);
        switch (told) {
            .whole => try testing.expect(c.broken == null),
            .broken => |b| try testing.expectEqualStrings(c.broken orelse return error.TestUnexpectedResult, b.why),
        }
    }
}

test "the scripted history holds with no fault, and every feature that writes happens in it" {
    var stats: Stats = .{};
    try expectNone(try runScenario(testing.allocator, .{ .seed = 1 }, null, .lose_all, &stats));
    try testing.expect(stats.inputs_acked > 30);
    try testing.expect(stats.saves >= 2);
    try testing.expect(stats.segments_rotated > 0);
    try testing.expect(stats.secrets_redacted > 0);
    try testing.expect(stats.wall_jumps > 0);
    try testing.expect(stats.bytes_scanned > 0);
    // Refused: a secret's value in its own host, in another secret's name, in a label, in a
    // fork's and a computer's name, and in a host allowed and a host revoked.
    try testing.expect(stats.calls_refused >= 7);
}

/// Runs `actions` on `w`, and fails on the first violation.
fn runAll(w: *World, actions: []const Action) !void {
    for (actions) |action| w.run(action) catch break;
    try expectNone(w.violation);
}

/// The ports of `main` the engine holds, by guest port: none when null.
fn portOfMain(st: *const core.State, guest_port: u16) ?*const api.PortRow {
    const main_id = computerNamed(st, "main") orelse return null;
    for (st.ports.constSlice()) |*port| {
        if (port.computer == main_id and port.guest_port == guest_port) return port;
    }
    return null;
}

fn mainRow(st: *const core.State) !*const api.ComputerRow {
    const main_id = computerNamed(st, "main") orelse return error.TestUnexpectedResult;
    for (st.computers.constSlice()) |*row| if (row.id == main_id) return row;
    return error.TestUnexpectedResult;
}

test "ports through a stop that fails, one that gives up, a start while the old row closes, and a crash of the helper" {
    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1, .history = &ports_scenario });
    defer w.deinit();
    w.watch();
    try runAll(&w, &ports_open);
    var st = w.proc.?.state();
    try testing.expectEqual(api.PortState.open, portOfMain(st, 3000).?.state);
    try testing.expectEqual(api.PortGrantedBy.pre_grant, portOfMain(st, 3000).?.granted_by);
    try testing.expectEqual(api.PortState.open, portOfMain(st, 5173).?.state);

    // The stop fails while its closes are out: they end after it, and the pre-grant opens 3000
    // again on the computer that runs on. Your forward does not come back.
    try runAll(&w, &ports_stop_fails);
    st = w.proc.?.state();
    try testing.expectEqual(api.ComputerState.running, (try mainRow(st)).state);
    try testing.expectEqual(api.PortState.open, portOfMain(st, 3000).?.state);
    try testing.expect(portOfMain(st, 5173) == null);
    try testing.expectEqual(@as(u16, 0), st.operations.len);

    // The stop gives up; the helper's exit then stops the computer. Its listeners go with the
    // run, its pre-grants stay.
    try runAll(&w, &ports_stop_gives_up);
    st = w.proc.?.state();
    try testing.expectEqual(api.ComputerState.stopped, (try mainRow(st)).state);
    try testing.expectEqual(@as(u16, 0), st.ports.len);
    try testing.expectEqual(@as(u16, 0), st.listeners.len);
    try testing.expectEqual(@as(u16, 1), st.port_grants.len);
    try testing.expectEqual(@as(u16, 0), st.operations.len);

    // Started again, stopped with the close of 3000 left out, started again: the listener is
    // reported while the row of the run before still closes, and nothing opens yet.
    try runAll(&w, &ports_start_while_closing);
    st = w.proc.?.state();
    const old = portOfMain(st, 3000).?;
    try testing.expectEqual(api.PortState.closing, old.state);
    try testing.expectEqual(api.ComputerState.running, (try mainRow(st)).state);
    const old_id = old.id;
    // The old row goes; the pre-grant opens 3000 for the run that goes on.
    try runAll(&w, &ports_old_row_closes);
    st = w.proc.?.state();
    const now = portOfMain(st, 3000).?;
    try testing.expect(now.id != old_id);
    try testing.expectEqual(api.PortState.open, now.state);
    try testing.expectEqual(api.PortGrantedBy.pre_grant, now.granted_by);

    // A port open, one closing and one opening when the helper crashes: every row goes.
    try runAll(&w, ports_helper_crashes[0..4]);
    st = w.proc.?.state();
    try testing.expectEqual(api.PortState.open, portOfMain(st, 3000).?.state);
    try testing.expectEqual(api.PortState.closing, portOfMain(st, 0).?.state);
    try testing.expectEqual(api.PortState.opening, portOfMain(st, 5173).?.state);
    try runAll(&w, ports_helper_crashes[4..]);
    st = w.proc.?.state();
    try testing.expectEqual(api.ComputerState.stopped, (try mainRow(st)).state);
    try testing.expectEqual(@as(u16, 0), st.ports.len);
    try testing.expectEqual(@as(u16, 0), st.operations.len);
    w.finish(.lose_all);
    try expectNone(w.violation);
}

test "a failure or a crash at every fifth call of the ports' history loses no acknowledged input" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 5, .history = &ports_scenario }, 5, &stats));
    try testing.expect(stats.crashes > 0);
    try testing.expectEqual(stats.runs, stats.faults_struck);
}

test "a record whose head is written before its lines are on the disk is caught by the sweeps of both histories" {
    for ([_]Planted{ .head_unflushed, .head_unflushed_after_failure }) |planted| {
        var stats: Stats = .{};
        const ports = try sweep(testing.allocator, .{ .seed = 5, .history = &ports_scenario, .planted = planted }, 5, &stats);
        try testing.expectEqual(Property.record_verifies, (ports orelse return error.TestUnexpectedResult).property);
        const scripted = try sweep(testing.allocator, .{ .seed = 3, .planted = planted }, 7, &stats);
        try testing.expectEqual(Property.record_verifies, (scripted orelse return error.TestUnexpectedResult).property);
    }
}

test "a failure or a crash at every call while a computer is paused for its disk and resumed loses nothing, and leaves the build before a directory it opens" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 6, .history = &paused_scenario }, 1, &stats));
    try testing.expect(stats.crashes > 0);
    try testing.expectEqual(stats.runs, stats.faults_struck);
}

test "the secrets' values differ in length, need JSON's escapes, and differ in base64's two alphabets" {
    for ([_]Values{ values_a, values_b }) |v| {
        try testing.expect(input.validComputerName(v.second));
        try testing.expect(std.mem.indexOfAny(u8, v.first, "\"\\") != null);
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        try testing.expect(!std.mem.eql(u8, std.base64.standard.Encoder.encode(&a, v.first), std.base64.url_safe.Encoder.encode(&b, v.first)));
        try testing.expectEqualStrings(v.first[v.first.len - v.overlap ..], v.second[0..v.overlap]);
    }
    try testing.expect(values_a.first.len != values_b.first.len and values_a.second.len != values_b.second.len);
}

/// A source that writes on: enough lines to begin segments of the record.
const source_goes_on_scenario = source_scenario ++ [_]Action{ .source_line, .source_line, .source_line, .source_line, .source_line, .source_line };

test "a failure at any call of the history of a source that writes on, and a stop after any line since, loses no line acknowledged" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 7, .history = &source_goes_on_scenario }, 1, &stats));
    try testing.expect(stats.sources_went_on > 0 and stats.segments_rotated > 0 and stats.acked_lines_checked > 0);
    try testing.expectEqual(stats.runs, stats.faults_struck);
}

test "a failure or a crash at every seventh call loses no acknowledged input, and the record reads" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 3 }, 7, &stats));
    try testing.expect(stats.crashes > 0 and stats.warm_restarts > 0);
    try testing.expectEqual(stats.runs, stats.faults_struck);
}

fn runParallelTestTasks(
    comptime Task: type,
    tasks: []const Task,
    comptime runOne: fn (Allocator, loop.runtime.Buffers, *ScopeCheckCache, Task, *Stats) anyerror!?Violation,
    stats: *Stats,
) !?Violation {
    if (tasks.len == 0) return null;
    var sync_gpa: SyncAllocator = .{ .child = testing.allocator };
    const scope_cache = try ScopeCheckCache.create(sync_gpa.allocator());
    defer scope_cache.destroy(sync_gpa.allocator());

    const n_workers = workerCount(tasks.len);
    var next_idx: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(tasks.len);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        local: Stats = .{},
        fail_idx: usize = std.math.maxInt(usize),
        v: ?Violation = null,
        err: ?anyerror = null,

        fn run(self: *@This(), list: []const Task, sc: *ScopeCheckCache, next: *std.atomic.Value(usize), stop: *std.atomic.Value(usize)) void {
            const pool = PoolAllocator.createOnHeap(self.dbg.allocator()) catch |err| {
                self.err = err;
                self.fail_idx = 0;
                _ = stop.fetchMin(0, .acq_rel);
                return;
            };
            defer pool.destroyOnHeap();
            const alloc = pool.allocator();
            const buffers = loop.runtime.Buffers.init(alloc) catch |err| {
                self.err = err;
                self.fail_idx = 0;
                _ = stop.fetchMin(0, .acq_rel);
                return;
            };
            defer buffers.deinit(alloc);
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= list.len or idx >= stop.load(.acquire)) return;
                const maybe_v = runOne(alloc, buffers, sc, list[idx], &self.local) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                if (maybe_v) |v| {
                    self.v = v;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                }
            }
        }
    };

    var workers: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &workers[i], tasks, scope_cache, &next_idx, &stop_at }) catch null;
    }
    workers[0].run(tasks, scope_cache, &next_idx, &stop_at);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }

    var leaked = false;
    var best_idx: usize = std.math.maxInt(usize);
    var best_v: ?Violation = null;
    var best_err: ?anyerror = null;
    for (workers[0..n_workers]) |*w| {
        if (w.dbg.deinit() == .leak) leaked = true;
        stats.add(&w.local);
        if ((w.err != null or w.v != null) and w.fail_idx < best_idx) {
            best_idx = w.fail_idx;
            best_v = w.v;
            best_err = w.err;
        }
    }
    if (best_err) |err| return err;
    if (leaked) return error.MemoryLeak;
    return best_v;
}

test "random histories with crashes, faults and clock jumps hold" {
    const seeds = [_]u64{ 1, 2 };
    var stats: Stats = .{};
    try expectNone(try runParallelTestTasks(u64, &seeds, struct {
        fn one(alloc: Allocator, buffers: loop.runtime.Buffers, sc: *ScopeCheckCache, seed: u64, st: *Stats) !?Violation {
            return runRandom(alloc, .{ .seed = seed, .buffers = buffers, .scope_cache = sc }, 400, st);
        }
    }.one, &stats));
    try testing.expect(stats.crashes > 0);
}

test "no secret's value is ever written, and the record is the same whatever it is" {
    const Task = struct { seed: u64, steps: ?u64 };
    const tasks = [_]Task{ .{ .seed = 1, .steps = null }, .{ .seed = 5, .steps = 150 } };
    var stats: Stats = .{};
    try expectNone(try runParallelTestTasks(Task, &tasks, struct {
        fn one(alloc: Allocator, buffers: loop.runtime.Buffers, sc: *ScopeCheckCache, t: Task, st: *Stats) !?Violation {
            return differential(alloc, t.seed, t.steps, .none, buffers, sc, st);
        }
    }.one, &stats));
    try testing.expect(stats.files_compared > 0 and stats.bytes_scanned > 0);
}

test "a stop between an input's slot and its lines changes no line of the record but its time" {
    const Task = struct { seed: u64, steps: ?u64 };
    const tasks = [_]Task{
        .{ .seed = 1, .steps = null },
        .{ .seed = 1, .steps = 400 },
        .{ .seed = 2, .steps = 400 },
        .{ .seed = 3, .steps = 400 },
    };
    var scripted_stops: std.atomic.Value(u64) = .init(0);
    const Wrap = struct {
        task: Task,
        scripted_out: ?*std.atomic.Value(u64),
    };
    const wrapped = [_]Wrap{
        .{ .task = tasks[0], .scripted_out = &scripted_stops },
        .{ .task = tasks[1], .scripted_out = null },
        .{ .task = tasks[2], .scripted_out = null },
        .{ .task = tasks[3], .scripted_out = null },
    };
    var stats: Stats = .{};
    try expectNone(try runParallelTestTasks(Wrap, &wrapped, struct {
        fn one(alloc: Allocator, buffers: loop.runtime.Buffers, sc: *ScopeCheckCache, w: Wrap, st: *Stats) !?Violation {
            var local: Stats = .{};
            const v = try stopsDifferential(alloc, w.task.seed, w.task.steps, .none, buffers, sc, &local);
            if (w.scripted_out) |out| out.store(local.stops_before_lines, .release);
            st.add(&local);
            return v;
        }
    }.one, &stats));
    const scripted = scripted_stops.load(.acquire);
    try testing.expect(scripted >= 10);
    try testing.expect(stats.stops_before_lines > scripted and stats.lines_compared > 200);
}

test "the run with stops stops before the lines of every kind of input, a tick that expires a link among them" {
    const pool = try PoolAllocator.createOnHeap(testing.allocator);
    defer pool.destroyOnHeap();
    const alloc = pool.allocator();
    const buffers = try loop.runtime.Buffers.init(alloc);
    defer buffers.deinit(alloc);
    const scope_cache = try ScopeCheckCache.create(alloc);
    defer scope_cache.destroy(alloc);
    var stats: Stats = .{};
    try expectNone(try stopsDifferential(alloc, 1, null, .none, buffers, scope_cache, &stats));
    if (stats.stops_before_register == 0 or stats.stops_before_observation < 2 or stats.stops_before_expiry == 0) {
        std.debug.print("stops before the lines of {d} registers, {d} programs' words and {d} ticks that expired a link\n", .{ stats.stops_before_register, stats.stops_before_observation, stats.stops_before_expiry });
        return error.TestUnexpectedResult;
    }
}

test "every check catches the fault planted for it, and no other check does first" {
    // Every plant but `none`.
    const planted = comptime std.enums.values(Planted)[1..];
    var stats: Stats = .{};
    _ = try runParallelTestTasks(Planted, planted, struct {
        fn one(alloc: Allocator, buffers: loop.runtime.Buffers, sc: *ScopeCheckCache, p: Planted, st: *Stats) !?Violation {
            const v = try runPlanted(alloc, p, buffers, sc, st) orelse {
                std.debug.print("{t}: the fault was not caught\n", .{p});
                return error.TestUnexpectedResult;
            };
            if (v.property != caught_by.get(p)) {
                std.debug.print("{t}: the fault was caught by {t}: {s}\n", .{ p, v.property, v.text() });
                return error.TestUnexpectedResult;
            }
            return null;
        }
    }.one, &stats);
}

test "after a restart the vault holds every value again, from the Keychain: a URL with a value given before is dropped" {
    // Before the restart, a link URL holding either value is dropped and wiped (`link-channel-rule`).
    // After it, the vault holds both again before any word of a driver is applied, and the same URL
    // is dropped again without entering state or the record (`SecretNeverRecorded`, `VaultRefills`).
    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1 });
    defer w.deinit();
    w.watch();
    for ([_]Action{ .register, .{ .call = script.setupMain }, .{ .drive = .{} }, .{ .call = script.startMain }, .{ .drive = .{} }, .{ .call = script.addFirst }, .{ .call = script.addSecond }, .link_requested }) |a| try w.run(a);
    try expectNone(w.violation);
    try testing.expectEqual(@as(usize, 2), w.proc.?.vault.count());
    try testing.expectEqual(@as(u64, 1), w.proc.?.stats.dropped);
    try testing.expectEqual(@as(usize, 0), w.proc.?.state().links.len);
    w.crash(.lose_all);
    try w.run(.link_requested);
    try expectNone(w.violation);
    const st = w.proc.?.state();
    try testing.expectEqual(@as(usize, 2), w.proc.?.vault.count());
    try testing.expectEqual(@as(u64, 1), w.proc.?.stats.dropped);
    try testing.expectEqual(@as(usize, 0), st.links.len);
}

test "an engine/ lost and put back: each secret only ever gets its own value, and no value is written in either history" {
    var stats: Stats = .{};
    {
        const pool = try PoolAllocator.createOnHeap(testing.allocator);
        defer pool.destroyOnHeap();
        const alloc = pool.allocator();
        const buffers = try loop.runtime.Buffers.init(alloc);
        defer buffers.deinit(alloc);
        const scope_cache = try ScopeCheckCache.create(alloc);
        defer scope_cache.destroy(alloc);
        try expectNone(try runActions(alloc, .{ .seed = 1, .buffers = buffers, .scope_cache = scope_cache }, &rebuild_scenario, null, .lose_all, &stats));
    }
    try testing.expectEqual(@as(u64, 2), stats.engines_lost);
    try testing.expectEqual(@as(u64, 2), stats.engines_put_back);
    try testing.expect(stats.values_refilled > 0);
    // The same with a crash at every seventh call of it.
    var ks: [57]u64 = undefined;
    var n_ks: usize = 0;
    var k: u64 = 1;
    while (k < 400) : (k += 7) {
        ks[n_ks] = k;
        n_ks += 1;
    }
    try expectNone(try runParallelTestTasks(u64, ks[0..n_ks], struct {
        fn one(alloc: Allocator, buffers: loop.runtime.Buffers, sc: *ScopeCheckCache, at: u64, st: *Stats) !?Violation {
            return runActions(alloc, .{ .seed = at, .buffers = buffers, .scope_cache = sc }, &rebuild_scenario, .{ .at = at, .effect = .crash }, .lose_all, st);
        }
    }.one, &stats));
}

test "the scripted history acknowledges a source's lines and cuts receipts along their parents, and holds" {
    var stats: Stats = .{};
    try expectNone(try runScenario(testing.allocator, .{ .seed = 3 }, null, .lose_all, &stats));
    try testing.expect(stats.acked_lines_checked > 0);
    try testing.expect(stats.imports_checked > 0);
    try testing.expect(stats.receipts_compared > 0);
}

test "a bundle replaces only an empty directory or an earlier bundle, whatever mix of files the place holds" {
    const names = [_][]const u8{ loop.bundle_marker, "receipt.md", "record.jsonl", "diffs.json", "notes.txt" };
    var md = "new\n".*;
    const b: receipts.Bundle = .{ .receipt_md = &md, .record_jsonl = null, .diffs_json = null };
    // Every set of files the place can hold, its marker Ravine's text or another, and no place
    // at all.
    var set: u32 = 0;
    while (set <= 1 << (names.len + 1)) : (set += 1) {
        var sim: SimSys = .init(testing.allocator, .{ .seed = set });
        defer sim.deinit();
        const ops = sim.ops();
        sim.mkdirDurable("/out");
        const absent = set == 1 << (names.len + 1);
        // The last bit: the marker holds what Ravine writes in it.
        const ravine_marker = set & (1 << names.len) != 0;
        if (!absent) {
            sim.mkdirDurable("/out/place");
            for (names, 0..) |n, i| if (set & (@as(u32, 1) << @intCast(i)) != 0) {
                var buf: [64]u8 = undefined;
                const held_text = if (i == 0 and ravine_marker) loop.bundle_marker_text else "mine\n";
                sim.writeDurable(try std.fmt.bufPrint(&buf, "/out/place/{s}", .{n}), held_text);
            };
        }
        const has = struct {
            fn bit(s_: u32, i: u5) bool {
                return s_ & (@as(u32, 1) << i) != 0;
            }
        }.bit;
        const files = set & ((1 << names.len) - 1);
        const takes = absent or files == 0 or (!has(set, 4) and has(set, 0) and ravine_marker and has(set, 1));
        if (loop.writeBundle(&ops, "/out/place", &b)) |_| {
            try testing.expect(takes);
            try testing.expectEqualStrings("new\n", sim.contents("/out/place/receipt.md").?);
            try testing.expectEqualStrings(loop.bundle_marker_text, sim.contents("/out/place/" ++ loop.bundle_marker).?);
            try testing.expect(!sim.exists("/out/place/notes.txt"));
        } else |err| {
            try testing.expectEqual(error.NotAllowed, err);
            try testing.expect(!takes);
            for (names, 0..) |n, i| if (has(set, @intCast(i))) {
                var buf: [64]u8 = undefined;
                const held_text = if (i == 0 and ravine_marker) loop.bundle_marker_text else "mine\n";
                try testing.expectEqualStrings(held_text, sim.contents(try std.fmt.bufPrint(&buf, "/out/place/{s}", .{n})).?);
            };
        }
        // Nothing staged is left beside the place.
        const listed = try ops.listDir(testing.allocator, "/out");
        defer sys.freeNames(testing.allocator, listed);
        try testing.expectEqual(@as(usize, 1), listed.len);
    }
}

test "an add whose slot is lost, then another secret under its number, deleted: no value is written after a start" {
    // The sequence of round 1's finding: the first add's item is written under the next number
    // and its slot is lost; the second secret takes that number and is deleted; after a start a
    // program asks to open a URL that holds both values.
    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1 });
    defer w.deinit();
    w.watch();
    for ([_]Action{ .register, .{ .call = script.setupMain }, .{ .drive = .{} } }) |a| try w.run(a);
    {
        const p = try w.ensureStarted();
        machine.fault = .{ .at = machine.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash };
        if (w.call(p, script.addFirst(&w).?)) |_| return error.TestUnexpectedResult else |_| {}
        machine.fault = null;
        w.afterStop();
    }
    for ([_]Action{ .{ .call = script.addSecond }, .{ .call = script.deleteSecond }, .{ .drive = .{} } }) |a| try w.run(a);
    w.crash(.lose_all);
    try w.run(.link_requested_any);
    try expectNone(w.violation);
    const st = w.proc.?.state();
    try testing.expectEqual(@as(usize, 0), st.secrets.len);
    for (st.links.constSlice()) |*l| for (w.forms) |fs| for (fs) |f| try testing.expect(std.mem.indexOf(u8, l.url.slice(), f) == null);
}

test "the check of receipts catches a receipt that leaves out the line saying its computer went back" {
    var stats: Stats = .{};
    const v = (try runScenario(testing.allocator, .{ .seed = 1, .drop_restore_notice = true }, null, null, &stats)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Property.receipts_follow_lineage, v.property);
}

test "SecretMatcher matches std.mem.indexOf across min_len edge cases, hash2 collisions, overlapping prefixes, and 64 needles" {
    const naiveAny = struct {
        fn find(needles: []const []const u8, hay: []const u8) bool {
            for (needles) |n| {
                if (std.mem.indexOf(u8, hay, n) != null) return true;
            }
            return false;
        }
    }.find;

    const checkParity = struct {
        fn run(m: *SecretMatcher, needles: []const []const u8, haystacks: []const []const u8) !void {
            m.initFromNeedles(needles);
            for (haystacks) |hay| {
                const got = m.findFirst(hay);
                const want = naiveAny(needles, hay);
                try testing.expectEqual(want, got != null);
                if (got) |matched| {
                    try testing.expect(std.mem.indexOf(u8, hay, matched) != null);
                }
            }
        }
    }.run;

    const m = try testing.allocator.create(SecretMatcher);
    defer testing.allocator.destroy(m);

    // Empty needle set.
    try checkParity(m, &.{}, &.{ "", "abc", "hello world" });

    // min_len == 0 and min_len == 1 (fallback path).
    try checkParity(m, &.{ "", "abc" }, &.{ "", "xyz", "abc" });
    try checkParity(m, &.{ "z", "abc" }, &.{ "", "xy", "xyz", "abc", "a" });

    // min_len == 2, overlapping prefixes, and hash2 collisions:
    // hash2(0x00, 0x10) == hash2(0x01, 0x00) == 0x010.
    try checkParity(
        m,
        &.{ "ab", "abc", "abcdef", "bcde", "\x00\x10X", "\x01\x00Y" },
        &.{
            "",
            "a",
            "ba",
            "ab",
            "xab",
            "xabcdefy",
            "zbcde",
            "\x00\x10Z",
            "\x01\x00Z",
            "prefix\x00\x10Xsuffix",
            "prefix\x01\x00Ysuffix",
            "\x00\x10\x01\x00Y",
        },
    );

    // min_len in {255, 256, 257}: exercises cap_shift == 255 boundary.
    var long_buf: [260]u8 = @splat('A');
    long_buf[253] = 'B';
    long_buf[254] = 'C';
    long_buf[255] = 'D';
    long_buf[256] = 'E';
    for ([_]usize{ 255, 256, 257 }) |nlen| {
        const needle = long_buf[0..nlen];
        var exact_with_prefix: [270]u8 = @splat('z');
        @memcpy(exact_with_prefix[5..][0..nlen], needle);
        var miss = exact_with_prefix;
        miss[5 + nlen - 1] = 'Q';
        try checkParity(
            m,
            &.{needle},
            &.{
                "",
                needle[0 .. nlen - 1],
                needle,
                exact_with_prefix[0 .. 5 + nlen],
                exact_with_prefix[0 .. 5 + nlen + 3],
                miss[0 .. 5 + nlen + 3],
            },
        );
    }

    // 64 needles (verifying full u64 mask including bit 63) + randomized parity check.
    var needle_storage: [SecretMatcher.max_needles][12]u8 = undefined;
    var needle_slices: [SecretMatcher.max_needles][]const u8 = undefined;
    for (0..SecretMatcher.max_needles) |i| {
        _ = try std.fmt.bufPrint(&needle_storage[i], "tok-{d:0>2}-end!!", .{i});
        needle_slices[i] = &needle_storage[i];
    }
    m.initFromNeedles(&needle_slices);
    try testing.expectEqual(@as(usize, 64), m.count);
    try testing.expect(m.findFirst("prefix tok-63-end!! suffix") != null);
    try testing.expect(m.findFirst("prefix tok-00-end!! suffix") != null);
    try testing.expect(m.findFirst("prefix tok-64-end!! suffix") == null);

    // Randomized parity against std.mem.indexOf on a tiny alphabet with many collisions.
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    var r_bufs: [8][6]u8 = undefined;
    var r_needles: [8][]const u8 = undefined;
    var hay_buf: [64]u8 = undefined;
    for (0..200) |_| {
        const n_cnt = r.intRangeAtMost(usize, 1, 8);
        for (0..n_cnt) |i| {
            const l = r.intRangeAtMost(usize, 2, 6);
            for (r_bufs[i][0..l]) |*c| c.* = if (r.boolean()) 'a' else 'b';
            r_needles[i] = r_bufs[i][0..l];
        }
        m.initFromNeedles(r_needles[0..n_cnt]);
        for (0..10) |_| {
            const hl = r.uintAtMost(usize, hay_buf.len);
            for (hay_buf[0..hl]) |*c| c.* = if (r.boolean()) 'a' else 'b';
            const hay = hay_buf[0..hl];
            const got = m.findFirst(hay);
            try testing.expectEqual(naiveAny(r_needles[0..n_cnt], hay), got != null);
            if (got) |matched| try testing.expect(std.mem.indexOf(u8, hay, matched) != null);
        }
    }
}

test "PoolAllocator poisons freed and reused blocks and supports resize, remap, and large allocations" {
    const pool = try PoolAllocator.createOnHeap(testing.allocator);
    defer pool.destroyOnHeap();
    const alloc = pool.allocator();

    // Small pooled allocation: write, free, reallocate from same bucket, verify 0xAA poisoning.
    const a = try alloc.alloc(u8, 40);
    @memset(a, 0x55);
    alloc.free(a);
    const b = try alloc.alloc(u8, 40);
    defer alloc.free(b);
    for (b) |byte| try testing.expectEqual(@as(u8, 0xAA), byte);

    // In-bucket resize shrink and grow poison newly exposed/freed tail bytes.
    var c = try alloc.alloc(u8, 48);
    @memset(c, 0x33);
    try testing.expect(alloc.resize(c, 36));
    c = c[0..36];
    try testing.expect(alloc.resize(c, 48));
    c = c.ptr[0..48];
    for (c[0..36]) |byte| try testing.expectEqual(@as(u8, 0x33), byte);
    for (c[36..48]) |byte| try testing.expectEqual(@as(u8, 0xAA), byte);
    // In-bucket remap updates tracked length and poisons tail; cross-bucket remap returns null.
    c = alloc.remap(c, 40) orelse return error.TestUnexpectedResult;
    c = alloc.remap(c, 48) orelse return error.TestUnexpectedResult;
    for (c[40..48]) |byte| try testing.expectEqual(@as(u8, 0xAA), byte);
    try testing.expect(alloc.remap(c, 200) == null);
    alloc.free(c);

    // Oversized allocation (> max_size) bypasses the pool cleanly.
    const big = try alloc.alloc(u8, PoolAllocator.max_size + 4096);
    big[0] = 7;
    big[big.len - 1] = 9;
    alloc.free(big);
}

test "RuntimeSnap restores a vault grown past limits.secrets with holes without hanging" {
    const buffers = try loop.runtime.Buffers.init(testing.allocator);
    defer buffers.deinit(testing.allocator);

    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1, .buffers = buffers });
    defer w.deinit();
    w.watch();

    const p = try w.ensureStarted();
    // Grow vault strictly past `limits.secrets` (`base.len`), then punch holes both in base and
    // in overflow slots so `reserve()` would return immediately on the first hole.
    const total_added = core.limits.secrets + 3;
    for (0..total_added) |i| {
        var vbuf: [24]u8 = undefined;
        const val = try std.fmt.bufPrint(&vbuf, "vault-hole-val-{d}", .{i});
        try p.vault.putSearched(@fromBackingInt(i + 1), val);
    }
    try testing.expectEqual(total_added, p.vault.entries.items.len);
    p.vault.erase(@fromBackingInt(1)); // hole inside base (< limits.secrets)
    p.vault.erase(@fromBackingInt(core.limits.secrets + 1)); // hole past base (>= limits.secrets)
    try testing.expectEqual(total_added - 2, p.vault.searched());

    var snap = try RuntimeSnap.capture(testing.allocator, p);
    defer snap.deinit(testing.allocator);

    const buffers2 = try loop.runtime.Buffers.init(testing.allocator);
    defer buffers2.deinit(testing.allocator);
    var machine2 = try machine.clone(testing.allocator);
    defer machine2.deinit();
    var w2: World = try .init(testing.allocator, &machine2, .{ .seed = 1, .buffers = buffers2 });
    defer w2.deinit();
    w2.watch();

    const restored = try snap.restore(testing.allocator, &w2, buffers2, null);
    w2.proc = restored;

    try testing.expectEqual(total_added, restored.vault.entries.items.len);
    try testing.expectEqual(total_added - 2, restored.vault.searched());
    try testing.expect(!restored.vault.entries.items[0].used);
    try testing.expect(!restored.vault.entries.items[core.limits.secrets].used);
    try testing.expect(restored.vault.appearsIn("vault-hole-val-1"));
    var last_buf: [24]u8 = undefined;
    const last_val = try std.fmt.bufPrint(&last_buf, "vault-hole-val-{d}", .{total_added - 1});
    try testing.expect(restored.vault.appearsIn(last_val));
    try testing.expect(!restored.vault.appearsIn("vault-hole-val-0"));
}

test "sweep exercises fast paths and catches every post-stop planted fault by its own property" {
    const Case = struct { planted: Planted, history: []const Action, stride: u64 };
    const cases = [_]Case{
        .{ .planted = .layout_damaged, .history = &scenario, .stride = 19 },
        .{ .planted = .state_broken, .history = &scenario, .stride = 19 },
        .{ .planted = .nothing_flushed, .history = &scenario, .stride = 19 },
        .{ .planted = .record_damaged, .history = &scenario, .stride = 19 },
        .{ .planted = .descriptor_leaked, .history = &scenario, .stride = 19 },
        .{ .planted = .memory_only_vault, .history = &scenario, .stride = 19 },
        .{ .planted = .values_swapped, .history = &scenario, .stride = 19 },
        .{ .planted = .ack_before_flush, .history = &source_scenario, .stride = 1 },
        .{ .planted = .failed_flush_forgotten, .history = &source_scenario, .stride = 1 },
        .{ .planted = .parent_rewritten, .history = &scenario, .stride = 19 },
        .{ .planted = .import_told_twice, .history = &scenario, .stride = 19 },
        .{ .planted = .value_written_at_start, .history = &scenario, .stride = 19 },
    };
    const n_workers = workerCount(cases.len);
    var next_idx: std.atomic.Value(usize) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        err: ?anyerror = null,

        fn run(self: *@This(), list: []const Case, next: *std.atomic.Value(usize), abort: *std.atomic.Value(bool)) void {
            const backing = self.dbg.allocator();
            const pool = PoolAllocator.createOnHeap(backing) catch |err| {
                self.err = err;
                abort.store(true, .release);
                return;
            };
            defer pool.destroyOnHeap();
            const alloc = pool.allocator();
            const buffers = loop.runtime.Buffers.init(alloc) catch |err| {
                self.err = err;
                abort.store(true, .release);
                return;
            };
            defer buffers.deinit(alloc);
            const worker_body = alloc.create([api.body_size_max]u8) catch |err| {
                self.err = err;
                abort.store(true, .release);
                return;
            };
            defer alloc.destroy(worker_body);
            const worker_scratch = WorkerScratch.init(alloc) catch |err| {
                self.err = err;
                abort.store(true, .release);
                return;
            };
            defer worker_scratch.deinit(alloc);

            while (true) {
                if (abort.load(.acquire)) return;
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= list.len) return;
                const c = list[idx];
                const job = SweepJob.create(backing, .{ .seed = 1, .planted = c.planted, .history = c.history }, c.stride) catch |err| {
                    self.err = err;
                    abort.store(true, .release);
                    return;
                };
                defer job.destroy();
                var stats: Stats = .{};
                var fail: SweepWorkerFail = .{};
                if (job.total > 0) job.runWorker(alloc, buffers, worker_body, worker_scratch, &stats, &fail);
                const maybe_v = job.finishReport(&.{fail}) catch |err| {
                    self.err = err;
                    abort.store(true, .release);
                    return;
                };
                const v = maybe_v orelse {
                    std.debug.print("sweep: {t} was not caught\n", .{c.planted});
                    self.err = error.TestUnexpectedResult;
                    abort.store(true, .release);
                    return;
                };
                if (v.property != caught_by.get(c.planted)) {
                    std.debug.print("sweep: {t} was caught by {t}: {s}\n", .{ c.planted, v.property, v.text() });
                    self.err = error.TestUnexpectedResult;
                    abort.store(true, .release);
                    return;
                }
            }
        }
    };

    var workers: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &workers[i], &cases, &next_idx, &failed }) catch null;
    }
    workers[0].run(&cases, &next_idx, &failed);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    var leaked = false;
    var first_err: ?anyerror = null;
    for (workers[0..n_workers]) |*w| {
        if (w.dbg.deinit() == .leak) leaked = true;
        if (first_err == null) first_err = w.err;
    }
    if (first_err) |err| return err;
    if (leaked) return error.MemoryLeak;
}

test "a sweep runs the same histories and finds the same violation on one thread as on many" {
    const histories = [_]struct { opts: Options, stride: u64 }{
        .{ .opts = .{ .seed = 2 }, .stride = 41 },
        .{ .opts = .{ .seed = 2, .history = &ports_scenario }, .stride = 11 },
    };
    for (histories) |h| {
        var alone: Stats = .{};
        try expectNone(try sweepWith(testing.allocator, h.opts, h.stride, 1, &alone));
        for ([_]usize{ 2, 5, workers_max }) |workers| {
            var many: Stats = .{};
            try expectNone(try sweepWith(testing.allocator, h.opts, h.stride, workers, &many));
            try testing.expectEqualDeep(alone, many);
        }
    }
    for ([_]Planted{ .record_damaged, .descriptor_leaked, .parent_rewritten }) |planted| {
        const opts: Options = .{ .seed = 2, .planted = planted };
        var stats: Stats = .{};
        const alone = (try sweepWith(testing.allocator, opts, 41, 1, &stats)) orelse return error.TestUnexpectedResult;
        for (0..3) |_| {
            const many = (try sweepWith(testing.allocator, opts, 41, workers_max, &stats)) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(alone.property, many.property);
            try testing.expectEqual(alone.step, many.step);
            try testing.expectEqualStrings(alone.text(), many.text());
        }
    }
}

test "sweep preserves World.rng across snapshots on probabilistic histories" {
    const rng_history = [_]Action{
        .register,
        .{ .call = script.setupMain },
        .{ .drive = .{ .fail_percent = 25, .answer_percent = 80 } },
        .{ .call = script.startMain },
        .{ .drive = .{ .fail_percent = 25, .answer_percent = 80 } },
        .{ .call = script.addFirst },
        .held_request,
        .held_request,
        .{ .drive = .{} },
    };
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 7, .history = &rng_history }, 3, &stats));
    try testing.expectEqual(stats.runs, stats.faults_struck);
}

test "ScopeCheckCache keys on head_segment and bypasses cache while a fault is armed" {
    const scope_cache = try ScopeCheckCache.create(testing.allocator);
    defer scope_cache.destroy(testing.allocator);

    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1, .scope_cache = scope_cache });
    defer w.deinit();
    w.watch();

    for ([_]Action{ .register, .{ .call = script.setupMain }, .{ .drive = .{} }, .source_line }) |a| try w.run(a);
    try expectNone(w.violation);
    const p = w.proc.?;

    // Populate verify cache for engine scope, then perturb `head_segment` without changing disk:
    // verifyRecord must miss the cache and catch the mismatch.
    w.verifyRecord(p);
    try expectNone(w.violation);
    const orig_seg = p.recording.engine_scope.head_segment;
    p.recording.engine_scope.head_segment = orig_seg + 1;
    w.verifyRecord(p);
    p.recording.engine_scope.head_segment = orig_seg;
    try testing.expect(w.violation != null);
    try testing.expectEqual(Property.record_verifies, w.violation.?.property);
    w.violation = null;

    // Populate ScopeCheckCache analysis for main, then arm a fault: getAnalysis must bypass cache.
    const main_id = computerNamed(p.state(), "main").?;
    {
        var lc: World.ScopeLinesCache = .init(testing.allocator);
        defer lc.deinit();
        try testing.expect(lc.getAnalysis(&w, p.state().history, @backingInt(main_id)) != null);
    }
    {
        machine.fault = .{ .at = machine.calls + 1000, .effect = .fail };
        defer machine.fault = null;
        var lc: World.ScopeLinesCache = .init(testing.allocator);
        defer lc.deinit();
        try testing.expect(lc.getAnalysis(&w, p.state().history, @backingInt(main_id)) == null);
    }
}
