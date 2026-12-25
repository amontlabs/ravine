//! A fork's disk (`fork-shares-disk-blocks-v2`, `ForkIsolation`, `ForkDiskClean`,
//! `GrandchildIsolation`, `GrandchildDiskClean`, `KNoSpace`, `KNoSpaceLate`, `KRecover`,
//! `K2Fail`).
//!
//! From a checkpoint: `fork-ID.tmp` is a block-sharing clone of the checkpoint's segment disk;
//! the checkpoint's deltas are laid over it, oldest first (`KApply`); the login scrub runs on it
//! (`KScrub`, `scrub.zig`), after the last delta, since a delta brings back blocks from before a
//! renewal that may hold an earlier token; then it is flushed, renamed `fork-ID.raw` and the folder
//! flushed (`KSync`). Only then is the fork made, and only a made fork, its `.raw`, is the source
//! of a fork of a fork: one being made may be in the page cache, unscrubbed, or not yet flushed.
//!
//! Anything that fails removes `fork-ID.tmp`; the source never changes. After a crash, `cleanup`
//! removes every `.tmp` left: a fork not made is never one.

const std = @import("std");
const io_mod = @import("io.zig");
const chain_mod = @import("chain.zig");
const delta = @import("delta.zig");
const scrub_mod = @import("scrub.zig");

const StorageIo = io_mod.StorageIo;

pub const Error = delta.Error || scrub_mod.Error || error{
    /// The parent of a fork of a fork is not made.
    ParentNotMade,
    /// A fork of this id is already made.
    Made,
};

pub const Source = union(enum) {
    /// A taken checkpoint of this computer.
    checkpoint: u64,
    /// A fork of this computer already made: a grandchild.
    fork: u64,
};

/// The steps of a fork, in order. The planted `scrub_before_apply` swaps apply and scrub.
pub const Step = enum { clone, apply, scrub, sync, rename, made };

