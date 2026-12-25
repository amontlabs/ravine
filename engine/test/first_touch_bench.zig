//! What the first write to a block after a checkpoint costs (`zig build bench -Dbench=first-touch
//! -Dbench_n=<blocks>`), with no virtual machine: the delta store on a disk of this machine, called
//! as libkrun's write hook calls it, one write at a time and its batch flushed before it lands.
//!
//! For writes of 4 KiB, 64 KiB, 1 MiB and 4 MiB, one after another over `blocks` blocks: a
//! checkpoint, the first write to each block, then a second write to the same blocks. Once over
//! blocks that hold bytes, and once over blocks never written, which read as zeros. A row stops
//! after `row_ns`. It gives the speed, the usual and the longest wait of one write, and the share
//! of the time in the flush of the delta's data, in the flush of its index, in the copy, and in
//! the write to the disk itself. The disk is not flushed: its share is the page cache's.
//!
//! Then two patterns of small writes, each after a checkpoint: `scattered`, blocks in a random order,
//! and `commits`, what an ext4 guest writes for each `fsync` of a file that grows: a block of the
//! file, 12 KiB of its journal, then the journal's commit block.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const support = @import("support");

const sys = io.sys;
const chain = storage.chain;
const StorageIo = storage.io.StorageIo;
const Handle = storage.io.Handle;
const Error = storage.io.Error;

const block_size = storage.index.block_size;
const sizes = [_]usize{ 4 << 10, 64 << 10, 1 << 20, 4 << 20 };
/// The most time one row takes.
const row_ns = 3 * std.time.ns_per_s;
/// The most writes one row keeps the time of.
const waits_max = 1 << 16;

const Part = enum { data_flush, index_flush, disk_write, other };

fn nowNs() u64 {
    return sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => @panic("bench: no clock"),
    };
}

/// The machine's own files, the time of each flush and of each write to the disk added up.
const Timed = struct {
    inner: StorageIo,
    vtable: StorageIo.VTable,
    disk: ?u32 = null,
    data: ?u32 = null,
    idx: ?u32 = null,
    ns: std.EnumArray(Part, u64) = .initFill(0),
    flushes: u64 = 0,

    fn init(inner: StorageIo) Timed {
        var t: Timed = .{ .inner = inner, .vtable = inner.vtable.* };
        t.vtable = .{
            .create = create,
            .open = open,
            .close = close,
            .pwrite = pwrite,
            .pread = pread,
            .size = size,
            .fullsync = fullsync,
            .reserve = reserve,
            .punch = punch,
            .sync_dir = syncDir,
            .rename = rename,
            .unlink = unlink,
            .clone = clone,
            .exists = exists,
            .list = list,
            .next_data = nextData,
            .free = free,
        };
        return t;
    }

    fn storageIo(self: *Timed) StorageIo {
        return .{ .ptr = self, .vtable = &self.vtable };
    }

    fn of(p: *anyopaque) *Timed {
        return @ptrCast(@alignCast(p));
    }

    fn note(self: *Timed, name: []const u8, h: Handle) Handle {
        if (std.mem.eql(u8, name, chain.disk_name)) self.disk = h.id;
        if (std.mem.endsWith(u8, name, ".data")) self.data = h.id;
        if (std.mem.endsWith(u8, name, ".idx")) self.idx = h.id;
        return h;
    }

    fn create(p: *anyopaque, name: []const u8, exclusive: bool) Error!Handle {
        return of(p).note(name, try of(p).inner.create(name, exclusive));
    }
    fn open(p: *anyopaque, name: []const u8) Error!Handle {
        return of(p).note(name, try of(p).inner.open(name));
    }
    fn close(p: *anyopaque, h: Handle) void {
        of(p).inner.close(h);
    }
    fn pwrite(p: *anyopaque, h: Handle, bytes: []const u8, off: u64) Error!void {
        const self = of(p);
        const start = nowNs();
        defer {
            if (self.disk == h.id) self.ns.getPtr(.disk_write).* += nowNs() - start;
        }
        return self.inner.pwrite(h, bytes, off);
    }
    fn pread(p: *anyopaque, h: Handle, buf: []u8, off: u64) Error!usize {
        return of(p).inner.pread(h, buf, off);
    }
    fn size(p: *anyopaque, h: Handle) Error!u64 {
        return of(p).inner.size(h);
    }
    fn fullsync(p: *anyopaque, h: Handle) Error!void {
        const self = of(p);
        const start = nowNs();
        defer {
            const took = nowNs() - start;
            if (self.data == h.id) self.ns.getPtr(.data_flush).* += took;
            if (self.idx == h.id) self.ns.getPtr(.index_flush).* += took;
            self.flushes += 1;
        }
        return self.inner.fullsync(h);
    }
    fn reserve(p: *anyopaque, h: Handle, len: u64) Error!void {
        return of(p).inner.reserve(h, len);
    }
    fn punch(p: *anyopaque, h: Handle, off: u64, len: u64) Error!void {
        return of(p).inner.punch(h, off, len);
    }
    fn syncDir(p: *anyopaque) Error!void {
        return of(p).inner.syncDir();
    }
    fn rename(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        return of(p).inner.rename(from, to);
    }
    fn unlink(p: *anyopaque, name: []const u8) Error!void {
        return of(p).inner.unlink(name);
    }
    fn clone(p: *anyopaque, from: []const u8, to: []const u8) Error!void {
        return of(p).inner.clone(from, to);
    }
    fn exists(p: *anyopaque, name: []const u8) Error!bool {
        return of(p).inner.exists(name);
    }
    fn list(p: *anyopaque, out: *storage.io.Names) Error!void {
        return of(p).inner.list(out);
    }
    fn free(p: *anyopaque) ?u64 {
        return of(p).inner.free();
    }
    fn nextData(p: *anyopaque, h: Handle, off: u64) Error!?u64 {
        return of(p).inner.nextData(h, off);
    }
};

