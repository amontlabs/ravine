//! The files of a computer's folder and how a checkpoint is read from them.
//!
//! - `disk.raw`: the live disk.
//! - `ckpt-ID.data` and `ckpt-ID.idx`: the delta opened at checkpoint ID's moment. It holds the
//!   bytes each block had at that moment, copied before the first write to it after the moment.
//! - `base-ID.raw`: the live disk as it was when a restore replaced it, ID being the restore's
//!   save. The deltas up to ID were taken over that disk: a restore starts a new segment.
//! - `restore.tmp` and `restore.marker`: a restore under way (`restore.zig`).
//! - `fork-ID.tmp` and `fork-ID.raw`: a fork's disk being made, and made (`fork.zig`).
//! - `journal.place`, and `journal.tmp` as it is written: whether the log on the disk was followed
//!   (`journal_place.zig`). A fork begins with an empty log and one of its own.
//! - `power.cut`: that the computer's power was cut before it had shut down, for its next start to
//!   put in its record.
//! - `flush.failed`: what a flush failed to put on the drive, for the next start (`unflushed.zig`).
//!
//! Checkpoint k reads as its segment's disk (the base that ends the segment, or `disk.raw` for the
//! last) with every delta of the segment from k on laid over it, the oldest winning for each block.
//! A delta that holds no copy may be gone: no block changed in its time.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const crc = @import("crc.zig");

const StorageIo = io_mod.StorageIo;
const Error = io_mod.Error;
const block_size = index.block_size;

pub const disk_name = "disk.raw";
pub const restore_tmp = "restore.tmp";
pub const restore_marker = "restore.marker";
pub const journal_place = "journal.place";
pub const journal_place_tmp = "journal.tmp";
pub const power_cut = "power.cut";
pub const flush_failed = "flush.failed";

/// The most deltas a folder holds.
pub const deltas_max = 256;
/// The most bases a folder holds: one per restore whose save is kept.
pub const bases_max = 128;
/// The most forks, made or being made, a folder holds.
pub const forks_max = 128;

comptime {
    // Every file a folder within these bounds holds fits in one listing of it.
    if (2 * deltas_max + bases_max + 2 * forks_max + 6 > io_mod.names_max) @compileError("a folder's listing is too small for its bounds");
}
/// The largest disk, in blocks: 64 GiB.
pub const disk_blocks_max = 1 << 24;
/// Entries one index may hold for each block of the disk: a block copied again after a failed
/// batch, or a merge, adds one.
pub const entries_per_block_max = 8;

pub const ChainError = Error || error{
    /// The folder holds more deltas or bases than a chain keeps.
    TooMany,
    /// An index is longer than any history of the disk could make it.
    Damaged,
    OutOfMemory,
};

pub fn Fmt(comptime fmt: []const u8) type {
    return struct {
        pub fn name(buf: *[io_mod.name_max]u8, id: u64) []const u8 {
            return std.fmt.bufPrint(buf, fmt, .{id}) catch |err| switch (err) {
                error.NoSpaceLeft => buf[0..0],
            };
        }
    };
}

pub const data_name = Fmt("ckpt-{d:0>12}.data").name;
pub const idx_name = Fmt("ckpt-{d:0>12}.idx").name;
pub const base_name = Fmt("base-{d:0>12}.raw").name;
pub const fork_tmp = Fmt("fork-{d:0>12}.tmp").name;
pub const fork_raw = Fmt("fork-{d:0>12}.raw").name;

