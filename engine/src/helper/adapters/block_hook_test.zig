//! The write hook over the delta store and the journal's observer, called as libkrun's disk
//! worker calls it: `before` each change, then `written` with the bytes of a captured write once
//! they landed, which the test lands itself where libkrun would, then `done`.

const std = @import("std");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const bh = @import("block_hook.zig");
const sys = @import("io").sys;

const krun = daemon.krun;
const delta = storage.delta;
const sio = storage.io;
const chain = storage.chain;
const image = storage.image;
const ext4 = storage.ext4;
const observer = storage.observer;
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

/// A folder whose `disk.raw` holds `blocks` blocks, block `b` filled with the byte `b % 251 + 1`.
fn makeDisk(sim: *sio.SimStorageIo, blocks: u64) !void {
    const s = sim.storage();
    const h = try s.create(chain.disk_name, true);
    defer s.close(h);
    var block: [bs]u8 = undefined;
    for (0..blocks) |b| {
        @memset(&block, @intCast(b % 251 + 1));
        try s.pwrite(h, &block, b * bs);
    }
    try s.fullsync(h);
    try s.syncDir();
}

/// The blocks a batch holds here: a change of many batches then fits a small disk.
const batch_cap = 16;

/// A store over a folder of its own, and a hook over it.
const Rig = struct {
    sim: sio.SimStorageIo,
    store: storage.Store,
    hook: bh.Hook,
    bh_: krun.BlockHook,
    store_live: bool,

    fn init(r: *Rig, blocks: u64, moment: bool) !void {
        r.sim = sio.SimStorageIo.init(gpa, 1);
        errdefer r.sim.deinit();
        try makeDisk(&r.sim, blocks);
        r.store = try storage.Store.init(gpa, r.sim.storage(), .{}, .{});
        r.store.batch_cap = batch_cap;
        r.store_live = true;
        errdefer r.store.deinit();
        r.hook = .{ .store = &r.store };
        r.bh_ = r.hook.blockHook();
        if (moment) {
            try r.hook.takeMoment(1);
            var out: [delta.moments_max]u64 = undefined;
            try testing.expectEqualSlices(u64, &.{1}, try r.hook.flushDisk(&out));
        }
    }

    fn deinit(r: *Rig) void {
        r.hook.deinit();
        if (r.store_live) r.store.deinit();
        r.sim.deinit();
    }

    fn before(r: *Rig, kind: krun.WriteKind, offset: u64, len: u64) krun.HookVerdict {
        return r.bh_.before(r.bh_.ctx, kind, offset, len);
    }

    fn written(r: *Rig, offset: u64, data: []const u8) !void {
        const w = r.bh_.written orelse return error.TestUnexpectedResult;
        w(r.bh_.ctx, offset, data);
    }

    fn done(r: *Rig, kind: krun.WriteKind, offset: u64, len: u64, ok: bool) !void {
        const d = r.bh_.done orelse return error.TestUnexpectedResult;
        d(r.bh_.ctx, kind, offset, len, ok);
    }

    /// libkrun lands a write the hook let through, hands its bytes back in pieces of 1 MiB when
    /// they were asked for, and says it is done.
    fn land(r: *Rig, offset: u64, data: []const u8, captured: bool) !void {
        const s = r.sim.storage();
        const h = try s.open(chain.disk_name);
        defer s.close(h);
        try s.pwrite(h, data, offset);
        var at: usize = 0;
        while (captured and at < data.len) {
            const n = @min(data.len - at, 1 << 20);
            try r.written(offset + at, data[at..][0..n]);
            at += n;
        }
        try r.done(.write, offset, data.len, true);
    }

    /// Waits, 10 s at most, until `n` calls of the control thread wait for the hook or hold it.
    fn awaitCallers(r: *Rig, n: u32) !void {
        for (0..2000) |_| {
            if (r.hook.callers.load(.acquire) == n) return;
            sys.sleepMs(5);
        }
        return error.TestUnexpectedResult;
    }

    fn disk(r: *Rig) []const u8 {
        return r.sim.contents(chain.disk_name) orelse &.{};
    }

    fn fullsyncs(r: *Rig) u64 {
        return r.sim.op_calls[@backingInt(sio.Op.fullsync)];
    }
};

test "a hundred writes go through one at a time, each forgotten, none landed by the hook" {
    var r: Rig = undefined;
    try r.init(128, true);
    defer r.deinit();
    const before_img = try gpa.dupe(u8, r.disk());
    defer gpa.free(before_img);
    var i: u64 = 0;
    while (i < 100) : (i += 1) {
        // More than `inflight_max` changes in a row: each is forgotten before the next comes.
        // With no observer, no write's bytes are asked for.
        try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, (i % 128) * bs, bs));
        try testing.expectEqual(@as(usize, 0), r.store.inFlight());
        try testing.expect(r.hook.in_flight);
        try r.done(.write, (i % 128) * bs, bs, true);
        try testing.expect(!r.hook.in_flight);
    }
    try testing.expect(100 > delta.inflight_max);
    try testing.expectEqual(@as(u64, 100), r.hook.stats.writes);
    try testing.expectEqual(@as(u64, 0), r.hook.stats.captures);
    try testing.expectEqual(@as(u64, 0), r.hook.stats.failed);
    // The hook copied and flushed, and never wrote `disk.raw`: libkrun does.
    try testing.expectEqualSlices(u8, before_img, r.disk());
    try testing.expect(!r.hook.pausedByFault());
}

test "the copies of a first write are on the drive before the hook lets it through" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    const before_img = try gpa.dupe(u8, r.disk());
    defer gpa.free(before_img);
    const syncs = r.fullsyncs();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 3 * bs, 2 * bs));
    // One `F_FULLFSYNC` of the delta's data and one of its index, within `before`.
    try testing.expectEqual(syncs + 2, r.fullsyncs());
    // libkrun lands the write. A second write to the same blocks, copied already, costs no
    // flush.
    try r.land(3 * bs, &@as([2 * bs]u8, @splat(0xEE)), false);
    const again = r.fullsyncs();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 3 * bs, bs));
    try testing.expectEqual(again, r.fullsyncs());
    try r.land(3 * bs, &@as([bs]u8, @splat(0xEF)), false);
    // The guest flushes; then the power goes. The checkpoint still holds the disk at its moment.
    var out: [delta.moments_max]u64 = undefined;
    try testing.expectEqual(@as(usize, 0), (try r.hook.flushDisk(&out)).len);
    r.store.deinit();
    r.store_live = false;
    r.sim.crashAs(.lose_all);
    r.sim.restart();
    const img = try chain.readImage(gpa, r.sim.storage(), 1, 32, false);
    defer gpa.free(img);
    try testing.expectEqualSlices(u8, before_img, img);
}

