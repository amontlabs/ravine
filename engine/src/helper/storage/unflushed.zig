//! `flush.failed`: what of a computer's folder a flush failed to put on the drive.
//!
//! A flush that fails may drop the pages it was to write. Reads on the same machine still find them,
//! no later flush writes them, and a power cut then loses them. A helper that starts again before
//! the machine does cannot tell such a page from one on the drive, so the helper that met the
//! failure notes it here, and the next start writes the same bytes again before the computer runs
//! (`Store.init`): the checkpoints named, and the parts of `disk.raw` changed since its last flush
//! that worked.
//!
//! The volume is most likely full when the note is made, so a start sets its bytes aside while there
//! is room, and a note is written over them. It is never flushed: it says nothing once the machine
//! has started again, for reads then find what the drive holds. A note a power cut tore reads as one
//! that names everything, and so does one that the drive does not give back: another file takes its
//! place once all is on the drive. A start that cannot set the bytes aside goes on without.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const crc = @import("crc.zig");

const StorageIo = io_mod.StorageIo;
const Handle = io_mod.Handle;
const block_size = index.block_size;
const Bits = std.DynamicBitSetUnmanaged;

/// The disk is noted in parts of this many blocks.
const part_blocks = 16;
const part_size = part_blocks * block_size;

const magic: u32 = 0x4C46_4E55; // "UNFL"
/// Magic, flags, the number of checkpoints, the length of the note, and the CRC32C of all the rest.
const crc_at = 16;
const header_size = crc_at + 4;
const ids_size = chain_mod.deltas_max * 8;
const body_at = header_size + ids_size;
/// A note of the largest disk.
const note_max = body_at + chain_mod.disk_blocks_max / part_blocks / 8;
const whole_disk: u32 = 1;
const every_delta: u32 = 2;

