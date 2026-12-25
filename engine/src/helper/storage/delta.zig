//! The delta store: copy-before-write checkpoints of `disk.raw` on libkrun's write hook
//! (`checkpoint-per-system-v2`, the trial `RavineCheckpoints`).
//!
//! A checkpoint's moment swaps the open delta between two hook calls. After it, the first change
//! to each block copies the bytes the block held at the moment into the open delta, data then
//! index entry. Copies gather in a batch of at most `batch_max` blocks, so that a write of up to
//! 4 MiB is copied in one; the guest's write waits until one `F_FULLFSYNC` of the delta's data and
//! one of its index put the batch on the drive (`HFenceAny`).
//! A write to a block whose copy is in the batch and not yet flushed waits for that batch too
//! (`BatchWait`), and so does a write the moment found in flight, whose old bytes the moment
//! copies into the new delta. A checkpoint counts as taken only once an `F_FULLFSYNC` of `disk.raw`
//! follows its moment (`HFlush`).
//!
//! A write that waits for a flush anyway takes along, in the same batch, blocks the guest is likely to
//! write next: as many after it as were copied right before it, but for data copied ahead that it has
//! not written (`copyAhead`). Small writes one after another then wait for a flush once for each
//! doubling of their run, up to a full batch, not once each. A block not copied holds its bytes of the
//! moment, so a copy made early is the copy its first change would make.
//!
//! A copy or a flush that fails fails the writes of its batch, marks none of its blocks copied
//! and pauses the computer: no checkpoint changes (`HNoSpaceAny`). A write-zeroes or a discard
//! copies its blocks as a write does (`DiscardSafe`).
//!
//! The store keeps every request in flight in a fixed table: libkrun gives one write in flight
//! per disk, and the trial checks two.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const crc = @import("crc.zig");
const thin = @import("thin.zig");
const Unflushed = @import("unflushed.zig").Unflushed;

const StorageIo = io_mod.StorageIo;
const Handle = io_mod.Handle;
const block_size = index.block_size;

/// Faults planted on purpose, each of which `storage-sim` must catch.
pub const Planted = struct {
    /// The batch's copies are never flushed before its writes are let through.
    no_fence: bool = false,
    /// A write to a block copied but not yet flushed goes through without waiting.
    no_batch_wait: bool = false,
    /// A fork is recorded made without its login scrub.
    no_scrub: bool = false,
    /// The fork's scrub runs before the deltas are laid over its clone.
    scrub_before_apply: bool = false,
    /// The fork's scrub goes over a database as over any other file.
    database_as_bytes: bool = false,
    /// The fork's scrub leaves the checksums of a database's log as they were.
    log_not_sealed: bool = false,
    /// A fork of a fork starts from a parent not recorded made.
    grandchild_from_unmade: bool = false,
    /// The index's CRCs are not checked: zeros read as block 0.
    skip_crc: bool = false,
};

/// The most blocks one batch copies before its flush. The flushes are most of what a copy costs,
/// and a change waits for the copies of all its blocks in any case: a change of up to 4 MiB is
/// copied in one batch, and a wider one takes a batch for each 4 MiB.
pub const batch_max = 1024;
/// The most blocks read and written at once while a batch is copied.
const run_max = 16;
/// Blocks are copied ahead only while the volume has this much room left: they never take the last of
/// what a change's own copies, or the disk, need.
pub const ahead_free_min = 1 << 30;
/// The most requests in flight at once.
pub const inflight_max = 8;
/// The space a delta sets aside for its copies when it is made.
pub const reserve_blocks = 256;
/// The most moments waiting for the flush of `disk.raw` that takes them.
pub const moments_max = 16;

pub const Error = chain_mod.ChainError || error{
    /// A moment no newer than one the store already made: never made again.
    Stale,
    /// The computer is paused after a copy or a flush failed.
    Paused,
    /// A write landed before its copies were on the drive.
    NotReleased,
    UnknownRequest,
    TooManyInFlight,
    /// A change past the end of the disk, or of no length.
    OutOfRange,
    /// The computer runs: a restore or a fork's source needs it stopped.
    Running,
    /// A flush of `disk.raw` failed: the drive may never hold what reads see, so no moment is
    /// made until the helper starts again on what the drive holds.
    DiskUnsure,
};

/// What the engine's catalog says that the store's start needs.
pub const Known = struct {
    /// The checkpoints taken and not dropped.
    kept: []const u64 = &.{},
    /// The forks recorded made.
    forks_made: []const u64 = &.{},

    pub fn keeps(self: Known, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.kept, id) != null;
    }
};

pub const Kind = enum { write, write_zeroes, discard };
pub const State = enum { waiting, released, failed };

const Req = struct {
    id: u64,
    kind: Kind,
    offset: u64,
    len: u64,
    first: u64,
    last: u64,
    /// The batch whose flush lets it through; 0 for none.
    needs: u64,
    state: State,
};

