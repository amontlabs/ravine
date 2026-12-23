//! The login scrub of a fork's disk (`KScrub`, `ForkDiskClean`, `RavineLoginIsolation`'s
//! `RemoveFile`, `PunchFree` and `ScrubCopies`). On the fork's own file, after every delta is laid
//! over its clone and before its flush:
//!
//! 1. the journal's committed transactions are replayed in place, revokes honored, the journal
//!    marked empty and the filesystem marked as needing no recovery, each superblock's checksum
//!    written again, so the bitmaps read are the filesystem's own and the fork mounts;
//! 2. every block of the journal inode is punched: they may hold copies of any metadata block;
//! 3. main's private SSH host keys and its agents' login files are removed, and the blocks of
//!    files on the orphan list punched (`scrub_files.zig`);
//! 4. every regular file is read in the order of its own blocks, and every copy of a known
//!    program's token (its prefix and the token characters after it, `scrub_tokens.zig`) and
//!    every PEM private key (`scrub_pem.zig`) is overwritten with stars, also when it runs from one
//!    block into another that is not next to it on the disk. What is found of a key that is cut
//!    goes, and `Where` says so;
//!    The names in folders, the targets of links and extended attributes are scrubbed by their own
//!    form (`scrub_names.zig`): no name is rewritten, and every checksum that held is written
//!    again;
//! 5. every block a group's bitmap marks free is punched: an earlier version of a login file,
//!    written new and renamed over, stays in freed blocks;
//! 6. the whole disk is read in its own order for the same tokens and keys, but for the blocks of
//!    names scrubbed in 4: other metadata, and blocks no file names.
//!
//! A group whose blocks were never initialized (`BLOCK_UNINIT`) never held a file's block on a
//! main the guest did not forge; a guest that sets the flag over blocks holding data keeps them
//! from the punch, and step 6 still overwrites the tokens and keys in them. Everything read is
//! the guest's: a filesystem the reader refuses fails the scrub, and the fork is never made.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");
const meta_csum = @import("csum.zig");
const files = @import("scrub_files.zig");
const token_forms = @import("scrub_tokens.zig");

const StorageIo = io_mod.StorageIo;
const block_size = ext4.block_size;

/// The most databases, logs and journals of a disk that are read as SQLite reads them.
pub const databases_max = @import("scrub_groups.zig").aside_max;
pub const prefix_max = token_forms.prefix_max;
/// The most journal extents followed.
const journal_extents_max = 64;
/// The most revoke records a journal replay keeps.
const revokes_max = 1 << 20;
/// The most journal blocks a replay reads: 64 MiB of a log that waits for its replay.
const replay_blocks_max = 1 << 14;

pub const Error = files.Error || error{Journal};

const DiskReader = ext4.IoBlockReader;

/// The prefixes of the login tokens a fork's disk is scrubbed of (`KScrub`): the tokens of the
/// programs agents sign in with, which a fork must not carry from its source. A fork of a stopped
/// computer and one of a running computer are scrubbed of the same.
pub const login_token_prefixes = [_][]const u8{
    "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "sk-proj-", "sk-svcacct-", "sk-admin-", "xoxb-", "xoxp-", "ya29.",
};

pub const Where = files.Where;

pub fn scrub(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, tokens: []const []const u8) Error!void {
    var where: Where = .{};
    return scrubSaying(gpa, s, h, tokens, &where, .{});
}

/// Scrubs the disk; `where` holds what the scrub was at when it fails.
pub fn scrubSaying(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, tokens: []const []const u8, where: *Where, planted: @import("delta.zig").Planted) Error!void {
    where.enter(.filesystem);
    for (tokens) |t| if (t.len == 0 or t.len > prefix_max) return error.Journal;
    const size = try s.size(h);
    const blocks = size / block_size;
    var dr: DiskReader = .{ .s = s, .h = h, .blocks = blocks };
    var b0: ext4.Block = undefined;
    try s.preadExact(h, &b0, 0);
    var geo = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
    defer geo.deinit(gpa);
    if (geo.blocks_count > blocks) return error.Unreadable;
    var clean = try std.DynamicBitSetUnmanaged.initEmpty(gpa, @intCast(blocks));
    defer clean.deinit(gpa);
    if (geo.journal_ino != 0) {
        where.enter(.journal);
        if (try replay(gpa, s, h, &geo, &dr, &clean)) {
            where.enter(.filesystem);
            // Replay wrote committed blocks in place (possibly descriptors or block 0): reload geo.
            try s.preadExact(h, &b0, 0);
            var after = try ext4.Geo.parse(gpa, b0[1024..2048], dr.reader());
            if (after.blocks_count > blocks) {
                after.deinit(gpa);
                return error.Unreadable;
            }
            geo.deinit(gpa);
            geo = after;
        }
    }
    var counter: files.Counter = .{ .from = dr.reader() };
    var fs = try files.Fs.init(gpa, s, h, &geo, &counter, b0[1024..2048], where);
    fs.planted = planted;
    defer fs.deinit();
    // The orphan list first: the removals put more files on it.
    where.enter(.open_deleted_files);
    try fs.emptyOrphans();
    where.enter(.logins);
    try fs.removeSecrets();
    where.enter(.files);
    try fs.fileOrderPass(tokens, &clean);
    where.enter(.free_blocks);
    try punchFree(s, h, &geo, &clean);
    where.enter(.whole_disk);
    if (try overwriteTokens(gpa, s, h, size, tokens, &clean, &fs.kept)) where.cut.add(0);
}

