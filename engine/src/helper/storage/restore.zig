//! A restore (`restore-to-a-checkpoint`, `PreRestoreSaveHolds`, `RestoreExact`,
//! `NoBootOnHalfRestore`, `RNoSpace`, `RNoSpaceLate`, `RRecover`).
//!
//! With the computer stopped, the engine first takes the save, `before_restore`, as an ordinary
//! checkpoint: a moment and a flush of `disk.raw`. Then `run`:
//!
//! 1. clones the target's segment disk to `restore.tmp` and lays the target's deltas over it;
//! 2. flushes `restore.tmp` and the folder, and has `journal.place` speak for the target's log
//!    (`journal_place.zig`);
//! 3. writes `restore.marker`, which names the save, and flushes it and the folder: the commit;
//! 4. renames `disk.raw` to `base-SAVE.raw` and flushes the folder, renames `restore.tmp` to
//!    `disk.raw` and flushes the folder, then removes the marker.
//!
//! The old disk becomes the base that ends its segment: every checkpoint up to the save still
//! reads from it and its deltas. The store opens no delta in the new segment until the next
//! moment, since no checkpoint is newer than the restored disk.
//!
//! Anything that fails before the commit removes `restore.tmp` and the marker, and the saved
//! disk stays live. After a crash, `recover` reads the marker: whole, it is flushed again and the
//! swap is finished, once; missing or torn, the restore never happened and its file is removed.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const crc = @import("crc.zig");
const delta = @import("delta.zig");
const journal_place = @import("journal_place.zig");

const StorageIo = io_mod.StorageIo;

pub const Error = delta.Error || error{
    /// The save is not the store's newest taken checkpoint.
    NoSave,
    /// The restore committed and its swap stopped part way: `finish` ends it, and the computer
    /// does not start before.
    Unfinished,
};

const marker_magic: u32 = 0x5253_5452; // "RTSR"
const marker_size = 16;

fn encodeMarker(save: u64) [marker_size]u8 {
    var m: [marker_size]u8 = undefined;
    std.mem.writeInt(u32, m[0..4], marker_magic, .little);
    std.mem.writeInt(u64, m[4..12], save, .little);
    std.mem.writeInt(u32, m[12..16], crc.of(m[0..12]), .little);
    return m;
}

fn decodeMarker(m: *const [marker_size]u8) ?u64 {
    if (std.mem.readInt(u32, m[0..4], .little) != marker_magic) return null;
    if (std.mem.readInt(u32, m[12..16], .little) != crc.of(m[0..12])) return null;
    return std.mem.readInt(u64, m[4..12], .little);
}

/// Restores checkpoint `target`, `save` being the checkpoint the engine just took of the
/// stopped computer.
pub fn run(store: *delta.Store, target: u64, save: u64) Error!void {
    const s = store.s;
    if (store.inFlight() != 0) return error.Running;
    if (store.openId() != save or store.moment_count != 0 or target > save) return error.NoSave;
    try store.flushBatch();
    // A committed restore left unfinished is ended first, never written over by another.
    if (try markedSave(s) != null) return error.Unfinished;
    // The base this restore keeps must fit in the folder, as every base after it.
    if ((try chain_mod.Chain.load(s)).base_count >= chain_mod.bases_max) return error.TooMany;
    try s.unlinkIfThere(chain_mod.restore_marker);
    try s.unlinkIfThere(chain_mod.restore_tmp);
    prepare(store, target, save) catch |err| {
        abandon(s) catch |e| return e;
        return err;
    };
    const live = commit(s, save) catch |err| switch (err) {
        error.Crashed => return err,
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => return error.Unfinished,
    };
    if (!live) return error.Damaged;
    reopen(store) catch |err| switch (err) {
        error.Crashed => return err,
        else => return error.Unfinished,
    };
}

/// How a restore asked of `swap` stands when it is not said to have failed.
pub const Swapped = enum {
    /// The restored disk is live.
    ran,
    /// The restore committed, or may have, and its swap was not seen to end: what opens the folder
    /// next ends it, or removes it (`recover`).
    unsure,
};

