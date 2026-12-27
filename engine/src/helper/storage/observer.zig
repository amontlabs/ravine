//! The live ext4 jbd2 commit tap (`file-changes-from-outside-v2`): the disk source's facts, read
//! off libkrun's write hook from the bytes each write landed with (the hook's bounce buffer, so
//! root inside cannot change them after they are read), and said as `matcher.FileFact`s.
//!
//! A write to the journal is kept until its transaction commits; the transaction is then read
//! with every checksum the journal carries (`jbd2.zig`) and its blocks compared with the last
//! committed copy of each:
//!
//! - an inode table block gives, for each inode that changed, a `create` (an inode taken into
//!   use, by the name the same transaction gives it) or a `change` of its mode, size, time or
//!   blocks; a change of blocks also names the data blocks it holds, as file data, four runs a
//!   fact. A file only read is no change: a block where nothing else changed is `unowned`;
//! - a directory block gives a `link`, an `unlink` or a `rename` for each name added or removed;
//! - any other block of the filesystem's own is `unowned`.
//!
//! Every fact of a journal block has `metadata = true`. A data block written in place gives a
//! `write` of the file whose extents hold it. One that no file is known to hold waits for the transactions
//! under way (`loose.zig`), which may give it to a file: a `write` of that file then, but when the
//! transaction names the block already, in a change of the file's blocks; nothing when the transaction can
//! have given it and taken it back; else `unowned`. A block written in place with the bytes of its last
//! commit is the checkpoint, and lets that copy go. A fact read from a journal without checksums says
//! `checksum_unchecked`.
//!
//! The log is followed from the journal's superblock: a rewrite of it says where the kernel goes
//! on, and a clean mount starts one sequence past it. A transaction that cannot be read, or that
//! the cache cannot hold, is a gap: where the log has what it gave is looked up at once, before the
//! guest's next write, so that what follows is compared with it.
//!
//! Root in the guest may write any block: the journal, its superblock, and any place. The observer sees
//! each write, and what it believes of the disk is one rule:
//!
//! - **A block holds what was seen written or read there, until it is written again, whoever does.** The
//!   write lets go of all that rested on it before anything is made of it: a copy of the journal's, where it
//!   led in the log, the names in it, and which blocks the files have whose inodes it holds.
//! - What rests on several blocks, as where the log ends and what it gives, is taken from what each holds
//!   now, and not from how far it was followed before.
//! - What says where all of this is (the superblock, the group descriptors, the journal's inode) holds from
//!   one start to the next. Once it says otherwise nothing is believed until the next start.
//!
//! So a block planted in the log is one gap, and what the kernel writes over it counts; one that has the
//! log go on already leaves it in doubt until the kernel's own commit block lands. A write over a
//! transaction the log keeps, or a superblock that says what was not seen, is a gap, and the log is then
//! followed again from its superblock, as at the start.
//!
//! What it cannot follow is an explicit gap, never a silence: a journal block of a transaction
//! already applied, a metadata block written outside the journal that no commit accounts for, a
//! transaction or a structure the readers refuse, a name longer than a fact holds, a table full,
//! a file forgotten for room. Every table is fixed at the start and never grows, every loop
//! bounded by one, and every lookup of a write is a hash or a binary search.
//!
//! Paths come from the names of the disk (`names.zig`): read from it once beside the guest's writes
//! (`NameReader`), then kept up by each transaction before its facts are said, so a file made and written
//! in one is named in both. A name there is no room to keep is looked for on the disk when a path needs it
//! (`name_search.zig`). After a transaction missed every name is let go and read again: until then a path
//! says what it lacks. `<orphan INO>` is left then for an inode no directory names, as a file still open
//! after its last name went.
//!
//! The guest's write is held while what it changed is read and said, so each call of the write hook
//! has a budget of events and one of extent tree blocks (`Limits`), however many transactions the
//! call holds. Past the first, one gap for each transaction says how many events of it were left
//! out; past the second, a file whose tree is not in its inode is forgotten.

const std = @import("std");
const matcher = @import("matcher");
const ext4 = @import("ext4.zig");
const meta_csum = @import("csum.zig");
const jbd2 = @import("jbd2.zig");
const names_mod = @import("names.zig");
const name_search = @import("name_search.zig");
const loose_mod = @import("loose.zig");
const journal_place = @import("journal_place.zig");
const io = @import("io.zig");

const Names = names_mod.Names;
const types = matcher.types;
const FileFact = types.FileFact;
const block_size = ext4.block_size;
const Block = ext4.Block;

pub const Limits = struct {
    /// Journal blocks kept while their transaction has not committed. A transaction larger than
    /// this is a gap.
    journal_blocks: u32 = 1024,
    /// Last committed copies of metadata blocks not yet written in place.
    shadows: u32 = 512,
    /// Extents of directories known, with their directory.
    dir_blocks: u32 = 2048,
    /// Extents of files known, with their file.
    owners: u32 = 4096,
    /// Names of the disk known, for paths.
    names: names_mod.Limits = .{},
    /// Blocks known by their copy in the journal on the disk. When null, as many as `loggedRoom` says.
    logged: ?u32 = null,
    /// Facts and gaps said of the transactions of one call of the write hook: about three times what
    /// the largest that `journal_blocks` holds says when it is an install, some 15,000 files made and
    /// named, each holding its blocks and one forgotten for it. The rest is for files in many runs
    /// of blocks.
    said: u32 = 1 << 17,
    /// Blocks of extent trees read in one call of the write hook.
    tree_reads: u32 = 4096,
    /// Runs of blocks written in place that wait for the transaction that says whose they are, of those that
    /// landed since the last one and of those before it.
    loose: u32 = 4096,
    /// Where it is kept from one run to the next whether the log was followed; when null, a start takes the
    /// one it finds as followed.
    place: ?*const journal_place.Keeper = null,
};

pub const GapReason = enum {
    /// The journal's superblock or the journal inode cannot be read, or nothing of the filesystem: nothing
    /// is followed. Or the journal or the filesystem's tables were moved, by `Gap.block`: nothing is until
    /// the next start. Or nobody followed the log a start found, in the journal from `Gap.block` on, or
    /// whether anybody did could not be read or kept (`journal_place.zig`).
    journal,
    /// A transaction the reader refuses (a checksum, a block type, a count), or one whose blocks
    /// never all came.
    transaction,
    /// A journal block of a transaction already applied, or one no kernel wrote where it lies: of a
    /// transaction that was not due, or that was there before the kernel wrote its own.
    replayed_transaction,
    /// A metadata block written in place that no committed copy accounts for.
    metadata_outside_journal,
    /// An inode, an extent tree or a directory block the reader refuses.
    structure,
    /// A name longer than a fact holds.
    name_too_long,
    /// A table of the observer is full, or file or directory `Gap.ino` lies in more pieces than it keeps:
    /// its blocks are said without it until it lies in fewer.
    table_full,
    /// The log was followed again from a later transaction.
    resync,
    /// Directory `Gap.ino` was removed, or its names moved among its blocks, while not all of them
    /// were known: those known are said, and other files of it may have gained or lost a name.
    names_unknown,
    /// A transaction revoked block `Gap.block`, which the filesystem still holds: the next start writes
    /// back nothing the log gave it. What was said of it from transaction `Gap.commit` on is in doubt.
    taken_back,
    /// The kernel wrote back the log it found at its start, up to transaction `Gap.commit`. All of it
    /// was read before the guest ran, and seen written in place: what is missing of it, the run that saw
    /// it written said.
    written_back,
    /// A file or directory forgotten to make room for a newer one, or because the write it changed
    /// in had as many blocks of extent trees read as one may: its blocks are said without it until
    /// its inode changes again.
    evicted,
    /// A write that is not a whole number of blocks: the part past the last whole block. Or a change that
    /// failed, of which a part may have landed.
    partial_block,
    /// A write of zeroes or a discard larger than the write hook reads block by block: the
    /// blocks it changed are not read.
    zeroes_unread,
    /// The facts and gaps of a transaction past those one write says: `Gap.events` of them.
    left_out,
};

/// `events` is what the gap stands for: one, or as many as were left out.
pub const Gap = struct { reason: GapReason, block: u64 = 0, commit: types.Tid = 0, ino: u32 = 0, events: u64 = 1 };

pub const Event = union(enum) {
    fact: struct { commit: types.Tid, fact: FileFact, checksum_unchecked: bool },
    gap: Gap,
    /// Transaction `commit` was applied: every fact of it was given before this, none or more.
    /// A transaction that changed nothing the observer says is said too: the disk holds what was
    /// written before it.
    commit: types.Tid,
};

/// Where the observer's events go.
pub const Sink = struct {
    ctx: *anyopaque,
    emit: *const fn (*anyopaque, Event) void,
};

/// The longest path `Observer.path` gives, as Linux's PATH_MAX.
pub const path_max = 4096;

const none = std.math.maxInt(u32);
/// Resyncs one write may make: each reads the cache once.
const resyncs_max = 4;
/// Blocks of the next transaction read past as many as landed for it: those that were there before.
const links_spare = 3;
/// The most blocks of an extent tree read for one inode.
const tree_max = 64;

/// The blocks to note of a log of `positions`: each of them may give another block, and half as many
/// more leave the hash table room. For the lengths `mke2fs` makes, 26 bytes a position: 0.4 MiB for a
/// journal of 64 MiB, 6.5 MiB for the largest, of 1 GiB.
fn loggedRoom(positions: usize) u32 {
    return @intCast(@max(16, positions + positions / 2));
}
const root_ino = 2;

/// A hash map whose capacity is fixed at the start: it never grows, and a new key past the
/// capacity is refused.
fn Table(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        map: std.AutoHashMapUnmanaged(K, V) = .empty,
        cap: u32 = 0,
        removed: u32 = 0,

        fn init(gpa: std.mem.Allocator, cap: u32) error{OutOfMemory}!Self {
            var t: Self = .{ .cap = cap };
            try t.map.ensureTotalCapacity(gpa, cap);
            return t;
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.map.deinit(gpa);
        }

        fn get(self: *const Self, k: K) ?V {
            return self.map.get(k);
        }

        /// False when `k` is new and the table is full.
        fn put(self: *Self, k: K, v: V) bool {
            if (self.map.getPtr(k)) |p| {
                p.* = v;
                return true;
            }
            if (self.map.count() >= self.cap) return false;
            self.map.putAssumeCapacityNoClobber(k, v);
            return true;
        }

        fn remove(self: *Self, k: K) void {
            if (!self.map.remove(k)) return;
            // A removal leaves a tombstone that lengthens later probes: after as many removals as
            // the capacity the table is rehashed in place, which allocates nothing.
            self.removed += 1;
            if (self.removed >= self.cap) {
                self.map.rehash(std.hash_map.AutoContext(K){});
                self.removed = 0;
            }
        }

        fn clear(self: *Self) void {
            self.map.clearRetainingCapacity();
            self.removed = 0;
        }
    };
}

/// Where the blocks of the files the observer knows lie: runs that never overlap, sorted by
/// start for a lookup by block, each file's linked from its record, and the file used longest
/// ago forgotten first when a new one needs room.
const Known = struct {
    /// `lists` when it is the one block that lists some of the file's others.
    const Run = struct { start: u64, len: u64, file: u32, next: u32, lists: bool = false };
    const File = struct { ino: u32, gen: u32, first: u32, older: u32, newer: u32 };
    pub const Hit = struct { ino: u32, gen: u32, lists: bool };

    runs: []Run,
    run_free: std.ArrayList(u32) = .empty,
    /// Indices of `runs`, sorted by start.
    order: []u32,
    count: usize = 0,
    files: []File,
    file_free: std.ArrayList(u32) = .empty,
    by_ino: Table(u32, u32),
    oldest: u32 = none,
    newest: u32 = none,

    fn init(gpa: std.mem.Allocator, cap: u32) error{OutOfMemory}!Known {
        var k: Known = .{ .runs = &.{}, .order = &.{}, .files = &.{}, .by_ino = .{} };
        errdefer k.deinit(gpa);
        k.runs = try gpa.alloc(Run, cap);
        k.order = try gpa.alloc(u32, cap);
        k.files = try gpa.alloc(File, cap);
        k.by_ino = try Table(u32, u32).init(gpa, cap);
        try k.run_free.ensureTotalCapacityPrecise(gpa, cap);
        try k.file_free.ensureTotalCapacityPrecise(gpa, cap);
        k.clear();
        return k;
    }

    /// Forgets every file.
    fn clear(self: *Known) void {
        self.count = 0;
        self.by_ino.clear();
        self.oldest = none;
        self.newest = none;
        self.run_free.clearRetainingCapacity();
        self.file_free.clearRetainingCapacity();
        const cap = self.runs.len;
        for (0..cap) |i| {
            self.run_free.appendAssumeCapacity(@intCast(cap - 1 - i));
            self.file_free.appendAssumeCapacity(@intCast(cap - 1 - i));
        }
    }

    fn deinit(self: *Known, gpa: std.mem.Allocator) void {
        gpa.free(self.runs);
        gpa.free(self.order);
        gpa.free(self.files);
        self.by_ino.deinit(gpa);
        self.run_free.deinit(gpa);
        self.file_free.deinit(gpa);
    }

    /// The index in `order` of the last run that starts at or before `b`.
    fn floor(self: *const Known, b: u64) ?usize {
        const Key = struct { runs: []const Run, b: u64 };
        const after = std.sort.upperBound(u32, self.order[0..self.count], Key{ .runs = self.runs, .b = b }, struct {
            fn order(k: Key, ri: u32) std.math.Order {
                return std.math.order(k.b, k.runs[ri].start);
            }
        }.order);
        return if (after == 0) null else after - 1;
    }

    /// The file that holds block `b`, if one does, and the first block past it that is not so.
    fn upTo(self: *const Known, b: u64) struct { file: ?Hit, end: u64 } {
        const i = self.floor(b);
        if (i) |x| {
            const r = self.runs[self.order[x]];
            const f = self.files[r.file];
            if (b - r.start < r.len) return .{ .file = .{ .ino = f.ino, .gen = f.gen, .lists = r.lists }, .end = r.start + r.len };
        }
        const next = if (i) |x| x + 1 else 0;
        return .{ .file = null, .end = if (next < self.count) self.runs[self.order[next]].start else std.math.maxInt(u64) };
    }

    /// The file whose run holds block `b`; it becomes the newest.
    fn lookup(self: *Known, b: u64) ?Hit {
        const i = self.floor(b) orelse return null;
        const r = self.runs[self.order[i]];
        if (b - r.start >= r.len) return null;
        self.touch(r.file);
        const f = self.files[r.file];
        return .{ .ino = f.ino, .gen = f.gen, .lists = r.lists };
    }

    fn unlink(self: *Known, fi: u32) void {
        const f = &self.files[fi];
        if (f.older != none) self.files[f.older].newer = f.newer else self.oldest = f.newer;
        if (f.newer != none) self.files[f.newer].older = f.older else self.newest = f.older;
        f.older = none;
        f.newer = none;
    }

    fn linkNewest(self: *Known, fi: u32) void {
        const f = &self.files[fi];
        f.older = self.newest;
        f.newer = none;
        if (self.newest != none) self.files[self.newest].newer = fi else self.oldest = fi;
        self.newest = fi;
    }

    fn touch(self: *Known, fi: u32) void {
        if (self.newest == fi) return;
        self.unlink(fi);
        self.linkNewest(fi);
    }

    fn insertOrder(self: *Known, ri: u32) void {
        const at = if (self.floor(self.runs[ri].start)) |i| i + 1 else 0;
        @memmove(self.order[at + 1 .. self.count + 1], self.order[at..self.count]);
        self.order[at] = ri;
        self.count += 1;
    }

    fn removeOrder(self: *Known, ri: u32) void {
        // Runs never overlap, so starts are distinct and the floor of a run's start is the run.
        const i = self.floor(self.runs[ri].start) orelse return;
        if (self.order[i] != ri) return;
        @memmove(self.order[i .. self.count - 1], self.order[i + 1 .. self.count]);
        self.count -= 1;
    }

    fn dropFile(self: *Known, fi: u32) void {
        self.unlink(fi);
        self.by_ino.remove(self.files[fi].ino);
        self.file_free.appendAssumeCapacity(fi);
    }

    /// Forgets file `ino` and every run of it.
    fn forget(self: *Known, ino: u32) void {
        const fi = self.by_ino.get(ino) orelse return;
        var ri = self.files[fi].first;
        for (0..self.runs.len) |_| {
            if (ri == none) break;
            const next = self.runs[ri].next;
            self.removeOrder(ri);
            self.run_free.appendAssumeCapacity(ri);
            ri = next;
        }
        self.dropFile(fi);
    }

    /// Forgets each file that has some of its blocks listed in one of the blocks of `r`.
    fn forgetListed(self: *Known, r: ext4.Range) void {
        var from = r.start;
        for (0..self.runs.len) |_| {
            var i = self.floor(from) orelse 0;
            if (i < self.count and self.runs[self.order[i]].start < from) i += 1;
            if (i == self.count) return;
            const run = self.runs[self.order[i]];
            if (run.start >= r.start +| r.len) return;
            from = run.start + 1;
            if (run.lists) self.forget(self.files[run.file].ino);
        }
    }

    /// Forgets each file whose inode lies in one of the blocks of `r`.
    fn forgetOf(self: *Known, geo: *const ext4.Geo, r: ext4.Range) void {
        var fi = self.oldest;
        for (0..self.files.len) |_| {
            if (fi == none) return;
            const f = self.files[fi];
            fi = f.newer;
            const at = geo.inodeLoc(f.ino) catch continue;
            if (at.block >= r.start and at.block - r.start < r.len) self.forget(f.ino);
        }
    }

    /// Forgets one run, and its file when it was its last.
    fn dropRun(self: *Known, ri: u32) void {
        self.removeOrder(ri);
        const fi = self.runs[ri].file;
        const f = &self.files[fi];
        if (f.first == ri) {
            f.first = self.runs[ri].next;
        } else {
            var p = f.first;
            for (0..self.runs.len) |_| {
                if (p == none) break;
                if (self.runs[p].next == ri) {
                    self.runs[p].next = self.runs[ri].next;
                    break;
                }
                p = self.runs[p].next;
            }
        }
        self.run_free.appendAssumeCapacity(ri);
        if (f.first == none) self.dropFile(fi);
    }

    /// Takes blocks `start..start+len` from every other file whose run overlaps them: they were
    /// freed and given again. False when a run of `fi` itself overlaps them.
    fn takeFrom(self: *Known, fi: u32, start: u64, len: u64) bool {
        const last = start + len - 1;
        for (0..self.runs.len + 1) |_| {
            const i = self.floor(last) orelse return true;
            const ri = self.order[i];
            const r = self.runs[ri];
            if (r.start + r.len <= start) return true;
            if (r.file == fi) return false;
            self.dropRun(ri);
        }
        return true;
    }

    /// Makes room for `n` runs and a file, forgetting the files used longest ago, each said as a
    /// gap of `seq`. False when the table cannot hold them.
    fn room(self: *Known, obs: *Observer, seq: u32, n: usize) bool {
        if (n > self.runs.len) return false;
        for (0..self.runs.len + 1) |_| {
            if (self.run_free.items.len >= n and self.file_free.items.len > 0) return true;
            const old = self.oldest;
            if (old == none) return false;
            const ino = self.files[old].ino;
            self.forget(ino);
            obs.gap(.{ .reason = .evicted, .commit = seq, .ino = ino });
        }
        return false;
    }

    /// Learns that file `ino` holds `exts`, listed in the blocks of `tree`, forgetting what it held
    /// before. False when the file has more runs than the table holds.
    fn add(self: *Known, obs: *Observer, seq: u32, ino: u32, gen: u32, exts: []const ext4.Extent, tree: []const u64) bool {
        self.forget(ino);
        if (exts.len == 0) return true;
        if (!self.room(obs, seq, exts.len + tree.len)) return false;
        const fi = self.file_free.pop() orelse return false;
        self.files[fi] = .{ .ino = ino, .gen = gen, .first = none, .older = none, .newer = none };
        self.linkNewest(fi);
        _ = self.by_ino.put(ino, fi);
        var last: u32 = none;
        for (0..exts.len + tree.len) |i| {
            const lists = i >= exts.len;
            const start = if (lists) tree[i - exts.len] else exts[i].pblk;
            const len = if (lists) 1 else exts[i].len;
            if (!self.takeFrom(fi, start, len)) continue;
            const ri = self.run_free.pop() orelse break;
            self.runs[ri] = .{ .start = start, .len = len, .file = fi, .next = none, .lists = lists };
            if (last == none) self.files[fi].first = ri else self.runs[last].next = ri;
            last = ri;
            self.insertOrder(ri);
        }
        if (last == none) self.dropFile(fi);
        return true;
    }
};

/// A kept journal block, by position.
const Slot = struct { pos: u32 = 0, live: bool = false, data: Block = undefined };
/// The bytes transaction `seq` gave `block`; `crossed` once others were written in its place.
const Shadow = struct { block: u64, seq: u32, crossed: bool = false, data: Block };
/// What is known of a block with no copy kept: transaction `seq` gave its newest bytes, and they
/// lie at position `pos` of the journal until they are written in place.
const Logged = struct {
    at: packed struct(u32) { pos: u30, escaped: bool = false, crossed: bool = false },
    seq: u32,

    fn of(tag: jbd2.Tag, seq: u32) Logged {
        return .{ .at = .{ .pos = @intCast(tag.pos), .escaped = tag.escaped }, .seq = seq };
    }

    /// Reads the copy, which lies at block `at` of the filesystem, as the block it is of.
    fn read(l: Logged, reader: ext4.Reader, at: u64, out: *Block) ext4.Error!void {
        try reader.get(at, out);
        if (l.at.escaped) std.mem.writeInt(u32, out[0..4], jbd2.magic, .big);
    }
};
/// What a transaction does to the inodes of a block of an inode table, a bit each.
const Marks = struct {
    changed: u32 = 0,
    /// The block changes, and no file does.
    no_file: bool = false,
    /// Lost its last name.
    removed: u32 = 0,
    /// Taken into use, and of those: another file's inode until now, and named already.
    made: u32 = 0,
    replaced: u32 = 0,
    named: u32 = 0,
    /// The blocks it holds were said.
    blocks_said: u32 = 0,
    /// Is a directory or was one, and of those: one that is gone, and one whose names were all
    /// known before.
    dirs: u32 = 0,
    dirs_gone: u32 = 0,
    whole: u32 = 0,
};
/// Some of the entries of a directory's block, by their order in it.
const EntrySet = std.StaticBitSet(block_size / 8);
/// Names of directories, a bit each by its hash: two may share one.
const NameSet = std.StaticBitSet(1 << 18);
/// A place in the log: a position, and the transaction that starts there.
const Place = struct {
    pos: u32,
    seq: u32,

    fn eql(a: Place, b: Place) bool {
        return a.pos == b.pos and a.seq == b.seq;
    }
};
/// What a position of the journal holds of the transaction that comes next, as far as was seen since
/// that one began.
const Link = packed struct(u32) {
    is: enum(u2) {
        /// Not seen since.
        unseen,
        /// No block of it.
        none,
        /// Its commit block.
        commit,
        /// A block of it that takes `n` positions, after which the next one lies.
        leads,
    } = .unseen,
    /// It landed since, and nothing was said of it: one gap says so once it is written over.
    owed: bool = false,
    n: u29 = 0,

    fn of(sup: *const jbd2.Super, seq: u32, data: *const Block) Link {
        if (ext4.be32(data, 0) != jbd2.magic or ext4.be32(data, 8) != seq) return .{ .is = .none };
        if (ext4.be32(data, 4) == jbd2.block_commit) return .{ .is = .commit };
        return .{ .is = .leads, .n = @intCast(sup.takes(data) orelse return .{ .is = .none }) };
    }
};
/// Where the blocks of the transaction that comes next lead on the disk.
const Lead = union(enum) {
    /// To no commit block: the log ends before them.
    open,
    /// To the commit block at this position: the log gives what they do.
    whole: u32,
    /// To one that cannot be read, or is one more than may be, or over as many positions as the journal
    /// has.
    unsure,
};
/// How the log is followed. What the observer believes of it, and of a block's place on the disk,
/// is what it saw written or read itself, and no longer once anything is written over it
/// (`JournalTrust`, the protocol's model).
const Following = union(enum) {
    /// The journal cannot be read: nothing of it is followed.
    off,
    /// The log a guest left, looked up as far as `at`, or to its end when `whole`. The kernel that
    /// starts writes it in place, then starts its own.
    found: struct { at: Place, whole: bool = false },
    /// Every transaction is seen, or was looked up when it was missed.
    whole,
    /// Where the log goes is not known: it could not be read to its end, or its superblock is none
    /// the observer takes. The next superblock says where to look.
    lost,
    /// What was followed is not what is written: the log is looked up from its superblock on, and
    /// is as far as `at`, `len` positions of it. In this state and in `lost` each write to the journal is a gap, and nothing
    /// of the log is applied nor believed.
    again: struct { at: Place, len: u32 = 0 },
};
/// What the names' reader read of the disk in the step it is in: a write over any of it ends the
/// step.
const Step = struct {
    blocks: [tree_max + 2]u64 = undefined,
    count: usize = 0,
    /// Positions of the journal, from `from` on round the log.
    from: u32 = 0,
    len: u32 = 0,
};
/// A run of the journal inode: `len` filesystem blocks from `pblk` hold the positions from `pos`.
const JRun = struct { pblk: u64, len: u64, pos: u32 };
/// An inode table: the blocks from `start` hold the inodes of `group`.
const ITable = struct { start: u64, group: u32 };

fn byStart(_: void, a: ext4.Range, b: ext4.Range) bool {
    return a.start < b.start;
}

fn jrunLess(_: void, a: JRun, b: JRun) bool {
    return a.pblk < b.pblk;
}

fn itableLess(_: void, a: ITable, b: ITable) bool {
    return a.start < b.start;
}

/// The index of the last element of `items`, sorted by `key`, whose `key` is at or before `b`.
fn floorOf(comptime T: type, comptime key: []const u8, items: []const T, b: u64) ?usize {
    const after = std.sort.upperBound(T, items, b, struct {
        fn order(k: u64, item: T) std.math.Order {
            return std.math.order(k, @field(item, key));
        }
    }.order);
    return if (after == 0) null else after - 1;
}

/// The bytes of the ext4 superblock (`struct ext4_super_block`) a running kernel rewrites in place
/// (`ext4_setup_super()`, `ext4_update_super()`, `ext4_commit_super()`), as byte ranges.
pub const super_runtime = [_][2]usize{
    // s_free_blocks_count_lo, s_free_inodes_count
    .{ 0x0C, 0x14 },
    // s_mtime, s_wtime, s_mnt_count, s_max_mnt_count (set at mount when 0)
    .{ 0x2C, 0x38 },
    // s_state
    .{ 0x3A, 0x3C },
    // s_last_mounted
    .{ 0x88, 0xC8 },
    // s_last_orphan
    .{ 0xE8, 0xEC },
    // s_free_blocks_count_hi
    .{ 0x158, 0x15C },
    // s_kbytes_written
    .{ 0x178, 0x180 },
    // s_error_count, s_first_error_*, s_last_error_*
    .{ 0x194, 0x200 },
    // s_overhead_clusters, which `ext4_update_overhead()` writes at mount
    .{ 0x248, 0x24C },
    // s_wtime_hi, s_mtime_hi
    .{ 0x274, 0x276 },
    // s_first_error_time_hi, s_last_error_time_hi, s_first_error_errcode, s_last_error_errcode
    .{ 0x278, 0x27C },
    // s_checksum
    .{ 0x3FC, 0x400 },
};

pub const Observer = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    dev: u32,
    geo: ext4.Geo,
    /// Block 0 as it is in its place: what a write of the superblock is held to.
    block_0: Block,
    /// Whether block 0 on the disk says that the log is to be written back; null once it was written and
    /// not read.
    recovers: ?bool = null,
    reader: ext4.Reader,
    sup: ?jbd2.Super,
    /// The block of the journal's superblock as it was at the start: what the kernel's own writes of it
    /// are held to.
    sup_base: Block = undefined,
    /// The journal's runs, sorted by filesystem block.
    jruns: []JRun,
    /// The journal's inode, and the blocks that list its own.
    jinode: ?ext4.Inode = null,
    jtree: []u64 = &.{},
    /// The journal or the filesystem's own tables are not where they were at the start any more, by the
    /// block noted first: a later start goes by where they are now, and nothing of the log is followed until
    /// then.
    elsewhere: ?u64 = null,
    keeper: ?*const journal_place.Keeper = null,
    /// Where the log starts that this start found and nobody followed, until the guest's kernel is done
    /// with it.
    unfollowed: ?Place = null,
    /// Whether the file says that this run follows the log, or that nobody does; null when it says neither.
    kept: ?bool = null,
    /// Kept journal blocks, by position: an index into `jcache`, or `none` (`maxInt(u32)`).
    jslot: []u32,
    jcache: []Slot,
    jfree: std.ArrayList(u32) = .empty,
    /// The transaction seen to start at each position of the journal, or `none`. What the log keeps no
    /// more stays here: a superblock that names a transaction older than its tail is not believed.
    starts: []u32,
    following: Following = .off,
    /// The oldest transaction the log keeps, as the journal's superblock on the disk says; at
    /// position 0, it keeps none.
    tail: Place = .{ .pos = 0, .seq = 0 },
    /// The transaction that commits next.
    next: Place = .{ .pos = 0, .seq = 0 },
    /// Where the last commit block that landed ends, and how many positions from the tail that is:
    /// what is written there is of a transaction the log keeps. A commit block only ever makes it
    /// longer, whatever it says it is, and does not while the superblock says that the log is empty.
    head: Place = .{ .pos = 0, .seq = 0 },
    head_known: bool = false,
    kept_len: u32 = 0,
    /// The blocks that landed for the next transaction since it began: the write hook reads no more of it
    /// than that and `links_spare`. `links_read` of its own blocks were.
    landed: u32 = 0,
    links_read: u32 = 0,
    /// What each position of the journal holds of the next transaction.
    links: []Link = &.{},
    /// The log gives the next transaction, or may, by a commit block that was there before the rest of
    /// it. No kernel wrote that one: each write to the journal is a gap, and the transaction is applied
    /// once a commit block lands after all else of it.
    early: bool = false,
    /// How many blocks of the next transaction's own landed since it began, and whether its commit block
    /// did after others that do not lead to it. The kernel then holds it for committed, unless somebody
    /// else wrote them: it goes on with the one after it.
    own: u32 = 0,
    broken: bool = false,
    /// Where the transactions at the end of the log begin that gave nothing. One takes a single block, a
    /// commit block that anybody can put where the kernel's next transaction goes.
    bare: Place = .{ .pos = 0, .seq = 0 },
    /// The transaction in flight is larger than is kept: it is dropped.
    skipping: bool = false,
    /// Where the commit block of the next transaction landed in the write being told, and whether
    /// another block of the journal's own did that is of it.
    commit_at: ?u32 = null,
    grew: bool = false,
    /// The write being told has said the gap of a journal it cannot follow.
    log_said: bool = false,
    /// The positions read where the log was found to end, from `from` on, until the next write is
    /// told: that one may have landed before they were read.
    ended: struct { from: u32 = 0, len: u32 = 0 } = .{},
    /// The log looked up gives more than there is room to note.
    short: bool = false,
    shadows: []Shadow,
    shadow_free: std.ArrayList(u32) = .empty,
    shadow_at: Table(u64, u32),
    dirs: Known,
    owners: Known,
    loose: loose_mod.Loose = .{},
    /// How long the computer ran since the last commit, or since the first of them landed when that is less.
    loose_age: u64 = 0,
    names: Names = .{},
    search: name_search.Search = .{},
    /// The names are still those before the transaction being applied.
    names_before: bool = false,
    /// Changes with whatever may change what is known of a block.
    version: u64 = 0,
    /// Changes with whatever may change what is read of the log.
    epoch: u32 = 0,
    step: Step = .{},
    logged: Table(u32, Logged) = .{},
    /// The filesystem's own blocks, sorted and merged.
    meta: []ext4.Range,
    itables: []ITable,
    txn: jbd2.Txn = .{},
    /// Room for any transaction the log holds: one missed is read from the disk. 20 bytes a position of
    /// the journal with `txn_revokes`, as much as the names' reader has for its own.
    txn_tags: []jbd2.Tag = &.{},
    txn_revokes: []u32 = &.{},
    /// The tag of each block of the transaction being applied.
    txn_at: Table(u64, u32),
    /// By place among its blocks, whether one that holds attributes was rewritten, once asked.
    rewritten: []?bool,
    /// The marks of each tag of an inode table's block.
    txn_inodes: []Marks = &.{},
    /// For each tag of a directory's block, the entries the directory had before the transaction,
    /// when it grew in it.
    txn_had: []EntrySet = &.{},
    /// Some inode of the transaction is of another file than before.
    any_replaced: bool = false,
    /// The names the transaction leaves in the blocks of directories it gives, once asked.
    taken: ?*NameSet = null,
    taken_known: bool = false,
    /// The journal block read last in the write hook, and how many more a lookup of a transaction missed
    /// may read.
    log_block: Block = undefined,
    log_left: u32 = 0,
    /// What `growth` found of the last directory asked for.
    grown: Growth = .{},
    old_exts: []ext4.Extent = &.{},
    exts: []ext4.Extent,
    tree: []u64,
    /// The budgets of each call of the write hook, and what the one under way has used of them.
    said_max: u32,
    tree_reads_max: u32,
    in_call: bool = false,
    /// A transaction is being applied: its events alone count, and may be left out. What else a
    /// write says is a few for each of its blocks.
    applying: bool = false,
    said: u32 = 0,
    left_out: u64 = 0,
    tree_reads: u32 = 0,

    pub const Error = ext4.Error || error{OutOfMemory};

    /// Starts on the filesystem as `reader` reads it. `reader` reads the disk as the writes left
    /// it: a block written in place reads back as written, which is what lets a committed copy go
    /// once the checkpoint wrote it. A journal it cannot read is a gap, and the observer then
    /// says only gaps and in-place data. One that does not start has said nothing.
    pub fn init(gpa: std.mem.Allocator, reader: ext4.Reader, sink: Sink, dev: u32, limits: Limits) Error!Observer {
        var b0: Block = undefined;
        try reader.get(0, &b0);
        var geo = try ext4.Geo.parse(gpa, b0[1024..2048], reader);
        errdefer geo.deinit(gpa);
        var self: Observer = .{
            .gpa = gpa,
            .sink = sink,
            .dev = dev,
            .geo = geo,
            .block_0 = b0,
            .reader = reader,
            .sup = null,
            .jruns = &.{},
            .jslot = &.{},
            .starts = &.{},
            .jcache = &.{},
            .shadows = &.{},
            .shadow_at = .{},
            .dirs = .{ .runs = &.{}, .order = &.{}, .files = &.{}, .by_ino = .{} },
            .owners = .{ .runs = &.{}, .order = &.{}, .files = &.{}, .by_ino = .{} },
            .meta = &.{},
            .itables = &.{},
            .txn_at = .{},
            .rewritten = &.{},
            .exts = &.{},
            .tree = &.{},
            .said_max = limits.said,
            .tree_reads_max = limits.tree_reads,
        };
        errdefer self.deinitTables();
        self.recovers = self.needsRecovery(&b0);
        try self.allocTables(limits);
        try self.layout();
        var followed = true;
        self.openJournal() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => followed = false,
        };
        self.logged = try Table(u32, Logged).init(gpa, limits.logged orelse loggedRoom(self.jslot.len));
        const room = @max(self.jslot.len, limits.journal_blocks);
        self.txn_tags = try gpa.alloc(jbd2.Tag, room);
        self.txn_revokes = try gpa.alloc(u32, room);
        if (self.sup) |sup| {
            self.names.expect(root_ino);
            self.tail = .{ .pos = sup.start, .seq = sup.sequence };
            self.begin(self.tail);
            self.head = self.tail;
            self.following = if (sup.start == 0) .whole else .{ .found = .{ .at = self.tail } };
        }
        self.learnRoot();
        if (!followed) self.gap(.{ .reason = .journal });
        self.placeAtStart(limits.place);
        return self;
    }

    fn allocTables(self: *Observer, limits: Limits) error{OutOfMemory}!void {
        const gpa = self.gpa;
        self.jcache = try gpa.alloc(Slot, limits.journal_blocks);
        @memset(self.jcache, .{});
        try self.jfree.ensureTotalCapacityPrecise(gpa, limits.journal_blocks);
        for (0..limits.journal_blocks) |i| self.jfree.appendAssumeCapacity(@intCast(limits.journal_blocks - 1 - i));
        self.shadows = try gpa.alloc(Shadow, limits.shadows);
        try self.shadow_free.ensureTotalCapacityPrecise(gpa, limits.shadows);
        for (0..limits.shadows) |i| self.shadow_free.appendAssumeCapacity(@intCast(limits.shadows - 1 - i));
        self.shadow_at = try Table(u64, u32).init(gpa, limits.shadows);
        self.dirs = try Known.init(gpa, limits.dir_blocks);
        self.owners = try Known.init(gpa, limits.owners);
        self.loose = try loose_mod.Loose.init(gpa, limits.loose);
        self.names = try Names.init(gpa, limits.names, self.geo.inodes_count);
        self.search = try name_search.Search.init(gpa, self.geo.inodes_count);
        self.txn_at = try Table(u64, u32).init(gpa, limits.journal_blocks);
        self.rewritten = try gpa.alloc(?bool, limits.journal_blocks);
        self.txn_inodes = try gpa.alloc(Marks, limits.journal_blocks);
        self.txn_had = try gpa.alloc(EntrySet, limits.journal_blocks);
        self.taken = try gpa.create(NameSet);
        self.old_exts = try gpa.alloc(ext4.Extent, ext4.extents_max);
        self.exts = try gpa.alloc(ext4.Extent, ext4.extents_max);
        self.tree = try gpa.alloc(u64, tree_max);
    }

    /// The filesystem's own blocks and its inode tables, sorted for a binary search.
    fn layout(self: *Observer) error{OutOfMemory}!void {
        const raw = try self.gpa.alloc(ext4.Range, 4 * self.geo.groups.len + 1);
        defer self.gpa.free(raw);
        const n = ext4.staticRanges(&self.geo, raw);
        std.mem.sort(ext4.Range, raw[0..n], {}, byStart);
        var m: usize = 0;
        for (raw[0..n]) |r| {
            if (m > 0 and r.start <= raw[m - 1].start + raw[m - 1].len) {
                const end = @max(raw[m - 1].start + raw[m - 1].len, r.start + r.len);
                raw[m - 1].len = end - raw[m - 1].start;
            } else {
                raw[m] = r;
                m += 1;
            }
        }
        self.meta = try self.gpa.dupe(ext4.Range, raw[0..m]);
        self.itables = try self.gpa.alloc(ITable, self.geo.groups.len);
        for (self.geo.groups, 0..) |g, gi| self.itables[gi] = .{ .start = g.itable, .group = @intCast(gi) };
        std.mem.sort(ITable, self.itables, {}, itableLess);
    }

    fn deinitTables(self: *Observer) void {
        const gpa = self.gpa;
        gpa.free(self.jruns);
        gpa.free(self.jtree);
        gpa.free(self.jslot);
        gpa.free(self.starts);
        gpa.free(self.links);
        gpa.free(self.jcache);
        self.jfree.deinit(gpa);
        gpa.free(self.shadows);
        self.shadow_free.deinit(gpa);
        self.shadow_at.deinit(gpa);
        self.dirs.deinit(gpa);
        self.owners.deinit(gpa);
        self.loose.deinit(gpa);
        self.names.deinit(gpa);
        self.search.deinit(gpa);
        self.logged.deinit(gpa);
        gpa.free(self.meta);
        gpa.free(self.itables);
        gpa.free(self.txn_tags);
        gpa.free(self.txn_revokes);
        self.txn_at.deinit(gpa);
        gpa.free(self.rewritten);
        gpa.free(self.txn_inodes);
        gpa.free(self.txn_had);
        if (self.taken) |t| gpa.destroy(t);
        gpa.free(self.old_exts);
        gpa.free(self.exts);
        gpa.free(self.tree);
    }

    pub fn deinit(self: *Observer) void {
        self.deinitTables();
        self.geo.deinit(self.gpa);
    }

    /// The root directory, which no transaction need name before its entries change. When where it
    /// lies is not known for sure, the names say it once the log was looked up.
    fn learnRoot(self: *Observer) void {
        if (!self.known()) return;
        const n = self.inode(root_ino) catch return self.gap(.{ .reason = .structure, .ino = root_ino });
        _ = self.learn(0, root_ino, &n);
    }

    fn openJournal(self: *Observer) Error!void {
        if (self.geo.journal_ino == 0) return error.Inode;
        const ino = try self.inode(self.geo.journal_ino);
        var exts: [journal_place.runs_max]ext4.Extent = undefined;
        var tree: [64]u64 = undefined;
        const got = try ext4.extents(&self.geo, &ino, self.reader, &exts, &tree);
        var total: u64 = 0;
        for (exts[0..got.extents]) |e| {
            if (e.lblk != total) return error.Extent;
            total += e.len;
        }
        if (total == 0 or total > jbd2.journal_max) return error.Extent;
        var jsb: Block = undefined;
        try self.reader.get(exts[0].pblk, &jsb);
        const sup = jbd2.Super.parse(&jsb) orelse return error.Superblock;
        if (sup.maxlen > total) return error.Superblock;
        // Only the superblock's length is the journal: root inside may say less than the inode
        // holds, and the blocks past it are blocks like any other.
        var runs: [journal_place.runs_max]JRun = undefined;
        var nruns: usize = 0;
        var at: u32 = 0;
        for (exts[0..got.extents]) |e| {
            if (at == sup.maxlen) break;
            const len: u32 = @intCast(@min(e.len, sup.maxlen - at));
            runs[nruns] = .{ .pblk = e.pblk, .len = len, .pos = at };
            nruns += 1;
            at += len;
        }
        std.mem.sort(JRun, runs[0..nruns], {}, jrunLess);
        // Two positions on one block is a forged inode: a write there could be either.
        for (1..nruns) |i| {
            if (runs[i - 1].pblk + runs[i - 1].len > runs[i].pblk) return error.Extent;
        }
        self.jinode = ino;
        self.jtree = try self.gpa.dupe(u64, tree[0..got.tree]);
        self.jruns = try self.gpa.dupe(JRun, runs[0..nruns]);
        self.jslot = try self.gpa.alloc(u32, sup.maxlen);
        @memset(self.jslot, none);
        self.starts = try self.gpa.alloc(u32, sup.maxlen);
        @memset(self.starts, none);
        self.links = try self.gpa.alloc(Link, sup.maxlen);
        @memset(self.links, .{});
        self.sup = sup;
        self.sup_base = jsb;
    }

    /// Which blocks the journal takes, in what order. Null when it cannot be read.
    pub fn journalPlace(self: *const Observer) ?journal_place.Text {
        if (self.sup == null) return null;
        var text: journal_place.Text = .{};
        var pos: u32 = 0;
        for (self.jruns) |_| for (self.jruns) |r| if (r.pos == pos) {
            text.add(r.pblk, r.len);
            pos += @intCast(r.len);
            break;
        };
        return text;
    }

    /// Says that nobody followed the log this start found, unless the run before did, and keeps for the next
    /// start whether this one follows it. The order is `journal_place.zig`'s.
    fn placeAtStart(self: *Observer, keeper: ?*const journal_place.Keeper) void {
        const k = keeper orelse return;
        self.keeper = k;
        var buf: journal_place.Text = .{};
        const said = k.last(&buf);
        const followed = if (said) |l| switch (l) {
            .none => true,
            .written_back => false,
            .nobody => blk: {
                self.kept = false;
                break :blk false;
            },
            .followed => |runs| blk: {
                const here = self.journalPlace() orelse break :blk false;
                if (!std.mem.eql(u8, runs, here.slice())) break :blk false;
                self.kept = true;
                break :blk true;
            },
        } else false;
        const found = self.tail.pos != 0;
        if (!followed and found) self.unfollowed = self.tail;
        const written_back = if (said) |l| switch (l) {
            .written_back => true,
            .none, .nobody, .followed => false,
        } else false;
        const doubt = said == null or written_back or (!followed and found);
        if (doubt) self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
        if (!self.keepPlace() and !doubt) self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
    }

    /// Keeps for the next start whether this run follows the log, once that is not what the file says.
    /// False when it could not be written.
    fn keepPlace(self: *Observer) bool {
        const k = self.keeper orelse return true;
        const here = if (self.elsewhere == null and self.unfollowed == null) self.journalPlace() else null;
        if (self.kept == (here != null)) return true;
        self.kept = here != null;
        return k.keep(if (here) |*runs| runs else null);
    }

    /// A call of the write hook begins: all that is written until `endCall` has one budget.
    pub fn beginCall(self: *Observer) void {
        self.in_call = true;
        self.said = 0;
        self.tree_reads = 0;
        self.search.left = name_search.reads_max;
    }

    pub fn endCall(self: *Observer) void {
        self.in_call = false;
    }

    /// Whether the call under way has said all it may of its transactions.
    fn saidAll(self: *const Observer) bool {
        return self.applying and self.said >= self.said_max;
    }

    /// Counts the event at hand; whether it is left out.
    fn leaveOut(self: *Observer) bool {
        if (!self.applying) return false;
        if (self.saidAll()) {
            self.left_out += 1;
            return true;
        }
        self.said += 1;
        return false;
    }

    fn gap(self: *Observer, g: Gap) void {
        if (self.leaveOut()) return;
        self.sink.emit(self.sink.ctx, .{ .gap = g });
    }

    /// `f`, of the one block `b`.
    fn ofBlock(b: u64, f: FileFact) FileFact {
        var one = f;
        one.ranges[0] = .{ .start = b, .len = 1 };
        one.range_count = 1;
        return one;
    }

    /// Whether block `b` found room in the ranges of `f`.
    fn joins(f: *FileFact, b: u64) bool {
        const last = &f.ranges[f.range_count - 1];
        if (last.start + last.len == b) {
            last.len += 1;
            return true;
        }
        if (f.range_count == f.ranges.len) return false;
        f.ranges[f.range_count] = .{ .start = b, .len = 1 };
        f.range_count += 1;
        return true;
    }

    fn fact(self: *Observer, commit: types.Tid, f: FileFact) void {
        if (self.leaveOut()) return;
        const unchecked = if (self.sup) |s| !s.checksummed() else true;
        self.sink.emit(self.sink.ctx, .{ .fact = .{ .commit = commit, .fact = f, .checksum_unchecked = unchecked } });
    }

    /// The filesystem block of journal position `pos`, computed from `jruns`.
    fn fsBlockOf(self: *const Observer, pos: u32) u64 {
        for (self.jruns) |r| {
            if (pos >= r.pos and pos - r.pos < r.len) return r.pblk + (pos - r.pos);
        }
        return 0;
    }

    /// The journal position of filesystem block `b`, if it is one.
    fn journalPos(self: *const Observer, b: u64) ?u32 {
        const i = floorOf(JRun, "pblk", self.jruns, b) orelse return null;
        const r = self.jruns[i];
        if (b - r.pblk >= r.len) return null;
        const pos = r.pos + (b - r.pblk);
        if (pos >= self.jslot.len) return null;
        return @intCast(pos);
    }

    /// The first inode held in block `b`, when `b` is a block of an inode table.
    fn firstInodeOf(self: *const Observer, b: u64) ?u32 {
        const i = floorOf(ITable, "start", self.itables, b) orelse return null;
        const t = self.itables[i];
        if (b - t.start >= self.geo.itable_blocks) return null;
        const per: u64 = block_size / self.geo.inode_size;
        return @intCast(@as(u64, t.group) * self.geo.ipg + (b - t.start) * per + 1);
    }

    fn isStatic(self: *const Observer, b: u64) bool {
        const i = floorOf(ext4.Range, "start", self.meta, b) orelse return false;
        return b - self.meta[i].start < self.meta[i].len;
    }

    // --- The hook.

    /// A write the guest landed: `bytes` from filesystem block `first`. A tail that is not a whole
    /// block is a gap. Contiguous `data=ordered` blocks for the same target coalesce into one fact.
    /// Outside `beginCall` and `endCall`, it is a call of its own.
    ///
    /// All of the write is on the disk before its first block is told, and a transaction is compared
    /// with what the disk holds: one that commits in the write is applied once all its blocks were told,
    /// so that none it gives is taken for what was there before. No kernel writes a commit block with
    /// anything else.
    pub fn written(self: *Observer, first: u64, bytes: []const u8) void {
        const alone = !self.in_call;
        if (alone) self.beginCall();
        defer if (alone) self.endCall();
        self.dropWritten(first, (bytes.len + block_size - 1) / block_size, true);
        self.log_said = false;
        self.grew = false;
        const n = bytes.len / block_size;
        var pending: ?FileFact = null;
        for (0..n) |i| {
            const b = first + i;
            const data: *const Block = bytes[i * block_size ..][0..block_size];
            if (self.journalPos(b)) |pos| {
                self.say(&pending);
                self.journalWritten(pos, data);
                continue;
            }
            self.inPlace(b, data, &pending);
            if (self.goesBy(b) and self.moves(b, data)) {
                self.say(&pending);
                self.leave(b);
            }
        }
        self.say(&pending);
        self.ended.len = 0;
        if (bytes.len % block_size != 0) self.unread(.partial_block, first + n, 1);
        self.applyCommit();
    }

    /// Whether blocks `first..first+n` are free by the last commit applied: none is a file's or the
    /// filesystem's own. Then a discard of them throws away nothing: ext4 mounted with `discard` gives up
    /// what a transaction freed once it committed, and `fstrim` all that is free. False when it is not
    /// known, and for blocks of more than two groups, whose bitmaps are not read while a guest waits.
    pub fn areFree(self: *Observer, first: u64, n: u64) bool {
        if (n == 0 or !self.known() or first < self.geo.first_data or !self.geo.within(first, n)) return false;
        const end = first + n;
        if (end > self.groupEnd(self.groupEnd(first))) return false;
        for ([_]*const Known{ &self.owners, &self.dirs }) |x| {
            const held = x.upTo(first);
            if (held.file != null or held.end < end) return false;
        }
        const i = floorOf(ext4.Range, "start", self.meta, end - 1);
        if (i) |x| if (self.meta[x].start + self.meta[x].len > first) return false;
        var bits: Block = undefined;
        for (first..end) |b| {
            const bit = b - self.geo.first_data;
            if (b == first or bit % self.geo.bpg == 0) {
                if (!self.readNewest(self.geo.groups[@intCast(bit / self.geo.bpg)].bbitmap, &bits)) return false;
            }
            const at: usize = @intCast(bit % self.geo.bpg);
            if (bits[at / 8] >> @intCast(at % 8) & 1 != 0) return false;
            // A copy the log holds of what a block was can still be written there.
            if (self.newest(b).waits()) return false;
        }
        return true;
    }

    /// The guest wrote blocks `first..first+n` and what they hold now is not read: a gap, and
    /// nothing is believed of them any more.
    pub fn unread(self: *Observer, reason: GapReason, first: u64, n: u64) void {
        self.dropWritten(first, n, false);
        self.gap(.{ .reason = reason, .block = first });
        self.version +%= 1;
        const range: ext4.Range = .{ .start = first, .len = n };
        for (self.shadows, 0..) |*s, i| {
            if (self.shadow_at.get(s.block) != @as(u32, @intCast(i))) continue;
            if (within(range, s.block)) s.crossed = true;
        }
        var it = self.logged.map.iterator();
        while (it.next()) |e| {
            if (within(range, e.key_ptr.*)) e.value_ptr.at.crossed = true;
        }
        self.owners.forgetListed(range);
        self.forgetFilesOf(range);
        if (within(range, 0)) self.recovers = null;
        if (within(range, 0)) self.reader.get(0, &self.block_0) catch @memset(&self.block_0, 0);
        self.lookAtLayout(range);
        for (self.jruns) |r| {
            if (!overlap(range, r.pblk, r.len)) continue;
            switch (self.following) {
                // Where the log goes is not known, and this says nothing of it.
                .off, .lost => {},
                .found, .whole, .again => if (within(range, self.fsBlockOf(0))) self.lose() else self.again(self.tail),
            }
            return;
        }
        const ours = for (self.meta) |r| {
            if (overlap(range, r.start, r.len)) break true;
        } else self.names.holdsAny(range);
        if (ours) self.forgetNames();
    }

    fn within(r: ext4.Range, b: u64) bool {
        return b >= r.start and b - r.start < r.len;
    }

    fn overlap(r: ext4.Range, start: u64, len: u64) bool {
        return r.start < start +| len and start < r.start +| r.len;
    }

    // --- Where the journal and the filesystem's tables are.

    /// Whether block `b` says where the journal is, or the filesystem's tables: the superblock, a block of
    /// the group descriptors, or of the journal's inode and of what lists its blocks.
    fn goesBy(self: *const Observer, b: u64) bool {
        if (self.jinode == null) return false;
        if (b == 0 or self.geo.describes(b)) return true;
        const listed_there = std.mem.indexOfScalar(u64, self.jtree, b) != null;
        const at = self.geo.inodeLoc(self.geo.journal_ino) catch return listed_there;
        return at.block == b or listed_there;
    }

    /// Whether `data`, as block `b`, says that they are elsewhere than at the start. A running kernel does
    /// not move them, and writes nothing in the blocks that list the journal's.
    fn moves(self: *const Observer, b: u64, data: *const Block) bool {
        const was = self.jinode orelse return false;
        if (b == 0 and !self.geo.laidOutBy(data[1024..2048])) return true;
        if (self.geo.describes(b) and !self.geo.describedBy(b, data)) return true;
        const at = self.geo.inodeLoc(self.geo.journal_ino) catch return true;
        if (at.block == b) {
            const now = ext4.Inode.parse(data[at.off..][0..self.geo.inode_size]) catch return true;
            if (now.mode != was.mode or now.size != was.size or now.flags != was.flags or !std.mem.eql(u8, &now.iblock, &was.iblock)) return true;
        }
        return std.mem.indexOfScalar(u64, self.jtree, b) != null;
    }

    /// The first block a transaction gives that moves them, its copies read from `src`, or null. One whose
    /// copy cannot be read may.
    fn movedBy(self: *const Observer, tags: []const jbd2.Tag, src: jbd2.Source) ?u64 {
        for (tags) |tag| {
            if (!self.goesBy(tag.fs_block)) continue;
            var data: Block = undefined;
            jbd2.Txn.dataOf(tag, src.get(src.ctx, tag.pos) orelse return tag.fs_block, &data);
            if (self.moves(tag.fs_block, &data)) return tag.fs_block;
        }
        return null;
    }

    /// Looks at what the disk says of them in `range`, whose blocks were written and not read.
    fn lookAtLayout(self: *Observer, range: ext4.Range) void {
        const at: u64 = if (self.geo.inodeLoc(self.geo.journal_ino)) |l| l.block else |_| 0;
        for ([_]u64{ 0, at }) |b| self.lookAtBlock(range, b);
        for (0..@intCast(self.geo.gdt_blocks)) |i| self.lookAtBlock(range, self.geo.first_data + 1 + i);
        for (self.jtree) |b| self.lookAtBlock(range, b);
    }

    fn lookAtBlock(self: *Observer, range: ext4.Range, b: u64) void {
        if (!within(range, b) or !self.goesBy(b)) return;
        var data: Block = undefined;
        self.reader.get(b, &data) catch return self.leave(b);
        if (self.moves(b, &data)) self.leave(b);
    }

    /// Block `b` moved them: a gap says so once for the run. What the log gives from then on is not what the
    /// next start writes back, and a block may be another file's.
    fn leave(self: *Observer, b: u64) void {
        if (self.elsewhere != null) return;
        self.elsewhere = b;
        self.gap(.{ .reason = .journal, .block = b });
        self.lose();
        if (!self.keepPlace()) self.gap(.{ .reason = .journal, .block = b });
    }

    // --- The log.

    /// The guest wrote blocks `first..first+n`: lets go of each copy kept of what lay there, and of what
    /// it was to the next transaction. Every write passes here before anything else is made of it, so that
    /// what is kept is what the disk holds at its position, or there is nothing.
    ///
    /// A kernel writes each block of a transaction once: one of the journal's own that is written over was
    /// put there by somebody else, and is one gap. `say_planted` is false when the write is a gap already.
    fn dropWritten(self: *Observer, first: u64, n: u64, say_planted: bool) void {
        for (self.jruns) |r| {
            const from = @max(first, r.pblk);
            const to = @min(first +| n, r.pblk + r.len);
            if (from >= to) continue;
            const at: usize = @intCast(r.pos + (from - r.pblk));
            for (at..at + @as(usize, @intCast(to - from))) |pos| {
                self.dropCopy(pos);
                const was = self.links[pos];
                self.links[pos] = .{};
                if (was.owed and say_planted) self.gap(.{ .reason = .replayed_transaction, .block = self.fsBlockOf(@intCast(pos)) });
            }
        }
    }

    /// The guest wrote `data` at position `pos` of the journal.
    fn journalWritten(self: *Observer, pos: u32, data: *const Block) void {
        const sup = self.sup orelse return;
        if (pos == 0) return self.superWritten(data);
        // What the names' reader read there is not what it holds.
        const read = dist(&sup, self.step.from, pos) < self.step.len;
        if (read) self.epoch +%= 1;
        const tagged = ext4.be32(data, 0) == jbd2.magic;
        const kind = ext4.be32(data, 4);
        const seq = ext4.be32(data, 8);
        const commit = tagged and kind == jbd2.block_commit;
        // What is in doubt starts at the next transaction at the latest, whatever the guest numbered this
        // one: the matcher takes all before the one named as told.
        const rewritten: Gap = .{ .reason = .replayed_transaction, .block = self.fsBlockOf(pos), .commit = if (tagged) @min(seq, self.next.seq) else 0 };
        // The log may have gone on there until this write landed.
        if (dist(&sup, self.ended.from, pos) < self.ended.len) self.astray(pos);
        const blind = switch (self.following) {
            .off => return,
            // The kernel writes its superblock before anything of a log of its own.
            .found => {
                self.gap(rewritten);
                return self.again(self.tail);
            },
            .again, .lost => true,
            .whole => false,
        };
        if (blind) {
            // Its commit is said by its number, so that nobody waits for what it gives.
            if (commit) self.gap(.{ .reason = .resync, .commit = @min(seq, self.next.seq) }) else self.astray(pos);
            if (commit and seq == self.next.seq) self.next.seq +%= 1;
            // What was looked up there is not what the log holds, nor what the reader may have noted of it.
            const looked = switch (self.following) {
                .again => |a| read or dist(&sup, self.tail.pos, pos) < a.len,
                .off, .found, .whole, .lost => false,
            };
            if (looked) return self.again(self.tail);
        } else if (self.isLive(pos)) {
            // No kernel writes over a transaction before its superblock says that it is done with it.
            self.gap(rewritten);
            if (!self.takeOff(&sup, pos)) return self.again(self.tail);
        }
        if (commit and blind and self.tail.pos != 0) self.endsAt(&sup, pos, seq);
        if (!blind) {
            if (self.early) self.grew = true;
            if (tagged and self.broken and seq == self.next.seq +% 1) {
                // The kernel went on: what it committed is not in the log, and what it writes from now on is
                // not either until the log starts past it.
                self.gap(.{ .reason = .resync, .commit = self.next.seq });
                self.next.seq = seq;
                self.lose();
                return self.journalWritten(pos, data);
            }
            if (tagged and (self.tail.pos == 0 or seq != self.next.seq)) {
                // Another transaction than the one due, or one while the log is empty: the log does not go
                // on there. One that waits there for its number is read once the log comes to it.
                if (!self.early) self.gap(rewritten);
                return;
            }
            const link: Link = .of(&sup, self.next.seq, data);
            self.links[pos] = link;
            self.links[pos].owed = tagged;
            if (tagged) {
                self.grew = true;
                self.own +|= 1;
            }
        }
        self.landed +|= 1;
        // What lands while the log is looked up may be of the transaction that comes after its end.
        if (!self.skipping) self.keepJournal(pos, data);
        if (!commit) return;
        if (!blind) {
            self.commit_at = pos;
            return;
        }
        // What it gives is looked up with the rest of the log.
        self.dropKept();
        self.version +%= 1;
    }

    /// A write at position `pos` of a journal that cannot be followed now: a gap, once for each write
    /// of the guest.
    fn astray(self: *Observer, pos: u32) void {
        if (self.log_said) return;
        self.log_said = true;
        self.gap(.{ .reason = .replayed_transaction, .block = self.fsBlockOf(pos) });
    }

    /// Applies the transaction that comes next once its commit block landed in the write just told and all
    /// else of it before: the kernel writes that one last. Another that leads to a commit block there
    /// already has the log give what no kernel committed yet, and one that nothing leads to is not of the
    /// log: each is a gap, and the kernel's own is waited for.
    fn applyCommit(self: *Observer) void {
        const sup = self.sup orelse return;
        const landed_at = self.commit_at;
        self.commit_at = null;
        const whole = switch (self.following) {
            .whole => true,
            .off, .found, .lost, .again => false,
        };
        if (!self.grew or !whole) return;
        const pos = switch (self.leadsTo(&sup)) {
            .open => {
                if (self.early) self.gap(self.goneOn(0)) else if (landed_at) |at| {
                    self.gap(.{ .reason = .replayed_transaction, .block = self.fsBlockOf(at) });
                    self.links[at].owed = false;
                }
                self.early = false;
                self.broken = self.broken or (landed_at != null and self.own > 1);
                return;
            },
            .unsure => {
                self.early = true;
                if (landed_at == null) return self.gap(self.goneOn(0));
                // The kernel may have committed it.
                self.gap(self.goneOn(self.next.seq));
                return self.again(self.tail);
            },
            .whole => |at| at,
        };
        // What the log gave until now may be more than what the kernel commits.
        if (self.early or pos != landed_at) self.gap(self.goneOn(0));
        self.early = pos != landed_at;
        if (self.early) {
            self.broken = self.broken or landed_at != null;
            return;
        }
        self.endsAt(&sup, pos, self.next.seq);
        if (!self.skipping) return self.committed(&sup, pos);
        self.gap(.{ .reason = .table_full, .block = self.fsBlockOf(pos), .commit = self.next.seq });
        // Its number is said, so that nobody waits for it to be applied.
        self.gap(.{ .reason = .resync, .commit = self.next.seq });
        self.miss(&sup);
    }

    /// The gap of a log that goes on where the next transaction goes, by blocks its kernel did not write.
    fn goneOn(self: *const Observer, commit: u32) Gap {
        return .{ .reason = .replayed_transaction, .block = self.fsBlockOf(self.next.pos), .commit = commit };
    }

    /// The commit block of transaction `seq` landed at `pos`: what lies from the tail up to it is of the log.
    fn endsAt(self: *Observer, sup: *const jbd2.Super, pos: u32, seq: u32) void {
        self.head = .{ .pos = sup.next(pos), .seq = seq +% 1 };
        self.head_known = true;
        self.kept_len = dist(sup, self.tail.pos, pos) + 1;
    }

    /// The guest wrote over position `pos` of the log. When nothing lies from there to its end but
    /// transactions that gave nothing, it ends before the one that lay there again, and all that is known
    /// stands: whoever wrote them was not the kernel. False when more lay there.
    fn takeOff(self: *Observer, sup: *const jbd2.Super, pos: u32) bool {
        const len = dist(sup, self.bare.pos, self.next.pos);
        const at = dist(sup, self.bare.pos, pos);
        if (at >= len) return false;
        var to = self.bare;
        var p = self.bare.pos;
        for (0..len) |i| {
            const seq = self.starts[p];
            const of_these = !seqBefore(seq, self.bare.seq) and seqBefore(seq, self.next.seq);
            if (of_these and i <= at) to = .{ .pos = p, .seq = seq };
            if (of_these and i >= at) self.starts[p] = none;
            p = sup.next(p);
        }
        self.starts[to.pos] = none;
        const bare = self.bare;
        self.begin(to);
        self.bare = bare;
        self.head = to;
        self.kept_len = dist(sup, self.tail.pos, to.pos);
        self.version +%= 1;
        self.epoch +%= 1;
        return true;
    }

    /// Whether a transaction that the log keeps lies over position `pos`: from its tail up to the
    /// last commit block.
    fn isLive(self: *const Observer, pos: u32) bool {
        const sup = self.sup orelse return false;
        return self.tail.pos != 0 and dist(&sup, self.tail.pos, pos) < self.kept_len;
    }

    /// Keeps a journal block until its transaction commits. When there is no room the transaction in
    /// flight is larger than is kept, which is a gap once it commits, and nothing of it is kept.
    fn keepJournal(self: *Observer, pos: u32, data: *const Block) void {
        const i = self.jfree.pop() orelse {
            self.dropKept();
            self.skipping = true;
            return;
        };
        self.jslot[pos] = i;
        self.jcache[i] = .{ .pos = pos, .live = true, .data = data.* };
    }

    fn dropCopy(self: *Observer, pos: usize) void {
        const i = self.jslot[pos];
        if (i == none) return;
        self.jcache[i].live = false;
        self.jslot[pos] = none;
        self.jfree.appendAssumeCapacity(i);
    }

    /// The commit block of the next transaction landed at `pos`.
    fn committed(self: *Observer, sup: *const jbd2.Super, pos: u32) void {
        const parsed = jbd2.parseTxn(sup, self.source(), self.next.pos, self.next.seq, self.txn_tags[0..self.txn_inodes.len], self.txn_revokes, &self.txn);
        const done = switch (parsed) {
            .done => self.txn.end == sup.next(pos),
            .missing, .not_here, .bad => false,
        };
        if (!done) {
            self.gap(.{ .reason = .transaction, .commit = self.next.seq });
            return self.miss(sup);
        }
        self.starts[self.next.pos] = self.next.seq;
        const bare = self.bare;
        const gave = self.apply(sup);
        const by = self.movedBy(self.txn.tagSlice(), self.source());
        self.sink.emit(self.sink.ctx, .{ .commit = self.txn.seq });
        self.dropKept();
        self.begin(self.head);
        if (by) |b| return self.leave(b);
        if (!gave) self.bare = bare;
        self.lookAhead();
    }

    /// The transaction that commits next goes at `at`, and nothing of it landed yet.
    fn begin(self: *Observer, at: Place) void {
        self.next = at;
        self.bare = at;
        self.early = false;
        self.own = 0;
        self.broken = false;
        self.landed = 0;
        self.links_read = 0;
        @memset(self.links, .{});
    }

    /// The next transaction, whose commit block just landed, is not seen whole: its gap was said. Where
    /// the log has the blocks it gives is looked up now, before the kernel writes them in place: one
    /// read for each block the guest wrote for it. One that takes more was there already in part, which
    /// is no kernel's: the log is looked up beside the writes.
    fn miss(self: *Observer, sup: *const jbd2.Super) void {
        const first = self.next;
        self.log_left = self.landed;
        self.begin(self.head);
        self.dropKept();
        if (!self.lookUp(sup, first)) return if (self.log_left == 0) self.again(self.tail) else self.lose();
        if (self.elsewhere != null) return;
        self.version +%= 1;
        self.epoch +%= 1;
        self.forgetNames();
        self.forgetFiles();
        self.lookAhead();
    }

    /// Notes what the transaction at `at` of the log on the disk gives. False when the log does not have
    /// it whole up to the commit block seen in the `log_left` blocks it may read, or gives more than there
    /// is room to note.
    fn lookUp(self: *Observer, sup: *const jbd2.Super, at: Place) bool {
        const disk: jbd2.Source = .{ .ctx = self, .get = onDisk };
        const t = &self.txn;
        switch (jbd2.parseTxn(sup, disk, at.pos, at.seq, self.txn_tags, self.txn_revokes, t)) {
            .done => if (t.end != self.next.pos) return false,
            .missing, .not_here, .bad => return false,
        }
        self.starts[at.pos] = at.seq;
        for (t.tagSlice()) |tag| {
            if (!self.geo.within(tag.fs_block, 1)) continue;
            self.dropShadow(tag.fs_block);
            if (!self.noted(tag.fs_block, .of(tag, at.seq))) return false;
        }
        // A block of them it gives is read once more.
        self.log_left = none;
        if (self.movedBy(t.tagSlice(), disk)) |b| {
            self.leave(b);
            return true;
        }
        // Its revoke blocks are read once more.
        self.log_left = @intCast(t.revoke_blocks);
        var revokes = t.revokes(sup, disk);
        while (revokes.next()) |b| self.settle(b);
        return true;
    }

    fn onDisk(ctx: *anyopaque, pos: u32) ?*const Block {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (self.log_left == 0) return null;
        self.log_left -= 1;
        return self.logBlock(pos);
    }

    fn logBlock(self: *Observer, pos: u32) ?*const Block {
        self.reader.get(self.fsBlockOf(pos), &self.log_block) catch return null;
        return &self.log_block;
    }

    /// What was there before the transaction that comes next began may have the log go on already.
    fn lookAhead(self: *Observer) void {
        self.grew = true;
        self.applyCommit();
    }

    /// Whether the disk holds a block of jbd2's of transaction `p.seq` at position `p.pos`.
    fn startsAt(self: *Observer, p: Place) bool {
        var data: Block = undefined;
        // One that cannot be read may be anything.
        self.reader.get(self.fsBlockOf(p.pos), &data) catch return true;
        return ext4.be32(&data, 0) == jbd2.magic and ext4.be32(&data, 8) == p.seq;
    }

    /// Follows the blocks of the next transaction on the disk, from the first each time and over what each
    /// position holds now: whatever was written over is what counts. That is a look at `links` for each of
    /// them, as many as the journal has at most. A position is read from the disk once, when nothing was
    /// seen of it, so that a guest has next to no more read than it wrote.
    fn leadsTo(self: *Observer, sup: *const jbd2.Super) Lead {
        const span = sup.maxlen - sup.first;
        var pos = self.next.pos;
        var passed: u32 = 0;
        while (passed < span) {
            const l = &self.links[pos];
            switch (l.is) {
                .unseen => {
                    if (self.links_read >= self.landed +| links_spare) return .unsure;
                    self.links_read += 1;
                    l.* = .of(sup, self.next.seq, self.logBlock(pos) orelse return .unsure);
                },
                .none, .commit, .leads => {},
            }
            switch (l.is) {
                .unseen => return .unsure,
                .none => return .open,
                .commit => return .{ .whole = pos },
                .leads => {},
            }
            passed += l.n;
            pos = sup.first + (pos - sup.first + l.n) % span;
        }
        return .unsure;
    }

    /// The journal's superblock is written again: it says where the log starts. Anything it says
    /// that was not seen is a gap, and the log is then followed from there.
    fn superWritten(self: *Observer, data: *const Block) void {
        const cur = self.sup orelse return;
        if (self.elsewhere != null) return self.astray(0);
        // The kernel that starts goes by whatever is written, or does not start on it, so after one that is
        // not the running kernel's own nothing is known of the log until the next.
        const s = (if (self.isSuper(data)) jbd2.Super.parse(data) else null) orelse {
            self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
            return switch (self.following) {
                .off => {},
                .found, .whole, .lost, .again => self.lose(),
            };
        };
        const x: Place = .{ .pos = s.start, .seq = s.sequence };
        if (self.unfollowed) |found| if (!x.eql(found)) {
            self.unfollowed = null;
            if (!self.keepPlace()) self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
        };
        switch (self.following) {
            .off => return,
            .found => |f| return self.ownLog(x, f.at, f.whole),
            .lost => {},
            .whole, .again => if (x.eql(self.tail)) return,
        }
        const good = switch (self.following) {
            // A log that is emptied gives no more what it was made to.
            .whole => self.holds(x) and !(self.early and x.pos == 0),
            .off, .found, .lost, .again => false,
        };
        if (!good) {
            const ahead = seqBefore(self.next.seq, x.seq);
            self.gap(.{ .reason = if (ahead) .resync else .journal, .block = self.fsBlockOf(0), .commit = self.next.seq });
            return self.again(x);
        }
        if (self.tail.pos == 0 or x.pos == 0) {
            // The kernel empties its log once every transaction is committed and none runs, and it does so
            // before it powers off: none will say whose a block is that still waits.
            if (x.pos == 0) self.settleLoose(0, false);
            self.begin(x);
            self.head = x;
            self.head_known = x.pos != 0;
            // What was there before may be of the transaction the log starts with.
            self.grew = x.pos != 0;
        }
        self.kept_len = if (self.tail.pos == 0 or x.pos == 0) 0 else self.kept_len -| dist(&cur, self.tail.pos, x.pos);
        self.tail = x;
        self.version +%= 1;
        self.epoch +%= 1;
    }

    /// Whether `data` is the running kernel's own write of the journal's superblock: it says where the log
    /// starts, hints where it goes on, and sets the revoke feature at the first revoke of the disk's life
    /// (`jbd2_journal_update_sb_log_tail()`, `jbd2_mark_journal_empty()`, `jbd2_journal_revoke()`). All
    /// else is as it was at the start, with the right checksum when the journal keeps them. A kernel that
    /// writes an error there has given up the journal.
    fn isSuper(self: *const Observer, data: *const Block) bool {
        const sup = self.sup orelse return false;
        for (data, self.sup_base, 0..) |now, was, i| {
            if (now == was) continue;
            switch (i) {
                // s_sequence, s_start; s_head; s_checksum
                0x18...0x1F, 0x58...0x5B, 0xFC...0xFF => {},
                // The low byte of s_feature_incompat
                0x2B => if ((now ^ was) & ~@as(u8, jbd2.incompat_revoke) != 0) return false,
                else => return false,
            }
        }
        return !sup.checksummed() or meta_csum.journalSuperOk(data[0..1024]);
    }

    /// Whether what a superblock says is what was seen: each block committed before its oldest
    /// transaction was written in place, and that one is where it says.
    fn holds(self: *Observer, x: Place) bool {
        const empty = self.tail.pos == 0;
        // A clean mount starts one sequence further, and an unmount leaves an empty log one further.
        const next = x.seq == self.next.seq or ((empty or x.pos == 0) and x.seq == self.next.seq +% 1);
        if (x.pos == 0) return next and !self.waitsBefore(null);
        if (self.waitsBefore(x.seq)) return false;
        // The next transaction may be on its way already, once none before it waits
        // (`jbd2_journal_get_log_tail()`): what landed of it was seen.
        if (next) return empty or x.pos == self.next.pos;
        return !seqBefore(x.seq, self.tail.seq) and seqBefore(x.seq, self.next.seq) and self.starts[x.pos] == x.seq;
    }

    /// Whether a block given by a transaction before `seq`, or by any, still waits to be written in
    /// place.
    fn waitsBefore(self: *const Observer, seq: ?u32) bool {
        for (self.shadows, 0..) |*s, i| {
            if (self.shadow_at.get(s.block) != @as(u32, @intCast(i))) continue;
            if (if (seq) |q| seqBefore(s.seq, q) else true) return true;
        }
        var it = self.logged.map.valueIterator();
        while (it.next()) |l| {
            if (if (seq) |q| seqBefore(l.seq, q) else true) return true;
        }
        return false;
    }

    /// The guest's kernel is done with the log it found, up to `end`, and starts its own at `x`.
    /// Where the log held anything that is said in one line: what it gave was written in place.
    fn ownLog(self: *Observer, x: Place, end: Place, whole: bool) void {
        const right = whole and !self.waitsBefore(null) and (x.seq == end.seq or x.seq == end.seq +% 1);
        if (!right) {
            self.gap(.{ .reason = if (whole) .journal else .resync, .block = self.fsBlockOf(0), .commit = if (whole) end.seq else self.tail.seq });
            return self.again(x);
        }
        if (!end.eql(self.tail)) self.gap(.{ .reason = .written_back, .commit = end.seq -% 1 });
        self.logged.clear();
        self.following = .whole;
        self.tail = x;
        self.begin(x);
        self.head = x;
        self.head_known = x.pos != 0;
        self.kept_len = 0;
        self.version +%= 1;
        self.epoch +%= 1;
        if (x.pos != 0) self.lookAhead();
    }

    fn isLost(self: *const Observer) bool {
        return switch (self.following) {
            .lost => true,
            .off, .found, .whole, .again => false,
        };
    }

    /// Nothing is known any more of the log, nor of what it gives, until a superblock says where it is.
    fn lose(self: *Observer) void {
        self.finishLoose();
        self.following = .lost;
        self.version +%= 1;
        self.epoch +%= 1;
        self.short = false;
        self.commit_at = null;
        self.dropKept();
        self.begin(self.next);
        if (self.shadow_at.map.count() > 0) for (self.shadows, 0..) |*s, i| {
            if (self.shadow_at.get(s.block) == @as(u32, @intCast(i))) self.dropShadow(s.block);
        };
        if (self.logged.map.count() > 0) self.logged.clear();
        @memset(self.starts, none);
        self.forgetNames();
        self.forgetFiles();
    }

    /// Follows the log again from the superblock on the disk, `x`: nothing known before is believed.
    fn again(self: *Observer, x: Place) void {
        self.lose();
        self.tail = x;
        if (x.pos != 0 and self.startsAt(x)) {
            self.following = .{ .again = .{ .at = x } };
            if (self.sup) |sup| {
                // With no commit seen, all of the log may be kept, as it may from the position where the
                // last commit ended. Where that is the next transaction's own place, none is.
                const len = if (self.head_known) dist(&sup, x.pos, self.head.pos) else 0;
                const none_kept = self.head_known and x.eql(self.head);
                self.kept_len = if (len == 0 and !none_kept) sup.maxlen - sup.first else len;
            }
            return;
        }
        // Nothing is in the log.
        self.following = .whole;
        self.begin(x);
        self.head = x;
        self.head_known = false;
        self.kept_len = 0;
    }

    fn get(ctx: *anyopaque, pos: u32) ?*const Block {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (pos >= self.jslot.len) return null;
        const s = self.jslot[pos];
        if (s == none) return null;
        return &self.jcache[s].data;
    }

    fn source(self: *Observer) jbd2.Source {
        return .{ .ctx = self, .get = get };
    }

    /// Lets go of every journal block kept: their transaction was applied, or is given up, or where the
    /// log goes is not known any more.
    fn dropKept(self: *Observer) void {
        self.skipping = false;
        if (self.jfree.items.len == self.jcache.len) return;
        for (self.jcache) |*s| if (s.live) self.dropCopy(s.pos);
    }

    /// How far position `pos` lies after `from` round the log.
    fn dist(sup: *const jbd2.Super, from: u32, pos: u32) u32 {
        const span = sup.maxlen - sup.first;
        if (pos < sup.first or from < sup.first) return 0;
        return (pos + span - from) % span;
    }

    const seqBefore = jbd2.seqBefore;

    /// The log looked up beside the writes says of block `b` what `l` says.
    fn lookedAt(self: *Observer, b: u64, l: Logged) void {
        if (!self.geo.within(b, 1)) return;
        if (!self.noted(b, l)) self.short = true;
    }

    /// The log is looked up to its end, or as far as it can be.
    fn lookedUp(self: *Observer, whole: bool) void {
        if (!whole) return self.lose();
        self.version +%= 1;
        self.epoch +%= 1;
        self.following = .whole;
    }

    // --- Where the newest bytes of a block are.

    /// Whether all that the log gives is known, and with it where the newest bytes of each block are.
    fn known(self: *const Observer) bool {
        return switch (self.following) {
            .whole => !self.early,
            .found => |f| f.whole,
            .off, .lost, .again => false,
        };
    }

    /// Where the newest committed bytes of a block are: a copy kept, a position of the journal, or
    /// its own place. True only while `known`.
    const Newest = union(enum) {
        kept: *Shadow,
        log: *Logged,
        place,

        /// Whether the bytes wait to be written in place.
        fn waits(n: Newest) bool {
            return switch (n) {
                .kept, .log => true,
                .place => false,
            };
        }
    };

    fn newest(self: *const Observer, b: u64) Newest {
        if (self.shadow_at.get(b)) |i| return .{ .kept = &self.shadows[i] };
        const l = self.logged.map.getPtr(std.math.cast(u32, b) orelse return .place) orelse return .place;
        return .{ .log = l };
    }

    /// Reads the newest committed bytes of block `b`.
    fn readNewest(self: *Observer, b: u64, out: *Block) bool {
        switch (self.newest(b)) {
            .kept => |s| out.* = s.data,
            .log => |l| l.read(self.reader, self.fsBlockOf(l.at.pos), out) catch return false,
            .place => self.reader.get(b, out) catch return false,
        }
        return true;
    }

    /// The bytes that waited for block `b` are in its place, or are its bytes no more.
    fn settle(self: *Observer, b: u64) void {
        self.dropShadow(b);
        self.logged.remove(std.math.cast(u32, b) orelse return);
    }

    /// Notes what `l` says of block `b`. With no room for it, nothing is known of the log any more.
    fn note(self: *Observer, b: u64, l: Logged) void {
        if (self.noted(b, l)) return;
        self.gap(.{ .reason = .table_full, .block = b, .commit = l.seq });
        self.lose();
    }

    /// False when there is no room for it.
    fn noted(self: *Observer, b: u64, l: Logged) bool {
        return self.logged.put(std.math.cast(u32, b) orelse return false, l);
    }

    // --- Writes in place.

    /// Says the fact of the blocks written in place that was held for the next to join it.
    fn say(self: *Observer, pending: *?FileFact) void {
        var f = pending.* orelse return;
        pending.* = null;
        if (f.file) |k| {
            // The write itself says nothing of its file: its size and its mode are those of the
            // last commit.
            if (ext4.readInode(&self.geo, .{ .ctx = self, .read = readPrevious }, @intCast(k.ino))) |n| {
                f.mode = n.mode;
                f.size = n.size;
            } else |_| self.gap(.{ .reason = .structure, .ino = @intCast(k.ino) });
        }
        self.fact(0, f);
    }

    fn inPlace(self: *Observer, b: u64, data: *const Block, pending: *?FileFact) void {
        defer if (b == 0) {
            self.block_0 = data.*;
        };
        if (b == 0) {
            // A kernel says that the disk needs recovery before it starts a log, and empties the log before
            // it says otherwise. The one that starts on a disk that needs none wipes the log, and writes
            // nothing of it back.
            const now = self.needsRecovery(data);
            const turned = self.recovers != now;
            self.recovers = now;
            if (self.mayHold() and (turned or !now)) {
                self.settle(b);
                return self.outside(b, pending);
            }
        }
        const n = self.newest(b);
        if (n.waits()) {
            // The bytes a commit gave the block, written in its place: the copy is let go. When
            // others were written there meanwhile, this write changes the disk back.
            const crossed = switch (n) {
                .kept => |s| s.crossed,
                .log => |l| l.at.crossed,
                .place => false,
            };
            var held: Block = undefined;
            const read = (self.known() or self.early) and self.readNewest(b, &held);
            const same = read and std.mem.eql(u8, &held, data);
            // The log still gives its copy of the superblock: it is let go of once the kernel's own write
            // says nothing else than it.
            if (same or self.superWrite(b, if (read) &held else &self.block_0, data)) {
                self.settle(b);
                // A log that gives a transaction early may give the block other bytes than these.
                if (!self.early and !crossed) return;
            } else switch (n) {
                // The committed copy stays, for every later read of the block.
                .kept => |s| s.crossed = true,
                .log => |l| l.at.crossed = true,
                .place => {},
            }
            return self.outside(b, pending);
        }
        if (self.isMetadata(b)) {
            if (!self.superWrite(b, &self.block_0, data)) self.outside(b, pending);
            return;
        }
        self.endStep(b);
        const file = self.owners.lookup(b);
        if (file) |o| if (o.lists) {
            // It lists the file's blocks: which they are is not known until its inode changes.
            self.owners.forget(o.ino);
            return self.outside(b, pending);
        };
        const owner: ?types.FileKey = if (file) |o| .{ .dev = self.dev, .ino = o.ino, .gen = o.gen } else null;
        const op: types.FileOp = if (owner != null) .write else .unowned;
        var unsure = false;
        if (owner == null and self.geo.within(b, 1)) switch (self.following) {
            .whole, .found, .again => {
                if (self.loose.keep(b)) return;
                unsure = true;
            },
            // No transaction will say whose it is.
            .off, .lost => {},
        };
        if (pending.*) |*p| {
            // A fact held has an owner or is of none, and its operation says no more than that.
            const same = if (p.file) |f| (if (owner) |o| f.eql(o) else false) else owner == null and p.beside.unsure == unsure;
            if (same and joins(p, b)) return;
            self.say(pending);
        }
        pending.* = ofBlock(b, .{ .op = op, .file = owner, .beside = .{ .unsure = unsure } });
    }

    /// Says the blocks that still wait for a transaction that will not come, or be read: whose they are is
    /// not known.
    pub fn finishLoose(self: *Observer) void {
        var pending: ?FileFact = null;
        for (self.loose.older.slice()) |r| self.sayOlder(0, r, true, &pending);
        for (self.loose.fresh.slice()) |r| self.sayPart(0, .{ .op = .unowned, .beside = .{ .unsure = true } }, r.start, r.len, &pending);
        self.loose.older.clear();
        self.loose.fresh.clear();
        self.loose_age = 0;
        self.sayFact(0, &pending);
    }

    /// The computer ran for `ns` more. Says the blocks that wait once no transaction committed for a minute:
    /// the guest's kernel commits every half minute, unless it was told otherwise.
    pub fn ageLoose(self: *Observer, ns: u64) void {
        if (self.loose.isEmpty()) return;
        self.loose_age +|= ns;
        if (self.loose_age >= 60 * std.time.ns_per_s) self.finishLoose();
    }

    /// Whether block `block` waits for the transaction that says whose it is.
    pub fn waitsForOwner(self: *const Observer, block: u64) bool {
        return self.loose.meets(block, 1);
    }

    /// Says whose the blocks are that waited, now that transaction `seq` was told (0 for none). Those that
    /// landed since the one before can wait for one more, when `one_more` can come.
    fn settleLoose(self: *Observer, seq: u32, one_more: bool) void {
        var pending: ?FileFact = null;
        self.loose_age = 0;
        for (self.loose.older.slice()) |r| self.sayOlder(seq, r, false, &pending);
        self.loose.older.clear();
        // One can have been on its way to the log when they landed, and the one that ran then is the next.
        for (self.loose.fresh.slice()) |r| self.sayRun(seq, r, one_more, &pending);
        self.loose.fresh.clear();
        self.sayFact(seq, &pending);
    }

    /// The earlier write of a block written again may have been replaced by another file's data.
    fn sayOlder(self: *Observer, seq: u32, r: loose_mod.Run, stopped: bool, pending: *?FileFact) void {
        var b = r.start;
        const fresh = self.loose.fresh.slice();
        var at = self.loose.fresh.from(b);
        while (b < r.end()) {
            const to = if (at < fresh.len) @min(r.end(), fresh[at].start) else r.end();
            if (to > b) {
                if (stopped) {
                    if (!r.given) self.sayPart(seq, .{ .op = .unowned, .beside = .{ .unsure = true } }, b, to - b, pending);
                } else self.sayRun(seq, .{ .start = b, .len = to - b, .given = r.given }, false, pending);
            }
            if (to == r.end()) break;
            b = fresh[at].end();
            at += 1;
        }
    }

    /// The blocks of `r`, by the file that holds them. Those that none holds can wait one more transaction.
    fn sayRun(self: *Observer, seq: u32, r: loose_mod.Run, may_wait: bool, pending: *?FileFact) void {
        var b = r.start;
        while (b < r.end()) {
            const held = self.owners.upTo(b);
            var to = @min(r.end(), held.end);
            defer b = to;
            if (held.file) |f| {
                if (f.lists or self.isMarked(f.ino, "blocks_said")) continue;
                self.sayPart(seq, .{ .op = .write, .file = .{ .dev = self.dev, .ino = f.ino, .gen = f.gen } }, b, to - b, pending);
                continue;
            }
            to = @min(to, self.groupEnd(b));
            const given = r.given or self.changesFree(b);
            if (may_wait and self.loose.older.append(.{ .start = b, .len = to - b, .given = given })) continue;
            if (may_wait or !given) self.sayPart(seq, .{ .op = .unowned, .beside = .{ .unsure = may_wait } }, b, to - b, pending);
        }
    }

    /// Adds blocks to the fact held, when it is of the same; else says that one and holds another.
    fn sayPart(self: *Observer, seq: u32, f: FileFact, start: u64, len: u64, pending: *?FileFact) void {
        if (pending.*) |*p| {
            const same = p.op == f.op and p.beside.unsure == f.beside.unsure and if (p.file) |x| (if (f.file) |y| x.eql(y) else false) else f.file == null;
            const last = &p.ranges[p.range_count - 1];
            if (same and last.start + last.len == start) {
                last.len += len;
                return;
            }
            if (same and p.range_count < p.ranges.len) {
                p.ranges[p.range_count] = .{ .start = start, .len = len };
                p.range_count += 1;
                return;
            }
            self.sayFact(seq, pending);
        }
        var one = f;
        one.ranges[0] = .{ .start = start, .len = len };
        one.range_count = 1;
        pending.* = one;
    }

    /// Says the fact held of transaction `seq`, with the state it leaves the file in.
    fn sayFact(self: *Observer, seq: u32, pending: *?FileFact) void {
        var f = pending.* orelse return;
        pending.* = null;
        if (f.file) |k| if (self.inode(@intCast(k.ino))) |n| {
            f.mode = n.mode;
            f.size = n.size;
            f.links = namesOf(&n);
        } else |_| self.gap(.{ .reason = .structure, .commit = seq, .ino = @intCast(k.ino) });
        self.fact(seq, f);
    }

    /// The first block past the group block `b` is in.
    fn groupEnd(self: *const Observer, b: u64) u64 {
        if (b < self.geo.first_data) return self.geo.first_data;
        return self.geo.first_data + ((b - self.geo.first_data) / self.geo.bpg + 1) * self.geo.bpg;
    }

    /// Whether the transaction being applied gives the bitmap that says whether block `b` is free.
    fn changesFree(self: *const Observer, b: u64) bool {
        if (!self.geo.within(b, 1) or b < self.geo.first_data) return false;
        return self.txn_at.get(self.geo.groups[@intCast((b - self.geo.first_data) / self.geo.bpg)].bbitmap) != null;
    }

    /// Block `b`, of the filesystem's own, was written in place with bytes no commit accounts for.
    fn outside(self: *Observer, b: u64, pending: *?FileFact) void {
        self.say(pending);
        self.gap(.{ .reason = .metadata_outside_journal, .block = b });
        self.endStep(b);
        // When it holds names or inodes, which are directories and what those name is no longer sure, nor
        // which blocks a file of those inodes holds.
        const inodes = self.firstInodeOf(b) != null;
        if (inodes) self.forgetFilesOf(.{ .start = b, .len = 1 });
        if (inodes or self.names.holds(b)) self.forgetNames();
    }

    /// Block `b` is written: what the names' reader read of it in this step is old.
    fn endStep(self: *Observer, b: u64) void {
        for (self.step.blocks[0..self.step.count]) |x| {
            if (x == b) self.version +%= 1;
        }
    }

    /// Whether `data`, written in place at `b`, is the kernel's own write of the primary
    /// superblock over `was`, what is in its place or what the log has for it: `ext4_commit_super()`
    /// writes it outside the journal at mount, at unmount and on errors. It is taken when block 0 holds
    /// the superblock, the boot sector before it and the rest of the block after it are as they were,
    /// its checksum holds when the filesystem keeps checksums, and every byte of the superblock that
    /// differs is one of `super_runtime`, or the recovery or orphan file's bit of the features. Anything
    /// else is a gap.
    fn superWrite(self: *const Observer, b: u64, was: *const Block, data: *const Block) bool {
        if (b != 0 or self.geo.first_data != 0) return false;
        if (!std.mem.eql(u8, data[0..1024], was[0..1024])) return false;
        if (!std.mem.eql(u8, data[2048..block_size], was[2048..block_size])) return false;
        const sb = data[1024..2048];
        const base = was[1024..2048];
        if (meta_csum.metadataCsum(base) and !meta_csum.superOk(sb)) return false;
        const recover: u32 = ext4.incompat_recover;
        if ((ext4.le32(sb, 0x60) ^ ext4.le32(base, 0x60)) & ~recover != 0) return false;
        const orphan_bit: u32 = if (ext4.le32(base, 0x5C) & ext4.compat_orphan_file != 0) ext4.ro_orphan_present else 0;
        if ((ext4.le32(sb, 0x64) ^ ext4.le32(base, 0x64)) & ~orphan_bit != 0) return false;
        for (sb, base, 0..) |now, then, i| {
            if (now == then) continue;
            if (i >= 0x60 and i < 0x68) continue;
            for (super_runtime) |range| {
                if (i >= range[0] and i < range[1]) break;
            } else return false;
        }
        return true;
    }

    /// Whether the log on the disk may give anything: where it goes is not known, or its superblock says
    /// that it starts somewhere.
    fn mayHold(self: *const Observer) bool {
        return self.isLost() or self.tail.pos != 0;
    }

    /// Whether block 0, as `data`, says that the journal is to be written back at the next start.
    fn needsRecovery(self: *const Observer, data: *const Block) bool {
        return self.geo.first_data != 0 or ext4.le32(data, 1024 + 0x60) & ext4.incompat_recover != 0;
    }

    fn isMetadata(self: *Observer, b: u64) bool {
        if (self.isStatic(b)) return true;
        return self.dirs.lookup(b) != null or self.names.holds(b);
    }

    fn dropShadow(self: *Observer, b: u64) void {
        const s = self.shadow_at.get(b) orelse return;
        self.shadow_at.remove(b);
        self.shadow_free.appendAssumeCapacity(s);
    }

    /// Keeps `data`, the bytes transaction `seq` gives `tag`'s block, until they are written in
    /// place.
    fn remember(self: *Observer, seq: u32, tag: jbd2.Tag, data: *const Block) void {
        const b = tag.fs_block;
        const i = self.shadow_at.get(b) orelse self.shadow_free.pop() orelse {
            // With no room for it, the log on the disk still has it: nobody writes there unseen.
            return self.note(b, .of(tag, seq));
        };
        self.shadows[i] = .{ .block = b, .seq = seq, .data = data.* };
        _ = self.shadow_at.put(b, i);
        self.logged.remove(std.math.cast(u32, b) orelse return);
    }

    /// Reads a block as the transaction being applied leaves it: its tags, then its newest bytes.
    fn readLayered(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (self.txn_at.get(b)) |i| {
            const tag = self.txn.tags[i];
            const copy = get(self, tag.pos) orelse return error.Unreadable;
            jbd2.Txn.dataOf(tag, copy, out);
            return;
        }
        if (!self.readNewest(b, out)) return error.Unreadable;
    }

    fn layered(self: *Observer) ext4.Reader {
        return .{ .ctx = self, .read = readLayered };
    }

    /// Reads a block as it was before the transaction being applied.
    fn readPrevious(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (!self.readNewest(b, out)) return error.Unreadable;
    }

    /// As `readLayered`, for the blocks of extent trees, as many as one call may read.
    fn readTree(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        try self.countTree();
        return readLayered(ctx, b, out);
    }

    /// As `readPrevious`, for the blocks of extent trees.
    fn readTreeBefore(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        try self.countTree();
        return readPrevious(ctx, b, out);
    }

    fn trees(self: *Observer) ext4.Reader {
        return .{ .ctx = self, .read = readTree };
    }

    fn countTree(self: *Observer) ext4.Error!void {
        if (!self.applying) return;
        if (self.treesSpent()) return error.Unreadable;
        self.tree_reads += 1;
    }

    /// Whether the call under way has read all the blocks of extent trees it may.
    fn treesSpent(self: *const Observer) bool {
        return self.applying and self.tree_reads >= self.tree_reads_max;
    }

    // --- Transactions.

    /// Applies the transaction just read, `self.txn`. Whether it gave a block, or took one back.
    fn apply(self: *Observer, sup: *const jbd2.Super) bool {
        const t = &self.txn;
        const seq = t.seq;
        self.version +%= 1;
        self.txn_at.clear();
        defer self.txn_at.clear();
        for (t.tagSlice(), 0..) |tag, i| _ = self.txn_at.put(tag.fs_block, @intCast(i));
        const freed_own = self.dropRevoked(sup);
        const tags = t.tagSlice();
        self.applying = true;
        @memset(self.rewritten[0..tags.len], null);
        self.left_out = 0;
        self.tell(seq, tags, self.txn_inodes[0..tags.len]);
        self.settleLoose(seq, true);
        const took = self.takeBack(sup, freed_own);
        self.applying = false;
        if (self.left_out > 0) self.gap(.{ .reason = .left_out, .commit = seq, .events = self.left_out });
        // The copies before the transaction were what it was compared with: they go last.
        for (tags) |tag| {
            const copy = get(self, tag.pos) orelse continue;
            if (!self.geo.within(tag.fs_block, 1)) continue;
            var data: Block = undefined;
            jbd2.Txn.dataOf(tag, copy, &data);
            self.remember(seq, tag, &data);
            if (self.isLost()) return true;
        }
        return took or tags.len > 0;
    }

    /// Takes the blocks the transaction revokes itself out of those it gives: the kernel that starts
    /// writes none of them. Returns the first of them. A kernel does not write such a transaction: a
    /// block it changes again is revoked no more, and one it frees is given no more.
    fn dropRevoked(self: *Observer, sup: *const jbd2.Super) ?u64 {
        const t = &self.txn;
        var first: ?u64 = null;
        var revokes = t.revokes(sup, self.source());
        while (revokes.next()) |b| {
            const i = self.txn_at.map.getPtr(b) orelse continue;
            i.* = none;
            if (first == null) first = b;
        }
        if (first == null) return null;
        var n: usize = 0;
        for (t.tagSlice()) |tag| {
            const i = self.txn_at.map.getPtr(tag.fs_block) orelse continue;
            if (i.* == none) continue;
            i.* = @intCast(n);
            t.tags[n] = tag;
            n += 1;
        }
        t.tag_count = n;
        revokes = t.revokes(sup, self.source());
        while (revokes.next()) |b| if (self.txn_at.get(b) == @as(u32, none)) self.txn_at.remove(b);
        return first;
    }

    /// Lets go of the copies of the blocks the transaction revokes: the kernel that starts writes none
    /// of those the log had until then, and each that waited is said as a block of the filesystem's own.
    /// A kernel revokes only what it freed. When the filesystem still holds one that waited, or when the
    /// transaction gave `own` itself, what the log said of it is taken back: one gap says so for the
    /// transaction, and the names and files are read again. Whether anything that is known went.
    fn takeBack(self: *Observer, sup: *const jbd2.Super, own: ?u64) bool {
        var held = own;
        var freed: ?FileFact = null;
        var revokes = self.txn.revokes(sup, self.source());
        while (revokes.next()) |b| {
            const waited = self.newest(b).waits();
            if (!waited) continue;
            if (held == null and !self.isFreed(b)) held = b;
            self.settle(b);
            if (freed) |*f| {
                if (joins(f, b)) continue;
                self.fact(self.txn.seq, f.*);
            }
            freed = ofBlock(b, .{ .op = .unowned, .metadata = true });
        }
        if (freed) |f| self.fact(self.txn.seq, f);
        self.gap(.{ .reason = .taken_back, .block = held orelse return freed != null, .commit = self.tail.seq });
        self.forgetNames();
        self.forgetFiles();
        return true;
    }

    /// Whether the transaction just told freed block `b`: ext4 clears its bit in the bitmap of the
    /// blocks with the same handle that revokes it, and gives it to nobody else before the commit. Root
    /// may write that bit as well: a block of the filesystem's own, one a directory keeps and one that
    /// lists a file's others are held whatever it says.
    fn isFreed(self: *Observer, b: u64) bool {
        if (!self.geo.within(b, 1) or b < self.geo.first_data or self.isMetadata(b)) return false;
        if (self.owners.lookup(b)) |f| if (f.lists) return false;
        const bit = b - self.geo.first_data;
        const i = self.txn_at.get(self.geo.groups[@intCast(bit / self.geo.bpg)].bbitmap) orelse return false;
        const copy = get(self, self.txn.tags[i].pos) orelse return false;
        var bits: Block = undefined;
        jbd2.Txn.dataOf(self.txn.tags[i], copy, &bits);
        const at: usize = @intCast(bit % self.geo.bpg);
        return bits[at / 8] >> @intCast(at % 8) & 1 == 0;
    }

    /// Says what the transaction being applied changed, and brings the names to what it leaves:
    /// they are kept up also once the call has said all it may.
    fn tell(self: *Observer, seq: u32, tags: []const jbd2.Tag, marks: []Marks) void {
        self.any_replaced = false;
        self.names_before = true;
        self.taken_known = false;
        self.grown = .{};
        for (tags, marks) |tag, *m| {
            m.* = .{};
            if (self.firstInodeOf(tag.fs_block)) |first| self.markInodes(tag.fs_block, first, m);
        }
        // A path is what it was when the change was made: what lost its last name is said by the
        // names before the transaction, and everything else by those after it.
        for (tags, marks) |tag, m| {
            if (m.removed != 0) self.inodeBlock(seq, tag.fs_block, m.removed, m.made);
        }
        for (tags, marks) |tag, m| self.dirsGone(seq, tag.fs_block, m.dirs_gone);
        self.nameTxn(tags, marks);
        self.names_before = false;
        // Inodes first: a directory's inode names the blocks its entries are in.
        for (tags, marks) |tag, m| {
            if (!self.geo.within(tag.fs_block, 1)) {
                self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = seq });
            } else if (self.firstInodeOf(tag.fs_block) == null) {
                continue;
            } else if (m.no_file) {
                self.fact(seq, ofBlock(tag.fs_block, .{ .op = .unowned, .metadata = true }));
            } else {
                self.inodeBlock(seq, tag.fs_block, ~m.removed, m.made);
            }
        }
        for (tags) |tag| self.listed(seq, tag.fs_block);
        // Each name that goes before any that comes: a file saved over another has its name last. A rename
        // is said with those that come, as its old name is left for nobody.
        for ([_]Way{ .goes, .comes }) |way| {
            for (tags, 0..) |tag, i| {
                if (!self.geo.within(tag.fs_block, 1) or self.firstInodeOf(tag.fs_block) != null) continue;
                if (self.directoryOf(tag.fs_block)) |dir| {
                    // `dirsGone` said the names of one that lost its own, by its path.
                    if (self.isMarked(dir, "removed")) continue;
                    self.dirBlock(seq, tag.fs_block, dir, way, &self.txn_had[i]);
                } else switch (way) {
                    .goes => {},
                    .comes => self.fact(seq, ofBlock(tag.fs_block, .{ .op = .unowned, .metadata = true })),
                }
            }
        }
        // What each inode taken into use holds, after its making: said here when no name in the
        // transaction named it.
        for (tags, marks) |tag, m| {
            const first = self.firstInodeOf(tag.fs_block) orelse continue;
            for (0..32) |i| {
                const bit = @as(u32, 1) << @intCast(i);
                if (m.made & bit == 0) continue;
                const ino = first + @as(u32, @intCast(i));
                const n = self.inode(ino) catch continue;
                const key: types.FileKey = .{ .dev = self.dev, .ino = ino, .gen = n.generation };
                if (m.named & bit == 0) self.fact(seq, .{ .op = .create, .file = key, .mode = n.mode, .size = n.size, .links = namesOf(&n), .metadata = true });
                const got = ext4.extents(&self.geo, &n, self.trees(), self.exts, self.tree) catch {
                    // Any other tree refused was a gap when the inode was learned.
                    if (self.treesSpent()) self.gap(.{ .reason = .evicted, .commit = seq, .ino = ino });
                    continue;
                };
                if (got.extents > 0) self.blocksChanged(seq, key, &n, self.exts[0..got.extents], .{});
                if (self.markOf(ino)) |x| x.of.blocks_said |= x.bit;
            }
        }
    }

    /// When block `b`, which the transaction gives, lists the blocks of a file or a directory whose inode
    /// does not change with it, which those are is read again. The kernel gives one alone when blocks it
    /// had set aside for a file are written.
    fn listed(self: *Observer, seq: u32, b: u64) void {
        const f = self.owners.lookup(b) orelse self.dirs.lookup(b) orelse return;
        if (!f.lists or self.isMarked(f.ino, "changed")) return;
        const n = self.inode(f.ino) catch return self.gap(.{ .reason = .structure, .commit = seq, .ino = f.ino });
        _ = self.learn(seq, f.ino, &n);
    }

    fn directoryOf(self: *Observer, b: u64) ?u32 {
        if (self.dirs.lookup(b)) |d| return if (d.lists) null else d.ino;
        return self.names.holder(b);
    }

    /// Inode `ino` as the transaction being applied leaves it.
    fn inode(self: *Observer, ino: u32) Error!ext4.Inode {
        return ext4.readInode(&self.geo, self.layered(), ino);
    }

    /// The inodes a block of an inode table changes, one at a time: those of a file, before or
    /// after. One that was only read changes nothing of its file.
    const Changed = struct {
        size: u32,
        old: *const Block,
        new: *const Block,
        at: u32 = 0,
        /// Some inode differs that is of no file, or was only read.
        passed: bool = false,

        const Change = struct { index: u5, o: ext4.Inode, n: ext4.Inode };

        fn next(c: *Changed) ?Change {
            for (c.at..block_size / c.size) |i| {
                c.at += 1;
                const ob = c.old[i * c.size ..][0..c.size];
                const nb = c.new[i * c.size ..][0..c.size];
                if (std.mem.eql(u8, ob, nb)) continue;
                const o = ext4.Inode.parse(ob) catch continue;
                const n = ext4.Inode.parse(nb) catch continue;
                // One free before and after was a file's within the transaction: its slot is said, so that a
                // file made and removed in hiding shows.
                if (onlyRead(ob, nb)) {
                    c.passed = true;
                    continue;
                }
                return .{ .index = @intCast(i), .o = o, .n = n };
            }
            return null;
        }

        /// Whether two copies of an inode differ in the time it was last read, and the checksum
        /// over it, and in nothing else.
        fn onlyRead(a: []const u8, b: []const u8) bool {
            const extra: usize = if (a.len > 130) ext4.le16(a, 128) else 0;
            for (a, b, 0..) |x, y, i| {
                if (x == y) continue;
                switch (i) {
                    // i_atime, and the low half of i_checksum
                    8...11, 0x7C...0x7D => {},
                    // The high half of i_checksum, and i_atime_extra
                    0x82...0x83, 0x8C...0x8F => if (i >= 128 + extra) return false,
                    else => return false,
                }
            }
            return true;
        }
    };

    /// The blocks of an inode table before and after the transaction, or null when the one before
    /// cannot be read.
    fn changesOf(self: *Observer, b: u64, old: *Block, new: *Block) ?Changed {
        if (!self.readNewest(b, old)) return null;
        self.layered().get(b, new) catch return null;
        return .{ .size = self.geo.inode_size, .old = old, .new = new };
    }

    /// Marks what the transaction does to each inode of block `b`, whose first is `first`.
    fn markInodes(self: *Observer, b: u64, first: u32, m: *Marks) void {
        var old: Block = undefined;
        var new: Block = undefined;
        // An old copy that cannot be read says nothing of what changed: every inode may have.
        var it = self.changesOf(b, &old, &new) orelse {
            m.dirs = std.math.maxInt(u32);
            return;
        };
        const size = self.geo.inode_size;
        // A directory the names hold is looked at whatever the old copy says: they may have it from an
        // entry that calls it one.
        for (0..block_size / size) |i| {
            if (!self.names.isDir(first + @as(u32, @intCast(i)))) continue;
            const n = ext4.Inode.parse(new[i * size ..][0..size]) catch continue;
            if (!isDirectory(&n) or n.links == 0) m.dirs |= @as(u32, 1) << @intCast(i);
        }
        while (it.next()) |c| {
            const bit = @as(u32, 1) << c.index;
            const at = @as(usize, c.index) * size;
            // The root is one directory for as long as the filesystem is.
            const other = first + c.index != root_ino and !sameFile(old[at..][0..size], new[at..][0..size]);
            m.changed |= bit;
            if (c.n.inUse() and (!c.o.inUse() or other)) m.made |= bit;
            if (c.n.inUse() and c.o.inUse() and other) {
                m.replaced |= bit;
                self.any_replaced = true;
            }
            const was_named = c.o.mode != 0 and c.o.links != 0;
            if (was_named and c.n.links == 0 and !other) m.removed |= bit;
            if (isDirectory(&c.o) or isDirectory(&c.n)) {
                m.dirs |= bit;
                if (self.names.whole(first + c.index)) m.whole |= bit;
            }
            if (was_named and isDirectory(&c.o) and (other or c.n.links == 0 or !isDirectory(&c.n))) m.dirs_gone |= bit;
        }
        m.no_file = it.passed and m.changed == 0;
    }

    /// Whether an inode's bytes before and after are of one file. ext4 draws a new generation each
    /// time it gives an inode to a file; the time the file was made, where the inode keeps it,
    /// tells one whose generation its owner set by hand (`chattr -v`).
    fn sameFile(old: []const u8, new: []const u8) bool {
        if (ext4.le32(old, 100) == ext4.le32(new, 100)) return true;
        const made_at = 0x90;
        const len = 8;
        if (old.len < made_at + len) return false;
        for ([_][]const u8{ old, new }) |b| {
            if (128 + @as(usize, ext4.le16(b, 128)) < made_at + len) return false;
        }
        const was = old[made_at..][0..len];
        return !std.mem.allEqual(u8, was, 0) and std.mem.eql(u8, was, new[made_at..][0..len]);
    }

    /// Says each inode of `which` that the transaction changes in block `b`; those of `made` it
    /// took into use.
    fn inodeBlock(self: *Observer, seq: u32, b: u64, which: u32, made: u32) void {
        const first = self.firstInodeOf(b) orelse return;
        var old: Block = undefined;
        var new: Block = undefined;
        var it = self.changesOf(b, &old, &new) orelse return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        while (it.next()) |c| {
            const bit = @as(u32, 1) << c.index;
            if (which & bit == 0) continue;
            const size = self.geo.inode_size;
            const at = @as(usize, c.index) * size;
            const nb = new[at..][0..size];
            var beside = besides(old[at..][0..size], nb, &c.o, &c.n);
            if (self.attributesRewritten(nb)) {
                beside.attributes = true;
                beside.accessed = false;
            }
            self.inodeChanged(seq, b, first + c.index, &c.o, &c.n, made & bit != 0, beside);
        }
    }

    /// Says each name that went with a directory of `gone`: the kernel frees a directory's blocks
    /// without logging what they lose. Names that are not all known are a gap.
    fn dirsGone(self: *Observer, seq: u32, b: u64, gone: u32) void {
        if (gone == 0) return;
        const first = self.firstInodeOf(b) orelse return;
        for (0..32) |i| {
            if (gone >> @intCast(i) & 1 == 0) continue;
            const dir = first + @as(u32, @intCast(i));
            var it = self.names.entries(dir);
            while (it.next()) |e| self.nameGoes(seq, e.block, dir, .{ .ino = e.ino, .name = e.name });
            if (!self.names.whole(dir)) self.gap(.{ .reason = .names_unknown, .commit = seq, .ino = dir });
        }
    }

    const Mark = struct { of: *Marks, bit: u32 };

    /// The marks of inode `ino`, when the transaction writes its block.
    fn markOf(self: *Observer, ino: u32) ?Mark {
        const loc = self.geo.inodeLoc(ino) catch return null;
        const i = self.txn_at.get(loc.block) orelse return null;
        return .{ .of = &self.txn_inodes[i], .bit = @as(u32, 1) << @intCast(loc.off / self.geo.inode_size) };
    }

    fn isMarked(self: *Observer, ino: u32, comptime what: []const u8) bool {
        const m = self.markOf(ino) orelse return false;
        return @field(m.of, what) & m.bit != 0;
    }

    fn isDirectory(n: *const ext4.Inode) bool {
        return switch (n.kind()) {
            .dir => true,
            .file, .link, .other => false,
        };
    }

    /// Whether the transaction being applied rewrites the block that holds the inode's extended
    /// attributes. Files with the same attributes share one, which then counts one more: that is no
    /// change of theirs.
    fn attributesRewritten(self: *Observer, inode_bytes: []const u8) bool {
        const at = ext4.Inode.attributesBlock(inode_bytes) orelse return false;
        const answer = &self.rewritten[self.txn_at.get(at) orelse return false];
        if (answer.*) |x| return x;
        var old: Block = undefined;
        var new: Block = undefined;
        answer.* = false;
        if (!self.readNewest(at, &old)) return false;
        readLayered(self, at, &new) catch return false;
        const rewritten = !ext4.sameAttributes(&old, &new);
        answer.* = rewritten;
        return rewritten;
    }

    /// What of a changed inode its line does not say.
    fn besides(ob: []const u8, nb: []const u8, o: *const ext4.Inode, n: *const ext4.Inode) types.Beside {
        const time = ext4.Inode.differs(ob, nb, .time);
        const owner = ext4.Inode.differs(ob, nb, .owner);
        const attributes = ext4.Inode.differs(ob, nb, .attributes);
        // The kernel cuts a file with no name left once no program holds it open, over as many
        // transactions as it takes, and gives it no new time until it is done. One that frees extents
        // of a block of the tree only takes them off the inode's count of blocks.
        const going = n.links == 0 and n.size == 0 and !time and !owner and !attributes and o.mode == n.mode and
            (o.size != 0 or !std.mem.eql(u8, &o.iblock, &n.iblock) or n.blocks < o.blocks);
        return .{
            .accessed = ext4.Inode.onlyAccessed(ob, nb),
            .freed = !n.inUse() or going,
            .unused = !n.inUse() and (!o.inUse() or o.generation != n.generation),
            .time = time,
            .owner = owner,
            .attributes = attributes,
        };
    }

    /// How many names a file has by its inode. A directory has one, and its inode counts those in it.
    fn namesOf(n: *const ext4.Inode) u16 {
        return switch (n.kind()) {
            .dir => @min(n.links, 1),
            .file, .link, .other => n.links,
        };
    }

    fn inodeChanged(self: *Observer, seq: u32, b: u64, ino: u32, o: *const ext4.Inode, n: *const ext4.Inode, made: bool, beside: types.Beside) void {
        const key: types.FileKey = .{ .dev = self.dev, .ino = ino, .gen = n.generation };
        const exts = self.learn(seq, ino, n);
        // One taken into use is said by its name, once the names are, and then by its blocks.
        if (made) return;
        const blocks_moved = !std.mem.eql(u8, &o.iblock, &n.iblock) and n.inUse();
        const what: types.What = .{
            .size = o.size != n.size,
            .mode = o.mode != n.mode,
            .mtime = o.mtime != n.mtime,
        };
        self.fact(seq, ofBlock(b, .{ .op = .change, .file = key, .what = what, .beside = beside, .mode = n.mode, .size = n.size, .links = namesOf(n), .metadata = true }));
        if (blocks_moved) {
            if (exts) |e| {
                self.blocksChanged(seq, key, n, e, .{ .freed = beside.freed });
                if (self.markOf(ino)) |x| x.of.blocks_said |= x.bit;
            }
        }
    }

    /// A change of a file's blocks: the data blocks its extents now hold, as file data, in as
    /// many facts as they need; one with none for a file that holds no block.
    fn blocksChanged(self: *Observer, seq: u32, key: types.FileKey, n: *const ext4.Inode, exts: []const ext4.Extent, beside: types.Beside) void {
        const per = types.limits.ranges_per_fact;
        const needed = @max(1, (exts.len + per - 1) / per);
        for (0..needed) |k| {
            var f: FileFact = .{ .op = .change, .file = key, .what = .{ .blocks = true }, .beside = beside, .mode = n.mode, .size = n.size, .links = namesOf(n) };
            const of = exts[k * per ..][0..@min(per, exts.len - k * per)];
            for (of, 0..) |e, i| f.ranges[i] = .{ .start = e.pblk, .len = e.len };
            f.range_count = @intCast(of.len);
            self.fact(seq, f);
        }
    }

    /// Learns where a file's data and a directory's entries lie, read through the transaction
    /// being applied; returns its extents, or null when its tree is refused.
    fn learn(self: *Observer, seq: u32, ino: u32, n: *const ext4.Inode) ?[]const ext4.Extent {
        // What the inode held before is no longer its own.
        self.dirs.forget(ino);
        self.owners.forget(ino);
        if (!n.inUse()) return &.{};
        const got = ext4.extents(&self.geo, n, self.trees(), self.exts, self.tree) catch |err| {
            const refused_as: GapReason = switch (err) {
                error.TooManyExtents => .table_full,
                else => .structure,
            };
            self.gap(.{ .reason = if (self.treesSpent()) .evicted else refused_as, .commit = seq, .ino = ino });
            return null;
        };
        const exts = self.exts[0..got.extents];
        const held = switch (n.kind()) {
            .dir => self.dirs.add(self, seq, ino, n.generation, exts, self.tree[0..got.tree]),
            .file, .link, .other => self.owners.add(self, seq, ino, n.generation, exts, self.tree[0..got.tree]),
        };
        if (!held) self.gap(.{ .reason = .table_full, .commit = seq, .ino = ino });
        return exts;
    }

    const Name = struct {
        ino: u32,
        name: []const u8,

        fn eql(a: Name, b: Name) bool {
            return a.ino == b.ino and std.mem.eql(u8, a.name, b.name);
        }
    };

    fn entries(block: *const Block, out: []Name) ext4.Error!usize {
        var it: ext4.Dirents = .{ .block = block };
        var n: usize = 0;
        while (try it.next()) |e| {
            if (n == out.len) return error.Dirent;
            out[n] = .{ .ino = e.ino, .name = e.name };
            n += 1;
        }
        return n;
    }

    fn has(list: []const Name, x: Name) bool {
        for (list) |y| {
            if (x.eql(y)) return true;
        }
        return false;
    }

    /// How many entries the two lists share at their start, and past those at their end: a change
    /// of a directory leaves the block's other entries in their order.
    fn sharedEnds(a: []const Name, b: []const Name) struct { usize, usize } {
        const n = @min(a.len, b.len);
        var head: usize = 0;
        while (head < n and a[head].eql(b[head])) head += 1;
        var tail: usize = 0;
        while (tail < n - head and a[a.len - 1 - tail].eql(b[b.len - 1 - tail])) tail += 1;
        return .{ head, tail };
    }

    const Way = enum { goes, comes };

    /// What the transaction did to the blocks of directory `dir`.
    const Growth = struct {
        dir: u32 = 0,
        how: enum {
            /// It has the blocks it had.
            same,
            /// It took some: `old_exts` are those it had. The kernel moves entries among the
            /// blocks of a directory only as it grows.
            grown,
            /// It was made: it had none.
            made,
            unknown,
        } = .same,
        old: usize = 0,
        /// Whether every name of it is known now, once that was asked.
        whole: ?bool = null,
    };

    fn growth(self: *Observer, dir: u32) Growth {
        if (self.grown.dir != dir) self.grown = self.growthOf(dir);
        return self.grown;
    }

    fn growthOf(self: *Observer, dir: u32) Growth {
        if (!self.isMarked(dir, "changed")) return .{ .dir = dir };
        const unknown: Growth = .{ .dir = dir, .how = .unknown };
        const before: ext4.Reader = .{ .ctx = self, .read = readPrevious };
        const o = ext4.readInode(&self.geo, before, dir) catch return unknown;
        if (self.isMarked(dir, "made") or !isDirectory(&o)) return .{ .dir = dir, .how = .made };
        const n = self.inode(dir) catch return unknown;
        if (o.size == n.size and std.mem.eql(u8, &o.iblock, &n.iblock)) return .{ .dir = dir };
        const got = ext4.extents(&self.geo, &o, .{ .ctx = self, .read = readTreeBefore }, self.old_exts, self.tree) catch return unknown;
        return .{ .dir = dir, .how = .grown, .old = got.extents };
    }

    /// Whether block `b` was directory `g.dir`'s before the transaction.
    fn hadBlock(self: *const Observer, g: Growth, b: u64) bool {
        return switch (g.how) {
            .same => true,
            .made, .unknown => false,
            .grown => for (self.old_exts[0..g.old]) |e| {
                if (b >= e.pblk and b - e.pblk < e.len) break true;
            } else false,
        };
    }

    /// Says the names that go from block `b` of directory `dir`, or those that come to it. `had`
    /// is which of its entries the directory had already, when it grew.
    fn dirBlock(self: *Observer, seq: u32, b: u64, dir: u32, way: Way, had: *const EntrySet) void {
        const g = self.growth(dir);
        var old: Block = undefined;
        var new: Block = undefined;
        var ob: [block_size / 8]Name = undefined;
        var nb: [block_size / 8]Name = undefined;
        // What a block held before the directory took it was never the directory's.
        const on = if (self.hadBlock(g, b)) self.entriesBefore(b, &old, &ob) else 0;
        const nn = if (self.layered().get(b, &new)) entries(&new, &nb) else |err| err;
        const olds = ob[0 .. on orelse return self.refused(seq, b, way)];
        const news = nb[0 .. nn catch return self.refused(seq, b, way)];
        const head, const tail = sharedEnds(olds, news);
        // Which names truly went, and which truly came: one that only moved to another block of
        // the directory did neither.
        var went: EntrySet = .empty;
        var came: EntrySet = .empty;
        var unsure = false;
        // The kernel moves names among the blocks of a directory only as it grows.
        const grew = switch (g.how) {
            .grown, .unknown => true,
            .same, .made => false,
        };
        for (olds, 0..) |o, i| {
            if (self.staysAt(o, i, olds.len, head, tail) or (!self.isReplaced(o.ino) and has(news, o))) continue;
            const there = grew and self.names.has(dir, o.ino, o.name);
            switch (self.moved(grew, o, there, grew and self.isWhole(dir))) {
                .no => went.set(i),
                .yes => {},
                .unknown => unsure = true,
            }
        }
        // `had` was filled only for a block the names hold.
        const filled = grew and self.names.holder(b) == dir and self.isMarked(dir, "whole");
        for (news, 0..) |e, i| {
            if (self.staysAt(e, i, news.len, head, tail) or (!self.isReplaced(e.ino) and has(olds, e))) continue;
            switch (self.moved(grew, e, had.isSet(i), filled)) {
                .no => came.set(i),
                .yes => {},
                .unknown => unsure = true,
            }
        }
        switch (way) {
            .goes => {
                var it = went.iterator(.{});
                while (it.next()) |i| {
                    if (self.pairOf(olds, &went, i, news, &came) == null or self.isTaken(dir, olds[i].name)) self.nameGoes(seq, b, dir, olds[i]);
                }
                if (unsure) self.gap(.{ .reason = .names_unknown, .block = b, .commit = seq, .ino = dir });
            },
            .comes => {
                var it = came.iterator(.{});
                while (it.next()) |i| {
                    const from = self.pairOf(news, &came, i, olds, &went);
                    const said = if (from) |o| self.isTaken(dir, o.name) else false;
                    self.nameComes(seq, b, dir, news[i], if (said) null else from);
                }
            },
        }
    }

    fn entriesBefore(self: *Observer, b: u64, old: *Block, out: []Name) ?usize {
        if (!self.readNewest(b, old)) return null;
        return entries(old, out) catch null;
    }

    /// Block `b` or its old copy cannot be read as a directory's.
    fn refused(self: *Observer, seq: u32, b: u64, way: Way) void {
        switch (way) {
            .goes => self.gap(.{ .reason = .structure, .block = b, .commit = seq }),
            .comes => {},
        }
    }

    /// Whether entry `i` of `len` lies where the lists before and after are the same, and is of
    /// the same file in both.
    fn staysAt(self: *Observer, e: Name, i: usize, len: usize, head: usize, tail: usize) bool {
        return (i < head or i >= len - tail) and !self.isReplaced(e.ino);
    }

    fn isReplaced(self: *Observer, ino: u32) bool {
        return self.any_replaced and self.isMarked(ino, "replaced");
    }

    /// The name of `other` that goes with name `i` of `mine` in a rename within the block: an
    /// inode's first name that went is its first that came, and so on. `these` and `those` are the
    /// names of each that went, or came.
    fn pairOf(self: *Observer, mine: []const Name, these: *const EntrySet, i: usize, other: []const Name, those: *const EntrySet) ?Name {
        const ino = mine[i].ino;
        // What was made had no name before, and what an inode named before was another file.
        if (self.isMarked(ino, "made")) return null;
        var n: usize = 0;
        var it = these.iterator(.{});
        while (it.next()) |k| {
            if (k == i) break;
            if (mine[k].ino == ino) n += 1;
        }
        var at = those.iterator(.{});
        while (at.next()) |k| {
            if (other[k].ino != ino) continue;
            if (n == 0) return other[k];
            n -= 1;
        }
        return null;
    }

    /// Whether another file may have name `name` of directory `dir` once the transaction is done, in this
    /// block of it or in another: a rename that leaves the name is then said as one that goes and one that
    /// comes, so that the name goes before the other file takes it. Two names of one hash are taken for one,
    /// and what is said is true either way.
    fn isTaken(self: *Observer, dir: u32, name: []const u8) bool {
        const taken = self.taken orelse return true;
        if (!self.taken_known) {
            self.taken_known = true;
            taken.* = .empty;
            for (self.txn.tagSlice()) |tag| {
                const of = self.directoryOf(tag.fs_block) orelse continue;
                var data: Block = undefined;
                var list: [block_size / 8]Name = undefined;
                self.layered().get(tag.fs_block, &data) catch continue;
                const n = entries(&data, &list) catch continue;
                for (list[0..n]) |e| taken.set(bitOf(of, e.name));
            }
        }
        return taken.isSet(bitOf(dir, name));
    }

    fn bitOf(dir: u32, name: []const u8) usize {
        return @intCast(std.hash.Wyhash.hash(dir, name) % NameSet.bit_length);
    }

    /// Whether an entry that went from a block of a directory that grew, or came to one, only moved
    /// to another block of it: then it is there on the other side of the transaction. When it is
    /// not, it went or came, if every name there is known.
    fn moved(self: *Observer, grew: bool, e: Name, there: bool, all: bool) enum { yes, no, unknown } {
        if (!grew or self.isMarked(e.ino, "made")) return .no;
        if (there) return .yes;
        return if (all or self.isMarked(e.ino, "removed")) .no else .unknown;
    }

    /// Whether every name of directory `dir`, the last one `growth` was asked for, is known.
    fn isWhole(self: *Observer, dir: u32) bool {
        return self.grown.whole orelse {
            const all = self.names.whole(dir);
            self.grown.whole = all;
            return all;
        };
    }

    /// Says that name `o` of directory `dir` went. The file is the one it named: its inode may be
    /// another's by now.
    fn nameGoes(self: *Observer, seq: u32, b: u64, dir: u32, o: Name) void {
        // It says one event: past the budget it is counted without reading its inode.
        if (self.saidAll()) {
            self.left_out += 1;
            return;
        }
        const entry = self.entryOf(seq, b, dir, o.name) orelse return;
        const was = ext4.readInode(&self.geo, .{ .ctx = self, .read = readPrevious }, o.ino) catch
            return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        self.fact(seq, ofBlock(b, .{ .op = .unlink, .file = .{ .dev = self.dev, .ino = o.ino, .gen = was.generation }, .entry = entry, .metadata = true }));
    }

    /// Says that name `e` of directory `dir` came, in the place of `from` in a rename.
    fn nameComes(self: *Observer, seq: u32, b: u64, dir: u32, e: Name, from: ?Name) void {
        // As for one that goes; a file made is named by it all the same.
        if (self.saidAll()) {
            if (from == null) if (self.markOf(e.ino)) |m| {
                m.of.named |= m.bit;
            };
            self.left_out += 1;
            return;
        }
        const entry = self.entryOf(seq, b, dir, e.name) orelse return;
        const n = self.inode(e.ino) catch return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        const key: types.FileKey = .{ .dev = self.dev, .ino = e.ino, .gen = n.generation };
        var f = ofBlock(b, .{ .op = .link, .file = key, .mode = n.mode, .size = n.size, .links = namesOf(&n), .entry = entry, .metadata = true });
        if (from) |o| {
            f.op = .rename;
            f.old = self.entryOf(seq, b, dir, o.name) orelse return;
        } else if (self.markOf(e.ino)) |m| {
            // The first name of a file that was made is its making; any other is a link to it.
            if (m.of.made & ~m.of.named & m.bit != 0) f.op = .create;
            m.of.named |= m.bit;
        }
        self.fact(seq, f);
    }

    fn entryOf(self: *Observer, seq: u32, b: u64, dir: u32, name: []const u8) ?types.Entry {
        const n = types.Name.of(name) catch {
            self.gap(.{ .reason = .name_too_long, .block = b, .commit = seq });
            return null;
        };
        return .{ .parent = dir, .name = n };
    }

    // --- Names and paths.

    /// No name kept is sure any more: they are read again from the disk.
    fn forgetNames(self: *Observer) void {
        self.version +%= 1;
        if (!self.names.isEmpty()) self.names.clear();
        self.search.restart();
        self.names.expect(root_ino);
    }

    /// Which file a block is of is not sure any more: a file's blocks are known again once its
    /// inode changes.
    fn forgetFiles(self: *Observer) void {
        self.owners.clear();
        self.dirs.clear();
        self.learnRoot();
    }

    /// Forgets which blocks each file and directory holds whose inode lies in `range`: what it says is not
    /// what it was.
    fn forgetFilesOf(self: *Observer, range: ext4.Range) void {
        self.owners.forgetOf(&self.geo, range);
        self.dirs.forgetOf(&self.geo, range);
        const root = self.geo.inodeLoc(root_ino) catch return;
        if (within(range, root.block)) self.learnRoot();
    }

    /// Brings the names to what the transaction leaves: the blocks of each directory it changes,
    /// then the entries of each block of one.
    fn nameTxn(self: *Observer, tags: []const jbd2.Tag, marks: []const Marks) void {
        const r = self.layered();
        for (tags, marks) |tag, m| {
            const first = self.firstInodeOf(tag.fs_block) orelse {
                // A block that lists the blocks of a directory: they are read again.
                if (self.names.lister(tag.fs_block)) |dir| self.takeDir(dir);
                continue;
            };
            for (0..block_size / self.geo.inode_size) |i| {
                const bit = @as(u32, 1) << @intCast(i);
                if (m.dirs & bit == 0) continue;
                const ino = first + @as(u32, @intCast(i));
                if (m.replaced & bit != 0) self.names.take(ino, .no_directory);
                self.takeDir(ino);
            }
        }
        // What a directory that grew had already, before any block of it is taken anew.
        for (tags, self.txn_had[0..tags.len]) |tag, *had| {
            had.* = .empty;
            const dir = self.names.holder(tag.fs_block) orelse continue;
            switch (self.growth(dir).how) {
                .grown, .unknown => {},
                .same, .made => continue,
            }
            var data: Block = undefined;
            r.get(tag.fs_block, &data) catch continue;
            var list: [block_size / 8]Name = undefined;
            const n = entries(&data, &list) catch continue;
            for (list[0..n], 0..) |e, i| {
                if (self.names.has(dir, e.ino, e.name)) had.set(i);
            }
        }
        var data: Block = undefined;
        for (tags) |tag| {
            if (!self.names.holds(tag.fs_block)) continue;
            r.get(tag.fs_block, &data) catch {
                self.names.refuseBlock(tag.fs_block);
                continue;
            };
            self.names.store(tag.fs_block, &data, false);
        }
    }

    /// The names take which blocks directory `ino` has now. When the call has read all the blocks of
    /// trees it may, the directory is left for the names' reader.
    fn takeDir(self: *Observer, ino: u32) void {
        const read = readDir(&self.geo, self.layered(), self.trees(), ino, self.exts, self.tree);
        const refused_now = switch (read) {
            .refused => self.treesSpent(),
            .blocks => |b| blk: {
                self.noteEntries(ino, b.exts);
                break :blk false;
            },
            .no_directory => false,
        };
        if (!refused_now) return self.names.take(ino, read);
        self.names.take(ino, .no_directory);
        self.names.expect(ino);
    }

    /// Notes where to look for the names of the entries in the blocks the transaction gives directory `dir`,
    /// for those that have no room.
    fn noteEntries(self: *Observer, dir: u32, exts: []const ext4.Extent) void {
        if (!self.names.left_out) return;
        for (exts) |e| for (0..e.len) |i| {
            if (self.txn_at.get(e.pblk + i) == null) continue;
            var data: Block = undefined;
            self.layered().get(e.pblk + i, &data) catch continue;
            var it: ext4.Dirents = .{ .block = &data };
            while (it.next() catch null) |d| self.search.seen(d.ino, dir);
        };
    }

    /// What names inode `ino`: the name kept, or, when some had no room, the one the disk holds. It is good
    /// until the next call.
    fn nameOf(self: *Observer, ino: u32) ?names_mod.Found {
        if (self.names.of(ino)) |f| return f;
        if (!self.names.left_out or !self.known()) return null;
        if (!self.in_call) self.search.left = name_search.reads_max;
        return self.search.find(&self.geo, if (self.names_before) .{ .ctx = self, .read = readPrevious } else self.layered(), ino);
    }

    /// Directory `ino` as `r` reads its inode, and `trees_of` the blocks that list its own: those
    /// are in `exts`, and the ones that list them in `tree`.
    fn readDir(geo: *const ext4.Geo, r: ext4.Reader, trees_of: ext4.Reader, ino: u32, exts: []ext4.Extent, tree: []u64) names_mod.Read {
        const n = ext4.readInode(geo, r, ino) catch return .refused;
        if (!isDirectory(&n) or n.links == 0) return .no_directory;
        const got = ext4.extents(geo, &n, trees_of, exts, tree) catch return .refused;
        return .{ .blocks = .{ .gen = n.generation, .exts = exts[0..got.extents], .tree = tree[0..got.tree] } };
    }

    /// The part of the log to look up, or null when none is.
    fn logUnread(self: *const Observer) ?Place {
        return switch (self.following) {
            .found => |f| if (f.whole) null else f.at,
            .again => |a| a.at,
            .off, .whole, .lost => null,
        };
    }

    /// Whether something of the log or some of the disk's names is still to be read, and can be.
    pub fn namesWait(self: *const Observer) bool {
        return self.logUnread() != null or (self.known() and self.names.unread());
    }

    /// The path of inode `ino` from the names of the disk as the last transaction left them, built
    /// from its end in `out` and never longer than it. An inode with no name known on the way to the root
    /// gives `<orphan INO>` in its place; a path that would not fit, as a loop of directories would
    /// not, starts again at the inode it could not name, as `<deep INO>/rest`.
    pub fn path(self: *Observer, ino: u32, out: *[path_max]u8) []const u8 {
        // Room kept at the front for the longest mark, `<orphan 4294967295>`.
        const mark_max = 20;
        var at: usize = path_max;
        var cur = ino;
        // Each name takes two bytes at least: no path holds more than half `path_max` of them.
        for (0..path_max / 2 + 1) |_| {
            if (cur == root_ino) {
                if (at == path_max) {
                    out[0] = '/';
                    return out[0..1];
                }
                return out[at..];
            }
            const r = self.nameOf(cur) orelse return mark(out, at, "orphan", cur);
            if (at < mark_max + 1 + r.name.len) return mark(out, at, "deep", cur);
            at -= r.name.len;
            @memcpy(out[at..][0..r.name.len], r.name);
            at -= 1;
            out[at] = '/';
            cur = r.parent;
        }
        return mark(out, at, "deep", cur);
    }

    /// `<what INO>` written before `out[at..]`, which keeps room for it.
    fn mark(out: *[path_max]u8, at: usize, what: []const u8, ino: u32) []const u8 {
        var buf: [24]u8 = undefined;
        const m = std.fmt.bufPrint(&buf, "<{s} {d}>", .{ what, ino }) catch return out[at..];
        const start = at - m.len;
        @memcpy(out[start..][0..m.len], m);
        return out[start..];
    }
};

/// What keeps the observer still while its names are read on a thread beside the guest's writes.
/// The disk itself is read with nothing held.
pub const Guard = struct {
    ctx: *anyopaque,
    lock: *const fn (*anyopaque) void,
    unlock: *const fn (*anyopaque) void,

    /// Nothing is written while the names are read.
    pub const alone: Guard = .{ .ctx = @constCast(&still), .lock = nothing, .unlock = nothing };
    const still: u8 = 0;
    fn nothing(_: *anyopaque) void {}
};

/// Reads the names of the disk into the observer, one directory, block or transaction of the log
/// a step. No write waits for a read: a block is read with nothing held, and taken only if the
/// observer is where it was when the step began and nobody wrote what was read, or else read again.
pub const NameReader = struct {
    gpa: std.mem.Allocator,
    obs: *Observer,
    guard: Guard,
    tags: []jbd2.Tag,
    revokes: []u32,
    exts: []ext4.Extent,
    tree: []u64,
    /// Where the observer was when the step began.
    version: u64 = 0,
    epoch: u32 = 0,
    /// The observer moved on during the step: it is taken again.
    again: bool = false,
    /// A journal block could not be read.
    failed: bool = false,
    /// The last block read, at `kept_version`: the inodes of a table come one after another.
    kept_at: u64 = std.math.maxInt(u64),
    kept_version: u64 = 0,
    kept: Block = undefined,
    /// The first of the blocks the disk was last told it reads soon.
    ahead: u64 = std.math.maxInt(u64),
    /// The journal block being read.
    data: Block = undefined,

    /// Blocks read ahead: the inodes of directories, and their blocks, come in runs.
    const ahead_blocks = 64;
    /// Tags, or revokes, taken from the log each time the observer is held.
    const chunk = 256;

    pub fn init(gpa: std.mem.Allocator, obs: *Observer, guard: Guard) error{OutOfMemory}!NameReader {
        // Room for any transaction the log can hold: the kernel's largest is a third of it
        // (`jbd2_journal_get_max_txn_bufs()` in Linux 6.12, a quarter in older ones), and root's may
        // be all of it. 20 bytes a position: 320 KiB for a journal of 64 MiB, 5 MiB for the largest.
        const room: usize = if (obs.sup) |s| s.maxlen else 0;
        const tags = try gpa.alloc(jbd2.Tag, room);
        errdefer gpa.free(tags);
        const revokes = try gpa.alloc(u32, room);
        errdefer gpa.free(revokes);
        const exts = try gpa.alloc(ext4.Extent, ext4.extents_max);
        errdefer gpa.free(exts);
        const tree = try gpa.alloc(u64, tree_max);
        return .{ .gpa = gpa, .obs = obs, .guard = guard, .tags = tags, .revokes = revokes, .exts = exts, .tree = tree };
    }

    pub fn deinit(self: *NameReader) void {
        self.gpa.free(self.tags);
        self.gpa.free(self.revokes);
        self.gpa.free(self.exts);
        self.gpa.free(self.tree);
    }

    fn hold(self: *NameReader) void {
        self.guard.lock(self.guard.ctx);
    }

    fn letGo(self: *NameReader) void {
        self.guard.unlock(self.guard.ctx);
    }

    /// Reads a little more; false when there is nothing to read now.
    pub fn step(self: *NameReader) bool {
        self.again = false;
        self.failed = false;
        self.hold();
        self.epoch = self.obs.epoch;
        self.version = self.obs.version;
        const log = self.obs.logUnread();
        const item = if (self.obs.known()) self.obs.names.nextUnread() else null;
        self.obs.step.count = 0;
        self.obs.step.len = 0;
        if (log) |at| self.obs.step.from = at.pos;
        self.letGo();
        if (log) |at| self.readLog(at) else self.readItem(item orelse return false);
        return true;
    }

    fn readItem(self: *NameReader, item: names_mod.Item) void {
        const r: ext4.Reader = .{ .ctx = self, .read = readNewest };
        switch (item) {
            .dir => |ino| {
                const got = Observer.readDir(&self.obs.geo, r, r, ino, self.exts, self.tree);
                self.hold();
                defer self.letGo();
                if (self.sure()) self.obs.names.take(ino, got);
            },
            .block => |b| {
                var data: Block = undefined;
                const read = if (r.get(b, &data)) true else |_| false;
                self.hold();
                defer self.letGo();
                if (!self.sure()) return;
                if (read) self.obs.names.store(b, &data, true) else self.obs.names.refuseBlock(b);
            },
        }
    }

    /// Whether what the step read is still the newest.
    fn sure(self: *const NameReader) bool {
        return !self.again and self.obs.version == self.version;
    }

    /// Reads the newest committed bytes of block `b`.
    fn readNewest(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *NameReader = @ptrCast(@alignCast(ctx));
        if (self.kept_at != b or self.kept_version != self.version) {
            self.kept_at = std.math.maxInt(u64);
            try self.readKept(b);
            self.kept_at = b;
            self.kept_version = self.version;
        }
        out.* = self.kept;
    }

    fn readKept(self: *NameReader, b: u64) ext4.Error!void {
        self.hold();
        const s = &self.obs.step;
        if (!self.sure() or s.count == s.blocks.len) {
            self.letGo();
            self.again = true;
            return error.Unreadable;
        }
        s.blocks[s.count] = b;
        s.count += 1;
        switch (self.obs.newest(b)) {
            .kept => |c| {
                self.kept = c.data;
                self.letGo();
            },
            .log => |held| {
                const l = held.*;
                self.letGo();
                try l.read(self.obs.reader, self.obs.fsBlockOf(l.at.pos), &self.kept);
            },
            .place => {
                self.letGo();
                if (b < self.ahead or b - self.ahead >= ahead_blocks) if (self.obs.reader.ahead) |ahead| {
                    ahead(self.obs.reader.ctx, b, ahead_blocks);
                    self.ahead = b;
                };
                try self.obs.reader.get(b, &self.kept);
            },
        }
    }

    // --- The log.

    /// Looks up the transaction at `at` in the log on the disk: where it put the blocks it gives.
    fn readLog(self: *NameReader, at: Place) void {
        const sup = self.obs.sup orelse return;
        var t: jbd2.Txn = .{};
        const src: jbd2.Source = .{ .ctx = self, .get = journalBlock };
        switch (jbd2.parseTxn(&sup, src, at.pos, at.seq, self.tags, self.revokes, &t)) {
            .done => {},
            .missing, .not_here => return self.logEnds(at, !self.failed),
            .bad => return self.logEnds(at, false),
        }
        if (!self.takeTags(&t)) return;
        const by = self.obs.movedBy(t.tagSlice(), src);
        if (self.failed) return self.logEnds(at, false);
        if (!self.takeRevokes(&sup, src, &t)) return self.logEnds(at, false);
        self.hold();
        defer self.letGo();
        const obs = self.obs;
        if (!self.logHolds()) return;
        if (by) |b| return obs.leave(b);
        obs.starts[at.pos] = at.seq;
        const next: Place = .{ .pos = t.end, .seq = at.seq +% 1 };
        switch (obs.following) {
            .found => |*f| f.at = next,
            // Root's log may go round the journal, and over its own start: it is longer than the journal
            // then, and what is left of it once its tail moves counts from there.
            .again => |*a| a.* = .{ .at = next, .len = a.len +| t.blocks_read },
            .off, .whole, .lost => {},
        }
    }

    /// Whether the log still is what the step reads: nobody wrote what it read of it, and its
    /// superblock says what it said. The kernel writes over a transaction only once the superblock
    /// says that it is done with it: a step that read a newer one in its place ends here.
    fn logHolds(self: *const NameReader) bool {
        return self.obs.epoch == self.epoch;
    }

    /// Notes where the log holds each block. False when the log moved on.
    fn takeTags(self: *NameReader, t: *const jbd2.Txn) bool {
        const obs = self.obs;
        var left = t.tagSlice();
        while (left.len > 0) {
            const some = left[0..@min(left.len, chunk)];
            left = left[some.len..];
            self.hold();
            defer self.letGo();
            if (!self.logHolds()) return false;
            for (some) |tag| obs.lookedAt(tag.fs_block, .of(tag, t.seq));
        }
        return true;
    }

    /// A block the transaction revokes was freed: no copy of it from before is its bytes. False
    /// when they cannot be read.
    fn takeRevokes(self: *NameReader, sup: *const jbd2.Super, src: jbd2.Source, t: *const jbd2.Txn) bool {
        var revokes = t.revokes(sup, src);
        var some: [chunk]u64 = undefined;
        while (true) {
            var n: usize = 0;
            while (n < some.len) : (n += 1) some[n] = revokes.next() orelse break;
            if (self.failed) return false;
            if (n == 0) return true;
            self.hold();
            defer self.letGo();
            if (!self.logHolds()) return true;
            for (some[0..n]) |b| self.obs.logged.remove(std.math.cast(u32, b) orelse continue);
        }
    }

    /// No whole transaction is at `at`: the log ends there, when it can be `read`.
    fn logEnds(self: *NameReader, at: Place, read: bool) void {
        self.hold();
        defer self.letGo();
        const obs = self.obs;
        if (!self.logHolds()) return;
        switch (obs.following) {
            .found => |*f| {
                if (!read or obs.short) return obs.lose();
                f.whole = true;
                obs.version +%= 1;
            },
            .again => |a| {
                // Commits that landed after `at` are of transactions the log does not give.
                const all = read and !obs.short and (!obs.head_known or a.len >= obs.kept_len);
                if (all) {
                    // What landed meanwhile may be of it.
                    obs.next = at;
                    obs.bare = at;
                    obs.head = at;
                    obs.kept_len = a.len;
                    obs.ended = .{ .from = at.pos, .len = obs.step.len };
                }
                obs.lookedUp(all);
            },
            .off, .whole, .lost => {},
        }
    }

    fn journalBlock(ctx: *anyopaque, pos: u32) ?*const Block {
        const self: *NameReader = @ptrCast(@alignCast(ctx));
        const obs = self.obs;
        self.hold();
        if (obs.sup) |*sup| obs.step.len = @max(obs.step.len, Observer.dist(sup, obs.step.from, pos) + 1);
        self.letGo();
        obs.reader.get(obs.fsBlockOf(pos), &self.data) catch {
            self.failed = true;
            return null;
        };
        return &self.data;
    }
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const image = @import("image.zig");
const names_test = names_mod.testing_dirs;

/// Keeps every event the observer says.
pub const Recorder = struct {
    events: std.ArrayList(Event) = .empty,
    gpa: std.mem.Allocator,

    fn emit(ctx: *anyopaque, e: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(self.gpa, e) catch return;
    }

    pub fn sink(self: *Recorder) Sink {
        return .{ .ctx = self, .emit = emit };
    }

    pub fn gaps(self: *const Recorder) usize {
        var n: usize = 0;
        for (self.events.items) |e| switch (e) {
            .gap => n += 1,
            .commit => {},
            .fact => {},
        };
        return n;
    }

    pub fn find(self: *const Recorder, op: types.FileOp) ?FileFact {
        for (self.events.items) |e| switch (e) {
            .fact => |f| {
                const have: usize = @backingInt(f.fact.op);
                const want: usize = @backingInt(op);
                if (have == want) return f.fact;
            },
            .gap => {},
            .commit => {},
        };
        return null;
    }
};

const MemReader = image.MemReader;

/// Block `b` of `disk` lands on the disk the observer reads, `seen`, and it is told.
fn land(obs: *Observer, seen: []u8, disk: []const u8, b: u64) void {
    const at: usize = @intCast(b * block_size);
    @memcpy(seen[at..][0..block_size], disk[at..][0..block_size]);
    obs.written(b, seen[at..][0..block_size]);
}

test "a file made, written and renamed is said as facts of its transaction" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const seen = try gpa.dupe(u8, disk);
    defer gpa.free(seen);
    var mr: MemReader = .{ .img = seen };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // The guest makes /notes.txt with one block of data at 30.
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.writeInode(logical, 11, 0x81A4, 10, 1, 30, 1, 5);
    image.setInodeUsed(logical, 11, true);
    image.setBlockUsed(logical, 30, true);
    try image.addEntry(logical, image.root_block, 11, "notes.txt", 1);
    image.writeInode(logical, image.root_ino, 0x41ED, block_size, 2, image.root_block, 1, 9);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{ image.inodeBlock(11), image.root_block, image.bbitmap_block, image.ibitmap_block }, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    const made = rec.find(.create).?;
    try testing.expectEqual(@as(u64, 11), made.file.?.ino);
    try testing.expectEqual(@as(u32, 5), made.file.?.gen);
    try testing.expectEqualStrings("notes.txt", made.entry.?.name.slice());
    try testing.expect(made.metadata);
    try testing.expect(rec.find(.unowned).?.metadata);
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // Its data lands in place: a write of the file, not metadata.
    var data: Block = @splat(0x61);
    obs.written(30, &data);
    const w = rec.find(.write).?;
    try testing.expectEqual(@as(u64, 11), w.file.?.ino);
    try testing.expect(!w.metadata);

    // The checkpoint writes the committed blocks in place: no gap.
    touched.clearRetainingCapacity();
    try j.checkpoint(logical, disk, &.{ image.inodeBlock(11), image.root_block, image.bbitmap_block, image.ibitmap_block }, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    try testing.expectEqual(@as(usize, 0), rec.gaps());

    // A metadata block written in place with bytes no commit holds is a gap.
    var forged = disk[image.root_block * block_size ..][0..block_size].*;
    forged[100] ^= 1;
    obs.written(image.root_block, &forged);
    try testing.expectEqual(@as(usize, 1), rec.gaps());

    // A rename in the next transaction.
    rec.events.clearRetainingCapacity();
    image.removeEntry(logical, image.root_block, "notes.txt");
    try image.addEntry(logical, image.root_block, 11, "plan.txt", 1);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.root_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    const r = rec.find(.rename).?;
    try testing.expectEqualStrings("plan.txt", r.entry.?.name.slice());
    try testing.expectEqualStrings("notes.txt", r.old.?.name.slice());

    // A journal block of the transaction already applied, written again: a gap.
    rec.events.clearRetainingCapacity();
    const pos = touched.items[touched.items.len - 1];
    land(&obs, seen, disk, pos);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
}

test "a torn transaction is a gap, and the log is followed again" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const seen = try gpa.dupe(u8, disk);
    defer gpa.free(seen);
    var mr: MemReader = .{ .img = seen };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.setBlockUsed(logical, 40, true);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    // The data block is torn.
    disk[(image.journal_block + 2) * block_size + 9] ^= 0xFF;
    for (touched.items) |b| land(&obs, seen, disk, b);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
    image.setBlockUsed(logical, 41, true);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    // The log on the disk ends at the torn one: what the kernel commits after it is a gap, until its
    // superblock says that the log goes on elsewhere.
    try testing.expect(rec.gaps() > 1);
    try testing.expect(rec.find(.unowned) == null);
    touched.clearRetainingCapacity();
    try j.checkpoint(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    const gaps = rec.gaps();
    image.setBlockUsed(logical, 42, true);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    try testing.expectEqual(gaps, rec.gaps());
    try testing.expect(rec.find(.unowned) != null);
}

/// A formatted disk the observer follows live, the guest's view of it, and what was written.
const Rig = struct {
    /// The disk as the guest writes it, and as it is once each write landed: what the observer
    /// reads.
    disk: []u8,
    seen: []u8,
    logical: []u8,
    mr: MemReader,
    rec: Recorder,
    touched: std.ArrayList(u64) = .empty,
    /// The path of each name removed, taken as its fact is said.
    unlinked: std.ArrayList([]u8) = .empty,
    obs: ?*Observer = null,
    /// The computer's folder, for a start that is one of several (`next`).
    folder: io.SimStorageIo,
    keeper: journal_place.Keeper = undefined,
    /// The computer's newest checkpoint.
    newest: u64 = 0,

    fn emit(ctx: *anyopaque, e: Event) void {
        const r: *Rig = @ptrCast(@alignCast(ctx));
        r.rec.events.append(r.rec.gpa, e) catch return;
        const obs = r.obs orelse return;
        switch (e) {
            .fact => |f| switch (f.fact.op) {
                .unlink => {
                    var buf: [path_max]u8 = undefined;
                    const entry = f.fact.entry orelse return;
                    const dir = obs.path(@intCast(entry.parent), &buf);
                    const sep = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
                    const p = std.fmt.allocPrint(r.rec.gpa, "{s}{s}{s}", .{ dir, sep, entry.name.slice() }) catch return;
                    r.unlinked.append(r.rec.gpa, p) catch r.rec.gpa.free(p);
                },
                .create, .write, .change, .unowned, .link, .rename => {},
            },
            .gap, .commit => {},
        }
    }

    fn init(blocks: usize, csum: bool) !*Rig {
        const gpa = testing.allocator;
        const r = try gpa.create(Rig);
        r.* = .{ .disk = try gpa.alloc(u8, blocks * block_size), .seen = undefined, .logical = undefined, .mr = undefined, .rec = .{ .gpa = gpa }, .folder = .init(gpa, 1) };
        try image.format(r.disk, csum);
        r.logical = try gpa.dupe(u8, r.disk);
        r.seen = try gpa.dupe(u8, r.disk);
        r.mr = .{ .img = r.seen };
        return r;
    }

    /// The guest's view starts again from the disk, after the test changed the disk itself.
    fn sync(r: *Rig) void {
        @memcpy(r.logical, r.disk);
    }

    fn deinit(r: *Rig) void {
        const gpa = testing.allocator;
        gpa.free(r.disk);
        gpa.free(r.seen);
        gpa.free(r.logical);
        r.rec.events.deinit(gpa);
        r.touched.deinit(gpa);
        for (r.unlinked.items) |p| gpa.free(p);
        r.unlinked.deinit(gpa);
        r.folder.deinit();
        gpa.destroy(r);
    }

    fn observer(r: *Rig, limits: Limits) !Observer {
        @memcpy(r.seen, r.disk);
        return Observer.init(testing.allocator, r.mr.reader(), .{ .ctx = r, .emit = emit }, 7, limits);
    }

    /// The computer starts, once more or for the first time, and only what is said from then on counts.
    fn next(r: *Rig) !Observer {
        r.rec.events.clearRetainingCapacity();
        r.keeper = .{ .s = r.folder.storage(), .newest = &r.newest, .ctx = r, .failed = journal_place.quiet };
        return r.observer(.{ .place = &r.keeper });
    }

    /// Block `b` lands on the disk as the guest wrote it, and the observer is told.
    fn land(r: *Rig, obs: *Observer, b: u64) void {
        const at: usize = @intCast(b * block_size);
        @memcpy(r.seen[at..][0..block_size], r.disk[at..][0..block_size]);
        obs.written(b, r.seen[at..][0..block_size]);
    }

    /// The guest writes `data` in place at block `b`.
    fn write(r: *Rig, obs: *Observer, b: u64, data: *const Block) void {
        @memcpy(r.disk[@intCast(b * block_size)..][0..block_size], data);
        r.land(obs, b);
    }

    /// Feeds every block touched since the last feed, but those in `skip`.
    fn feed(r: *Rig, obs: *Observer, skip: []const u64) void {
        for (r.touched.items) |b| {
            if (std.mem.indexOfScalar(u64, skip, b) != null) continue;
            r.land(obs, b);
        }
        r.touched.clearRetainingCapacity();
    }

    /// Reads the names of the disk, with nothing written meanwhile.
    fn readNames(r: *Rig, obs: *Observer) !void {
        r.obs = obs;
        var reader = try NameReader.init(testing.allocator, obs, .alone);
        defer reader.deinit();
        while (reader.step()) {}
    }

    /// The guest makes file `ino` named `name` in the root with its data at `data`.
    fn makeFile(r: *Rig, ino: u32, name: []const u8, data: u64) !void {
        image.writeInode(r.logical, ino, 0x81A4, 10, 1, data, 1, ino);
        image.setInodeUsed(r.logical, ino, true);
        image.setBlockUsed(r.logical, data, true);
        try image.addEntry(r.logical, image.root_block, ino, name, 1);
    }

    fn facts(r: *const Rig, op: types.FileOp) usize {
        var n: usize = 0;
        for (r.rec.events.items) |e| switch (e) {
            .fact => |f| {
                const have: usize = @backingInt(f.fact.op);
                const want: usize = @backingInt(op);
                if (have == want) n += 1;
            },
            .gap => {},
            .commit => {},
        };
        return n;
    }

    fn gapsOf(r: *const Rig, reason: GapReason) usize {
        var n: usize = 0;
        for (r.rec.events.items) |e| switch (e) {
            .gap => |g| {
                const have: usize = @backingInt(g.reason);
                const want: usize = @backingInt(reason);
                if (have == want) n += 1;
            },
            .fact, .commit => {},
        };
        return n;
    }
};

test "a journal shorter than its inode is followed within its length" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // Root in the guest says the journal is 8 blocks of the inode's 16.
    std.mem.writeInt(u32, r.disk[image.journal_block * block_size + 0x10 ..][0..4], 8, .big);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    // A block of the inode past the journal's length is a block like any other.
    var junk: Block = @splat(0x5A);
    r.write(&obs, image.journal_block + 10, &junk);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try r.makeFile(11, "a", 30);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
}

test "a clean mount's first transaction, one past the superblock's sequence, is followed" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.makeFile(11, "a", 30);
    // Linux starts a clean journal at s_sequence + 1, and says so before its first transaction.
    var j: image.Journal = .{ .seq = 2 };
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a clean unmount is no gap, and what the next mount commits is told" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    try r.makeFile(11, "a", 30);
    var j: image.Journal = .{};
    const some = [_]u64{ image.inodeBlock(11), image.root_block };
    try j.commit(r.logical, r.disk, &some, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The kernel writes all in place, empties the log, and numbers one past the transaction that
    // would come next.
    j.seq += 1;
    try j.checkpoint(r.logical, r.disk, &some, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a", obs.path(11, &buf));
    // The next mount starts one further again.
    j.seq += 1;
    try r.makeFile(12, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    // The same superblock while a block of the log is not in its place is one.
    j.seq += 1;
    try j.checkpoint(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a rewritten journal superblock says where the log goes on" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.makeFile(11, "a", 30);
    // After a recovery the log goes on at the superblock's start and sequence.
    var j: image.Journal = .{ .seq = 40, .head = 5 };
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    // The superblock moved the sequence from the one read at the start: said, and followed.
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
    try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // Transactions the observer never saw: the superblock says the log went on at 100.
    j.seq = 100;
    try r.makeFile(12, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    try testing.expectEqual(@as(usize, 2), r.gapsOf(.resync));
}

/// A disk whose journal is `len` blocks at block 64, and data blocks after it.
fn bigJournal(r: *Rig, len: u16) !image.Journal {
    try image.placeJournal(r.disk, true, 64, len, len);
    r.sync();
    return .{ .base = 64 };
}

fn largeThenSmall(limits: Limits) !void {
    const r = try Rig.init(64 + 2400 + 1200, true);
    defer r.deinit();
    var jl = try bigJournal(r, 2400);
    var obs = try r.observer(limits);
    defer obs.deinit();
    var blocks: [1100]u64 = undefined;
    for (&blocks, 0..) |*b, i| {
        b.* = 64 + 2400 + i;
        image.setBlockUsed(r.logical, b.*, true);
        @memset(r.logical[@intCast(b.* * block_size)..][0..16], @truncate(i));
    }
    try jl.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The next transactions are followed.
    for (0..3) |k| {
        const ino: u32 = @intCast(11 + k);
        try r.makeFile(ino, &.{@as(u8, 'a') + @as(u8, @intCast(k))}, 30 + k);
        try jl.commit(r.logical, r.disk, &.{ image.inodeBlock(ino), image.root_block, image.bbitmap_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expectEqual(@as(usize, 3), r.facts(.create));
    // No journal block is kept once its transaction is read or given up.
    try testing.expectEqual(@as(usize, limits.journal_blocks), obs.jfree.items.len);
}

test "a transaction of more than a thousand blocks is read whole when the cache holds it" {
    try largeThenSmall(.{ .journal_blocks = 2048, .shadows = 2048 });
}

test "a transaction larger than the cache is a gap, and the next ones are followed" {
    try largeThenSmall(.{});
}

test "a transaction of a third of the log, missed for its size, is looked up with what stands before it" {
    const r = try Rig.init(64 + 1200 + 900, true);
    defer r.deinit();
    var j = try bigJournal(r, 1200);
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    var obs = try r.observer(.{ .journal_blocks = 300, .shadows = 4 });
    defer obs.deinit();
    try r.readNames(&obs);
    var blocks: [900]u64 = undefined;
    for (&blocks, 0..) |*b, i| b.* = 64 + 1200 + i;
    // The log holds four hundred blocks already when the kernel makes its largest transaction, of
    // more than is kept.
    for ([_][]const u64{ blocks[0..200], blocks[200..400] }) |some| {
        try j.commit(r.logical, r.disk, some, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try j.commit(r.logical, r.disk, blocks[400..800], &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.table_full));
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
    try testing.expect(obs.following == .whole);
    try r.readNames(&obs);
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a", obs.path(11, &buf));
    // The kernel's next is told.
    r.rec.events.clearRetainingCapacity();
    try r.makeFile(12, "b", 41);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
}

test "what a write to the journal has read is no more than what landed for the transaction in flight" {
    // Revoke blocks of the next transaction, one after another: written while the superblock says that
    // the log is empty, so that they are of none, or once it names their transaction.
    for ([_]bool{ true, false }) |before| {
        const r = try Rig.init(64 + 1200, true);
        defer r.deinit();
        const j = try bigJournal(r, 1200);
        r.sync();
        var obs = try r.observer(.{ .journal_blocks = 300 });
        defer obs.deinit();
        try r.readNames(&obs);
        const sup = j.super(r.disk).?;
        var js = r.disk[@intCast(j.base * block_size)..][0..block_size].*;
        std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
        image.sealJournal(&js);
        if (!before) r.write(&obs, j.base, &js);
        var link: Block = @splat(0);
        std.mem.writeInt(u32, link[0..4], jbd2.magic, .big);
        std.mem.writeInt(u32, link[4..8], jbd2.block_revoke, .big);
        std.mem.writeInt(u32, link[8..12], sup.sequence, .big);
        std.mem.writeInt(u32, link[12..16], 16, .big);
        sup.seal(jbd2.block_revoke, &link);
        const count = 1000;
        for (1..count + 1) |pos| {
            const reads = r.mr.reads;
            r.write(&obs, j.base + pos, &link);
            try testing.expect(r.mr.reads - reads <= 4);
        }
        if (before) r.write(&obs, j.base, &js) else try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        // Those that were there before are more than may be read: what the log gives is in doubt.
        try testing.expectEqual(before, r.gapsOf(.replayed_transaction) > count);
        try testing.expectEqual(!before, obs.known());
        // One of them again, as it is.
        for (0..3) |_| {
            r.rec.events.clearRetainingCapacity();
            const reads = r.mr.reads;
            r.write(&obs, j.base + count, &link);
            try testing.expect(r.mr.reads - reads <= 4);
            try testing.expect(r.rec.gaps() > 0);
            try r.readNames(&obs);
        }
        // Its commit block. The transaction is more than is kept: one seen whole is read again from the
        // disk, a block for each that landed.
        r.rec.events.clearRetainingCapacity();
        var commit: Block = @splat(0);
        std.mem.writeInt(u32, commit[0..4], jbd2.magic, .big);
        std.mem.writeInt(u32, commit[4..8], jbd2.block_commit, .big);
        std.mem.writeInt(u32, commit[8..12], sup.sequence, .big);
        sup.seal(jbd2.block_commit, &commit);
        const reads = r.mr.reads;
        r.write(&obs, j.base + count + 1, &commit);
        try testing.expect(r.mr.reads - reads <= @as(usize, if (before) 4 else 2 * (count + 4)));
        try testing.expect(r.rec.gaps() > 0);
        // The log is looked up beside the writes, and what the kernel commits next is told.
        try r.readNames(&obs);
        try testing.expect(obs.known());
        r.rec.events.clearRetainingCapacity();
        var next: image.Journal = .{ .base = j.base, .seq = sup.sequence + 1, .head = count + 2, .start = 1 };
        try r.makeFile(12, "b", 41);
        try next.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        try testing.expectEqual(@as(usize, 1), r.facts(.create));
    }
}

test "a transaction seen whole, or missed for its size, has each of its blocks read twice at most" {
    for ([_]u32{ 1000, 300 }) |room| {
        const r = try Rig.init(64 + 1200 + 900, true);
        defer r.deinit();
        var j = try bigJournal(r, 1200);
        r.sync();
        var obs = try r.observer(.{ .journal_blocks = room });
        defer obs.deinit();
        try r.readNames(&obs);
        var blocks: [900]u64 = undefined;
        for (&blocks, 0..) |*b, i| b.* = 64 + 1200 + i;
        try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
        const landed = r.touched.items.len;
        const reads = r.mr.reads;
        r.feed(&obs, &.{});
        try testing.expect(r.mr.reads - reads <= 2 * landed);
        try testing.expectEqual(@as(usize, if (room < landed) 1 else 0), r.gapsOf(.table_full));
        try testing.expect(obs.following == .whole);
    }
}

test "the blocks known by the log have room for all that a log of the journal's length gives" {
    const r = try Rig.init(64 + 1200, true);
    defer r.deinit();
    _ = try bigJournal(r, 1200);
    var obs = try r.observer(.{});
    defer obs.deinit();
    try testing.expectEqual(@as(u32, 1800), obs.logged.cap);
}

test "what a transaction missed for its size gave is what the next one is compared with" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    try image.makeFile(r.disk, 12, 41, image.root_block, "b", "two");
    r.sync();
    var obs = try r.observer(.{ .journal_blocks = 6 });
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    // chmod of /a, in a transaction of more blocks than are kept.
    r.logical[image.inodeBlock(11) * block_size + 10 * image.inode_size] ^= 1;
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), 45, 46, 47, 48, 49 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.table_full));
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
    r.rec.events.clearRetainingCapacity();
    // chmod of /b: its inode is in the same block, and /a does not change again.
    r.logical[image.inodeBlock(12) * block_size + 11 * image.inode_size] ^= 1;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(12)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.change));
    try testing.expectEqual(@as(u64, 12), r.rec.find(.change).?.file.?.ino);
    // The kernel writes what the first gave in place at once: the log accounts for each block.
    try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), 45, 46, 47, 48, 49 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a transaction that revokes more blocks than the cache holds is followed" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    const limits: Limits = .{ .journal_blocks = 16 };
    var obs = try r.observer(limits);
    defer obs.deinit();
    var jl: image.Journal = .{};
    // Two blocks the observer keeps a committed copy of, and one it keeps through the removal.
    const kept = 47;
    try jl.commit(r.logical, r.disk, &.{ 45, 46, kept }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    for ([_]u64{ 45, 46, kept }) |b| try testing.expect(obs.shadow_at.get(b) != null);
    // A large tree removed: each block of names and extents it had is revoked. The two copied are
    // named by the first revoke block and by the last.
    var freed: [3000]u32 = undefined;
    for (&freed, 0..) |*b, i| b.* = @intCast(1000 + i);
    freed[0] = 45;
    freed[freed.len - 1] = 46;
    try jl.revoke(r.disk, &freed, &r.touched, testing.allocator);
    try r.makeFile(11, "a", 30);
    try jl.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block, image.bbitmap_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expectEqual(@as(usize, limits.journal_blocks), obs.jfree.items.len);
    // The blocks freed hold a file's data next: written in place, that is no metadata astray, as
    // it is for the block not revoked.
    var data: Block = @splat(0x61);
    r.write(&obs, 45, &data);
    r.write(&obs, 46, &data);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    r.write(&obs, kept, &data);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
}

test "an extent tree is read from the transaction that writes it, and every extent is said" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    const runs = [_]image.Run{ .{ .start = 50, .len = 1 }, .{ .start = 52, .len = 1 }, .{ .start = 54, .len = 2 }, .{ .start = 57, .len = 1 }, .{ .start = 59, .len = 1 }, .{ .start = 61, .len = 1 } };
    image.writeInodeTree(r.logical, 11, 0x81A4, 7 * block_size, 1, 40, &runs, 3);
    image.setInodeUsed(r.logical, 11, true);
    try image.addEntry(r.logical, image.root_block, 11, "big", 1);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), 40, image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    var said: usize = 0;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| if (f.fact.what.blocks) {
            for (f.fact.blocks()) |b| {
                said += 1;
                try testing.expect(b.start >= 50 and b.start <= 61);
            }
        },
        .gap => {},
        .commit => {},
    };
    try testing.expectEqual(runs.len, said);
    // A data block of the sixth extent is the file's.
    var d: Block = @splat(1);
    r.write(&obs, 61, &d);
    const w = r.rec.find(.write).?;
    try testing.expectEqual(@as(u64, 11), w.file.?.ino);
}

test "a file in more pieces than the observer keeps is unknown by itself, and the rest of its transaction told" {
    const r = try Rig.init(2048, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var pieces: [ext4.extents_max + 1]image.Run = undefined;
    for (&pieces, 0..) |*p, i| p.* = .{ .start = 100 + 2 * i, .len = 1 };
    image.writeInodeTree(r.logical, 11, 0x81A4, pieces.len * block_size, 1, 40, &pieces, 3);
    image.setInodeUsed(r.logical, 11, true);
    try image.addEntry(r.logical, image.root_block, 11, "pieces", 1);
    try r.makeFile(12, "whole", 30);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), 40, 41, image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    for (r.rec.events.items) |e| switch (e) {
        .gap => |g| {
            try testing.expectEqual(GapReason.table_full, g.reason);
            try testing.expectEqual(@as(u32, 11), g.ino);
        },
        .fact, .commit => {},
    };
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    var d: Block = @splat(1);
    r.write(&obs, 30, &d);
    try testing.expectEqual(@as(u64, 12), r.rec.find(.write).?.file.?.ino);
}

test "a journaled block outside the tables, checkpointed, is not data" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    // Block 45 holds an extended attribute block: journaled, owned by no table.
    @memset(r.logical[45 * block_size ..][0..64], 0xEA);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{45}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();
    try j.checkpoint(r.logical, r.disk, &.{45}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.events.items.len);
}

test "a checkpoint lets go of the committed copy" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .shadows = 1 });
    defer obs.deinit();
    var j: image.Journal = .{};
    for ([_]u64{ 45, 46, 47 }) |b| {
        @memset(r.logical[@intCast(b * block_size)..][0..64], 0xEA);
        try j.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a file forgotten for room is a gap, and the newest file's writes are its own" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .owners = 2 });
    defer obs.deinit();
    var j: image.Journal = .{};
    for (0..3) |k| {
        const ino: u32 = @intCast(11 + k);
        try r.makeFile(ino, &.{@as(u8, 'a') + @as(u8, @intCast(k))}, 30 + k);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(ino), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(ino), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expect(r.rec.gaps() >= 1);
    r.rec.events.clearRetainingCapacity();
    var d: Block = @splat(1);
    r.write(&obs, 32, &d);
    try testing.expectEqual(@as(u64, 13), r.rec.find(.write).?.file.?.ino);
}

test "a write of part of a block is a gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var d: [block_size + 1]u8 = @splat(1);
    obs.written(30, &d);
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a path is built from the names the observer knows, within 4096 bytes" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // /d/f: a directory 11 with its block at 40, and file 12 in it.
    image.writeInode(r.logical, 11, 0x41ED, block_size, 2, 40, 1, 1);
    image.setInodeUsed(r.logical, 11, true);
    try image.addEntry(r.logical, image.root_block, 11, "d", 2);
    const db = r.logical[40 * block_size ..][0..block_size];
    @memset(db, 0);
    std.mem.writeInt(u32, db[0..4], 11, .little);
    std.mem.writeInt(u16, db[4..6], block_size, .little);
    db[6] = 1;
    db[7] = 2;
    db[8] = '.';
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block, 40 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    image.writeInode(r.logical, 12, 0x81A4, 0, 1, 0, 0, 1);
    image.setInodeUsed(r.logical, 12, true);
    try image.addEntry(r.logical, 40, 12, "f", 1);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), 40 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/d/f", obs.path(12, &buf));
    try testing.expectEqualStrings("/d", obs.path(11, &buf));
    try testing.expectEqualStrings("/", obs.path(image.root_ino, &buf));
    try testing.expectEqualStrings("<orphan 13>", obs.path(13, &buf));
}

test "a file that came with the disk keeps its path when it changes" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // /home/ravine/f1 and /etc, made before the computer ever started.
    try image.makeDir(r.disk, 12, 40, image.root_ino, image.root_block, "home");
    try image.makeDir(r.disk, 13, 41, 12, 40, "ravine");
    try image.makeFile(r.disk, 14, 42, 41, "f1", "one");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // The guest rewrites f1 and makes f2 beside it.
    image.writeInode(r.logical, 14, 0x8180, 4, 1, 42, 1, 1);
    r.logical[(image.inodeBlock(14)) * block_size + 13 * image.inode_size + 16] ^= 1;
    try image.makeFile(r.logical, 15, 43, 41, "f2", "new");
    image.writeInode(r.logical, 13, 0x41ED, block_size, 2, 41, 1, 9);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(14), 41 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/home/ravine/f1", obs.path(14, &buf));
    try testing.expectEqualStrings("/home/ravine/f2", obs.path(15, &buf));
    try testing.expectEqualStrings("/home/ravine", obs.path(13, &buf));
}

test "a path past 4096 bytes starts again at the inode it cannot name, and a loop is deep" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .names = .{ .names = 256, .bytes = 1 << 16, .dirs = 128, .blocks = 128 } });
    defer obs.deinit();
    obs.names.inodes = 400;
    const Entry = names_test.Entry;
    var buf: [path_max]u8 = undefined;
    // 50 directories of 100-byte names, each in the one before: 5050 bytes from the root.
    const long: [100]u8 = @splat('n');
    names_test.dir(&obs.names, root_ino, 1000, &.{.{ .ino = 100, .name = &long }});
    for (101..150) |ino| names_test.dir(&obs.names, @intCast(ino - 1), 1000 + ino, &.{.{ .ino = @intCast(ino), .name = &long }});
    const p = obs.path(149, &buf);
    try testing.expect(p.len <= path_max);
    try testing.expect(std.mem.startsWith(u8, p, "<deep "));
    try testing.expect(std.mem.endsWith(u8, p, "/" ++ long));
    // The mark names the inode whose name did not fit, and the rest is the path below it.
    const close = std.mem.indexOfScalar(u8, p, '>').?;
    const ino = try std.fmt.parseInt(u32, p["<deep ".len..close], 10);
    try testing.expectEqual((149 - ino) * 101, p.len - close - 1);
    // Two directories each in the other.
    names_test.dir(&obs.names, 201, 2001, &.{.{ .ino = 200, .name = "a" }});
    names_test.dir(&obs.names, 200, 2000, &.{.{ .ino = 201, .name = "b" }});
    try testing.expect(std.mem.startsWith(u8, obs.path(200, &buf), "<deep "));
    // A name removed is no longer on the way.
    const top = [_]Entry{ .{ .ino = 100, .name = &long }, .{ .ino = 300, .name = "x" } };
    names_test.dir(&obs.names, root_ino, 1000, &top);
    names_test.dir(&obs.names, 300, 3000, &.{.{ .ino = 301, .name = "y" }});
    try testing.expectEqualStrings("/x/y", obs.path(301, &buf));
    names_test.dir(&obs.names, root_ino, 1000, top[0..1]);
    try testing.expectEqualStrings("<orphan 300>/y", obs.path(301, &buf));
}

/// What the facts say happened to names, in order: `op path` a line, and `old > new` of a rename.
fn told(r: *const Rig, obs: *Observer, out: *std.ArrayList(u8)) ![]const u8 {
    const gpa = testing.allocator;
    out.clearRetainingCapacity();
    var buf: [path_max]u8 = undefined;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| {
            const entry = f.fact.entry orelse continue;
            try out.print(gpa, "{t} ", .{f.fact.op});
            if (f.fact.old) |o| try out.print(gpa, "{s} > ", .{o.name.slice()});
            const dir = obs.path(@intCast(entry.parent), &buf);
            try out.print(gpa, "{s}{s}{s} gen {d}\n", .{ dir, if (std.mem.endsWith(u8, dir, "/")) "" else "/", entry.name.slice(), if (f.fact.file) |k| k.gen else 0 });
        },
        .gap, .commit => {},
    };
    return out.items;
}

/// The guest removes file `ino` named `name` from directory block `dir`, and its inode is freed.
fn removeFile(r: *Rig, ino: u32, dir: u64, name: []const u8) void {
    image.removeEntry(r.logical, dir, name);
    const at = r.logical[image.inodeBlock(ino) * block_size + (ino - 1) % 16 * image.inode_size ..][0..image.inode_size];
    std.mem.writeInt(u16, at[26..28], 0, .little);
    std.mem.writeInt(u32, at[20..24], 77, .little);
}

test "a file removed and another made in one commit with its inode are told as two files" {
    for ([_][]const u8{ "b", "a" }) |name| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        image.removeEntry(r.logical, image.root_block, "a");
        image.writeInode(r.logical, 11, 0x8180, 3, 1, 41, 1, 2);
        try image.addEntry(r.logical, image.root_block, 11, name, 1);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        const want = if (name[0] == 'b') "unlink /a gen 1\ncreate /b gen 2\n" else "unlink /a gen 1\ncreate /a gen 2\n";
        try testing.expectEqualStrings(want, try told(r, &obs, &out));
        // Of a file just made, its blocks are said and no change.
        for (r.rec.events.items) |e| switch (e) {
            .fact => |f| if (f.fact.metadata) try testing.expect(f.fact.entry != null),
            .gap, .commit => {},
        };
    }
}

test "each of two files of one inode, one removed and one made in one commit, is held against its own reports" {
    // `rm a; touch b` and an editor's save over `a`; then the same with the making hidden.
    for ([_][]const u8{ "b", "a" }) |name| for ([_]bool{ false, true }) |hidden| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        image.removeEntry(r.logical, image.root_block, "a");
        image.writeInode(r.logical, 11, 0x8180, 3, 1, 41, 1, 2);
        try image.addEntry(r.logical, image.root_block, 11, name, 1);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});

        const m = try testing.allocator.create(matcher.Matcher);
        defer testing.allocator.destroy(m);
        try m.init(obs.dev, 0, 7);
        try m.procs.launch(1, "A", "value");
        const old: types.FileKey = .{ .dev = obs.dev, .ino = 11, .gen = 1 };
        const new: types.FileKey = .{ .dev = obs.dev, .ino = 11, .gen = 2 };
        const tid = for (r.rec.events.items) |e| switch (e) {
            .commit => |t| break t,
            .fact, .gap => {},
        } else return error.NoCommit;
        const said = [_]types.Body{
            .{ .fork = .{ .child = 100 } },
            .{ .exec = .{ .argv = try .of("/x/ravine-run\x00--token\x00value\x00A\x00") } },
            .{ .name = .{ .op = .unlink, .file = old, .tid = tid, .entry = .{ .parent = 2, .name = try .of("a") } } },
            .{ .name = .{ .op = .create, .file = new, .tid = tid, .entry = .{ .parent = 2, .name = try .of(name) } } },
            .{ .write = .{ .file = new, .tid = tid } },
        };
        const reports: []const types.Body = if (hidden) said[0..3] else &said;
        for (reports, 0..) |body, n| try m.report(.{ .count = 0, .n = n, .pser = if (n == 0) 1 else 100, .body = body });
        try m.drained(0, reports.len);
        var facts: std.ArrayList(types.FileFact) = .empty;
        defer facts.deinit(testing.allocator);
        for (r.rec.events.items) |e| switch (e) {
            .fact => |f| {
                try facts.append(testing.allocator, f.fact);
                try m.fact(0, f.commit, facts.items.len, &f.fact);
            },
            .commit => |t| try m.applied(0, t),
            .gap => return error.Gap,
        };
        try m.flush(0, reports.len, null, tid);
        try m.delivered(0, tid);
        _ = try m.decide();
        var makings: u32 = 0;
        for (facts.items, 0..) |*f, i| {
            const file = f.file orelse continue;
            if (file.ino != 11) continue;
            const of_new = file.gen == 2;
            if (of_new) makings += 1;
            const want: types.FactOpinion = if (of_new and hidden) .{ .unattributed = .no_report } else .{ .matched = 1 };
            try testing.expectEqual(want, m.ofFact(i).?);
        }
        try testing.expect(makings >= 2);
        for (2..reports.len) |k| try testing.expectEqual(types.ReportOpinion.matched, m.ofReport(k).?);
    };
}

test "a file that is made is told as made before what it holds" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    try r.makeFile(11, "a", 30);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var made = false;
    var held: usize = 0;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| {
            if (f.fact.entry != null) made = true;
            if (!f.fact.what.blocks) continue;
            // Each fact of what it holds comes after its making.
            try testing.expect(made);
            held += 1;
        },
        .gap, .commit => {},
    };
    try testing.expectEqual(@as(usize, 1), held);
}

test "a file only read is told as a block of the filesystem, and as no change" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    try image.makeFile(r.disk, 12, 41, image.root_block, "b", "two");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    const at = image.inodeBlock(11) * block_size + 10 * image.inode_size;
    // The time it was read, in seconds and in the part below, and the checksums over it.
    for ([_]usize{ 8, 0x8C, 0x7C, 0x82 }) |field| r.logical[at + field] ^= 1;
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.facts(.change));
    try testing.expectEqual(@as(usize, 1), r.facts(.unowned));
    // Read again and given to another owner: that is a change.
    for ([_]usize{ 8, 2 }) |field| r.logical[at + field] ^= 1;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.change));
    try testing.expectEqual(@as(usize, 1), r.facts(.unowned));
}

test "a file made and removed in one commit is told as an inode that was free before it and after" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    image.writeInode(r.logical, 11, 0x8180, 0, 0, 0, 0, 5);
    std.mem.writeInt(u32, r.logical[image.inodeBlock(11) * block_size + 10 * image.inode_size + 20 ..][0..4], 77, .little);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.facts(.create) + r.facts(.unowned));
    const f = r.rec.find(.change) orelse return error.NoFact;
    try testing.expect(f.beside.freed and f.beside.unused);
}

test "after a transaction missed, no block is told as a file's until its inode is seen again" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.makeFile(11, "a", 30);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The file is removed in a transaction that is torn, and its block is another file's next,
    // whose bytes are written before the transaction that says so.
    removeFile(r, 11, image.root_block, "a");
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.disk[(image.journal_block + j.head - 2) * block_size + 9] ^= 0xFF;
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.transaction));
    var data: Block = @splat(1);
    r.write(&obs, 30, &data);
    try testing.expectEqual(@as(usize, 0), r.facts(.write));
    try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // Seen again, a file's writes are its own.
    try r.makeFile(12, "b", 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.write(&obs, 30, &data);
    try testing.expectEqual(@as(u64, 12), r.rec.find(.write).?.file.?.ino);
}

test "a block of a directory the disk came with, written outside the journal, is a gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 12, 40, image.root_ino, image.root_block, "d");
    try image.makeFile(r.disk, 11, 41, 40, "a", "one");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // /d/a is renamed on the disk by who writes it past the journal.
    const at = std.mem.indexOfScalar(u8, r.disk[40 * block_size ..][0..block_size], 'a').?;
    r.disk[40 * block_size + at] = 'z';
    r.land(&obs, 40);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    try testing.expectEqual(@as(usize, 0), r.facts(.unowned));
}

test "the log is followed again from the revokes a transaction starts with" {
    for ([_]bool{ true, false }) |torn| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{ .journal_blocks = 6 });
        defer obs.deinit();
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{45}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // A transaction is missed: torn, or of more blocks than are kept.
        const many = [_]u64{ 50, 51, 52, 53, 54 };
        try j.commit(r.logical, r.disk, many[0..if (torn) 1 else many.len], &r.touched, testing.allocator);
        if (torn) r.disk[(image.journal_block + j.head - 2) * block_size + 9] ^= 0xFF;
        r.feed(&obs, &.{});
        // The next one frees block 45, which holds a file's data after.
        try j.revoke(r.disk, &.{45}, &r.touched, testing.allocator);
        try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
        const data: Block = @splat(1);
        r.write(&obs, 45, &data);
        try testing.expectEqual(@as(usize, 0), r.gapsOf(.metadata_outside_journal));
        try testing.expectEqual(@as(usize, 6), obs.jfree.items.len);
    }
}

test "a write in place says the size and the mode of the file it is of" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.makeFile(11, "a", 30);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var data: Block = @splat(1);
    r.write(&obs, 30, &data);
    const w = r.rec.find(.write).?;
    try testing.expectEqual(@as(u64, 10), w.size);
    try testing.expectEqual(@as(u32, 0x81A4), w.mode);
}

test "a large commit whose copies have no room is told whole, with no gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .shadows = 1 });
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    for ([_]u32{ 11, 27 }, 30..) |ino, at| {
        var name: [4]u8 = undefined;
        try r.makeFile(ino, try std.fmt.bufPrint(&name, "f{d}", .{ino}), at);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(ino), image.root_block, image.bbitmap_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.facts(.link) + r.facts(.unlink));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a file saved over another is told after the one it replaced is gone" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "notes", "one");
    try image.makeFile(r.disk, 12, 41, image.root_block, "notes.tmp", "two");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // rename(2) gives the entry of the file replaced to the other's inode.
    const root = r.logical[image.root_block * block_size ..][0..block_size];
    std.mem.writeInt(u32, root[24..28], 12, .little);
    image.removeEntry(r.logical, image.root_block, "notes.tmp");
    const at = r.logical[image.inodeBlock(11) * block_size + 10 * image.inode_size ..][0..image.inode_size];
    std.mem.writeInt(u16, at[26..28], 0, .little);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("unlink /notes gen 1\nrename notes.tmp > /notes gen 1\n", try told(r, &obs, &out));
}

/// Adds an entry to directory block `dir` where ext4 does (`ext4_find_dest_de`): after the first one that
/// has the room, as one whose neighbour went.
fn giveEntry(img: []u8, dir: u64, ino: u32, name: []const u8) !void {
    const b = img[@intCast(dir * block_size)..][0..block_size];
    const need = std.mem.alignForward(usize, 8 + name.len, 4);
    var at: usize = 0;
    while (at < block_size) {
        var rec: usize = ext4.le16(b, at + 4);
        const used = if (ext4.le32(b, at) == 0) 0 else std.mem.alignForward(usize, @as(usize, 8) + b[at + 6], 4);
        if (rec - used < need) {
            at += rec;
            continue;
        }
        if (used > 0) {
            std.mem.writeInt(u16, b[at + 4 ..][0..2], @intCast(used), .little);
            at += used;
            rec -= used;
        }
        std.mem.writeInt(u32, b[at..][0..4], ino, .little);
        std.mem.writeInt(u16, b[at + 4 ..][0..2], @intCast(rec), .little);
        b[at + 6] = @intCast(name.len);
        b[at + 7] = 1;
        @memcpy(b[at + 8 ..][0..name.len], name);
        return;
    }
    return error.DirectoryFull;
}

/// `rename(2)` in directory block `dir`, where nothing has the new name: ext4 adds that one, sets the time
/// of the file's change, then takes the old one.
fn moveEntry(r: *Rig, dir: u64, ino: u32, old: []const u8, new: []const u8) !void {
    try giveEntry(r.logical, dir, ino, new);
    image.inodeBytes(r.logical, ino)[12] ^= 1;
    image.removeEntry(r.logical, dir, old);
}

test "a name taken again in the commit it was left in is said gone before it is said taken" {
    const Did = union(enum) {
        mv: struct { u32, []const u8, []const u8 },
        new: struct { u32, []const u8 },
        /// The root takes block 45, and what is made next lies there.
        grow,
    };
    for ([_]struct { files: []const []const u8, did: []const Did, want: []const u8 }{
        .{ .files = &.{ "a", "b" }, .did = &.{.{ .mv = .{ 11, "a", "c" } }}, .want = "rename a > /c gen 1\n" },
        // `mv current old; mv next current`: the new `current` takes the room the old one left.
        .{
            .files = &.{ "a", "current", "next" },
            .did = &.{ .{ .mv = .{ 12, "current", "old" } }, .{ .mv = .{ 13, "next", "current" } } },
            .want = "unlink /current gen 1\nrename next > /current gen 1\nlink /old gen 1\n",
        },
        // `mv f f.bak`, then a new `f`.
        .{
            .files = &.{ "a", "f" },
            .did = &.{ .{ .mv = .{ 12, "f", "f.bak" } }, .{ .new = .{ 20, "f" } } },
            .want = "unlink /f gen 1\ncreate /f gen 20\nlink /f.bak gen 1\n",
        },
        // The same as the root grows: the new `f` lies in the block it takes.
        .{
            .files = &.{ "a", "f" },
            .did = &.{ .{ .mv = .{ 12, "f", "f.bak" } }, .grow, .{ .new = .{ 20, "f" } } },
            .want = "unlink /f gen 1\ncreate /f gen 20\nlink /f.bak gen 1\n",
        },
        // `sed -i.bak`: the new file is made under another name first.
        .{
            .files = &.{ "a", "f", "z" },
            .did = &.{ .{ .new = .{ 20, "sedAb12Cd" } }, .{ .mv = .{ 12, "f", "f.bak" } }, .{ .mv = .{ 20, "sedAb12Cd", "f" } } },
            .want = "unlink /f gen 1\ncreate /f gen 20\nlink /f.bak gen 1\n",
        },
        // A log rotated.
        .{
            .files = &.{ "log", "log.1" },
            .did = &.{ .{ .mv = .{ 12, "log.1", "log.2" } }, .{ .mv = .{ 11, "log", "log.1" } }, .{ .new = .{ 20, "log" } } },
            .want = "unlink /log gen 1\nunlink /log.1 gen 1\ncreate /log gen 20\nlink /log.1 gen 1\nlink /log.2 gen 1\n",
        },
        // Two files that trade their names.
        .{
            .files = &.{ "a", "b" },
            .did = &.{ .{ .mv = .{ 11, "a", "t" } }, .{ .mv = .{ 12, "b", "a" } }, .{ .mv = .{ 11, "t", "b" } } },
            .want = "unlink /a gen 1\nunlink /b gen 1\nlink /a gen 1\nlink /b gen 1\n",
        },
    }) |c| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        for (c.files, 11..) |name, ino| try image.makeFile(r.disk, @intCast(ino), 29 + ino, image.root_block, name, "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var at: u64 = image.root_block;
        for (c.did) |did| switch (did) {
            .mv => |m| try moveEntry(r, image.root_block, m[0], m[1], m[2]),
            .new => |n| {
                image.writeInode(r.logical, n[0], 0x81A4, 0, 1, 0, 0, n[0]);
                image.setInodeUsed(r.logical, n[0], true);
                try giveEntry(r.logical, at, n[0], n[1]);
            },
            .grow => {
                at = 45;
                r.logical[45 * block_size ..][0..block_size].* = names_test.block(&.{});
                image.writeInodeExtents(r.logical, image.root_ino, 0x41ED, 2 * block_size, 2, &.{ .{ image.root_block, 1 }, .{ 45, 1 } }, 1);
            },
        };
        var j: image.Journal = .{};
        const given = [_]u64{ 45, image.inodeBlock(2), image.inodeBlock(20), image.root_block };
        try j.commit(r.logical, r.disk, given[if (at == 45) 0 else 1..], &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try testing.expectEqualStrings(c.want, try told(r, &obs, &out));
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    }
}

test "a directory that outgrows its block tells only the file that was made" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    for ([_][]const u8{ "a", "b", "c", "d" }, 11..) |name, ino| try image.makeFile(r.disk, @intCast(ino), 40 + ino, image.root_block, name, "x");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // "e" is made: the root takes block 45, and "c" and "d" move there with it.
    for ([_][]const u8{ "c", "d" }) |name| image.removeEntry(r.logical, image.root_block, name);
    r.logical[45 * block_size ..][0..block_size].* = names_test.block(&.{ .{ .ino = 13, .name = "c", .file_type = 1 }, .{ .ino = 14, .name = "d", .file_type = 1 }, .{ .ino = 15, .name = "e", .file_type = 1 } });
    image.writeInode(r.logical, 15, 0x8180, 1, 1, 56, 1, 1);
    image.writeInodeExtents(r.logical, image.root_ino, 0x41ED, 2 * block_size, 2, &.{ .{ image.root_block, 1 }, .{ 45, 1 } }, 1);
    // One of those moved is written in the same commit.
    r.logical[image.inodeBlock(13) * block_size + 12 * image.inode_size + 16] ^= 0x40;
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ 45, image.root_block, image.inodeBlock(2), image.inodeBlock(13) }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("create /e gen 1\n", try told(r, &obs, &out));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a new directory's block tells none of the names a removed one left in it" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // Block 40 was a directory's: it holds the names of files that are long gone.
    r.disk[40 * block_size ..][0..block_size].* = names_test.block(&.{ .{ .ino = 21, .name = "old", .file_type = 1 }, .{ .ino = 11, .name = "f", .file_type = 1 } });
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    try image.makeDir(r.logical, 12, 40, image.root_ino, image.root_block, "new");
    try image.makeFile(r.logical, 11, 41, 40, "f", "x");
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ 40, image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("create /new/f gen 1\ncreate /new gen 1\n", try told(r, &obs, &out));
}

test "a directory removed with all it holds in one commit tells each name in it" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 12, 40, image.root_ino, image.root_block, "d");
    try image.makeDir(r.disk, 13, 41, 12, 40, "sub");
    try image.makeFile(r.disk, 14, 42, 41, "f", "x");
    try image.makeFile(r.disk, 15, 43, 40, "kept", "x");
    try image.addEntry(r.disk, image.root_block, 15, "too", 1);
    r.sync();
    std.mem.writeInt(u16, r.disk[image.inodeBlock(15) * block_size + 14 * image.inode_size + 26 ..][0..2], 2, .little);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // rm -rf /d: the kernel revokes its blocks, and logs nothing of what they held.
    for ([_]u32{ 13, 14 }) |ino| removeFile(r, ino, image.root_block, "-");
    removeFile(r, 12, image.root_block, "d");
    std.mem.writeInt(u16, r.logical[image.inodeBlock(15) * block_size + 14 * image.inode_size + 26 ..][0..2], 1, .little);
    var j: image.Journal = .{};
    try j.revoke(r.disk, &.{ 40, 41 }, &r.touched, testing.allocator);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);
    for (r.unlinked.items) |p| try paths.print(testing.allocator, "{s}\n", .{p});
    try testing.expectEqualStrings("/d/sub\n/d/kept\n/d/sub/f\n/d\n", paths.items);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a directory removed while a program is in it tells each name in it once" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 12, 40, image.root_ino, image.root_block, "w");
    try image.makeFile(r.disk, 14, 42, 40, "a", "x");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // rm -rf /w: the directory keeps its block, its size and no name, and is not freed yet.
    removeFile(r, 14, 40, "a");
    image.removeEntry(r.logical, image.root_block, "w");
    std.mem.writeInt(u16, image.inodeBytes(r.logical, 12)[26..28], 0, .little);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), 40, image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);
    for (r.unlinked.items) |p| try paths.print(testing.allocator, "{s}\n", .{p});
    try testing.expectEqualStrings("/w/a\n/w\n", paths.items);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "copies older than a transaction missed leave once their blocks are written in place" {
    const r = try Rig.init(64 + 400, true);
    defer r.deinit();
    try image.placeJournal(r.disk, true, 64, 200, 200);
    r.sync();
    var obs = try r.observer(.{ .journal_blocks = 40, .shadows = 8 });
    defer obs.deinit();
    var j: image.Journal = .{ .base = 64 };
    for (0..3) |round| {
        // Six blocks are committed, then again in a transaction larger than is kept.
        var blocks: [60]u64 = undefined;
        for (&blocks, 0..) |*b, i| {
            b.* = 270 + round * 60 + i;
            r.logical[@intCast(b.* * block_size)] = 1;
        }
        try j.commit(r.logical, r.disk, blocks[0..6], &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        for (blocks) |b| r.logical[@intCast(b * block_size)] = 2;
        try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
        try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &blocks ++ [_]u64{image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
    }
    try testing.expectEqual(@as(usize, 8), obs.shadow_free.items.len);
}

/// The kernel that starts writes `some` in place and empties the log it found.
fn writeBack(r: *Rig, obs: *Observer, j: *image.Journal, some: []const u64) !void {
    j.seq += 1;
    try j.checkpoint(r.logical, r.disk, some, &r.touched, testing.allocator);
    r.feed(obs, &.{});
}

test "a found log whose transaction takes a third of it is written back with one line" {
    const r = try Rig.init(64 + 1200 + 900, true);
    defer r.deinit();
    var j = try bigJournal(r, 1200);
    var blocks: [400]u64 = undefined;
    for (&blocks, 0..) |*b, i| b.* = 64 + 1200 + i;
    try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    try writeBack(r, &obs, &j, &blocks);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.written_back));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a block the found log frees again is not waited for, and one it gives is" {
    for ([_]bool{ true, false }) |whole| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ 45, 46 }, &r.touched, testing.allocator);
        try j.revoke(r.disk, &.{45}, &r.touched, testing.allocator);
        try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
        r.touched.clearRetainingCapacity();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        // The kernel writes back all but 45. When 46 does not come either, that is not said as whole.
        const some = [_]u64{ image.bbitmap_block, 46 };
        try writeBack(r, &obs, &j, some[0..if (whole) 2 else 1]);
        try testing.expectEqual(@as(usize, @intFromBool(whole)), r.gapsOf(.written_back));
        try testing.expectEqual(@as(usize, @intFromBool(!whole)), r.gapsOf(.journal));
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    }
}

test "a found log that gives more blocks than there is room for is not said as whole" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ 45, 46, 47 }, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
    var obs = try r.observer(.{ .logged = 2 });
    defer obs.deinit();
    try r.readNames(&obs);
    try writeBack(r, &obs, &j, &.{ 45, 46, 47 });
    try testing.expectEqual(@as(usize, 0), r.gapsOf(.written_back));
    try testing.expect(r.rec.gaps() > 0);
}

test "a block that starts as one of the journal's own is known by its copy in the log" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .shadows = 1 });
    defer obs.deinit();
    var j: image.Journal = .{};
    std.mem.writeInt(u32, r.logical[45 * block_size ..][0..4], jbd2.magic, .big);
    const some = [_]u64{ 44, 45 };
    try j.commit(r.logical, r.disk, &some, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expect(obs.newest(45) == .log);
    try j.checkpoint(r.logical, r.disk, &some, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "what a write that is not read was over is believed no more" {
    // A block whose newest bytes are kept, one whose are in the log, the log, and a directory's.
    for ([_]enum { kept, logged, log, names }{ .kept, .logged, .log, .names }) |over| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{ .shadows = 1 });
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ 44, 45 }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        const b: u64 = switch (over) {
            .kept => 44,
            .logged => 45,
            .log => image.journal_block + 2,
            .names => image.root_block,
        };
        obs.unread(.zeroes_unread, b, 1);
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        switch (over) {
            // The kernel's own bytes over it change the disk back.
            .kept, .logged => {
                r.write(&obs, b, r.logical[@intCast(b * block_size)..][0..block_size]);
                try testing.expectEqual(@as(usize, 2), r.rec.gaps());
            },
            .log => try testing.expect(obs.following == .again),
            .names => try testing.expect(obs.names.of(11) == null),
        }
    }
}

test "what the kernel writes in place from the log it found is one line, and no write of anything" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // The computer was stopped with a file's making in the log, as a restore and a fork leave it.
    try image.makeDir(r.logical, 12, 40, image.root_ino, image.root_block, "d");
    try image.makeFile(r.logical, 11, 41, 40, "f", "x");
    const blocks = [_]u64{ image.inodeBlock(11), image.root_block, 40, image.bbitmap_block, image.ibitmap_block };
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    j.seq += 1;
    try j.checkpoint(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.written_back));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    try testing.expectEqual(@as(usize, 0), r.facts(.unowned));
    // Bytes the log does not hold are still a gap of their own.
    r.disk[image.ibitmap_block * block_size + 9] ^= 1;
    r.land(&obs, image.ibitmap_block);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
}

test "a block with no room for its copy is written in place with what the log holds, and no gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .shadows = 1 });
    defer obs.deinit();
    try r.makeFile(11, "a", 30);
    const blocks = [_]u64{ image.inodeBlock(11), image.root_block, image.bbitmap_block };
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try j.checkpoint(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.gapsOf(.metadata_outside_journal));
}

/// Root in the guest writes `data` over position `pos` of the small disk's journal.
fn overLog(r: *Rig, obs: *Observer, pos: u32, data: *const Block) void {
    r.write(obs, image.journal_block + pos, data);
}

const LogDisk = struct {
    img: []const u8,

    fn get(ctx: *anyopaque, pos: u32) ?*const Block {
        const d: *const LogDisk = @ptrCast(@alignCast(ctx));
        return d.img[@intCast((image.journal_block + pos) * block_size)..][0..block_size];
    }
};

/// What the kernel that starts on `disk` writes back to block `b` from the log it finds: the newest
/// copy no transaction at or after it revokes, or null.
fn logGives(disk: []const u8, b: u64) ?Block {
    const sup = jbd2.Super.parse(disk[image.journal_block * block_size ..][0..block_size]) orelse return null;
    if (sup.start == 0) return null;
    var d: LogDisk = .{ .img = disk };
    const src: jbd2.Source = .{ .ctx = &d, .get = LogDisk.get };
    var tags: [image.journal_blocks]jbd2.Tag = undefined;
    var revokes: [image.journal_blocks]u32 = undefined;
    var t: jbd2.Txn = .{};
    var given: ?Block = null;
    var given_seq: u32 = 0;
    var freed: ?u32 = null;
    var pos = sup.start;
    var seq = sup.sequence;
    for (0..image.journal_blocks) |_| {
        switch (jbd2.parseTxn(&sup, src, pos, seq, &tags, &revokes, &t)) {
            .done => {},
            .missing, .not_here, .bad => break,
        }
        for (t.tagSlice()) |tag| if (tag.fs_block == b) {
            var data: Block = undefined;
            jbd2.Txn.dataOf(tag, LogDisk.get(&d, tag.pos) orelse continue, &data);
            given = data;
            given_seq = seq;
        };
        var it = t.revokes(&sup, src);
        while (it.next()) |x| if (x == b) {
            freed = seq;
        };
        pos = t.end;
        seq +%= 1;
    }
    if (freed) |f| if (given != null and f >= given_seq) return null;
    return given;
}

/// The root's block of `img` with the name "a" given to inode `ino`.
fn renamedRoot(img: []const u8, ino: u32) Block {
    var forged = img[image.root_block * block_size ..][0..block_size].*;
    const at = (std.mem.indexOfScalar(u8, forged[24..], 'a') orelse return forged) + 24;
    std.mem.writeInt(u32, forged[at - 8 ..][0..4], ino, .little);
    return forged;
}

test "a copy the log holds past the last commit seen, written over once it was looked up, is said, and so is its block" {
    for ([_]bool{ true, false }) |refused| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        const seq = (image.Journal{}).super(r.disk).?.sequence;
        // The log is empty. Root writes two transactions of its own from position 1: the first gives
        // block 46 (positions 1 to 3), the second the root's block as it is (4 to 6).
        r.logical[46 * block_size] = 1;
        var planted: image.Journal = .{ .seq = seq, .head = 1, .start = 1 };
        try planted.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        if (refused) {
            // After them a block of the next one that no reader takes: the log cannot be read to its end.
            var bad: Block = @splat(0);
            std.mem.writeInt(u32, bad[0..4], jbd2.magic, .big);
            std.mem.writeInt(u32, bad[4..8], 9, .big);
            std.mem.writeInt(u32, bad[8..12], seq + 2, .big);
            r.write(&obs, image.journal_block + 7, &bad);
        }
        // The first one's commit block once more: the last commit block the observer saw land.
        r.land(&obs, image.journal_block + 3);
        // The journal's superblock: the log starts at position 1.
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
        image.sealJournal(&js);
        r.write(&obs, image.journal_block, &js);
        lookUpAgain(r, &obs);
        try testing.expect(r.gapsOf(.journal) + r.gapsOf(.resync) > 0);
        try r.readNames(&obs);
        try testing.expect(std.mem.eql(u8, &logGives(r.disk, image.root_block).?, r.logical[image.root_block * block_size ..][0..block_size]));
        r.rec.events.clearRetainingCapacity();
        // Later: "a" is given to inode 12 in the copy at position 5, the descriptor sealed for it, and
        // the same bytes written in the block's place.
        const forged = renamedRoot(r.logical, 12);
        r.write(&obs, image.journal_block + 5, &forged);
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        const sup = planted.super(r.disk).?;
        var desc = r.disk[(image.journal_block + 4) * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, desc[24..28], sup.dataCsum(seq + 1, &forged), .big);
        sup.seal(jbd2.block_descriptor, &desc);
        r.write(&obs, image.journal_block + 4, &desc);
        try testing.expectEqual(@as(usize, 2), r.rec.gaps());
        r.write(&obs, image.root_block, &forged);
        obs.finishLoose();
        try testing.expectEqual(@as(usize, 3), r.rec.events.items.len);
        try testing.expect(std.mem.eql(u8, &logGives(r.disk, image.root_block).?, &forged));
        try testing.expect(obs.names.of(12) == null);
    }
}

test "a copy of the log written over while it is looked up is said at once, and no name comes of it unsaid" {
    {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        const seq = (image.Journal{}).super(r.disk).?.sequence;
        r.logical[46 * block_size] = 1;
        var planted: image.Journal = .{ .seq = seq, .head = 1, .start = 1 };
        try planted.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.land(&obs, image.journal_block + 3);
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
        image.sealJournal(&js);
        r.write(&obs, image.journal_block, &js);
        lookUpAgain(r, &obs);
        try testing.expect(r.gapsOf(.journal) + r.gapsOf(.resync) > 0);
        r.rec.events.clearRetainingCapacity();
        // Before the names' reader comes to the second transaction, its copy and descriptor are
        // written again; then the reader reads the log to its end, and the block is written in place.
        const forged = renamedRoot(r.logical, 12);
        r.write(&obs, image.journal_block + 5, &forged);
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        const sup = planted.super(r.disk).?;
        var desc = r.disk[(image.journal_block + 4) * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, desc[24..28], sup.dataCsum(seq + 1, &forged), .big);
        sup.seal(jbd2.block_descriptor, &desc);
        r.write(&obs, image.journal_block + 4, &desc);
        try r.readNames(&obs);
        r.write(&obs, image.root_block, &forged);
        try testing.expect(std.mem.eql(u8, &logGives(r.disk, image.root_block).?, &forged));
        try testing.expectEqual(@as(usize, 2), r.rec.gaps());
    }
}

test "a copy past where a superblock said the empty log starts, written over once it was looked up, is said" {
    const r = try Rig.init(64, false);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    const seq = (image.Journal{}).super(r.disk).?.sequence;
    // The log is empty. Two transactions of root's from position 1, numbered three past the next,
    // and after them a block no reader takes.
    r.logical[46 * block_size] = 1;
    var planted: image.Journal = .{ .seq = seq + 3, .head = 1, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var bad: Block = @splat(0);
    std.mem.writeInt(u32, bad[0..4], jbd2.magic, .big);
    std.mem.writeInt(u32, bad[4..8], 9, .big);
    std.mem.writeInt(u32, bad[8..12], seq + 5, .big);
    r.write(&obs, image.journal_block + 7, &bad);
    r.rec.events.clearRetainingCapacity();
    // A superblock that says the empty log starts at position 4: taken, and nothing is said.
    var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
    std.mem.writeInt(u32, js[0x1C..0x20], 4, .big);
    image.sealJournal(&js);
    r.write(&obs, image.journal_block, &js);
    try testing.expectEqual(@as(usize, 0), r.rec.events.items.len);
    // Then one that says the log starts at position 1, with root's first transaction: a gap.
    std.mem.writeInt(u32, js[0x18..0x1C], seq + 3, .big);
    std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
    image.sealJournal(&js);
    r.write(&obs, image.journal_block, &js);
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    try r.readNames(&obs);
    r.rec.events.clearRetainingCapacity();
    const forged = renamedRoot(r.logical, 12);
    r.write(&obs, image.journal_block + 5, &forged);
    r.write(&obs, image.root_block, &forged);
    try testing.expect(std.mem.eql(u8, &logGives(r.disk, image.root_block).?, &forged));
    try testing.expectEqual(@as(usize, 2), r.rec.events.items.len);
}

test "after a journal superblock that is not taken, every write to the journal is said until one is" {
    for ([_]enum { part, shape, whole }{ .part, .shape, .whole }) |how| for ([_]bool{ false, true }) |cut| {
        const r = try Rig.init(64, false);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        const seq = (image.Journal{}).super(r.disk).?.sequence;
        // Root's transaction at position 9, which gives the root's block as it is.
        var planted: image.Journal = .{ .seq = seq, .head = 9, .start = 9 };
        try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // The journal's superblock says the log starts there.
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], 9, .big);
        image.sealJournal(&js);
        const at: usize = image.journal_block * block_size;
        switch (how) {
            // Its first 512 bytes alone, as a write of one sector.
            .part => {
                @memcpy(r.disk[at..][0..512], js[0..512]);
                @memcpy(r.seen[at..][0..512], js[0..512]);
                obs.written(image.journal_block, r.seen[at..][0..512]);
            },
            // With the log's first block at 2.
            .shape => {
                std.mem.writeInt(u32, js[0x14..0x18], 2, .big);
                r.write(&obs, image.journal_block, &js);
            },
            .whole => r.write(&obs, image.journal_block, &js),
        }
        try testing.expect(r.rec.gaps() > 0);
        try r.readNames(&obs);
        try testing.expect(logGives(r.disk, image.root_block) != null);
        // A part of a block written over the journal says no better where the log is.
        if (cut) {
            const cut_at = (image.journal_block + 3) * block_size;
            obs.written(image.journal_block + 3, r.seen[cut_at..][0..512]);
            try r.readNames(&obs);
        }
        r.rec.events.clearRetainingCapacity();
        const forged = renamedRoot(r.logical, 12);
        r.write(&obs, image.journal_block + 10, &forged);
        try testing.expect(std.mem.eql(u8, &logGives(r.disk, image.root_block).?, &forged));
        try testing.expect(r.rec.gaps() > 0);
        // The kernel's own superblock says where the log is again: what it commits is told.
        r.write(&obs, image.journal_block, r.logical[image.journal_block * block_size ..][0..block_size]);
        try r.readNames(&obs);
        r.rec.events.clearRetainingCapacity();
        try r.makeFile(13, "b", 42);
        var j: image.Journal = .{ .seq = seq, .head = 1 };
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(13), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        try testing.expectEqual(@as(usize, 1), r.facts(.create));
    };
}

test "a transaction that revokes a block the filesystem holds is a gap from the log's start on, and the names are read again" {
    for ([_]enum { alone, freed_too, kept_free }{ .alone, .freed_too, .kept_free }) |how| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        const seq = j.seq;
        // The kernel removes /a: said.
        removeFile(r, 11, image.root_block, "a");
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 1), r.facts(.unlink));
        r.rec.events.clearRetainingCapacity();
        // Root's own transaction where the next one goes revokes both blocks, or the root's alone and
        // gives the bitmap of the blocks with that one free, or as it was.
        if (how == .freed_too) image.setBlockUsed(r.logical, image.root_block, false);
        const both = [_]u32{ image.root_block, @intCast(image.inodeBlock(11)) };
        try j.revoke(r.disk, both[0..if (how == .freed_too) 1 else 2], &r.touched, testing.allocator);
        try j.commit(r.logical, r.disk, &.{if (how == .alone) 46 else image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // The next start's kernel writes back neither: /a is on the disk as it was, inode and name.
        try testing.expect(logGives(r.disk, image.root_block) == null);
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        for (r.rec.events.items) |e| switch (e) {
            .gap => |g| {
                try testing.expectEqual(GapReason.taken_back, g.reason);
                try testing.expectEqual(seq, g.commit);
            },
            .fact, .commit => {},
        };
        try r.readNames(&obs);
        var buf: [path_max]u8 = undefined;
        try testing.expectEqualStrings("/a", obs.path(11, &buf));
    }
}

test "a revoke of a block no table knows is a gap unless its transaction frees it in the bitmap" {
    for ([_]enum { freed, used, no_bitmap }{ .freed, .used, .no_bitmap }) |how| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        // Extended attributes, say: told as a block of the filesystem's own.
        image.setBlockUsed(r.logical, 45, true);
        try j.commit(r.logical, r.disk, &.{ 45, image.bbitmap_block }, &r.touched, testing.allocator);
        image.setBlockUsed(r.logical, 45, how != .freed);
        // A bitmap that starts as a block of the journal's own is escaped in the log.
        std.mem.writeInt(u32, r.logical[image.bbitmap_block * block_size ..][0..4], jbd2.magic, .big);
        try j.revoke(r.disk, &.{45}, &r.touched, testing.allocator);
        try j.commit(r.logical, r.disk, &.{if (how == .no_bitmap) 46 else image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, @intFromBool(how != .freed)), r.gapsOf(.taken_back));
        try testing.expectEqual(r.gapsOf(.taken_back), r.rec.gaps());
    }
}

test "a revoke of the block that lists a file's is a gap, whatever the bitmap says of it" {
    const r = try Rig.init(100, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    try r.makeFile(11, "a", 40);
    var runs: [5]image.Run = undefined;
    for (&runs, 0..) |*x, i| x.* = .{ .start = 40 + 2 * i, .len = 1 };
    image.writeInodeTree(r.logical, 11, 0x81A4, 5 * block_size, 1, 60, &runs, 11);
    image.setBlockUsed(r.logical, 60, true);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block, 60, image.bbitmap_block }, &r.touched, testing.allocator);
    image.setBlockUsed(r.logical, 60, false);
    try j.revoke(r.disk, &.{60}, &r.touched, testing.allocator);
    try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.taken_back));
    // Whose the blocks it listed are is not known.
    r.write(&obs, 42, &@as(Block, @splat(1)));
    try testing.expectEqual(@as(usize, 0), r.facts(.write));
}

test "a revoke of one of the filesystem's own tables takes back what the log gives it, whatever was written in its place" {
    const r = try ubuntuRig();
    defer r.deinit();
    std.mem.writeInt(u32, r.disk[1024 + 0x60 ..][0..4], ext4.le32(r.disk, 1024 + 0x60) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(r.disk[1024..2048]);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    // A transaction gives block 0 with another first inode, which no kernel writes in place.
    std.mem.writeInt(u32, r.logical[1024 + 0x54 ..][0..4], 99, .little);
    meta_csum.sealSuper(r.logical[1024..2048]);
    try j.commit(r.logical, r.disk, &.{0}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The superblock as it was but for the time it was written, in place.
    var own = r.disk[0..block_size].*;
    std.mem.writeInt(u32, own[1024 + 0x30 ..][0..4], 12345, .little);
    meta_csum.sealSuper(own[1024..2048]);
    r.write(&obs, 0, &own);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    // The log still gives the first, until a transaction revokes it.
    try testing.expect(logGives(r.disk, 0) != null);
    r.logical[46 * block_size] = 1;
    try j.revoke(r.disk, &[_]u32{0}, &r.touched, testing.allocator);
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expect(logGives(r.disk, 0) == null);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.taken_back));
}

test "a block a transaction both gives and revokes is not said as given, and its bytes in place are" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    try image.makeFile(r.disk, 13, 41, image.root_block, "c", "two");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    r.logical[image.root_block * block_size ..][0..block_size].* = renamedRoot(r.logical, 13);
    var j: image.Journal = .{};
    try j.revoke(r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    try j.commit(r.logical, r.disk, &.{ image.root_block, 46 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expect(logGives(r.disk, image.root_block) == null);
    try testing.expectEqual(@as(usize, 0), r.facts(.unlink) + r.facts(.link));
    try testing.expectEqual(@as(usize, 1), r.facts(.unowned));
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.taken_back));
    try r.readNames(&obs);
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a", obs.path(11, &buf));
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, image.root_block, r.logical[image.root_block * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
}

test "a directory removed with the blocks it had, each revoked as the bitmap frees it, is no gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 12, 40, root_ino, image.root_block, "d");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    // A file is made in /d and removed, and /d after it: its block waits in the log when it is freed.
    try image.makeFile(r.logical, 13, 41, 40, "f", "x");
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(13), 40, image.bbitmap_block }, &r.touched, testing.allocator);
    removeFile(r, 13, 40, "f");
    removeFile(r, 12, image.root_block, "d");
    image.setBlockUsed(r.logical, 40, false);
    try j.revoke(r.disk, &.{40}, &r.touched, testing.allocator);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block, image.bbitmap_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expectEqual(@as(usize, 2), r.facts(.unlink));
    // The block holds a file's data next: no metadata astray.
    r.write(&obs, 40, &@as(Block, @splat(1)));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a journal superblock that changes more than a running kernel does is a gap, and one that does not is none" {
    const Change = struct { at: usize, xor: u8, sealed: bool = true, honest: bool = false };
    for ([_]Change{
        // Where the log's next block goes, which the kernel hints as it empties the log, and the revoke
        // feature, set at the first revoke of the disk's life.
        .{ .at = 0x5B, .xor = 7, .honest = true },
        .{ .at = 0x2B, .xor = 1, .honest = true },
        // The journal's last error, its features, its user's UUID, its checksum type, its users.
        .{ .at = 0x23, .xor = 5 },
        .{ .at = 0x27, .xor = 1 },
        .{ .at = 0x2A, .xor = 1 },
        .{ .at = 0x30, .xor = 1 },
        .{ .at = 0x50, .xor = 7 },
        .{ .at = 0x103, .xor = 1 },
        // Past the 1024 bytes the checksum covers, and the checksum itself.
        .{ .at = 0x800, .xor = 1 },
        .{ .at = 0xFC, .xor = 0xFF, .sealed = false },
    }) |c| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        js[c.at] ^= c.xor;
        if (c.sealed) image.sealJournal(&js);
        r.write(&obs, image.journal_block, &js);
        testing.expectEqual(@as(usize, @intFromBool(!c.honest)), r.gapsOf(.journal)) catch |err| {
            std.debug.print("byte {x}\n", .{c.at});
            return err;
        };
        try testing.expectEqual(r.gapsOf(.journal), r.rec.gaps());
    }
}

test "the filesystem's superblock written in place with no recovery needed is a gap while the log holds anything" {
    const r = try ubuntuRig();
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    const at = 1024 + 0x60;
    std.mem.writeInt(u32, r.logical[at..][0..4], ext4.le32(r.logical, at) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(r.logical[1024..2048]);
    r.write(&obs, 0, r.logical[0..block_size]);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    // The kernel that starts on a disk that needs no recovery wipes the log.
    var clean = r.logical[0..block_size].*;
    std.mem.writeInt(u32, clean[at..][0..4], ext4.le32(&clean, at) & ~@as(u32, ext4.incompat_recover), .little);
    meta_csum.sealSuper(clean[1024..2048]);
    r.write(&obs, 0, &clean);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    // Set again, the log is written back after all.
    r.write(&obs, 0, r.logical[0..block_size]);
    try testing.expectEqual(@as(usize, 2), r.rec.gaps());
    // The same after a part of the block was written: what that said is not known.
    r.write(&obs, 0, &clean);
    obs.written(0, clean[0..1536]);
    r.write(&obs, 0, r.logical[0..block_size]);
    try testing.expectEqual(@as(usize, 4), r.gapsOf(.metadata_outside_journal));
    try testing.expectEqual(@as(usize, 5), r.rec.gaps());
    // Read-only, or frozen, the kernel empties the log first.
    try j.checkpoint(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, 0, &clean);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "while where the log goes is not known, the superblock written with no recovery needed is a gap" {
    const r = try ubuntuRig();
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    image.sealChecksums(r.disk);
    r.sync();
    const at = 1024 + 0x60;
    const clean = r.disk[0..block_size].*;
    var dirty = clean;
    std.mem.writeInt(u32, dirty[at..][0..4], ext4.le32(&dirty, at) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(dirty[1024..2048]);
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    r.write(&obs, 0, &dirty);
    try testing.expectEqual(@as(usize, 0), r.rec.events.items.len);
    // The log is empty. Root writes a transaction and a superblock that starts the log with it, one
    // byte of its padding changed: a kernel takes it, the observer does not.
    const seq = (image.Journal{}).super(r.disk).?.sequence;
    r.logical[image.root_block * block_size ..][0..block_size].* = renamedRoot(r.logical, 12);
    var planted: image.Journal = .{ .seq = seq, .head = 1, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
    std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
    js[0x60] ^= 1;
    image.sealJournal(&js);
    r.write(&obs, image.journal_block, &js);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.journal));
    try testing.expect(logGives(r.disk, image.root_block) != null);
    r.rec.events.clearRetainingCapacity();
    // The kernel that starts then wipes that log.
    r.write(&obs, 0, &clean);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    // And writes it back after all.
    r.write(&obs, 0, &dirty);
    try testing.expectEqual(@as(usize, 2), r.gapsOf(.metadata_outside_journal));
}

test "a transaction that gives only the block that lists a file's tells what the file holds from then on" {
    const r = try Rig.init(100, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    try r.makeFile(11, "a", 40);
    var runs: [5]image.Run = undefined;
    for (&runs, 0..) |*x, i| x.* = .{ .start = 40 + 2 * i, .len = 1 };
    image.writeInodeTree(r.logical, 11, 0x81A4, 5 * block_size, 1, 60, &runs, 11);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block, 60 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    const data: Block = @splat(1);
    r.write(&obs, 42, &data);
    try testing.expectEqual(@as(usize, 1), r.facts(.write));
    // The second run is block 70 now, and the inode does not change.
    runs[1].start = 70;
    image.writeInodeTree(r.logical, 11, 0x81A4, 5 * block_size, 1, 60, &runs, 11);
    try j.commit(r.logical, r.disk, &.{60}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, 42, &data);
    try testing.expectEqual(@as(usize, 0), r.facts(.write));
    r.write(&obs, 70, &data);
    try testing.expectEqual(@as(u64, 11), r.rec.find(.write).?.file.?.ino);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a transaction whose commit block was there already is a gap as its first block lands" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // Root plants transaction 2 where it will go after a first of one block, all but its first block:
    // it gives the root's block with "a" for inode 12.
    const kept = r.logical[image.root_block * block_size ..][0..block_size].*;
    r.logical[image.root_block * block_size ..][0..block_size].* = renamedRoot(r.logical, 12);
    var planted: image.Journal = .{ .seq = 2, .head = 4, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    r.logical[image.root_block * block_size ..][0..block_size].* = kept;
    const first = r.disk[(image.journal_block + 4) * block_size ..][0..block_size].*;
    @memset(r.disk[(image.journal_block + 4) * block_size ..][0..block_size], 0);
    r.feed(&obs, &.{});
    try testing.expect(r.rec.gaps() > 0);
    // The kernel's first transaction, told as ever.
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.rec.events.clearRetainingCapacity();
    r.feed(&obs, &.{});
    try r.readNames(&obs);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expect(logGives(r.disk, image.root_block) == null);
    // The block that completes it: the kernel that starts now writes the root's block.
    r.write(&obs, image.journal_block + 4, &first);
    try testing.expect(logGives(r.disk, image.root_block) != null);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
}

test "a transaction written over while the names' reader takes it leaves nothing behind" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // Root's transaction waits at position 1 for the superblock that says the log starts there.
    r.logical[image.inodeBlock(11) * block_size + 10 * image.inode_size] = 9;
    var planted: image.Journal = .{ .head = 1, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
    image.sealJournal(&js);
    r.land(&obs, image.journal_block + 3);
    std.mem.writeInt(u32, js[0x18..0x1C], 1, .big);
    r.write(&obs, image.journal_block, &js);
    lookUpAgain(r, &obs);
    try testing.expect(obs.following == .again);
    // The reader has the block noted, and before it goes on the transaction is written over.
    const Over = struct {
        r: *Rig,
        obs: *Observer,
        left: usize,

        fn lock(_: *anyopaque) void {}

        fn unlock(ctx: *anyopaque) void {
            const o: *@This() = @ptrCast(@alignCast(ctx));
            if (o.obs.logged.map.count() == 0) return;
            if (o.left == 0) return;
            o.left -= 1;
            o.r.write(o.obs, image.journal_block + 1, &@as(Block, @splat(7)));
        }
    };
    var over: Over = .{ .r = r, .obs = &obs, .left = 1 };
    var reader = try NameReader.init(testing.allocator, &obs, .{ .ctx = &over, .lock = Over.lock, .unlock = Over.unlock });
    defer reader.deinit();
    while (reader.step()) {}
    try testing.expectEqual(@as(usize, 0), over.left);
    try testing.expect(logGives(r.disk, image.inodeBlock(11)) == null);
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, image.inodeBlock(11), r.logical[@intCast(image.inodeBlock(11) * block_size)..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
}

test "a log that goes round the journal and over its own start is all of it" {
    const r = try Rig.init(64, false);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // Root's three transactions take 18 positions of the 15 there are, in a journal without checksums:
    // the last has the first one's descriptor for a copy, and ends on copies of the first.
    var planted: image.Journal = .{ .head = 1, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{ 40, 41, 42, 43, 44 }, &r.touched, testing.allocator);
    const first = r.disk[(image.journal_block + 1) * block_size ..][0..block_size].*;
    try planted.commit(r.logical, r.disk, &.{ 45, 46 }, &r.touched, testing.allocator);
    planted.start = planted.head;
    try planted.commit(r.logical, r.disk, &.{ 40, 41, 42, 43, 44 }, &r.touched, testing.allocator);
    r.disk[(image.journal_block + 1) * block_size ..][0..block_size].* = first;
    r.feed(&obs, &.{});
    var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, js[0x18..0x1C], 1, .big);
    std.mem.writeInt(u32, js[0x1C..0x20], 1, .big);
    r.write(&obs, image.journal_block, &js);
    lookUpAgain(r, &obs);
    try r.readNames(&obs);
    try testing.expect(obs.following == .whole);
    try testing.expectEqual(@as(u32, 4), obs.next.seq);
    // The second one's first copy lies past where the last ends.
    r.rec.events.clearRetainingCapacity();
    const forged: Block = @splat(9);
    r.write(&obs, image.journal_block + 9, &forged);
    try testing.expect(std.mem.eql(u8, &logGives(r.disk, 45).?, &forged));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "what is left of a log over its own start, once its tail moves, goes to its end" {
    const r = try Rig.init(64, false);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    // As above: the third transaction goes on from position 12 to 3, over the first one's start.
    var planted: image.Journal = .{ .head = 1, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{ 40, 41, 42, 43, 44 }, &r.touched, testing.allocator);
    const first = r.disk[(image.journal_block + 1) * block_size ..][0..block_size].*;
    const second = planted.head;
    try planted.commit(r.logical, r.disk, &.{ 45, 46 }, &r.touched, testing.allocator);
    planted.start = planted.head;
    try planted.commit(r.logical, r.disk, &.{ 40, 41, 42, 43, 44 }, &r.touched, testing.allocator);
    try testing.expectEqual(@as(u32, 4), planted.head);
    r.disk[(image.journal_block + 1) * block_size ..][0..block_size].* = first;
    r.feed(&obs, &.{});
    var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    for ([_][2]u32{ .{ 1, 1 }, .{ 2, second } }) |x| {
        std.mem.writeInt(u32, js[0x18..0x1C], x[0], .big);
        std.mem.writeInt(u32, js[0x1C..0x20], x[1], .big);
        r.rec.events.clearRetainingCapacity();
        r.write(&obs, image.journal_block, &js);
        if (x[0] == 1) lookUpAgain(r, &obs);
        try r.readNames(&obs);
        try testing.expect(obs.following == .whole);
    }
    // The first was done with, as the third gives each of its blocks.
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    // The third one's last copy.
    const forged: Block = @splat(9);
    r.write(&obs, image.journal_block + 2, &forged);
    try testing.expect(std.mem.eql(u8, &logGives(r.disk, 44).?, &forged));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a commit block and a block it gives, in one write, are told: the block is not compared with itself" {
    for ([_]bool{ true, false }) |one_write| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        try image.makeFile(r.disk, 13, 41, image.root_block, "c", "two");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        // The log has come to three blocks before the journal's end, and the root's block lies right
        // after it. Root's own transaction gives that block, with "a" for inode 13.
        r.logical[image.root_block * block_size ..][0..block_size].* = renamedRoot(r.logical, 13);
        var j: image.Journal = .{ .head = image.journal_blocks - 3 };
        try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        const commit_at = image.journal_block + image.journal_blocks - 1;
        try testing.expectEqual(commit_at + 1, image.root_block);
        r.feed(&obs, &.{commit_at});
        r.rec.events.clearRetainingCapacity();
        r.disk[image.root_block * block_size ..][0..block_size].* = r.logical[image.root_block * block_size ..][0..block_size].*;
        if (one_write) {
            const at: usize = @intCast(commit_at * block_size);
            @memcpy(r.seen[at..][0 .. 2 * block_size], r.disk[at..][0 .. 2 * block_size]);
            obs.written(commit_at, r.seen[at..][0 .. 2 * block_size]);
            // The block was written before what gives it was told: a gap, and the names are read again.
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
            try testing.expect(obs.names.of(11) == null);
            try r.readNames(&obs);
        } else {
            r.land(&obs, commit_at);
            r.land(&obs, image.root_block);
            try testing.expectEqual(@as(usize, 0), r.rec.gaps());
            try testing.expectEqual(@as(usize, 1), r.facts(.unlink));
            try testing.expectEqual(@as(usize, 1), r.facts(.link));
        }
        try testing.expect(obs.names.of(11) == null);
        try testing.expectEqual(@as(u32, 2), obs.names.of(13).?.parent);
    }
}

test "a copy in the journal written over, then its block in place: each is said" {
    for ([_]bool{ false, true }) |over| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{ .shadows = 1 });
        defer obs.deinit();
        try r.readNames(&obs);
        try r.makeFile(11, "a", 30);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ image.bbitmap_block, image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        // The root's block with "a" given to inode 12. Its copy is at position 4.
        var forged = r.logical[image.root_block * block_size ..][0..block_size].*;
        const at = std.mem.indexOfScalar(u8, forged[24..], 'a').? + 24;
        std.mem.writeInt(u32, forged[at - 8 ..][0..4], 12, .little);
        if (over) {
            overLog(r, &obs, 4, &forged);
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
        }
        r.write(&obs, image.root_block, &forged);
        // While the log is looked up, whose the block is is not known.
        obs.finishLoose();
        try testing.expectEqual(@as(usize, @intFromBool(!over)), r.gapsOf(.metadata_outside_journal));
        try testing.expectEqual(@as(usize, @intFromBool(over)), r.facts(.unowned));
    }
}

test "what the log of a transaction missed is made to hold is said, and so is its block in place" {
    for ([_]bool{ false, true }) |over| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // One block of the next transaction reaches the observer torn, and is written again whole.
        r.logical[40 * block_size] = 'O';
        const data_at = image.journal_block + j.head + 1;
        try j.commit(r.logical, r.disk, &.{ 40, image.root_block }, &r.touched, testing.allocator);
        const whole = r.disk[data_at * block_size ..][0..block_size].*;
        r.disk[data_at * block_size + 9] ^= 0xFF;
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 1), r.gapsOf(.transaction));
        r.rec.events.clearRetainingCapacity();
        r.write(&obs, data_at, &whole);
        try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
        try r.readNames(&obs);
        try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try r.readNames(&obs);
        r.rec.events.clearRetainingCapacity();
        const forged: Block = @splat('Z');
        if (over) r.write(&obs, data_at, &forged);
        try testing.expectEqual(@as(usize, @intFromBool(over)), r.rec.gaps());
        const before = r.rec.events.items.len;
        r.write(&obs, 40, &forged);
        try testing.expect(r.rec.events.items.len > before);
    }
}

test "a copy in the journal written over hides no change of its block" {
    for ([_]bool{ false, true }) |over| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{ .shadows = 1 });
        defer obs.deinit();
        try r.readNames(&obs);
        try r.makeFile(11, "a", 30);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ image.bbitmap_block, image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        // chmod u+s a: root writes the inode's block as it will be over its copy, at position 3.
        const ino_at = image.inodeBlock(11) * block_size + 10 * image.inode_size;
        std.mem.writeInt(u16, r.logical[ino_at..][0..2], 0x89A4, .little);
        if (over) overLog(r, &obs, 3, r.logical[image.inodeBlock(11) * block_size ..][0..block_size]);
        try testing.expectEqual(@as(usize, @intFromBool(over)), r.rec.gaps());
        try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // The log is looked up by then: each of the three writes is a gap.
        if (over) try testing.expectEqual(@as(usize, 4), r.rec.gaps()) else try testing.expectEqual(@as(usize, 1), r.facts(.change));
    }
}

test "a copy written over before its transaction commits is not what the commit is read from" {
    const Way = enum {
        /// By a block of jbd2's of another transaction than the next.
        refused,
        /// By one while the superblock says that the log is empty.
        refused_empty,
        /// In its first 512 bytes alone.
        part,
        /// By zeroes too many to read.
        zeroes,
    };
    var believed: usize = 0;
    for (std.enums.values(Way)) |over| {
        const r = try Rig.init(64, false);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        if (over != .refused_empty) {
            r.logical[46 * block_size] = 1;
            try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
        }
        // Where the next transaction's copy goes, root writes the block of the inode table as it is.
        const b = image.inodeBlock(11);
        const copy = image.journal_block + j.head + 1;
        const at: usize = @intCast(copy * block_size);
        const as_is = r.disk[@intCast(b * block_size)..][0..block_size].*;
        r.write(&obs, copy, &as_is);
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        // Then other bytes over it: a gap, and the copy is not what the disk holds any more.
        var forged = as_is;
        switch (over) {
            .refused, .refused_empty => {
                std.mem.writeInt(u32, forged[0..4], jbd2.magic, .big);
                std.mem.writeInt(u32, forged[4..8], 7, .big);
                std.mem.writeInt(u32, forged[8..12], j.seq -% 1, .big);
                std.mem.writeInt(u16, forged[(11 - 1) * image.inode_size ..][0..2], 0o104755, .little);
                r.write(&obs, copy, &forged);
            },
            .part => {
                std.mem.writeInt(u16, forged[image.inode_size..][0..2], 0o100666, .little);
                r.disk[at..][0..block_size].* = forged;
                r.seen[at..][0..block_size].* = forged;
                obs.written(copy, forged[0..512]);
            },
            .zeroes => {
                forged = @splat(0);
                r.disk[at..][0..block_size].* = forged;
                r.seen[at..][0..block_size].* = forged;
                obs.unread(.zeroes_unread, copy, 1);
            },
        }
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        try r.readNames(&obs);
        r.rec.events.clearRetainingCapacity();
        // The rest of a transaction that gives the block: the log gives what root wrote last.
        try j.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
        r.disk[at..][0..block_size].* = forged;
        r.feed(&obs, &.{copy});
        const given = logGives(r.disk, b) orelse return error.TestUnexpectedResult;
        try testing.expect(!std.mem.eql(u8, &given, &as_is));
        if (r.gapsOf(.transaction) != 1) {
            std.debug.print("over {t}\n", .{over});
            believed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), believed);
}

test "a journal superblock that moves the tail past what was not written in place is a gap" {
    for ([_]bool{ false, true }) |forge| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{ .shadows = 1 });
        defer obs.deinit();
        try r.readNames(&obs);
        try r.makeFile(11, "a", 30);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ image.bbitmap_block, image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        if (forge) {
            var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
            std.mem.writeInt(u32, js[0x18..0x1C], j.seq, .big);
            std.mem.writeInt(u32, js[0x1C..0x20], j.head, .big);
            image.sealJournal(&js);
            r.write(&obs, image.journal_block, &js);
            j.start = j.head;
        }
        try testing.expectEqual(@as(usize, @intFromBool(forge)), r.gapsOf(.journal));
        removeFile(r, 11, image.root_block, "a");
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        if (!forge) try testing.expectEqual(@as(usize, 1), r.facts(.unlink));
    }
}

test "a journal superblock that goes back is a gap, and the names come back" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    std.mem.writeInt(u32, r.disk[image.journal_block * block_size + 0x18 ..][0..4], 5, .big);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{ .seq = 5 };
    const size_at = image.inodeBlock(11) * block_size + 10 * image.inode_size + 4;
    r.logical[size_at] ^= 1;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();
    const true_js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    var js = true_js;
    std.mem.writeInt(u32, js[0x18..0x1C], 4, .big);
    image.sealJournal(&js);
    r.write(&obs, image.journal_block, &js);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.journal));
    // The kernel's own next superblock, and its next commit.
    r.write(&obs, image.journal_block, &true_js);
    try r.readNames(&obs);
    r.rec.events.clearRetainingCapacity();
    r.logical[size_at] ^= 1;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.change));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a", obs.path(11, &buf));
}

test "a name given to another file as its directory grows is told, or is a gap when not all are known" {
    for ([_]bool{ true, false }) |known| for ([_]bool{ false, true }) |second| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        try image.makeFile(r.disk, 13, 41, image.root_block, "c", "two");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        if (known) try r.readNames(&obs);
        // "a" is given to inode 13, or a second name is, in a transaction root wrote: neither inode
        // changes, and the root is said to have one more block.
        const root = r.logical[image.root_block * block_size ..][0..block_size];
        if (second) try image.addEntry(r.logical, image.root_block, 13, "evil", 1) else std.mem.writeInt(u32, root[24..28], 13, .little);
        r.logical[45 * block_size ..][0..block_size].* = names_test.block(&.{});
        image.writeInodeExtents(r.logical, image.root_ino, 0x41ED, 2 * block_size, 2, &.{ .{ image.root_block, 1 }, .{ 45, 1 } }, 1);
        var j: image.Journal = .{};
        try j.commit(r.logical, r.disk, &.{ 45, image.root_block, image.inodeBlock(2) }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        // The transaction gives every block of the root: a name that is in none went, known before
        // or not.
        const went = if (second) "" else "unlink /a gen 1\n";
        const came = if (!known) "" else if (second) "link /evil gen 1\n" else "link /a gen 1\n";
        const want = try std.mem.concat(testing.allocator, u8, &.{ went, came });
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, try told(r, &obs, &out));
        if (known) try testing.expectEqual(@as(usize, 0), r.rec.gaps()) else try testing.expect(r.gapsOf(.names_unknown) > 0);
    };
}

/// A disk where directory 12, `/d`, has five blocks from 50 on, listed in block 42, and holds file
/// 13 as `a` in the first. The guest gives it a sixth block, 55.
fn leafRig() !*Rig {
    const r = try Rig.init(1000, true);
    errdefer r.deinit();
    try image.placeJournal(r.disk, true, 64, 850, 850);
    try image.makeDir(r.disk, 12, 50, image.root_ino, image.root_block, "d");
    try image.makeFile(r.disk, 13, 61, 50, "a", "one");
    for (51..55) |b| r.disk[b * block_size ..][0..block_size].* = names_test.block(&.{});
    leafOf(r.disk, 5);
    r.sync();
    return r;
}

fn leafOf(img: []u8, count: u16) void {
    var runs: [6]image.Run = undefined;
    for (&runs, 0..) |*x, i| x.* = .{ .start = 50 + i, .len = 1 };
    image.writeInodeTree(img, 12, 0x41ED, @as(u64, count) * block_size, 2, 42, runs[0..count], 1);
}

test "a directory listed in a block that has no copy, and is not in place, has every file told" {
    const r = try leafRig();
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{ .base = 64 };
    // One commit of more blocks than there is room to copy, the list of the directory's blocks last.
    leafOf(r.logical, 6);
    r.logical[55 * block_size ..][0..block_size].* = names_test.block(&.{});
    var many: [703]u64 = undefined;
    for (many[0..700], 0..) |*b, i| b.* = 200 + i;
    many[700..].* = .{ image.inodeBlock(12), 55, 42 };
    // Blocks past the journal's own.
    for (many[0..700]) |*b| b.* = if (b.* < 914) 930 + b.* % 60 else b.*;
    var set: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer set.deinit(testing.allocator);
    for (many) |b| try set.put(testing.allocator, b, {});
    try j.commit(r.logical, r.disk, set.keys(), &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The next makes a file in the block it took.
    try image.makeFile(r.logical, 15, 62, 55, "c", "x");
    r.logical[image.inodeBlock(12) * block_size + 11 * image.inode_size + 16] ^= 9;
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), 55 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/d/c", obs.path(15, &buf));
}

test "a directory whose list of blocks changed in a transaction missed is read again, and known whole then" {
    const r = try leafRig();
    defer r.deinit();
    var obs = try r.observer(.{ .journal_blocks = 8, .shadows = 2 });
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{ .base = 64 };
    // The directory takes a block, with a file in it, in a transaction of more than is kept.
    leafOf(r.logical, 6);
    r.logical[55 * block_size ..][0..block_size].* = names_test.block(&.{});
    try image.makeFile(r.logical, 14, 62, 55, "b", "x");
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), 55, 42, 950, 951, 952, 953, 954 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.table_full));
    // The next is compared with what that one gave, and makes another there.
    try image.makeFile(r.logical, 15, 63, 55, "c", "x");
    r.logical[image.inodeBlock(12) * block_size + 11 * image.inode_size + 16] ^= 9;
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), 55 }, &r.touched, testing.allocator);
    r.rec.events.clearRetainingCapacity();
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expect(!obs.names.whole(12));
    try r.readNames(&obs);
    try testing.expect(!obs.namesWait());
    var buf: [path_max]u8 = undefined;
    for ([_]u32{ 13, 14, 15 }, [_][]const u8{ "/d/a", "/d/b", "/d/c" }) |ino, path| try testing.expectEqualStrings(path, obs.path(ino, &buf));
    try testing.expect(obs.names.whole(12));
}

test "an entry past the disk's count of inodes is no name, and takes no room" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    r.disk[image.root_block * block_size ..][0..block_size].* = names_test.block(&.{ .{ .ino = 70_000, .name = "x" }, .{ .ino = 11, .name = "a", .file_type = 1 } });
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    try testing.expect(!obs.names.isDir(70_000));
    try testing.expect(obs.names.of(70_000) == null);
    try testing.expect(obs.names.of(11) != null);
}

test "a table of blocks known by the log that is full is one gap, and the log is followed again from the next superblock" {
    const r = try Rig.init(1000, true);
    defer r.deinit();
    try image.placeJournal(r.disk, true, 64, 200, 200);
    r.sync();
    var obs = try r.observer(.{ .shadows = 1, .logged = 8 });
    defer obs.deinit();
    var j: image.Journal = .{ .base = 64 };
    var blocks: [40]u64 = undefined;
    for (&blocks, 0..) |*b, i| b.* = 300 + i;
    try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.table_full));
    try testing.expect(obs.following == .lost);
    try j.checkpoint(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expect(obs.following == .whole);
}

test "the block that lists a file's, written outside the journal, is a gap, and no block is the file's then" {
    for ([_]bool{ true, false }) |whole| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        const runs = [_]image.Run{ .{ .start = 50, .len = 1 }, .{ .start = 52, .len = 1 }, .{ .start = 54, .len = 2 }, .{ .start = 57, .len = 1 }, .{ .start = 59, .len = 1 } };
        image.writeInodeTree(r.logical, 11, 0x81A4, 6 * block_size, 1, 40, &runs, 3);
        try image.addEntry(r.logical, image.root_block, 11, "big", 1);
        var j: image.Journal = .{};
        const blocks = [_]u64{ image.inodeBlock(11), 40, image.root_block };
        try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        const data: Block = @splat(1);
        r.write(&obs, 59, &data);
        try testing.expectEqual(@as(usize, 1), r.facts(.write));
        // Root writes a list of its own there: which blocks are the file's is not known any more.
        r.disk[40 * block_size + 12 + 8] ^= 1;
        if (whole) r.land(&obs, 40) else {
            // Its first sector alone.
            r.seen[40 * block_size ..][0..block_size].* = r.disk[40 * block_size ..][0..block_size].*;
            obs.written(40, r.seen[40 * block_size ..][0..512]);
        }
        try testing.expectEqual(@as(usize, 1), r.gapsOf(if (whole) .metadata_outside_journal else .partial_block));
        r.write(&obs, 59, &data);
        try testing.expectEqual(@as(usize, 1), r.facts(.write));
    }
}

test "a kernel's write over what root wrote in a block's place is said" {
    for ([_]bool{ false, true }) |torn| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        var j: image.Journal = .{};
        // When a transaction is torn, the log is worth nothing from it on. The next gives block 45.
        try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        if (torn) r.disk[(image.journal_block + j.head - 2) * block_size + 9] ^= 0xFF;
        r.feed(&obs, &.{});
        r.logical[45 * block_size] = 1;
        try j.commit(r.logical, r.disk, &.{45}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        const forged: Block = @splat('Z');
        const own = r.logical[45 * block_size ..][0..block_size];
        // Root's bytes, then the kernel's own over them: the disk changes back. Then the same again.
        for ([_]*const Block{ &forged, own, own }, 1..) |data, said| {
            r.write(&obs, 45, data);
            obs.finishLoose();
            try testing.expectEqual(said, r.rec.events.items.len);
        }
        try testing.expectEqual(@as(usize, if (torn) 0 else 2), r.rec.gaps());
    }
}

test "a copy older than a transaction missed accounts for no write in place" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .journal_blocks = 5 });
    defer obs.deinit();
    var j: image.Journal = .{};
    r.logical[45 * block_size] = 1;
    try j.commit(r.logical, r.disk, &.{45}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    const old = r.logical[45 * block_size ..][0..block_size].*;
    // A transaction of more than is kept gives it other bytes; root then writes the old ones.
    r.logical[45 * block_size] = 2;
    try j.commit(r.logical, r.disk, &.{ 45, 46, 47, 48 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, 45, &old);
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a root directory that could not be read is read again once its inode is written" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    const good = r.logical[@intCast(image.inodeBlock(root_ino) * block_size)..][0..block_size];
    // The root's inode lists no blocks a reader takes, or is no directory's.
    for ([_]usize{ 40, 0 }) |byte| {
        @memcpy(r.disk[@intCast(image.inodeBlock(root_ino) * block_size)..][0..block_size], good);
        r.disk[image.inodeBlock(root_ino) * block_size + image.inode_size + byte] ^= 0xFF;
        r.disk[image.inodeBlock(root_ino) * block_size + image.inode_size + byte + 1] ^= 0xFF;
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        try testing.expect(!obs.namesWait());
        r.write(&obs, image.inodeBlock(root_ino), good);
        try testing.expect(obs.namesWait());
        try r.readNames(&obs);
        var buf: [path_max]u8 = undefined;
        try testing.expectEqualStrings("/a", obs.path(11, &buf));
    }
}

test "after a transaction missed no name is taken from the next" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.disk[(image.journal_block + j.head - 2) * block_size + 9] ^= 0xFF;
    r.feed(&obs, &.{});
    // The log is worth nothing from the torn one on: root's next names nothing on the disk.
    try r.makeFile(11, "evil", 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expect(obs.names.of(11) == null);
}

/// A disk that calls back once a block was read, before the names' reader has it.
const Racing = struct {
    r: *Rig,
    obs: *Observer = undefined,
    at: u64,
    then: *const fn (*Racing) void,
    done: bool = false,

    fn read(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const x: *Racing = @ptrCast(@alignCast(ctx));
        try x.r.mr.reader().get(b, out);
        if (b != x.at or x.done) return;
        x.done = true;
        x.then(x);
    }
};

test "a start on a disk whose root is listed in a block of its own says nothing" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var runs: [5]image.Run = undefined;
    for (&runs, 0..) |*x, i| x.* = .{ .start = if (i == 0) image.root_block else 40 + 2 * i, .len = 1 };
    for (runs[1..]) |x| r.disk[@intCast(x.start * block_size)..][0..block_size].* = names_test.block(&.{});
    image.writeInodeTree(r.disk, root_ino, 0x41ED, 5 * block_size, 2, 60, &runs, 1);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try testing.expectEqual(@as(usize, 0), r.rec.events.items.len);
    // Nor does a transaction missed say more than its own gap.
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{image.bbitmap_block}, &r.touched, testing.allocator);
    r.feed(&obs, &.{image.journal_block + 2});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.transaction));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "the root's blocks are not taken from an inode older than the log's" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    // The log a guest left moves the root to block 44, and its old block is the data of a file.
    r.logical[44 * block_size ..][0..block_size].* = r.logical[image.root_block * block_size ..][0..block_size].*;
    image.writeInode(r.logical, root_ino, 0x41ED, block_size, 2, 44, 1, 1);
    image.writeInode(r.logical, 11, 0x81A4, 3, 1, image.root_block, 1, 11);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ 44, image.inodeBlock(root_ino) }, &r.touched, testing.allocator);
    if (image.inodeBlock(11) != image.inodeBlock(root_ino)) try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try testing.expectEqual(@as(?u32, null), obs.directoryOf(image.root_block));
    try r.readNames(&obs);
    try testing.expectEqual(@as(?u32, null), obs.directoryOf(image.root_block));
    try testing.expectEqual(@as(?u32, root_ino), obs.directoryOf(44));
}

test "past its budget a write keeps the names up, and leaves a directory it may not read to their reader" {
    const r = try leafRig();
    defer r.deinit();
    var obs = try r.observer(.{ .said = 1, .tree_reads = 0 });
    defer obs.deinit();
    try r.readNames(&obs);
    // One commit makes /z, and gives /d a block more, by the block that lists its blocks.
    try r.makeFile(15, "z", 30);
    r.logical[55 * block_size ..][0..block_size].* = names_test.block(&.{.{ .ino = 14, .name = "late", .file_type = 1 }});
    leafOf(r.logical, 6);
    r.logical[image.inodeBlock(12) * block_size + 11 * image.inode_size + 16] ^= 1;
    var j: image.Journal = .{ .base = 64 };
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block, 42, 55 }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.left_out));
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/z", obs.path(15, &buf));
    try testing.expect(obs.namesWait());
    try r.readNames(&obs);
    try testing.expectEqualStrings("/d/late", obs.path(14, &buf));
}

test "a block written as the names' reader reads it is read again" {
    const r = try leafRig();
    defer r.deinit();
    // While the list of the directory's blocks is read, root writes another in its place.
    const swap = struct {
        fn swap(x: *Racing) void {
            x.r.write(x.obs, 42, x.r.logical[42 * block_size ..][0..block_size]);
        }
    }.swap;
    r.disk[55 * block_size ..][0..block_size].* = names_test.block(&.{.{ .ino = 14, .name = "late", .file_type = 1 }});
    leafOf(r.disk, 6);
    const full = r.disk[42 * block_size ..][0..block_size].*;
    var short = full;
    std.mem.writeInt(u16, short[2..4], 5, .little);
    r.disk[42 * block_size ..][0..block_size].* = short;
    r.sync();
    r.logical[42 * block_size ..][0..block_size].* = full;
    var x: Racing = .{ .r = r, .at = 42, .then = swap };
    @memcpy(r.seen, r.disk);
    var obs = try Observer.init(testing.allocator, .{ .ctx = &x, .read = Racing.read }, .{ .ctx = r, .emit = Rig.emit }, 7, .{});
    defer obs.deinit();
    x.obs = &obs;
    try r.readNames(&obs);
    try testing.expect(x.done);
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/d/late", obs.path(14, &buf));
}

test "a copy in the log that starts as a block of the journal's own is read as the kernel reads it" {
    const r = try Rig.init(64, false);
    defer r.deinit();
    try r.makeFile(11, "a", 30);
    const blocks = [_]u64{ image.bbitmap_block, image.inodeBlock(11), image.root_block };
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &blocks, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
    // Root in the guest writes over the first copy, at position 2, a block with jbd2's magic. A log
    // without checksums is written back whole all the same.
    const copy = r.disk[(image.journal_block + 2) * block_size ..][0..block_size];
    std.mem.writeInt(u32, copy[0..4], jbd2.magic, .big);
    std.mem.writeInt(u32, copy[4..8], jbd2.block_commit, .big);
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a", obs.path(11, &buf));
}

/// Root's transaction `seq` at position `at` of a log, giving block `b` as `r.logical` has it, written
/// before the observer starts.
fn plant(r: *Rig, seq: u32, at: u32, b: u64) !void {
    var planted: image.Journal = .{ .seq = seq, .head = at, .start = 1 };
    try planted.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
    r.touched.clearRetainingCapacity();
}

test "a block of the log written as the names' reader reads it is not what the log holds" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // As the copy at position 8 is read, the kernel writes its own next transaction over it.
    const over = struct {
        fn over(y: *Racing) void {
            y.r.write(y.obs, image.journal_block + 8, &@as(Block, @splat(7)));
        }
    }.over;
    // Transaction 3, which gives block 45, waits where it will follow the kernel's second.
    r.logical[45 * block_size] = 1;
    try plant(r, 3, 7, 45);
    @memcpy(r.seen, r.disk);
    var x: Racing = .{ .r = r, .at = image.journal_block + 8, .then = over };
    var obs = try Observer.init(testing.allocator, .{ .ctx = &x, .read = Racing.read }, .{ .ctx = r, .emit = Rig.emit }, 7, .{});
    defer obs.deinit();
    x.obs = &obs;
    var j: image.Journal = .{};
    for (0..2) |_| try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    lookUpAgain(r, &obs);
    try r.readNames(&obs);
    try testing.expect(x.done);
    r.rec.events.clearRetainingCapacity();
    // The bytes written over it are not block 45's: in its place, they are a write of it.
    r.write(&obs, 45, &@as(Block, @splat(7)));
    try testing.expectEqual(@as(usize, 1), r.rec.events.items.len);
}

test "a transaction that waits where the log goes on is a gap once the one before it commits" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // It gives block 45 the moment transaction 1 commits: the log is worth both from then on.
    r.logical[45 * block_size] = 1;
    try plant(r, 2, 4, 45);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
}

test "a transaction completed while the log is looked up is a gap at once" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    // All of transaction 2 but its first block waits where the log goes on.
    r.logical[45 * block_size] = 1;
    try plant(r, 2, 4, 45);
    const first = r.disk[(image.journal_block + 4) * block_size ..][0..block_size].*;
    @memset(r.disk[(image.journal_block + 4) * block_size ..][0..block_size], 0);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    // Root has the log looked up, by a block of no transaction due, and then writes that first one.
    var odd = first;
    std.mem.writeInt(u32, odd[8..12], 9, .big);
    r.write(&obs, image.journal_block + 14, &odd);
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    r.write(&obs, image.journal_block + 4, &first);
    try testing.expectEqual(@as(usize, 2), r.rec.gaps());
}

test "a block of the log that landed before it was looked up, and is told after, is said" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // Root moves the superblock and moves it back: the log is looked up, with no commit known in it.
    const js = r.disk[image.journal_block * block_size ..][0..block_size].*;
    var other = js;
    std.mem.writeInt(u32, other[0x1C..0x20], 9, .big);
    image.sealJournal(&other);
    r.write(&obs, image.journal_block, &other);
    r.write(&obs, image.journal_block, &js);
    // It writes over the transaction's first block. The disk is read once that landed, and the
    // observer told of it then: the log ended there already.
    const none_of_it: Block = @splat(7);
    const at = image.journal_block + 1;
    r.seen[at * block_size ..][0..block_size].* = none_of_it;
    try r.readNames(&obs);
    r.rec.events.clearRetainingCapacity();
    obs.written(at, &none_of_it);
    r.write(&obs, image.journal_block, &js);
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
}

test "a gap of the log names the next transaction at the latest, whatever the guest numbers its own" {
    for ([_]u32{ 1, 3, 4_000_000_000 }, [_]u32{ 1, 3, 3 }) |seq, named| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        var j: image.Journal = .{};
        for (0..2) |_| try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        var far = r.disk[(image.journal_block + 6) * block_size ..][0..block_size].*;
        // The second time the log is looked up.
        for ([_]GapReason{ .replayed_transaction, .resync }) |reason| {
            r.rec.events.clearRetainingCapacity();
            std.mem.writeInt(u32, far[8..12], seq, .big);
            r.write(&obs, image.journal_block + 6, &far);
            for (r.rec.events.items) |e| switch (e) {
                .gap => |g| {
                    try testing.expectEqual(reason, g.reason);
                    try testing.expectEqual(named, g.commit);
                    break;
                },
                .fact, .commit => {},
            } else return error.TestUnexpectedResult;
        }
    }
}

test "a false commit block makes the log no shorter" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    for (0..2) |_| try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // Root writes one of its own at position 3, where the first transaction's is.
    var low = r.disk[(image.journal_block + 3) * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, low[8..12], 0, .big);
    r.write(&obs, image.journal_block + 3, &low);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
    // The copy the second one gives, at position 5, is still what the log keeps.
    r.write(&obs, image.journal_block + 5, &@as(Block, @splat(7)));
    try testing.expectEqual(@as(usize, 2), r.gapsOf(.replayed_transaction));
}

test "after a transaction of the log is broken, what the kernel commits next is told" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    for (0..3) |_| try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The second of three starts at position 4: the log on the disk ends there, and the kernel goes
    // on after the third.
    r.write(&obs, image.journal_block + 4, &@as(Block, @splat(7)));
    try r.readNames(&obs);
    r.rec.events.clearRetainingCapacity();
    for ([_]usize{ 0, 1 }) |told_now| {
        r.logical[image.inodeBlock(11) * block_size + 10 * image.inode_size] ^= 1;
        try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(told_now, r.facts(.change));
        try testing.expectEqual(told_now == 0, r.rec.gaps() > 0);
        // Its superblock says where the log is.
        try j.checkpoint(r.logical, r.disk, &.{ 46, image.inodeBlock(11) }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try r.readNames(&obs);
        r.rec.events.clearRetainingCapacity();
    }
}

/// The path said of each fact, as the record says it while the fact is given.
const PathSink = struct {
    obs: ?*Observer = null,
    text: std.ArrayList(u8) = .empty,

    fn emit(ctx: *anyopaque, e: Event) void {
        const self: *PathSink = @ptrCast(@alignCast(ctx));
        const obs = self.obs orelse return;
        switch (e) {
            .fact => |f| {
                const file = f.fact.file orelse return;
                var buf: [path_max]u8 = undefined;
                self.text.print(testing.allocator, "{s} ", .{@tagName(f.fact.op)}) catch return;
                if (f.fact.entry) |entry| {
                    const dir = obs.path(@intCast(entry.parent), &buf);
                    self.text.print(testing.allocator, "{s}{s}{s}\n", .{ dir, if (std.mem.endsWith(u8, dir, "/")) "" else "/", entry.name.slice() }) catch return;
                } else self.text.print(testing.allocator, "{s}\n", .{obs.path(@intCast(file.ino), &buf)}) catch return;
            },
            .gap, .commit => {},
        }
    }

    fn sink(self: *PathSink) Sink {
        return .{ .ctx = self, .emit = emit };
    }
};

test "a file made and written in one transaction is named in every fact of it, whatever the order of its blocks" {
    const gpa = testing.allocator;
    const r = try Rig.init(64, true);
    defer r.deinit();
    var said: PathSink = .{};
    defer said.text.deinit(gpa);
    var obs = try Observer.init(gpa, r.mr.reader(), said.sink(), 7, .{});
    defer obs.deinit();
    said.obs = &obs;
    try r.readNames(&obs);
    // /d/e/f: two directories and a file with its data, all made in one transaction whose
    // directory blocks come deepest first.
    try image.makeDir(r.logical, 11, 40, image.root_ino, image.root_block, "d");
    try image.makeDir(r.logical, 12, 41, 11, 40, "e");
    try image.makeFile(r.logical, 13, 30, 41, "f", "text");
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), 41, 40, image.root_block }, &r.touched, gpa);
    r.feed(&obs, &.{});
    try testing.expect(std.mem.indexOf(u8, said.text.items, "create /d/e/f\n") != null);
    try testing.expect(std.mem.indexOf(u8, said.text.items, "change /d/e/f\n") != null);
    try testing.expectEqualStrings("", if (std.mem.indexOf(u8, said.text.items, "<orphan")) |i| said.text.items[i..] else "");
}

test "a directory and a file the disk held before the observer started are named from the disk" {
    const gpa = testing.allocator;
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 11, 40, image.root_ino, image.root_block, "etc");
    try image.makeDir(r.disk, 12, 41, 11, 40, "app");
    try image.makeFile(r.disk, 13, 30, 41, "conf", "one");
    r.sync();
    @memcpy(r.seen, r.disk);
    var said: PathSink = .{};
    defer said.text.deinit(gpa);
    var obs = try Observer.init(gpa, r.mr.reader(), said.sink(), 7, .{});
    defer obs.deinit();
    said.obs = &obs;
    try r.readNames(&obs);
    // The file already there changes, and a new one is made beside it.
    image.writeInode(r.logical, 13, 0x8180, 9, 1, 30, 1, 1);
    try image.makeFile(r.logical, 14, 31, 41, "new", "two");
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(13), 41 }, &r.touched, gpa);
    r.feed(&obs, &.{});
    try testing.expect(std.mem.indexOf(u8, said.text.items, "change /etc/app/conf\n") != null);
    try testing.expect(std.mem.indexOf(u8, said.text.items, "create /etc/app/new\n") != null);
    try testing.expectEqual(null, std.mem.indexOf(u8, said.text.items, "<orphan"));
}

test "a file past the names kept is still named, and one with no name left is an orphan" {
    const gpa = testing.allocator;
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .names = .{ .names = 2 } });
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    var names: [5][2]u8 = undefined;
    for (&names, 0..) |*n, i| {
        n.* = .{ 'f', '0' + @as(u8, @intCast(i)) };
        try r.makeFile(@intCast(11 + i), n, 30 + i);
    }
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, gpa);
    r.feed(&obs, &.{});
    var buf: [path_max]u8 = undefined;
    for (&names, 0..) |n, i| {
        var want: [3]u8 = .{ '/', n[0], n[1] };
        try testing.expectEqualStrings(&want, obs.path(@intCast(11 + i), &buf));
    }
    // An inode no directory names: open after its last name went.
    image.writeInode(r.logical, 16, 0x8180, 3, 0, 35, 1, 1);
    image.setInodeUsed(r.logical, 16, true);
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(16)}, &r.touched, gpa);
    r.feed(&obs, &.{});
    try testing.expectEqualStrings("<orphan 16>", obs.path(16, &buf));
}

test "a file's name is the one its directory holds now, kept or not: a rename and a removal are never said by the name before" {
    const gpa = testing.allocator;
    for ([_]names_mod.Limits{ .{}, .{ .names = 2 } }) |limits| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeDir(r.disk, 11, 40, image.root_ino, image.root_block, "a");
        try image.makeFile(r.disk, 13, 30, 40, "old", "x");
        try image.makeFile(r.disk, 14, 31, 40, "beside", "y");
        r.sync();
        var obs = try r.observer(.{ .names = limits });
        defer obs.deinit();
        try r.readNames(&obs);
        try testing.expectEqual(limits.names == 2, obs.names.left_out);
        var buf: [path_max]u8 = undefined;
        try testing.expectEqualStrings("/a/old", obs.path(13, &buf));
        var j: image.Journal = .{};
        // Moved to the root under another name.
        image.removeEntry(r.logical, 40, "old");
        try image.addEntry(r.logical, image.root_block, 13, "moved", 1);
        image.writeInode(r.logical, image.root_ino, 0x41ED, block_size, 3, image.root_block, 1, 9);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(image.root_ino), 40, image.root_block }, &r.touched, gpa);
        r.feed(&obs, &.{});
        try testing.expectEqualStrings("/moved", obs.path(13, &buf));
        try testing.expectEqualStrings("/a/beside", obs.path(14, &buf));
        image.removeEntry(r.logical, image.root_block, "moved");
        try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, gpa);
        r.feed(&obs, &.{});
        try testing.expectEqualStrings("<orphan 13>", obs.path(13, &buf));
    }
}

test "known runs never overlap, a newer claim takes the blocks, and the oldest file goes first" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .owners = 3 });
    defer obs.deinit();
    const k = &obs.owners;
    try testing.expect(k.add(&obs, 1, 20, 1, &.{ .{ .lblk = 0, .pblk = 100, .len = 10 }, .{ .lblk = 10, .pblk = 200, .len = 5 } }, &.{}));
    try testing.expectEqual(@as(u32, 20), k.lookup(204).?.ino);
    try testing.expect(k.lookup(205) == null);
    // File 21 takes 105..110 from file 20, which keeps 200..205.
    try testing.expect(k.add(&obs, 1, 21, 1, &.{.{ .lblk = 0, .pblk = 105, .len = 5 }}, &.{}));
    try testing.expectEqual(@as(u32, 21), k.lookup(107).?.ino);
    try testing.expect(k.lookup(100) == null);
    try testing.expectEqual(@as(u32, 20), k.lookup(200).?.ino);
    // File 20 was used last: file 21 is the one forgotten for 22's two runs, and said.
    const gaps = r.rec.gaps();
    try testing.expect(k.add(&obs, 1, 22, 1, &.{ .{ .lblk = 0, .pblk = 300, .len = 1 }, .{ .lblk = 1, .pblk = 400, .len = 1 } }, &.{}));
    try testing.expectEqual(gaps + 1, r.rec.gaps());
    try testing.expect(k.lookup(107) == null);
    try testing.expectEqual(@as(u32, 20), k.lookup(204).?.ino);
    // More runs than the table holds is refused, and nothing leaks.
    try testing.expect(!k.add(&obs, 1, 23, 1, &.{ .{ .lblk = 0, .pblk = 1, .len = 1 }, .{ .lblk = 1, .pblk = 3, .len = 1 }, .{ .lblk = 2, .pblk = 5, .len = 1 }, .{ .lblk = 3, .pblk = 7, .len = 1 } }, &.{}));
    k.forget(20);
    k.forget(22);
    try testing.expectEqual(@as(usize, 3), k.run_free.items.len);
    try testing.expectEqual(@as(usize, 3), k.file_free.items.len);
    try testing.expectEqual(@as(usize, 0), k.count);
}

test {
    _ = @import("observer_fuzz_test.zig");
    _ = @import("names_guest_test.zig");
    _ = @import("journal_root_test.zig");
    _ = @import("observer_budget_test.zig");
}

test "an in-place write that differs from the committed copy is a gap, and the copy stays" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try r.makeFile(11, "a", 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // Root inside writes the directory block in place with a name no commit holds.
    var forged = r.logical[image.root_block * block_size ..][0..block_size].*;
    try image.addEntry(&forged, 0, 12, "forged", 1);
    @memcpy(r.disk[image.root_block * block_size ..][0..block_size], &forged);
    r.write(&obs, image.root_block, &forged);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    // The next commit is read against the committed copy: one name made, none removed.
    r.rec.events.clearRetainingCapacity();
    try r.makeFile(13, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(13), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.facts(.unlink));
}

test "a change says what of its inode the line does not: a read, a freeing, an owner, an attribute" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try r.makeFile(11, "a", 30);
    @memcpy(r.disk, r.logical);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    const inode = r.logical[image.itable_block * block_size + 10 * image.inode_size ..][0..image.inode_size];
    // Each case sets bytes of the inode, one commit after the other.
    const cases = [_]struct { set: []const [2]usize, want: types.Beside }{
        .{ .set = &.{ .{ 141, 1 }, .{ 12, 1 }, .{ 36, 1 } }, .want = .{ .accessed = true } },
        // Only the change time moved: something changed that is said nowhere in the inode.
        .{ .set = &.{.{ 12, 2 }}, .want = .{} },
        .{ .set = &.{.{ 137, 1 }}, .want = .{ .time = true } },
        .{ .set = &.{ .{ 2, 5 }, .{ 9, 1 } }, .want = .{ .owner = true } },
        .{ .set = &.{.{ 122, 5 }}, .want = .{ .owner = true } },
        // The immutable flag, one ext4 sets itself, an attribute in the inode, one in a block.
        .{ .set = &.{.{ 32, 0x10 }}, .want = .{ .attributes = true } },
        .{ .set = &.{.{ 33, 0x10 }}, .want = .{} },
        .{ .set = &.{.{ 200, 7 }}, .want = .{ .attributes = true } },
        .{ .set = &.{.{ 104, 40 }}, .want = .{ .attributes = true } },
        // With a block of attributes, a time of access beside a change time hides none of them.
        .{ .set = &.{ .{ 8, 2 }, .{ 12, 3 } }, .want = .{} },
        // Cut with a name left, then with none and a new time: a program's. With none and no new
        // time the kernel frees it, and so it is once it has a time of deletion.
        .{ .set = &.{.{ 4, 0 }}, .want = .{} },
        .{ .set = &.{ .{ 4, 9 }, .{ 26, 0 } }, .want = .{} },
        .{ .set = &.{ .{ 4, 0 }, .{ 136, 9 } }, .want = .{ .time = true } },
        .{ .set = &.{.{ 4, 9 }}, .want = .{} },
        .{ .set = &.{.{ 4, 0 }}, .want = .{ .freed = true } },
        .{ .set = &.{.{ 20, 1 }}, .want = .{ .freed = true } },
    };
    for (cases, 0..) |c, i| {
        r.rec.events.clearRetainingCapacity();
        for (c.set) |x| inode[x[0]] = @intCast(x[1]);
        try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        // Written in place, it leaves the log room for the next.
        try j.checkpoint(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        errdefer std.debug.print("case {d}\n", .{i});
        const f = r.rec.find(.change) orelse return error.NoFact;
        try testing.expectEqual(c.want, f.beside);
    }
}

test "an attribute rewritten in a block of its own is said with the inode it is of" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    const own = 45;
    try r.makeFile(11, "a", 30);
    const inode = r.logical[image.itable_block * block_size + 10 * image.inode_size ..][0..image.inode_size];
    inode[104] = own;
    const block = r.logical[own * block_size ..][0..block_size];
    std.mem.writeInt(u32, block[0..4], 0xEA020000, .little);
    std.mem.writeInt(u32, block[4..8], 1, .little);
    @memcpy(r.disk, r.logical);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    // Bytes set in the inode and in the block, one commit after the other.
    const cases = [_]struct { inode: []const [2]usize, block: []const [2]usize, want: types.Beside }{
        // Its value, alone; then beside a write, and beside a read.
        .{ .inode = &.{.{ 12, 1 }}, .block = &.{.{ 4000, 1 }}, .want = .{ .attributes = true } },
        .{ .inode = &.{ .{ 12, 2 }, .{ 16, 2 } }, .block = &.{.{ 4000, 2 }}, .want = .{ .attributes = true, .time = true } },
        // Another file came to share the block: how many do, and the checksum. Then nothing of it.
        .{ .inode = &.{ .{ 12, 4 }, .{ 16, 4 } }, .block = &.{ .{ 4, 2 }, .{ 16, 9 } }, .want = .{ .time = true } },
        .{ .inode = &.{ .{ 12, 5 }, .{ 16, 5 } }, .block = &.{}, .want = .{ .time = true } },
    };
    for (cases, 0..) |c, i| {
        r.rec.events.clearRetainingCapacity();
        for (c.inode) |x| inode[x[0]] = @intCast(x[1]);
        for (c.block) |x| block[x[0]] = @intCast(x[1]);
        const both = [_]u64{ image.inodeBlock(11), own };
        const blocks: []const u64 = if (c.block.len > 0) &both else both[0..1];
        try j.commit(r.logical, r.disk, blocks, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, blocks, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        errdefer std.debug.print("case {d}\n", .{i});
        const f = r.rec.find(.change) orelse return error.NoFact;
        try testing.expectEqual(c.want, f.beside);
    }
}

test "each transaction that frees a file whose extents stand in blocks of their own says that it is freed" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    const leaf = 45;
    var runs: [6]image.Run = undefined;
    for (&runs, 0..) |*x, i| x.* = .{ .start = 30 + 2 * i, .len = 1 };
    try r.makeFile(11, "a", 30);
    image.writeInodeTree(r.logical, 11, 0x81A4, 6 * block_size, 1, leaf, &runs, 1);
    const inode = r.logical[image.itable_block * block_size + 10 * image.inode_size ..][0..image.inode_size];
    const held = struct {
        /// The count of 512-byte sectors, those of the leaf with those of the runs.
        fn set(b: []u8, blocks: u32) void {
            std.mem.writeInt(u32, b[28..32], blocks * 8, .little);
        }
    };
    held.set(inode, 7);
    @memcpy(r.disk, r.logical);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    // Removed, and cut from its end: the first extents go; then more, all of the same leaf, whose
    // inode only counts fewer blocks; then the last, with a time of deletion.
    for ([_]struct { left: u32, done: bool }{ .{ .left = 4, .done = false }, .{ .left = 1, .done = false }, .{ .left = 0, .done = true } }, 0..) |step, i| {
        if (i == 0) image.removeEntry(r.logical, image.root_block, "a");
        image.writeInodeTree(r.logical, 11, 0x81A4, 0, 0, leaf, if (step.done) runs[0..1] else runs[0..step.left], 1);
        held.set(inode, if (step.done) 0 else step.left + 1);
        if (step.done) {
            @memset(inode[40..100], 0);
            inode[20] = 9;
        }
        r.rec.events.clearRetainingCapacity();
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), leaf, image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), leaf, image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        errdefer std.debug.print("transaction {d}\n", .{i + 1});
        var said: u32 = 0;
        for (r.rec.events.items) |e| switch (e) {
            .fact => |f| if (f.fact.op == .change and f.fact.file != null and f.fact.file.?.ino == 11) {
                try testing.expect(f.fact.beside.freed);
                said += 1;
            },
            .gap, .commit => {},
        };
        try testing.expect(said > 0);
    }
}

test "an inode taken into use and freed within one transaction is said not to have been in use before it" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    try r.makeFile(11, "a", 30);
    @memcpy(r.disk, r.logical);
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    const at = image.itable_block * block_size;
    const file = r.logical[at + 10 * image.inode_size ..][0..image.inode_size];
    const slot = r.logical[at + 11 * image.inode_size ..][0..image.inode_size];
    // The mode, times and generation of a file made in it, and a time of deletion.
    for ([_][2]usize{ .{ 0, 0xA4 }, .{ 1, 0x81 }, .{ 16, 7 }, .{ 20, 5 }, .{ 100, 3 } }) |x| slot[x[0]] = @intCast(x[1]);
    // The file beside it loses its name and is freed.
    for ([_][2]usize{ .{ 26, 0 }, .{ 4, 0 }, .{ 20, 5 } }) |x| file[x[0]] = @intCast(x[1]);
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(12)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var seen: u32 = 0;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| {
            if (f.fact.op != .change or !f.fact.metadata) continue;
            seen += 1;
            try testing.expect(f.fact.beside.freed);
            try testing.expectEqual(f.fact.file.?.ino == 12, f.fact.beside.unused);
        },
        .gap, .commit => {},
    };
    try testing.expectEqual(@as(u32, 2), seen);
    try j.checkpoint(r.logical, r.disk, &.{image.inodeBlock(12)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The slot is given again and freed again: another file, which was not there before either.
    r.rec.events.clearRetainingCapacity();
    slot[100] = 4;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(12)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    const f = r.rec.find(.change) orelse return error.NoFact;
    try testing.expect(f.beside.freed and f.beside.unused and f.file.?.gen == 4);
}

test "an inode's change, that of its blocks and its making say how many names it has, and a directory's one" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try r.makeFile(11, "a", 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(?u16, 1), (r.rec.find(.create) orelse return error.NoFact).links);
    // The change of its blocks is told apart from the making, and can be all that is left of the two.
    var blocks: u32 = 0;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| if (f.fact.what.blocks and f.fact.file.?.ino == 11) {
            blocks += 1;
            try testing.expectEqual(@as(?u16, 1), f.fact.links);
        },
        .gap, .commit => {},
    };
    try testing.expect(blocks > 0);
    try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // A second name of it, and three directories made in the root.
    r.rec.events.clearRetainingCapacity();
    const at = image.itable_block * block_size;
    r.logical[at + 10 * image.inode_size + 26] = 2;
    r.logical[at + 1 * image.inode_size + 26] = 5;
    try j.commit(r.logical, r.disk, &.{image.inodeBlock(11)}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var seen: u32 = 0;
    for (r.rec.events.items) |e| switch (e) {
        .fact => |f| if (f.fact.op == .change) {
            seen += 1;
            try testing.expectEqual(@as(?u16, if (f.fact.file.?.ino == 2) 1 else 2), f.fact.links);
        },
        .gap, .commit => {},
    };
    try testing.expectEqual(@as(u32, 2), seen);
}

test "a journal superblock written while a transaction is in flight keeps its blocks" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    try r.makeFile(11, "a", 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The next transaction's blocks land, then the superblock again, as the kernel writes it while
    // a commit is on its way, then the commit block.
    try r.makeFile(12, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    const commit_block = r.touched.items[r.touched.items.len - 1];
    r.feed(&obs, &.{commit_block});
    r.land(&obs, image.journal_block);
    r.land(&obs, commit_block);
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a journal superblock that names the transaction being committed, some of it landed, is no gap" {
    // `jbd2_journal_get_log_tail()` gives the committing transaction once no older one waits to be
    // written in place, and a checkpoint for room calls it while the commit goes on.
    for (0..4) |landed| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        r.logical[46 * block_size] = 1;
        try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.write(&obs, 46, r.logical[46 * block_size ..][0..block_size]);
        const start = j.head;
        const seq = j.seq;
        try r.makeFile(11, "a", 40);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        try testing.expectEqual(@as(usize, 4), r.touched.items.len);
        for (r.touched.items[0..landed]) |b| r.land(&obs, b);
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], start, .big);
        image.sealJournal(&js);
        r.write(&obs, image.journal_block, &js);
        for (r.touched.items[landed..]) |b| r.land(&obs, b);
        r.touched.clearRetainingCapacity();
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        try testing.expectEqual(@as(usize, 1), r.facts(.create));
        // What the log gives now is that transaction and no other.
        try r.makeFile(12, "b", 41);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        try testing.expectEqual(@as(usize, 2), r.facts(.create));
    }
}

test "a log followed again from where the last commit ended is known, as it holds nothing" {
    // What landed of the next transaction as the superblock names it.
    for (0..4) |landed| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        for ([_]u64{ 46, 47 }) |b| {
            r.logical[b * block_size] = 1;
            try j.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
            if (b == 47) break;
            // A superblock that is not taken: the next commit is said by its number alone.
            var bad = r.disk[image.journal_block * block_size ..][0..block_size].*;
            bad[0x30] ^= 1;
            r.write(&obs, image.journal_block, &bad);
            r.disk[image.journal_block * block_size + 0x30] ^= 1;
        }
        try testing.expect(obs.isLost());
        for ([_]u64{ 46, 47 }) |b| r.write(&obs, b, r.logical[b * block_size ..][0..block_size]);
        const start = j.head;
        const seq = j.seq;
        try r.makeFile(11, "a", 40);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
        try testing.expectEqual(@as(usize, 4), r.touched.items.len);
        for (r.touched.items[0..landed]) |b| r.land(&obs, b);
        var js = r.disk[image.journal_block * block_size ..][0..block_size].*;
        std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, js[0x1C..0x20], start, .big);
        image.sealJournal(&js);
        r.write(&obs, image.journal_block, &js);
        try r.readNames(&obs);
        try testing.expect(obs.known());
        for (r.touched.items[landed..]) |b| r.land(&obs, b);
        r.touched.clearRetainingCapacity();
        // Most of that one landed before: the log is looked up for it beside the writes.
        try r.readNames(&obs);
        try testing.expect(obs.known());
        // What the kernel commits next is told.
        r.rec.events.clearRetainingCapacity();
        try r.makeFile(12, "b", 41);
        try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        try testing.expectEqual(@as(usize, 1), r.facts(.create));
    }
}

test "an observer that does not start says nothing: whoever starts it says that the disk is not read" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    // A journal nobody can read, which is said by an observer that starts.
    @memset(disk[image.journal_block * block_size ..][0..block_size], 0);
    var mr: MemReader = .{ .img = disk };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var failed: usize = 0;
    while (true) : (failed += 1) {
        rec.events.clearRetainingCapacity();
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = failed });
        var obs = Observer.init(failing.allocator(), mr.reader(), rec.sink(), 7, .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), rec.events.items.len);
            continue;
        };
        obs.deinit();
        break;
    }
    try testing.expect(failed > 0);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
    try testing.expectEqual(GapReason.journal, rec.events.items[0].gap.reason);
}

test "a journal superblock that moves the next sequence of a fresh log is a gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var jsb = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, jsb[0x18..0x1C], 500, .big);
    image.sealJournal(&jsb);
    r.write(&obs, image.journal_block, &jsb);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
}

test "every transaction applied is said as a commit, one that changed nothing the observer says too" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const seen = try gpa.dupe(u8, disk);
    defer gpa.free(seen);
    var mr: MemReader = .{ .img = seen };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    // The root directory journaled as it already is: no name added or removed.
    try j.commit(logical, disk, &.{image.root_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    var facts: usize = 0;
    var commits: usize = 0;
    var seq: ?types.Tid = null;
    for (rec.events.items) |e| switch (e) {
        .fact => facts += 1,
        .gap => {},
        .commit => |t| {
            commits += 1;
            seq = t;
        },
    };
    try testing.expectEqual(@as(usize, 0), facts);
    try testing.expectEqual(@as(usize, 1), commits);
    try testing.expectEqual(@as(usize, 0), rec.gaps());
    // A second transaction, with a change: its facts come before its commit.
    rec.events.clearRetainingCapacity();
    image.setBlockUsed(logical, 40, true);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    const items = rec.events.items;
    try testing.expect(items.len >= 2);
    switch (items[items.len - 1]) {
        .commit => |t| try testing.expectEqual((seq orelse return error.TestUnexpectedResult) +% 1, t),
        .fact, .gap => return error.TestUnexpectedResult,
    }
}

test "a superblock that jumps past transactions not seen names the first of them in its gap" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    const seen = try gpa.dupe(u8, disk);
    defer gpa.free(seen);
    var mr: MemReader = .{ .img = seen };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try Observer.init(gpa, mr.reader(), rec.sink(), 7, .{});
    defer obs.deinit();
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    image.setBlockUsed(logical, 40, true);
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    const expected = obs.next.seq;
    // Two transactions commit and are written in place unseen: the superblock says the log is
    // empty from two sequences on.
    rec.events.clearRetainingCapacity();
    touched.clearRetainingCapacity();
    j.seq = expected + 2;
    try j.checkpoint(logical, disk, &.{}, &touched, gpa);
    for (touched.items) |b| land(&obs, seen, disk, b);
    var gap_commit: ?types.Tid = null;
    for (rec.events.items) |e| switch (e) {
        .gap => |g| gap_commit = g.commit,
        .fact, .commit => {},
    };
    try testing.expectEqual(@as(?types.Tid, expected), gap_commit);
    try testing.expectEqual(expected + 2, obs.next.seq);
}

/// A disk as Ubuntu 26.04's mke2fs makes it: metadata checksums and an orphan file.
fn ubuntuRig() !*Rig {
    const r = try Rig.init(64, true);
    const sb = r.disk[1024..2048];
    std.mem.writeInt(u32, sb[0x5C..0x60], ext4.le32(sb, 0x5C) | ext4.compat_orphan_file, .little);
    std.mem.writeInt(u32, sb[0x280..0x284], 12, .little);
    image.sealChecksums(r.disk);
    r.sync();
    return r;
}

test "the kernel's write of the superblock at mount is no gap, and one that changes the geometry or the boot sector is" {
    const Change = enum {
        none,
        runtime,
        blocks_count,
        journal_inum,
        boot_sector,
        inode_size,
        uuid,
        checksum_seed,
        bad_checksum,
        orphan_file_inum,
        compat,
        incompat_other,
        mkfs_time_hi,
        overhead,
        tail_first,
        tail_last,
    };
    for (std.enums.values(Change)) |change| {
        const r = try ubuntuRig();
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        // `ext4_commit_super()` at mount: times, the mount count, the state, recovery and the
        // orphan file in use, the bytes written, and the checksum, written in place outside the
        // journal.
        var b0 = r.disk[0..block_size].*;
        const sb = b0[1024..2048];
        std.mem.writeInt(u32, sb[0x2C..0x30], 1_800_000_000, .little);
        std.mem.writeInt(u32, sb[0x30..0x34], 1_800_000_001, .little);
        std.mem.writeInt(u16, sb[0x34..0x36], 7, .little);
        std.mem.writeInt(u16, sb[0x3A..0x3C], 0, .little);
        std.mem.writeInt(u32, sb[0x60..0x64], ext4.le32(sb, 0x60) | ext4.incompat_recover, .little);
        std.mem.writeInt(u32, sb[0x64..0x68], ext4.le32(sb, 0x64) | ext4.ro_orphan_present, .little);
        std.mem.writeInt(u64, sb[0x178..0x180], 12345, .little);
        switch (change) {
            .none, .bad_checksum => {},
            // What a running kernel writes too: free counts, the last mount point, the last
            // orphan, an error's record, and the times' high bytes.
            .runtime => {
                std.mem.writeInt(u32, sb[0x0C..0x10], 17, .little);
                std.mem.writeInt(u32, sb[0x10..0x14], 18, .little);
                @memcpy(sb[0x88..][0..1], "/");
                std.mem.writeInt(u32, sb[0xE8..0xEC], 13, .little);
                std.mem.writeInt(u32, sb[0x194..0x198], 1, .little);
                @memcpy(sb[0x1A8..][0..15], "ext4_find_entry");
                sb[0x274] = 1;
                sb[0x275] = 1;
                sb[0x27B] = 5;
            },
            .blocks_count => std.mem.writeInt(u32, sb[4..8], ext4.le32(sb, 4) + 1, .little),
            .journal_inum => std.mem.writeInt(u32, sb[0xE0..0xE4], 9, .little),
            .boot_sector => b0[100] ^= 0xFF,
            .inode_size => std.mem.writeInt(u16, sb[88..90], 128, .little),
            .uuid => sb[0x68] ^= 1,
            .checksum_seed => std.mem.writeInt(u32, sb[0x270..0x274], 0xdead_beef, .little),
            .orphan_file_inum => std.mem.writeInt(u32, sb[0x280..0x284], 13, .little),
            .compat => std.mem.writeInt(u32, sb[0x5C..0x60], ext4.le32(sb, 0x5C) | 0x8, .little),
            .incompat_other => std.mem.writeInt(u32, sb[0x60..0x64], ext4.le32(sb, 0x60) | ext4.incompat_csum_seed, .little),
            .mkfs_time_hi => sb[0x276] = 1,
            // `ext4_update_overhead()` at mount.
            .overhead => std.mem.writeInt(u32, sb[0x248..0x24C], 77, .little),
            // The rest of block 0, past the superblock.
            .tail_first => b0[2048] ^= 1,
            .tail_last => b0[4095] ^= 1,
        }
        if (change != .bad_checksum) meta_csum.sealSuper(sb);
        r.write(&obs, 0, &b0);
        const want: usize = switch (change) {
            .none, .runtime, .overhead => 0,
            else => 1,
        };
        if (r.gapsOf(.metadata_outside_journal) != want) {
            std.debug.print("change {t}\n", .{change});
            return error.TestUnexpectedResult;
        }
    }
}

test "a name of 200 bytes is said whole, with no gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    const long: [200]u8 = @splat('n');
    try r.makeFile(11, &long, 30);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 0), r.gapsOf(.name_too_long));
    const f = r.rec.find(.create) orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u8, &long, f.entry.?.name.slice());
}

test "B1: contiguous data=ordered write larger than 1 MiB coalesces into one fact" {
    const blocks = 400;
    const r = try Rig.init(blocks, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    // Create file 11 owning 300 contiguous blocks starting at block 40 (>1 MiB).
    image.writeInodeExtents(r.logical, 11, 0x81A4, 300 * block_size, 1, &.{.{ 40, 300 }}, 5);
    image.setInodeUsed(r.logical, 11, true);
    for (40..340) |b| image.setBlockUsed(r.logical, b, true);
    try image.addEntry(r.logical, image.root_block, 11, "big.bin", 1);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    r.rec.events.clearRetainingCapacity();

    const payload = try testing.allocator.alloc(u8, 300 * block_size);
    defer testing.allocator.free(payload);
    @memset(payload, 0xAB);
    obs.written(40, payload);

    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    try testing.expectEqual(@as(usize, 1), r.facts(.write));
    const w = r.rec.find(.write) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u8, 1), w.range_count);
    try testing.expectEqual(@as(u64, 40), w.ranges[0].start);
    try testing.expectEqual(@as(u64, 300), w.ranges[0].len);
}

/// A block of the journal's own of transaction `seq`, sealed: of kind `kind`, `words` from byte 12 on.
fn ownBlock(sup: *const jbd2.Super, kind: u32, seq: u32, words: []const u32) Block {
    var b: Block = @splat(0);
    std.mem.writeInt(u32, b[0..4], jbd2.magic, .big);
    std.mem.writeInt(u32, b[4..8], kind, .big);
    std.mem.writeInt(u32, b[8..12], seq, .big);
    for (words, 0..) |w, i| std.mem.writeInt(u32, b[12 + 4 * i ..][0..4], w, .big);
    sup.seal(kind, &b);
    return b;
}

/// A revoke block of nothing.
fn revokeOf(sup: *const jbd2.Super, seq: u32) Block {
    return ownBlock(sup, jbd2.block_revoke, seq, &.{16});
}

fn commitOf(sup: *const jbd2.Super, seq: u32) Block {
    return ownBlock(sup, jbd2.block_commit, seq, &.{});
}

/// Root has the log looked up again: the journal's superblock names a transaction nobody saw, then what
/// it named.
fn lookUpAgain(r: *Rig, obs: *Observer) void {
    const jb = image.journal_block;
    const now = r.disk[jb * block_size ..][0..block_size].*;
    r.write(obs, jb, &logFrom(r, jb, ext4.be32(&now, 0x18) + 50, 1));
    r.write(obs, jb, &now);
}

/// A descriptor of `n` blocks: the first is `b` with the bytes `data`, each other block 47.
fn descriptorOf(sup: *const jbd2.Super, seq: u32, n: usize, b: u64, data: *const Block) Block {
    var words: [4 * 255]u32 = @splat(0);
    const per: usize = if (sup.csum_v3) 4 else 2;
    for (0..n) |i| {
        const flags: u32 = jbd2.flag_same_uuid | @as(u32, if (i + 1 == n) jbd2.flag_last else 0);
        words[per * i] = if (i == 0) @intCast(b) else 47;
        words[per * i + 1] = flags;
        if (sup.csum_v3) words[per * i + 3] = sup.dataCsum(seq, data);
    }
    return ownBlock(sup, jbd2.block_descriptor, seq, words[0 .. per * n]);
}

/// The block of the journal's superblock with the log starting at `start`, with transaction `seq`.
fn logFrom(r: *const Rig, base: u64, seq: u32, start: u32) Block {
    var js = r.disk[@intCast(base * block_size)..][0..block_size].*;
    std.mem.writeInt(u32, js[0x18..0x1C], seq, .big);
    std.mem.writeInt(u32, js[0x1C..0x20], start, .big);
    image.sealJournal(&js);
    return js;
}

/// The block of the inode table with inode 11 made a setuid program.
fn setuidTable(r: *const Rig) Block {
    var b = r.disk[@intCast(image.inodeBlock(11) * block_size)..][0..block_size].*;
    std.mem.writeInt(u16, b[(11 - 1) * image.inode_size ..][0..2], 0o104755, .little);
    return b;
}

test "a chain of blocks that goes round the journal is said, and leads to no commit block unsaid" {
    for ([_]bool{ false, true }) |csum| {
        const r = try Rig.init(64, csum);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        r.logical[46 * block_size] = 1;
        try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        const sup = j.super(r.disk).?;
        const jb = image.journal_block;
        // Root plants a commit block of the transaction that comes next while the log is empty, and names
        // that transaction as the log's oldest, as a kernel does before its first.
        r.write(&obs, jb + 7, &commitOf(&sup, j.seq));
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        r.write(&obs, jb, &logFrom(r, jb, j.seq, 4));
        // The block of the inode table, forged, then a descriptor whose blocks go round to it.
        const b = image.inodeBlock(11);
        const forged = setuidTable(r);
        r.write(&obs, jb + 4, &descriptorOf(&sup, j.seq, 1, b, &forged));
        r.write(&obs, jb + 5, &forged);
        r.rec.events.clearRetainingCapacity();
        r.write(&obs, jb + 6, &descriptorOf(&sup, j.seq, 13, 47, &forged));
        try testing.expect(logGives(r.disk, b) == null);
        try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
        // A revoke block over it leads to the commit block: the log gives the forged block from now on.
        r.rec.events.clearRetainingCapacity();
        r.write(&obs, jb + 6, &revokeOf(&sup, j.seq));
        try testing.expect(logGives(r.disk, b) != null);
        try testing.expect(r.gapsOf(.replayed_transaction) > 0);
    }
}

test "a chain round a large journal, one descriptor after another, is said as it closes" {
    const r = try Rig.init(64 + 1200 + 40, true);
    defer r.deinit();
    try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
    const j = try bigJournal(r, 1200);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    const sup = j.super(r.disk).?;
    const forged = setuidTable(r);
    r.write(&obs, j.base + 7, &commitOf(&sup, j.seq));
    r.write(&obs, j.base, &logFrom(r, j.base, j.seq, 4));
    r.write(&obs, j.base + 4, &descriptorOf(&sup, j.seq, 1, image.inodeBlock(11), &forged));
    r.write(&obs, j.base + 5, &forged);
    r.rec.events.clearRetainingCapacity();
    // Each written where the one before leads: 6, 262, 518, 774 and 1030, from where it goes round to 5.
    const full = descriptorOf(&sup, j.seq, 255, 47, &forged);
    for ([_]u64{ 6, 262, 518, 774 }) |pos| r.write(&obs, j.base + pos, &full);
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
    const reads = r.mr.reads;
    r.write(&obs, j.base + 1030, &descriptorOf(&sup, j.seq, 173, 47, &forged));
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.replayed_transaction));
    try testing.expect(r.mr.reads - reads <= 4);
    r.rec.events.clearRetainingCapacity();
    // And the write that would have led to the commit block.
    r.write(&obs, j.base + 6, &revokeOf(&sup, j.seq));
    try testing.expect(r.gapsOf(.replayed_transaction) > 0);
}

/// A block of the journal's own that root plants for the kernel's transactions to come, `at` positions
/// after where the next one goes: `more` ahead of its number. `silent` when nothing is said as it lands.
const Planted = struct {
    kind: enum { revoke, descriptor, round, commit },
    at: u32,
    more: u32 = 0,
    silent: bool = true,

    fn block(p: Planted, sup: *const jbd2.Super, seq: u32) Block {
        const zeros: Block = @splat(0);
        return switch (p.kind) {
            .revoke => revokeOf(sup, seq + p.more),
            .descriptor => descriptorOf(sup, seq + p.more, 1, 47, &zeros),
            .round => descriptorOf(sup, seq + p.more, 13, 47, &zeros),
            .commit => commitOf(sup, seq + p.more),
        };
    }
};

test "blocks planted for the transactions to come cost the kernel none of its commits, however late the names' reader is" {
    const cases = [_][]const Planted{
        // Where the kernel's descriptor goes, and where its commit block does.
        &.{.{ .kind = .revoke, .at = 0 }},
        &.{.{ .kind = .revoke, .at = 3 }},
        &.{.{ .kind = .descriptor, .at = 0 }},
        &.{.{ .kind = .descriptor, .at = 3 }},
        &.{.{ .kind = .round, .at = 0 }},
        &.{.{ .kind = .round, .at = 3 }},
        // One where a copy goes, and one past the commit block.
        &.{.{ .kind = .revoke, .at = 1 }},
        &.{.{ .kind = .revoke, .at = 5 }},
        // A commit block ends a transaction that gives nothing, or waits for one to lead to it.
        &.{.{ .kind = .commit, .at = 0 }},
        &.{ .{ .kind = .commit, .at = 0 }, .{ .kind = .commit, .at = 1, .more = 1 } },
        &.{ .{ .kind = .revoke, .at = 0 }, .{ .kind = .commit, .at = 1 } },
        &.{.{ .kind = .commit, .at = 1, .silent = false }},
        &.{.{ .kind = .commit, .at = 3, .silent = false }},
        &.{.{ .kind = .commit, .at = 5, .silent = false }},
        // Of the transaction after the next: where it goes, and where its own commit block does.
        &.{.{ .kind = .revoke, .at = 4, .more = 1, .silent = false }},
        &.{.{ .kind = .commit, .at = 7, .more = 1, .silent = false }},
        &.{ .{ .kind = .commit, .at = 7, .more = 1, .silent = false }, .{ .kind = .revoke, .at = 4, .more = 1, .silent = false } },
    };
    for (cases, 0..) |case, which| for ([_]bool{ false, true }) |empty| {
        errdefer std.debug.print("case {d}, the log empty: {}\n", .{ which, empty });
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        for (0..5) |i| {
            const ino: u32 = @intCast(11 + i);
            const some = [_]u64{ image.inodeBlock(ino), image.root_block };
            // The one before is written in place, and the log keeps none, or a transaction of a block.
            if (i > 0) {
                try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(ino - 1), image.root_block, 46 }, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
            }
            if (!empty) {
                r.logical[46 * block_size] += 1;
                try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
            }
            r.rec.events.clearRetainingCapacity();
            const sup = j.super(r.disk).?;
            for (case) |p| {
                const before = r.rec.gaps();
                r.write(&obs, image.journal_block + (j.head - 1 + p.at) % 15 + 1, &p.block(&sup, j.seq));
                // Any block of the journal's own is said while the log is empty.
                try testing.expectEqual(p.silent and !empty, r.rec.gaps() == before);
            }
            var name: [8]u8 = undefined;
            try r.makeFile(ino, try std.fmt.bufPrint(&name, "f{d}", .{i}), 40);
            try j.commit(r.logical, r.disk, &some, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
            errdefer std.debug.print("{f}\n", .{Said{ .r = r }});
            try testing.expectEqual(@as(usize, 1), r.facts(.create));
            var buf: [path_max]u8 = undefined;
            var want: [8]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "/f{d}", .{i}), obs.path(ino, &buf));
            try testing.expect(obs.known());
            // One block planted with nothing said is one gap, of that block, once the kernel writes there.
            const p = case[0];
            if (case.len == 1 and p.silent and !empty and p.kind != .round) {
                try testing.expectEqual(@as(usize, if (p.at < 4) 1 else 0), r.rec.gaps());
                for (r.rec.events.items) |e| switch (e) {
                    .gap => |g| try testing.expectEqual(image.journal_block + (j.head + 10 + p.at) % 15 + 1, g.block),
                    .fact, .commit => {},
                };
            }
        }
    };
}

/// The events of `r` in a line, as many as fit.
const Said = struct {
    r: *const Rig,

    pub fn format(x: Said, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (x.r.rec.events.items) |e| switch (e) {
            .fact => |f| try w.print(" {t}", .{f.fact.op}),
            .gap => |g| try w.print(" gap:{t}({d}, {d})", .{ g.reason, g.block, g.commit }),
            .commit => |c| try w.print(" commit:{d}", .{c}),
        };
    }
};

test "a commit of the kernel's whose blocks were broken on their way is named, with each after it until the log starts past it" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    var j: image.Journal = .{};
    r.logical[46 * block_size] = 1;
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    // The second one's descriptor is written over before its commit block lands. The kernel knows nothing
    // of it, and commits a third.
    const second = j.head;
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    const commit = r.touched.pop().?;
    for (r.touched.items) |b| r.land(&obs, b);
    r.touched.clearRetainingCapacity();
    r.rec.events.clearRetainingCapacity();
    r.write(&obs, image.journal_block + second, &@as(Block, @splat(0)));
    try testing.expectEqual(@as(usize, 1), r.rec.gaps());
    r.land(&obs, commit);
    try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    for (2..4) |seq| {
        for (r.rec.events.items) |e| switch (e) {
            .gap => |g| if (g.commit == seq) break,
            .fact, .commit => {},
        } else return error.NotNamed;
    }
    // What the kernel holds is not what the log gives: no name is believed, nor read.
    try r.readNames(&obs);
    try testing.expect(!obs.known());
    // It writes all of it in place, and what it commits next is told.
    try j.checkpoint(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try r.readNames(&obs);
    r.rec.events.clearRetainingCapacity();
    try r.makeFile(11, "a", 40);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "the log's copy of block 0 is taken back by no superblock unsaid, whatever was written in its place" {
    // The kernel's own write in place: of block 0 as the log has it, and as it was before that.
    for ([_]bool{ true, false }) |logged| {
        const r = try ubuntuRig();
        defer r.deinit();
        std.mem.writeInt(u32, r.disk[1024 + 0x60 ..][0..4], ext4.le32(r.disk, 1024 + 0x60) | ext4.incompat_recover, .little);
        meta_csum.sealSuper(r.disk[1024..2048]);
        r.sync();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        var j: image.Journal = .{};
        // A transaction gives block 0 with another first inode.
        std.mem.writeInt(u32, r.logical[1024 + 0x54 ..][0..4], 99, .little);
        meta_csum.sealSuper(r.logical[1024..2048]);
        try j.commit(r.logical, r.disk, &.{0}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        // Then the superblock with the time it was written, in place.
        var own = (if (logged) r.logical else r.disk)[0..block_size].*;
        std.mem.writeInt(u32, own[1024 + 0x30 ..][0..4], 12345, .little);
        meta_csum.sealSuper(own[1024..2048]);
        r.write(&obs, 0, &own);
        try testing.expectEqual(@as(usize, if (logged) 0 else 1), r.rec.gaps());
        // The journal's superblock says that the log is empty: block 0 is worth what is in its place.
        r.rec.events.clearRetainingCapacity();
        try testing.expect(logGives(r.disk, 0) != null);
        r.write(&obs, image.journal_block, &logFrom(r, image.journal_block, j.seq, 0));
        try testing.expect(logGives(r.disk, 0) == null);
        try testing.expectEqual(@as(usize, if (logged) 0 else 1), r.rec.gaps());
    }
}

/// What the observer goes by, changed in `img` as somebody else than a running kernel does, or not:
/// the block it is in.
const Moved = enum {
    journal_inode_number,
    blocks_count,
    inode_size,
    unread_feature,
    inode_table,
    block_bitmap,
    journal_blocks,
    journal_size,
    /// What a kernel changes in the same blocks.
    free_counts,
    large_file,
    another_inode,

    fn in(m: Moved, img: []u8) u64 {
        const sb = img[1024..2048];
        const gd = img[image.gdt_block * block_size ..][0..32];
        const journal = img[image.itable_block * block_size + (image.journal_ino - 1) * image.inode_size ..][0..image.inode_size];
        switch (m) {
            .journal_inode_number => sb[0xE0] = 12,
            .blocks_count => sb[4] -= 1,
            .inode_size => sb[88] = 128,
            .unread_feature => sb[0x65] |= 0x02,
            .large_file => sb[0x64] |= 0x02,
            .inode_table => gd[8] += 1,
            .block_bitmap => gd[0] += 1,
            .free_counts => gd[0x0C] += 1,
            .journal_blocks => journal[60] = 40,
            .journal_size => journal[6] = 2,
            .another_inode => img[image.itable_block * block_size + 10 * image.inode_size] += 1,
        }
        return switch (m) {
            .journal_inode_number, .blocks_count, .inode_size, .unread_feature, .large_file => 0,
            .inode_table, .block_bitmap, .free_counts => image.gdt_block,
            .journal_blocks, .journal_size, .another_inode => image.itable_block,
        };
    }

    fn moves(m: Moved) bool {
        return switch (m) {
            .free_counts, .large_file, .another_inode => false,
            else => true,
        };
    }
};

test "what moves the journal or the filesystem's tables is one gap, and the log is followed no more until the next start" {
    // By a transaction, by one that is more than is kept, by one the log is looked up for, by one found at
    // the start, in place, and in place with the bytes not read.
    const By = enum { transaction, large, looked_up, found, place, unread };
    for (std.enums.values(Moved)) |m| for (std.enums.values(By)) |by| {
        errdefer std.debug.print("{t} by {t}\n", .{ m, by });
        const r = try Rig.init(64, true);
        defer r.deinit();
        try image.makeFile(r.disk, 11, 40, image.root_block, "a", "one");
        r.sync();
        var j: image.Journal = .{};
        const b = m.in(r.logical);
        if (by == .found) {
            try j.commit(r.logical, r.disk, &.{ b, 46 }, &r.touched, testing.allocator);
            r.sync();
            r.touched.clearRetainingCapacity();
        }
        var obs = try r.observer(.{ .journal_blocks = 8 });
        defer obs.deinit();
        errdefer std.debug.print("{f}\n", .{Said{ .r = r }});
        try r.readNames(&obs);
        switch (by) {
            .transaction => {
                try j.commit(r.logical, r.disk, &.{ b, 46 }, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
            },
            .large => {
                try j.commit(r.logical, r.disk, &.{ b, 41, 42, 43, 44, 45, 46, 47 }, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
            },
            .looked_up => {
                try j.commit(r.logical, r.disk, &.{46}, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
                r.write(&obs, image.journal_block, &logFrom(r, image.journal_block, 50, 1));
                r.write(&obs, image.journal_block, &logFrom(r, image.journal_block, 1, 1));
                try j.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
                r.feed(&obs, &.{});
                r.rec.events.clearRetainingCapacity();
                try r.readNames(&obs);
            },
            .found => {},
            .place => r.write(&obs, b, r.logical[@intCast(b * block_size)..][0..block_size]),
            .unread => {
                const at: usize = @intCast(b * block_size);
                @memcpy(r.seen[at..][0..block_size], r.logical[at..][0..block_size]);
                obs.unread(.zeroes_unread, b, 1);
            },
        }
        try testing.expectEqual(@as(usize, if (m.moves()) 1 else 0), r.gapsOf(.journal));
        try r.readNames(&obs);
        if (!m.moves()) {
            try testing.expect(obs.known());
            continue;
        }
        // The kernel goes on, writes all in place and starts its log again: each commit is named, no write in
        // place is a file's, and no superblock has the log followed again.
        for (0..2) |i| {
            r.rec.events.clearRetainingCapacity();
            try j.commit(r.logical, r.disk, &.{ image.inodeBlock(17), 46 }, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
            for (r.rec.events.items) |e| switch (e) {
                .gap => |g| if (g.commit != 0) break,
                .fact, .commit => return error.Followed,
            } else return error.NotNamed;
            r.write(&obs, 40, &@as(Block, @splat(@intCast(i))));
            try testing.expectEqual(@as(usize, 1), r.facts(.unowned));
            try j.checkpoint(r.logical, r.disk, &.{ image.inodeBlock(17), 46 }, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
            try r.readNames(&obs);
            try testing.expect(!obs.known());
        }
    };
}

/// A disk with file 11, and file 12 of 16 blocks at 40, where root moves the journal.
fn movableRig() !*Rig {
    const r = try Rig.init(80, true);
    errdefer r.deinit();
    try image.makeFile(r.disk, 11, 30, image.root_block, "a", "one");
    image.writeInode(r.disk, 12, 0x8180, 16 * block_size, 1, 40, 16, 12);
    r.sync();
    return r;
}

/// Root writes a journal of its own at `jb`: an empty log, or one with a transaction that makes file 11 a
/// setuid program, and block `with` as `m` has it.
fn plantJournal(r: *Rig, obs: *Observer, jb: u64, empty: bool, m: Moved) !void {
    const gpa = testing.allocator;
    r.write(obs, jb, &logFrom(r, image.journal_block, 1, 0));
    if (empty) return;
    const other = try gpa.dupe(u8, r.disk);
    defer gpa.free(other);
    const given = try gpa.dupe(u8, r.disk);
    defer gpa.free(given);
    given[@intCast(image.inodeBlock(11) * block_size)..][0..block_size].* = setuidTable(r);
    _ = m.in(given);
    var j: image.Journal = .{ .base = jb };
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    try j.commit(given, other, &.{image.inodeBlock(11)}, &touched, gpa);
    for (jb..jb + 4) |b| r.write(obs, b, other[@intCast(b * block_size)..][0..block_size]);
}

/// The guest's kernel writes back the log of one transaction that `plantJournal` left at `jb`, and starts
/// its own.
fn writePlantedBack(r: *Rig, obs: *Observer, jb: u64) void {
    r.write(obs, image.inodeBlock(11), &setuidTable(r));
    r.write(obs, jb, &logFrom(r, jb, 2, 0));
}

test "a log found where the run before did not follow it is a gap at its start, and one found where it did is none" {
    // Root moves the journal into a file's blocks: by its inode's number, or by what its inode holds.
    for ([_]Moved{ .free_counts, .journal_inode_number, .journal_blocks }) |m| {
        const r = try movableRig();
        defer r.deinit();
        const jb: u64 = if (m.moves()) 40 else image.journal_block;
        {
            var obs = try r.next();
            defer obs.deinit();
            try r.readNames(&obs);
            // The file's bytes, a journal with one transaction that gives inode 11's block, forged.
            try plantJournal(r, &obs, jb, false, m);
            try testing.expectEqual(@as(usize, 0), r.gapsOf(.journal));
            const b = m.in(r.disk);
            r.land(&obs, b);
            try testing.expectEqual(@as(usize, if (m.moves()) 1 else 0), r.gapsOf(.journal));
        }
        errdefer std.debug.print("{t}: {f}\n", .{ m, Said{ .r = r } });
        // The next start is cut before the kernel wrote that log back, and says it again as it comes back.
        for (0..2) |_| {
            var obs = try r.next();
            defer obs.deinit();
            try testing.expectEqual(@as(usize, if (m.moves()) 1 else 0), r.gapsOf(.journal));
        }
        {
            var obs = try r.next();
            defer obs.deinit();
            try r.readNames(&obs);
            writePlantedBack(r, &obs, jb);
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.written_back));
            try testing.expectEqual(@as(usize, if (m.moves()) 1 else 0), r.gapsOf(.journal));
            // It is followed where it is now.
            try testing.expect(obs.known());
        }
        // So a log it leaves there was, whatever number of starts it takes to write it back.
        var j: image.Journal = .{ .base = jb, .seq = 2 };
        r.sync();
        try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        for (0..2) |_| {
            var obs = try r.next();
            defer obs.deinit();
            try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        }
    }
}

test "a journal moved away and back: the log written into its first place meanwhile is one nobody followed" {
    // In one run, or with a run between that follows the other journal.
    for ([_]bool{ true, false }) |at_once| {
        const r = try movableRig();
        defer r.deinit();
        const jb = image.journal_block;
        errdefer std.debug.print("at once {}: {f}\n", .{ at_once, Said{ .r = r } });
        {
            var obs = try r.next();
            defer obs.deinit();
            try r.readNames(&obs);
            try plantJournal(r, &obs, 40, true, .free_counts);
            try testing.expectEqual(@as(usize, 0), r.rec.gaps());
            r.disk[1024 + 0xE0] = 12;
            r.land(&obs, 0);
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.journal));
            if (at_once) {
                try plantJournal(r, &obs, jb, false, .free_counts);
                r.disk[1024 + 0xE0] = image.journal_ino;
                r.land(&obs, 0);
            }
        }
        if (!at_once) {
            // The log it finds is empty: nothing of it is missing.
            var obs = try r.next();
            defer obs.deinit();
            try r.readNames(&obs);
            try testing.expectEqual(@as(usize, 0), r.rec.events.items.len);
            try testing.expect(obs.known());
            // The first journal's blocks are blocks like any other.
            try plantJournal(r, &obs, jb, false, .free_counts);
            try testing.expectEqual(@as(usize, 0), r.rec.gaps());
            r.disk[1024 + 0xE0] = image.journal_ino;
            r.land(&obs, 0);
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.journal));
        }
        for ([_]usize{ 1, 0 }) |want| {
            var obs = try r.next();
            defer obs.deinit();
            try r.readNames(&obs);
            try testing.expectEqual(want, r.gapsOf(.journal));
            if (want == 0) break;
            writePlantedBack(r, &obs, jb);
            try testing.expectEqual(@as(usize, 1), r.gapsOf(.written_back));
            try testing.expectEqual(want, r.gapsOf(.journal));
            // Followed again: the log it leaves is no gap for the start after.
            var j: image.Journal = .{ .base = jb, .seq = 2 };
            r.sync();
            try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
        }
    }
}

test "a disk restored from a time when nobody followed its log is one nobody followed, wherever its journal is" {
    const r = try movableRig();
    defer r.deinit();
    const jb = image.journal_block;
    const gpa = testing.allocator;
    {
        var obs = try r.next();
        defer obs.deinit();
        try r.readNames(&obs);
        r.disk[1024 + 0xE0] = 12;
        try plantJournal(r, &obs, 40, true, .free_counts);
        r.land(&obs, 0);
        try plantJournal(r, &obs, jb, false, .free_counts);
        r.disk[1024 + 0xE0] = image.journal_ino;
        r.land(&obs, 0);
    }
    // Checkpoint 1 holds the log nobody followed, in the journal's first place.
    r.newest = 1;
    const one = try gpa.dupe(u8, r.disk);
    defer gpa.free(one);
    {
        var obs = try r.next();
        defer obs.deinit();
        try r.readNames(&obs);
        writePlantedBack(r, &obs, jb);
    }
    // Checkpoint 2 holds a log the run before followed.
    r.newest = 2;
    r.sync();
    var j: image.Journal = .{ .base = jb, .seq = 2 };
    try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
    const two = try gpa.dupe(u8, r.disk);
    defer gpa.free(two);
    for ([_][]const u8{ two, one }, [_]u64{ 2, 1 }, 0..) |disk, checkpoint, want| {
        try journal_place.restoring(r.folder.storage(), checkpoint);
        @memcpy(r.disk, disk);
        var obs = try r.next();
        defer obs.deinit();
        try testing.expectEqual(want, r.gapsOf(.journal));
    }
}

test "a fork of a computer whose log nobody followed says so once, at its first start" {
    const r = try movableRig();
    defer r.deinit();
    {
        var obs = try r.next();
        defer obs.deinit();
        try testing.expect(!journal_place.doubted(r.folder.storage(), 1));
        r.disk[1024 + 0xE0] = 12;
        try plantJournal(r, &obs, 40, true, .free_counts);
        r.land(&obs, 0);
        try testing.expect(journal_place.doubted(r.folder.storage(), 1));
    }
    var fork = try movableRig();
    defer fork.deinit();
    try fork.folder.writeDurable("journal.place", journal_place.forked_unfollowed);
    // A fork of it that has not started yet is in as much doubt.
    try testing.expect(journal_place.doubted(fork.folder.storage(), 1));
    for ([_]usize{ 1, 0 }) |want| {
        var obs = try fork.next();
        defer obs.deinit();
        try testing.expectEqual(want, fork.gapsOf(.journal));
    }
}

test "a journal moved by a write the helper was killed before it saw: the log there is one nobody followed" {
    const r = try movableRig();
    defer r.deinit();
    {
        var obs = try r.next();
        defer obs.deinit();
        try r.readNames(&obs);
        try plantJournal(r, &obs, 40, false, .free_counts);
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        r.disk[1024 + 0xE0] = 12;
    }
    var obs = try r.next();
    defer obs.deinit();
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.journal));
}

test "a journal nobody could read for a run: the log the next start finds in its place is one nobody followed" {
    const r = try movableRig();
    defer r.deinit();
    const jb = image.journal_block;
    const own = r.disk[jb * block_size ..][0..block_size].*;
    for ([_]bool{ true, false, true }, 0..) |readable, run| {
        r.disk[jb * block_size ..][0..block_size].* = if (readable) own else @splat(0);
        if (run == 2) {
            // Written while nobody followed.
            var j: image.Journal = .{};
            try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        }
        var obs = try r.next();
        defer obs.deinit();
        try testing.expectEqual(@as(usize, if (run == 0) 0 else 1), r.gapsOf(.journal));
    }
}

test "a place that cannot be read, or kept, is a gap at that start, and the next goes by what it finds" {
    const jb = image.journal_block;
    for ([_]enum { unread, first, later, moved }{ .unread, .first, .later, .moved }) |what| for ([_]bool{ false, true }) |waits| {
        errdefer std.debug.print("{t}, a log waits: {}\n", .{ what, waits });
        const r = try movableRig();
        defer r.deinit();
        const s = &r.folder;
        if (waits) {
            var j: image.Journal = .{};
            try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
        }
        switch (what) {
            .unread => {
                try s.writeDurable("journal.place", "7+16 since 0\n");
                s.unreadable = .{ .name = "journal.place", .off = 0, .len = 1 };
            },
            .first => s.fault = .{ .at = 1, .op = .rename, .effect = .no_space },
            .later => {
                try s.writeDurable("journal.place", "40+16 since 0\n");
                s.fault = .{ .at = 1, .op = .rename, .effect = .no_space };
            },
            .moved => {},
        }
        {
            var obs = try r.next();
            defer obs.deinit();
            try testing.expectEqual(@as(usize, if (what == .moved) 0 else 1), r.gapsOf(.journal));
            try r.readNames(&obs);
            if (what == .moved) {
                // One gap for the move, and one that says that the next start may not know of it.
                s.fault = .{ .at = s.op_calls[@backingInt(io.Op.rename)] + 1, .op = .rename, .effect = .no_space };
                r.disk[1024 + 0xE0] = 12;
                r.land(&obs, 0);
                try testing.expectEqual(@as(usize, 2), r.gapsOf(.journal));
                continue;
            }
            // The kernel is done with the log it found, and leaves one of its own.
            r.write(&obs, jb, &logFrom(r, jb, 2, 0));
            r.sync();
            var j: image.Journal = .{ .seq = 2 };
            try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, testing.allocator);
            r.feed(&obs, &.{});
        }
        // A disk that failed once does not go on failing.
        s.unreadable = null;
        s.restart();
        var again = try r.next();
        defer again.deinit();
        // What could not be written stands where the run had no more to write.
        const stale = what == .later and !waits;
        try testing.expectEqual(@as(usize, if (stale) 1 else 0), r.gapsOf(.journal));
    };
}

test "the place kept is the journal's runs in the order of its log" {
    const r = try Rig.init(80, true);
    defer r.deinit();
    // Its second half lies before its first.
    image.writeInodeExtents(r.disk, image.journal_ino, 0x8180, 16 * block_size, 1, &.{ .{ 60, 8 }, .{ 50, 8 } }, 1);
    r.disk[60 * block_size ..][0..block_size].* = r.disk[image.journal_block * block_size ..][0..block_size].*;
    var obs = try r.next();
    defer obs.deinit();
    try testing.expectEqualStrings("60+8 50+8 since 0\n", r.folder.contents("journal.place").?);
}

test "once the block of a file's inode is written in place, no block is told as the file's until its inode changes" {
    // Whole, a part of it, or with bytes nobody read.
    for ([_]enum { whole, part, unread }{ .whole, .part, .unread }) |how| {
        const r = try Rig.init(64, true);
        defer r.deinit();
        var obs = try r.observer(.{});
        defer obs.deinit();
        try r.readNames(&obs);
        try r.makeFile(11, "a", 30);
        try r.makeFile(27, "b", 33);
        var j: image.Journal = .{};
        const some = [_]u64{ image.inodeBlock(11), image.inodeBlock(27), image.root_block };
        try j.commit(r.logical, r.disk, &some, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try j.checkpoint(r.logical, r.disk, &some, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        try testing.expectEqual(@as(usize, 0), r.rec.gaps());
        // Root has file 11 hold block 31, and 30 no more.
        const b = image.inodeBlock(11);
        image.writeInode(r.disk, 11, 0x81A4, 10, 1, 31, 1, 11);
        const at: usize = @intCast(b * block_size);
        @memcpy(r.seen[at..][0..block_size], r.disk[at..][0..block_size]);
        switch (how) {
            .whole => obs.written(b, r.seen[at..][0..block_size]),
            .part => obs.written(b, r.seen[at..][0..3072]),
            .unread => obs.unread(.zeroes_unread, b, 1),
        }
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        r.rec.events.clearRetainingCapacity();
        for ([_]u64{ 30, 31, 33 }) |x| r.write(&obs, x, &@as(Block, @splat(1)));
        // File 27, whose inode lies in another block, is told as before. The other blocks have
        // to wait, and at shutdown there is still no inode that can account for them.
        try testing.expectEqual(@as(usize, 1), r.rec.events.items.len);
        try testing.expectEqual(@as(u64, 27), r.rec.find(.write).?.file.?.ino);
        try testing.expect(obs.waitsForOwner(30) and obs.waitsForOwner(31));
        obs.finishLoose();
        const left = r.rec.find(.unowned).?;
        try testing.expect(left.beside.unsure and left.file == null);
        try testing.expectEqualSlices(types.Blocks, &.{.{ .start = 30, .len = 2 }}, left.blocks());
        // The next change of its inode says which it holds.
        image.writeInode(r.logical, 11, 0x81A4, 11, 1, 31, 1, 11);
        try j.commit(r.logical, r.disk, &.{b}, &r.touched, testing.allocator);
        r.feed(&obs, &.{});
        r.rec.events.clearRetainingCapacity();
        r.write(&obs, 31, &@as(Block, @splat(2)));
        try testing.expectEqual(@as(u64, 11), r.rec.find(.write).?.file.?.ino);
    }
}

test "a write of the superblock is held to what is in its place: one that changes it back is said, and what the log set is no change" {
    const r = try ubuntuRig();
    defer r.deinit();
    std.mem.writeInt(u32, r.disk[1024 + 0x60 ..][0..4], ext4.le32(r.disk, 1024 + 0x60) | ext4.incompat_recover, .little);
    meta_csum.sealSuper(r.disk[1024..2048]);
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    try r.readNames(&obs);
    const at = struct {
        /// Block 0 of `img`, written at `time`.
        fn time(img: []const u8, t: u32) Block {
            var b = img[0..block_size].*;
            std.mem.writeInt(u32, b[1024 + 0x30 ..][0..4], t, .little);
            meta_csum.sealSuper(b[1024..2048]);
            return b;
        }
    };
    // Root changes the first inode, and the kernel writes its own over it, twice; then the same with the
    // bytes root wrote not read.
    const own = r.logical;
    var forged = at.time(own, 1);
    std.mem.writeInt(u32, forged[1024 + 0x54 ..][0..4], 99, .little);
    meta_csum.sealSuper(forged[1024..2048]);
    for ([_]bool{ true, false }) |read| {
        r.rec.events.clearRetainingCapacity();
        if (read) r.write(&obs, 0, &forged) else {
            r.seen[0..block_size].* = forged;
            obs.unread(.zeroes_unread, 0, 1);
        }
        try testing.expectEqual(@as(usize, 1), r.rec.gaps());
        for ([_]usize{ 2, 2 }, 0..) |want, i| {
            r.write(&obs, 0, &at.time(own, @intCast(2 + i)));
            try testing.expectEqual(want, r.rec.gaps());
        }
    }
    // The kernel sets a feature by a transaction, as it does for the first file of more than 2 GiB, and
    // writes it in place: what it writes there from then on has it too.
    r.rec.events.clearRetainingCapacity();
    r.logical[1024 + 0x64] |= 0x02;
    meta_csum.sealSuper(r.logical[1024..2048]);
    var j: image.Journal = .{};
    try j.commit(r.logical, r.disk, &.{0}, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    for (0..2) |i| r.write(&obs, 0, &at.time(r.logical, @intCast(10 + i)));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a fork restored before its first start says once that nobody followed the log it was made of" {
    for ([_]bool{ false, true }) |restored| {
        var fork = try movableRig();
        defer fork.deinit();
        const s = &fork.folder;
        try s.writeDurable("journal.place", journal_place.forked_unfollowed);
        if (restored) {
            // Checkpoint 1 is taken of the fork while it is stopped, and 2 is the restore's save.
            fork.newest = 2;
            try journal_place.restoring(s.storage(), 1);
        }
        var said: usize = 0;
        for (0..3) |_| {
            var obs = try fork.next();
            defer obs.deinit();
            said += fork.gapsOf(.journal);
        }
        try testing.expectEqual(@as(usize, 1), said);
    }
}

test "HIGH-1: forged EXT4_INLINE_DATA_FL triggers explicit observer gap instead of silent blindness" {
    var r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var j: image.Journal = .{};
    // Create a file and a directory, then forge EXT4_INLINE_DATA_FL on each.
    try r.makeFile(15, "hidden", 30);
    const file_raw = image.inodeBytes(r.logical, 15);
    std.mem.writeInt(u32, file_raw[32..36], ext4.le32(file_raw, 32) | ext4.inline_flag, .little);
    try image.makeDir(r.logical, 16, 31, image.root_ino, image.root_block, "hdir");
    const dir_raw = image.inodeBytes(r.logical, 16);
    std.mem.writeInt(u32, dir_raw[32..36], ext4.le32(dir_raw, 32) | ext4.inline_flag, .little);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(15), image.inodeBlock(16), image.root_block, image.bbitmap_block, image.ibitmap_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    var saw_file_gap = false;
    var saw_dir_gap = false;
    for (r.rec.events.items) |ev| switch (ev) {
        .gap => |g| {
            if (g.ino == 15 and g.reason == .structure) saw_file_gap = true;
            if (g.ino == 16 and g.reason == .structure) saw_dir_gap = true;
        },
        .fact, .commit => {},
    };
    try testing.expect(saw_file_gap);
    try testing.expect(saw_dir_gap);
}