test "a resume ends the fault before it at the computer's first change, and never one met since" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    const Plant = struct {
        fn copyFails(rig: *Rig, block: u64) !void {
            rig.sim.fault = .{ .at = rig.sim.op_calls[@backingInt(sio.Op.write)] + 1, .op = .write, .effect = .no_space };
            try testing.expectEqual(krun.HookVerdict.fail, rig.before(.write, block * bs, bs));
        }
    };
    try Plant.copyFails(&r, 0);
    // The guest writes before the resume is answered: its write lands.
    r.hook.beginResume();
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 0, bs));
    try r.done(.write, 0, bs, true);
    r.hook.unpause();
    try testing.expect(!r.hook.pausedByFault() and !r.store.paused);

    // A second copy fails before the answer: the answer does not take it for the first.
    try Plant.copyFails(&r, 1);
    r.hook.beginResume();
    try Plant.copyFails(&r, 2);
    r.hook.unpause();
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 9 * bs, bs));
    try testing.expectEqual(@as(u32, 3), r.hook.faults());

    // Refused: all as it was, though the worker made a change that was still queued.
    r.hook.beginResume();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 3 * bs, bs));
    try r.done(.write, 3 * bs, bs, true);
    r.hook.stayPaused();
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 9 * bs, bs));
    try testing.expectEqual(@as(u32, 3), r.hook.faults());

    // With no change in between, the answer ends it.
    r.hook.beginResume();
    r.hook.unpause();
    try testing.expect(!r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 0, bs));
    try r.done(.write, 0, bs, true);
}

test "what a command says of a fault while the worker makes a change waits for nothing, and a fault that change meets is a new one" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    // As in the middle of a change: the worker has the lock, and none of these asks for it.
    r.hook.mutex.lock();
    defer r.hook.mutex.unlock();
    r.hook.fault(false);
    try testing.expectEqual(@as(u32, 1), r.hook.faults());
    r.hook.beginResume();
    // The copy of a change that came before the resume fails now: the answer leaves it.
    r.hook.fault(false);
    r.hook.unpause();
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(@as(u32, 2), r.hook.faults());
    // Refused after a fault of its own: paused for one or the other, and counted once.
    r.hook.beginResume();
    r.hook.fault(false);
    r.hook.stayPaused();
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(@as(u32, 3), r.hook.faults());
    // A resume of a computer a person paused, refused: no fault comes of it.
    r.hook.unpause();
    r.hook.beginResume();
    r.hook.stayPaused();
    try testing.expect(!r.hook.pausedByFault());
    try testing.expectEqual(@as(u32, 3), r.hook.faults());
}

test "a copy or a flush that fails fails the change and pauses; a change past the end only fails" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    // The volume is full when the copy is written.
    r.sim.fault = .{ .at = r.sim.op_calls[@backingInt(sio.Op.write)] + 1, .op = .write, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(@as(usize, 0), r.store.inFlight());
    // A change failed in `before` gets no `done`: nothing is in flight.
    try testing.expect(!r.hook.in_flight);
    // Paused, every change fails until the helper lets the computer go on.
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, bs, bs));
    r.hook.unpause();
    try testing.expect(!r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 0, bs));
    try r.done(.write, 0, bs, true);

    // The flush fails.
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write_zeroes, 5 * bs, bs));
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(@as(u64, 3), r.hook.stats.failed);
    r.hook.unpause();

    // Past the disk's end: refused, nothing paused.
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.discard, 32 * bs, bs));
    try testing.expect(!r.hook.pausedByFault());
    // A change of nothing changes nothing.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 0, 0));
    try testing.expectEqual(@as(usize, 0), r.store.inFlight());
    try r.done(.discard, 0, 0, true);
}

/// What the observer said.
const Heard = struct {
    events: std.ArrayList(observer.Event) = .empty,

    fn sink(h: *Heard) observer.Sink {
        return .{ .ctx = h, .emit = emit };
    }

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const h: *Heard = @ptrCast(@alignCast(ctx));
        h.events.append(gpa, e) catch return;
    }

    fn deinit(h: *Heard) void {
        h.events.deinit(gpa);
    }

    fn gaps(h: *const Heard, reason: observer.GapReason) usize {
        var by_reason = std.EnumArray(observer.GapReason, usize).initFill(0);
        for (h.events.items) |e| switch (e) {
            .gap => |g| by_reason.getPtr(g.reason).* += 1,
            .fact => {},
            .commit => {},
        };
        return by_reason.get(reason);
    }

    /// The blocks the facts name, in order.
    fn blocks(h: *const Heard, out: *std.ArrayList(u64)) !void {
        for (h.events.items) |e| switch (e) {
            .fact => |f| for (f.fact.blocks()) |b| {
                var i: u64 = 0;
                while (i < b.len) : (i += 1) try out.append(gpa, b.start + i);
            },
            .gap => {},
            .commit => {},
        };
    }
};

const MemReader = struct {
    img: []const u8,

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        if (b >= self.img.len / bs) return error.Unreadable;
        out.* = self.img[@intCast(b * bs)..][0..bs].*;
    }

    fn reader(self: *MemReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

/// An observer on a filesystem of `blocks` blocks.
const Watch = struct {
    img: []u8,
    mr: MemReader,
    heard: Heard = .{},
    obs: observer.Observer,

    fn init(w: *Watch, blocks: u64) !void {
        w.img = try gpa.alloc(u8, blocks * bs);
        errdefer gpa.free(w.img);
        try image.format(w.img, true);
        w.mr = .{ .img = w.img };
        w.heard = .{};
        w.obs = try observer.Observer.init(gpa, w.mr.reader(), w.heard.sink(), 7, .{});
    }

    /// The guest writes `blocks` of `disk`, each on its own.
    fn land(w: *Watch, r: *Rig, disk: []const u8, blocks: []const u64) !void {
        for (blocks) |b| {
            const data = disk[@intCast(b * bs)..][0..bs];
            try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, b * bs, bs));
            @memcpy(w.img[@intCast(b * bs)..][0..bs], data);
            try r.land(b * bs, data, true);
        }
    }

    /// The blocks the facts name, in order: those that wait for a commit are said now.
    fn told(w: *Watch, out: *std.ArrayList(u64)) !void {
        w.obs.finishLoose();
        try w.heard.blocks(out);
    }

    fn deinit(w: *Watch) void {
        w.obs.deinit();
        w.heard.deinit();
        gpa.free(w.img);
    }
};