pub const Unflushed = struct {
    file: ?Handle = null,
    /// Where a note is made, as long as one for this disk.
    note: []u8 = &.{},
    /// The parts of the disk that a failed flush may have dropped.
    dropped: Bits = .{},
    /// The parts changed since the last flush of the disk that worked.
    changed: Bits = .{},
    /// The last change let through: it may land after a flush made meanwhile.
    last: ?struct { first: u64, last: u64 } = null,
    /// The checkpoints whose files a failed flush may have dropped pages of.
    ids: [chain_mod.deltas_max]u64 = undefined,
    id_count: usize = 0,
    all_disk: bool = false,
    all_deltas: bool = false,
    /// The drive did not give the note back.
    unread: bool = false,

    /// Reads what the helper before noted, and sets the bytes of the next note aside.
    pub fn open(gpa: std.mem.Allocator, s: StorageIo, disk_blocks: u64) chain_mod.ChainError!Unflushed {
        const parts: usize = @intCast(std.math.divCeil(u64, disk_blocks, part_blocks) catch return error.Damaged);
        var self: Unflushed = .{};
        errdefer self.deinit(gpa, s);
        self.dropped = try .initEmpty(gpa, parts);
        self.changed = try .initEmpty(gpa, parts);
        self.note = try gpa.alloc(u8, body_at + (parts + 7) / 8);
        self.file = s.open(chain_mod.flush_failed) catch |err| switch (err) {
            error.NotFound => null,
            error.NoSpace, error.AlreadyExists, error.Failed => at: {
                self.unread = true;
                break :at null;
            },
            error.Crashed => return err,
        };
        self.read(gpa, s) catch |err| switch (err) {
            error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => self.unread = true,
            error.Crashed, error.OutOfMemory, error.Damaged, error.TooMany => return err,
        };
        if (self.unread) self.everything();
        self.setAside(s) catch |err| switch (err) {
            error.Crashed => return err,
            error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => {},
        };
        return self;
    }

    pub fn deinit(self: *Unflushed, gpa: std.mem.Allocator, s: StorageIo) void {
        if (self.file) |h| s.close(h);
        self.dropped.deinit(gpa);
        self.changed.deinit(gpa);
        gpa.free(self.note);
    }

    pub fn any(self: *const Unflushed) bool {
        return self.all_disk or self.all_deltas or self.id_count > 0 or self.dropped.findFirstSet() != null;
    }

    /// Writes again what the note names, the same bytes where they are, for the flushes after it to
    /// put on the drive.
    pub fn writeAgain(self: *const Unflushed, s: StorageIo, disk: Handle, chain: *const chain_mod.Chain) io_mod.Error!void {
        for (chain.deltaIds()) |id| {
            if (!self.all_deltas and std.mem.indexOfScalar(u64, self.ids[0..self.id_count], id) == null) continue;
            var nb: [io_mod.name_max]u8 = undefined;
            var nb2: [io_mod.name_max]u8 = undefined;
            for ([_][]const u8{ chain_mod.data_name(&nb, id), chain_mod.idx_name(&nb2, id) }) |name| {
                const h = s.open(name) catch |err| switch (err) {
                    error.NotFound => continue,
                    error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
                };
                defer s.close(h);
                try rewrite(s, h, 0, try s.size(h));
            }
        }
        if (self.all_disk) return rewrite(s, disk, 0, try s.size(disk));
        const end = if (self.dropped.findFirstSet() != null) try s.size(disk) else return;
        var parts = self.dropped.iterator(.{});
        while (parts.next()) |p| {
            const at = @as(u64, p) * part_size;
            try rewrite(s, disk, at, @min(at + part_size, end));
        }
    }

    /// All that was noted is on the drive.
    pub fn clear(self: *Unflushed, s: StorageIo) io_mod.Error!void {
        if (!self.any()) return;
        if (self.unread) {
            try self.replace(s);
        } else if (self.file) |h| try s.pwrite(h, &@as([header_size]u8, @splat(0)), 0);
        self.id_count = 0;
        self.all_disk = false;
        self.all_deltas = false;
        self.dropped.unsetAll();
    }

    /// Puts another file in the place of one that does not read. One that cannot be removed stays, and the next
    /// start writes everything again. Without room for another there is none, as after `open`.
    fn replace(self: *Unflushed, s: StorageIo) io_mod.Error!void {
        if (self.file) |h| s.close(h);
        self.file = null;
        s.unlink(chain_mod.flush_failed) catch |err| switch (err) {
            error.Crashed => return err,
            error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => return,
        };
        self.unread = false;
        self.setAside(s) catch |err| switch (err) {
            error.Crashed => return err,
            error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => {},
        };
    }

    /// Blocks `first..=last` of the disk are about to change.
    pub fn changes(self: *Unflushed, first: u64, last: u64) void {
        self.last = .{ .first = first, .last = last };
        self.mark(first, last);
    }

    pub fn mark(self: *Unflushed, first: u64, last: u64) void {
        self.changed.setRangeValue(.{ .start = @intCast(first / part_blocks), .end = @intCast(last / part_blocks + 1) }, true);
    }

    /// A flush of the disk worked. What may land after it began is to be marked again.
    pub fn diskFlushed(self: *Unflushed) void {
        self.changed.unsetAll();
        if (self.last) |l| self.mark(l.first, l.last);
    }

    /// A flush of the disk failed. `whole`: at a start, when what the helper before changed is not
    /// known.
    pub fn diskFailed(self: *Unflushed, s: StorageIo, whole: bool) void {
        self.dropped.setUnion(self.changed);
        self.all_disk = self.all_disk or whole;
        self.write(s);
    }

    /// A flush of a file of checkpoint `id` failed.
    pub fn deltaFailed(self: *Unflushed, s: StorageIo, id: u64) void {
        if (std.mem.indexOfScalar(u64, self.ids[0..self.id_count], id) == null) {
            if (self.id_count == self.ids.len) {
                self.all_deltas = true;
            } else {
                self.ids[self.id_count] = id;
                self.id_count += 1;
            }
        }
        self.write(s);
    }

    /// Makes the file as long as a note, with bytes of its own on the volume.
    fn setAside(self: *Unflushed, s: StorageIo) io_mod.Error!void {
        const h = self.file orelse try s.create(chain_mod.flush_failed, false);
        self.file = h;
        const have = try s.size(h);
        if (have >= self.note.len) return;
        try s.reserve(h, self.note.len - have);
        // Over nothing but what is past the end: a note not yet acted on stays whole.
        @memset(self.note, 0);
        try s.pwrite(h, self.note[@intCast(have)..], have);
    }

    /// Writes the note, its header last. One that cannot be written is not known to the next start.
    fn write(self: *Unflushed, s: StorageIo) void {
        self.setAside(s) catch return;
        const h = self.file orelse return;
        const note = self.note;
        @memset(note, 0);
        for (self.ids[0..self.id_count], 0..) |id, i| std.mem.writeInt(u64, note[header_size + i * 8 ..][0..8], id, .little);
        var parts = self.dropped.iterator(.{});
        while (parts.next()) |p| note[body_at + p / 8] |= @as(u8, 1) << @intCast(p % 8);
        const flags = (if (self.all_disk) whole_disk else 0) | (if (self.all_deltas) every_delta else 0);
        for ([_]u32{ magic, flags, @intCast(self.id_count), @intCast(note.len) }, 0..) |v, i| {
            std.mem.writeInt(u32, note[i * 4 ..][0..4], v, .little);
        }
        std.mem.writeInt(u32, note[crc_at..][0..4], sumOf(note), .little);
        s.pwrite(h, note[header_size..], header_size) catch return;
        s.pwrite(h, note[0..header_size], 0) catch return;
    }

    /// Reads a note into what is to be written again. One that does not read whole names everything.
    fn read(self: *Unflushed, gpa: std.mem.Allocator, s: StorageIo) chain_mod.ChainError!void {
        const h = self.file orelse return;
        var head: [header_size]u8 = @splat(0);
        const got = try s.pread(h, &head, 0);
        if (got < head.len or std.mem.allEqual(u8, &head, 0)) return;
        const word = struct {
            fn at(b: []const u8, i: usize) u32 {
                return std.mem.readInt(u32, b[i * 4 ..][0..4], .little);
            }
        };
        const len = word.at(&head, 3);
        const count = word.at(&head, 2);
        if (word.at(&head, 0) != magic or len < body_at or len > note_max or count > chain_mod.deltas_max) return self.everything();
        const note = try gpa.alloc(u8, len);
        defer gpa.free(note);
        if (try s.pread(h, note, 0) != len or word.at(note, 4) != sumOf(note)) return self.everything();
        self.all_disk = word.at(note, 1) & whole_disk != 0;
        self.all_deltas = word.at(note, 1) & every_delta != 0;
        self.id_count = count;
        for (self.ids[0..count], 0..) |*id, i| id.* = std.mem.readInt(u64, note[header_size + i * 8 ..][0..8], .little);
        // The disk may have been made larger since: what is past the note's end is new.
        for (0..@min(self.dropped.bit_length, (note.len - body_at) * 8)) |p| {
            if (note[body_at + p / 8] >> @intCast(p % 8) & 1 != 0) self.dropped.set(p);
        }
    }

    fn everything(self: *Unflushed) void {
        self.all_disk = true;
        self.all_deltas = true;
    }
};

fn sumOf(note: []const u8) u32 {
    return ~crc.raw(crc.raw(0xFFFF_FFFF, note[0..crc_at]), note[header_size..]);
}

/// Writes the bytes a read finds from `from` to `to` over themselves. Holes are left: they hold no
/// page a flush could drop, and zeros written there would take space.
fn rewrite(s: StorageIo, h: Handle, from: u64, to: u64) io_mod.Error!void {
    var buf: [part_size]u8 = undefined;
    var at = from;
    while (at < to) {
        at = try s.nextData(h, at) orelse return;
        if (at >= to) return;
        const n = try s.pread(h, buf[0..@intCast(@min(buf.len - at % block_size, to - at))], at);
        if (n == 0) return;
        try s.pwrite(h, buf[0..n], at);
        at += n;
    }
}