/// A fork being made, one step at a time: the engine may do other work between two steps, and
/// a crash may strike at any of them.
pub const Job = struct {
    id: u64,
    source: Source,
    tokens: []const []const u8,
    step: Step = .clone,
    /// Where the fork says which step failed and why, where a private key was cut, and from which file on
    /// databases were read as other files are, each in a line.
    log: ?*std.Io.Writer = null,
    where: scrub_mod.Where = .{},

    /// Starts fork `id` from `source`, scrubbed of `tokens`.
    pub fn start(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8) Error!Job {
        const s = store.s;
        var tb: [io_mod.name_max]u8 = undefined;
        var rb: [io_mod.name_max]u8 = undefined;
        if (try s.exists(chain_mod.fork_raw(&rb, id))) return error.Made;
        try roomForOne(s);
        try s.unlinkIfThere(chain_mod.fork_tmp(&tb, id));
        return .{ .id = id, .source = source, .tokens = tokens };
    }

    pub fn isMade(self: *const Job) bool {
        return switch (self.step) {
            .made => true,
            .clone, .apply, .scrub, .sync, .rename => false,
        };
    }

    /// Runs the next step. A step that fails removes the fork's file: the job is over.
    pub fn advance(self: *Job, store: *delta.Store) Error!void {
        self.runStep(store) catch |err| {
            if (self.log) |w| self.say(w, err) catch |full| switch (full) {
                // The line is cut where the writer's room ends.
                error.WriteFailed => {},
            };
            self.abandon(store) catch |e| return e;
            return err;
        };
    }

    /// Says that the fork was not made, at which step, and for a scrub what of the disk it was at.
    fn say(self: *const Job, w: *std.Io.Writer, err: Error) std.Io.Writer.Error!void {
        try w.print("fork {d} was not made: {s}: ", .{ self.id, switch (self.step) {
            .clone => "cloning the disk",
            .apply => "laying the checkpoint over the disk",
            .scrub => "removing the logins",
            .sync => "flushing the disk",
            .rename => "naming the disk",
            .made => "after it was made",
        } });
        switch (self.step) {
            .scrub => {
                try self.where.write(w);
                try w.print(": {s}\n", .{scrubReason(err)});
            },
            .clone, .apply, .sync, .rename, .made => try w.print("{s}\n", .{reason(err)}),
        }
    }

    /// Says in which file a private key was cut, when one was, and from which on databases were read as
    /// other files are, when there were too many.
    fn sayFound(self: *const Job, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.where.past_aside != 0) try w.print("fork {d}: more than {d} files start as a SQLite database, its log or its journal does: from inode {d} on each was read as any other file, and one that held a login or a private key may not open\n", .{ self.id, scrub_mod.databases_max, self.where.past_aside });
        if (self.where.cut.places == 0) return;
        try w.print("fork {d}: a private key with one end missing was in ", .{self.id});
        try self.where.cut.write(w);
        try w.writeAll(": what was found of it is erased, and a part of it may be left\n");
    }

    fn runStep(self: *Job, store: *delta.Store) Error!void {
        const s = store.s;
        var tb: [io_mod.name_max]u8 = undefined;
        const tmp = chain_mod.fork_tmp(&tb, self.id);
        const scrub_first = store.planted.scrub_before_apply;
        switch (self.step) {
            .clone => {
                // Again as its file is made: another fork started since may have made its own.
                try roomForOne(s);
                try clone(store, self.source, tmp);
                self.step = if (scrub_first) .scrub else .apply;
            },
            .apply => {
                switch (self.source) {
                    .checkpoint => |k| {
                        const chain = try chain_mod.Chain.load(s);
                        const h = try s.open(tmp);
                        defer s.close(h);
                        try chain_mod.applyToFile(store.gpa, s, chain.sourceOf(k).deltas, store.disk_blocks, h, store.planted.skip_crc);
                    },
                    .fork => {},
                }
                self.step = if (scrub_first) .sync else .scrub;
            },
            .scrub => {
                if (!store.planted.no_scrub) {
                    const h = try s.open(tmp);
                    defer s.close(h);
                    try scrub_mod.scrubSaying(store.gpa, s, h, self.tokens, &self.where, store.planted);
                    if (self.log) |w| self.sayFound(w) catch |full| switch (full) {
                        // The line is cut where the writer's room ends.
                        error.WriteFailed => {},
                    };
                }
                self.step = if (scrub_first) .apply else .sync;
            },
            .sync => {
                const h = try s.open(tmp);
                defer s.close(h);
                try s.fullsync(h);
                self.step = .rename;
            },
            .rename => {
                var rb: [io_mod.name_max]u8 = undefined;
                try s.rename(tmp, chain_mod.fork_raw(&rb, self.id));
                try s.syncDir();
                self.step = .made;
            },
            .made => {},
        }
    }

    /// Removes what the fork made so far: its file, and its made name when the step that
    /// failed is the rename, which may have landed before the folder flush failed.
    pub fn abandon(self: *Job, store: *delta.Store) io_mod.Error!void {
        var tb: [io_mod.name_max]u8 = undefined;
        try store.s.unlinkIfThere(chain_mod.fork_tmp(&tb, self.id));
        switch (self.step) {
            .rename => {
                try store.s.unlinkIfThere(chain_mod.fork_raw(&tb, self.id));
                try store.s.syncDir();
            },
            .clone, .apply, .scrub, .sync, .made => {},
        }
        self.step = .clone;
    }
};

/// Why a step failed, in words where the name of the error does not say it.
fn reason(err: Error) []const u8 {
    return switch (err) {
        error.NoSpace => "the volume is full",
        error.TooMany => "the folder holds as many forks or checkpoints as Ravine keeps of one computer",
        else => |e| @errorName(e),
    };
}

/// Why the scrub refused the disk.
fn scrubReason(err: Error) []const u8 {
    return switch (err) {
        error.Dirent => "a folder or a link that cannot be read, or something that is neither where a folder should be",
        error.TooMany => "more entries than Ravine reads",
        error.Links => "links that lead through more folders than Ravine reads",
        error.Owner => "a link of a user leads to a file that is not theirs",
        error.Extent, error.TooManyExtents => "the blocks of a file cannot be read",
        error.Inode => "a name that leads to no file",
        error.Unreadable => "a block cannot be read",
        error.Checksum => "a wrong checksum",
        error.LoginInFields => "the size and times of this inode read as a login",
        error.Overwritten => "a login or a private key written over the filesystem itself",
        error.KeyInName => "a file, a link or an attribute whose name holds a whole key: rename it",
        error.Orphans => "a broken list of deleted files",
        error.Journal => "a journal that cannot be replayed",
        error.Feature => "a feature of ext4 that Ravine does not read",
        else => |e| reason(e),
    };
}

/// Refuses a fork more than the folder holds, which would keep the store from listing it: every
/// fork's file counts, made or being made.
fn roomForOne(s: StorageIo) Error!void {
    var names: io_mod.Names = .{};
    try s.list(&names);
    var forks: usize = 0;
    for (names.slice()) |*n| forks += @intFromBool(std.mem.startsWith(u8, n.slice(), "fork-"));
    if (forks >= chain_mod.forks_max) return error.TooMany;
}