test "a write of more than a MiB reaches the observer in its pieces, each at its own blocks" {
    var r: Rig = undefined;
    try r.init(1024, true);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(1024);
    defer w.deinit();
    r.hook.observer = &w.obs;
    const first = image.first_data;
    const len = 384 * bs;
    const data = try gpa.alloc(u8, len);
    defer gpa.free(data);
    @memset(data, 0x61);
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, first * bs, len));
    try r.land(first * bs, data, true);
    try testing.expectEqual(@as(u64, 2), r.hook.stats.written_calls);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.told(&got);
    try testing.expectEqual(@as(usize, 384), got.items.len);
    for (got.items, 0..) |b, i| try testing.expectEqual(first + i, b);
    try testing.expectEqual(@as(usize, 0), w.heard.gaps(.partial_block));
    try testing.expect(!r.hook.in_flight);
}

test "a write that does not start or end on a block says each part as a gap, never as another block" {
    var r: Rig = undefined;
    try r.init(64, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    const at = image.first_data * bs + 100;
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, at, 2 * bs));
    try r.land(at, &@as([2 * bs]u8, @splat(0x62)), true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.told(&got);
    // The head of block 25 and the tail in block 27 are gaps; block 26 is read whole.
    try testing.expectEqualSlices(u64, &.{image.first_data + 1}, got.items);
    try testing.expectEqual(@as(usize, 2), w.heard.gaps(.partial_block));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.partial_block_gaps);
    // A write inside one block is a gap and nothing else.
    w.heard.events.clearRetainingCapacity();
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, at, 10));
    try r.land(at, "0123456789", true);
    try testing.expectEqual(@as(usize, 1), w.heard.events.items.len);
    try testing.expectEqual(@as(usize, 1), w.heard.gaps(.partial_block));
}

test "the filesystem starts where it starts on the disk: bytes before it are not its blocks" {
    var r: Rig = undefined;
    try r.init(80, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    r.hook.fs_offset = 16 * bs;
    // A write across the filesystem's start: its first block is the disk's own, the second the
    // filesystem's block 0.
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, 15 * bs, 2 * bs));
    try r.land(15 * bs, w.img[0 .. 2 * bs], true);
    try testing.expectEqual(@as(u64, bs), r.hook.stats.outside_fs);
    w.heard.events.clearRetainingCapacity();
    // Data at the filesystem's block 30 is the disk's block 46.
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, (16 + 30) * bs, bs));
    try r.land((16 + 30) * bs, &@as([bs]u8, @splat(3)), true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.told(&got);
    try testing.expectEqualSlices(u64, &.{30}, got.items);
}

test "a change that failed is a gap, and what was kept of where it went is not believed" {
    // The kernel's own write of a copy to the journal, of which half landed: with its bytes asked for, or
    // as zeroes.
    for ([_]krun.WriteKind{ .write, .write_zeroes, .discard }) |kind| {
        var r: Rig = undefined;
        try r.init(80, false);
        defer r.deinit();
        var w: Watch = undefined;
        try w.init(64);
        defer w.deinit();
        r.hook.observer = &w.obs;
        const logical = try gpa.dupe(u8, w.img);
        defer gpa.free(logical);
        const disk = try gpa.dupe(u8, w.img);
        defer gpa.free(disk);
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(gpa);
        var j: image.Journal = .{};
        // Its superblock and one transaction before.
        logical[46 * bs] = 1;
        try j.commit(logical, disk, &.{46}, &touched, gpa);
        try w.land(&r, disk, touched.items);
        touched.clearRetainingCapacity();
        try image.makeFile(logical, 11, 40, image.root_block, "a", "one");
        try j.commit(logical, disk, &.{ image.inodeBlock(11), image.root_block }, &touched, gpa);
        const copies = touched.items[0 .. touched.items.len - 1];
        try w.land(&r, disk, copies);
        w.heard.events.clearRetainingCapacity();
        const at = copies[copies.len - 1];
        _ = r.before(kind, at * bs, bs);
        @memset(w.img[@intCast(at * bs)..][0 .. bs / 2], 0);
        try r.done(kind, at * bs, bs, false);
        try testing.expectEqual(@as(usize, 1), w.heard.events.items.len);
        try testing.expectEqual(at, w.heard.events.items[0].gap.block);
        try testing.expectEqual(@as(u64, 1), r.hook.stats.failed_after);
        // Its commit block gives a transaction that the disk does not hold.
        try w.land(&r, disk, touched.items[touched.items.len - 1 ..]);
        for (w.heard.events.items) |e| try testing.expect(e != .fact);
        try testing.expect(w.heard.events.items.len > 1);
    }
}

test "zeros reach the observer only once they landed, and never from a change that failed" {
    var r: Rig = undefined;
    try r.init(5000, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    // `before` tells the observer nothing: the zeros have not landed.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write_zeroes, 30 * bs, 2 * bs));
    try testing.expectEqual(@as(usize, 0), w.heard.events.items.len);
    // It failed: the observer hears of no zeros, and that nobody knows what is there.
    try r.done(.write_zeroes, 30 * bs, 2 * bs, false);
    try testing.expectEqual(@as(usize, 1), w.heard.events.items.len);
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 30 * bs, 2 * bs));
    try r.done(.discard, 30 * bs, 2 * bs, false);
    try testing.expectEqual(@as(usize, 2), w.heard.events.items.len);
    try testing.expectEqual(@as(usize, 2), w.heard.gaps(.partial_block));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.failed_after);
    w.heard.events.clearRetainingCapacity();
    // It landed: two blocks of zeros.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write_zeroes, 30 * bs, 2 * bs));
    try r.done(.write_zeroes, 30 * bs, 2 * bs, true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.told(&got);
    try testing.expectEqualSlices(u64, &.{ 30, 31 }, got.items);
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 33 * bs + 7, bs));
    try r.done(.discard, 33 * bs + 7, bs, true);
    try testing.expectEqual(@as(usize, 2), w.heard.gaps(.partial_block));
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 0, bh.zeroes_read_max + bs));
    try r.done(.discard, 0, bh.zeroes_read_max + bs, true);
    try testing.expectEqual(@as(usize, 1), w.heard.gaps(.zeroes_unread));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.zeroes);
    try testing.expectEqual(@as(u64, 3), r.hook.stats.discards);
}