/// The journal's blocks, read when the replay first asks for each and kept in non-moving contiguous
/// slabs until it ends. A log that asks for more than `replay_blocks_max` fails the replay rather
/// than stop part way: a transaction left out would leave its bitmap out of the free-block punch.
const Journal = struct {
    const none = std.math.maxInt(u32);
    const slab_blocks = 256;
    const max_slabs = replay_blocks_max / slab_blocks;

    gpa: std.mem.Allocator,
    sup: jbd2.Super,
    /// The filesystem block of each journal position.
    map: []const u64,
    dr: *DiskReader,
    slot: []u32,
    slabs: [max_slabs]?[]jbd2.Block = @splat(null),
    used: u32 = 0,
    /// A block could not be read or kept: the replay fails.
    failed: bool = false,

    fn init(gpa: std.mem.Allocator, sup: jbd2.Super, map: []const u64, dr: *DiskReader) error{OutOfMemory}!Journal {
        const slot = try gpa.alloc(u32, map.len);
        @memset(slot, none);
        return .{ .gpa = gpa, .sup = sup, .map = map, .dr = dr, .slot = slot };
    }

    fn deinit(self: *Journal) void {
        for (self.slabs) |maybe_slab| {
            if (maybe_slab) |slab| self.gpa.free(slab);
        }
        self.gpa.free(self.slot);
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const jbd2.Block {
        const self: *Journal = @ptrCast(@alignCast(ctx));
        if (pos >= self.map.len) return null;
        const existing = self.slot[pos];
        if (existing != none) {
            const slab = self.slabs[existing / slab_blocks] orelse return null;
            return &slab[existing % slab_blocks];
        }
        if (self.used >= replay_blocks_max) {
            self.failed = true;
            return null;
        }
        const si = self.used / slab_blocks;
        const bi = self.used % slab_blocks;
        if (self.slabs[si] == null) {
            const count: usize = @min(slab_blocks, @max(@as(usize, 1), self.map.len));
            self.slabs[si] = self.gpa.alloc(jbd2.Block, count) catch {
                self.failed = true;
                return null;
            };
        }
        const slab = self.slabs[si] orelse return null;
        if (bi >= slab.len) {
            self.failed = true;
            return null;
        }
        const b = &slab[bi];
        self.dr.reader().get(self.map[pos], b) catch {
            self.failed = true;
            return null;
        };
        self.slot[pos] = self.used;
        self.used += 1;
        return b;
    }

    fn source(self: *Journal) jbd2.Source {
        return .{ .ctx = self, .get = get };
    }
};

const seqBefore = jbd2.seqBefore;

/// The filesystem blocks of the journal inode, in order.
fn journalMap(gpa: std.mem.Allocator, geo: *const ext4.Geo, dr: *DiskReader) Error![]u64 {
    const inode = try ext4.readInode(geo, dr.reader(), geo.journal_ino);
    var exts: [journal_extents_max]ext4.Extent = undefined;
    var tree: [journal_extents_max]u64 = undefined;
    const got = try ext4.extents(geo, &inode, dr.reader(), &exts, &tree);
    var total: u64 = 0;
    for (exts[0..got.extents]) |e| {
        if (e.lblk != total) return error.Journal;
        total += e.len;
    }
    if (total == 0 or total > jbd2.journal_max) return error.Journal;
    const map = try gpa.alloc(u64, @intCast(total));
    var at: usize = 0;
    for (exts[0..got.extents]) |e| {
        for (0..e.len) |k| {
            map[at] = e.pblk + k;
            at += 1;
        }
    }
    return map;
}

fn replay(
    gpa: std.mem.Allocator,
    s: StorageIo,
    h: io_mod.Handle,
    geo: *const ext4.Geo,
    dr: *DiskReader,
    clean: *std.DynamicBitSetUnmanaged,
) Error!bool {
    const map = try journalMap(gpa, geo, dr);
    defer gpa.free(map);
    var jsb: ext4.Block = undefined;
    try dr.reader().get(map[0], &jsb);
    const sup = jbd2.Super.parse(&jsb) orelse return error.Journal;
    if (sup.maxlen > map.len) return error.Journal;
    const replayed = sup.start != 0;
    if (replayed) {
        var j = try Journal.init(gpa, sup, map[0..sup.maxlen], dr);
        defer j.deinit();
        const next = try replayLog(gpa, s, h, geo, &j);
        if (j.failed) return error.Journal;
        // The journal is empty, and the filesystem needs no recovery.
        std.mem.writeInt(u32, jsb[0x18..0x1C], next, .big);
        std.mem.writeInt(u32, jsb[0x1C..0x20], 0, .big);
        if (sup.checksummed()) meta_csum.sealJournalSuper(jsb[0..1024]);
        try s.pwrite(h, &jsb, map[0] * block_size);
        var sb: [1024]u8 = undefined;
        try s.preadExact(h, &sb, 1024);
        const incompat = ext4.le32(&sb, 0x60) & ~@as(u32, ext4.incompat_recover);
        std.mem.writeInt(u32, sb[0x60..0x64], incompat, .little);
        if (meta_csum.metadataCsum(&sb)) meta_csum.sealSuper(&sb);
        try s.pwrite(h, &sb, 1024);
    }
    // Every block of the journal inode but its superblock, past `maxlen` too.
    try punchRuns(s, h, map[1..], clean);
    return replayed;
}

/// Replays every committed transaction in place; returns the sequence after the last.
fn replayLog(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, j: *Journal) Error!u32 {
    const sup = j.sup;
    // The newest transaction that revokes each block.
    var revoked: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer revoked.deinit(gpa);
    const tag_cap: usize = @min(@as(usize, sup.maxlen), replay_blocks_max);
    const tags_buf = try gpa.alloc(jbd2.Tag, tag_cap);
    defer gpa.free(tags_buf);
    const rev_buf = try gpa.alloc(u32, tag_cap);
    defer gpa.free(rev_buf);
    var t: jbd2.Txn = .{};
    // Pass one: the revokes, and where the log ends.
    var pos = sup.start;
    var seq = sup.sequence;
    var count: u32 = 0;
    for (0..sup.maxlen) |_| {
        switch (jbd2.parseTxn(&sup, j.source(), pos, seq, tags_buf, rev_buf, &t)) {
            .done => {},
            .missing, .not_here, .bad => break,
        }
        var revokes = t.revokes(&sup, j.source());
        while (revokes.next()) |r| {
            if (revoked.count() >= revokes_max) return error.Journal;
            const slot = try revoked.getOrPut(gpa, r);
            if (!slot.found_existing or seqBefore(slot.value_ptr.*, seq)) slot.value_ptr.* = seq;
        }
        count += 1;
        pos = t.end;
        seq +%= 1;
    }
    // Pass two: each block in place, unless a revoke of its transaction or a later one names it.
    pos = sup.start;
    seq = sup.sequence;
    var data: jbd2.Block = undefined;
    for (0..count) |_| {
        switch (jbd2.parseTxn(&sup, j.source(), pos, seq, tags_buf, rev_buf, &t)) {
            .done => {},
            .missing, .not_here, .bad => return error.Journal,
        }
        for (t.tagSlice()) |tag| {
            if (revoked.get(tag.fs_block)) |r| {
                if (!seqBefore(r, seq)) continue;
            }
            if (!geo.within(tag.fs_block, 1)) return error.Journal;
            const copy = Journal.get(j, tag.pos) orelse return error.Journal;
            jbd2.Txn.dataOf(tag, copy, &data);
            try s.pwrite(h, &data, tag.fs_block * block_size);
        }
        pos = t.end;
        seq +%= 1;
    }
    return seq;
}

fn markCleanRange(clean: *std.DynamicBitSetUnmanaged, start: u64, len: u64) void {
    if (start >= clean.bit_length) return;
    const end = @min(clean.bit_length, @as(usize, @intCast(start + len)));
    clean.setRangeValue(.{ .start = @intCast(start), .end = end }, true);
}

fn flushPunchRun(s: StorageIo, h: io_mod.Handle, clean: *std.DynamicBitSetUnmanaged, run_start: u64, run_len: *u64) Error!void {
    if (run_len.* == 0) return;
    try s.punch(h, run_start * block_size, run_len.* * block_size);
    markCleanRange(clean, run_start, run_len.*);
    run_len.* = 0;
}

/// Punches the blocks `blocks`, a run of neighbours at a time.
fn punchRuns(s: StorageIo, h: io_mod.Handle, blocks: []const u64, clean: *std.DynamicBitSetUnmanaged) Error!void {
    var run_start: u64 = 0;
    var run_len: u64 = 0;
    for (blocks) |b| {
        if (run_len > 0 and b == run_start + run_len) {
            run_len += 1;
            continue;
        }
        try flushPunchRun(s, h, clean, run_start, &run_len);
        run_start = b;
        run_len = 1;
    }
    try flushPunchRun(s, h, clean, run_start, &run_len);
}

fn punchFree(s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, clean: *std.DynamicBitSetUnmanaged) Error!void {
    var bitmap: ext4.Block = undefined;
    for (geo.groups, 0..) |g, gi| {
        if (g.flags & ext4.bg_block_uninit != 0) continue;
        try s.preadExact(h, &bitmap, g.bbitmap * block_size);
        const first = geo.first_data + @as(u64, gi) * geo.bpg;
        var run_start: u64 = 0;
        var run_len: u64 = 0;
        for (0..geo.bpg) |i| {
            const b = first + i;
            if (b >= geo.blocks_count) break;
            const free = bitmap[i / 8] & (@as(u8, 1) << @intCast(i % 8)) == 0;
            if (free and run_len > 0 and b == run_start + run_len) {
                run_len += 1;
                continue;
            }
            try flushPunchRun(s, h, clean, run_start, &run_len);
            if (free) {
                run_start = b;
                run_len = 1;
            }
        }
        try flushPunchRun(s, h, clean, run_start, &run_len);
    }
}

/// The pass over the whole disk in its own order: what the file-order pass cannot reach, free
/// blocks before their punch, metadata, and blocks no file names. Skips sparse holes (`nextData`)
/// and interior file/punched blocks already proven clean (`clean`). A block of `kept` holds names
/// or is the filesystem's own, and is scrubbed or checked already: the pass reads nothing of it, and
/// what lies before it ends there. Returns whether a private key was found that is cut.
fn overwriteTokens(
    gpa: std.mem.Allocator,
    s: StorageIo,
    h: io_mod.Handle,
    size: u64,
    tokens: []const []const u8,
    clean: ?*const std.DynamicBitSetUnmanaged,
    kept: *const std.DynamicBitSetUnmanaged,
) Error!bool {
    const chunk_blocks = 256;
    const chunk = chunk_blocks * block_size;
    const look = files.look_blocks * block_size;
    const buf = try gpa.alloc(u8, look + chunk + look);
    defer gpa.free(buf);
    var dirty: [chunk_blocks + 2 * files.look_blocks]bool = undefined;
    var cut = false;
    var at: u64 = 0;
    while (at < size) {
        // Where the next block of names is, as far as this turn reads.
        const near: usize = @intCast(@min(@as(u64, kept.bit_length), at / block_size + buf.len / block_size + 1));
        var stop_block: usize = @intCast(at / block_size);
        while (stop_block < near and !kept.isSet(stop_block)) stop_block += 1;
        const stop = if (stop_block < near) @min(size, @as(u64, stop_block) * block_size) else size;
        if (stop == at) {
            at += block_size;
            continue;
        }
        if (clean) |c| {
            var b: usize = @intCast(at / block_size);
            while (b < c.bit_length and c.isSet(b)) b += 1;
            const skipped = @as(u64, b) * block_size;
            if (skipped > at) {
                at = @min(size, skipped);
                continue;
            }
        }
        const next_off = (try s.nextData(h, at)) orelse break;
        const aligned = (next_off / block_size) * block_size;
        if (aligned > at) {
            at = aligned;
            continue;
        }
        var span: u64 = @min(chunk, stop - at);
        if (clean) |c| {
            const start_b: usize = @intCast(at / block_size);
            const max_b: usize = @intCast(@min(@as(u64, c.bit_length), (at + span) / block_size));
            var b = start_b;
            var clean_run: usize = 0;
            while (b < max_b) : (b += 1) {
                if (c.isSet(b)) {
                    clean_run += 1;
                    if (clean_run == 8) {
                        span = @as(u64, b + 1 - clean_run - start_b) * block_size;
                        break;
                    }
                } else {
                    clean_run = 0;
                }
            }
        }
        // What is found here is read whole, with what lies before it and after, up to a block of
        // names.
        var first: usize = @intCast(at / block_size);
        for (0..files.look_blocks) |_| {
            if (first == 0 or (first <= kept.bit_length and kept.isSet(first - 1))) break;
            first -= 1;
        }
        const base = @as(u64, first) * block_size;
        const got = try s.pread(h, buf[0..@intCast(@min(stop, at + span + look) - base)], base);
        const from: usize = @intCast(at - base);
        if (got <= from) break;
        const starts = @min(got, from + @as(usize, @intCast(span)));
        const dirty_blocks = (got + block_size - 1) / block_size;
        @memset(dirty[0..dirty_blocks], false);
        const found = files.scrubWindow(buf[0..got], from, starts, tokens, dirty[0..dirty_blocks]);
        if (found.changed) try writeDirty(s, h, buf[0..got], base, dirty[0..dirty_blocks]);
        if (found.cut) cut = true;
        at += starts - from;
    }
    return cut;
}

/// Writes back the blocks of `buf`, read at `at`, that `dirty` marks, each run of them in one
/// write: a block left as it was is not written, and stays shared with the disk it was cloned
/// from.
fn writeDirty(s: StorageIo, h: io_mod.Handle, buf: []const u8, at: u64, dirty: []const bool) Error!void {
    var b: usize = 0;
    while (b < dirty.len) {
        if (!dirty[b]) {
            b += 1;
            continue;
        }
        var e = b;
        while (e < dirty.len and dirty[e]) e += 1;
        const lo = b * block_size;
        if (lo >= buf.len) return;
        const hi = @min(buf.len, e * block_size);
        try s.pwrite(h, buf[lo..hi], at + lo);
        b = e;
    }
}

/// Whether any of `tokens` is anywhere in `bytes`: the simulator's and the tests' check.
pub fn holdsToken(bytes: []const u8, tokens: []const []const u8) bool {
    for (tokens) |t| {
        // Each turn looks at one place the prefix is at, past the last.
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, at, t)) |i| : (at = i + 1) {
            if (token_forms.tokenEnd(bytes, i, t) != null) return true;
        }
    }
    return false;
}

const testing = std.testing;

test {
    _ = @import("scrub_fuzz_test.zig");
    _ = @import("scrub_groups.zig");
    _ = @import("scrub_links_test.zig");
    _ = @import("scrub_names_test.zig");
    _ = @import("scrub_pem_test.zig");
    _ = @import("scrub_sqlite_test.zig");
    _ = @import("scrub_stars_test.zig");
}
const image = @import("image.zig");