const Run = struct {
    store: *storage.Store,
    timed: *Timed,
    bytes: []const u8,
    waits: []u64,
    next_req: u64 = 1,

    /// Writes of `len` bytes over the blocks from `first` on, `blocks` at most, as the hook and
    /// libkrun make them. Prints the row and returns the blocks written.
    fn row(self: *Run, name: []const u8, len: usize, first: u64, blocks: u64) !u64 {
        self.timed.ns = .initFill(0);
        self.timed.flushes = 0;
        const per: u64 = len / block_size;
        const start = nowNs();
        var at: u64 = 0;
        var n: usize = 0;
        while (at + per <= blocks and n < self.waits.len and nowNs() - start < row_ns) : (n += 1) {
            const began = nowNs();
            const id = self.next_req;
            self.next_req += 1;
            if (try self.store.submit(id, .write, (first + at) * block_size, len) == .waiting) try self.store.flushBatch();
            try self.store.land(id, self.bytes[0..len]);
            self.waits[n] = nowNs() - began;
            at += per;
        }
        const took: f64 = @floatFromInt(@max(nowNs() - start, 1));
        if (n == 0) return 0;
        std.mem.sort(u64, self.waits[0..n], {}, std.sort.asc(u64));
        var share: std.EnumArray(Part, f64) = .initFill(0);
        var rest: f64 = 100;
        for ([_]Part{ .data_flush, .index_flush, .disk_write }) |p| {
            const s = 100 * @as(f64, @floatFromInt(self.timed.ns.get(p))) / took;
            share.set(p, s);
            rest -= s;
        }
        share.set(.other, @max(rest, 0));
        const mib = @as(f64, @floatFromInt(at * block_size)) / (1 << 20);
        std.debug.print("{s:<26} {d:>5} KiB {d:>9.1} MiB/s {d:>9.2} ms {d:>9.2} ms {d:>7} {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}%\n", .{
            name,                   len >> 10,
            mib * 1e9 / took,       ms(self.waits[n / 2]),
            ms(self.waits[n - 1]),  self.timed.flushes,
            share.get(.data_flush), share.get(.index_flush),
            share.get(.other),      share.get(.disk_write),
        });
        return at;
    }
};