test "who tries the hook's lock has it only when nobody does, and gives it back as any other" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    r.hook.enter();
    try testing.expect(!r.hook.tryEnter());
    r.hook.leave();
    try testing.expect(r.hook.tryEnter());
    try testing.expect(!r.hook.tryEnter());
    r.hook.leave();
    try testing.expectEqual(@as(u32, 0), r.hook.callers.load(.acquire));
}

test "a discard of free blocks is told nobody, whatever its size, and of any other the zeros" {
    const blocks = bh.zeroes_read_max / bs + 512;
    var r: Rig = undefined;
    try r.init(blocks, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(blocks);
    defer w.deinit();
    r.hook.observer = &w.obs;
    const free = image.first_data + 8;
    for ([_]u64{ 2, bh.zeroes_read_max / bs + 1 }) |n| {
        try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, free * bs, n * bs));
        try r.done(.discard, free * bs, n * bs, true);
    }
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.told(&got);
    try testing.expectEqual(@as(usize, 0), w.heard.events.items.len);
    try testing.expectEqual(@as(u64, 2), r.hook.stats.free_discards);
    // The bitmap says that the root directory's block is held.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, image.root_block * bs, bs));
    try r.done(.discard, image.root_block * bs, bs, true);
    try testing.expectEqual(@as(usize, 1), w.heard.gaps(.metadata_outside_journal));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.free_discards);
}

/// A control thread asking for a moment while the disk's worker has a change in flight.
const Asker = struct {
    hook: *bh.Hook,
    id: u64,
    result: ?storage.delta.Error!void = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(a: *Asker) void {
        a.result = a.hook.takeMoment(a.id);
        a.finished.store(true, .release);
    }
};

test "a moment waits for the change in flight to be done, landed or failed, and no longer" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    var out: [delta.moments_max]u64 = undefined;
    const cases = [_]struct { kind: krun.WriteKind, ok: bool }{
        .{ .kind = .write_zeroes, .ok = true },
        .{ .kind = .discard, .ok = true },
        .{ .kind = .write, .ok = false },
        .{ .kind = .discard, .ok = false },
    };
    for (cases, 0..) |case, i| {
        const id: u64 = 2 + i;
        const at = (8 + i) * bs;
        try testing.expect(r.before(case.kind, at, bs) != krun.HookVerdict.fail);
        var asker: Asker = .{ .hook = &r.hook, .id = id };
        const t = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        // The worker has not said the change is done: the moment waits.
        var spins: usize = 0;
        while (spins < 50) : (spins += 1) {
            r.hook.mutex.lock();
            const waited = r.hook.stats.moments_waited;
            r.hook.mutex.unlock();
            if (waited == i + 1) break;
            std.Thread.yield() catch {};
            sys.sleepMs(1);
        }
        try testing.expect(!asker.finished.load(.acquire));
        try testing.expectEqual(@as(?u64, id - 1), r.store.openId());
        // It is done: the moment is made at once, with no other change needed.
        try r.done(case.kind, at, bs, case.ok);
        t.join();
        try testing.expect(asker.finished.load(.acquire));
        try (asker.result orelse return error.TestUnexpectedResult);
        try testing.expectEqual(@as(?u64, id), r.store.openId());
        try testing.expectEqualSlices(u64, &.{id}, try r.hook.flushDisk(&out));
    }
    // Nothing in flight: a moment is made at once.
    try r.hook.takeMoment(10);
    try testing.expectEqualSlices(u64, &.{10}, try r.hook.flushDisk(&out));
    try testing.expectEqual(@as(u64, 4), r.hook.stats.moments_waited);
    // A moment the store refuses says why.
    try testing.expectError(error.Stale, r.hook.takeMoment(10));
}

test "a flush of the disk that fails pauses the computer" {
    var r: Rig = undefined;
    try r.init(16, true);
    defer r.deinit();
    var out: [delta.moments_max]u64 = undefined;
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectError(error.NoSpace, r.hook.flushDisk(&out));
    try testing.expect(r.hook.pausedByFault());
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
}

/// libkrun's disk worker: lets the in-flight change end, then asks for the next one and notes
/// which checkpoint was open when `before` let it through.
const NextWrite = struct {
    r: *Rig,
    open_at_before: ?u64 = null,

    fn run(w: *NextWrite) void {
        const done = w.r.bh_.done orelse return;
        done(w.r.bh_.ctx, .write, 8 * bs, bs, true);
        _ = w.r.before(.write, 9 * bs, bs);
        w.open_at_before = w.r.store.openId();
        done(w.r.bh_.ctx, .write, 9 * bs, bs, true);
    }
};

test "a moment waiting for the change in flight comes before the guest's next change" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 8 * bs, bs));
    var asker: Asker = .{ .hook = &r.hook, .id = 2 };
    const t = try std.Thread.spawn(.{}, Asker.run, .{&asker});
    // Until the moment is registered as waiting.
    var waited: u64 = 0;
    var spins: usize = 0;
    while (waited == 0 and spins < 5000) : (spins += 1) {
        r.hook.mutex.lock();
        waited = r.hook.stats.moments_waited;
        r.hook.mutex.unlock();
        if (waited == 0) sys.sleepMs(1);
    }
    try testing.expectEqual(@as(u64, 1), waited);
    // The worker ends its change and at once asks for the next: the moment is made between.
    var worker: NextWrite = .{ .r = &r };
    const w = try std.Thread.spawn(.{}, NextWrite.run, .{&worker});
    t.join();
    w.join();
    try (asker.result orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?u64, 2), worker.open_at_before);
    try testing.expect(!r.hook.in_flight);
}