test "the scrub replays the journal, punches free blocks and overwrites tokens" {
    const gpa = testing.allocator;
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const blocks = 64;
    const disk = try gpa.alloc(u8, blocks * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    // A login file at block 30 holds a token; block 31, freed, an older one; a transcript at 32
    // quotes it across its end.
    const tok = "RAVINETOK-";
    @memcpy(disk[30 * block_size ..][0..14], "RAVINETOK-v2ab");
    @memcpy(disk[31 * block_size ..][0..14], "RAVINETOK-v1zz");
    @memcpy(disk[33 * block_size - 5 ..][0..14], "RAVINETOK-v2ab");
    image.setBlockUsed(logical, 30, true);
    image.setBlockUsed(logical, 32, true);
    image.setBlockUsed(logical, 33, true);
    image.setBlockUsed(disk, 31, true);
    // The bitmap's new version is only in the journal.
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    try scrub(gpa, s, h, &.{tok});
    const out = sim.contents("fork.tmp").?;
    try testing.expect(!holdsToken(out, &.{tok}));
    try testing.expect(image.blockUsed(out, 30));
    try testing.expect(!image.blockUsed(out, 31));
    try testing.expect(std.mem.allEqual(u8, out[31 * block_size ..][0..block_size], 0));
    try testing.expect(j.super(out).?.start == 0);
}

fn testImage() ![]u8 {
    const disk = try testing.allocator.alloc(u8, 64 * block_size);
    try image.format(disk, true);
    return disk;
}

/// Runs the scrub over `disk` on a simulated machine; returns the scrubbed bytes.
fn scrubbed(sim: *io_mod.SimStorageIo, disk: []const u8, toks: []const []const u8) ![]const u8 {
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, disk, 0);
    try scrub(testing.allocator, s, h, toks);
    return sim.contents("fork.tmp") orelse error.TestUnexpectedResult;
}

test "the scrub keeps the superblocks' checksums whole" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const disk = try testImage();
    defer testing.allocator.free(disk);
    image.sealAll(disk);
    const logical = try testing.allocator.dupe(u8, disk);
    defer testing.allocator.free(logical);
    image.setBlockUsed(logical, 40, true);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(testing.allocator);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, testing.allocator);
    // The guest's ext4 seals what it writes: a journal that needs recovery.
    const sb = disk[1024..2048];
    std.mem.writeInt(u32, sb[0x60..0x64], ext4.le32(sb, 0x60) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(sb);
    meta_csum.sealJournalSuper(disk[image.journal_block * block_size ..][0..1024]);
    const out = try scrubbed(&sim, disk, &.{"RAVINETOK-"});
    try testing.expect(ext4.le32(out[1024..2048], 0x60) & ext4.incompat_recover == 0);
    try testing.expect(meta_csum.superOk(out[1024..2048]));
    try testing.expect(meta_csum.journalSuperOk(out[image.journal_block * block_size ..][0..1024]));
}

/// A made-up line of a key, as long as OpenSSL writes them.
const rsa_line = "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0";

test "the scrub removes main's host keys, its agents' login files and private keys anywhere" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const root = image.root_block;
    try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
    try image.makeDir(d, 14, 41, 13, 40, "ssh");
    const pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nb3BlbnNzaC1rZXk+/AAA=\n-----END OPENSSH PRIVATE KEY-----\n";
    try image.makeFile(d, 15, 42, 41, "ssh_host_ed25519_key", pem);
    try image.makeFile(d, 16, 43, 41, "ssh_host_ed25519_key.pub", "ssh-ed25519 AAAApublic host");
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeDir(d, 18, 45, 17, 44, ".claude");
    try image.makeFile(d, 19, 46, 45, ".credentials.json", "{\"t\":\"credsecret-claude\"}");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "{\"k\":\"claudejsonsecret\"}");
    try image.makeDir(d, 21, 48, image.root_ino, root, "home");
    try image.makeDir(d, 22, 49, 21, 48, "ana");
    try image.makeDir(d, 23, 50, 22, 49, ".codex");
    try image.makeFile(d, 24, 51, 50, "auth.json", "{\"k\":\"codexsecret\"}");
    // A transcript quoting a private key.
    try image.makeFile(d, 25, 52, root, "notes.txt", "said: -----BEGIN RSA PRIVATE KEY-----\n" ++ rsa_line ++ "\nTUlJRXBRSUJBQUtD+/=\n-----END RSA PRIVATE KEY----- ok");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    for ([_][]const u8{ "b3BlbnNzaC1rZXk", "credsecret", "claudejsonsecret", "codexsecret", "TUlJRXBRSUJBQUtD", "BEGIN RSA PRIVATE" }) |secret| {
        if (std.mem.indexOf(u8, out, secret) != null) {
            std.debug.print("still there: {s}\n", .{secret});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, out, "ssh-ed25519 AAAApublic host") != null);
    var it: ext4.Dirents = .{ .block = out[41 * block_size ..][0..block_size] };
    var names: usize = 0;
    while (try it.next()) |e| {
        try testing.expect(!std.mem.eql(u8, e.name, "ssh_host_ed25519_key"));
        names += 1;
    }
    try testing.expectEqual(@as(usize, 1), names);
}

test "the scrub passes over a file where it looks for a directory" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const root = image.root_block;
    // `/etc/ssh` a file, `/root/.codex` another, and one more among the homes.
    try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
    try image.makeFile(d, 14, 41, 40, "ssh", "no directory");
    try image.makeDir(d, 15, 42, image.root_ino, root, "root");
    try image.makeFile(d, 16, 48, 42, ".codex", "no folder");
    try image.makeFile(d, 17, 43, 42, ".claude.json", "{\"k\":\"claudejsonsecret\"}");
    try image.makeDir(d, 18, 44, image.root_ino, root, "home");
    try image.makeFile(d, 19, 45, 44, "README", "the homes");
    try image.makeDir(d, 20, 46, 18, 44, "ana");
    try image.makeFile(d, 21, 47, 46, ".claude.json", "{\"k\":\"anasecret\"}");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    for ([_][]const u8{ "claudejsonsecret", "anasecret" }) |secret| try testing.expect(std.mem.indexOf(u8, out, secret) == null);
    for ([_][]const u8{ "no directory", "no folder", "the homes" }) |kept| try testing.expect(std.mem.indexOf(u8, out, kept) != null);
}

/// Gives directory block `b` its one record, of no inode, and marks the block in use.
fn emptyDirBlock(d: []u8, b: u64) void {
    const raw = d[@intCast(b * block_size)..][0..block_size];
    @memset(raw, 0);
    std.mem.writeInt(u16, raw[4..6], block_size, .little);
    image.setBlockUsed(d, b, true);
}

test "the scrub finds the secrets of directories in many pieces" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const pieces = 100;
    const d = try testing.allocator.alloc(u8, (64 + 4 * pieces) * block_size);
    defer testing.allocator.free(d);
    try image.format(d, true);
    const root = image.root_block;
    try image.makeDir(d, 13, 40, image.root_ino, root, "root");
    try image.makeDir(d, 14, 41, image.root_ino, root, "etc");
    try image.makeDir(d, 15, 42, 14, 41, "ssh");
    // The blocks of `/root` and of `/etc/ssh`, none next to another; the names are in the last.
    var last: [2]u64 = undefined;
    for ([_]u32{ 13, 15 }, 0..) |ino, k| {
        var runs: [pieces]image.Run = undefined;
        for (&runs, 0..) |*run, i| {
            run.* = .{ .start = 64 + 4 * i + 2 * k, .len = 1 };
            emptyDirBlock(d, run.start);
        }
        last[k] = runs[pieces - 1].start;
        image.setBlockUsed(d, 50 + k, true);
        image.writeInodeTree(d, ino, 0x41ED, pieces * block_size, 2, 50 + k, &runs, 1);
    }
    try image.makeFile(d, 16, 52, last[0], ".claude.json", "{\"k\":\"claudejsonsecret\"}");
    try image.makeFile(d, 17, 53, last[1], "ssh_host_ed25519_key", "hostkeysecret");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    for ([_][]const u8{ "claudejsonsecret", "hostkeysecret" }) |secret| try testing.expect(std.mem.indexOf(u8, out, secret) == null);
}

test "a directory of more blocks than the scrub reads is a broken directory" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const long = 4097;
    const d = try testing.allocator.alloc(u8, (64 + long) * block_size);
    defer testing.allocator.free(d);
    try image.format(d, true);
    try image.makeDir(d, 13, 64, image.root_ino, image.root_block, "root");
    image.writeInode(d, 13, 0x41ED, long * block_size, 2, 64, long, 1);
    for (64..64 + long) |b| emptyDirBlock(d, b);
    try testing.expectError(error.Dirent, scrubbed(&sim, d, &.{"RAVINETOK-"}));
}

test "the scrub finds a token split across a file's blocks that are not next to each other" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    image.writeInodeExtents(d, 26, 0x8180, 2 * block_size, 1, &.{ .{ 53, 1 }, .{ 55, 1 } }, 1);
    image.setInodeUsed(d, 26, true);
    for ([_]u64{ 53, 54, 55 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memcpy(d[54 * block_size - 7 ..][0..7], "RAVINET");
    @memcpy(d[55 * block_size ..][0..15], "OK-v1fragsecret");
    @memset(d[54 * block_size ..][0..block_size], 'x');
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expectEqualStrings("RAVINET", out[54 * block_size - 7 ..][0..7]);
    try testing.expectEqualStrings("OK-" ++ "************", out[55 * block_size ..][0..15]);
}

test "the scrub empties the blocks of files on the orphan list" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // A login file renamed over while a program held it open: no name, blocks still in use.
    image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
    image.setInodeUsed(d, 27, true);
    image.setBlockUsed(d, 56, true);
    @memcpy(d[56 * block_size ..][0..20], "{\"r\":\"orphansecret\"}");
    std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "orphansecret") == null);
}

