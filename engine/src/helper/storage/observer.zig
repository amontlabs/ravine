//! The live ext4 jbd2 commit tap (`file-changes-from-outside-v2`): the disk source's facts, read
//! off libkrun's write hook from the bytes each write landed with (the hook's bounce buffer, so
//! root inside cannot change them after they are read), and said as `matcher.FileFact`s.
//!
//! A write to the journal is kept until its transaction commits; the transaction is then read
//! with every checksum the journal carries (`jbd2.zig`) and its blocks compared with the last
//! committed copy of each:
//!
//! - an inode table block gives, for each inode that changed, a `create` (an inode taken into
//!   use and named in the same transaction) or a `change` of its mode, size, time or blocks; a
//!   change of blocks also names the data blocks it holds, as file data, four runs a fact;
//! - a directory block gives a `link`, an `unlink` or a `rename` for each name added or removed;
//! - any other block of the filesystem's own is `unowned`.
//!
//! Every fact of a journal block has `metadata = true`. A data block written in place gives a
//! `write` of the file whose extents hold it, or `unowned`; a block written in place with the
//! bytes of its last commit is the checkpoint, and lets that copy go. A fact read from a journal
//! without checksums says `checksum_unchecked`.
//!
//! The log is followed from the journal's superblock: a rewrite of it says where the kernel goes
//! on, and a clean mount starts one sequence past it. A transaction that cannot be read, or that
//! the cache cannot hold, is given up and the log followed again from the first descriptor of a
//! later one.
//!
//! A fact names its file by the path the disk gives it when the fact is given. The names of a
//! transaction are taken before any fact of it, so a file made and written in one is named in
//! both. A name the observer did not see given, as every one the disk held before it started, is
//! read from the disk: a directory's through its "..", any other file's through one walk of the
//! directories, made as far as a name is missed. `<orphan INO>` is left for an inode no directory
//! names, as a file still open after its last name went.
//!
//! What it cannot follow is an explicit gap, never a silence: a journal block of a transaction
//! already applied, a metadata block written outside the journal that no commit accounts for, a
//! transaction or a structure the readers refuse, a name longer than a fact holds, a table full,
//! a file forgotten for room. Every table is fixed at the start and never grows, every loop
//! bounded by one, and every lookup of a write is a hash or a binary search.

const std = @import("std");
const matcher = @import("matcher");
const ext4 = @import("ext4.zig");
const meta_csum = @import("csum.zig");
const jbd2 = @import("jbd2.zig");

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
    /// Names kept at hand, for paths. The one given longest ago makes room for a new one, and is
    /// read from the disk again when it is needed.
    names: u32 = 4096,
    /// The most inodes whose directory is remembered: at most one a slot, by the inode's number.
    parents: u32 = 1 << 20,
};

pub const GapReason = enum {
    /// The journal's superblock or the journal inode cannot be read: nothing is followed.
    journal,
    /// A transaction the reader refuses (a checksum, a block type, a count), or one whose blocks
    /// never all came.
    transaction,
    /// A journal block of a transaction already applied.
    replayed_transaction,
    /// A metadata block written in place that no committed copy accounts for.
    metadata_outside_journal,
    /// An inode, an extent tree or a directory block the reader refuses.
    structure,
    /// A name longer than a fact holds.
    name_too_long,
    /// A table of the observer is full.
    table_full,
    /// The log was followed again from a later transaction.
    resync,
    /// A file or directory forgotten to make room for a newer one: its blocks are said without
    /// it until its inode changes again.
    evicted,
    /// A write that is not a whole number of blocks: the part past the last whole block.
    partial_block,
    /// A write of zeroes or a discard larger than the write hook reads block by block: the
    /// blocks it changed are not read.
    zeroes_unread,
};