/// A guest that writes without a pause, on the disk's worker, until told to stop.
const Writer = struct {
    r: *Rig,
    stop: std.atomic.Value(bool) = .init(false),
    writes: u64 = 0,

    fn run(w: *Writer) void {
        const done = w.r.bh_.done orelse return;
        while (!w.stop.load(.acquire)) {
            const at = (w.writes % 16) * bs;
            switch (w.r.before(.write, at, bs)) {
                .fail => return,
                .proceed, .capture, .drop_discard => {},
            }
            done(w.r.bh_.ctx, .write, at, bs, true);
            w.writes += 1;
        }
    }
};

test "a guest writing without a pause never keeps a moment waiting" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    var writer: Writer = .{ .r = &r };
    const t = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var out: [delta.moments_max]u64 = undefined;
    var id: u64 = 2;
    while (id < 40) : (id += 1) {
        try r.hook.takeMoment(id);
        try testing.expectEqualSlices(u64, &.{id}, try r.hook.flushDisk(&out));
    }
    writer.stop.store(true, .release);
    t.join();
    try testing.expectEqual(@as(?u64, 39), r.store.openId());
    try testing.expect(!r.hook.pausedByFault());
}

/// The folder's calls passed on, with the disk's worker held at flushes of the test's choice until
/// a control thread asked for the hook, and what was copied by the time each came in noted.
const Held = struct {
    const Ask = struct {
        /// The flush, counted from the change's first.
        at: u64,
        /// A checkpoint's moment, or, as a fork or a flush of the disk, the hook for itself.
        what: enum { moment, turn } = .moment,
    };
    const asks_max = 6;

    r: *Rig,
    under: sio.StorageIo,
    vtable: sio.StorageIo.VTable,
    asks: []const Ask,
    askers: [asks_max]Asker = undefined,
    threads: [asks_max]std.Thread = undefined,
    asked: usize = 0,
    /// Calls the hook has, the one asked for among them, once it is asked for.
    expect_callers: u32 = 1,
    moments: usize = 0,
    flushes: u64 = 0,
    copies_at_ask: [asks_max]u64 = @splat(0),
    copies_as_let_in: [asks_max]u64 = @splat(0),

    fn init(h: *Held, r: *Rig, asks: []const Ask) void {
        h.* = .{ .r = r, .under = r.store.s, .vtable = r.store.s.vtable.*, .asks = asks };
        h.vtable.fullsync = fullsync;
        h.vtable.create = create;
        current = h;
        r.store.s.vtable = &h.vtable;
    }

    fn deinit(h: *Held) void {
        h.r.store.s = h.under;
        current = null;
    }

    /// Waits for each control thread; every moment asked for was made.
    fn join(h: *Held) !void {
        for (0..h.asked) |i| {
            h.threads[i].join();
            switch (h.asks[i].what) {
                .moment => try (h.askers[i].result orelse return error.TestUnexpectedResult),
                .turn => {},
            }
        }
    }

    var current: ?*Held = null;

    fn turn(h: *Held, i: usize) void {
        h.r.hook.enter();
        defer h.r.hook.leave();
        h.copies_as_let_in[i] = h.r.store.copies;
    }

    fn fullsync(ptr: *anyopaque, handle: sio.Handle) sio.Error!void {
        const h = current orelse return error.Failed;
        if (h.asked < h.asks.len and h.flushes == h.asks[h.asked].at) {
            const i = h.asked;
            h.copies_at_ask[i] = h.r.store.copies;
            h.asked += 1;
            h.threads[i] = (switch (h.asks[i].what) {
                .moment => blk: {
                    h.moments += 1;
                    h.askers[i] = .{ .hook = &h.r.hook, .id = 1 + h.moments };
                    break :blk std.Thread.spawn(.{}, Asker.run, .{&h.askers[i]});
                },
                .turn => std.Thread.spawn(.{}, turn, .{ h, i }),
            }) catch return error.Failed;
            h.r.awaitCallers(h.expect_callers) catch return error.Failed;
        }
        h.flushes += 1;
        return h.under.vtable.fullsync(ptr, handle);
    }

    fn create(ptr: *anyopaque, name: []const u8, exclusive: bool) sio.Error!sio.Handle {
        const h = current orelse return error.Failed;
        if (std.mem.endsWith(u8, name, ".data")) {
            for (h.asks[0..h.asked], h.askers[0..h.asked], 0..) |ask, asker, i| switch (ask.what) {
                .moment => {
                    var nb: [sio.name_max]u8 = undefined;
                    if (std.mem.eql(u8, name, chain.data_name(&nb, asker.id))) h.copies_as_let_in[i] = h.r.store.copies;
                },
                .turn => {},
            };
        }
        return h.under.vtable.create(ptr, name, exclusive);
    }
};

/// The guest changes the whole of its disk, which reads as zeros after, on the drive.
fn changeAll(r: *Rig, kind: krun.WriteKind, blocks: u64) !void {
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(kind, 0, blocks * bs));
    try testing.expect(r.hook.in_flight);
    const s = r.sim.storage();
    const h = try s.open(chain.disk_name);
    try s.punch(h, 0, blocks * bs);
    try s.fullsync(h);
    s.close(h);
    try r.done(kind, 0, blocks * bs, true);
}