/// A file of 9 blocks that starts with `head`: it wrote its first, and was given the others by
/// `fallocate` and never wrote them, one of which held an earlier login file.
fn neverWritten(head: []const u8) !void {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    image.writeInodeExtents(d, 26, 0x8180, 9 * block_size, 1, &.{ .{ 50, 1 }, .{ 51, 32768 + 8 } }, 1);
    image.setInodeUsed(d, 26, true);
    for (50..59) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "system.journal", 1);
    @memcpy(d[50 * block_size ..][0..head.len], head);
    @memcpy(d[53 * block_size ..][0..21], "{\"r\":\"earliersecret\"}");
    // One in a free block goes with the punch of free blocks.
    @memcpy(d[60 * block_size ..][0..17], "{\"r\":\"freesecret\"");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "freesecret") == null);
    try testing.expectEqualStrings(head, out[50 * block_size ..][0..head.len]);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, out, "earliersecret"));
}

test "what a block held before a file was given it goes, when the file never wrote it" {
    try neverWritten("LPKSHHRH-is a log");
}

test "what a block held before a database was given it goes, when the database never wrote it" {
    var head: [100]u8 = @splat(0);
    @memcpy(head[0..16], "SQLite format 3\x00");
    @memcpy(head[16..24], &[_]u8{ 0x10, 0, 1, 1, 0, 64, 32, 32 });
    head[31] = 9;
    try neverWritten(&head);
}

test "a journal that replays a broken superblock fails the scrub, and frees what it held once" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const disk = try testImage();
    defer testing.allocator.free(disk);
    const logical = try testing.allocator.dupe(u8, disk);
    defer testing.allocator.free(logical);
    // The journal holds block 0 with its superblock's magic gone.
    @memset(logical[1024 + 56 ..][0..2], 0);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(testing.allocator);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{0}, &touched, testing.allocator);
    try testing.expectError(error.NotExt4, scrubbed(&sim, disk, &.{"RAVINETOK-"}));
}

test "an orphan list that loops or names no inode fails the scrub" {
    for ([_]u32{ 27, 9999 }) |next| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
        image.setInodeUsed(d, 27, true);
        std.mem.writeInt(u32, d[(image.itable_block * block_size) + 26 * image.inode_size + 20 ..][0..4], next, .little);
        std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
        try testing.expectError(error.Orphans, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    }
}

test "orphan_present on a filesystem with no orphan file is refused" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    std.mem.writeInt(u32, d[1024 + 0x64 ..][0..4], ext4.le32(d[1024..2048], 0x64) | ext4.ro_orphan_present, .little);
    try testing.expectError(error.Feature, scrubbed(&sim, d, &.{"RAVINETOK-"}));
}

/// The orphan file's inode and its one block, as mke2fs places them: inode 12 of generation 5.
const orphan_ino = 12;
const orphan_gen = 5;
const orphan_block = 57;

/// A disk with an orphan file whose entries are `slots`, its block's magic `magic`, and, when
/// `csum`, metadata checksums with the block's own, which is broken when `bad_sum`. Inode 27, a
/// login file renamed over while a program held it open, is on the orphan file alone.
fn orphanFileDisk(d: []u8, slots: []const u32, magic: u32, csum: bool, bad_sum: bool) void {
    orphanFileDiskWith(d, slots, magic, csum, bad_sum, true);
}

/// As `orphanFileDisk`, with orphan_present set when `present`.
fn orphanFileDiskWith(d: []u8, slots: []const u32, magic: u32, csum: bool, bad_sum: bool, present: bool) void {
    const sb = d[1024..2048];
    std.mem.writeInt(u32, sb[0x5C..0x60], ext4.le32(sb, 0x5C) | ext4.compat_orphan_file, .little);
    if (present) std.mem.writeInt(u32, sb[0x64..0x68], ext4.le32(sb, 0x64) | ext4.ro_orphan_present, .little);
    std.mem.writeInt(u32, sb[0x280..0x284], orphan_ino, .little);
    image.writeInode(d, orphan_ino, 0x8180, block_size, 1, orphan_block, 1, orphan_gen);
    image.setInodeUsed(d, orphan_ino, true);
    image.setBlockUsed(d, orphan_block, true);
    image.writeInode(d, 27, 0x8180, 20, 0, 56, 1, 1);
    image.setInodeUsed(d, 27, true);
    image.setBlockUsed(d, 56, true);
    @memcpy(d[56 * block_size ..][0..20], "{\"r\":\"orphansecret\"}");
    const ob = d[orphan_block * block_size ..][0..block_size];
    @memset(ob, 0);
    for (slots, 0..) |ino, i| std.mem.writeInt(u32, ob[i * 4 ..][0..4], ino, .little);
    std.mem.writeInt(u32, ob[ext4.orphan_block_magic_at..][0..4], magic, .little);
    if (csum) {
        image.sealAll(d);
        meta_csum.sealOrphanBlock(meta_csum.seed(sb), orphan_ino, orphan_gen, orphan_block, ob);
        if (bad_sum) ob[block_size - 1] ^= 1;
        meta_csum.sealSuper(sb);
    }
}

test "the scrub empties the blocks of files on the orphan file alone, and its checksums hold" {
    for ([_]bool{ false, true }) |csum| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        // Slot 3 names 30, a free inode: the orphan file is written outside the journal and can
        // still name a file whose deletion the journal replayed.
        orphanFileDisk(d, &.{ 0, 0, 27, 30 }, ext4.orphan_block_magic, csum, false);
        const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
        try testing.expect(std.mem.indexOf(u8, out, "orphansecret") == null);
        try testing.expect(!image.blockUsed(out, 56) or std.mem.allEqual(u8, out[56 * block_size ..][0..block_size], 0));
        // The orphan file is left for the fork's kernel, as it was.
        try testing.expectEqualSlices(u8, d[orphan_block * block_size ..][0..block_size], out[orphan_block * block_size ..][0..block_size]);
        if (csum) {
            const sb = out[1024..2048];
            try testing.expect(meta_csum.superOk(sb));
            try testing.expect(meta_csum.orphanBlockOk(meta_csum.seed(sb), orphan_ino, orphan_gen, orphan_block, out[orphan_block * block_size ..][0..block_size]));
        }
    }
}

test "an orphan file with a wrong magic, a wrong checksum or an inode past the filesystem fails the scrub" {
    const Case = struct { slots: []const u32, magic: u32, csum: bool, bad_sum: bool, err: anyerror };
    const cases = [_]Case{
        .{ .slots = &.{27}, .magic = 0x0b10ca05, .csum = false, .bad_sum = false, .err = error.Orphans },
        .{ .slots = &.{27}, .magic = ext4.orphan_block_magic, .csum = true, .bad_sum = true, .err = error.Checksum },
        .{ .slots = &.{ 27, 9999 }, .magic = ext4.orphan_block_magic, .csum = false, .bad_sum = false, .err = error.Orphans },
    };
    for (cases) |c| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDisk(d, c.slots, c.magic, c.csum, c.bad_sum);
        try testing.expectError(c.err, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    }
}

test "an orphan file that is empty, has a hole, no link, or whose size is not its blocks fails the scrub" {
    const Shape = enum { empty, part_block, hole, short_map, past_size, no_link };
    for (std.enums.values(Shape)) |shape| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDisk(d, &.{27}, ext4.orphan_block_magic, false, false);
        image.setBlockUsed(d, orphan_block + 1, true);
        switch (shape) {
            .empty => image.writeInode(d, orphan_ino, 0x8180, 0, 1, 0, 0, orphan_gen),
            .part_block => image.writeInode(d, orphan_ino, 0x8180, block_size - 8, 1, orphan_block, 1, orphan_gen),
            // Its one block mapped at logical block 1: block 0 is a hole.
            .hole => {
                image.writeInode(d, orphan_ino, 0x8180, 2 * block_size, 1, orphan_block, 1, orphan_gen);
                std.mem.writeInt(u32, inodeBytes(d, orphan_ino)[40 + 12 ..][0..4], 1, .little);
            },
            .short_map => image.writeInode(d, orphan_ino, 0x8180, 2 * block_size, 1, orphan_block, 1, orphan_gen),
            // mke2fs gives the orphan file one link; one with none is a deleted file.
            .no_link => image.writeInode(d, orphan_ino, 0x8180, block_size, 0, orphan_block, 1, orphan_gen),
            .past_size => {
                @memcpy(d[(orphan_block + 1) * block_size ..][0..block_size], d[orphan_block * block_size ..][0..block_size]);
                image.writeInode(d, orphan_ino, 0x8180, block_size, 1, orphan_block, 2, orphan_gen);
            },
        }
        if (scrubbed(&sim, d, &.{"RAVINETOK-"})) |_| {
            std.debug.print("shape {t}\n", .{shape});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Orphans, err);
    }
}

test "an orphan file is checked even with no orphan in it, and a forged one fails the scrub" {
    // A sound orphan file with orphan_present clear: read, and the scrub goes on.
    {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDiskWith(d, &.{}, ext4.orphan_block_magic, true, false, false);
        _ = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    }
    // The inode the superblock names, a file of anything else: its blocks have no magic, or
    // its checksums fail. Never passed over as an orphan file.
    for ([_]struct { magic: u32, bad_sum: bool, err: anyerror }{
        .{ .magic = 0, .bad_sum = false, .err = error.Orphans },
        .{ .magic = ext4.orphan_block_magic, .bad_sum = true, .err = error.Checksum },
    }) |c| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        orphanFileDiskWith(d, &.{}, c.magic, true, c.bad_sum, false);
        try testing.expectError(c.err, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    }
}

/// A file of two blocks, 53 and 55, with block 54 between them another file's.
fn twoBlockFile(d: []u8) !void {
    image.writeInodeExtents(d, 26, 0x8180, 2 * block_size, 1, &.{ .{ 53, 1 }, .{ 55, 1 } }, 1);
    image.setInodeUsed(d, 26, true);
    for ([_]u64{ 53, 54, 55 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[54 * block_size ..][0..block_size], 'x');
}

test "a token whose whole prefix ends one block and whose body starts another is overwritten" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try twoBlockFile(d);
    @memcpy(d[54 * block_size - 10 ..][0..10], "RAVINETOK-");
    @memcpy(d[55 * block_size ..][0..12], "v1bodysecret");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "bodysecret") == null);
}