/// The number in `name` between `prefix` and `suffix`, or null when it is not such a name.
pub fn idOf(name: []const u8, prefix: []const u8, suffix: []const u8) ?u64 {
    if (name.len < prefix.len + 12 + suffix.len) return null;
    if (!std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, suffix)) return null;
    const digits = name[prefix.len .. name.len - suffix.len];
    // The writer pads to at least twelve digits. Longer IDs have no padding.
    if (digits.len > 12 and digits[0] == '0') return null;
    for (digits) |d| if (d < '0' or d > '9') return null;
    return std.fmt.parseInt(u64, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// The deltas and bases of a folder, each list ascending.
pub const Chain = struct {
    deltas: [deltas_max]u64 = undefined,
    delta_count: usize = 0,
    bases: [bases_max]u64 = undefined,
    base_count: usize = 0,

    pub fn deltaIds(self: *const Chain) []const u64 {
        return self.deltas[0..self.delta_count];
    }

    pub fn baseIds(self: *const Chain) []const u64 {
        return self.bases[0..self.base_count];
    }

    /// Reads the folder. A delta is listed when its index is there: data with no index holds no
    /// entry, and the store removes it.
    pub fn load(s: StorageIo) ChainError!Chain {
        var names: io_mod.Names = .{};
        try s.list(&names);
        var chain: Chain = .{};
        for (names.slice()) |*n| {
            if (idOf(n.slice(), "ckpt-", ".idx")) |id| {
                if (chain.delta_count == deltas_max) return error.TooMany;
                chain.deltas[chain.delta_count] = id;
                chain.delta_count += 1;
            } else if (idOf(n.slice(), "base-", ".raw")) |id| {
                if (chain.base_count == bases_max) return error.TooMany;
                chain.bases[chain.base_count] = id;
                chain.base_count += 1;
            }
        }
        std.mem.sort(u64, chain.deltas[0..chain.delta_count], {}, std.sort.asc(u64));
        std.mem.sort(u64, chain.bases[0..chain.base_count], {}, std.sort.asc(u64));
        return chain;
    }

    pub fn newestDelta(self: *const Chain) ?u64 {
        if (self.delta_count == 0) return null;
        return self.deltas[self.delta_count - 1];
    }

    pub fn newestBase(self: *const Chain) ?u64 {
        if (self.base_count == 0) return null;
        return self.bases[self.base_count - 1];
    }

    /// Where checkpoint `id` is read from: its segment's disk and the deltas laid over it.
    pub const Source = struct {
        /// The base that ends the segment, or null for `disk.raw`.
        base: ?u64,
        deltas: []const u64,
    };

    pub fn sourceOf(self: *const Chain, id: u64) Source {
        var base: ?u64 = null;
        for (self.baseIds()) |b| {
            if (b >= id) {
                base = b;
                break;
            }
        }
        var first: usize = self.delta_count;
        var last: usize = self.delta_count;
        for (self.deltaIds(), 0..) |d, i| {
            if (d >= id and first == self.delta_count) first = i;
            if (base) |b| {
                if (d > b) {
                    last = i;
                    break;
                }
            }
        }
        if (first > last) first = last;
        return .{ .base = base, .deltas = self.deltas[first..last] };
    }
};

/// Where a checkpoint's blocks go: a file or a buffer.
pub const Sink = union(enum) {
    /// A disk (`applyToFile`).
    file: *FileRun,
    buffer: []u8,
    /// Nowhere: the blocks that read whole are only marked in `done`.
    none,
    /// Appended to another delta, data then entry (`thin.zig`).
    append: *Append,

    fn put(self: Sink, s: StorageIo, block: u64, bytes: *const [block_size]u8) Error!void {
        switch (self) {
            .file => |run| try run.put(s, block, bytes),
            .buffer => |buf| {
                const at = block * block_size;
                if (at >= buf.len) return error.Failed;
                const n = @min(bytes.len, buf.len - at);
                @memcpy(buf[@intCast(at)..][0..n], bytes[0..n]);
            },
            .none => {},
            .append => |a| try a.put(s, block, bytes),
        }
    }
};

/// A disk that blocks are laid over: blocks that follow one another are written together.
const FileRun = struct {
    file: io_mod.Handle,
    /// `buf` holds `len` bytes to write from block `first` on.
    first: u64 = 0,
    len: usize = 0,
    buf: [32 * block_size]u8 = undefined,

    fn put(self: *FileRun, s: StorageIo, block: u64, bytes: *const [block_size]u8) Error!void {
        if (self.len == self.buf.len or block != self.first + self.len / block_size) try self.finish(s);
        if (self.len == 0) self.first = block;
        self.buf[self.len..][0..block_size].* = bytes.*;
        self.len += block_size;
    }

    /// Writes what is held.
    fn finish(self: *FileRun, s: StorageIo) Error!void {
        if (self.len == 0) return;
        try s.pwrite(self.file, self.buf[0..self.len], self.first * block_size);
        self.len = 0;
    }
};

/// The end of a delta that blocks are appended to, buffered into contiguous data and entry writes.
pub const Append = struct {
    pub const data_cap = 64;
    pub const idx_cap = 128;

    data: io_mod.Handle,
    idx: io_mod.Handle,
    data_off: u64,
    idx_off: u64,
    batch: u32,
    data_len: usize = 0,
    idx_len: usize = 0,
    data_buf: [data_cap * block_size]u8 = undefined,
    idx_buf: [idx_cap * index.entry_size]u8 = undefined,

    fn put(self: *Append, s: StorageIo, block: u64, bytes: []const u8) Error!void {
        const zero_blk = index.isZero(bytes);
        if (self.idx_len == idx_cap or (!zero_blk and self.data_len == data_cap)) {
            try self.finish(s);
        }
        var off: u64 = index.zero;
        var dcrc: u32 = index.zero_crc;
        if (!zero_blk) {
            off = self.data_off + self.data_len * block_size;
            dcrc = crc.of(bytes);
            @memcpy(self.data_buf[self.data_len * block_size ..][0..block_size], bytes);
            self.data_len += 1;
        }
        const e: index.Entry = .{ .batch = self.batch, .block = block, .off = off, .data_crc = dcrc };
        self.idx_buf[self.idx_len * index.entry_size ..][0..index.entry_size].* = e.encode();
        self.idx_len += 1;
    }

    /// Flushes any buffered data blocks first, then buffered index entries.
    pub fn finish(self: *Append, s: StorageIo) Error!void {
        if (self.data_len > 0) {
            const bytes = self.data_len * block_size;
            try s.pwrite(self.data, self.data_buf[0..bytes], self.data_off);
            self.data_off += bytes;
            self.data_len = 0;
        }
        if (self.idx_len > 0) {
            const bytes = self.idx_len * index.entry_size;
            try s.pwrite(self.idx, self.idx_buf[0..bytes], self.idx_off);
            self.idx_off += bytes;
            self.idx_len = 0;
        }
    }
};

/// Lays the deltas over the sink, the oldest winning for each block, and only entries that
/// read whole. `done` holds a bit per block of the disk and is cleared first. Returns the blocks
/// written.
pub fn apply(
    s: StorageIo,
    deltas: []const u64,
    disk_blocks: u64,
    done: *std.DynamicBitSetUnmanaged,
    sink: Sink,
    trust: bool,
) ChainError!u64 {
    if (disk_blocks > disk_blocks_max or done.bit_length < disk_blocks) return error.Damaged;
    done.unsetAll();
    var written: u64 = 0;
    for (deltas) |id| {
        var nb: [io_mod.name_max]u8 = undefined;
        const idx = s.open(idx_name(&nb, id)) catch |err| switch (err) {
            error.NotFound => continue,
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
        defer s.close(idx);
        const data = s.open(data_name(&nb, id)) catch |err| switch (err) {
            // An index without its data names nothing that can be read.
            error.NotFound => continue,
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
        defer s.close(data);
        written += try applyOne(s, idx, data, disk_blocks, done, sink, trust, null);
    }
    return written;
}

/// Lays the deltas over the disk in `file`, as `apply` does.
pub fn applyToFile(gpa: std.mem.Allocator, s: StorageIo, deltas: []const u64, disk_blocks: u64, file: io_mod.Handle, trust: bool) ChainError!void {
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, @intCast(disk_blocks));
    defer done.deinit(gpa);
    var run: FileRun = .{ .file = file };
    _ = try apply(s, deltas, disk_blocks, &done, .{ .file = &run }, trust);
    try run.finish(s);
}

/// Lays one delta over the sink: each entry that reads whole and whose block no earlier entry
/// gave. Returns the blocks written.
pub fn applyOne(
    s: StorageIo,
    idx: io_mod.Handle,
    data: io_mod.Handle,
    disk_blocks: u64,
    done: *std.DynamicBitSetUnmanaged,
    sink: Sink,
    trust: bool,
    /// Entries of this batch count as absent: a merge's own appends, which a merge run again
    /// writes once more.
    skip_batch: ?u32,
) ChainError!u64 {
    const idx_len = try s.size(idx);
    var ahead: Ahead = .{ .data = data, .data_len = try s.size(data) };
    const count = idx_len / index.entry_size;
    if (count > disk_blocks * entries_per_block_max + 64) return error.Damaged;
    var written: u64 = 0;
    var chunk: [index.entry_size * 128]u8 = undefined;
    var at: u64 = 0;
    while (at < count) {
        const n: usize = @intCast(@min(128, count - at));
        const entries = chunk[0 .. n * index.entry_size];
        try s.preadExact(idx, entries, at * index.entry_size);
        for (0..n) |i| {
            const e = index.Entry.decode(entries[i * index.entry_size ..][0..index.entry_size], trust) orelse continue;
            if (skip_batch) |sb| {
                if (e.batch == sb) continue;
            }
            if (e.block >= disk_blocks) continue;
            if (done.isSet(@intCast(e.block))) continue;
            const block = if (e.off == index.zero or (trust and !e.offsetFits(ahead.data_len)))
                &index.zero_block
            else if (e.offsetFits(ahead.data_len))
                try ahead.get(s, e.off, entries[(i + 1) * index.entry_size ..])
            else
                continue;
            if (!trust and e.data_crc != if (e.off == index.zero) index.zero_crc else crc.of(block)) continue;
            try sink.put(s, e.block, block);
            done.set(@intCast(e.block));
            written += 1;
        }
        at += n;
    }
    return written;
}

/// Reads a delta's data blocks, those the next entries name with them when they follow one
/// another, as the copies of a run of blocks do.
const Ahead = struct {
    data: io_mod.Handle,
    data_len: u64,
    /// `buf` holds `len` bytes of the data from `off`.
    off: u64 = 0,
    len: usize = 0,
    buf: [32 * block_size]u8 = undefined,

    /// The block at `off`, which lies in the file. `next` holds the entries after its own.
    fn get(self: *Ahead, s: StorageIo, off: u64, next: []const u8) Error!*const [block_size]u8 {
        if (off < self.off or off - self.off >= self.len) {
            self.len = 0;
            var end = off + block_size;
            var at: usize = 0;
            while (at < next.len) : (at += index.entry_size) {
                const o = index.Entry.offsetOf(next[at..][0..index.entry_size]);
                if (o == index.zero) continue;
                if (o != end or end - off == self.buf.len or self.data_len - end < block_size) break;
                end += block_size;
            }
            var len: usize = @intCast(end - off);
            s.preadExact(self.data, self.buf[0..len], off) catch |err| {
                if (len == block_size) return err;
                // A block after the one asked for may be one that nothing needs: a second copy of
                // a block, passed over. Only the one asked for says whether the read failed.
                len = block_size;
                try s.preadExact(self.data, self.buf[0..len], off);
            };
            self.off = off;
            self.len = len;
        }
        return self.buf[@intCast(off - self.off)..][0..block_size];
    }
};

/// The checkpoint's whole image, into a caller-supplied buffer and bitset (`image.len ==
/// disk_blocks * block_size`, `done.bit_length >= disk_blocks`).
pub fn readImageInto(
    s: StorageIo,
    id: u64,
    disk_blocks: u64,
    image: []u8,
    done: *std.DynamicBitSetUnmanaged,
    trust: bool,
) ChainError!void {
    if (disk_blocks > disk_blocks_max or image.len != disk_blocks * block_size or done.bit_length < disk_blocks) return error.Damaged;
    const chain = try Chain.load(s);
    const src = chain.sourceOf(id);
    var nb: [io_mod.name_max]u8 = undefined;
    const name = if (src.base) |b| base_name(&nb, b) else disk_name;
    const h = try s.open(name);
    defer s.close(h);
    @memset(image, 0);
    _ = try s.pread(h, image, 0);
    _ = try apply(s, src.deltas, disk_blocks, done, .{ .buffer = image }, trust);
}

/// The checkpoint's whole image, in memory: for the simulator and the tests, whose disks are
/// small.
pub fn readImage(gpa: std.mem.Allocator, s: StorageIo, id: u64, disk_blocks: u64, trust: bool) ChainError![]u8 {
    if (disk_blocks > disk_blocks_max) return error.Damaged;
    const len: usize = @intCast(disk_blocks * block_size);
    const image = try gpa.alloc(u8, len);
    errdefer gpa.free(image);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, @intCast(disk_blocks));
    defer done.deinit(gpa);
    try readImageInto(s, id, disk_blocks, image, &done, trust);
    return image;
}

test "names and ids" {
    var nb: [io_mod.name_max]u8 = undefined;
    try std.testing.expectEqualStrings("ckpt-000000000042.idx", idx_name(&nb, 42));
    try std.testing.expectEqual(@as(?u64, 42), idOf("ckpt-000000000042.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-00000000004x.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-42.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-0000000000042.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-18446744073709551616.idx", "ckpt-", ".idx"));
}

test "the chain opens checkpoint and base files whose IDs have more than twelve digits" {
    var sim = io_mod.SimStorageIo.init(std.testing.allocator, 1);
    defer sim.deinit();
    const ids = [_]u64{ 999_999_999_999, 1_000_000_000_000, std.math.maxInt(u64) };
    var name: [io_mod.name_max]u8 = undefined;
    for (ids) |id| {
        try sim.writeDurable(idx_name(&name, id), "");
        try sim.writeDurable(base_name(&name, id), "");
    }
    const chain = try Chain.load(sim.storage());
    try std.testing.expectEqualSlices(u64, &ids, chain.deltaIds());
    try std.testing.expectEqualSlices(u64, &ids, chain.baseIds());
}

test "a checkpoint reads from its segment" {
    var c: Chain = .{};
    for ([_]u64{ 1, 2, 3, 5, 6 }) |d| {
        c.deltas[c.delta_count] = d;
        c.delta_count += 1;
    }
    c.bases[0] = 3;
    c.base_count = 1;
    const a = c.sourceOf(2);
    try std.testing.expectEqual(@as(?u64, 3), a.base);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3 }, a.deltas);
    const b = c.sourceOf(5);
    try std.testing.expectEqual(@as(?u64, null), b.base);
    try std.testing.expectEqualSlices(u64, &.{ 5, 6 }, b.deltas);
    const d = c.sourceOf(4);
    try std.testing.expectEqualSlices(u64, &.{ 5, 6 }, d.deltas);
}