test "a moment asked for while a change of the whole disk is copied is made after the batch under way, and holds the disk before the change" {
    const batches = 40;
    const blocks = batches * batch_cap;
    // Asked for in the first batch, in the last one, and in the middle; then, once the copies had
    // started over, the hook's turn, past where they would have ended without.
    const cases = [_][]const Held.Ask{
        &.{.{ .at = 0 }},
        &.{.{ .at = 2 * batches - 1 }},
        &.{ .{ .at = batches }, .{ .at = 2 * batches + 10, .what = .turn } },
    };
    for ([_]krun.WriteKind{ .write, .write_zeroes, .discard }) |kind| {
        for (cases) |asks| {
            var r: Rig = undefined;
            try r.init(blocks, true);
            defer r.deinit();
            const old = try gpa.dupe(u8, r.disk());
            defer gpa.free(old);
            var held: Held = undefined;
            held.init(&r, asks);
            defer held.deinit();
            try changeAll(&r, kind, blocks);
            try testing.expectEqual(asks.len, held.asked);
            try held.join();
            // Each came before the next batch: at most what was copied when it was asked for.
            try testing.expectEqualSlices(u64, held.copies_at_ask[0..asks.len], held.copies_as_let_in[0..asks.len]);
            // Both checkpoints hold the disk as it was, whole, after a power cut too.
            r.sim.crashAs(.lose_all);
            r.sim.restart();
            for ([_]u64{ 1, 2 }) |id| {
                const got = try chain.readImage(gpa, r.sim.storage(), id, blocks, false);
                defer gpa.free(got);
                try testing.expectEqualSlices(u8, old, got);
            }
        }
    }
}

test "a change that started over for a checkpoint goes through, however many are asked for: it is copied twice, and one checkpoint keeps a copy to spare" {
    const batches = 8;
    const blocks = batches * batch_cap;
    var r: Rig = undefined;
    try r.init(blocks, true);
    defer r.deinit();
    const old = try gpa.dupe(u8, r.disk());
    defer gpa.free(old);
    // A checkpoint each time the copy reaches its last batch, six times.
    var asks: [Held.asks_max]Held.Ask = undefined;
    for (&asks, 1..) |*a, n| a.* = .{ .at = n * 2 * batches - 1 };
    var held: Held = undefined;
    held.init(&r, &asks);
    defer held.deinit();
    try changeAll(&r, .discard, blocks);
    try held.join();
    try testing.expectEqual(@as(u64, 2 * blocks), r.store.copies);
    // The first came in at once. The second waited for the change, and holds the disk after it.
    try testing.expectEqual(@as(usize, 2), held.asked);
    try testing.expectEqual(held.copies_at_ask[0], held.copies_as_let_in[0]);
    try testing.expectEqual(@as(?u64, 3), r.store.openId());
    const zeros = try gpa.alloc(u8, old.len);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    for ([_][]const u8{ old, old, zeros }, 1..) |want, id| {
        const got = try chain.readImage(gpa, r.sim.storage(), id, blocks, false);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }
}

/// A checkpoint asked for during the second copy of a change, and given up in the middle of it.
const GivenUp = struct {
    hook: *bh.Hook,
    wanted: std.atomic.Value(bool) = .init(true),
    made: ?bool = null,

    fn isWanted(g: *GivenUp) bool {
        return g.wanted.load(.acquire);
    }

    fn run(g: *GivenUp) void {
        g.made = g.hook.takeMomentIf(3, g, isWanted) catch null;
    }

    var under: sio.StorageIo = undefined;
    var rig: *Rig = undefined;
    var self: *GivenUp = undefined;
    var thread: ?std.Thread = null;
    var flushes: u64 = 0;
    var left_after: ?u64 = null;

    fn fullsync(ptr: *anyopaque, handle: sio.Handle) sio.Error!void {
        const at = flushes;
        flushes += 1;
        if (at == ask_at) {
            thread = std.Thread.spawn(.{}, run, .{self}) catch return error.Failed;
            rig.awaitCallers(1) catch return error.Failed;
        } else if (at == give_up_at) {
            self.wanted.store(false, .release);
            rig.hook.nudge();
        } else if (at > give_up_at and left_after == null and rig.hook.callers.load(.acquire) == 0) {
            left_after = at;
        }
        return under.vtable.fullsync(ptr, handle);
    }

    // Two flushes a batch: the first copy ends after flushes 0 and 1, and the second goes from
    // flush 2 to 17.
    const ask_at = 4;
    const give_up_at = 8;
};

test "a checkpoint given up while it waits for a change that goes through leaves at the next batch, and none is made of it" {
    const batches = 8;
    const blocks = batches * batch_cap;
    var r: Rig = undefined;
    try r.init(blocks, true);
    defer r.deinit();
    var g: GivenUp = .{ .hook = &r.hook };
    GivenUp.under = r.store.s;
    GivenUp.rig = &r;
    GivenUp.self = &g;
    GivenUp.thread = null;
    GivenUp.flushes = 0;
    GivenUp.left_after = null;
    var held: Held = undefined;
    held.init(&r, &.{.{ .at = 0 }});
    defer held.deinit();
    // Over the folder that asks for the first checkpoint, in the first batch.
    var vtable = r.store.s.vtable.*;
    vtable.fullsync = GivenUp.fullsync;
    GivenUp.under = r.store.s;
    r.store.s.vtable = &vtable;
    try changeAll(&r, .discard, blocks);
    r.store.s = GivenUp.under;
    try held.join();
    (GivenUp.thread orelse return error.TestUnexpectedResult).join();
    try testing.expectEqual(@as(?bool, false), g.made);
    // The rest of the batch under way, two flushes at most, and no more.
    try testing.expect((GivenUp.left_after orelse return error.TestUnexpectedResult) <= GivenUp.give_up_at + 2);
    try testing.expectEqual(@as(?u64, 2), r.store.openId());
    try testing.expectEqual(@as(u32, 0), r.hook.parked);
}