const Open = struct {
    id: u64,
    data: Handle,
    idx: Handle,
    data_off: u64,
    idx_off: u64,
    copied: std.DynamicBitSetUnmanaged,
    /// Blocks copied into the batch, not yet flushed (`0..batch_blocks`).
    unflushed_blocks: [batch_max]u64 = @splat(0),
    batch_blocks: u32 = 0,
    /// Where the batch's data and entries begin: a batch that fails is written over by the
    /// next, so failures never grow the delta.
    batch_data_off: u64 = 0,
    batch_idx_off: u64 = 0,
    /// Past the last byte an entry was written at. Past `idx_off`, entries of a batch that failed
    /// may be left up to here (`eraseFailed`).
    idx_end: u64 = 0,
    /// Every block copied ahead that the guest has not written since (both data and zero blocks),
    /// and how many.
    ahead: std.DynamicBitSetUnmanaged,
    ahead_entries: u64 = 0,
    /// The subset of `ahead` that stored nonzero data in `data`, and how many.
    ahead_data: std.DynamicBitSetUnmanaged,
    ahead_blocks: u64 = 0,
    /// Blocks copied for guest `.write` requests in this run (including speculative blocks later
    /// written by `.write`): `written_entries` counts all blocks and `written_blocks` counts nonzero
    /// data blocks. They bound what is copied ahead to at most 1:1 for both index entries and data.
    written_entries: u64 = 0,
    written_blocks: u64 = 0,
    /// Credits added to `written_entries` / `written_blocks` by `.write` requests in the current
    /// unflushed batch, undone if the batch fails (discards and write-zeroes never credit them).
    batch_written_entries: u64 = 0,
    batch_written_blocks: u64 = 0,

    /// The guest wrote block `b`, which may have been copied ahead.
    fn wrote(self: *Open, b: u64) void {
        const i: usize = @intCast(b);
        if (!self.ahead.isSet(i)) return;
        const unflushed = self.isUnflushed(b);
        self.ahead.unset(i);
        self.ahead_entries -= 1;
        self.written_entries += 1;
        if (unflushed) self.batch_written_entries += 1;
        if (self.ahead_data.isSet(i)) {
            self.ahead_data.unset(i);
            self.ahead_blocks -= 1;
            self.written_blocks += 1;
            if (unflushed) self.batch_written_blocks += 1;
        }
    }

    pub fn isUnflushed(self: *const Open, b: u64) bool {
        return std.mem.indexOfScalar(u64, self.unflushed_blocks[0..self.batch_blocks], b) != null;
    }
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    s: StorageIo,
    planted: Planted,
    disk: Handle,
    disk_blocks: u64,
    /// Whether no guest runs while the store is open (`initStopped`): no change may be submitted to it,
    /// for the open delta's `copied` is not known.
    stopped: bool = false,
    open: ?Open = null,
    /// The batch copies go into now, and the last one flushed.
    batch: u64 = 1,
    flushed: u64 = 0,
    /// The most blocks this store's batches hold: `batch_max`, or fewer in a test that fills them.
    batch_cap: u32 = batch_max,
    reqs: [inflight_max]?Req = @splat(null),
    /// Moments made and not yet taken, oldest first.
    moments: [moments_max]u64 = undefined,
    moment_count: usize = 0,
    taken: [moments_max]u64 = undefined,
    /// The newest id of a delta or a base: a moment must be newer.
    newest: u64 = 0,
    paused: bool = false,
    disk_unsure: bool = false,
    /// What a flush failed to put on the drive, noted for the next start.
    unflushed: Unflushed,
    /// The merges whose flush has not succeeded in this run (`thin.zig`), one per checkpoint
    /// being dropped: a drop of another never clears a failed one's.
    unsynced: [chain_mod.deltas_max]u64 = undefined,
    unsynced_count: usize = 0,
    /// The deltas made, laid over and removed since the store opened: what a crash test reads.
    copies: u64 = 0,

    /// Opens the store of the folder after a start or a crash: removes data with no index and an
    /// index with no data; writes again what a flush before this start failed to put on the drive
    /// (`unflushed.zig`); flushes every delta and the disk before the guest starts (`HRestart`);
    /// folds every delta of a moment the engine does not keep into the older delta of its segment
    /// and removes it; and reopens the newest delta of the last segment as the open one, its
    /// copies read back from the entries that read whole. A restore's marker and a fork's
    /// leftovers are settled first by `storage.startup`.
    ///
    /// A delta the engine does not keep is a moment never taken, or a checkpoint being dropped.
    /// Its copies are what the older checkpoints read on through it, so they go to the older
    /// delta, as a drop merges; the moment can then be made again, and no delta of it is left to
    /// fill the chain. A kept checkpoint's delta stays, empty or not: a drop of the next one merges
    /// into it.
    pub fn init(gpa: std.mem.Allocator, s: StorageIo, planted: Planted, known: Known) Error!Store {
        return openFolder(gpa, s, planted, known, false);
    }

    /// `init` for a checkpoint, a restore or a fork of a stopped computer. Only a change of a guest's
    /// asks which blocks the open delta holds, and none comes: its copies, which can be gigabytes, are
    /// not read back.
    pub fn initStopped(gpa: std.mem.Allocator, s: StorageIo, planted: Planted, known: Known) Error!Store {
        return openFolder(gpa, s, planted, known, true);
    }

    fn openFolder(gpa: std.mem.Allocator, s: StorageIo, planted: Planted, known: Known, stopped: bool) Error!Store {
        const disk = try s.open(chain_mod.disk_name);
        errdefer s.close(disk);
        const disk_len = try s.size(disk);
        if (disk_len % block_size != 0 or disk_len == 0) return error.Damaged;
        const disk_blocks = disk_len / block_size;
        if (disk_blocks > chain_mod.disk_blocks_max) return error.Damaged;
        var store: Store = .{
            .gpa = gpa,
            .s = s,
            .planted = planted,
            .disk = disk,
            .disk_blocks = disk_blocks,
            .stopped = stopped,
            .unflushed = try .open(gpa, s, disk_blocks),
        };
        errdefer store.unflushed.deinit(gpa, s);
        try store.removeOrphanData();
        var chain = try chain_mod.Chain.load(s);
        if (store.unflushed.any()) try store.unflushed.writeAgain(s, disk, &chain);
        var removed = false;
        for (chain.deltaIds()) |id| {
            var nb: [io_mod.name_max]u8 = undefined;
            // An index whose data the drive never named belongs to a moment whose folder flush
            // never finished: no copy of it let a write through.
            const data = s.open(chain_mod.data_name(&nb, id)) catch |err| switch (err) {
                error.NotFound => {
                    try s.unlink(chain_mod.idx_name(&nb, id));
                    removed = true;
                    continue;
                },
                error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
            };
            defer s.close(data);
            const idx = try s.open(chain_mod.idx_name(&nb, id));
            defer s.close(idx);
            try store.flushDelta(id, data);
            try store.flushDelta(id, idx);
        }
        // What a helper that died had not flushed of the disk is on the drive before the guest runs.
        s.fullsync(disk) catch |err| {
            store.unflushed.diskFailed(s, true);
            return err;
        };
        try store.unflushed.clear(s);
        // Every delta of a moment the engine does not keep goes, newest first, its copies folded
        // into the older delta of its segment for the checkpoints that read on through it.
        chain = try chain_mod.Chain.load(s);
        var i = chain.delta_count;
        while (i > 0) {
            i -= 1;
            const id = chain.deltas[i];
            if (known.keeps(id)) continue;
            try thin.fold(&store, &chain, id);
            removed = true;
        }
        if (removed) try s.syncDir();
        chain = try chain_mod.Chain.load(s);
        const nd = chain.newestDelta() orelse 0;
        const nbase = chain.newestBase() orelse 0;
        store.newest = @max(nd, nbase);
        if (chain.newestDelta()) |id| {
            if (chain.newestBase() == null or id > nbase) try store.reopen(id);
        }
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.closeOpen();
        self.unflushed.deinit(self.gpa, self.s);
        self.s.close(self.disk);
    }

    /// Flushes a file of checkpoint `id`. A flush that fails is noted for the next start.
    pub fn flushDelta(self: *Store, id: u64, file: Handle) io_mod.Error!void {
        self.s.fullsync(file) catch |err| {
            self.unflushed.deltaFailed(self.s, id);
            return err;
        };
    }

    fn removeOrphanData(self: *Store) Error!void {
        var names: io_mod.Names = .{};
        try self.s.list(&names);
        var removed = false;
        for (names.slice()) |*n| {
            const id = chain_mod.idOf(n.slice(), "ckpt-", ".data") orelse continue;
            var nb: [io_mod.name_max]u8 = undefined;
            if (try self.s.exists(chain_mod.idx_name(&nb, id))) continue;
            try self.s.unlink(n.slice());
            removed = true;
        }
        if (removed) try self.s.syncDir();
    }

    fn reopen(self: *Store, id: u64) Error!void {
        var nb: [io_mod.name_max]u8 = undefined;
        const data = try self.s.open(chain_mod.data_name(&nb, id));
        errdefer self.s.close(data);
        const idx = try self.s.open(chain_mod.idx_name(&nb, id));
        errdefer self.s.close(idx);
        var copied = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer copied.deinit(self.gpa);
        if (!self.stopped) _ = try chain_mod.applyOne(self.s, idx, data, self.disk_blocks, &copied, .none, self.planted.skip_crc, null);
        const data_len = try self.s.size(data);
        const idx_len = try self.s.size(idx);
        if (self.stopped and idx_len / index.entry_size > self.disk_blocks * chain_mod.entries_per_block_max + 64) return error.Damaged;
        var ahead = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer ahead.deinit(self.gpa);
        const ahead_data = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        self.open = .{
            .id = id,
            .data = data,
            .idx = idx,
            .data_off = std.mem.alignForward(u64, data_len, block_size),
            .idx_off = std.mem.alignForward(u64, idx_len, index.entry_size),
            .copied = copied,
            .ahead = ahead,
            .ahead_data = ahead_data,
        };
        if (self.open) |*o| {
            o.batch_data_off = o.data_off;
            o.batch_idx_off = o.idx_off;
        }
    }

    pub fn hasUnsynced(self: *const Store, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.unsynced[0..self.unsynced_count], id) != null;
    }

    /// Notes that the merge of checkpoint `id` has appended and not yet flushed.
    pub fn addUnsynced(self: *Store, id: u64) Error!void {
        if (self.hasUnsynced(id)) return;
        if (self.unsynced_count == self.unsynced.len) return error.TooMany;
        self.unsynced[self.unsynced_count] = id;
        self.unsynced_count += 1;
    }

    /// The merge of checkpoint `id`, and only it, has flushed.
    pub fn removeUnsynced(self: *Store, id: u64) void {
        const i = std.mem.indexOfScalar(u64, self.unsynced[0..self.unsynced_count], id) orelse return;
        self.unsynced[i] = self.unsynced[self.unsynced_count - 1];
        self.unsynced_count -= 1;
    }

    pub fn closeOpen(self: *Store) void {
        if (self.open) |*o| {
            self.s.close(o.data);
            self.s.close(o.idx);
            o.copied.deinit(self.gpa);
            o.ahead.deinit(self.gpa);
            o.ahead_data.deinit(self.gpa);
        }
        self.open = null;
    }

    pub fn openId(self: *const Store) ?u64 {
        const o = self.open orelse return null;
        return o.id;
    }

    // --- The hook.

    fn slotOf(self: *Store, id: u64) Error!*Req {
        for (&self.reqs) |*r| {
            if (r.*) |*req| {
                if (req.id == id) return req;
            }
        }
        return error.UnknownRequest;
    }

    /// The blocks a change of `len` bytes at `offset` touches. One past the end of the disk, or
    /// of no length, is refused.
    pub fn blocksOf(self: *const Store, offset: u64, len: u64) Error!struct { first: u64, last: u64 } {
        if (len == 0) return error.OutOfRange;
        const end = std.math.add(u64, offset, len) catch return error.OutOfRange;
        if (end > self.disk_blocks * block_size) return error.OutOfRange;
        return .{ .first = offset / block_size, .last = (end - 1) / block_size };
    }

    /// Copies one batch at most of what the open delta has not of blocks `first..=last`, and puts
    /// it on the drive. Returns the first block past those it copied or found copied. A long change
    /// goes through these before its `submit`, which then has nothing left to copy.
    pub fn copyStep(self: *Store, kind: Kind, first: u64, last: u64) Error!u64 {
        if (self.paused) return error.Paused;
        const is_write = switch (kind) {
            .write => true,
            .write_zeroes, .discard => false,
        };
        const got = try self.copyUntilFull(first, last, is_write);
        try self.flushBatch();
        return got.next;
    }

    /// The hook, before a change of the guest's: copies the blocks the open delta has not, into
    /// the batch. The change may land when it is `released`; when `waiting`, after the batch's
    /// flush (`flushBatch`).
    pub fn submit(self: *Store, id: u64, kind: Kind, offset: u64, len: u64) Error!State {
        const blocks = try self.blocksOf(offset, len);
        if (self.paused) return error.Paused;
        for (self.reqs) |r| {
            if (r) |req| {
                if (req.id == id) return error.UnknownRequest;
            }
        }
        const slot = for (&self.reqs) |*r| {
            if (r.* == null) break r;
        } else return error.TooManyInFlight;
        var req: Req = .{
            .id = id,
            .kind = kind,
            .offset = offset,
            .len = len,
            .first = blocks.first,
            .last = blocks.last,
            .needs = 0,
            .state = .released,
        };
        if (self.open) |*o| {
            const copies = self.copies;
            const is_write = switch (kind) {
                .write => true,
                .write_zeroes, .discard => false,
            };
            req.needs = try self.copyRange(req.first, req.last, is_write);
            req.state = if (req.needs > self.flushed) .waiting else .released;
            switch (kind) {
                .write => {
                    for (req.first..req.last + 1) |b| o.wrote(b);
                    if (self.copies != copies) try self.copyAhead(req.first, req.last);
                },
                .write_zeroes, .discard => {},
            }
        }
        slot.* = req;
        self.unflushed.changes(req.first, req.last);
        return req.state;
    }

    /// Copies blocks `first..=last` not yet in the open delta; returns the batch that must be
    /// flushed before a change to them lands, or 0.
    fn copyRange(self: *Store, first: u64, last: u64, is_write: bool) Error!u64 {
        var needs: u64 = 0;
        var b = first;
        while (true) {
            const got = try self.copyUntilFull(b, last, is_write);
            needs = @max(needs, got.needs);
            if (got.next > last) return needs;
            try self.flushBatch();
            b = got.next;
        }
    }

    /// Copies blocks `first..=last` not yet in the open delta until the batch is full. Returns the
    /// first block not looked at, and the batch that must be flushed before a change to those
    /// before it lands, or 0.
    fn copyUntilFull(self: *Store, first: u64, last: u64, is_write: bool) Error!struct { next: u64, needs: u64 } {
        std.debug.assert(!self.stopped);
        var needs: u64 = 0;
        var b = first;
        // Each step copies a run of up to `run_max` blocks, or skips a block already copied.
        while (b <= last) {
            const o = if (self.open) |*open| open else return .{ .next = last + 1, .needs = 0 };
            if (o.copied.isSet(@intCast(b))) {
                if (o.isUnflushed(b) and !self.planted.no_batch_wait) needs = self.batch;
                b += 1;
                continue;
            }
            if (o.batch_blocks >= self.batch_cap) break;
            const room = @min(run_max, self.batch_cap - o.batch_blocks);
            var e = b;
            while (e < last and e + 1 - b < room and !o.copied.isSet(@intCast(e + 1))) e += 1;
            const got = self.copyRun(b, e, run_max) catch |err| {
                self.failBatch();
                return err;
            };
            if (is_write) {
                const stored = got.data.count();
                o.written_entries += got.blocks;
                o.written_blocks += stored;
                o.batch_written_entries += got.blocks;
                o.batch_written_blocks += stored;
            }
            needs = self.batch;
            b = e + 1;
        }
        return .{ .next = b, .needs = needs };
    }

    /// After a write of blocks `first..=last` that waits for the batch, copies ahead into the same batch
    /// (see the top of this file). A lone write is flushed no more than it would be: when its own copies
    /// stored no data, only blocks of zeros are taken along. A copy ahead that fails is left out, its
    /// entries erased before the next copy or moment as those of a batch that failed.
    fn copyAhead(self: *Store, first: u64, last: u64) error{Crashed}!void {
        const o = if (self.open) |*open| open else return;
        const room = self.batch_cap - o.batch_blocks;
        const entries_left = o.written_entries -| o.ahead_entries;
        var run: u64 = 0;
        while (run < @min(room, @min(first, entries_left))) : (run += 1) {
            const before: usize = @intCast(first - run - 1);
            if (!o.copied.isSet(before) or o.ahead.isSet(before)) break;
        }
        if (run == 0) return;
        const free = self.s.free() orelse return;
        if (free < ahead_free_min) return;
        var data_left = if (o.data_off > o.batch_data_off) o.written_blocks -| o.ahead_blocks else 0;
        const end = @min(last + 1 + run, self.disk_blocks);
        var b = last + 1;
        while (b < end and !o.copied.isSet(@intCast(b))) {
            var e = b;
            while (e + 1 < end and e + 1 - b < run_max and !o.copied.isSet(@intCast(e + 1))) e += 1;
            const got = self.copyRun(b, e, data_left) catch |err| switch (err) {
                error.Crashed => return error.Crashed,
                else => return,
            };
            o.ahead.setRangeValue(.{ .start = @intCast(b), .end = @intCast(b + got.blocks) }, true);
            o.ahead_entries += got.blocks;
            var it = got.data.iterator(.{});
            while (it.next()) |i| o.ahead_data.set(@intCast(b + i));
            const stored = got.data.count();
            o.ahead_blocks += stored;
            data_left -= stored;
            if (got.blocks < e + 1 - b) return;
            b = e + 1;
        }
    }

    const Copied = struct { blocks: usize, data: std.StaticBitSet(run_max) };

    /// Copies blocks `first..=last`, none yet copied, into the batch: data, then entries, then
    /// marks. Coalesces contiguous disk reads and non-zero data writes into single calls. Stops before
    /// the block that would store data for more than `data_max` blocks. Returns how many it copied, and
    /// which of them stored data.
    fn copyRun(self: *Store, first: u64, last: u64, data_max: u64) Error!Copied {
        var done: Copied = .{ .blocks = 0, .data = .empty };
        const o = if (self.open) |*open| open else return done;
        var n: usize = @intCast(last - first + 1);
        if (n > run_max or n > batch_max - o.batch_blocks) return error.OutOfRange;
        try self.eraseFailed();
        var raw: [run_max * block_size]u8 = undefined;
        var entries: [run_max * index.entry_size]u8 = undefined;
        const total_bytes = n * block_size;
        const got = try self.s.pread(self.disk, raw[0..total_bytes], first * block_size);
        @memset(raw[got..total_bytes], 0);
        var write_blocks: usize = 0;
        for (0..n) |i| {
            const blk = raw[i * block_size ..][0..block_size];
            var off: u64 = index.zero;
            var dcrc: u32 = index.zero_crc;
            if (!index.isZero(blk)) {
                if (write_blocks == data_max) {
                    n = i;
                    break;
                }
                done.data.set(i);
                off = o.data_off + write_blocks * block_size;
                dcrc = crc.of(blk);
                if (write_blocks != i) {
                    @memcpy(raw[write_blocks * block_size ..][0..block_size], blk);
                }
                write_blocks += 1;
            }
            const e: index.Entry = .{ .batch = @truncate(self.batch), .block = first + i, .off = off, .data_crc = dcrc };
            entries[i * index.entry_size ..][0..index.entry_size].* = e.encode();
        }
        if (n == 0) return done;
        if (write_blocks > 0) try self.s.pwrite(o.data, raw[0 .. write_blocks * block_size], o.data_off);
        o.idx_end = @max(o.idx_end, o.idx_off + n * index.entry_size);
        try self.s.pwrite(o.idx, entries[0 .. n * index.entry_size], o.idx_off);
        o.data_off += write_blocks * block_size;
        o.idx_off += n * index.entry_size;
        o.copied.setRangeValue(.{ .start = @intCast(first), .end = @intCast(first + n) }, true);
        for (0..n) |i| o.unflushed_blocks[o.batch_blocks + i] = first + i;
        o.batch_blocks += @intCast(n);
        self.copies += n;
        done.blocks = n;
        return done;
    }

    /// One `F_FULLFSYNC` of the open delta's data, when the batch stored some, and one of its
    /// index, then every write waiting on the batch goes through.
    pub fn flushBatch(self: *Store) Error!void {
        const o = if (self.open) |*open| open else return;
        if (o.batch_blocks == 0 and !self.anyWaiting()) return;
        if (!self.planted.no_fence) {
            // Blocks of zeros store no data: a batch of them alone has only its entries to flush.
            if (o.data_off > o.batch_data_off) self.s.fullsync(o.data) catch |err| {
                self.failBatch();
                return err;
            };
            self.s.fullsync(o.idx) catch |err| {
                self.failBatch();
                return err;
            };
        }
        o.batch_blocks = 0;
        o.batch_data_off = o.data_off;
        o.batch_idx_off = o.idx_off;
        o.batch_written_entries = 0;
        o.batch_written_blocks = 0;
        self.flushed = self.batch;
        self.batch += 1;
        for (&self.reqs) |*r| {
            if (r.*) |*req| switch (req.state) {
                .waiting => if (req.needs <= self.flushed) {
                    req.state = .released;
                },
                .released, .failed => {},
            };
        }
    }

    fn anyWaiting(self: *const Store) bool {
        for (self.reqs) |r| {
            if (r) |req| switch (req.state) {
                .waiting => return true,
                .released, .failed => {},
            };
        }
        return false;
    }

    /// The batch could not be kept: its writes fail, none of its blocks counts as copied, and
    /// the computer pauses.
    fn failBatch(self: *Store) void {
        if (self.open) |*o| {
            for (o.unflushed_blocks[0..o.batch_blocks]) |b| {
                const i: usize = @intCast(b);
                o.copied.unset(i);
                if (!o.ahead.isSet(i)) continue;
                o.ahead.unset(i);
                o.ahead_entries -= 1;
                if (o.ahead_data.isSet(i)) {
                    o.ahead_data.unset(i);
                    o.ahead_blocks -= 1;
                }
            }
            o.written_entries -= o.batch_written_entries;
            o.written_blocks -= o.batch_written_blocks;
            o.batch_written_entries = 0;
            o.batch_written_blocks = 0;
            o.batch_blocks = 0;
            // An entry of the failed batch that reaches the drive later names data the next
            // batch writes over: its CRC no longer matches, and a read skips it.
            o.data_off = o.batch_data_off;
            o.idx_off = o.batch_idx_off;
        }
        for (&self.reqs) |*r| {
            if (r.*) |*req| switch (req.state) {
                .waiting => req.state = .failed,
                .released, .failed => {},
            };
        }
        self.batch += 1;
        self.paused = true;
        // What cannot be erased now is erased before the next batch or moment, or by the next start
        // written again, for that one counts on what it finds.
        self.eraseFailed() catch {
            if (self.open) |*o| self.unflushed.deltaFailed(self.s, o.id);
        };
    }

    /// Writes zeros, which never read as an entry, over the entries of a batch that failed. A flush
    /// that failed may have dropped their pages: reads would find them, no later flush would put
    /// them on the drive, and their blocks would count as copied to a drop, or to a helper that
    /// starts again.
    ///
    /// Goes up from the first, past a page that cannot be written, and stops at the end of the
    /// file, where a page would need new space. While any may be left it fails, and no batch is
    /// begun and no moment made.
    fn eraseFailed(self: *Store) Error!void {
        const o = if (self.open) |*open| open else return;
        if (o.idx_end <= o.idx_off) return;
        const end = @min(o.idx_end, try self.s.size(o.idx));
        var failed: ?Error = null;
        var at = o.idx_off;
        while (at < end) {
            const n: usize = @intCast(@min(block_size - at % block_size, end - at));
            self.s.pwrite(o.idx, index.zero_block[0..n], at) catch |err| {
                failed = err;
            };
            at += n;
        }
        if (failed) |err| return err;
        o.idx_end = o.idx_off;
    }

    pub fn state(self: *Store, id: u64) Error!State {
        return (try self.slotOf(id)).state;
    }

    /// The guest's change lands on `disk.raw`: `bytes` for a write, zeros for the others. Only a
    /// released change lands.
    pub fn land(self: *Store, id: u64, bytes: []const u8) Error!void {
        const req = try self.slotOf(id);
        switch (req.state) {
            .released => {},
            .waiting, .failed => return error.NotReleased,
        }
        if (bytes.len != req.len) return error.OutOfRange;
        try self.s.pwrite(self.disk, bytes, req.offset);
        self.forget(id);
    }

    /// Forgets a change that failed or that the guest dropped.
    pub fn forget(self: *Store, id: u64) void {
        for (&self.reqs) |*r| {
            if (r.*) |req| {
                if (req.id == id) r.* = null;
            }
        }
    }

    pub fn inFlight(self: *const Store) usize {
        var n: usize = 0;
        for (self.reqs) |r| n += @intFromBool(r != null);
        return n;
    }

    pub fn unpause(self: *Store) void {
        self.paused = false;
    }

    // --- Moments.

    /// A checkpoint's moment: a new delta, made with `O_EXCL` and named durably, becomes the open
    /// one; the old bytes of every change in flight are copied into it and the change waits for
    /// its batch. The checkpoint is taken at the next `flushDisk`.
    pub fn moment(self: *Store, id: u64) Error!void {
        if (self.disk_unsure) return error.DiskUnsure;
        if (id <= self.newest) return error.Stale;
        if (self.moment_count == moments_max) return error.TooMany;
        // A chain reads at most `deltas_max` deltas: one more would keep the store from opening.
        const chain = try chain_mod.Chain.load(self.s);
        if (chain.delta_count >= chain_mod.deltas_max) return error.TooMany;
        try self.flushBatch();
        try self.eraseFailed();
        var nb: [io_mod.name_max]u8 = undefined;
        var nb2: [io_mod.name_max]u8 = undefined;
        const data_name = chain_mod.data_name(&nb, id);
        const idx_name = chain_mod.idx_name(&nb2, id);
        // A delta of a newer id that is not the open one belongs to a moment that failed.
        const left = (try self.s.exists(data_name)) or (try self.s.exists(idx_name));
        if (left) {
            try self.s.unlinkIfThere(idx_name);
            try self.s.unlinkIfThere(data_name);
            try self.s.syncDir();
        }
        const data = try self.s.create(data_name, true);
        var made_idx = false;
        errdefer {
            self.s.close(data);
            self.dropFailed(data_name, idx_name, made_idx);
        }
        const idx = try self.s.create(idx_name, true);
        made_idx = true;
        errdefer self.s.close(idx);
        try self.s.reserve(data, reserve_blocks * block_size);
        try self.s.syncDir();
        var copied = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer copied.deinit(self.gpa);
        var ahead = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer ahead.deinit(self.gpa);
        const ahead_data = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        self.closeOpen();
        self.open = .{ .id = id, .data = data, .idx = idx, .data_off = 0, .idx_off = 0, .copied = copied, .ahead = ahead, .ahead_data = ahead_data };
        self.newest = id;
        self.moments[self.moment_count] = id;
        self.moment_count += 1;
        // The changes in flight land after the moment: their blocks' bytes at the moment go
        // into the new delta, and each waits for the batch that copies them. Every one waits
        // before any copy, so a copy that fails fails them all through `failBatch`: the
        // checkpoint still holds the disk at its moment, since none of them lands.
        for (&self.reqs) |*r| {
            const req = if (r.*) |*q| q else continue;
            switch (req.state) {
                .failed => continue,
                .waiting, .released => {
                    req.state = .waiting;
                    // No flush lets it through before its own blocks are copied: one made while
                    // another change's blocks fill a batch says nothing of them.
                    req.needs = std.math.maxInt(u64);
                },
            }
        }
        for (&self.reqs) |*r| {
            const req = if (r.*) |*q| q else continue;
            switch (req.state) {
                .failed, .released => continue,
                .waiting => {},
            }
            const is_write = switch (req.kind) {
                .write => true,
                .write_zeroes, .discard => false,
            };
            req.needs = self.copyRange(req.first, req.last, is_write) catch |err| switch (err) {
                error.Crashed => return err,
                else => continue,
            };
            if (req.needs <= self.flushed) req.state = .released;
        }
    }

    fn dropFailed(self: *Store, data_name: []const u8, idx_name: []const u8, made_idx: bool) void {
        if (made_idx) self.s.unlinkIfThere(idx_name) catch return;
        self.s.unlinkIfThere(data_name) catch return;
        self.s.syncDir() catch return;
    }

    /// `F_FULLFSYNC` of `disk.raw`, as the moments need and as a guest's flush asks
    /// (`sync = full`). Returns the moments it takes. A flush that fails pauses the computer.
    pub fn flushDisk(self: *Store) Error![]const u64 {
        self.s.fullsync(self.disk) catch |err| {
            // A failed flush may drop the pages it was to write, and no later flush writes
            // them: a moment waiting on it is never taken.
            self.paused = true;
            self.disk_unsure = true;
            self.moment_count = 0;
            self.unflushed.diskFailed(self.s, false);
            return err;
        };
        self.unflushed.diskFlushed();
        for (self.reqs) |r| {
            if (r) |req| self.unflushed.mark(req.first, req.last);
        }
        const n = self.moment_count;
        @memcpy(self.taken[0..n], self.moments[0..n]);
        self.moment_count = 0;
        return self.taken[0..n];
    }
};