test "deltas read a run at a time lay the same blocks over a buffer and a disk as entry by entry" {
    const gpa = std.testing.allocator;
    const blocks = 96;
    var prng = std.Random.DefaultPrng.init(0xde17a);
    const r = prng.random();
    const data = try gpa.alloc(u8, 160 * block_size);
    defer gpa.free(data);
    const want = try gpa.alloc(u8, blocks * block_size);
    defer gpa.free(want);
    const got = try gpa.alloc(u8, blocks * block_size);
    defer gpa.free(got);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, blocks);
    defer done.deinit(gpa);
    for (0..30) |round| {
        var sim = io_mod.SimStorageIo.init(gpa, round);
        defer sim.deinit();
        const s = sim.storage();
        @memset(want, 0xEE);
        done.unsetAll();
        for ([_]u64{ 1, 2 }) |id| {
            var idx: std.ArrayList(u8) = .empty;
            defer idx.deinit(gpa);
            r.bytes(data);
            var off: u64 = 0;
            while (off < data.len) {
                // A run of a disk's blocks copied one after another, now and then past its end,
                // with zeros, and entries torn, of other bytes or past the data's end among them.
                const first = r.uintLessThan(u64, blocks);
                for (0..1 + r.uintLessThan(usize, 48)) |k| {
                    var e: index.Entry = .{ .batch = 1, .block = first + k, .off = off, .data_crc = 0 };
                    const kind = r.uintLessThan(u8, 24);
                    if (kind == 0) e.off = index.zero;
                    if (kind == 1) e.off = data.len;
                    const bytes = if (e.off < data.len) data[@intCast(e.off)..][0..block_size] else &index.zero_block;
                    e.data_crc = if (kind == 2) 7 else crc.of(bytes);
                    var raw = e.encode();
                    if (kind == 3) raw[9] ^= 1;
                    try idx.appendSlice(gpa, &raw);
                    if (kind > 1) off += block_size;
                    const whole = kind == 0 or (kind > 3 and e.off < data.len);
                    if (!whole or e.block >= blocks or done.isSet(@intCast(e.block))) continue;
                    done.set(@intCast(e.block));
                    @memcpy(want[@intCast(e.block * block_size)..][0..block_size], bytes);
                }
            }
            var nb: [io_mod.name_max]u8 = undefined;
            try sim.writeDurable(idx_name(&nb, id), idx.items);
            try sim.writeDurable(data_name(&nb, id), data);
        }
        const written = done.count();
        @memset(got, 0xEE);
        try sim.writeDurable(disk_name, got);
        try std.testing.expectEqual(@as(u64, written), try apply(s, &.{ 1, 2 }, blocks, &done, .{ .buffer = got }, false));
        try std.testing.expectEqualSlices(u8, want, got);
        const h = try s.open(disk_name);
        defer s.close(h);
        try applyToFile(gpa, s, &.{ 1, 2 }, blocks, h, false);
        try std.testing.expectEqualSlices(u8, want, sim.contents(disk_name).?);
    }
}