/// The folder's calls passed on for the random histories: a moment is asked for at a flush drawn
/// beforehand, and later the hook's turn, as a fork asks for it; the disk is kept as each moment
/// found it, and what was copied as each was asked for and came in.
const Drawn = struct {
    r: *Rig,
    under: sio.StorageIo,
    vtable: sio.StorageIo.VTable,
    asker: Asker,
    thread: ?std.Thread = null,
    /// The flush of the change under way at which the moment is asked for; null for none.
    ask_at: ?u64 = null,
    /// The flush at which the turn is asked for, in a later batch than the moment's.
    turn_at: ?u64 = null,
    turn_thread: ?std.Thread = null,
    asked_copies: [2]u64 = undefined,
    let_in_copies: [2]u64 = undefined,
    flushes: u64 = 0,
    snaps: std.ArrayList([]u8) = .empty,
    half: bool = false,

    var current: ?*Drawn = null;

    fn init(d: *Drawn, r: *Rig) void {
        d.* = .{ .r = r, .under = r.store.s, .vtable = r.store.s.vtable.*, .asker = .{ .hook = &r.hook, .id = 1 } };
        d.vtable.fullsync = fullsync;
        d.vtable.create = create;
        current = d;
        r.store.s.vtable = &d.vtable;
    }

    fn deinit(d: *Drawn) void {
        d.r.store.s = d.under;
        current = null;
        for (d.snaps.items) |snap| gpa.free(snap);
        d.snaps.deinit(gpa);
    }

    fn turn(d: *Drawn) void {
        d.r.hook.enter();
        defer d.r.hook.leave();
        d.let_in_copies[1] = d.r.store.copies;
    }

    fn fullsync(ptr: *anyopaque, handle: sio.Handle) sio.Error!void {
        const d = current orelse return error.Failed;
        if (d.turn_at == d.flushes) {
            d.turn_at = null;
            d.asked_copies[1] = d.r.store.copies;
            d.turn_thread = std.Thread.spawn(.{}, turn, .{d}) catch return error.Failed;
            d.r.awaitCallers(1) catch return error.Failed;
        }
        if (d.ask_at == d.flushes) {
            d.ask_at = null;
            d.asked_copies[0] = d.r.store.copies;
            d.thread = std.Thread.spawn(.{}, Asker.run, .{&d.asker}) catch return error.Failed;
            d.r.awaitCallers(1) catch return error.Failed;
        }
        d.flushes += 1;
        return d.under.vtable.fullsync(ptr, handle);
    }

    fn create(ptr: *anyopaque, name: []const u8, exclusive: bool) sio.Error!sio.Handle {
        const d = current orelse return error.Failed;
        if (std.mem.endsWith(u8, name, ".data")) {
            d.half = d.half or d.r.hook.in_flight;
            d.let_in_copies[0] = d.r.store.copies;
            const snap = gpa.dupe(u8, d.r.disk()) catch return error.Failed;
            d.snaps.append(gpa, snap) catch return error.Failed;
        }
        return d.under.vtable.create(ptr, name, exclusive);
    }
};

test "random changes of any length, moments asked for in the middle of their copies and full volumes: every checkpoint holds the disk as its moment found it" {
    const blocks = 6 * batch_cap;
    var longest_run: u64 = 0;
    var made: usize = 0;
    var faults: usize = 0;
    var turns: usize = 0;
    for (0..64) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rand = prng.random();
        var r: Rig = undefined;
        try r.init(blocks, false);
        defer r.deinit();
        var d: Drawn = undefined;
        d.init(&r);
        defer d.deinit();
        const s = r.sim.storage();
        for (0..12) |step| {
            const kind = rand.enumValue(krun.WriteKind);
            const offset = rand.uintLessThan(u64, blocks * bs / 512) * 512;
            const len = @min(blocks * bs - offset, (1 + rand.uintLessThan(u64, blocks * 8)) * 512);
            longest_run = @max(longest_run, len / bs);
            d.flushes = 0;
            d.thread = null;
            d.asker = .{ .hook = &r.hook, .id = d.snaps.items.len + 1 };
            const open_before = d.snaps.items.len;
            d.ask_at = if (rand.boolean()) rand.uintLessThan(u64, 8) else null;
            d.turn_thread = null;
            d.turn_at = if (rand.boolean()) (if (d.ask_at) |a| a + 2 else 0) + rand.uintLessThan(u64, 8) else null;
            const full = open_before > 0 and rand.uintLessThan(u8, 6) == 0;
            if (full) r.sim.fault = .{ .at = r.fullsyncs() + 1 + rand.uintLessThan(u64, 4), .op = .fullsync, .effect = .no_space };
            if (r.before(kind, offset, len) == .fail) {
                try testing.expect(full and r.hook.pausedByFault());
                faults += 1;
                r.hook.unpause();
            } else {
                const bytes = try gpa.alloc(u8, @intCast(len));
                defer gpa.free(bytes);
                @memset(bytes, if (kind == .write) @intCast(100 + step) else 0);
                const h = try s.open(chain.disk_name);
                defer s.close(h);
                try s.pwrite(h, bytes, offset);
                try r.done(kind, offset, len, true);
            }
            r.sim.fault = null;
            // Each came in after the batch under way when it was asked for, a copy that started
            // over for the moment being copied in steps as the first was.
            if (d.thread) |t| {
                t.join();
                try testing.expectEqual(d.asked_copies[0], d.let_in_copies[0]);
            }
            if (d.turn_thread) |t| {
                t.join();
                try testing.expectEqual(d.asked_copies[1], d.let_in_copies[1]);
                turns += @intFromBool(d.thread != null);
            }
            // No copy to make, and so no flush at which to ask: a moment between two changes.
            if (d.thread == null and rand.boolean()) try r.hook.takeMoment(d.snaps.items.len + 1);
            if (d.snaps.items.len > open_before + 1) made += 1;
            made += d.snaps.items.len - open_before;
            for (d.snaps.items, 1..) |snap, id| {
                const got = try chain.readImage(gpa, s, id, blocks, false);
                defer gpa.free(got);
                try testing.expectEqualSlices(u8, snap, got);
            }
        }
        try testing.expect(!d.half);
        // A power cut that keeps every change and no copy that was not flushed.
        const h = try s.open(chain.disk_name);
        try s.fullsync(h);
        s.close(h);
        r.sim.crashAs(.lose_all);
        r.sim.restart();
        for (d.snaps.items, 1..) |snap, id| {
            const got = try chain.readImage(gpa, s, id, blocks, false);
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, snap, got);
        }
    }
    // The histories met what they are for.
    try testing.expect(longest_run > 4 * batch_cap and made > 100 and faults > 5 and turns > 10);
}

test "a computer that goes on is not paused for the fault it was resumed from, and is for the next one" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
    try testing.expect(r.hook.pausedByFault());
    // A change the guest had asked for before it was paused is refused, and says the same fault.
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, bs, bs));
    try testing.expect(r.hook.pausedByFault());
    {
        // Resumed while the worker is in the middle of a change: nothing waits for it.
        r.hook.mutex.lock();
        defer r.hook.mutex.unlock();
        r.hook.unpause();
        try testing.expect(!r.hook.pausedByFault());
    }
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 0, bs));
    try r.done(.write, 0, bs, true);
    try testing.expect(!r.hook.pausedByFault());
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 8 * bs, bs));
    try testing.expect(r.hook.pausedByFault());
}

