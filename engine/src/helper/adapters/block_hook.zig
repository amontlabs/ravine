//! libkrun's write hook over the delta store and the journal's observer
//! (`checkpoint-per-system-v2`, `file-changes-from-outside-v2`).
//!
//! Before each change libkrun makes to the disk, `before` hands it to the store, which copies the
//! blocks the open checkpoint has not into its batch; when the change must wait for that batch,
//! the batch is flushed there and then, on libkrun's worker thread, so that no change touches
//! `disk.raw` before the bytes it replaces are on the drive. libkrun then lands the change
//! itself: the store is told to forget it, never to land it.
//!
//! The observer is told only what landed, never what is about to: the bytes of a write as
//! `written` hands them on, once they are on the disk (asked for only while an observer reads the
//! disk), and the zeros of a write of zeroes or a discard once `done` says it succeeded (patch
//! 0024). A change that failed may have landed in part: it is told that nobody knows what is there.
//!
//! A moment is a swap between two changes (`checkpoint-per-system-v2`). From `before` letting a
//! change through until `done` says it is over, landed or failed, a change is in flight; libkrun
//! makes one change at a time and calls `done` after every change `before` let through, so
//! `takeMoment` waits for that one change, never for the guest's next one. A moment asked for
//! comes first: `before` lets no new change through while one waits, so a guest that writes
//! without a pause never keeps it waiting past the change in flight.
//!
//! A change longer than a batch is copied a batch at a time, each on the drive before the next,
//! and a control thread that waits comes in between two. Nothing of the change has landed then, so
//! a moment made there holds the disk without it, and the change is copied again, from its first
//! block, for the new checkpoint. That happens once: a change that started over goes through, and
//! a moment asked for during its second copy waits for it to be done, as for one in flight. So a
//! change lands within two copies however many checkpoints are asked for, and one checkpoint at
//! most keeps those of what did not change after it. From the last look at who waits until the
//! change is in flight, the lock is never let go.
//!
//! A copy or a flush that fails fails the change and pauses the store; `pausedByFault` tells
//! the helper's control loop to pause the computer. A change past the disk's end is refused and
//! pauses nothing.
//!
//! The observer reads filesystem blocks of 4 KiB from `fs_offset` on the disk. A write that
//! starts inside a block says that part as a `partial_block` gap and hands on the blocks after
//! it, never shifted to another block; the observer says a part past the last whole block the
//! same way. A discard of free blocks, as ext4 makes one of what it freed, is not told. Any other,
//! and a write of zeroes, is handed to it as the zeros that landed, up to
//! `zeroes_read_max` bytes, and as a `zeroes_unread` gap past that.
//!
//! libkrun's worker thread calls `before`, `written` and `done`, and a control thread of the
//! helper `takeMoment`, `flushDisk`, and `enter` and `leave` around what else it does with the
//! store: each takes `mutex`, which the guest may keep for as long as its change takes. The helper
//! never waits for it while it holds the lock its commands are taken under. What it says and asks of
//! a fault takes no lock (`Fault`).
//! The thread that reads the names of the disk for the observer (`observer.NameReader`) takes the
//! lock through `guard`, for the moments it touches the observer and never while it reads: no write
//! waits for the disk's names.

const std = @import("std");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const io = @import("io");

const krun = daemon.krun;
const delta = storage.delta;
const observer = storage.observer;

const block_size: u64 = storage.ext4.block_size;

/// The largest write of zeroes or discard handed to the observer block by block.
pub const zeroes_read_max: u64 = 16 << 20;
/// Zeros handed to the observer in pieces of this size.
const zero_chunk: [64 * storage.ext4.block_size]u8 = @splat(0);