/// Restores checkpoint `target` as `run` does, and ends one that stopped part way. An error says
/// that the disk is the one `save` was taken of, now and after any `recover`.
pub fn swap(store: *delta.Store, target: u64, save: u64) Error!Swapped {
    run(store, target, save) catch |err| {
        switch (err) {
            error.Unfinished => finish(store) catch |e| switch (e) {
                error.Crashed => return e,
                // The folder says below how far it came.
                else => {},
            },
            error.Crashed => return err,
            else => {},
        }
        // A marker that could be neither flushed nor removed is whole all the same, and commits the
        // restore once the folder is opened: what is there says what happened, not the error.
        const marked = markedSave(store.s) catch return .unsure;
        if (marked == save) return .unsure;
        const away = swapped(store.s, save) catch return .unsure;
        return if (away) .ran else err;
    };
    return .ran;
}

/// Whether the disk that the restore with save `save` replaced is put away: its swap began.
fn swapped(s: StorageIo, save: u64) io_mod.Error!bool {
    var nb: [io_mod.name_max]u8 = undefined;
    return s.exists(chain_mod.base_name(&nb, save));
}

/// Ends a restore that committed and stopped part way, as a start does.
pub fn finish(store: *delta.Store) Error!void {
    if (try recover(store.s) == null) try store.s.syncDir();
    try reopen(store);
}

/// The live disk is a new file, and its segment has no delta yet. The file open before is closed
/// once the new one is open: the store holds an open disk at every moment, and closes each once.
fn reopen(store: *delta.Store) Error!void {
    store.closeOpen();
    const disk = try store.s.open(chain_mod.disk_name);
    store.s.close(store.disk);
    store.disk = disk;
}

/// Steps 1 to 3: everything up to the commit.
fn prepare(store: *delta.Store, target: u64, save: u64) Error!void {
    const s = store.s;
    const chain = try chain_mod.Chain.load(s);
    const src = chain.sourceOf(target);
    var nb: [io_mod.name_max]u8 = undefined;
    try s.clone(if (src.base) |b| chain_mod.base_name(&nb, b) else chain_mod.disk_name, chain_mod.restore_tmp);
    const out = try s.open(chain_mod.restore_tmp);
    defer s.close(out);
    try chain_mod.applyToFile(store.gpa, s, src.deltas, store.disk_blocks, out, store.planted.skip_crc);
    try s.fullsync(out);
    try s.syncDir();
    try journal_place.restoring(s, target);
    const m = try s.create(chain_mod.restore_marker, true);
    defer s.close(m);
    try mark(s, m, save);
}

/// Names `save` in the marker `m`, and flushes it and the folder: a power cut keeps it from here on.
fn mark(s: StorageIo, m: io_mod.Handle, save: u64) io_mod.Error!void {
    try s.pwrite(m, &encodeMarker(save), 0);
    try s.fullsync(m);
    try s.syncDir();
}

/// Removes what a restore that did not commit left.
fn abandon(s: StorageIo) io_mod.Error!void {
    try s.unlinkIfThere(chain_mod.restore_marker);
    try s.unlinkIfThere(chain_mod.restore_tmp);
    try s.syncDir();
}

/// Step 4, from wherever a crash left it. Returns whether the restored disk is live. With
/// neither `restore.tmp` nor the base, the marker is not the restore's: the old disk was never
/// moved, and the restore is abandoned.
fn commit(s: StorageIo, save: u64) io_mod.Error!bool {
    var nb: [io_mod.name_max]u8 = undefined;
    const base = chain_mod.base_name(&nb, save);
    const tmp = try s.exists(chain_mod.restore_tmp);
    const moved = try s.exists(base);
    if (!tmp and !moved) {
        try abandon(s);
        return false;
    }
    if (tmp) {
        if (!moved) {
            try s.rename(chain_mod.disk_name, base);
            try s.syncDir();
        }
        try s.rename(chain_mod.restore_tmp, chain_mod.disk_name);
        try s.syncDir();
    } else {
        try s.syncDir();
    }
    try s.unlink(chain_mod.restore_marker);
    try s.syncDir();
    return true;
}

/// After a start or a crash, before the store opens: finishes a committed restore, or removes
/// one that did not commit. Returns the save of a restore it finished.
pub fn recover(s: StorageIo) io_mod.Error!?u64 {
    if (try markedSave(s)) |id| {
        // Reads see a marker whose flush never ran, or failed. Lost to a power cut while the swap has
        // the disk away, it would leave no disk: it is written and flushed again before the swap.
        // Once `restore.tmp` is gone, both renames have completed and rewriting the marker is unneeded.
        if (try s.exists(chain_mod.restore_tmp)) {
            const m = try s.open(chain_mod.restore_marker);
            defer s.close(m);
            try mark(s, m, id);
        }
        if (try commit(s, id)) return id;
        return null;
    }
    if ((try s.exists(chain_mod.restore_marker)) or (try s.exists(chain_mod.restore_tmp))) try abandon(s);
    return null;
}