/// A disk whose reads wait until they are let go, as a slow drive's do, but those of the thread
/// that writes, `writer`: the observer looks at the disk itself as a commit lands.
const SlowDisk = struct {
    mr: MemReader,
    writer: std.Thread.Id,
    mutex: sys.Mutex = .{},
    moved: sys.Cond = .{},
    slow: bool = false,
    waiting: bool = false,

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const d: *SlowDisk = @ptrCast(@alignCast(ctx));
        if (std.Thread.getCurrentId() != d.writer) {
            d.mutex.lock();
            defer d.mutex.unlock();
            d.waiting = d.slow;
            d.moved.broadcast();
            while (d.slow) d.moved.wait(&d.mutex);
            d.waiting = false;
        }
        return d.mr.reader().get(b, out);
    }

    fn set(d: *SlowDisk, slow: bool) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        d.slow = slow;
        d.moved.broadcast();
    }

    fn untilWaiting(d: *SlowDisk) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        while (!d.waiting) d.moved.wait(&d.mutex);
    }
};

/// The thread that reads the disk's names, as the helper runs it.
const NamesThread = struct {
    hook: *bh.Hook,
    obs: *observer.Observer,
    stop: std.atomic.Value(bool) = .init(false),
    failed: bool = false,

    fn run(t: *NamesThread) void {
        var reader = observer.NameReader.init(gpa, t.obs, t.hook.guard()) catch {
            t.failed = true;
            return;
        };
        defer reader.deinit();
        while (!t.stop.load(.acquire)) {
            while (reader.step()) {}
            t.hook.waitNames(&t.stop);
        }
    }
};

test "the guest's writes land while the names of a slow disk are read, and each has its path after" {
    var r: Rig = undefined;
    try r.init(64, false);
    defer r.deinit();
    var heard: Heard = .{};
    defer heard.deinit();
    const img = try gpa.alloc(u8, 64 * bs);
    defer gpa.free(img);
    try image.format(img, true);
    // The base disk holds /home/f1.
    try image.makeDir(img, 12, 40, image.root_ino, image.root_block, "home");
    try image.makeFile(img, 13, 41, 40, "f1", "one");
    const logical = try gpa.dupe(u8, img);
    defer gpa.free(logical);
    // What the observer reads: each block lands there as it is told.
    const seen = try gpa.dupe(u8, img);
    defer gpa.free(seen);
    var disk: SlowDisk = .{ .mr = .{ .img = seen }, .writer = std.Thread.getCurrentId() };
    defer disk.moved.deinit();
    var obs = try observer.Observer.init(gpa, .{ .ctx = &disk, .read = SlowDisk.read }, heard.sink(), 7, .{});
    defer obs.deinit();
    r.hook.observer = &obs;
    var names: NamesThread = .{ .hook = &r.hook, .obs = &obs };
    disk.set(true);
    const t = try std.Thread.spawn(.{}, NamesThread.run, .{&names});
    disk.untilWaiting();
    // The names are being read, and the drive does not answer: the guest's file is written.
    try image.makeFile(logical, 14, 42, 40, "f2", "two");
    image.writeInode(logical, 12, 0x41ED, bs, 2, 40, 1, 1);
    logical[image.inodeBlock(12) * bs + 11 * image.inode_size + 16] = 9;
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, img, &.{ image.inodeBlock(12), 40 }, &touched, gpa);
    for (touched.items) |b| {
        try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, b * bs, bs));
        const at: usize = @intCast(b * bs);
        @memcpy(seen[at..][0..bs], img[at..][0..bs]);
        try r.land(b * bs, seen[at..][0..bs], true);
    }
    disk.set(false);
    var buf: [observer.path_max]u8 = undefined;
    for (0..5000) |_| {
        r.hook.mutex.lock();
        const wait = obs.namesWait();
        r.hook.mutex.unlock();
        if (!wait) break;
        sys.sleepMs(1);
    }
    r.hook.mutex.lock();
    try testing.expectEqualStrings("/home/f1", obs.path(13, &buf));
    try testing.expectEqualStrings("/home/f2", obs.path(14, &buf));
    r.hook.mutex.unlock();
    names.stop.store(true, .release);
    r.hook.wakeNames();
    t.join();
    try testing.expect(!names.failed);
    try testing.expectEqual(@as(usize, 0), heard.gaps(.table_full));
}

test "a disk with no room and another failure are told apart, each until the computer goes on" {
    var r: Rig = undefined;
    try r.init(64, true);
    defer r.deinit();
    const Why = bh.Hook.Why;
    try testing.expectEqual(null, r.hook.faultWhy());
    r.sim.fault = .{ .at = r.sim.op_calls[@backingInt(sio.Op.write)] + 1, .op = .write, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
    // Another met while it stands is not a second one, and takes nothing back of the first.
    r.hook.fault(false);
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
    // The next, once the computer went on, is of its own kind.
    r.hook.beginResume();
    r.hook.unpause();
    try testing.expectEqual(null, r.hook.faultWhy());
    r.hook.fault(false);
    try testing.expectEqual(Why.failed, r.hook.faultWhy());
    // So is one met before a resume is answered, whatever the resume was from.
    r.hook.beginResume();
    r.hook.fault(true);
    r.hook.unpause();
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
    r.hook.beginResume();
    r.hook.fault(false);
    r.hook.unpause();
    try testing.expectEqual(Why.failed, r.hook.faultWhy());
    // A disk that runs out of room while the computer is paused for another failure says so.
    r.hook.fault(true);
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
    // A resume refused, though a change came meanwhile, leaves it paused for what it was.
    r.hook.beginResume();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 2 * bs, bs));
    try r.done(.write, 2 * bs, bs, true);
    try testing.expectEqual(null, r.hook.faultWhy());
    r.hook.stayPaused();
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
    r.hook.unpause();
    // A flush of the disk that fails says the same as a copy.
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    var taken: [delta.moments_max]u64 = undefined;
    try testing.expectError(error.NoSpace, r.hook.flushDisk(&taken));
    try testing.expectEqual(Why.no_space, r.hook.faultWhy());
}