pub const Gap = struct { reason: GapReason, block: u64 = 0, commit: types.Tid = 0, ino: u32 = 0 };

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
/// The most blocks of an extent tree read for one inode.
const tree_max = 64;
/// The most blocks of one directory read for a name.
const dir_read_max = 1024;
/// The most blocks one missing name reads of the walk of the directories: the walk goes on from
/// there at the next one.
const walk_step_max = 32768;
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
    const Run = struct { start: u64, len: u64, file: u32, next: u32 };
    const File = struct { ino: u32, gen: u32, first: u32, older: u32, newer: u32 };
    pub const Hit = struct { ino: u32, gen: u32 };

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
        for (0..cap) |i| {
            k.run_free.appendAssumeCapacity(@intCast(cap - 1 - i));
            k.file_free.appendAssumeCapacity(@intCast(cap - 1 - i));
        }
        return k;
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
        var lo: usize = 0;
        var hi: usize = self.count;
        for (0..64) |_| {
            if (lo >= hi) break;
            const mid = lo + (hi - lo) / 2;
            if (self.runs[self.order[mid]].start <= b) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }

    /// The file whose run holds block `b`; it becomes the newest.
    fn lookup(self: *Known, b: u64) ?Hit {
        const i = self.floor(b) orelse return null;
        const r = self.runs[self.order[i]];
        if (b - r.start >= r.len) return null;
        self.touch(r.file);
        const f = self.files[r.file];
        return .{ .ino = f.ino, .gen = f.gen };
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

    /// Learns that file `ino` holds `exts`, forgetting what it held before. False when the file
    /// has more runs than the table holds.
    fn add(self: *Known, obs: *Observer, seq: u32, ino: u32, gen: u32, exts: []const ext4.Extent) bool {
        self.forget(ino);
        if (exts.len == 0) return true;
        if (!self.room(obs, seq, exts.len)) return false;
        const fi = self.file_free.pop() orelse return false;
        self.files[fi] = .{ .ino = ino, .gen = gen, .first = none, .older = none, .newer = none };
        self.linkNewest(fi);
        _ = self.by_ino.put(ino, fi);
        var last: u32 = none;
        for (exts) |e| {
            if (!self.takeFrom(fi, e.pblk, e.len)) continue;
            const ri = self.run_free.pop() orelse break;
            self.runs[ri] = .{ .start = e.pblk, .len = e.len, .file = fi, .next = none };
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
const Shadow = struct { block: u64, data: Block };
const NameRec = struct { ino: u32, parent: u32, len: u8, name: [255]u8 };
/// The directory an inode was last seen named in: where to look for its name, never the name's
/// proof. `ino` is 0 in a slot that holds none.
const Parent = struct { ino: u32 = 0, dir: u32 = 0 };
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

/// The index of the last element of `items` whose `key` is at or before `b`: a binary search of
/// a slice sorted by that key.
fn floorOf(comptime T: type, comptime key: []const u8, items: []const T, b: u64) ?usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    for (0..64) |_| {
        if (lo >= hi) break;
        const mid = lo + (hi - lo) / 2;
        if (@field(items[mid], key) <= b) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) null else lo - 1;
}

/// The bytes of the ext4 superblock (`struct ext4_super_block`) a running kernel rewrites in place
/// (`ext4_setup_super()`, `ext4_update_super()`, `ext4_commit_super()`), as byte ranges.
const super_runtime = [_][2]usize{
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
    /// The first 1024 bytes of block 0, before the superblock, as they were at the start.
    boot: [1024]u8,
    /// The superblock as it was at the start: what the kernel's own writes of it are held to.
    super_base: [1024]u8,
    /// The rest of block 0 past the superblock, as it was at the start.
    tail_base: [block_size - 2048]u8,
    reader: ext4.Reader,
    sup: ?jbd2.Super,
    /// The journal's runs, sorted by filesystem block.
    jruns: []JRun,
    /// Kept journal blocks, by position: an index into `jcache`, or `none` (`maxInt(u32)`).
    jslot: []u32,
    jcache: []Slot,
    jfree: std.ArrayList(u32) = .empty,
    next_start: u32 = 0,
    next_seq: u32 = 0,
    /// Nothing applied since the log's place was last set: a clean mount may start one sequence
    /// further, or at the journal's first block.
    fresh: bool = true,
    /// A transaction was given up: the log goes on at a descriptor of a sequence after `failed`.
    stalled: bool = false,
    failed: u32 = 0,
    /// The cache overflowed: blocks of transactions up to `skip_until` are dropped until a
    /// descriptor of a later one comes.
    skipping: bool = false,
    skip_until: u32 = 0,
    last_desc_seq: u32 = 0,
    newest_commit: ?u32 = null,
    shadows: []Shadow,
    shadow_free: std.ArrayList(u32) = .empty,
    shadow_at: Table(u64, u32),
    dirs: Known,
    owners: Known,
    names: []NameRec,
    name_free: std.ArrayList(u32) = .empty,
    name_at: Table(u32, u32),
    /// The name to let go of next when a new one needs room.
    name_oldest: u32 = 0,
    /// By inode number modulo the length, a power of two.
    parents: []Parent,
    /// The next inode the walk of the directories reads; past the last, it is over.
    walk_ino: u64 = 1,
    /// Where a name's search reads extents: a fact is given while `exts` is in use.
    find_exts: []ext4.Extent,
    find_tree: []u64,
    /// The filesystem's own blocks, sorted and merged.
    meta: []ext4.Range,
    itables: []ITable,
    txn: jbd2.TxnView = .{},
    txn_tags: []jbd2.Tag = &.{},
    txn_revoked: []u64 = &.{},
    /// The tag of each block of the transaction being applied.
    txn_at: Table(u64, u32),
    exts: []ext4.Extent,
    tree: []u64,
    /// Inodes taken into use by the transaction being applied, not yet named.
    created: [64]u32 = undefined,
    created_count: usize = 0,

    pub const Error = ext4.Error || error{OutOfMemory};

    /// Starts on the filesystem as `reader` reads it. `reader` reads the disk as the writes left
    /// it: a block written in place reads back as written, which is what lets a committed copy go
    /// once the checkpoint wrote it. A journal it cannot read is a gap, and the observer then
    /// says only gaps and in-place data.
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
            .boot = b0[0..1024].*,
            .super_base = b0[1024..2048].*,
            .tail_base = b0[2048..block_size].*,
            .reader = reader,
            .sup = null,
            .jruns = &.{},
            .jslot = &.{},
            .jcache = &.{},
            .shadows = &.{},
            .shadow_at = .{},
            .dirs = .{ .runs = &.{}, .order = &.{}, .files = &.{}, .by_ino = .{} },
            .owners = .{ .runs = &.{}, .order = &.{}, .files = &.{}, .by_ino = .{} },
            .names = &.{},
            .name_at = .{},
            .parents = &.{},
            .find_exts = &.{},
            .find_tree = &.{},
            .meta = &.{},
            .itables = &.{},
            .txn_at = .{},
            .exts = &.{},
            .tree = &.{},
        };
        errdefer self.deinitTables();
        try self.allocTables(limits);
        try self.layout();
        self.learnRoot();
        self.openJournal() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => self.gap(.{ .reason = .journal }),
        };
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
        self.names = try gpa.alloc(NameRec, limits.names);
        try self.name_free.ensureTotalCapacityPrecise(gpa, limits.names);
        for (0..limits.names) |i| self.name_free.appendAssumeCapacity(@intCast(limits.names - 1 - i));
        self.name_at = try Table(u32, u32).init(gpa, limits.names);
        const inodes: u64 = self.geo.inodes_count;
        self.parents = try gpa.alloc(Parent, std.math.ceilPowerOfTwoAssert(usize, @intCast(@max(1, @min(limits.parents, inodes + 1)))));
        @memset(self.parents, .{});
        self.find_exts = try gpa.alloc(ext4.Extent, ext4.extents_max);
        self.find_tree = try gpa.alloc(u64, tree_max);
        self.txn_tags = try gpa.alloc(jbd2.Tag, limits.journal_blocks);
        self.txn_revoked = try gpa.alloc(u64, limits.journal_blocks);
        self.txn_at = try Table(u64, u32).init(gpa, limits.journal_blocks);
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
        gpa.free(self.jslot);
        gpa.free(self.jcache);
        self.jfree.deinit(gpa);
        gpa.free(self.shadows);
        self.shadow_free.deinit(gpa);
        self.shadow_at.deinit(gpa);
        self.dirs.deinit(gpa);
        self.owners.deinit(gpa);
        gpa.free(self.names);
        self.name_free.deinit(gpa);
        self.name_at.deinit(gpa);
        gpa.free(self.parents);
        gpa.free(self.find_exts);
        gpa.free(self.find_tree);
        gpa.free(self.meta);
        gpa.free(self.itables);
        gpa.free(self.txn_tags);
        gpa.free(self.txn_revoked);
        self.txn_at.deinit(gpa);
        gpa.free(self.exts);
        gpa.free(self.tree);
    }

    pub fn deinit(self: *Observer) void {
        self.deinitTables();
        self.geo.deinit(self.gpa);
    }

    /// The root directory, which no transaction need name before its entries change.
    fn learnRoot(self: *Observer) void {
        const n = self.inode(root_ino) catch {
            self.gap(.{ .reason = .structure, .ino = root_ino });
            return;
        };
        _ = self.learn(0, root_ino, &n);
    }

    fn openJournal(self: *Observer) Error!void {
        if (self.geo.journal_ino == 0) return error.Inode;
        const ino = try self.inode(self.geo.journal_ino);
        var exts: [64]ext4.Extent = undefined;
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
        var runs: [64]JRun = undefined;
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
        self.jruns = try self.gpa.dupe(JRun, runs[0..nruns]);
        self.jslot = try self.gpa.alloc(u32, sup.maxlen);
        @memset(self.jslot, none);
        self.sup = sup;
        self.next_start = if (sup.start != 0) sup.start else sup.first;
        self.next_seq = sup.sequence;
    }

    fn gap(self: *Observer, g: Gap) void {
        self.sink.emit(self.sink.ctx, .{ .gap = g });
    }

    fn fact(self: *Observer, commit: types.Tid, f: FileFact) void {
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
    pub fn written(self: *Observer, first: u64, bytes: []const u8) void {
        const n = bytes.len / block_size;
        if (bytes.len % block_size != 0) self.gap(.{ .reason = .partial_block, .block = first + n });
        var commit_seen = false;
        var pending: ?FileFact = null;
        for (0..n) |i| {
            const b = first + i;
            const data: *const Block = bytes[i * block_size ..][0..block_size];
            if (self.journalPos(b)) |pos| {
                if (pending) |p| {
                    self.fact(0, p);
                    pending = null;
                }
                if (self.keepJournal(pos, data)) commit_seen = true;
                continue;
            }
            self.inPlace(b, data, &pending);
        }
        if (pending) |p| self.fact(0, p);
        if (commit_seen) self.drain();
    }

    /// Keeps a journal block; returns whether the log should be read again: a commit block, or
    /// a superblock that moved where it goes on.
    fn keepJournal(self: *Observer, pos: u32, data: *const Block) bool {
        if (pos == 0) return self.superWritten(data);
        const tagged = ext4.be32(data, 0) == jbd2.magic;
        const seq = ext4.be32(data, 8);
        const kind = ext4.be32(data, 4);
        if (tagged) {
            // A transaction older than the next one is applied already: a block of it now is a
            // rewrite the kernel never makes.
            if (seqBefore(seq, self.next_seq)) {
                self.gap(.{ .reason = .replayed_transaction, .block = self.fsBlockOf(pos), .commit = seq });
                return false;
            }
            if (self.skipping) {
                if (kind != jbd2.block_descriptor or !seqBefore(self.skip_until, seq)) return false;
                self.skipping = false;
                self.resyncAt(pos, seq);
            }
        }
        const slot = self.slotFor(pos, if (tagged) seq else self.last_desc_seq) orelse return false;
        self.jcache[slot] = .{ .pos = pos, .live = true, .data = data.* };
        if (!tagged) return false;
        if (kind == jbd2.block_descriptor) self.last_desc_seq = seq;
        if (kind != jbd2.block_commit) return false;
        if (self.newest_commit) |c| {
            if (seqBefore(c, seq)) self.newest_commit = seq;
        } else self.newest_commit = seq;
        return true;
    }

    /// The cache slot for position `pos`, of a transaction of sequence `seq`. When the cache is
    /// full the transactions in flight do not fit in it: they are given up as a gap, and blocks
    /// up to `seq` are dropped until a descriptor of a later transaction comes.
    fn slotFor(self: *Observer, pos: u32, seq: u32) ?u32 {
        if (self.jslot[pos] != none) return self.jslot[pos];
        const s = self.jfree.pop() orelse blk: {
            if (!self.skipping) {
                self.gap(.{ .reason = .table_full, .block = self.fsBlockOf(pos), .commit = seq });
                self.skipping = true;
                self.stalled = false;
                self.fresh = false;
                self.skip_until = if (seqBefore(seq, self.next_seq)) self.next_seq else seq;
                self.next_start = pos;
            }
            self.dropRange(null);
            break :blk self.jfree.pop() orelse return null;
        };
        self.jslot[pos] = s;
        return s;
    }

    /// The journal superblock written again: it says where the kernel's log goes on.
    fn superWritten(self: *Observer, data: *const Block) bool {
        const cur = self.sup orelse return false;
        const s = jbd2.Super.parse(data) orelse {
            self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
            return false;
        };
        // The kernel never changes the journal's shape while it is mounted: the shape read at the
        // start is kept, and the change is a gap.
        if (s.maxlen != cur.maxlen or s.first != cur.first or s.is64 != cur.is64 or s.csum_v2 != cur.csum_v2 or s.csum_v3 != cur.csum_v3 or s.seed != cur.seed) {
            self.gap(.{ .reason = .journal, .block = self.fsBlockOf(0) });
            return false;
        }
        if (self.fresh) {
            // Before the first transaction, the log may begin at the sequence or one past it, as
            // a clean mount begins; any other sequence replaces the one expected, and says so.
            // The gap names the first transaction not applied: the one expected, or the one the
            // superblock goes back to.
            if (s.sequence != self.next_seq and s.sequence != self.next_seq +% 1) {
                self.gap(.{ .reason = .resync, .commit = if (seqBefore(s.sequence, self.next_seq)) s.sequence else self.next_seq });
            }
            if (s.start != 0) {
                self.dropRange(s.start);
                self.next_start = s.start;
            }
            self.next_seq = s.sequence;
            return true;
        }
        // Its sequence is the oldest transaction not yet written in place, or the next one when
        // the log is empty. Not past the next to apply, it changes nothing: the blocks kept are of
        // the transaction in flight, which the kernel writes before it says so here.
        if (!seqBefore(self.next_seq, s.sequence)) return false;
        // Past it: transactions committed unseen. What is kept is of them, and the log is
        // followed again from what the superblock says.
        self.skipping = false;
        if (s.start != 0) {
            self.resyncAt(s.start, s.sequence);
        } else {
            self.dropRange(null);
            // Transactions from the one expected to the superblock's were committed unseen: the
            // gap names the first of them.
            self.gap(.{ .reason = .resync, .commit = self.next_seq });
            self.next_seq = s.sequence;
            self.stalled = false;
            self.fresh = true;
        }
        return true;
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

    fn forget(self: *Observer, pos: u32) void {
        if (pos >= self.jslot.len) return;
        const s = self.jslot[pos];
        if (s == none) return;
        self.jslot[pos] = none;
        self.jcache[s].live = false;
        self.jfree.appendAssumeCapacity(s);
    }

    fn forgetTxn(self: *Observer, sup: *const jbd2.Super, start: u32, count: u32) void {
        var pos = start;
        for (0..count) |_| {
            self.forget(pos);
            pos = sup.next(pos);
        }
    }

    /// How far position `pos` lies after `from` round the log.
    fn dist(sup: *const jbd2.Super, from: u32, pos: u32) u32 {
        const span = sup.maxlen - sup.first;
        if (pos < sup.first or from < sup.first) return 0;
        return (pos + span - from) % span;
    }

    /// Forgets the kept blocks from `next_start` up to `to`, round the log, or every one when
    /// `to` is null: what lies before where the log goes on is of a transaction given up.
    fn dropRange(self: *Observer, to: ?u32) void {
        const sup = self.sup orelse return;
        for (self.jcache) |s| {
            if (!s.live) continue;
            if (to) |t| {
                if (dist(&sup, self.next_start, s.pos) >= dist(&sup, self.next_start, t)) continue;
            }
            self.forget(s.pos);
        }
    }

    /// Follows the log again at position `pos` and sequence `seq`, and says so: the gap names the
    /// first transaction not applied, the one expected before.
    fn resyncAt(self: *Observer, pos: u32, seq: u32) void {
        const first_missing = self.next_seq;
        self.dropRange(pos);
        self.next_start = pos;
        self.next_seq = seq;
        self.stalled = false;
        self.fresh = false;
        self.gap(.{ .reason = .resync, .commit = if (seqBefore(seq, first_missing)) seq else first_missing });
    }

    /// Applies every transaction committed, in order.
    fn drain(self: *Observer) void {
        const sup = self.sup orelse return;
        var resyncs: u32 = 0;
        // Each turn applies a transaction, gives one up or resyncs once; at most one pass round
        // the log, and `resyncs_max` reads of the cache.
        for (0..sup.maxlen) |_| {
            if (self.skipping) return;
            if (self.stalled) {
                if (resyncs == resyncs_max or !self.resync()) return;
                resyncs += 1;
            }
            switch (jbd2.parseTxnInto(&sup, self.source(), self.next_start, self.next_seq, self.txn_tags, self.txn_revoked, &self.txn)) {
                .done => {
                    self.apply(&self.txn);
                    self.sink.emit(self.sink.ctx, .{ .commit = self.txn.seq });
                    self.forgetTxn(&sup, self.txn.start, self.txn.blocks_read);
                    self.next_start = self.txn.end;
                    self.next_seq +%= 1;
                    self.fresh = false;
                },
                .missing, .not_here => {
                    if (self.fresh and self.tryClean(&sup)) continue;
                    if (!self.lost()) return;
                    self.giveUp(&sup);
                },
                .bad => self.giveUp(&sup),
            }
        }
    }

    /// Where a clean mount starts: one sequence further, or at the journal's first block.
    fn tryClean(self: *Observer, sup: *const jbd2.Super) bool {
        const tries = [_][2]u32{ .{ self.next_start, self.next_seq +% 1 }, .{ sup.first, self.next_seq }, .{ sup.first, self.next_seq +% 1 } };
        for (tries) |t| {
            switch (jbd2.parseTxnInto(sup, self.source(), t[0], t[1], self.txn_tags, self.txn_revoked, &self.txn)) {
                .done => {
                    self.next_start = t[0];
                    self.next_seq = t[1];
                    self.fresh = false;
                    return true;
                },
                .missing, .not_here, .bad => {},
            }
        }
        return false;
    }

    /// Whether the next transaction will never come whole: a commit of it or a later one is kept.
    fn lost(self: *const Observer) bool {
        const c = self.newest_commit orelse return false;
        return !seqBefore(c, self.next_seq);
    }

    fn giveUp(self: *Observer, sup: *const jbd2.Super) void {
        self.gap(.{ .reason = .transaction, .commit = self.next_seq });
        self.forgetTxn(sup, self.next_start, self.txn.blocks_read);
        self.stalled = true;
        self.failed = self.next_seq;
        self.fresh = false;
    }

    /// After a transaction given up, follows the log again from the first descriptor kept of the
    /// oldest later transaction, and says so.
    fn resync(self: *Observer) bool {
        const sup = self.sup orelse return false;
        var best: ?struct { pos: u32, seq: u32 } = null;
        for (self.jcache) |*s| {
            if (!s.live) continue;
            const d = &s.data;
            if (ext4.be32(d, 0) != jbd2.magic or ext4.be32(d, 4) != jbd2.block_descriptor) continue;
            const seq = ext4.be32(d, 8);
            if (!seqBefore(self.failed, seq)) continue;
            if (best) |b| {
                if (seqBefore(b.seq, seq)) continue;
                if (b.seq == seq and dist(&sup, self.next_start, b.pos) <= dist(&sup, self.next_start, s.pos)) continue;
            }
            best = .{ .pos = s.pos, .seq = seq };
        }
        const b = best orelse return false;
        self.resyncAt(b.pos, b.seq);
        return true;
    }

    const seqBefore = jbd2.seqBefore;

    // --- Writes in place.

    fn sameInPlaceTarget(a_op: types.FileOp, a_file: ?types.FileKey, b_op: types.FileOp, b_file: ?types.FileKey) bool {
        const op_eq = switch (a_op) {
            .write => switch (b_op) {
                .write => true,
                .create, .change, .unowned, .link, .unlink, .rename => false,
            },
            .unowned => switch (b_op) {
                .unowned => true,
                .create, .write, .change, .link, .unlink, .rename => false,
            },
            .create, .change, .link, .unlink, .rename => false,
        };
        if (!op_eq) return false;
        if (a_file) |af| {
            const bf = b_file orelse return false;
            return af.eql(bf);
        }
        return b_file == null;
    }

    fn inPlace(self: *Observer, b: u64, data: *const Block, pending: *?FileFact) void {
        // A block with a committed copy is the checkpoint writing it, whatever table holds it:
        // the copy is let go once the disk holds the same bytes.
        if (self.shadow_at.get(b)) |s| {
            // Bytes no commit holds: the committed copy stays, for every later read of the block.
            if (!std.mem.eql(u8, &self.shadows[s].data, data)) {
                if (!self.superWrite(b, data)) {
                    if (pending.*) |p| {
                        self.fact(0, p);
                        pending.* = null;
                    }
                    self.gap(.{ .reason = .metadata_outside_journal, .block = b });
                }
                return;
            }
            self.dropShadow(b);
            return;
        }
        if (self.isMetadata(b)) {
            if (!self.superWrite(b, data)) {
                if (pending.*) |p| {
                    self.fact(0, p);
                    pending.* = null;
                }
                self.gap(.{ .reason = .metadata_outside_journal, .block = b });
            }
            return;
        }
        const owner: ?types.FileKey = if (self.owners.lookup(b)) |o| .{ .dev = self.dev, .ino = o.ino, .gen = o.gen } else null;
        const op: types.FileOp = if (owner != null) .write else .unowned;
        if (pending.*) |*p| {
            if (sameInPlaceTarget(p.op, p.file, op, owner)) {
                const last = &p.ranges[p.range_count - 1];
                if (last.start + last.len == b) {
                    last.len += 1;
                    return;
                }
                if (p.range_count < p.ranges.len) {
                    p.ranges[p.range_count] = .{ .start = b, .len = 1 };
                    p.range_count += 1;
                    return;
                }
            }
            self.fact(0, p.*);
        }
        var f: FileFact = .{ .op = op, .file = owner };
        f.ranges[0] = .{ .start = b, .len = 1 };
        f.range_count = 1;
        pending.* = f;
    }

    /// Whether `data`, written in place at `b`, is the kernel's own write of the primary
    /// superblock: `ext4_commit_super()` writes it outside the journal at mount, at unmount and on
    /// errors. It is taken when block 0 holds the superblock, the boot sector before it and the
    /// rest of the block after it are as they were, its checksum holds when the filesystem keeps checksums, and every byte that differs
    /// from the superblock at the start is one of `super_runtime`, or the recovery or orphan
    /// file's bit of the features. Anything else is a gap.
    fn superWrite(self: *const Observer, b: u64, data: *const Block) bool {
        if (b != 0 or self.geo.first_data != 0) return false;
        if (!std.mem.eql(u8, data[0..1024], &self.boot)) return false;
        if (!std.mem.eql(u8, data[2048..block_size], &self.tail_base)) return false;
        const sb = data[1024..2048];
        const base = &self.super_base;
        if (meta_csum.metadataCsum(base) and !meta_csum.superOk(sb)) return false;
        const recover: u32 = ext4.incompat_recover;
        if ((ext4.le32(sb, 0x60) ^ ext4.le32(base, 0x60)) & ~recover != 0) return false;
        const orphan_bit: u32 = if (ext4.le32(base, 0x5C) & ext4.compat_orphan_file != 0) ext4.ro_orphan_present else 0;
        if ((ext4.le32(sb, 0x64) ^ ext4.le32(base, 0x64)) & ~orphan_bit != 0) return false;
        for (sb, base, 0..) |now, was, i| {
            if (now == was) continue;
            if (i >= 0x60 and i < 0x68) continue;
            for (super_runtime) |range| {
                if (i >= range[0] and i < range[1]) break;
            } else return false;
        }
        return true;
    }

    fn isMetadata(self: *Observer, b: u64) bool {
        if (self.isStatic(b)) return true;
        return self.dirs.lookup(b) != null;
    }

    fn dropShadow(self: *Observer, b: u64) void {
        const s = self.shadow_at.get(b) orelse return;
        self.shadow_at.remove(b);
        self.shadow_free.appendAssumeCapacity(s);
    }

    /// The last committed copy of `b`, from the disk when none is kept.
    fn previous(self: *Observer, b: u64, out: *Block) bool {
        if (self.shadow_at.get(b)) |s| {
            out.* = self.shadows[s].data;
            return true;
        }
        self.reader.get(b, out) catch return false;
        return true;
    }

    fn remember(self: *Observer, b: u64, data: *const Block) void {
        if (self.shadow_at.get(b)) |s| {
            self.shadows[s].data = data.*;
            return;
        }
        const s = self.shadow_free.pop() orelse {
            self.gap(.{ .reason = .table_full, .block = b });
            return;
        };
        self.shadows[s] = .{ .block = b, .data = data.* };
        _ = self.shadow_at.put(b, s);
    }

    /// Reads a block as the transaction being applied leaves it: its tags, then the committed
    /// copies, then the disk.
    fn readLayered(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        if (self.txn_at.get(b)) |i| {
            const tag = self.txn.tags[i];
            const copy = get(self, tag.pos) orelse return error.Unreadable;
            jbd2.Txn.dataOf(tag, copy, out);
            return;
        }
        if (self.shadow_at.get(b)) |s| {
            out.* = self.shadows[s].data;
            return;
        }
        return self.reader.get(b, out);
    }

    fn layered(self: *Observer) ext4.Reader {
        return .{ .ctx = self, .read = readLayered };
    }

    // --- Transactions.

    fn apply(self: *Observer, t: *const jbd2.TxnView) void {
        self.created_count = 0;
        // A block revoked was freed: its committed copy is no longer the filesystem's.
        for (t.revokeSlice()) |r| self.dropShadow(r);
        self.txn_at.clear();
        defer self.txn_at.clear();
        for (t.tagSlice(), 0..) |tag, i| _ = self.txn_at.put(tag.fs_block, @intCast(i));
        self.nameTxn(t);
        // Inodes first: a directory's inode names the blocks its entries are in.
        for ([_]bool{ true, false }) |inodes| {
            for (t.tagSlice()) |tag| self.applyTag(t.seq, tag, inodes);
        }
        // An inode taken into use that no name in the transaction named.
        for (self.created[0..self.created_count]) |ino| {
            const n = self.inode(ino) catch continue;
            self.fact(t.seq, .{ .op = .create, .file = .{ .dev = self.dev, .ino = ino, .gen = n.generation }, .mode = n.mode, .size = n.size, .metadata = true });
        }
    }

    /// Takes the names the transaction gives before any fact of it is given: a file's inode and its
    /// data come before the directory block that names it, and a directory's block may come before
    /// its parent's. A name it removes stays until the removal is said, for the inode's own change.
    fn nameTxn(self: *Observer, t: *const jbd2.TxnView) void {
        var data: Block = undefined;
        var old: Block = undefined;
        // The blocks of each directory the transaction changes.
        for (t.tagSlice()) |tag| {
            const first = self.firstInodeOf(tag.fs_block) orelse continue;
            if (!self.txnBlock(tag, &data) or !self.previous(tag.fs_block, &old)) continue;
            const size = self.geo.inode_size;
            for (0..block_size / size) |i| {
                const nb = data[i * size ..][0..size];
                if (std.mem.eql(u8, old[i * size ..][0..size], nb)) continue;
                const n = ext4.Inode.parse(nb) catch continue;
                switch (n.kind()) {
                    .dir => {},
                    .file, .link, .other => continue,
                }
                if (!n.inUse()) continue;
                const got = ext4.extents(&self.geo, &n, self.layered(), self.find_exts, self.find_tree) catch continue;
                // Refused here, it is refused and said again when the inode's change is.
                _ = self.dirs.add(self, t.seq, first + @as(u32, @intCast(i)), n.generation, self.find_exts[0..got.extents]);
            }
        }
        var ob: [block_size / 8]Name = undefined;
        var nb: [block_size / 8]Name = undefined;
        // The names removed first: an inode's new name, in whatever block, is the one that stays.
        for ([_]bool{ false, true }) |added| {
            for (t.tagSlice()) |tag| {
                if (self.firstInodeOf(tag.fs_block) != null) continue;
                const dir = self.dirs.lookup(tag.fs_block) orelse continue;
                if (!self.txnBlock(tag, &data) or !self.previous(tag.fs_block, &old)) continue;
                const olds = ob[0 .. entries(&old, &ob) catch 0];
                const news = nb[0 .. entries(&data, &nb) catch continue];
                if (added) {
                    for (news) |e| if (!has(olds, e)) self.setName(e.ino, dir.ino, e.name);
                } else {
                    for (olds) |o| {
                        if (!has(news, o) and self.name_at.get(o.ino) == null) self.setName(o.ino, dir.ino, o.name);
                    }
                }
            }
        }
    }

    /// The block of `tag` as its transaction leaves it, in `out`; false when it lies outside the
    /// filesystem or is not kept.
    fn txnBlock(self: *Observer, tag: jbd2.Tag, out: *Block) bool {
        if (!self.geo.within(tag.fs_block, 1)) return false;
        const copy = get(self, tag.pos) orelse return false;
        jbd2.Txn.dataOf(tag, copy, out);
        return true;
    }

    fn applyTag(self: *Observer, seq: u32, tag: jbd2.Tag, inodes: bool) void {
        const copy = get(self, tag.pos) orelse return;
        var data: Block = undefined;
        jbd2.Txn.dataOf(tag, copy, &data);
        if (!self.geo.within(tag.fs_block, 1)) {
            if (inodes) self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = seq });
            return;
        }
        const first_ino = self.firstInodeOf(tag.fs_block);
        if ((first_ino != null) != inodes) return;
        var old: Block = undefined;
        const had = self.previous(tag.fs_block, &old);
        if (first_ino) |ino| {
            if (had) self.inodeBlock(seq, tag.fs_block, ino, &old, &data) else self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = seq });
        } else if (self.dirs.lookup(tag.fs_block)) |dir| {
            if (had) self.dirBlock(seq, tag.fs_block, dir.ino, &old, &data) else self.gap(.{ .reason = .structure, .block = tag.fs_block, .commit = seq });
        } else {
            var f: FileFact = .{ .op = .unowned, .metadata = true };
            f.ranges[0] = .{ .start = tag.fs_block, .len = 1 };
            f.range_count = 1;
            self.fact(seq, f);
        }
        self.remember(tag.fs_block, &data);
    }

    /// Inode `ino` as the transaction being applied leaves it.
    fn inode(self: *Observer, ino: u32) Error!ext4.Inode {
        return ext4.readInode(&self.geo, self.layered(), ino);
    }

    fn inodeBlock(self: *Observer, seq: u32, b: u64, first: u32, old: *const Block, new: *const Block) void {
        const size = self.geo.inode_size;
        const per = block_size / size;
        for (0..per) |i| {
            const ob = old[i * size ..][0..size];
            const nb = new[i * size ..][0..size];
            if (std.mem.eql(u8, ob, nb)) continue;
            const o = ext4.Inode.parse(ob) catch continue;
            const n = ext4.Inode.parse(nb) catch continue;
            self.inodeChanged(seq, b, first + @as(u32, @intCast(i)), &o, &n);
        }
    }

    fn inodeChanged(self: *Observer, seq: u32, b: u64, ino: u32, o: *const ext4.Inode, n: *const ext4.Inode) void {
        const key: types.FileKey = .{ .dev = self.dev, .ino = ino, .gen = n.generation };
        const exts = self.learn(seq, ino, n);
        const blocks_moved = !std.mem.eql(u8, &o.iblock, &n.iblock) and n.inUse();
        if (!o.inUse() and n.inUse()) {
            if (self.created_count < self.created.len) {
                self.created[self.created_count] = ino;
                self.created_count += 1;
            } else self.fact(seq, .{ .op = .create, .file = key, .mode = n.mode, .size = n.size, .metadata = true });
        } else {
            const what: types.What = .{
                .size = o.size != n.size,
                .mode = o.mode != n.mode,
                .mtime = o.mtime != n.mtime,
            };
            var f: FileFact = .{ .op = .change, .file = key, .what = what, .mode = n.mode, .size = n.size, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            self.fact(seq, f);
        }
        if (blocks_moved) {
            if (exts) |e| self.blocksChanged(seq, key, n, e);
        }
    }

    /// A change of a file's blocks: the data blocks its extents now hold, as file data, in as
    /// many facts as they need.
    fn blocksChanged(self: *Observer, seq: u32, key: types.FileKey, n: *const ext4.Inode, exts: []const ext4.Extent) void {
        const per = types.limits.ranges_per_fact;
        var at: usize = 0;
        for (0..exts.len / per + 1) |_| {
            var f: FileFact = .{ .op = .change, .file = key, .what = .{ .blocks = true }, .mode = n.mode, .size = n.size };
            const take = @min(per, exts.len - at);
            for (exts[at..][0..take], 0..) |e, i| f.ranges[i] = .{ .start = e.pblk, .len = e.len };
            f.range_count = @intCast(take);
            self.fact(seq, f);
            at += take;
            if (at == exts.len) break;
        }
    }

    /// Learns where a file's data and a directory's entries lie, read through the transaction
    /// being applied; returns its extents, or null when its tree is refused.
    fn learn(self: *Observer, seq: u32, ino: u32, n: *const ext4.Inode) ?[]const ext4.Extent {
        // What the inode held before is no longer its own.
        self.dirs.forget(ino);
        self.owners.forget(ino);
        if (!n.inUse()) return &.{};
        const got = ext4.extents(&self.geo, n, self.layered(), self.exts, self.tree) catch {
            self.gap(.{ .reason = .structure, .commit = seq, .ino = ino });
            return null;
        };
        const exts = self.exts[0..got.extents];
        const held = switch (n.kind()) {
            .dir => self.dirs.add(self, seq, ino, n.generation, exts),
            .file, .link, .other => self.owners.add(self, seq, ino, n.generation, exts),
        };
        if (!held) self.gap(.{ .reason = .table_full, .commit = seq, .ino = ino });
        return exts;
    }

    const Name = struct { ino: u32, name: []const u8 };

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
            if (y.ino == x.ino and std.mem.eql(u8, y.name, x.name)) return true;
        }
        return false;
    }

    fn dirBlock(self: *Observer, seq: u32, b: u64, dir: u32, old: *const Block, new: *const Block) void {
        var ob: [block_size / 8]Name = undefined;
        var nb: [block_size / 8]Name = undefined;
        // A block that held no entries before is one the directory just took: its old bytes are
        // whatever the block held, and none of its entries were there.
        const on = entries(old, &ob) catch 0;
        const nn = entries(new, &nb) catch return self.gap(.{ .reason = .structure, .block = b, .commit = seq });
        self.namesAdded(seq, b, dir, ob[0..on], nb[0..nn]);
        self.namesRemoved(seq, b, dir, ob[0..on], nb[0..nn]);
    }

    fn namesAdded(self: *Observer, seq: u32, b: u64, dir: u32, olds: []const Name, news: []const Name) void {
        for (news) |e| {
            if (has(olds, e)) continue;
            self.setName(e.ino, dir, e.name);
            const entry = self.entryOf(seq, b, dir, e.name) orelse continue;
            // The same inode named before under another name in this block: a rename.
            const moved = for (olds) |o| {
                if (o.ino == e.ino and !has(news, o)) break o;
            } else null;
            const n = self.inode(e.ino) catch {
                self.gap(.{ .reason = .structure, .block = b, .commit = seq });
                continue;
            };
            const key: types.FileKey = .{ .dev = self.dev, .ino = e.ino, .gen = n.generation };
            var f: FileFact = .{ .op = .link, .file = key, .mode = n.mode, .size = n.size, .entry = entry, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            if (moved) |m| {
                f.op = .rename;
                f.old = self.entryOf(seq, b, dir, m.name) orelse continue;
            } else if (self.takeCreated(e.ino)) {
                f.op = .create;
            }
            self.fact(seq, f);
        }
    }

    fn namesRemoved(self: *Observer, seq: u32, b: u64, dir: u32, olds: []const Name, news: []const Name) void {
        for (olds) |o| {
            if (has(news, o)) continue;
            self.clearName(o.ino, dir, o.name);
            // A name moved within the block was said as a rename.
            const renamed = for (news) |e| {
                if (e.ino == o.ino and !has(olds, e)) break true;
            } else false;
            if (renamed) continue;
            const entry = self.entryOf(seq, b, dir, o.name) orelse continue;
            const n = self.inode(o.ino) catch {
                self.gap(.{ .reason = .structure, .block = b, .commit = seq });
                continue;
            };
            var f: FileFact = .{ .op = .unlink, .file = .{ .dev = self.dev, .ino = o.ino, .gen = n.generation }, .entry = entry, .metadata = true };
            f.ranges[0] = .{ .start = b, .len = 1 };
            f.range_count = 1;
            self.fact(seq, f);
        }
    }

    fn entryOf(self: *Observer, seq: u32, b: u64, dir: u32, name: []const u8) ?types.Entry {
        const n = types.Name.of(name) catch {
            self.gap(.{ .reason = .name_too_long, .block = b, .commit = seq });
            return null;
        };
        return .{ .parent = dir, .name = n };
    }

    fn takeCreated(self: *Observer, ino: u32) bool {
        for (self.created[0..self.created_count], 0..) |c, i| {
            if (c != ino) continue;
            self.created[i] = self.created[self.created_count - 1];
            self.created_count -= 1;
            return true;
        }
        return false;
    }

    // --- Names and paths.

    /// Inode `ino` is named `name` in directory `dir`: the last name given wins. With no room, the
    /// name given longest ago goes.
    fn setName(self: *Observer, ino: u32, dir: u32, name: []const u8) void {
        if (name.len > 255) return;
        self.setParent(ino, dir);
        const at = self.name_at.get(ino) orelse blk: {
            const s = self.name_free.pop() orelse oldest: {
                if (self.names.len == 0) return;
                const o = self.name_oldest;
                self.name_oldest = @intCast((@as(usize, o) + 1) % self.names.len);
                self.name_at.remove(self.names[o].ino);
                break :oldest o;
            };
            _ = self.name_at.put(ino, s);
            break :blk s;
        };
        const r = &self.names[at];
        r.ino = ino;
        r.parent = dir;
        r.len = @intCast(name.len);
        @memcpy(r.name[0..name.len], name);
    }

    fn clearName(self: *Observer, ino: u32, dir: u32, name: []const u8) void {
        const at = self.name_at.get(ino) orelse return;
        const r = &self.names[at];
        if (r.parent != dir or !std.mem.eql(u8, r.name[0..r.len], name)) return;
        self.name_at.remove(ino);
        self.name_free.appendAssumeCapacity(at);
    }

    fn setParent(self: *Observer, ino: u32, dir: u32) void {
        self.parents[ino & (self.parents.len - 1)] = .{ .ino = ino, .dir = dir };
    }

    /// The name of inode `ino`: the one kept, or the one the disk holds, kept from then on. Null
    /// when no directory read names it. It is good until the next call.
    fn nameOf(self: *Observer, ino: u32) ?*const NameRec {
        if (self.name_at.get(ino)) |i| return &self.names[i];
        var tried = self.parentSeen(ino);
        if (tried) |dir| if (self.nameIn(dir, ino)) |r| return r;
        if (self.parentOfDir(ino)) |dir| return self.nameIn(dir, ino);
        // Any other file says nowhere which directory names it: the directories are walked, once.
        var left: usize = walk_step_max;
        while (self.walk_ino <= self.geo.inodes_count and left > 0) {
            left -|= self.walkBlock();
            const dir = self.parentSeen(ino) orelse continue;
            if (tried == dir) continue;
            if (self.nameIn(dir, ino)) |r| return r;
            tried = dir;
        }
        return null;
    }

    /// The directory inode `ino` was last seen named in, if it is remembered.
    fn parentSeen(self: *const Observer, ino: u32) ?u32 {
        const p = self.parents[ino & (self.parents.len - 1)];
        return if (p.ino == ino and ino != 0) p.dir else null;
    }

    /// The directory that holds directory `ino`, as its ".." says; null when it is no directory.
    fn parentOfDir(self: *Observer, ino: u32) ?u32 {
        const n = self.inode(ino) catch return null;
        var b: Block = undefined;
        const exts = self.dirExtents(&n) orelse return null;
        if (exts.len == 0 or exts[0].lblk != 0) return null;
        self.layered().get(exts[0].pblk, &b) catch return null;
        // "." is the first entry, 12 bytes long, and ".." the second.
        if (ext4.le16(&b, 4) != 12 or b[18] != 2 or !std.mem.eql(u8, b[20..22], "..")) return null;
        return ext4.le32(&b, 12);
    }

    /// The extents of `n`, in `find_exts`, when it is a directory in use whose tree reads.
    fn dirExtents(self: *Observer, n: *const ext4.Inode) ?[]const ext4.Extent {
        switch (n.kind()) {
            .dir => {},
            .file, .link, .other => return null,
        }
        if (!n.inUse()) return null;
        const got = ext4.extents(&self.geo, n, self.layered(), self.find_exts, self.find_tree) catch return null;
        return self.find_exts[0..got.extents];
    }

    /// The name directory `dir` holds for inode `ino`, kept from then on.
    fn nameIn(self: *Observer, dir: u32, ino: u32) ?*const NameRec {
        const n = self.inode(dir) catch return null;
        var b: Block = undefined;
        var left: usize = dir_read_max;
        for (self.dirExtents(&n) orelse return null) |e| {
            for (0..@min(e.len, left)) |i| {
                self.layered().get(e.pblk + i, &b) catch continue;
                var it: ext4.Dirents = .{ .block = &b };
                while (it.next() catch null) |d| {
                    if (d.ino != ino) continue;
                    self.setName(ino, dir, d.name);
                    return &self.names[self.name_at.get(ino) orelse return null];
                }
            }
            left -|= e.len;
        }
        return null;
    }

    /// Reads one block of the inode tables and remembers, for each entry of the directories in
    /// it, which directory names it; returns the blocks read. The tables are read in order, so
    /// the walk needs no list of the directories still to read.
    fn walkBlock(self: *Observer) usize {
        const per = block_size / self.geo.inode_size;
        const first: u32 = @intCast(self.walk_ino);
        const group = self.geo.groups[(first - 1) / self.geo.ipg];
        const in_group = (first - 1) % self.geo.ipg;
        // Inodes the group says were never used.
        if (group.flags & ext4.bg_inode_uninit != 0 or in_group >= self.geo.ipg -| group.unused) {
            self.walk_ino += self.geo.ipg - in_group;
            return 1;
        }
        self.walk_ino += per;
        var table: Block = undefined;
        self.layered().get(group.itable + in_group / per, &table) catch return 1;
        var read: usize = 1;
        var b: Block = undefined;
        for (0..per) |i| {
            const dir = first + @as(u32, @intCast(i));
            const n = ext4.Inode.parse(table[i * self.geo.inode_size ..][0..self.geo.inode_size]) catch continue;
            var left: usize = dir_read_max;
            for (self.dirExtents(&n) orelse continue) |e| {
                for (0..@min(e.len, left)) |k| {
                    read += 1;
                    self.layered().get(e.pblk + k, &b) catch continue;
                    var it: ext4.Dirents = .{ .block = &b };
                    while (it.next() catch null) |d| self.setParent(d.ino, dir);
                }
                left -|= e.len;
            }
        }
        return read;
    }

    /// The path of inode `ino`, built from its end in `out` and never longer than it. An inode no
    /// directory names, on the way to the root, gives `<orphan INO>` in its place; a path that would not fit, as a loop of directories would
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
            if (at < mark_max + 1 + r.len) return mark(out, at, "deep", cur);
            at -= r.len;
            @memcpy(out[at..][0..r.len], r.name[0..r.len]);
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

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const image = @import("image.zig");

const Recorder = struct {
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

const MemReader = struct {
    img: []const u8,
    fn read(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        if (b >= self.img.len / block_size) return error.Unreadable;
        out.* = self.img[@intCast(b * block_size)..][0..block_size].*;
    }
    pub fn reader(self: *MemReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

test "a file made, written and renamed is said as facts of its transaction" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    var mr: MemReader = .{ .img = disk };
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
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
    try j.checkpoint(logical, disk, &.{ image.inodeBlock(11), image.root_block }, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    const r = rec.find(.rename).?;
    try testing.expectEqualStrings("plan.txt", r.entry.?.name.slice());
    try testing.expectEqualStrings("notes.txt", r.old.?.name.slice());

    // A journal block of the transaction already applied, written again: a gap.
    rec.events.clearRetainingCapacity();
    const pos = touched.items[touched.items.len - 1];
    obs.written(pos, disk[pos * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
}

test "a torn transaction is a gap, and the log is followed again" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    var mr: MemReader = .{ .img = disk };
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 1), rec.gaps());
    image.setBlockUsed(logical, 41, true);
    touched.clearRetainingCapacity();
    try j.commit(logical, disk, &.{image.bbitmap_block}, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 2), rec.gaps());
    try testing.expect(rec.find(.unowned) != null);
}

/// A formatted disk the observer follows live, the guest's view of it, and what was written.
const Rig = struct {
    disk: []u8,
    logical: []u8,
    mr: MemReader,
    rec: Recorder,
    touched: std.ArrayList(u64) = .empty,

    fn init(blocks: usize, csum: bool) !*Rig {
        const gpa = testing.allocator;
        const r = try gpa.create(Rig);
        r.* = .{ .disk = try gpa.alloc(u8, blocks * block_size), .logical = undefined, .mr = undefined, .rec = .{ .gpa = gpa } };
        try image.format(r.disk, csum);
        r.logical = try gpa.dupe(u8, r.disk);
        r.mr = .{ .img = r.disk };
        return r;
    }

    /// The guest's view starts again from the disk, after the test changed the disk itself.
    fn sync(r: *Rig) void {
        @memcpy(r.logical, r.disk);
    }

    fn deinit(r: *Rig) void {
        const gpa = testing.allocator;
        gpa.free(r.disk);
        gpa.free(r.logical);
        r.rec.events.deinit(gpa);
        r.touched.deinit(gpa);
        gpa.destroy(r);
    }

    fn observer(r: *Rig, limits: Limits) !Observer {
        return Observer.init(testing.allocator, r.mr.reader(), r.rec.sink(), 7, limits);
    }

    /// Feeds every block touched since the last feed, but those in `skip`.
    fn feed(r: *Rig, obs: *Observer, skip: []const u64) void {
        for (r.touched.items) |b| {
            if (std.mem.indexOfScalar(u64, skip, b) != null) continue;
            obs.written(b, r.disk[@intCast(b * block_size)..][0..block_size]);
        }
        r.touched.clearRetainingCapacity();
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
    obs.written(image.journal_block + 10, &junk);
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
    // Linux starts a clean journal at s_sequence + 1; the superblock's rewrite is not seen.
    var j: image.Journal = .{ .seq = 2 };
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(11), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{image.journal_block});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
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
fn bigJournal(r: *Rig, len: u16) !image.Log {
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
    obs.written(61, &d);
    const w = r.rec.find(.write).?;
    try testing.expectEqual(@as(u64, 11), w.file.?.ino);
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
    obs.written(32, &d);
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

test "a path past 4096 bytes starts again at the inode it cannot name, and a loop is deep" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .names = 64 });
    defer obs.deinit();
    var buf: [path_max]u8 = undefined;
    // 50 directories of 100-byte names, each in the one before: 5050 bytes from the root.
    const long: [100]u8 = @splat('n');
    obs.setName(100, root_ino, &long);
    for (101..150) |ino| obs.setName(@intCast(ino), @intCast(ino - 1), &long);
    const p = obs.path(149, &buf);
    try testing.expect(p.len <= path_max);
    try testing.expect(std.mem.startsWith(u8, p, "<deep "));
    try testing.expect(std.mem.endsWith(u8, p, "/" ++ long));
    // The mark names the inode whose name did not fit, and the rest is the path below it.
    const close = std.mem.indexOfScalar(u8, p, '>').?;
    const ino = try std.fmt.parseInt(u32, p["<deep ".len..close], 10);
    try testing.expectEqual((149 - ino) * 101, p.len - close - 1);
    // Two directories each in the other.
    obs.setName(200, 201, "a");
    obs.setName(201, 200, "b");
    try testing.expect(std.mem.startsWith(u8, obs.path(200, &buf), "<deep "));
    // A name the observer saw removed is no longer on the way.
    obs.setName(300, root_ino, "x");
    obs.setName(301, 300, "y");
    obs.clearName(300, root_ino, "x");
    try testing.expectEqualStrings("<orphan 300>/y", obs.path(301, &buf));
    // A full table keeps what it holds.
    for (400..500) |i| obs.setName(@intCast(i), root_ino, "z");
    try testing.expect(obs.name_free.items.len == 0);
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
    var said: PathSink = .{};
    defer said.text.deinit(gpa);
    var obs = try Observer.init(gpa, r.mr.reader(), said.sink(), 7, .{});
    defer obs.deinit();
    said.obs = &obs;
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
    var obs = try r.observer(.{ .names = 2 });
    defer obs.deinit();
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

test "a file's name is the one its directory holds now: a rename and a removal are never said by the name before" {
    const gpa = testing.allocator;
    const r = try Rig.init(64, true);
    defer r.deinit();
    try image.makeDir(r.disk, 11, 40, image.root_ino, image.root_block, "a");
    try image.makeFile(r.disk, 13, 30, 40, "old", "x");
    r.sync();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/a/old", obs.path(13, &buf));
    var j: image.Journal = .{};
    // Moved to the root under another name.
    image.removeEntry(r.logical, 40, "old");
    try image.addEntry(r.logical, image.root_block, 13, "moved", 1);
    try j.commit(r.logical, r.disk, &.{ 40, image.root_block }, &r.touched, gpa);
    r.feed(&obs, &.{});
    try testing.expectEqualStrings("/moved", obs.path(13, &buf));
    image.removeEntry(r.logical, image.root_block, "moved");
    try j.commit(r.logical, r.disk, &.{image.root_block}, &r.touched, gpa);
    r.feed(&obs, &.{});
    try testing.expectEqualStrings("<orphan 13>", obs.path(13, &buf));
}

test "known runs never overlap, a newer claim takes the blocks, and the oldest file goes first" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{ .owners = 3 });
    defer obs.deinit();
    const k = &obs.owners;
    try testing.expect(k.add(&obs, 1, 20, 1, &.{ .{ .lblk = 0, .pblk = 100, .len = 10 }, .{ .lblk = 10, .pblk = 200, .len = 5 } }));
    try testing.expectEqual(@as(u32, 20), k.lookup(204).?.ino);
    try testing.expect(k.lookup(205) == null);
    // File 21 takes 105..110 from file 20, which keeps 200..205.
    try testing.expect(k.add(&obs, 1, 21, 1, &.{.{ .lblk = 0, .pblk = 105, .len = 5 }}));
    try testing.expectEqual(@as(u32, 21), k.lookup(107).?.ino);
    try testing.expect(k.lookup(100) == null);
    try testing.expectEqual(@as(u32, 20), k.lookup(200).?.ino);
    // File 20 was used last: file 21 is the one forgotten for 22's two runs, and said.
    const gaps = r.rec.gaps();
    try testing.expect(k.add(&obs, 1, 22, 1, &.{ .{ .lblk = 0, .pblk = 300, .len = 1 }, .{ .lblk = 1, .pblk = 400, .len = 1 } }));
    try testing.expectEqual(gaps + 1, r.rec.gaps());
    try testing.expect(k.lookup(107) == null);
    try testing.expectEqual(@as(u32, 20), k.lookup(204).?.ino);
    // More runs than the table holds is refused, and nothing leaks.
    try testing.expect(!k.add(&obs, 1, 23, 1, &.{ .{ .lblk = 0, .pblk = 1, .len = 1 }, .{ .lblk = 1, .pblk = 3, .len = 1 }, .{ .lblk = 2, .pblk = 5, .len = 1 }, .{ .lblk = 3, .pblk = 7, .len = 1 } }));
    k.forget(20);
    k.forget(22);
    try testing.expectEqual(@as(usize, 3), k.run_free.items.len);
    try testing.expectEqual(@as(usize, 3), k.file_free.items.len);
    try testing.expectEqual(@as(usize, 0), k.count);
}