pub const Stats = struct {
    writes: u64 = 0,
    zeroes: u64 = 0,
    discards: u64 = 0,
    /// Writes whose bytes were asked for.
    captures: u64 = 0,
    /// Changes failed.
    failed: u64 = 0,
    written_calls: u64 = 0,
    /// Parts of a block said as gaps: the head the hook passed over, the tail the observer did.
    partial_block_gaps: u64 = 0,
    /// Bytes outside the filesystem the observer reads.
    outside_fs: u64 = 0,
    /// Discards of blocks that were free already, which the observer is not told.
    free_discards: u64 = 0,
    /// Writes of zeroes or discards too large to read block by block.
    zeroes_unread: u64 = 0,
    /// Changes libkrun said failed after `before` let them through.
    failed_after: u64 = 0,
    /// Moments that waited for a change in flight, or for one that goes through.
    moments_waited: u64 = 0,
};

/// What the disk's worker and the helper's commands tell each other of a copy or a flush that
/// failed, in one word that either changes at once, with no lock: a command never waits for the
/// guest's change to say that the computer goes on.
const Fault = packed struct(u64) {
    /// How many there were: the helper tells each once.
    count: u32 = 0,
    /// The computer is to be paused, and the store takes no change.
    now: bool = false,
    /// Whether it was so as the resume under way began, put back when that is refused.
    was: bool = false,
    resuming: enum(u2) {
        no,
        /// Asked for, and no change came since.
        began,
        /// A change came since: the fault before the resume is over, and any now is a new one.
        went_on,
    } = .no,
    /// The disk had no room for the last one that counted, or for one met since. Says something
    /// only while there is a fault.
    full: bool = false,
    _: u27 = 0,
};