const testing = std.testing;

/// A folder with a disk of `blocks` blocks, each filled with its number from 1 to 255, on the drive.
pub fn testDisk(sim: *io_mod.SimStorageIo, blocks: u64) !void {
    const s = sim.storage();
    const h = try s.create(chain_mod.disk_name, true);
    defer s.close(h);
    var block: [block_size]u8 = undefined;
    for (0..blocks) |b| {
        @memset(&block, @intCast(b % 255 + 1));
        try s.pwrite(h, &block, b * block_size);
    }
    try s.fullsync(h);
    try s.syncDir();
}

test "a checkpoint holds the disk at its moment, through a batch and its flush" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 8);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try store.moment(1);
    try testing.expectEqualSlices(u64, &.{1}, try store.flushDisk());
    const new: [2 * block_size]u8 = @splat(0xEE);
    try testing.expectEqual(State.waiting, try store.submit(10, .write, block_size, 2 * block_size));
    try testing.expectError(error.NotReleased, store.land(10, &new));
    // A second change to a block copied in the batch waits for that batch.
    try testing.expectEqual(State.waiting, try store.submit(11, .discard, 2 * block_size, block_size));
    try store.flushBatch();
    try testing.expectEqual(State.released, try store.state(11));
    try store.land(10, &new);
    try store.land(11, &@as([block_size]u8, @splat(0)));
    // A block copied and flushed lets a change through at once.
    try testing.expectEqual(State.released, try store.submit(12, .write, block_size, block_size));
    store.forget(12);
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 8, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, before, image);
}