/// Whether the restore with save `save` finished its swap: the engine's question after a start
/// that found no marker, since a restore that finished removed its own.
pub fn finished(s: StorageIo, save: u64) io_mod.Error!bool {
    if (try markedSave(s) != null) return false;
    return swapped(s, save);
}

/// The save a whole marker names, or null when there is none or it is torn.
fn markedSave(s: StorageIo) io_mod.Error!?u64 {
    const m = s.open(chain_mod.restore_marker) catch |err| switch (err) {
        error.NotFound => return null,
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(m);
    var bytes: [marker_size]u8 = @splat(0);
    if (try s.pread(m, &bytes, 0) != marker_size) return null;
    return decodeMarker(&bytes);
}

const testing = std.testing;

test "a restore lays the checkpoint over the disk and keeps the save" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const bs = index.block_size;
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    _ = try store.submit(1, .write, 0, bs);
    try store.flushBatch();
    try store.land(1, &@as([bs]u8, @splat(0xA1)));
    try store.moment(2);
    _ = try store.flushDisk();
    const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(two);
    try run(&store, 1, 2);
    try testing.expectEqualSlices(u8, one, sim.contents(chain_mod.disk_name).?);
    const saved = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
    defer testing.allocator.free(saved);
    try testing.expectEqualSlices(u8, two, saved);
    const back = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, one, back);
    // Writes after the restore copy nothing until the next moment.
    try testing.expectEqual(delta.State.released, try store.submit(3, .write, 0, bs));
    store.forget(3);
    try testing.expectError(error.Stale, store.moment(2));
    try store.moment(3);
}

test "a crash at every call of a restore leaves the save or the target, never half" {
    const bs = index.block_size;
    var call: u64 = 1;
    while (call < 200) : (call += 1) {
        var sim = io_mod.SimStorageIo.init(testing.allocator, call);
        defer sim.deinit();
        try delta.testDisk(&sim, 4);
        try sim.writeDurable(chain_mod.journal_place, "32+16 since 1\n");
        var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
        try store.moment(1);
        _ = try store.flushDisk();
        const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(one);
        _ = try store.submit(1, .write, 0, bs);
        try store.flushBatch();
        try store.land(1, &@as([bs]u8, @splat(0xA1)));
        try store.moment(2);
        _ = try store.flushDisk();
        const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(two);
        sim.fault = .{ .at = sim.calls + call, .effect = .crash, .crash = .out_of_order };
        const ran = run(&store, 1, 2);
        store.deinit();
        if (!sim.struck) {
            try ran;
            break;
        }
        sim.restart();
        _ = try recover(sim.storage());
        const live = sim.contents(chain_mod.disk_name).?;
        try testing.expect(std.mem.eql(u8, live, one) or std.mem.eql(u8, live, two));
        const saved = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
        defer testing.allocator.free(saved);
        try testing.expectEqualSlices(u8, two, saved);
        // No restored disk is live beside a file that speaks for the log of another time.
        if (std.mem.eql(u8, live, one)) try testing.expectEqualStrings("nobody\n", sim.contents(chain_mod.journal_place).?);
    } else return error.TestUnexpectedResult;
}