/// Small writes until `row_ns`: a block at a time in `order`, or with none the writes of commits.
fn pattern(r: *Run, name: []const u8, blocks: u64, order: ?[]const u32) !void {
    r.timed.flushes = 0;
    const copied = r.store.copies;
    const start = nowNs();
    var written: u64 = 0;
    var i: u64 = 0;
    const steps = if (order) |o| o.len else blocks / 8;
    while (i < steps and nowNs() - start < row_ns) : (i += 1) {
        const log = blocks / 2 + i * 4;
        const writes: []const [2]u64 = if (order) |o| &.{.{ o[@intCast(i)], 1 }} else &.{ .{ i, 1 }, .{ log, 3 }, .{ log + 3, 1 } };
        for (writes) |w| {
            r.next_req += 1;
            if (try r.store.submit(r.next_req, .write, w[0] * block_size, w[1] * block_size) == .waiting) try r.store.flushBatch();
            try r.store.land(r.next_req, r.bytes[0..@intCast(w[1] * block_size)]);
            written += w[1];
        }
    }
    const each = ms(nowNs() - start) / @as(f64, @floatFromInt(i));
    std.debug.print("{s:<10} {d:>6} steps, {d:>7.3} ms each, {d:>6} flushes, {d} blocks written, {d} copied\n", .{ name, i, each, r.timed.flushes, written, r.store.copies - copied });
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

pub fn run(asked: u64) !void {
    const gpa = std.heap.c_allocator;
    // Whole writes of the largest size, and no more than 256 MiB for each size.
    const most = sizes[sizes.len - 1] / block_size;
    const blocks = std.math.clamp(asked / most, 1, 64) * most;
    var tmp = try support.TmpDir.make("bench-first-touch");
    defer support.removeTree(gpa, tmp.path());
    var posix = try storage.io.PosixStorageIo.init(tmp.path());
    defer posix.deinit();
    var timed = Timed.init(posix.storage());
    const s = timed.storageIo();

    const bytes = try gpa.alloc(u8, sizes[sizes.len - 1]);
    defer gpa.free(bytes);
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(bytes);
    const waits = try gpa.alloc(u64, waits_max);
    defer gpa.free(waits);
    {
        // The first half holds bytes; the second is a hole, as a disk's blocks before any use.
        const h = try s.create(chain.disk_name, true);
        defer s.close(h);
        var at: u64 = 0;
        while (at < blocks) : (at += most) try s.pwrite(h, bytes, at * block_size);
        const zeros: [block_size]u8 = @splat(0);
        try s.pwrite(h, &zeros, (blocks * (1 + sizes.len) - 1) * block_size);
        try s.fullsync(h);
        try s.syncDir();
    }
    var store = try storage.Store.init(gpa, s, .{}, .{});
    defer store.deinit();
    var r: Run = .{ .store = &store, .timed = &timed, .bytes = bytes, .waits = waits };
    std.debug.print("{s:<26} {s:>9} {s:>15} {s:>12} {s:>12} {s:>7} {s:>7} {s:>7} {s:>7} {s:>7}\n", .{ "after a checkpoint", "write", "speed", "median", "longest", "flushes", "data", "index", "copy", "disk" });
    for (sizes, 0..) |len, i| {
        try store.moment(i + 1);
        _ = try store.flushDisk();
        const held = try r.row("first touch", len, 0, blocks);
        _ = try r.row("second touch", len, 0, held);
        // Each size meets blocks no row wrote before.
        const hole = blocks * (1 + i);
        const zeros = try r.row("first touch, zeros", len, hole, blocks);
        _ = try r.row("second touch, zeros", len, hole, zeros);
    }
    const order = try gpa.alloc(u32, @intCast(blocks));
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    prng.random().shuffle(u32, order);
    try store.moment(sizes.len + 1);
    _ = try store.flushDisk();
    try pattern(&r, "scattered", blocks, order);
    try store.moment(sizes.len + 2);
    _ = try store.flushDisk();
    try pattern(&r, "commits", blocks, null);
}