test "a full volume fails the change, marks nothing copied and pauses" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(State.waiting, try store.submit(1, .write, 0, block_size));
    try testing.expectError(error.NoSpace, store.flushBatch());
    try testing.expectEqual(State.failed, try store.state(1));
    try testing.expect(store.paused);
    try testing.expectError(error.Paused, store.submit(2, .write, 0, block_size));
    store.forget(1);
    store.unpause();
    try testing.expectEqual(State.waiting, try store.submit(2, .write, 0, block_size));
}

test "moments only move forward, and a moment copies the change in flight" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(2);
    try testing.expectError(error.Stale, store.moment(2));
    try testing.expectError(error.Stale, store.moment(1));
    try testing.expectEqual(State.waiting, try store.submit(5, .write, 0, block_size));
    try store.flushBatch();
    try testing.expectEqual(State.released, try store.state(5));
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try store.moment(3);
    try testing.expectEqual(State.waiting, try store.state(5));
    try store.flushBatch();
    try store.land(5, &@as([block_size]u8, @splat(0x55)));
    try testing.expectEqualSlices(u64, &.{ 2, 3 }, try store.flushDisk());
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 3, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, before, image);
}

test "a store reopened after a crash keeps its copies and removes the empty delta of a dropped checkpoint" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        try store.moment(2);
        _ = try store.submit(1, .write, 0, block_size);
        try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        _ = try store.flushDisk();
        sim.crashAs(.lose_all);
    }
    sim.restart();
    // Checkpoint 1 was dropped since: its empty delta goes.
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{2} });
    defer store.deinit();
    try testing.expectEqual(@as(?u64, 2), store.openId());
    var nb: [io_mod.name_max]u8 = undefined;
    try testing.expect(!try sim.storage().exists(chain_mod.idx_name(&nb, 1)));
    try testing.expectEqual(State.released, try store.submit(9, .write, 0, block_size));
}

test "a stopped computer's checkpoint reads nothing of the delta open before it, and leaves both as a guest finds them" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const blocks = 64;
    try testDisk(&sim, blocks);
    const s = sim.storage();
    const reads = &sim.op_calls[@backingInt(io_mod.Op.read)];
    const image1 = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(image1);
    // What an open reads of a folder whose open delta holds nothing.
    const of_none = of_none: {
        var store = try Store.init(testing.allocator, s, .{}, .{});
        try store.moment(1);
        _ = try store.flushDisk();
        store.deinit();
        const before = reads.*;
        store = try Store.initStopped(testing.allocator, s, .{}, .{ .kept = &.{1} });
        store.deinit();
        break :of_none reads.* - before;
    };
    const new: [block_size]u8 = @splat(0xAB);
    {
        var store = try Store.init(testing.allocator, s, .{}, .{ .kept = &.{1} });
        defer store.deinit();
        for (0..blocks / 2) |b| {
            _ = try store.submit(b, .write, b * block_size, block_size);
            try store.flushBatch();
            try store.land(b, &new);
        }
    }
    const image2 = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(image2);
    {
        const before = reads.*;
        var store = try Store.initStopped(testing.allocator, s, .{}, .{ .kept = &.{1} });
        defer store.deinit();
        try testing.expectEqual(of_none, reads.* - before);
        try store.moment(2);
        try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
    }
    var store = try Store.init(testing.allocator, s, .{}, .{ .kept = &.{ 1, 2 } });
    defer store.deinit();
    for ([_]u64{ 0, blocks - 1 }) |b| {
        try testing.expectEqual(State.waiting, try store.submit(b, .write, b * block_size, block_size));
        try store.flushBatch();
        try store.land(b, &@as([block_size]u8, @splat(0xCD)));
    }
    for ([_][]const u8{ image1, image2 }, 1..) |want, id| {
        const got = try chain_mod.readImage(testing.allocator, s, id, blocks, false);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }
}