fn clone(store: *delta.Store, source: Source, tmp: []const u8) Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    switch (source) {
        .checkpoint => |k| {
            const chain = try chain_mod.Chain.load(s);
            const src = chain.sourceOf(k);
            try s.clone(if (src.base) |b| chain_mod.base_name(&nb, b) else chain_mod.disk_name, tmp);
        },
        .fork => |p| {
            if (try s.exists(chain_mod.fork_raw(&nb, p))) return s.clone(chain_mod.fork_raw(&nb, p), tmp);
            if (!store.planted.grandchild_from_unmade) return error.ParentNotMade;
            var pb: [io_mod.name_max]u8 = undefined;
            try s.clone(chain_mod.fork_tmp(&pb, p), tmp);
        },
    }
}

/// The longest line a fork that is not made says of itself.
pub const log_line_max = 2048;

/// Makes fork `id` from `source`, scrubbed of `tokens`, every step at once. `lines` gets a line when a
/// private key was cut, one when some databases were read as other files are, and one that says at
/// which step and for what reason when the fork is not made, with nothing in them of the disk's text.
pub fn make(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8, lines: *std.Io.Writer) Error!void {
    var job = try begin(store, source, id, tokens, lines);
    while (!job.isMade()) try job.advance(store);
}

/// Starts fork `id` as `make` does and clones the disk it comes from. The steps left may run beside the
/// guest's writes, but beside no other checkpoint or fork: they change the fork's own file alone, and
/// read of the source only its deltas. A change is copied into the open delta before it lands, so every
/// entry that reads whole gives its block as it was at the checkpoint, whenever it was added; one that
/// is being written, or whose batch failed, does not read whole and is passed over.
pub fn begin(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8, lines: *std.Io.Writer) Error!Job {
    var job = Job.start(store, source, id, tokens) catch |err| {
        lines.print("fork {d} was not made: starting: {s}\n", .{ id, reason(err) }) catch |full| switch (full) {
            // The line is cut where the writer's room ends.
            error.WriteFailed => {},
        };
        return err;
    };
    job.log = lines;
    try job.advance(store);
    return job;
}

/// Removes the forks a crash left half made, and the disks of forks the engine never recorded
/// made: a fork renamed before a crash or a failed folder flush is not one.
pub fn cleanup(s: StorageIo, made: []const u64) io_mod.Error!void {
    var names: io_mod.Names = .{};
    try s.list(&names);
    var removed = false;
    for (names.slice()) |*n| {
        const half = chain_mod.idOf(n.slice(), "fork-", ".tmp") != null;
        const unrecorded = if (chain_mod.idOf(n.slice(), "fork-", ".raw")) |id| std.mem.indexOfScalar(u64, made, id) == null else false;
        if (!half and !unrecorded) continue;
        try s.unlink(n.slice());
        removed = true;
    }
    if (removed) try s.syncDir();
}

const testing = std.testing;
const image = @import("image.zig");
const forks_max = chain_mod.forks_max;

fn testFolder(sim: *io_mod.SimStorageIo) !void {
    const disk = try testing.allocator.alloc(u8, 40 * image.block_size);
    defer testing.allocator.free(disk);
    try image.format(disk, true);
    try sim.writeDurable(chain_mod.disk_name, disk);
}

test "a fork that fails after its rename leaves no made disk" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var job = try Job.start(&store, .{ .checkpoint = 1 }, 9, &.{"RAVINETOK-"});
    for (0..4) |_| try job.advance(&store);
    // The rename lands; the folder flush after it fails.
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.sync_dir)] + 1, .op = .sync_dir, .effect = .no_space };
    try testing.expectError(error.NoSpace, job.advance(&store));
    var rb: [io_mod.name_max]u8 = undefined;
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 9)) == null);
}

/// The line a fork of `disk` says of itself, in `out`; `made` says whether it must be made.
fn forkLine(disk: []const u8, made: bool, out: *[log_line_max]u8) ![]const u8 {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try sim.writeDurable(chain_mod.disk_name, disk);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var w: std.Io.Writer = .fixed(out);
    make(&store, .{ .checkpoint = 1 }, 9, &.{"RAVINETOK-"}, &w) catch {
        try testing.expect(!made);
        return w.buffered();
    };
    try testing.expect(made);
    return w.buffered();
}