test "a private key across a file's blocks goes, and the text after it stays" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try twoBlockFile(d);
    const key = "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAkeybodyone1+/" ++ rsa_line ++ "\nAAAAkeybodytwo==\n-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT";
    const split = 40;
    @memcpy(d[54 * block_size - split ..][0..split], key[0..split]);
    @memcpy(d[55 * block_size ..][0 .. key.len - split], key[split..]);
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "keybodyone") == null);
    try testing.expect(std.mem.indexOf(u8, out, "keybodytwo") == null);
    try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
}

fn inodeBytes(d: []u8, ino: u32) []u8 {
    return d[image.itable_block * block_size + (ino - 1) * image.inode_size ..][0..image.inode_size];
}

test "secrets are removed as ext4 removes files, and every checksum holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const root = image.root_block;
    try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
    try image.makeDir(d, 14, 41, 13, 40, "ssh");
    try image.makeFile(d, 15, 42, 41, "ssh_host_rsa_key", "hostkeysecret");
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeDir(d, 18, 45, 17, 44, ".codex");
    try image.makeFile(d, 19, 46, 45, "auth.json", "codexsecret");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "claudesecret");
    // A second name of the same file, which stays as an empty file.
    try image.addEntry(d, root, 20, "backup.json", 1);
    std.mem.writeInt(u16, inodeBytes(d, 20)[26..28], 2, .little);
    image.sealAll(d);
    const out = try testing.allocator.dupe(u8, try scrubbed(&sim, d, &.{"RAVINETOK-"}));
    defer testing.allocator.free(out);
    for ([_][]const u8{ "hostkeysecret", "codexsecret", "claudesecret" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, out, secret) == null);
    }
    const osb = out[1024..2048];
    try image.expectSealed(out);
    // Each removed file is on the orphan list with no size: the fork's kernel deletes the two
    // with no name left and empties the one that keeps its second name.
    var on_list: [3]u32 = undefined;
    var n: usize = 0;
    var ino = ext4.le32(osb, 0xE8);
    while (ino != 0 and n < on_list.len) : (n += 1) {
        on_list[n] = ino;
        const b = inodeBytes(out, ino);
        try testing.expectEqual(@as(u32, 0), ext4.le32(b, 4));
        ino = ext4.le32(b, 20);
    }
    try testing.expectEqual(@as(u32, 0), ino);
    std.mem.sort(u32, on_list[0..n], {}, std.sort.asc(u32));
    try testing.expectEqualSlices(u32, &.{ 15, 19, 20 }, on_list[0..n]);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, inodeBytes(out, 15)[26..28], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, inodeBytes(out, 20)[26..28], .little));
    // The names are gone from their blocks; the second name stays.
    var it: ext4.Dirents = .{ .block = out[44 * block_size ..][0..block_size] };
    while (try it.next()) |e| try testing.expect(!std.mem.eql(u8, e.name, ".claude.json"));
    var it2: ext4.Dirents = .{ .block = out[root * block_size ..][0..block_size] };
    var kept = false;
    while (try it2.next()) |e| kept = kept or std.mem.eql(u8, e.name, "backup.json");
    try testing.expect(kept);
}

/// A `metadata_csum` disk with `/root/.claude.json`; its directory block's tail is as `tail` says.
const Tail = enum { none, good, bad };

fn checksummedLogin(d: []u8, tail: Tail) !void {
    try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
    try image.makeFile(d, 20, 47, 44, ".claude.json", "claudesecret");
    const blk = d[44 * block_size ..][0..block_size];
    const no_tail = blk.*;
    image.sealAll(d);
    switch (tail) {
        .none => blk.* = no_tail,
        .good => {},
        .bad => blk[block_size - 4] ^= 1,
    }
}

test "on a checksummed filesystem, a directory block with no checksum tail or a bad one fails the scrub" {
    for ([_]Tail{ .none, .bad }) |tail| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        try checksummedLogin(d, tail);
        try testing.expectError(error.Checksum, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    }
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try checksummedLogin(d, .good);
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "claudesecret") == null);
}

/// A file at blocks 30 and on holding `bytes`.
fn bigFile(d: []u8, bytes: []const u8) !void {
    const n = (bytes.len + block_size - 1) / block_size;
    image.writeInodeExtents(d, 26, 0x8180, bytes.len, 1, &.{.{ 30, n }}, 1);
    image.setInodeUsed(d, 26, true);
    for (30..30 + n) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "keys.txt", 1);
    @memcpy(d[30 * block_size ..][0..bytes.len], bytes);
}

test "a private key longer than 16 KiB goes whole, and the text after it stays" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "notes\n-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00FF\n\n");
    while (text.items.len < 24 * 1024) try text.appendSlice(testing.allocator, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0123456789+/\n");
    try text.appendSlice(testing.allocator, "-----END RSA PRIVATE KEY-----\nKEEP THIS TEXT\n");
    try bigFile(d, text.items);
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "QUJDREVG") == null);
    try testing.expect(std.mem.indexOf(u8, out, "PRIVATE KEY") == null);
    try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
}

test "a private key with no end goes as far as a key can, and refuses no fork" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testing.allocator.alloc(u8, 112 * block_size);
    defer testing.allocator.free(d);
    try image.format(d, true);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "-----BEGIN RSA PRIVATE KEY-----\n");
    while (text.items.len < 72 * block_size) try text.appendSlice(testing.allocator, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0123456789+/\n");
    try bigFile(d, text.items[0 .. 72 * block_size]);
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    const body = out[30 * block_size ..][0..files.pem.span_max];
    try testing.expect(std.mem.indexOf(u8, body, "QUJDREVG") == null);
    try testing.expect(std.mem.indexOf(u8, body, "PRIVATE KEY") == null);
}

test "an orphan list that names a free inode fails the scrub" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Inode 27 is free: not in the inode bitmap, all zeros.
    std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 27, .little);
    try testing.expectError(error.Orphans, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    // In the bitmap, but with no mode: as free.
    var sim2 = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim2.deinit();
    image.setInodeUsed(d, 27, true);
    try testing.expectError(error.Orphans, scrubbed(&sim2, d, &.{"RAVINETOK-"}));
}

test "a private key with punctuation in its body goes whole, in one block or across two" {
    for ([_]usize{ 100, block_size - 30 }) |at| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.appendNTimes(testing.allocator, 'n', at);
        try text.appendSlice(testing.allocator, "\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAone" ++ rsa_line ++ "\n# comment; (x)!?\n" ++ rsa_line ++ "\nAAAAtwo\n-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT\n");
        try bigFile(d, text.items);
        const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
        for ([_][]const u8{ "AAAAone", "TUlJ", "AAAAtwo", "PRIVATE KEY" }) |left| {
            if (std.mem.indexOf(u8, out, left) != null) {
                std.debug.print("still there at {d}: {s}\n", .{ at, left });
                return error.TestUnexpectedResult;
            }
        }
        // It is no part of the key.
        try testing.expect(std.mem.indexOf(u8, out, "# comment; (x)!?") != null);
        try testing.expect(std.mem.indexOf(u8, out, "KEEP THIS TEXT") != null);
    }
}

test "a key's end line across the edge of a window is read whole, and the text after it stays" {
    // The file-order pass reads 64 blocks at a time, and scans up to five short of their end.
    const cutoff = 59 * block_size;
    for ([_]usize{ 0, 1, 3, 8, 9, 40 }) |k| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testing.allocator.alloc(u8, 112 * block_size);
        defer testing.allocator.free(d);
        try image.format(d, true);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.appendNTimes(testing.allocator, 'n', cutoff - 12 * 1024);
        try text.appendSlice(testing.allocator, "\n-----BEGIN OPENSSH PRIVATE KEY-----\n");
        // Its last line is as long as the place of its end line asks.
        while (text.items.len < cutoff - k - 200) try text.appendSlice(testing.allocator, rsa_line ++ "\n");
        for (text.items.len..cutoff - k - 1) |i| try text.append(testing.allocator, rsa_line[i % rsa_line.len]);
        try text.append(testing.allocator, '\n');
        try text.appendSlice(testing.allocator, "-----END OPENSSH PRIVATE KEY-----\nKEEP THIS TEXT\n");
        // More of the file, so a window ends inside the key.
        try text.appendNTimes(testing.allocator, 't', 2 * block_size);
        try bigFile(d, text.items);
        const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
        try testing.expect(std.mem.indexOf(u8, out, "TUlJ") == null);
        try testing.expect(std.mem.indexOf(u8, out, "PRIVATE KEY") == null);
        if (std.mem.indexOf(u8, out, "KEEP THIS TEXT\n") == null) {
            std.debug.print("text after the key lost with its end line {d} bytes before the edge\n", .{k});
            return error.TestUnexpectedResult;
        }
    }
}

/// Makes file `ino` a regular file mapped by ext2's block map, not extents, as mke2fs makes the
/// resize inode: `direct` its first twelve blocks (0 a hole), then single, double and triple
/// indirect blocks.
fn blockMapFile(d: []u8, ino: u32, size: u64, direct: []const u32, ind: u32, dind: u32, tind: u32) void {
    image.writeInode(d, ino, 0x8180, size, 1, 0, 0, 1);
    const b = inodeBytes(d, ino);
    std.mem.writeInt(u32, b[32..36], 0, .little);
    @memset(b[40..100], 0);
    for (direct, 0..) |p, i| std.mem.writeInt(u32, b[40 + 4 * i ..][0..4], p, .little);
    std.mem.writeInt(u32, b[40 + 48 ..][0..4], ind, .little);
    std.mem.writeInt(u32, b[40 + 52 ..][0..4], dind, .little);
    std.mem.writeInt(u32, b[40 + 56 ..][0..4], tind, .little);
    image.setInodeUsed(d, ino, true);
}

/// Writes pointer `i` of the index block `b`.
fn pointTo(d: []u8, b: u64, i: usize, to: u32) void {
    std.mem.writeInt(u32, d[b * block_size + 4 * i ..][0..4], to, .little);
}

test "a file mapped by indirect blocks, as the resize inode, is read in its own order and left as it is" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Inode 7: one double indirect block (40), one indirect block (41), three leaves out of order.
    blockMapFile(d, 7, 4299210752, &.{}, 0, 40, 0);
    pointTo(d, 40, 0, 41);
    for ([_]u32{ 44, 42, 43 }, 0..) |leaf, i| pointTo(d, 41, i, leaf);
    for (40..45) |b| image.setBlockUsed(d, b, true);
    for (42..45) |b| @memset(d[b * block_size ..][0..block_size], @intCast(b));
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expectEqualSlices(u8, d[40 * block_size .. 45 * block_size], out[40 * block_size .. 45 * block_size]);
}