test "a moment never taken leaves no delta that blocks it being made again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        // Moment 2 is made, and the helper dies before the flush that would take it.
        try store.moment(2);
    }
    sim.crashAs(.lose_all);
    sim.restart();
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
    defer store.deinit();
    try store.moment(2);
    try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
}

test "moments stop cleanly at the most deltas a chain reads, and the store opens again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 2);
    var kept: std.ArrayList(u64) = .empty;
    defer kept.deinit(testing.allocator);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        for (1..chain_mod.deltas_max + 8) |id| {
            store.moment(id) catch |err| switch (err) {
                error.TooMany => continue,
                else => return err,
            };
            _ = try store.flushDisk();
            try kept.append(testing.allocator, id);
        }
    }
    try testing.expectEqual(@as(usize, chain_mod.deltas_max), kept.items.len);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = kept.items });
    store.deinit();
}

test "batches that fail again and again do not grow the index past what a read accepts" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 2);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    for (0..100) |i| {
        _ = try store.submit(i, .write, 0, block_size);
        sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
        try testing.expectError(error.NoSpace, store.flushBatch());
        store.forget(i);
        store.unpause();
    }
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 2, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "after a flush of the disk drops its pages, no moment is taken until the helper starts again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    _ = try store.submit(1, .write, 0, block_size);
    try store.flushBatch();
    try store.land(1, &@as([block_size]u8, @splat(0x77)));
    try store.moment(2);
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .fail_dropping };
    try testing.expectError(error.NoSpace, store.flushDisk());
    store.unpause();
    try testing.expectEqual(@as(usize, 0), (try store.flushDisk()).len);
    try testing.expectError(error.DiskUnsure, store.moment(3));
}

test "a moment never taken that holds copies is folded into the older delta at the start" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var one: []u8 = undefined;
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        try store.moment(2);
        _ = try store.submit(1, .write, 0, block_size);
        try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x55)));
        // The disk's flush lands; the helper dies before it reports moment 2 taken.
        try sim.storage().fullsync(store.disk);
    }
    defer testing.allocator.free(one);
    sim.crashAs(.lose_all);
    sim.restart();
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
    defer store.deinit();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
    try store.moment(2);
    try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
}

test "a batch over blocks of zeros flushes the index alone, and its checkpoint outlives a power cut" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const zeros = try testing.allocator.alloc(u8, 32 * block_size);
    defer testing.allocator.free(zeros);
    @memset(zeros, 0);
    zeros[20 * block_size] = 1;
    try sim.writeDurable(chain_mod.disk_name, zeros);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        const flushes = &sim.op_calls[@backingInt(io_mod.Op.fullsync)];
        var before = flushes.*;
        const new: [8 * block_size]u8 = @splat(0xEE);
        try testing.expectEqual(State.waiting, try store.submit(1, .write, 0, new.len));
        try store.flushBatch();
        try store.land(1, &new);
        try testing.expectEqual(@as(u64, 1), flushes.* - before);
        // One block that holds a byte: its data is flushed before the index.
        before = flushes.*;
        try testing.expectEqual(State.waiting, try store.submit(2, .write, 16 * block_size, new.len));
        try store.flushBatch();
        try store.land(2, &new);
        try testing.expectEqual(@as(u64, 2), flushes.* - before);
        _ = try store.flushDisk();
        sim.crashAs(.lose_all);
    }
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 32, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, zeros, image);
}

test "a moment copies every change in flight, when the first fills a batch on its own" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const blocks = batch_max + 8;
    try testDisk(&sim, blocks);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    const wide = try testing.allocator.alloc(u8, (batch_max + 1) * block_size);
    defer testing.allocator.free(wide);
    @memset(wide, 0xEE);
    const last = (blocks - 1) * block_size;
    // Both let through before any checkpoint, and neither landed when the moment comes.
    try testing.expectEqual(State.released, try store.submit(1, .write, 0, wide.len));
    try testing.expectEqual(State.released, try store.submit(2, .write, last, block_size));
    try store.moment(1);
    try store.flushBatch();
    try store.land(1, wide);
    try store.land(2, wide[0..block_size]);
    _ = try store.flushDisk();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, blocks, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, before, image);
}

test "copies a failed flush dropped are not counted as kept when the helper starts again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    const new: [block_size]u8 = @splat(0x77);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        // The index's flush fails and drops its pages: reads still find the entry, the drive never will.
        _ = try store.submit(1, .write, 0, block_size);
        sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 2, .op = .fullsync, .effect = .fail_dropping };
        try testing.expectError(error.NoSpace, store.flushBatch());
    }
    // The helper starts again and the machine never stopped: the cache holds what it held.
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
        defer store.deinit();
        if (try store.submit(1, .write, 0, block_size) == .waiting) try store.flushBatch();
        try store.land(1, &new);
        _ = try store.flushDisk();
        sim.crashAs(.lose_all);
    }
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

/// The next flush of an index fails and drops its pages, and so does the write of zeros after it.
/// The batch must have stored data.
fn strikeFlushAndErase(sim: *io_mod.SimStorageIo) void {
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 2, .op = .fullsync, .effect = .fail_dropping };
    sim.fault2 = .{ .at = sim.op_calls[@backingInt(io_mod.Op.write)] + 1, .op = .write, .effect = .no_space };
}

test "entries a failed batch left are erased before the next batch, which is refused until they are" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    const new: [block_size]u8 = @splat(0x77);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        _ = try store.submit(1, .write, 0, 2 * block_size);
        strikeFlushAndErase(&sim);
        try testing.expectError(error.NoSpace, store.flushBatch());
        store.forget(1);
        // The zeros fail again, before the batch and after it: the change is refused.
        store.unpause();
        const writes = sim.op_calls[@backingInt(io_mod.Op.write)];
        sim.fault = .{ .at = writes + 1, .op = .write, .effect = .no_space };
        sim.fault2 = .{ .at = writes + 2, .op = .write, .effect = .no_space };
        try testing.expectError(error.NoSpace, store.submit(2, .write, 0, block_size));
        try testing.expect(store.paused);
        // They succeed: a batch of one block goes through, and nothing is left of the other.
        store.unpause();
        try testing.expectEqual(State.waiting, try store.submit(3, .write, 0, block_size));
        try store.flushBatch();
        try store.land(3, &new);
    }
    // The helper starts again and the machine never stopped.
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
        defer store.deinit();
        try testing.expectEqual(State.waiting, try store.submit(1, .write, block_size, block_size));
        try store.flushBatch();
        try store.land(1, &new);
        _ = try store.flushDisk();
        sim.crashAs(.lose_all);
    }
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "entries a failed batch left are erased before the next moment, so that no drop counts on them" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        _ = try store.submit(1, .write, 0, block_size);
        strikeFlushAndErase(&sim);
        try testing.expectError(error.NoSpace, store.flushBatch());
        store.forget(1);
        store.unpause();
        // Checkpoint 2 holds the block's old bytes, which checkpoint 1 reads from it.
        try store.moment(2);
        _ = try store.flushDisk();
        try testing.expectEqual(State.waiting, try store.submit(2, .write, 0, block_size));
        try store.flushBatch();
        try store.land(2, &@as([block_size]u8, @splat(0x77)));
        try store.moment(3);
        _ = try store.flushDisk();
        // Dropping checkpoint 2 hands checkpoint 1 what it does not hold.
        try thin.drop(&store, 2);
        sim.crashAs(.lose_all);
    }
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "a moment is refused while entries a failed batch left cannot be erased" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    _ = try store.submit(1, .write, 0, block_size);
    strikeFlushAndErase(&sim);
    try testing.expectError(error.NoSpace, store.flushBatch());
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.write)] + 1, .op = .write, .effect = .no_space };
    try testing.expectError(error.NoSpace, store.moment(2));
    try testing.expectEqual(@as(?u64, 1), store.openId());
    try store.moment(2);
    try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
}

test "erasing a failed batch goes on past a page that cannot be written, and never makes the index longer" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 200);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var nb: [io_mod.name_max]u8 = undefined;
    const idx = chain_mod.idx_name(&nb, 1);
    // 120 entries on the drive, then a batch of 16 whose entries end on the index's second page.
    _ = try store.submit(1, .discard, 0, 120 * block_size);
    try store.flushBatch();
    store.forget(1);
    const page = index.zero_block.len;
    const from = 120 * index.entry_size;
    _ = try store.submit(2, .discard, 120 * block_size, 16 * block_size);
    strikeFlushAndErase(&sim);
    try testing.expectError(error.NoSpace, store.flushBatch());
    store.forget(2);
    store.unpause();
    try testing.expect(!std.mem.allEqual(u8, sim.contents(idx).?[from..page], 0));
    try testing.expect(std.mem.allEqual(u8, sim.contents(idx).?[page..], 0));
    // A batch of one block goes through: what is left of the other is gone.
    _ = try store.submit(3, .discard, 120 * block_size, block_size);
    try store.flushBatch();
    store.forget(3);
    try testing.expect(std.mem.allEqual(u8, sim.contents(idx).?[from + index.entry_size ..], 0));
    // The entries of the next would end past the file, and are never written: neither are zeros there.
    const len = sim.contents(idx).?.len;
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.write)] + 2, .op = .write, .effect = .no_space };
    sim.fault2 = null;
    try testing.expectError(error.NoSpace, store.submit(4, .discard, 121 * block_size, 16 * block_size));
    try testing.expectEqual(len, sim.contents(idx).?.len);
}