test "a fork that is not made says at which login and inode and why, and nothing of the disk's text" {
    const disk = try testing.allocator.alloc(u8, 64 * image.block_size);
    defer testing.allocator.free(disk);
    var out: [log_line_max]u8 = undefined;
    try image.format(disk, true);
    try testing.expectEqualStrings("", try forkLine(disk, true, &out));
    // A home whose name holds a token, and in it a link to a folder that is broken.
    try image.makeDir(disk, 13, 40, image.root_ino, image.root_block, "home");
    try image.makeDir(disk, 14, 41, 13, 40, "ghp_0123456789abcdefghijABCDEFGHIJ012345");
    try image.makeDir(disk, 15, 42, image.root_ino, image.root_block, "secretplace");
    try image.makeLink(disk, 16, 41, ".codex", "/secretplace", 0);
    std.mem.writeInt(u16, disk[image.itable_block * image.block_size + 14 * image.inode_size ..][0..2], 0, .little);
    try testing.expectEqualStrings("fork 9 was not made: removing the logins: looking for logins and host keys, .codex/auth.json in a home, inode 15: a folder or a link that cannot be read, or something that is neither where a folder should be\n", try forkLine(disk, false, &out));
    // A file whose times spell a token: its owner may set two of them, and wait for the third.
    try image.format(disk, true);
    try image.makeFile(disk, 13, 40, image.root_block, "a.txt", "a text");
    @memcpy(image.inodeBytes(disk, 13)[8..20], "RAVINETOK-ab");
    try testing.expectEqualStrings("fork 9 was not made: removing the logins: reading the files for tokens and keys, inode 13: the size and times of this inode read as a login\n", try forkLine(disk, false, &out));
    // A file with a key that starts and never ends: the fork is made.
    const big = try testing.allocator.alloc(u8, 140 * image.block_size);
    defer testing.allocator.free(big);
    try image.format(big, true);
    image.writeInode(big, 13, 0x8180, 100 * image.block_size, 1, 30, 100, 1);
    image.setInodeUsed(big, 13, true);
    @memset(big[30 * image.block_size ..][0 .. 100 * image.block_size], 'Q');
    const key_line = "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n";
    const head = "-----BEGIN RSA PRIVATE KEY-----\n" ++ key_line ++ key_line;
    @memcpy(big[30 * image.block_size ..][0..head.len], head);
    try testing.expectEqualStrings("fork 9: a private key with one end missing was in inode 13: what was found of it is erased, and a part of it may be left\n", try forkLine(big, true, &out));
}

test "a fork says that a key was cut only when a line of one went and an end of it was not found" {
    const disk = try testing.allocator.alloc(u8, 64 * image.block_size);
    defer testing.allocator.free(disk);
    var out: [log_line_max]u8 = undefined;
    const line = "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n";
    // As Go's own tests hold a key: its header says it is one for tests.
    const whole = "-----BEGIN RSA TESTING KEY-----\n" ++ line ++ line ++ "TUlJRQ==\n-----END RSA PRIVATE KEY-----\n";
    const none = "It starts with -----BEGIN PRIVATE KEY-----\nssh-rsa " ++ line[0..64] ++ line[0..64] ++ " ana@example.org\n";
    for ([_][]const u8{ whole, none }) |text| {
        try image.format(disk, true);
        try image.makeFile(disk, 13, 40, image.root_block, "a.txt", text);
        try testing.expectEqualStrings("", try forkLine(disk, true, &out));
    }
}