test "a token split between a direct block and the first indirect one is overwritten" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    // Logical block 11 at 45, logical block 12 through the indirect block 46 at 47.
    var direct: [12]u32 = @splat(0);
    direct[11] = 45;
    blockMapFile(d, 26, 13 * block_size, &direct, 46, 0, 0);
    pointTo(d, 46, 0, 47);
    for (45..48) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[45 * block_size ..][0..block_size], 'x');
    @memcpy(d[46 * block_size - 7 ..][0..7], "RAVINET");
    @memcpy(d[47 * block_size ..][0..15], "OK-v1fragsecret");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expectEqualStrings("RAVINET", out[46 * block_size - 7 ..][0..7]);
    try testing.expectEqualStrings("OK-" ++ "************", out[47 * block_size ..][0..15]);
    // The indirect block keeps its pointer.
    try testing.expectEqual(@as(u32, 47), ext4.le32(out, 46 * block_size));
}

test "a hole between two blocks of a block-mapped file ends what reads on" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    blockMapFile(d, 26, 3 * block_size, &.{ 45, 0, 47 }, 0, 0, 0);
    for ([_]u64{ 45, 47 }) |b| image.setBlockUsed(d, b, true);
    try image.addEntry(d, image.root_block, 26, "chat.log", 1);
    @memset(d[45 * block_size ..][0..block_size], 'x');
    @memcpy(d[46 * block_size - 7 ..][0..7], "RAVINET");
    @memcpy(d[47 * block_size ..][0..12], "OK-v1keepers");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "OK-v1keepers") != null);
}

test "a block-mapped file with a pointer past the disk, or a tree that loops, fails the scrub" {
    const Case = enum { leaf_past, index_past, loop };
    for (std.enums.values(Case)) |case| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        switch (case) {
            .leaf_past => blockMapFile(d, 26, block_size, &.{9999}, 0, 0, 0),
            .index_past => blockMapFile(d, 26, 13 * block_size, &.{}, 9999, 0, 0),
            // A double indirect block whose every pointer is itself: read over and over.
            .loop => {
                blockMapFile(d, 26, 1 << 40, &.{}, 0, 40, 0);
                for (0..block_size / 4) |i| pointTo(d, 40, i, 40);
                image.setBlockUsed(d, 40, true);
            },
        }
        try testing.expectError(error.Extent, scrubbed(&sim, d, &.{"RAVINETOK-"}));
    }
}

/// A disk of 112 blocks with file 26 of `bytes` at block 30: `head`, then binary bytes, no `-`
/// among them, to `len`.
fn binaryDisk(head: []const u8, len: usize) ![]u8 {
    const d = try testing.allocator.alloc(u8, 112 * block_size);
    errdefer testing.allocator.free(d);
    try image.format(d, true);
    const bytes = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(bytes);
    for (bytes, 0..) |*b, i| {
        const v: u8 = @truncate(i *% 37 +% (i >> 9));
        b.* = if (v == '-') 0 else v;
    }
    @memcpy(bytes[0..head.len], head);
    try bigFile(d, bytes);
    return d;
}

test "a private key's markers in a program's bytes, with no key after them, are left as they are" {
    const heads = [_][]const u8{
        // libcrypto's .rodata: no end of line after the header, then no end line at all.
        "-----BEGIN ENCRYPTED PRIVATE KEY-----\x00\x00\x00Cannot decrypt PEM-encoded private key\x00",
        // sshd's and ssh-keygen's .rodata: the two markers, NUL bytes between.
        "-----BEGIN OPENSSH PRIVATE KEY-----\n\x00\x00\x00\x00-----END OPENSSH PRIVATE KEY-----\n\x00",
        "-----BEGIN OPENSSH PRIVATE KEY-------END OPENSSH PRIVATE KEY----\x00",
        // A .pyc: the header and its end of line, then marshaled bytes and no end line.
        "-----BEGIN OPENSSH PRIVATE KEY-----\nr\xa6\x00\x00\x00",
        // Python source: the marker as a literal.
        "    b\"-----BEGIN OPENSSH PRIVATE KEY-----\",\n",
    };
    for (heads) |head| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try binaryDisk(head, 76 * block_size);
        defer testing.allocator.free(d);
        const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
        try testing.expectEqualSlices(u8, d[30 * block_size ..][0 .. 76 * block_size], out[30 * block_size ..][0 .. 76 * block_size]);
    }
}

test "a private key goes whole with CR LF, a blank line, a header line, or a NUL on a later line" {
    const keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\r\n" ++ rsa_line ++ "\r\nZm9vYmFy\r\n-----END RSA PRIVATE KEY-----\r\n",
        "-----BEGIN PRIVATE KEY-----\n\n" ++ rsa_line ++ "\n-----END PRIVATE KEY-----\n",
        "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00FF\n\n" ++ rsa_line ++ "\n-----END RSA PRIVATE KEY-----\n",
        // Nothing shows where the lines beside the NUL start and end: they stay. The first eight
        // characters of the one before it show the end of the line above.
        "-----BEGIN OPENSSH PRIVATE KEY-----\n" ++ rsa_line ++ "\nAAAAabcd\x00" ++ "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5" ++ "\n" ++ rsa_line ++ "\nZm9vYmFy\n-----END OPENSSH PRIVATE KEY-----\n",
    };
    for (keys) |key| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        var text: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&text, "before {s}after", .{key});
        try image.makeFile(d, 26, 30, image.root_block, "key.pem", body);
        const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
        for ([_][]const u8{ "BEGIN", "TUlJ", "Zm9v", "PRIVATE KEY" }) |gone| {
            if (std.mem.indexOf(u8, out, gone) != null) {
                std.debug.print("still there: {s} of {s}\n", .{ gone, key[0..20] });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expect(std.mem.indexOf(u8, out, "before ") != null);
        try testing.expect(std.mem.indexOf(u8, out, "after") != null);
    }
}

test "the pass over the disk writes back only the blocks it changed" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    const size = 3 * 1024 * 1024;
    const bytes = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(bytes);
    @memset(bytes, 'x');
    // A token across the edge of two blocks, and one in the last block.
    const at = 1536 * 1024 - 6;
    @memcpy(bytes[at..][0..21], "ghp_0123456789abcdef ");
    @memcpy(bytes[size - 30 ..][0..21], "ghp_fedcba9876543210 ");
    try s.pwrite(h, bytes, 0);
    try s.fullsync(h);
    _ = try overwriteTokens(testing.allocator, s, h, size, &.{"ghp_"}, null, &.{});
    var written: usize = 0;
    for (sim.pending.items) |ch| switch (ch) {
        .write => |w| {
            try testing.expect(w.off % block_size == 0 and w.bytes.len % block_size == 0);
            written += w.bytes.len;
        },
        .entry => {},
    };
    try testing.expectEqual(@as(usize, 3 * block_size), written);
    const out = sim.contents("fork.tmp").?;
    try testing.expect(!holdsToken(out, &.{"ghp_"}));
    try testing.expectEqual(@as(usize, size - 42), std.mem.count(u8, out, "x"));
}

test "a block-mapped file whose data names one of its own index blocks fails the scrub, the block untouched" {
    const Case = enum { direct_names_indirect, leaf_names_double };
    for (std.enums.values(Case)) |case| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        const index_block: u64 = switch (case) {
            // Logical block 0 is the single indirect block itself.
            .direct_names_indirect => blk: {
                blockMapFile(d, 26, 13 * block_size, &.{46}, 46, 0, 0);
                pointTo(d, 46, 0, 47);
                image.setBlockUsed(d, 47, true);
                break :blk 46;
            },
            // A leaf of the double indirect block's tree is that block.
            .leaf_names_double => blk: {
                blockMapFile(d, 26, 1 << 30, &.{}, 0, 40, 0);
                pointTo(d, 40, 0, 41);
                pointTo(d, 41, 0, 40);
                image.setBlockUsed(d, 41, true);
                break :blk 40;
            },
        };
        image.setBlockUsed(d, index_block, true);
        @memcpy(d[index_block * block_size + 2048 ..][0..17], "RAVINETOK-v1inner");
        try image.addEntry(d, image.root_block, 26, "chat.log", 1);
        const before = d[index_block * block_size ..][0..block_size].*;
        try testing.expectError(error.Extent, scrubbed(&sim, d, &.{"RAVINETOK-"}));
        const s = sim.storage();
        const h = try s.open("fork.tmp");
        defer s.close(h);
        var after: [block_size]u8 = undefined;
        try s.preadExact(h, &after, index_block * block_size);
        try testing.expectEqualSlices(u8, &before, &after);
    }
}

test "B10: login_token_prefixes covers OpenAI API key prefixes" {
    var has_proj = false;
    var has_svc = false;
    for (login_token_prefixes) |p| {
        if (std.mem.eql(u8, p, "sk-proj-")) has_proj = true;
        if (std.mem.eql(u8, p, "sk-svcacct-")) has_svc = true;
    }
    try testing.expect(has_proj);
    try testing.expect(has_svc);
}