test "a write of any size up to a batch waits for one flush of each file" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const blocks = 2 * batch_max + 1;
    try testDisk(&sim, blocks);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const flushes = &sim.op_calls[@backingInt(io_mod.Op.fullsync)];
    for ([_]u64{ 1, 16, 17, 256, batch_max, batch_max + 1 }, 1..) |n, id| {
        try store.moment(id);
        _ = try store.flushDisk();
        const before = flushes.*;
        try testing.expectEqual(State.waiting, try store.submit(id, .discard, block_size, n * block_size));
        try store.flushBatch();
        try testing.expectEqual(State.released, try store.state(id));
        store.forget(id);
        try testing.expectEqual(@as(u64, if (n > batch_max) 4 else 2), flushes.* - before);
    }
}

/// A checkpoint of a disk, just taken, and the changes made after it.
const Ahead = struct {
    sim: io_mod.SimStorageIo,
    store: Store = undefined,
    image: []u8 = &.{},
    next: u64 = 1,

    fn init(a: *Ahead, blocks: u64) !void {
        a.* = .{ .sim = .init(testing.allocator, 1) };
        try testDisk(&a.sim, blocks);
        a.store = try Store.init(testing.allocator, a.sim.storage(), .{}, .{});
        try a.store.moment(1);
        _ = try a.store.flushDisk();
        a.image = try testing.allocator.dupe(u8, a.sim.contents(chain_mod.disk_name) orelse return error.TestUnexpectedResult);
    }

    fn deinit(a: *Ahead) void {
        testing.allocator.free(a.image);
        a.store.deinit();
        a.sim.deinit();
    }

    /// Makes the change as the hook does. Returns the flushes it waited for.
    fn change(a: *Ahead, kind: Kind, first: u64, comptime n: u64) !u64 {
        const flushes = &a.sim.op_calls[@backingInt(io_mod.Op.fullsync)];
        const before = flushes.*;
        a.next += 1;
        switch (try a.store.submit(a.next, kind, first * block_size, n * block_size)) {
            .waiting => try a.store.flushBatch(),
            .released, .failed => {},
        }
        const byte: u8 = switch (kind) {
            .write => 0xEE,
            .write_zeroes, .discard => 0,
        };
        try a.store.land(a.next, &@as([n * block_size]u8, @splat(byte)));
        return flushes.* - before;
    }

    fn delta(a: *Ahead) !*const Open {
        return if (a.store.open) |*o| o else error.TestUnexpectedResult;
    }

    fn stored(a: *Ahead) !u64 {
        return (try a.delta()).data_off / block_size;
    }
    fn expectKept(a: *Ahead) !void {
        try expectImage(&a.sim, 1, a.image);
        const o = try a.delta();
        try testing.expect(o.ahead.count() == o.ahead_entries and o.ahead_entries <= o.written_entries);
        try testing.expect(o.ahead_data.count() == o.ahead_blocks and o.ahead_blocks <= o.written_blocks);
    }
};

test "small writes one after another wait for a flush once for each doubling of their run" {
    var a: Ahead = undefined;
    try a.init(3000);
    defer a.deinit();
    var waits: u64 = 0;
    for (0..2047) |b| waits += @intFromBool(try a.change(.write, b, 1) > 0);
    // Runs of 1, 2, 4, ... 1024 blocks: each write that waits takes as many along as lie before it.
    try testing.expectEqual(@as(u64, 11), waits);
    try testing.expectEqual(@as(u64, 2047), try a.stored());
    waits = 0; // Two runs that take turns, of 1 and 4 blocks at a time, each double.
    for (0..63) |i| {
        waits += @intFromBool(try a.change(.write, 2100 + i, 1) > 0);
        waits += @intFromBool(try a.change(.write, 2200 + 4 * i, 4) > 0);
    }
    try testing.expectEqual(@as(u64, 12), waits);
    try testing.expectEqual(@as(u64, 0), (try a.delta()).ahead_blocks);
    // Scattered writes take nothing along.
    const before = try a.stored();
    for (0..50) |i| try testing.expectEqual(@as(u64, 2), try a.change(.write, 2500 + 7 * i, 1));
    try testing.expectEqual(before + 50, try a.stored());
    try a.expectKept();
}

test "a delta holds at most twice the data of what the guest wrote, also after the helper starts again" {
    var a: Ahead = undefined;
    try a.init(3000);
    defer a.deinit();
    for (0..100) |i| _ = try a.change(.write, i, 1);
    // Each write lies right after what was copied ahead for the one before it, and none in it.
    for (0..3) |_| {
        a.store.deinit();
        a.store = try Store.init(testing.allocator, a.sim.storage(), .{}, .{ .kept = &.{1} });
        const before = try a.stored();
        _ = try a.change(.write, before, 1);
        try testing.expect(try a.stored() <= before + 2);
    }
    try a.expectKept();
    // A discard takes nothing along, and pays for nothing the write after it does.
    const before = try a.stored();
    for ([_]u64{ 1000, 1064 }) |b| _ = try a.change(.discard, b, 64);
    _ = try a.change(.write, 1128, 1);
    try testing.expect(try a.stored() <= before + 130);
    try a.expectKept();
}

test "blocks of zeros copied ahead bring no flush of the data" {
    var a: Ahead = undefined;
    try a.init(64);
    defer a.deinit();
    @memset(a.image[0 .. 32 * block_size], 0);
    a.store.deinit();
    a.sim.deinit();
    a.sim = .init(testing.allocator, 1);
    try a.sim.writeDurable(chain_mod.disk_name, a.image);
    a.store = try Store.init(testing.allocator, a.sim.storage(), .{}, .{});
    try a.store.moment(1);
    _ = try a.store.flushDisk();
    _ = try a.change(.write, 48, 8);
    try testing.expectEqual(@as(u64, 1), try a.change(.write, 8, 12));
    // Twelve more would reach the blocks that hold bytes.
    try testing.expectEqual(@as(u64, 1), try a.change(.write, 20, 4));
    try testing.expectEqual(@as(u64, 0), try a.change(.write, 24, 8));
    try testing.expectEqual(@as(u64, 8), try a.stored());
    try a.expectKept();
}

test "nothing is copied ahead on a volume short of room, or one that does not say" {
    var a: Ahead = undefined;
    try a.init(64);
    defer a.deinit();
    _ = try a.change(.write, 0, 8);
    // With room enough, the 24 blocks before the last write take as many along.
    for ([_]?u64{ ahead_free_min - 1, null, ahead_free_min }, [_]u64{ 16, 24, 56 }, 1..) |left, stored, i| {
        a.sim.free = left;
        _ = try a.change(.write, 8 * i, 8);
        try testing.expectEqual(stored, try a.stored());
    }
    try a.expectKept();
}

test "a copy ahead that fails is left out, and the write goes through" {
    // The read, the write of the data and that of the entries, each failing or cut short.
    for ([_]io_mod.Op{ .read, .write, .write }, [_]u64{ 2, 3, 4 }) |op, nth| for ([_]io_mod.Effect{ .no_space, .short_write }) |effect| {
        var a: Ahead = undefined;
        try a.init(64);
        defer a.deinit();
        _ = try a.change(.write, 0, 8);
        a.sim.fault = .{ .at = a.sim.op_calls[@backingInt(op)] + nth, .op = op, .effect = effect };
        try testing.expectEqual(@as(u64, 2), try a.change(.write, 8, 1));
        try testing.expect(a.sim.struck and !a.store.paused);
        try testing.expectEqual(@as(u64, 9), try a.stored());
        try testing.expectEqual(@as(u64, 2), try a.change(.write, 9, 1));
        _ = try a.store.flushDisk();
        a.sim.crashAs(.lose_all);
        a.sim.restart();
        try expectImage(&a.sim, 1, a.image);
    };
}

test "a partial speculative index append survives immediate restart and power cut via init and initStopped" {
    for ([_]bool{ false, true }) |power_cut| for ([_]bool{ false, true }) |stopped| {
        var a: Ahead = undefined;
        try a.init(64);
        defer a.deinit();
        _ = try a.change(.write, 0, 8);
        // Cut short the speculative index write (4th write op in submit), then exit immediately
        // without issuing another write that would call `eraseFailed`.
        a.sim.fault = .{ .at = a.sim.op_calls[@backingInt(io_mod.Op.write)] + 4, .op = .write, .effect = .short_write };
        try testing.expectEqual(@as(u64, 2), try a.change(.write, 8, 1));
        try testing.expect(a.sim.struck and !a.store.paused);
        _ = try a.store.flushDisk();
        const saved2 = try testing.allocator.dupe(u8, a.sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(saved2);
        a.store.deinit();
        if (power_cut) a.sim.crashAs(.lose_all);
        a.sim.restart();
        a.store = if (stopped)
            try Store.initStopped(testing.allocator, a.sim.storage(), .{}, .{ .kept = &.{1} })
        else
            try Store.init(testing.allocator, a.sim.storage(), .{}, .{ .kept = &.{1} });
        try a.store.moment(2);
        _ = try a.store.flushDisk();
        try expectImage(&a.sim, 1, a.image);
        try expectImage(&a.sim, 2, saved2);
    };
}

test "sparse strided writes on a zero region do not amplify copy-ahead index entries" {
    var a: Ahead = undefined;
    try a.init(2048);
    defer a.deinit();
    @memset(a.image, 0);
    a.store.deinit();
    a.sim.deinit();
    a.sim = .init(testing.allocator, 1);
    try a.sim.writeDurable(chain_mod.disk_name, a.image);
    a.store = try Store.init(testing.allocator, a.sim.storage(), .{}, .{});
    try a.store.moment(1);
    _ = try a.store.flushDisk();
    var written: u64 = 0;
    for ([_]u64{ 0, 1, 3, 7, 15, 31, 63, 127, 255, 511, 1023 }) |b| {
        _ = try a.change(.write, b, 1);
        written += 1;
    }
    const o = try a.delta();
    const entries = o.idx_off / index.entry_size;
    try testing.expect(entries <= 2 * written);
    try a.expectKept();
}

test "a failed discard batch does not debit guest write credits" {
    var a: Ahead = undefined;
    try a.init(64);
    defer a.deinit();
    _ = try a.change(.write, 0, 8);
    _ = try a.change(.write, 8, 1);
    const before = try a.delta();
    try testing.expectEqual([_]u64{ 9, 8 }, [_]u64{ before.written_blocks, before.ahead_blocks });
    try testing.expectEqual(State.waiting, try a.store.submit(200, .discard, 32 * block_size, 2 * block_size));
    strikeFlush(&a.sim, 1);
    try testing.expectError(error.NoSpace, a.store.flushBatch());
    a.store.forget(200);
    a.store.unpause();
    const after = try a.delta();
    try testing.expectEqual([_]u64{ 9, 8 }, [_]u64{ after.written_blocks, after.ahead_blocks });
    try a.expectKept();
}

test "initStopped still rejects an oversized open delta index" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    try store.moment(1);
    _ = try store.flushDisk();
    store.deinit();
    var nb: [io_mod.name_max]u8 = undefined;
    const too_long = try testing.allocator.alloc(u8, (4 * chain_mod.entries_per_block_max + 65) * index.entry_size);
    defer testing.allocator.free(too_long);
    @memset(too_long, 0);
    try sim.writeDurable(chain_mod.idx_name(&nb, 1), too_long);
    try testing.expectError(error.Damaged, Store.initStopped(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} }));
}