test "a power cut while a start finishes the restore of an engine that died leaves the save or the target" {
    const bs = index.block_size;
    for (std.enums.values(io_mod.Crash)) |how| {
        // What these keep is drawn, so each pair of calls is tried with several seeds.
        const seeds: u64 = if (how == .keep_first or how == .out_of_order) 8 else 1;
        // The call of the restore that the engine dies at, and the call of the start that power goes at.
        var died: u64 = 1;
        var alive = false;
        while (!alive) : (died += 1) {
            var tries: u64 = 0;
            while (true) : (tries += 1) {
                const cut = tries / seeds + 1;
                errdefer std.debug.print("{t}: died at call {d}, power cut at call {d}, try {d}\n", .{ how, died, cut, tries });
                var sim = io_mod.SimStorageIo.init(testing.allocator, died * 1000 + tries);
                defer sim.deinit();
                try delta.testDisk(&sim, 4);
                var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
                try store.moment(1);
                _ = try store.flushDisk();
                const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
                defer testing.allocator.free(one);
                _ = try store.submit(1, .write, 0, bs);
                try store.flushBatch();
                try store.land(1, &@as([bs]u8, @splat(0xA1)));
                try store.moment(2);
                _ = try store.flushDisk();
                const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
                defer testing.allocator.free(two);
                // The machine goes on when an engine dies: reads see what it wrote, flushed or not. Like
                // it, `prepare` and `commit` clean nothing up when a call fails.
                sim.fault = .{ .at = sim.calls + died, .effect = .fail_dropping };
                if (prepare(&store, 1, 2)) |_| {
                    _ = commit(sim.storage(), 2) catch |err| try testing.expectEqual(error.NoSpace, err);
                } else |err| try testing.expectEqual(error.NoSpace, err);
                store.deinit();
                alive = !sim.struck;
                sim.struck = false;
                sim.fault = .{ .at = sim.calls + cut, .effect = .crash, .crash = how };
                _ = recover(sim.storage()) catch |err| try testing.expectEqual(error.Crashed, err);
                const struck = sim.struck;
                sim.restart();
                _ = try recover(sim.storage());
                const live = sim.contents(chain_mod.disk_name) orelse return error.TestUnexpectedResult;
                try testing.expect(std.mem.eql(u8, live, one) or std.mem.eql(u8, live, two));
                const saved = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
                defer testing.allocator.free(saved);
                try testing.expectEqualSlices(u8, two, saved);
                if (!struck) break;
            }
        }
    }
}

test "a restore said to have failed changed nothing, whichever two of its calls fail" {
    const bs = index.block_size;
    // The second call to fail is counted from the first; 0 is none, as for a fault that passes.
    for ([_]u64{ 0, 1, 2, 3, 4 }) |gap| {
        var ran: usize = 0;
        var unsure: usize = 0;
        var failed: usize = 0;
        var call: u64 = 1;
        while (true) : (call += 1) {
            errdefer std.debug.print("calls {d} and {d} after it fail\n", .{ call, gap });
            var sim = io_mod.SimStorageIo.init(testing.allocator, call);
            defer sim.deinit();
            try delta.testDisk(&sim, 4);
            var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
            defer store.deinit();
            try store.moment(1);
            _ = try store.flushDisk();
            const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
            defer testing.allocator.free(one);
            _ = try store.submit(1, .write, 0, bs);
            try store.flushBatch();
            try store.land(1, &@as([bs]u8, @splat(0xA1)));
            try store.moment(2);
            _ = try store.flushDisk();
            const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
            defer testing.allocator.free(two);
            sim.fault = .{ .at = sim.calls + call, .effect = .no_space };
            if (gap != 0) sim.fault2 = .{ .at = sim.calls + call + gap, .effect = .no_space };
            const said: ?Swapped = swap(&store, 1, 2) catch null;
            const struck = sim.struck;
            sim.fault = null;
            sim.fault2 = null;
            if (said == .ran) try testing.expectEqualSlices(u8, one, sim.contents(chain_mod.disk_name).?);
            // What a start of the computer does before its machine has the disk.
            _ = try recover(sim.storage());
            const live = sim.contents(chain_mod.disk_name).?;
            if (said) |s| switch (s) {
                .ran => {
                    ran += 1;
                    try testing.expectEqualSlices(u8, one, live);
                },
                .unsure => {
                    unsure += 1;
                    try testing.expect(std.mem.eql(u8, live, one) or std.mem.eql(u8, live, two));
                },
            } else {
                failed += 1;
                try testing.expectEqualSlices(u8, two, live);
            }
            if (!struck) break;
        }
        // Each end is met: one failure alone always leaves an answer.
        try testing.expect(ran > 0 and failed > 0);
        try testing.expectEqual(gap == 0, unsure == 0);
    }
}

test "a marker with neither the restored disk nor the base is no finished restore" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try sim.writeDurable(chain_mod.restore_marker, &encodeMarker(7));
    try testing.expectEqual(@as(?u64, null), try recover(sim.storage()));
    try testing.expect(sim.contents(chain_mod.restore_marker) == null);
    try testing.expectEqualSlices(u8, before, sim.contents(chain_mod.disk_name).?);
}

test "a restore does not start over a committed one left unfinished" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try store.moment(2);
    _ = try store.flushDisk();
    try sim.writeDurable(chain_mod.restore_marker, &encodeMarker(2));
    try sim.writeDurable(chain_mod.restore_tmp, sim.contents(chain_mod.disk_name).?);
    try testing.expectError(error.Unfinished, run(&store, 1, 2));
    try testing.expect(sim.contents(chain_mod.restore_marker) != null);
}