test "a file in more than four thousand pieces does not refuse the fork" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const pieces = 5000;
    const per_leaf = 340;
    const leaves = (pieces + per_leaf - 1) / per_leaf;
    const first = 64;
    const d = try testing.allocator.alloc(u8, (first + 2 * pieces) * block_size);
    defer testing.allocator.free(d);
    try image.format(d, true);
    // A database written here and there: every block of the file is apart from the next. The tree is
    // its root, one index block (30), and its leaves (31 on).
    image.writeInode(d, 26, 0x8180, pieces * block_size, 1, 0, 0, 1);
    image.setInodeUsed(d, 26, true);
    const put16 = struct {
        fn f(b: []u8, o: usize, v: usize) void {
            std.mem.writeInt(u16, b[o..][0..2], @intCast(v), .little);
        }
    }.f;
    const put32 = struct {
        fn f(b: []u8, o: usize, v: usize) void {
            std.mem.writeInt(u32, b[o..][0..4], @intCast(v), .little);
        }
    }.f;
    const root = inodeBytes(d, 26)[40..100];
    put16(root, 2, 1);
    put16(root, 6, 2);
    put32(root, 16, 30);
    const top = d[30 * block_size ..][0..block_size];
    put16(top, 0, 0xF30A);
    put16(top, 2, leaves);
    put16(top, 4, per_leaf);
    put16(top, 6, 1);
    for (0..leaves) |l| {
        put32(top, 12 + 12 * l, l * per_leaf);
        put32(top, 16 + 12 * l, 31 + l);
        const leaf = d[(31 + l) * block_size ..][0..block_size];
        const n = @min(per_leaf, pieces - l * per_leaf);
        put16(leaf, 0, 0xF30A);
        put16(leaf, 2, n);
        put16(leaf, 4, per_leaf);
        for (0..n) |i| {
            put32(leaf, 12 + 12 * i, l * per_leaf + i);
            put16(leaf, 16 + 12 * i, 1);
            put32(leaf, 20 + 12 * i, first + 2 * (l * per_leaf + i));
        }
    }
    // A token across the last two pieces.
    const end = (first + 2 * (pieces - 1)) * block_size;
    @memcpy(d[end - block_size - 7 ..][0..7], "RAVINET");
    @memcpy(d[end..][0..15], "OK-v1fragsecret");
    const out = try scrubbed(&sim, d, &.{"RAVINETOK-"});
    try testing.expect(std.mem.indexOf(u8, out, "fragsecret") == null);
}

test "files that all say they hold the same blocks refuse the fork before each is read" {
    for ([_]bool{ true, false }) |by_extents| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const blocks = 1024;
        const d = try testing.allocator.alloc(u8, blocks * block_size);
        defer testing.allocator.free(d);
        try image.format(d, true);
        // Root inside writes 50 inodes that each hold the disk's last 960 blocks.
        for (12..62) |ino| {
            if (by_extents) {
                image.writeInode(d, @intCast(ino), 0x8180, 960 * block_size, 1, 64, 960, 1);
            } else {
                blockMapFile(d, @intCast(ino), 960 * block_size, &.{}, 40, 0, 0);
            }
            image.setInodeUsed(d, @intCast(ino), true);
        }
        if (!by_extents) for (0..960) |i| pointTo(d, 40, i, @intCast(64 + i));
        const reads = sim.op_calls[@backingInt(io_mod.Op.read)];
        if (scrubbed(&sim, d, &.{"RAVINETOK-"})) |_| return error.TestExpectedError else |err| try testing.expectEqual(error.Extent, err);
        // Blocks read one at a time are at most a few times the disk's.
        try testing.expect(sim.op_calls[@backingInt(io_mod.Op.read)] - reads < 6 * blocks);
    }
}

test "a prefix that packed bytes hold by chance stays, on both sides of it packed bytes alone, and a token goes whole" {
    var prng = std.Random.DefaultPrng.init(0x9ac);
    const r = prng.random();
    var kept: usize = 0;
    const rounds = 40;
    for (0..rounds) |_| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        try image.makeFile(d, 26, 30, image.root_block, "objects.pack", "");
        std.mem.writeInt(u32, inodeBytes(d, 26)[4..8], block_size, .little);
        const pack = d[30 * block_size ..][0..block_size];
        r.bytes(pack);
        // Each short prefix by itself among them, and a token as a program writes it.
        const short = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "ya29.", "xoxb-", "xoxp-" };
        for (short, 1..) |t, k| {
            @memcpy(pack[k * 256 ..][0..t.len], t);
            pack[k * 256 + t.len] = '\\';
        }
        const key = "ghp_0123456789abcdefghijABCDEFGHIJ012345";
        @memcpy(pack[3000..][0..key.len], key);
        pack[3000 + key.len] = 0xF7;
        const out = (try scrubbed(&sim, d, &login_token_prefixes))[30 * block_size ..][0..block_size];
        try testing.expect(std.mem.indexOf(u8, out, "0123456789abcdef") == null);
        for (short, 1..) |t, k| kept += @intFromBool(std.mem.eql(u8, out[k * 256 ..][0..t.len], t));
        // Nothing but those and the token changes.
        @memset(pack[3004..][0 .. key.len - 4], '*');
        for (short, 1..) |t, k| if (out[k * 256] == '*') @memset(pack[k * 256 ..][0..t.len], '*');
        try testing.expectEqualSlices(u8, pack, out);
    }
    // One in seven hundred looks like text on a side.
    try testing.expect(kept >= rounds * 8 - 3);
}

test "a folder elsewhere on the disk whose blocks cannot be read does not refuse the fork" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    try image.makeDir(d, 13, 40, image.root_ino, image.root_block, "broken");
    std.mem.writeInt(u32, inodeBytes(d, 13)[60..64], 9999, .little);
    try image.makeFile(d, 26, 30, image.root_block, "notes.txt", "RAVINETOK-v1abc");
    try testing.expect(!holdsToken(try scrubbed(&sim, d, &.{"RAVINETOK-"}), &.{"RAVINETOK-"}));
}