test "a batch that fails forgets what it copied ahead, which the next copies again" {
    var a: Ahead = undefined;
    try a.init(64);
    defer a.deinit();
    _ = try a.change(.write, 0, 8);
    for ([_]u64{ 1, 2 }) |nth| {
        try testing.expectEqual(State.waiting, try a.store.submit(100, .write, 8 * block_size, block_size));
        try testing.expectEqual(@as(u64, 8), (try a.delta()).ahead_blocks);
        strikeFlush(&a.sim, nth);
        try testing.expectError(error.NoSpace, a.store.flushBatch());
        a.store.forget(100);
        a.store.unpause();
        const o = try a.delta();
        try testing.expectEqual([_]u64{ 0, 8, 8 }, [_]u64{ o.ahead_blocks, o.written_blocks, o.copied.count() });
        try a.expectKept();
    }
    try testing.expectEqual(@as(u64, 2), try a.change(.write, 8, 1));
    try testing.expectEqual(@as(u64, 0), try a.change(.write, 9, 8));
    try a.expectKept();
}

/// The store under a random history: changes of 1 to 12 blocks, two in flight at most, over batches
/// of 1 to 16 blocks, moments, flushes, pages written out on their own, failures, the helper
/// started again and power cuts.
const Model = struct {
    const blocks = 24;
    const Ckpt = struct { id: u64, image: []u8 };

    a: std.mem.Allocator,
    r: std.Random,
    sim: *io_mod.SimStorageIo,
    store: Store,
    cap: u32,
    pending: ?Ckpt = null,
    taken: std.ArrayList(Ckpt) = .empty,
    kept: std.ArrayList(u64) = .empty,
    next: u64 = 1,
    /// Where the last change ended.
    end: u64 = 0,
    /// Whether blocks were copied ahead.
    ahead: bool = false,

    /// The helper starts again on what the folder holds.
    fn start(m: *Model) !void {
        m.sim.restart();
        m.pending = null;
        m.store = try Store.init(m.a, m.sim.storage(), .{}, .{ .kept = m.kept.items });
        m.store.batch_cap = m.cap;
    }

    fn submit(m: *Model) !void {
        if (m.store.inFlight() == 2) return;
        const n = 1 + if (m.r.boolean()) m.r.uintLessThan(u64, 12) else m.r.uintLessThan(u64, 3);
        const kinds = [_]Kind{ .write, .write, .write, .write_zeroes, .discard };
        m.next += 1;
        // One in two goes on where the last ended, as a file's writes do.
        const first = if (m.r.boolean() and m.end + n <= blocks) m.end else m.r.uintAtMost(u64, blocks - n);
        m.end = first + n;
        _ = try m.store.submit(m.next, kinds[m.r.uintLessThan(usize, kinds.len)], first * block_size, n * block_size);
        if (m.store.open) |*o| m.ahead = m.ahead or o.ahead_blocks > 0;
    }

    fn land(m: *Model) !void {
        for (m.store.reqs) |maybe| {
            const req = maybe orelse continue;
            switch (req.state) {
                .waiting => {},
                .failed => m.store.forget(req.id),
                .released => {
                    const bytes = try m.a.alloc(u8, @intCast(req.len));
                    @memset(bytes, switch (req.kind) {
                        .write => m.r.int(u8),
                        .write_zeroes, .discard => 0,
                    });
                    try m.store.land(req.id, bytes);
                },
            }
        }
    }

    fn moment(m: *Model) !void {
        if (m.pending != null) return;
        const image = try m.a.dupe(u8, m.sim.contents(chain_mod.disk_name) orelse return error.TestUnexpectedResult);
        m.next += 1;
        try m.store.moment(m.next);
        m.pending = .{ .id = m.next, .image = image };
    }

    fn flushDisk(m: *Model) !void {
        const ids = m.store.flushDisk() catch |err| {
            m.pending = null;
            return err;
        };
        const p = m.pending orelse return;
        try testing.expectEqualSlices(u64, &.{p.id}, ids);
        try m.taken.append(m.a, p);
        try m.kept.append(m.a, p.id);
        m.pending = null;
    }

    fn step(m: *Model) !void {
        switch (m.r.uintLessThan(u8, 10)) {
            0, 1, 2 => try m.submit(),
            3 => try m.store.flushBatch(),
            4 => try m.land(),
            5 => try m.moment(),
            6 => try m.flushDisk(),
            7 => {
                const names = m.sim.entries.items;
                m.sim.writeback(names[m.r.uintLessThan(usize, names.len)].name.slice());
            },
            8 => m.store.unpause(),
            else => {
                // The machine stops with the helper when a flush of the disk failed, or entries of a
                // batch or a copy ahead that failed are there: what reads see may never reach the drive.
                const left = if (m.store.open) |o| o.idx_end > o.idx_off else false;
                if (m.store.disk_unsure or left or m.r.boolean()) m.sim.crashAs(m.r.enumValue(io_mod.Crash));
                try m.start();
            },
        }
    }

    /// Every checkpoint taken reads as the disk did at its moment.
    fn check(m: *Model) !void {
        m.sim.quiet = true;
        defer m.sim.quiet = false;
        for (m.taken.items) |c| {
            const got = try chain_mod.readImage(m.a, m.sim.storage(), c.id, blocks, false);
            defer m.a.free(got);
            try testing.expectEqualSlices(u8, c.image, got);
        }
        if (m.store.open) |*o| {
            try testing.expectEqual(o.ahead.count(), o.ahead_entries);
            try testing.expectEqual(o.ahead_data.count(), o.ahead_blocks);
            try testing.expect(o.ahead_entries <= o.written_entries);
            try testing.expect(o.ahead_blocks <= o.written_blocks);
            var it = o.ahead.iterator(.{});
            while (it.next()) |b| try testing.expect(o.copied.isSet(b));
            var dit = o.ahead_data.iterator(.{});
            while (dit.next()) |b| try testing.expect(o.ahead.isSet(b));
        }
    }

    /// Whether blocks were copied ahead.
    fn run(gpa: std.mem.Allocator, seed: u64) !bool {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var sim = io_mod.SimStorageIo.init(a, seed);
        const disk = try a.alloc(u8, blocks * block_size);
        for (0..blocks) |b| @memset(disk[b * block_size ..][0..block_size], if (r.boolean()) 0 else @intCast(b + 1));
        try sim.writeDurable(chain_mod.disk_name, disk);
        var m: Model = .{ .a = a, .r = r, .sim = &sim, .store = undefined, .cap = ([_]u32{ 1, 3, 4, 16 })[r.uintLessThan(usize, 4)] };
        try m.start();
        for (0..80) |_| {
            if (sim.fault == null and r.uintLessThan(u8, 8) == 0) sim.fault = .{
                .at = sim.calls + 1 + r.uintLessThan(u64, 12),
                .effect = r.enumValue(io_mod.Effect),
                .crash = r.enumValue(io_mod.Crash),
            };
            if (sim.fault) |f| switch (f.effect) {
                // The write of zeros after a flush that failed fails too, in one history of two.
                .fail_dropping => if (sim.fault2 == null and seed % 2 == 0) {
                    sim.fault2 = .{ .at = f.at + 2, .effect = .no_space };
                },
                .no_space, .short_write, .crash => {},
            };
            m.step() catch |err| switch (err) {
                error.Crashed, error.NoSpace, error.Paused, error.DiskUnsure => {},
                else => return err,
            };
            // Also a power cut that struck in a cleanup, which tells its caller nothing.
            if (sim.crashed) try m.start();
            if (sim.fault) |f| {
                if (sim.calls >= f.at) sim.fault = null;
            }
            if (sim.fault2) |f| {
                if (sim.calls >= f.at) sim.fault2 = null;
            }
            try m.check();
        }
        sim.crashAs(r.enumValue(io_mod.Crash));
        sim.restart();
        try m.check();
        return m.ahead;
    }
};

test "every checkpoint reads as taken, through changes wider than a batch, failures, restarts and power cuts" {
    // The histories in which blocks were copied ahead.
    var ahead: u64 = 0;
    for (0..300) |seed| ahead += @intFromBool(Model.run(testing.allocator, seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    });
    try testing.expect(ahead > 30);
}