test "a fork of a disk with too many databases says from which file on they were read as other files are" {
    var out: [log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    var job: Job = .{ .id = 9, .source = .{ .checkpoint = 1 }, .tokens = &.{} };
    try job.sayFound(&w);
    try testing.expectEqualStrings("", w.buffered());
    job.where.past_aside = 70000;
    // The steps after it keep it.
    job.where.enter(.whole_disk);
    try job.sayFound(&w);
    try testing.expectEqualStrings("fork 9: more than 65536 files start as a SQLite database, its log or its journal does: from inode 70000 on each was read as any other file, and one that held a login or a private key may not open\n", w.buffered());
}

/// A guest that writes at each read of the storage while it is let: a change that fails now and then
/// among them, as one on a full volume does.
const BusyGuest = struct {
    vtable: StorageIo.VTable,
    real: *const StorageIo.VTable,
    sim: *io_mod.SimStorageIo,
    store: *delta.Store,
    prng: std.Random.DefaultPrng,
    writing: bool = false,
    next_id: u64 = 1,
    landed: usize = 0,
    failed: usize = 0,

    /// The storage's calls carry its own state alone.
    var the: *BusyGuest = undefined;

    fn pread(p: *anyopaque, h: io_mod.Handle, buf: []u8, off: u64) io_mod.Error!usize {
        const g = the;
        if (g.writing) {
            g.writing = false;
            defer g.writing = true;
            for (0..3) |_| g.write();
        }
        return g.real.pread(p, h, buf, off);
    }

    fn write(g: *BusyGuest) void {
        const random = g.prng.random();
        const blocks = 1 + random.uintLessThan(u64, 24);
        const first = random.uintLessThan(u64, g.store.disk_blocks - blocks);
        const id = g.next_id;
        g.next_id += 1;
        const fails = random.uintLessThan(u32, 4) == 0;
        if (fails) g.sim.fault = .{ .at = g.sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
        defer {
            g.sim.fault = null;
            g.store.unpause();
            g.store.forget(id);
        }
        g.change(id, first * image.block_size, blocks * image.block_size) catch {
            g.failed += 1;
            return;
        };
        g.landed += 1;
    }

    fn change(g: *BusyGuest, id: u64, offset: u64, len: u64) !void {
        switch (try g.store.submit(id, .write, offset, len)) {
            .waiting => try g.store.flushBatch(),
            .released => {},
            .failed => return error.NotReleased,
        }
        const bytes: [24 * image.block_size]u8 = @splat('g');
        try g.store.land(id, bytes[0..@intCast(len)]);
    }
};

test "a fork holds its checkpoint though the guest writes at every read of its deltas" {
    const blocks = 1024;
    const disk = try testing.allocator.alloc(u8, blocks * image.block_size);
    defer testing.allocator.free(disk);
    for (0..blocks) |b| @memset(disk[b * image.block_size ..][0..image.block_size], @truncate(b % 7 * 31 + b / 256));
    for (1..9) |seed| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, seed);
        defer sim.deinit();
        try sim.writeDurable(chain_mod.disk_name, disk);
        var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        var guest: BusyGuest = .{ .vtable = store.s.vtable.*, .real = store.s.vtable, .sim = &sim, .store = &store, .prng = .init(seed) };
        guest.vtable.pread = BusyGuest.pread;
        BusyGuest.the = &guest;
        store.s.vtable = &guest.vtable;
        try store.moment(1);
        _ = try store.flushDisk();
        for (0..20) |_| guest.write();
        // A second delta over the first, still open.
        try store.moment(2);
        _ = try store.flushDisk();
        for (0..20) |_| guest.write();
        var job = try Job.start(&store, .{ .checkpoint = 1 }, 9, &.{"RAVINETOK-"});
        try job.advance(&store);
        const before = guest.landed;
        guest.writing = true;
        try job.advance(&store);
        guest.writing = false;
        try testing.expect(guest.landed > before + 5 and guest.failed > 0);
        var tb: [io_mod.name_max]u8 = undefined;
        try testing.expectEqualSlices(u8, disk, sim.contents(chain_mod.fork_tmp(&tb, 9)).?);
        try job.abandon(&store);
    }
}

test "a fork refused before it starts says why" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    for (0..forks_max) |i| try sim.writeDurable(chain_mod.fork_raw(&rb, 100 + i), "made");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var out: [log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try testing.expectError(error.TooMany, make(&store, .{ .checkpoint = 1 }, 9, &.{"RAVINETOK-"}, &w));
    try testing.expectEqualStrings("fork 9 was not made: starting: the folder holds as many forks or checkpoints as Ravine keeps of one computer\n", w.buffered());
}

test "a start removes the disks of forks the engine never recorded made" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    try sim.writeDurable(chain_mod.fork_raw(&rb, 3), "made");
    try sim.writeDurable(chain_mod.fork_raw(&rb, 4), "not recorded");
    try sim.writeDurable(chain_mod.fork_tmp(&rb, 5), "half");
    try cleanup(sim.storage(), &.{3});
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 3)) != null);
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 4)) == null);
    try testing.expect(sim.contents(chain_mod.fork_tmp(&rb, 5)) == null);
}

test "a fork stops cleanly at the most forks a folder holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    for (1..forks_max + 1) |f| try sim.writeDurable(chain_mod.fork_raw(&rb, f), "made");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try testing.expectError(error.TooMany, Job.start(&store, .{ .checkpoint = 1 }, forks_max + 1, &.{"RAVINETOK-"}));
}

test "two forks started at one short of the most cannot both be made" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    for (1..forks_max) |f| try sim.writeDurable(chain_mod.fork_raw(&rb, f), "made");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var a = try Job.start(&store, .{ .checkpoint = 1 }, 500, &.{"RAVINETOK-"});
    var b = try Job.start(&store, .{ .checkpoint = 1 }, 501, &.{"RAVINETOK-"});
    try a.advance(&store);
    try testing.expectError(error.TooMany, b.advance(&store));
    try testing.expect(sim.contents(chain_mod.fork_tmp(&rb, 501)) == null);
}