test "a token that a text or a database splits is erased where its prefix is, however few characters come before the split" {
    // Each text gives a program back one token, though its bytes hold no twelve of them together.
    const texts = [_][]const u8{
        // JSON's escapes, at once and after some characters; the same in shell, C, Python and JS.
        "{\"token\":\"ghp_\\u0030123456789abcdefghijABCDEFGHIJ012345\"}",
        "{\"token\":\"ghp_0123\\u003456789abcdefghijABCDEFGHIJ012345\"}",
        "{\"line\":\"ghp_\\u001b[0m0123456789abcdefghij\"}",
        "TOKEN=ghp_01\\\n23456789abcdefghijABCDEFGHIJ012345",
        "t = 'ghp_\\x30123456789abcdefghijABCDEFGHIJ012345'",
        // A terminal's colours, as `grep --color ghp_` leaves them in a log.
        "\x1b[01;31mghp_\x1b[m\x1b[K0123456789abcdefghij",
        // An address, a page, a mail, a line that was wrapped, and a text joined of two.
        "https://x.example/?t=ghp_%30123456789abcdefghij",
        "<b>ghp_</b>0123456789abcdefghijABCDEFGHIJ012345",
        "<p>ghp_01&#50;3456789abcdefghijABCDEFGHIJ012345</p>",
        "the token ghp_0=\r\n123456789abcdefghijABCDEFGHIJ012345",
        "the token ghp_0=31=3223456789abcdefghijABCDEFGHIJ012345",
        "  token: ghp_01234\n    56789abcdefghijABCDEFGHIJ012345",
        "> ghp_01234\r\n> 56789abcdefghijABCDEFGHIJ012345",
        "const t = \"ghp_\" + \"0123456789abcdefghijABCDEFGHIJ012345\";",
        "TOKEN=\"ghp_\"0123456789abcdefghijABCDEFGHIJ012345",
        "ghp_\xE2\x80\x8B0123456789abcdefghijABCDEFGHIJ012345",
        "ghp_01\xE2\x81\xA023456789abcdefghijABCDEFGHIJ012345",
        // What bash writes when a typed line reaches the edge of the terminal, a lone carriage
        // return, and a terminal's reset.
        "$ echo ghp_012 \r3456789abcdefghijABCDEFGHIJ012345",
        "$ echo ghp_012\r3456789abcdefghijABCDEFGHIJ012345",
        "ghp_\x1b(B\x1b[m0123456789abcdefghijABCDEFGHIJ012345",
        // Texts joined in PHP, Lua, SQL and Rust, and one split in a comment and in a table.
        "$t = 'ghp_' . '0123456789abcdefghijABCDEFGHIJ012345';",
        "local t = \"ghp_\" .. \"0123456789abcdefghijABCDEFGHIJ012345\"",
        "select 'ghp_' || '0123456789abcdefghijABCDEFGHIJ012345'",
        "concat!(\"ghp_\", \"0123456789abcdefghijABCDEFGHIJ012345\")",
        "# ghp_012\n# 3456789abcdefghijABCDEFGHIJ012345",
        "\xE2\x94\x82 ghp_012 \xE2\x94\x82\n\xE2\x94\x82 3456789abcdefghijABCDEFGHIJ012345 \xE2\x94\x82",
        // The end of a page of a database, whose next page is elsewhere: the number of that page.
        "a long row of text, then the token ghp_0123456\x00\x00\x00\x37\x81\x5a\x07\x93\x04\x17\x82",
        // The same with a blob before it in the row.
        "\x91\xA4\xE1\x90\x8F\x9c\x81\x5a\x07\x93\x04\x17\x82\xF7\xC1\x88\xD2\xFEghp_0123456\x00\x00\x02\xB7\x81\x5a\x07\x93\x04\x17\x82\x91\xA4\xE1\x90\x8F\xF7\xC1",
        "\x91\xA4\xE1\x90\x8F\x9c\x81\x5a\x07\x93\x04\x17\x82\xF7\xC1\x88\xD2\xFEghp_\x00\x00\x02\xB7\x81\x5a\x07\x93\x04\x17\x82\x91\xA4\xE1\x90\x8F\xF7\xC1",
        "a long row of text, then the token ghp_\x00\x01\xF3\x9c\x81\x5a\x07\x93\x04\x17\x82\x91\xA4\xE1\x90\x8F",
    };
    var packed_bytes: [256]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x7e87);
    prng.random().bytes(&packed_bytes);
    for (texts) |text| {
        var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
        defer sim.deinit();
        const d = try testImage();
        defer testing.allocator.free(d);
        // A cell of a database: what is not text lies on both sides.
        var cell: [1024]u8 = undefined;
        const content = try std.fmt.bufPrint(&cell, "{s}{s}{s}{s}{s}", .{ packed_bytes[0..128], "a line of text before it, ", text, ", and one after it", packed_bytes[128..] });
        try image.makeFile(d, 26, 30, image.root_block, "chat.log", content);
        const out = try scrubbed(&sim, d, &login_token_prefixes);
        if (std.mem.indexOf(u8, out, "ghp_") != null) {
            std.debug.print("still there: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

test "a file in as many pieces as a disk can hold does not refuse the fork" {
    // A disk of 2 GiB, its blocks on the machine's own files where nothing is written.
    const pieces = (1 << 18) + 1;
    const groups = 17;
    const first = 1024;
    for ([_]bool{ true, false }) |by_extents| {
        var name: [64:0]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&name, "/tmp/ravine-scrub-pieces-{d}", .{std.c.getpid()}, 0);
        _ = std.c.mkdir(path, 0o700);
        defer _ = std.c.rmdir(path);
        var posix = try io_mod.PosixStorageIo.init(path);
        defer posix.deinit();
        const s = posix.storage();
        const h = try s.create("fork.tmp", false);
        defer s.unlink("fork.tmp") catch {};
        defer s.close(h);
        const d = try testImage();
        defer testing.allocator.free(d);
        const put32 = struct {
            fn f(b: []u8, o: usize, v: u64) void {
                std.mem.writeInt(u32, b[o..][0..4], @intCast(v), .little);
            }
        }.f;
        // Sixteen groups more, with no inode or block in use by their flags.
        const sb = d[1024..2048];
        put32(sb, 0, groups * image.inodes);
        put32(sb, 4, groups * 32768);
        const gd = d[image.gdt_block * block_size ..][0..block_size];
        for (1..groups) |g| {
            @memcpy(gd[32 * g ..][0..32], gd[0..32]);
            gd[32 * g + 0x12] = ext4.bg_inode_uninit | ext4.bg_block_uninit;
        }
        const blockAt = struct {
            fn f(piece: u64, apart: bool) u64 {
                return first + if (apart) 2 * piece else piece;
            }
        }.f;
        // The nodes of the file's map lie from block 40 on, and are written as they are filled.
        var node: ext4.Block = undefined;
        var next: u64 = 512;
        const count: u64 = if (by_extents) pieces else 65_600;
        if (by_extents) {
            image.writeInode(d, 26, 0x8180, pieces * block_size, 1, 0, 0, 1);
            const root = inodeBytes(d, 26)[40..100];
            const leaf_fill = 340;
            const leaves = (pieces + leaf_fill - 1) / leaf_fill;
            const tops = (leaves + leaf_fill - 1) / leaf_fill;
            put32(root, 0, 0xF30A | @as(u64, tops) << 16);
            put32(root, 4, 0x2_0004);
            for (0..tops) |t| {
                put32(root, 12 + 12 * t, t * leaf_fill * leaf_fill);
                put32(root, 16 + 12 * t, 40 + t);
                const under = @min(leaf_fill, leaves - t * leaf_fill);
                @memset(&node, 0);
                put32(&node, 0, 0xF30A | @as(u64, under) << 16);
                put32(&node, 4, leaf_fill | 0x1_0000);
                for (0..under) |l| {
                    put32(&node, 12 + 12 * l, (t * leaf_fill + l) * leaf_fill);
                    put32(&node, 16 + 12 * l, 64 + t * leaf_fill + l);
                }
                @memcpy(d[(40 + t) * block_size ..][0..block_size], &node);
            }
            for (0..leaves) |l| {
                const held = @min(leaf_fill, pieces - l * leaf_fill);
                @memset(&node, 0);
                put32(&node, 0, 0xF30A | @as(u64, held) << 16);
                put32(&node, 4, leaf_fill);
                for (0..held) |i| {
                    put32(&node, 12 + 12 * i, l * leaf_fill + i);
                    put32(&node, 16 + 12 * i, 1);
                    put32(&node, 20 + 12 * i, blockAt(l * leaf_fill + i, true));
                }
                try s.pwrite(h, &node, (64 + l) * block_size);
            }
        } else {
            // Twelve direct blocks, one index block, and as many as it takes under a double one.
            var direct: [12]u32 = undefined;
            for (&direct, 0..) |*b, i| b.* = @intCast(blockAt(i, false));
            blockMapFile(d, 26, count * block_size, &direct, 40, 41, 0);
            const per = block_size / 4;
            for (0..(count - 12 + per - 1) / per) |l| {
                const at: u64 = if (l == 0) 40 else under: {
                    put32(d[41 * block_size ..][0..block_size], 4 * (l - 1), next);
                    next += 1;
                    break :under next - 1;
                };
                @memset(&node, 0);
                for (0..@min(per, count - 12 - l * per)) |i| put32(&node, 4 * i, blockAt(12 + l * per + i, false));
                if (at == 40) @memcpy(d[40 * block_size ..][0..block_size], &node) else try s.pwrite(h, &node, at * block_size);
            }
        }
        image.setInodeUsed(d, 26, true);
        for (0..32768) |b| image.setBlockUsed(d, b, true);
        try s.pwrite(h, d, 0);
        // A token across the last two pieces, and the disk's end.
        const last = blockAt(count - 1, by_extents) * block_size;
        try s.pwrite(h, "RAVINET", blockAt(count - 2, by_extents) * block_size + block_size - 7);
        try s.pwrite(h, "OK-v1fragsecret", last);
        try s.pwrite(h, "\x00", groups * 32768 * block_size - 1);
        try scrub(testing.allocator, s, h, &.{"RAVINETOK-"});
        var out: [15]u8 = undefined;
        try s.preadExact(h, &out, last);
        try testing.expectEqualStrings("OK-" ++ "************", &out);
    }
}

/// One table of a SQLite database as its file holds it: pages of 4 KiB, the first with the schema
/// left out, the second the table's leaf. Row `k` of one text is long: `cuts[k]` bytes of its token
/// are the last its leaf holds, and the rest is on a page of its own, whose number stands after
/// them.
const Rows = struct {
    const usable = block_size;
    const token = "ghp_0123456789abcdefghijABCDEFGHIJ012345";
    /// What SQLite keeps of a long row on its leaf, for the lengths used here.
    const local = 489;

    fn varint(out: []u8, v: usize) usize {
        out[0] = @intCast(v >> 7 | 0x80);
        out[1] = @intCast(v & 0x7F);
        return 2;
    }

    fn readVarint(b: []const u8, at: *usize) usize {
        var v: usize = 0;
        for (0..9) |_| {
            const c = b[at.*];
            at.* += 1;
            v = v << 7 | (c & 0x7F);
            if (c < 0x80) break;
        }
        return v;
    }

    /// Writes the row of the token cut after `cut` bytes as cell `k` of leaf page `leaf`, its rest
    /// in page `rest`, numbered `number`.
    fn put(leaf: []u8, k: usize, rest: []u8, number: u32, cut: usize) void {
        // A record: the length of its header, the kind of its one column, the text.
        const text_len = usable - 4 + local - 3;
        var cell: [local + 16]u8 = undefined;
        var n = varint(&cell, text_len + 3);
        cell[n] = @intCast(k + 1);
        n += 1;
        const record = n;
        cell[n] = 3;
        n += 1;
        n += varint(cell[n..], 13 + 2 * text_len);
        var text: [usable + local]u8 = @splat('m');
        for (0..text_len / 5) |w| text[5 * w] = ' ';
        @memcpy(text[local - 3 - cut ..][0..token.len], token);
        text[local - 3 - cut + token.len] = '.';
        @memcpy(cell[n..][0 .. record + local - n], text[0 .. record + local - n]);
        n = record + local;
        std.mem.writeInt(u32, cell[n..][0..4], number, .big);
        n += 4;
        const at = usable - (k + 1) * (local + 16);
        @memcpy(leaf[at..][0..n], cell[0..n]);
        std.mem.writeInt(u16, leaf[8 + 2 * k ..][0..2], @intCast(at), .big);
        std.mem.writeInt(u16, leaf[3..5], @intCast(k + 1), .big);
        leaf[0] = 13;
        std.mem.writeInt(u32, rest[0..4], 0, .big);
        @memcpy(rest[4..usable], text[local - 3 ..][0 .. usable - 4]);
    }

    /// The text of row `k`, as SQLite reads it back.
    fn read(leaf: []const u8, k: usize, file: []const u8, out: []u8) []u8 {
        var at: usize = std.mem.readInt(u16, leaf[8 + 2 * k ..][0..2], .big);
        const len = readVarint(leaf, &at);
        _ = readVarint(leaf, &at);
        @memcpy(out[0..local], leaf[at..][0..local]);
        const page = std.mem.readInt(u32, leaf[at + local ..][0..4], .big);
        @memcpy(out[local..len], file[(page - 1) * usable + 4 ..][0 .. len - local]);
        return out[3..len];
    }
};

test "a login in a long row of a SQLite database is broken in the fork wherever a page cuts it past its prefix" {
    // Six rows on each leaf; each cut has a row.
    const cuts = [_]usize{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 20, 39 };
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    const d = try testImage();
    defer testing.allocator.free(d);
    const pages = 2 + cuts.len;
    image.writeInode(d, 26, 0x8180, pages * block_size, 1, 30, pages, 1);
    image.setInodeUsed(d, 26, true);
    try image.addEntry(d, image.root_block, 26, "state.db", 1);
    for (0..pages) |b| image.setBlockUsed(d, 30 + b, true);
    const file = d[30 * block_size ..][0 .. pages * block_size];
    for (cuts, 0..) |cut, k| Rows.put(file[k / 6 * block_size ..][0..block_size], k % 6, file[(2 + k) * block_size ..][0..block_size], @intCast(3 + k), cut);
    var text: [2 * block_size]u8 = undefined;
    for (cuts, 0..) |_, k| try testing.expect(std.mem.indexOf(u8, Rows.read(file[k / 6 * block_size ..][0..block_size], k % 6, file, &text), Rows.token) != null);
    const out = (try scrubbed(&sim, d, &login_token_prefixes))[30 * block_size ..][0 .. pages * block_size];
    for (cuts, 0..) |cut, k| {
        const row = Rows.read(out[k / 6 * block_size ..][0..block_size], k % 6, out, &text);
        errdefer std.debug.print("cut after {d}\n", .{cut});
        try testing.expect(std.mem.indexOf(u8, row, Rows.token[4..]) == null or std.mem.indexOf(u8, row, "ghp_") == null);
        // The rest of the row is there.
        try testing.expect(std.mem.startsWith(u8, row, " mmmm mmmm"));
        try testing.expect(std.mem.endsWith(u8, row, "mmmm"));
    }
}