/// A change of 1000 to 1300 blocks, at any 512-byte offset, over blocks of zeros and of bytes, some
/// copied before. A failure or a power cut strikes it at a random call, and it is made again.
const Wide = struct {
    const blocks = 1400;

    /// Histories in which the change failed, was cut short, and left more entries than one page of
    /// zeros covers.
    const Met = struct { failed: u64 = 0, cut: u64 = 0, erased: u64 = 0 };

    a: std.mem.Allocator,
    r: std.Random,
    sim: *io_mod.SimStorageIo,
    /// The disk at checkpoint 1's moment.
    image: []const u8,
    store: Store,
    next: u64 = 1,

    fn onDrive(w: *Wide, name: []const u8) []const u8 {
        for (w.sim.durable.items) |e| {
            if (std.mem.eql(u8, e.name.slice(), name)) return w.sim.files.items[e.file].dur.items;
        }
        return &.{};
    }

    /// On the drive itself, the first entry that reads whole for each block of `first..=last` holds
    /// the block's bytes at the moment, and each has one.
    fn expectKept(w: *Wide, first: u64, last: u64) !void {
        var nb: [io_mod.name_max]u8 = undefined;
        const idx = w.onDrive(chain_mod.idx_name(&nb, 1));
        const data = w.onDrive(chain_mod.data_name(&nb, 1));
        var found = try std.DynamicBitSetUnmanaged.initEmpty(w.a, blocks);
        for (0..idx.len / index.entry_size) |i| {
            const e = index.Entry.decode(idx[i * index.entry_size ..][0..index.entry_size], false) orelse continue;
            if (e.block < first or e.block > last or found.isSet(@intCast(e.block)) or !e.offsetFits(data.len)) continue;
            const bytes: []const u8 = if (e.off == index.zero) &index.zero_block else data[@intCast(e.off)..][0..block_size];
            if (e.data_crc != crc.of(bytes)) continue;
            try testing.expectEqualSlices(u8, w.image[@intCast(e.block * block_size)..][0..block_size], bytes);
            found.set(@intCast(e.block));
        }
        try testing.expectEqual(@as(usize, @intCast(last - first + 1)), found.count());
    }

    /// Makes one change as the hook does, and looks at the drive before it lands.
    fn change(w: *Wide, kind: Kind, offset: u64, len: u64) !void {
        w.next += 1;
        errdefer w.store.forget(w.next);
        switch (try w.store.submit(w.next, kind, offset, len)) {
            .waiting => try w.store.flushBatch(),
            .released, .failed => {},
        }
        try testing.expectEqual(State.released, try w.store.state(w.next));
        try w.expectKept(offset / block_size, (offset + len - 1) / block_size);
        const bytes = try w.a.alloc(u8, @intCast(len));
        switch (kind) {
            .write => w.r.bytes(bytes),
            .write_zeroes, .discard => @memset(bytes, 0),
        }
        try w.store.land(w.next, bytes);
    }

    /// Where the next entry goes.
    fn idxEnd(w: *Wide) !usize {
        const o = w.store.open orelse return error.TestUnexpectedResult;
        return @intCast(o.idx_off);
    }

    fn start(w: *Wide) !void {
        w.sim.restart();
        w.store = try Store.init(w.a, w.sim.storage(), .{}, .{ .kept = &.{1} });
    }

    fn run(gpa: std.mem.Allocator, seed: u64, met: *Met) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var sim = io_mod.SimStorageIo.init(a, seed);
        const disk = try a.alloc(u8, blocks * block_size);
        for (0..blocks) |b| @memset(disk[b * block_size ..][0..block_size], if (r.uintLessThan(u8, 3) == 0) 0 else r.int(u8));
        try sim.writeDurable(chain_mod.disk_name, disk);
        var w: Wide = .{ .a = a, .r = r, .sim = &sim, .image = disk, .store = undefined };
        w.store = try Store.init(a, sim.storage(), .{}, .{});
        try w.store.moment(1);
        _ = try w.store.flushDisk();
        for (0..r.uintLessThan(usize, 5)) |_| {
            const n = 1 + r.uintLessThan(u64, 60);
            try w.change(r.enumValue(Kind), r.uintAtMost(u64, blocks - n) * block_size, n * block_size);
        }

        const kind = r.enumValue(Kind);
        const len = (1000 * block_size) + 512 * r.uintAtMost(u64, 300 * block_size / 512);
        const offset = 512 * r.uintAtMost(u64, (blocks * block_size - len) / 512);
        const from = try w.idxEnd();
        sim.fault = .{
            // A change of this size makes about 250 calls, the flushes last.
            .at = sim.calls + 1 + if (r.boolean()) r.uintLessThan(u64, 270) else 180 + r.uintLessThan(u64, 90),
            .effect = r.enumValue(io_mod.Effect),
            .crash = r.enumValue(io_mod.Crash),
        };
        w.change(kind, offset, len) catch |err| switch (err) {
            error.Crashed => {
                met.cut += 1;
                try w.start();
                try w.change(kind, offset, len);
            },
            error.NoSpace => {
                met.failed += 1;
                var nb: [io_mod.name_max]u8 = undefined;
                const idx = sim.contents(chain_mod.idx_name(&nb, 1)) orelse return error.TestUnexpectedResult;
                const at = try w.idxEnd();
                try testing.expect(std.mem.allEqual(u8, idx[at..], 0));
                if (at == from and idx.len - at > index.zero_block.len) met.erased += 1;
                sim.fault = null;
                w.store.unpause();
                if (r.boolean()) try w.start();
                try w.change(kind, offset, len);
            },
            else => return err,
        };
        sim.fault = null;
        _ = try w.store.flushDisk();
        sim.crashAs(r.enumValue(io_mod.Crash));
        sim.restart();
        const got = try chain_mod.readImage(a, sim.storage(), 1, blocks, false);
        try testing.expectEqualSlices(u8, disk, got);
    }
};

test "a change of 1000 to 1300 blocks is let through only when the drive holds its old bytes" {
    var met: Wide.Met = .{};
    for (0..60) |seed| Wide.run(testing.allocator, seed, &met) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
    // Each way to stop was met, and entries past the first page of zeros were erased.
    try testing.expect(met.failed > 3 and met.cut > 3 and met.erased > 3);
}

/// The `nth` flush from now fails, and drops the pages it was to write: reads still find them, and no
/// later flush puts them on the drive.
fn strikeFlush(sim: *io_mod.SimStorageIo, nth: u64) void {
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + nth, .op = .fullsync, .effect = .fail_dropping };
}

fn expectImage(sim: *io_mod.SimStorageIo, id: u64, want: []const u8) !void {
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), id, want.len / block_size, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, want, image);
}

test "a drop whose merge's flush failed keeps the older checkpoint when the next start finishes it" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        try store.moment(2);
        _ = try store.flushDisk();
        _ = try store.submit(1, .write, 0, block_size);
        try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        try store.moment(3);
        _ = try store.flushDisk();
        strikeFlush(&sim, 2);
        try testing.expectError(error.NoSpace, thin.drop(&store, 2));
    }
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{ 1, 3 } });
        store.deinit();
    }
    sim.crashAs(.lose_all);
    sim.restart();
    try expectImage(&sim, 1, one);
}

test "a start whose flush of a checkpoint failed loses nothing of it at the start after" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        // Copied, and the helper dies before the batch's flush.
        _ = try store.submit(1, .write, 0, block_size);
    }
    strikeFlush(&sim, 2);
    try testing.expectError(error.NoSpace, Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} }));
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
        defer store.deinit();
        if (try store.submit(1, .write, 0, block_size) == .waiting) try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        _ = try store.flushDisk();
    }
    sim.crashAs(.lose_all);
    sim.restart();
    try expectImage(&sim, 1, one);
}

test "a checkpoint taken at the start after a failed flush of the disk outlives a power cut" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        _ = try store.submit(1, .write, 0, block_size);
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        strikeFlush(&sim, 1);
        try testing.expectError(error.NoSpace, store.flushDisk());
    }
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        try testing.expectEqualSlices(u64, &.{1}, try store.flushDisk());
    }
    sim.crashAs(.lose_all);
    sim.restart();
    try expectImage(&sim, 1, one);
}

test "a start goes on past a note that the drive does not give back, and writes everything again" {
    // Its opening fails, the read of its header, the read of all of it. A start opens the disk before it.
    for ([_]struct { io_mod.Op, u64, u64 }{ .{ .open, 1, 2 }, .{ .read, 1, 1 }, .{ .read, 2, 2 } }) |case| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        try testDisk(&sim, 4);
        {
            var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
            defer store.deinit();
            _ = try store.submit(1, .write, 0, block_size);
            try store.land(1, &@as([block_size]u8, @splat(0x77)));
            strikeFlush(&sim, 1);
            try testing.expectError(error.NoSpace, store.flushDisk());
        }
        const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(one);
        const noted = try testing.allocator.dupe(u8, sim.contents(chain_mod.flush_failed).?);
        defer testing.allocator.free(noted);
        const op, const alone, const in_start = case;
        {
            sim.fault = .{ .at = sim.op_calls[@backingInt(op)] + alone, .op = op, .effect = .no_space };
            var unflushed = try Unflushed.open(testing.allocator, sim.storage(), 4);
            defer unflushed.deinit(testing.allocator, sim.storage());
            try testing.expect(unflushed.all_disk and unflushed.all_deltas);
            // It stays for the start after, should this one end before all is on the drive.
            try testing.expectEqualSlices(u8, noted, sim.contents(chain_mod.flush_failed).?);
        }
        {
            sim.fault = .{ .at = sim.op_calls[@backingInt(op)] + in_start, .op = op, .effect = .no_space };
            var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
            defer store.deinit();
            try store.moment(1);
            _ = try store.flushDisk();
        }
        const left = sim.contents(chain_mod.flush_failed).?;
        try testing.expect(left.len == noted.len and std.mem.allEqual(u8, left, 0));
        sim.crashAs(.lose_all);
        sim.restart();
        try expectImage(&sim, 1, one);
    }
}

test "a batch whose flush and then whose zeros failed is written again by a start before the next batch" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        _ = try store.submit(1, .write, 0, block_size);
        strikeFlushAndErase(&sim);
        try testing.expectError(error.NoSpace, store.flushBatch());
    }
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
        defer store.deinit();
        if (try store.submit(1, .write, 0, block_size) == .waiting) try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        _ = try store.flushDisk();
    }
    sim.crashAs(.lose_all);
    sim.restart();
    try expectImage(&sim, 1, one);
}