test "a copy that cannot be read fails a delta only when its block has no earlier copy" {
    const gpa = std.testing.allocator;
    // The disk's block each of the data's blocks is a copy of, one after another: an entry whose
    // block an earlier one gave is passed over.
    const copies = [_]u64{ 5, 5, 6, 7, 6, 8, 9, 5, 10 };
    const blocks = 16;
    var data: [copies.len * block_size]u8 = undefined;
    var idx: [copies.len * index.entry_size]u8 = undefined;
    for (copies, 0..) |b, i| {
        const bytes = data[i * block_size ..][0..block_size];
        @memset(bytes, @intCast(i + 1));
        const e: index.Entry = .{ .batch = 1, .block = b, .off = i * block_size, .data_crc = crc.of(bytes) };
        idx[i * index.entry_size ..][0..index.entry_size].* = e.encode();
    }
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, blocks);
    defer done.deinit(gpa);
    for (copies, 0..) |b, bad| {
        var sim = io_mod.SimStorageIo.init(gpa, 1);
        defer sim.deinit();
        var ib: [io_mod.name_max]u8 = undefined;
        var db: [io_mod.name_max]u8 = undefined;
        try sim.writeDurable(idx_name(&ib, 1), &idx);
        try sim.writeDurable(data_name(&db, 1), &data);
        sim.unreadable = .{ .name = data_name(&db, 1), .off = bad * block_size, .len = block_size };
        var got: [blocks * block_size]u8 = @splat(0);
        const laid = apply(sim.storage(), &.{1}, blocks, &done, .{ .buffer = &got }, false);
        if (std.mem.indexOfScalar(u64, copies[0..bad], b) == null) {
            try std.testing.expectError(error.Failed, laid);
            continue;
        }
        try std.testing.expectEqual(@as(u64, 6), try laid);
        for (0..blocks) |at| {
            const first = std.mem.indexOfScalar(u64, &copies, at);
            const want: u8 = if (first) |i| @intCast(i + 1) else 0;
            try std.testing.expect(std.mem.allEqual(u8, got[at * block_size ..][0..block_size], want));
        }
    }
}