test "a restore stops cleanly at the most bases a folder holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var nb: [io_mod.name_max]u8 = undefined;
    for (1..chain_mod.bases_max + 1) |b| try sim.writeDurable(chain_mod.base_name(&nb, b), "old");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const first = chain_mod.bases_max + 1;
    try store.moment(first);
    _ = try store.flushDisk();
    try store.moment(first + 1);
    _ = try store.flushDisk();
    try testing.expectError(error.TooMany, run(&store, first, first + 1));
    try testing.expect(sim.contents(chain_mod.restore_tmp) == null);
}

test "a restore whose new disk does not open keeps the old one open, once, until the restore is finished" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try store.moment(2);
    _ = try store.flushDisk();
    // The opens of a restore: the marker, the disk made and its deltas; then the new disk.
    const before = sim.op_calls[@backingInt(io_mod.Op.open)];
    {
        var other = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer other.deinit();
        try delta.testDisk(&other, 4);
        var twin = try delta.Store.init(testing.allocator, other.storage(), .{}, .{});
        defer twin.deinit();
        try twin.moment(1);
        _ = try twin.flushDisk();
        try twin.moment(2);
        _ = try twin.flushDisk();
        const start = other.op_calls[@backingInt(io_mod.Op.open)];
        try run(&twin, 1, 2);
        sim.fault = .{ .at = before + other.op_calls[@backingInt(io_mod.Op.open)] - start, .op = .open, .effect = .no_space };
    }
    try testing.expectError(error.Unfinished, run(&store, 1, 2));
    // The store's file is open still: closing it again would close whatever took its number since.
    try testing.expectEqual(@as(u64, 4 * index.block_size), try store.s.size(store.disk));
    try finish(&store);
    try testing.expectEqual(@as(u64, 4 * index.block_size), try store.s.size(store.disk));
}

test "a restore of a fork that never started keeps what its file says of its parent's log" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    try sim.writeDurable(chain_mod.journal_place, journal_place.forked_unfollowed);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    for ([_]u64{ 1, 2 }) |id| {
        try store.moment(id);
        _ = try store.flushDisk();
    }
    try testing.expectEqual(Swapped.ran, try swap(&store, 1, 2));
    try testing.expectEqualStrings(journal_place.forked_unfollowed, sim.contents(chain_mod.journal_place).?);
}

test "recover finishes cleanup without rewriting the marker when both renames already completed" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var nb: [io_mod.name_max]u8 = undefined;
    try sim.writeDurable(chain_mod.base_name(&nb, 7), "saved-base");
    try sim.writeDurable(chain_mod.restore_marker, &encodeMarker(7));
    // Any write (such as rewriting the marker on a full volume) would fail here.
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.write)] + 1, .op = .write, .effect = .no_space };
    try testing.expectEqual(@as(?u64, 7), try recover(sim.storage()));
    try testing.expect(!sim.struck);
    try testing.expect(sim.contents(chain_mod.restore_marker) == null);
    try testing.expect(sim.contents(chain_mod.disk_name) != null);
}

test "finish flushes the directory after a failed post-unlink syncDir so a later crash does not resurrect the marker" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try store.moment(2);
    _ = try store.flushDisk();
    // Measure total syncDir calls in a clean run, then strike the final syncDir (after unlink(restore.marker)).
    const before = sim.op_calls[@backingInt(io_mod.Op.sync_dir)];
    {
        var other = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer other.deinit();
        try delta.testDisk(&other, 4);
        var twin = try delta.Store.init(testing.allocator, other.storage(), .{}, .{});
        defer twin.deinit();
        try twin.moment(1);
        _ = try twin.flushDisk();
        try twin.moment(2);
        _ = try twin.flushDisk();
        const start = other.op_calls[@backingInt(io_mod.Op.sync_dir)];
        try run(&twin, 1, 2);
        sim.fault = .{ .at = before + other.op_calls[@backingInt(io_mod.Op.sync_dir)] - start, .op = .sync_dir, .effect = .no_space };
    }
    try testing.expectError(error.Unfinished, run(&store, 1, 2));
    try finish(&store);
    // Simulate a power cut losing all unsynced directory ops right after finish returned.
    sim.crashAs(.lose_all);
    sim.restart();
    try testing.expectEqual(@as(?u64, null), try recover(sim.storage()));
}