test {
    _ = @import("observer_fuzz_test.zig");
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
    obs.written(image.root_block, &forged);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.metadata_outside_journal));
    // The next commit is read against the committed copy: one name made, none removed.
    r.rec.events.clearRetainingCapacity();
    try r.makeFile(13, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(13), image.root_block }, &r.touched, testing.allocator);
    r.feed(&obs, &.{});
    try testing.expectEqual(@as(usize, 1), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.facts(.unlink));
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
    // The next transaction's blocks land, then the superblock says the log is empty, then the
    // commit block lands.
    try r.makeFile(12, "b", 31);
    try j.commit(r.logical, r.disk, &.{ image.inodeBlock(12), image.root_block }, &r.touched, testing.allocator);
    const commit_block = r.touched.items[r.touched.items.len - 1];
    r.feed(&obs, &.{ commit_block, image.journal_block });
    var jsb = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, jsb[0x1C..0x20], 0, .big);
    obs.written(image.journal_block, &jsb);
    obs.written(commit_block, r.disk[commit_block * block_size ..][0..block_size]);
    try testing.expectEqual(@as(usize, 2), r.facts(.create));
    try testing.expectEqual(@as(usize, 0), r.rec.gaps());
}

test "a journal superblock that moves the next sequence of a fresh log is a gap" {
    const r = try Rig.init(64, true);
    defer r.deinit();
    var obs = try r.observer(.{});
    defer obs.deinit();
    var jsb = r.disk[image.journal_block * block_size ..][0..block_size].*;
    std.mem.writeInt(u32, jsb[0x18..0x1C], 500, .big);
    obs.written(image.journal_block, &jsb);
    try testing.expectEqual(@as(usize, 1), r.gapsOf(.resync));
}

test "every transaction applied is said as a commit, one that changed nothing the observer says too" {
    const gpa = testing.allocator;
    const disk = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(disk);
    try image.format(disk, true);
    var mr: MemReader = .{ .img = disk };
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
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
    var mr: MemReader = .{ .img = disk };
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
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    const expected = obs.next_seq;
    // Two transactions commit and are written in place unseen: the superblock says the log is
    // empty from two sequences on.
    rec.events.clearRetainingCapacity();
    touched.clearRetainingCapacity();
    j.seq = expected + 2;
    try j.checkpoint(logical, disk, &.{}, &touched, gpa);
    for (touched.items) |b| obs.written(b, disk[b * block_size ..][0..block_size]);
    var gap_commit: ?types.Tid = null;
    for (rec.events.items) |e| switch (e) {
        .gap => |g| gap_commit = g.commit,
        .fact, .commit => {},
    };
    try testing.expectEqual(@as(?types.Tid, expected), gap_commit);
    try testing.expectEqual(expected + 2, obs.next_seq);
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
        obs.written(0, &b0);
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