pub const Hook = struct {
    mutex: io.sys.Mutex = .{},
    store: *storage.Store,
    /// Null while no observer reads the disk: a base being prepared, or an observer that could
    /// not start.
    observer: ?*observer.Observer = null,
    /// Where the filesystem the observer reads starts on the disk, in bytes.
    fs_offset: u64 = 0,
    next_req_id: u64 = 1,
    /// A `Fault`.
    fault_word: std.atomic.Value(u64) = .init(0),
    /// A change was let through and libkrun has not said it is done.
    in_flight: bool = false,
    /// The change being copied started over for a moment: the next one waits until it is done.
    goes_through: bool = false,
    /// Calls of the control threads that wait for `mutex` or hold it, each counted before it asks:
    /// `before` lets them in before a new change, and between two batches of a long one.
    callers: std.atomic.Value(u32) = .init(0),
    /// Those of `callers` that wait until the change at hand is done. Between two batches of it
    /// they are let in only to look, at each nudge, whether they are still wanted.
    parked: u32 = 0,
    nudges: std.atomic.Value(u32) = .init(0),
    /// The last nudge a parked call looked for. One checkpoint is asked for at a time.
    nudge_seen: u32 = 0,
    /// Signalled when the change at hand is done or refused, and at a nudge: for parked calls.
    settled: io.sys.Cond = .{},
    /// Signalled when a change left the observer names of the disk to read.
    names_wait: io.sys.Cond = .{},
    /// Signalled when a control thread leaves or parks: for the disk's worker.
    cleared: io.sys.Cond = .{},
    /// Called at the end of each `written` and `done`, once the observer said all it had to of it,
    /// while the guest still waits on its change.
    after: ?After = null,
    stats: Stats = .{},

    pub const After = struct { ctx: *anyopaque, call: *const fn (*anyopaque) void };

    /// Frees the hook's conditions, once the machine stopped and no thread calls it.
    pub fn deinit(self: *Hook) void {
        self.settled.deinit();
        self.names_wait.deinit();
        self.cleared.deinit();
    }

    /// The hook libkrun is given. The `BlockHook` must stay at one address while the machine
    /// runs, and so must `self`.
    pub fn blockHook(self: *Hook) krun.BlockHook {
        return .{ .ctx = self, .before = before, .written = written, .done = done };
    }

    fn of(ctx: *anyopaque) *Hook {
        return @ptrCast(@alignCast(ctx));
    }

    fn deltaKind(kind: krun.WriteKind) delta.Kind {
        return switch (kind) {
            .write => .write,
            .write_zeroes => .write_zeroes,
            .discard => .discard,
        };
    }

    fn before(ctx: *anyopaque, kind: krun.WriteKind, offset: u64, len: u64) krun.HookVerdict {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        // A moment asked for is made before the next change.
        self.letIn();
        self.store.paused = self.changeFault(.change_begins).now;
        switch (kind) {
            .write => self.stats.writes += 1,
            .write_zeroes => self.stats.zeroes += 1,
            .discard => self.stats.discards += 1,
        }
        // A change of nothing changes nothing; libkrun still says when it is done.
        if (len == 0) return self.letThrough(kind);
        const id = self.next_req_id;
        self.next_req_id += 1;
        const dkind = deltaKind(kind);
        self.copyInSteps(dkind, offset, len) catch |err| return self.refuse(id, err);
        const state = self.store.submit(id, dkind, offset, len) catch |err| return self.refuse(id, err);
        switch (state) {
            .released => {},
            .waiting => {
                self.store.flushBatch() catch |err| return self.refuse(id, err);
                const now = self.store.state(id) catch |err| return self.refuse(id, err);
                switch (now) {
                    .released => {},
                    .waiting, .failed => return self.refuse(id, error.NotReleased),
                }
            },
            .failed => return self.refuse(id, error.NotReleased),
        }
        // libkrun lands the change once this returns.
        self.store.forget(id);
        return self.letThrough(kind);
    }

    /// Before a new change, lets every control thread that waits go first; the lock is free
    /// meanwhile.
    fn letIn(self: *Hook) void {
        while (self.callers.load(.acquire) > 0) self.cleared.wait(&self.mutex);
    }

    /// As `letIn`, between two batches of a change: one that waits for this very change to be done
    /// only looks whether it is still wanted, when a nudge came.
    fn letInBetween(self: *Hook) void {
        while (true) {
            const to_look = self.parked > 0 and self.nudges.load(.acquire) != self.nudge_seen;
            if (!to_look and self.callers.load(.acquire) <= self.parked) return;
            // A nudge takes no lock: a call that was about to wait may have missed it.
            if (to_look) self.settled.broadcast();
            self.cleared.wait(&self.mutex);
        }
    }

    /// Copies what a change longer than a batch replaces, so that `submit` finds it copied. A
    /// moment made between two batches has a delta that holds none of the copies: they start over,
    /// and the change goes through.
    fn copyInSteps(self: *Hook, kind: delta.Kind, offset: u64, len: u64) delta.Error!void {
        const blocks = try self.store.blocksOf(offset, len);
        if (blocks.last - blocks.first < self.store.batch_cap) return;
        var open = self.store.openId();
        var next = blocks.first;
        while (next <= blocks.last) {
            next = try self.store.copyStep(kind, next, blocks.last);
            self.letInBetween();
            const now = self.store.openId();
            if (now == open) continue;
            open = now;
            next = blocks.first;
            self.goes_through = true;
        }
    }

    /// The change goes on to the disk: in flight until `done`. A write's bytes are asked for
    /// only while an observer reads them.
    fn letThrough(self: *Hook, kind: krun.WriteKind) krun.HookVerdict {
        self.in_flight = true;
        self.goes_through = false;
        switch (kind) {
            .write => if (self.observer != null) {
                self.stats.captures += 1;
                return .capture;
            },
            .write_zeroes, .discard => {},
        }
        return .proceed;
    }

    /// Fails a change the store did not let through: libkrun calls no `done` for it. Only a
    /// change past the disk's end leaves the computer running: anything else is a copy or a
    /// flush that failed, and the store is paused.
    fn refuse(self: *Hook, id: u64, err: delta.Error) krun.HookVerdict {
        self.store.forget(id);
        self.stats.failed += 1;
        self.goes_through = false;
        self.settled.broadcast();
        switch (err) {
            // The store takes no change while there is a fault, which was said as it came.
            error.OutOfRange, error.Paused => {},
            error.NoSpace => self.fault(true),
            else => self.fault(false),
        }
        return .fail;
    }

    /// Bytes of a captured write, on the disk already.
    fn written(ctx: *anyopaque, offset: u64, data: []const u8) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stats.written_calls += 1;
        if (self.observer) |obs| {
            obs.beginCall();
            defer obs.endCall();
            self.observe(obs, offset, data);
        }
        if (self.after) |a| a.call(a.ctx);
    }

    /// The change in flight is over. The zeros of a write of zeroes or a discard that succeeded
    /// are what the disk now holds. One that failed changed what it changed, unknown: the observer says
    /// so, and believes nothing it kept of what was there. A write's bytes came through `written`.
    fn done(ctx: *anyopaque, kind: krun.WriteKind, offset: u64, len: u64, ok: bool) void {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!ok) self.stats.failed_after += 1;
        if (self.observer) |obs| {
            obs.beginCall();
            defer obs.endCall();
            if (!ok) self.notRead(obs, .partial_block, offset, len) else switch (kind) {
                .write => {},
                .write_zeroes => self.zeroesLanded(obs, offset, len),
                .discard => if (!self.wasFree(obs, offset, len)) self.zeroesLanded(obs, offset, len),
            }
        }
        if (self.after) |a| a.call(a.ctx);
        self.in_flight = false;
        self.settled.broadcast();
    }

    /// Hands the observer the bytes that land at disk offset `offset`, by whole filesystem blocks.
    fn observe(self: *Hook, obs: *observer.Observer, offset: u64, data: []const u8) void {
        if (data.len == 0) return;
        var bytes = data;
        var at = offset;
        if (at + bytes.len <= self.fs_offset) {
            self.stats.outside_fs += bytes.len;
            return;
        }
        if (at < self.fs_offset) {
            const skip: usize = @intCast(self.fs_offset - at);
            self.stats.outside_fs += skip;
            bytes = bytes[skip..];
            at = self.fs_offset;
        }
        var rel = at - self.fs_offset;
        const into = rel % block_size;
        if (into != 0) {
            // The rest of a block whose start this change does not hold: said, never read as a
            // block of its own.
            self.stats.partial_block_gaps += 1;
            obs.unread(.partial_block, rel / block_size, 1);
            const skip: usize = @intCast(block_size - into);
            if (bytes.len <= skip) return;
            bytes = bytes[skip..];
            rel += skip;
        }
        if (bytes.len % block_size != 0) self.stats.partial_block_gaps += 1;
        obs.written(rel / block_size, bytes);
        if (obs.namesWait()) self.names_wait.broadcast();
    }

    /// Whether a discard is of whole blocks that are free: it changes nothing anyone holds.
    fn wasFree(self: *Hook, obs: *observer.Observer, offset: u64, len: u64) bool {
        const at = std.math.sub(u64, offset, self.fs_offset) catch return false;
        if (at % block_size != 0 or len % block_size != 0 or !obs.areFree(at / block_size, len / block_size)) return false;
        self.stats.free_discards += 1;
        return true;
    }

    /// A write of zeroes or a discard that landed: zeros, handed to the observer as they read, in
    /// pieces that end on blocks.
    fn zeroesLanded(self: *Hook, obs: *observer.Observer, offset: u64, len: u64) void {
        if (len > zeroes_read_max) {
            self.stats.zeroes_unread += 1;
            return self.notRead(obs, .zeroes_unread, offset, len);
        }
        var at = offset;
        var left = len;
        while (left > 0) {
            const room: u64 = if (at < self.fs_offset)
                @min(self.fs_offset - at, zero_chunk.len)
            else
                zero_chunk.len - (at - self.fs_offset) % block_size;
            const n: usize = @intCast(@min(left, room));
            self.observe(obs, at, zero_chunk[0..n]);
            at += n;
            left -= n;
        }
    }

    /// Tells the observer that what the disk holds at `offset..offset+len` is not read, for `reason`.
    fn notRead(self: *Hook, obs: *observer.Observer, reason: observer.GapReason, offset: u64, len: u64) void {
        const from = offset -| self.fs_offset;
        const to = offset +| len -| self.fs_offset;
        if (from == to) return;
        const block = from / block_size;
        obs.unread(reason, block, (to + block_size - 1) / block_size - block);
        if (obs.namesWait()) self.names_wait.broadcast();
    }

    // --- The thread that reads the disk's names.

    /// What holds the observer still for `observer.NameReader`.
    pub fn guard(self: *Hook) observer.Guard {
        return .{ .ctx = self, .lock = hold, .unlock = letGo };
    }

    fn hold(ctx: *anyopaque) void {
        of(ctx).enter();
    }

    fn letGo(ctx: *anyopaque) void {
        of(ctx).leave();
    }

    /// Waits until the observer has names to read, or `stop` is set and `wakeNames` called. It takes
    /// the plain lock: the disk's worker waits for every thread that is in by `enter`, and this one
    /// waits for the worker.
    pub fn waitNames(self: *Hook, stop: *const std.atomic.Value(bool)) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!stop.load(.acquire)) {
            if (self.observer) |obs| {
                if (obs.namesWait()) return;
            }
            self.names_wait.wait(&self.mutex);
        }
    }

    pub fn wakeNames(self: *Hook) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.names_wait.broadcast();
    }

    // --- The helper's control threads.

    /// Takes the hook's lock for a control thread, before the guest's next change or batch.
    pub fn enter(self: *Hook) void {
        _ = self.callers.fetchAdd(1, .acq_rel);
        self.mutex.lock();
    }

    /// As `enter`, when nobody has the lock. False when somebody has: nothing is taken then.
    pub fn tryEnter(self: *Hook) bool {
        if (!self.mutex.tryLock()) return false;
        _ = self.callers.fetchAdd(1, .acq_rel);
        return true;
    }

    pub fn leave(self: *Hook) void {
        _ = self.callers.fetchSub(1, .acq_rel);
        self.cleared.broadcast();
        self.mutex.unlock();
    }

    /// A checkpoint's moment, made between two changes: once the change in flight, or the one that
    /// goes through, is done, landed or failed. libkrun's worker makes the change it let through in
    /// one call to the disk and then says so, so the wait lasts that call, and a second copy at
    /// most before it.
    pub fn takeMoment(self: *Hook, id: u64) delta.Error!void {
        _ = try self.takeMomentIf(id, {}, struct {
            fn yes(_: void) bool {
                return true;
            }
        }.yes);
    }

    /// As `takeMoment`, unless `wanted` says otherwise before the change it waits for is done, or as
    /// it is: false then, and nothing is made. It is asked at each `nudge`.
    pub fn takeMomentIf(self: *Hook, id: u64, ctx: anytype, comptime wanted: fn (@TypeOf(ctx)) bool) delta.Error!bool {
        self.enter();
        defer self.leave();
        if (self.in_flight or self.goes_through) self.stats.moments_waited += 1;
        while (true) {
            const nudge_n = self.nudges.load(.acquire);
            if (!wanted(ctx)) return false;
            if (!self.in_flight and !self.goes_through) break;
            self.nudge_seen = nudge_n;
            self.parked += 1;
            self.cleared.broadcast();
            self.settled.wait(&self.mutex);
            self.parked -= 1;
        }
        try self.store.moment(id);
        return true;
    }

    /// Has every call that waits for a change to be done look again whether it is still wanted.
    /// Takes no lock.
    pub fn nudge(self: *Hook) void {
        _ = self.nudges.fetchAdd(1, .acq_rel);
        self.settled.broadcast();
    }

    /// `F_FULLFSYNC` of `disk.raw`: the moments it takes, copied into `out`. A flush that fails
    /// pauses the store, and the computer.
    pub fn flushDisk(self: *Hook, out: *[delta.moments_max]u64) delta.Error![]const u64 {
        self.enter();
        defer self.leave();
        const taken = self.store.flushDisk() catch |err| {
            self.fault(switch (err) {
                error.NoSpace => true,
                else => false,
            });
            return err;
        };
        @memcpy(out[0..taken.len], taken);
        return out[0..taken.len];
    }

    // --- Faults. None of these takes a lock.

    const FaultEvent = union(enum) {
        /// Whether the disk had no room.
        met: bool,
        change_begins,
        resume_begins,
        resumed,
        refused,
    };

    /// The word after `event`, and in its place.
    fn changeFault(self: *Hook, event: FaultEvent) Fault {
        var old = self.fault_word.load(.acquire);
        while (true) {
            const w: Fault = @bitCast(old);
            var next = w;
            const over = switch (w.resuming) {
                .no, .began => true,
                .went_on => false,
            };
            const began = switch (w.resuming) {
                .began => true,
                .no, .went_on => false,
            };
            switch (event) {
                // Met by a change that came before the resume under way, it is a new one all the
                // same: the resume's answer does not end it.
                .met => |full| {
                    const counts = !w.now or began;
                    if (counts) next.count +%= 1;
                    next.full = full or (!counts and w.full);
                    next.now = true;
                    if (began) next.resuming = .went_on;
                },
                // The guest may run before the resume that lets it is answered: its first change
                // does not meet the fault the computer was paused for.
                .change_begins => if (began) {
                    next.now = false;
                    next.resuming = .went_on;
                },
                .resume_begins => {
                    next.was = w.now;
                    next.resuming = .began;
                },
                .resumed => {
                    if (over) next.now = false;
                    next.resuming = .no;
                },
                .refused => {
                    next.now = w.now or w.was;
                    next.resuming = .no;
                },
            }
            old = self.fault_word.cmpxchgWeak(old, @bitCast(next), .acq_rel, .acquire) orelse return next;
        }
    }

    /// A copy or a flush failed, for want of room on the Mac's disk when `full`: the helper pauses
    /// the computer.
    pub fn fault(self: *Hook, full: bool) void {
        _ = self.changeFault(.{ .met = full });
    }

    pub const Why = enum { no_space, failed };

    /// What the computer is to be paused for, or null when `pausedByFault` is false.
    pub fn faultWhy(self: *const Hook) ?Why {
        const w: Fault = @bitCast(self.fault_word.load(.acquire));
        if (!w.now) return null;
        return if (w.full) .no_space else .failed;
    }

    /// Whether a copy or a flush failed and the computer is to be paused.
    pub fn pausedByFault(self: *const Hook) bool {
        const w: Fault = @bitCast(self.fault_word.load(.acquire));
        return w.now;
    }

    /// How many faults there were.
    pub fn faults(self: *const Hook) u32 {
        const w: Fault = @bitCast(self.fault_word.load(.acquire));
        return w.count;
    }

    /// The computer is about to be resumed. The fault it was paused for ends with the first change
    /// that comes, or with `unpause`; `stayPaused` says that the resume was refused.
    pub fn beginResume(self: *Hook) void {
        _ = self.changeFault(.resume_begins);
    }

    /// The computer runs again. A fault met since `beginResume` is a new one, and stays.
    pub fn unpause(self: *Hook) void {
        _ = self.changeFault(.resumed);
    }

    /// The computer stays paused, for the fault it was paused for, if any, or one met since.
    pub fn stayPaused(self: *Hook) void {
        _ = self.changeFault(.refused);
    }
};
