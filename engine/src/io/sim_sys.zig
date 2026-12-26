//! A simulated machine behind `sys.Sys`, for tests (`core-and-its-loop-simulated`): files and
//! directories in memory, two clocks and entropy that move only when the test moves them, and a
//! fault the test places on any call.
//!
//! What survives a crash is modelled as a disk behind a cache, in two tiers:
//! - the changes made to a file, its bytes and its length, reach the disk when that file is
//!   flushed;
//! - a directory's entries (a file or directory made, renamed or removed in it) reach the disk
//!   when that directory is flushed. A flushed file whose entry was never flushed is lost with
//!   its entry.
//!
//! What was handed over (`sys.handOver`) is as any change not flushed, which a crash may keep, cut or
//! lose, until a flush of anything passes and makes it durable, or one drops it (`fail_dropping`).
//!
//! A flush makes durable the changes made since the flush before, never the cache as a whole: a
//! change that a failed flush dropped (`fail_dropping`) stays in the cache only, as on Linux
//! after an `fsync` that failed.
//!
//! A crash keeps what reached the disk, and of the changes that did not:
//! - `crash`: none;
//! - `crashKeeping` and `crashTorn`: the first ones, in the order they were made, the last of
//!   them cut short: a disk that writes in order and stops;
//! - `crashZeroFill`: every change to entries and lengths, and no byte written: a file a write
//!   made longer keeps its new length, with zeros in place of the bytes past its old end;
//! - `crashOutOfOrder`: any of them, each kept or lost on its own, a write kept perhaps cut short
//!   or as zeros: a disk that writes in no order between two flushes.
//!
//! After a crash every call fails, as calls of a process that died, until `restart`. A path is
//! absolute, or relative to the working directory the test gives; there are no symbolic links.

const std = @import("std");
const sys = @import("sys.zig");
const peer_auth = @import("peer_auth.zig");

/// Who the peer of every socket of a simulated machine is.
pub const sim_peer: peer_auth.Identity = blk: {
    var id: peer_auth.Identity = .{ .known = true, .token = .{ 0, 501, 20, 501, 20, 4242, 100001, 1 }, .pid = 4242, .signing = .ad_hoc, .valid = true };
    id.setPath("/Applications/Ravine.app/Contents/MacOS/Ravine");
    id.setIdentifier("com.amontlabs.ravine");
    break :blk id;
};

const Fd = sys.Fd;
const Allocator = std.mem.Allocator;

/// The calls a fault can strike. `close`, `geteuid` and `randomBytes` cannot fail and are not
/// counted.
pub const Op = enum {
    open,
    open_dir,
    write,
    pwrite,
    read,
    pread,
    flush,
    flush_dir,
    truncate,
    unlink,
    rmdir,
    rename,
    rename_or_swap,
    mkdir,
    stat,
    fstat,
    list_dir,
    files_among,
    lock,
    realpath,
    wall_clock,
    awake_clock,
};

/// What a fault does to the call it strikes.
pub const Effect = enum {
    /// The call fails and changes nothing; the calls after it go on.
    fail,
    /// A write fails after a first part of its bytes reached the cache, as a write that ran out
    /// of space; the calls after it go on. Any other call fails as in `fail`.
    fail_partial,
    /// A flush fails and drops what it would have made durable: reads still see it, and no later
    /// flush makes it durable; the calls after it go on. Any other call fails as in `fail`.
    fail_dropping,
    /// The machine stops before the call: what was not flushed is lost.
    crash,
    /// The call is made, then the machine stops: what was not flushed is lost.
    crash_after,
    /// A write is cut short at a point the seed picks, then the machine stops with every change
    /// not flushed kept, the cut write last. On any other call, the machine stops before it
    /// with every change kept.
    torn,
    /// The machine stops before the call, keeping of what was not flushed a first part the seed
    /// picks, as `crashTorn`.
    crash_partial,
    /// The machine stops before the call, as `crashZeroFill`.
    crash_zero_fill,
    /// The machine stops before the call, as `crashOutOfOrder` with the seed.
    crash_out_of_order,
};

/// Metadata recorded for a single counted `SimSys` call during clean snapshot builds.
pub const CallMeta = struct {
    op: Op,
    pending_len: u32,
    /// True for a read-only `open` (`mode == .read`) or a zero-length `write`/`pwrite`
    /// (`bytes.len == 0`): invocations of ops that can mutate data in general, but not this call.
    no_write: bool,
};

pub const Fault = struct {
    /// The call it strikes, counted from 1: among every counted call, or among the calls of
    /// `op` alone.
    at: u64,
    op: ?Op = null,
    effect: Effect,
    /// For `torn` and `fail_partial`, the bytes of the write that reach the cache; picked by the
    /// seed when null.
    cut: ?u64 = null,
};

/// How a test stops the machine between two calls.
pub const Crash = enum {
    /// As `crash`.
    lose_all,
    /// As `crashTorn`.
    keep_first,
    /// As `crashZeroFill`.
    zero_fill,
    /// As `crashOutOfOrder`, with the seed.
    out_of_order,
};

/// What a crash keeps of one change that was not flushed.
const Keep = union(enum) {
    lost,
    whole,
    /// The first bytes of a write; the whole of any other change.
    cut: u64,
    /// The length a write gave its file and none of its bytes: zeros past the file's end on
    /// disk. The whole of any other change.
    zeros,
};

const root_node: u32 = 0;

const Kind = enum { file, directory };

/// Fast non-cryptographic 128-bit hasher for canonical simulation state deduplication.
pub const StateHasher = struct {
    h1: std.hash.Wyhash = .init(0),
    h2: std.hash.Wyhash = .init(0x9e3779b97f4a7c15),

    /// Feeds `bytes` into both hash lanes.
    pub fn update(self: *StateHasher, bytes: []const u8) void {
        self.h1.update(bytes);
        self.h2.update(bytes);
    }

    /// Feeds the raw bytes of `val` into both hash lanes.
    pub fn int(self: *StateHasher, val: anytype) void {
        self.update(std.mem.asBytes(&val));
    }

    /// Returns the 16-byte digest and stores nothing on the heap.
    pub fn final(self: *StateHasher) [16]u8 {
        var out: [16]u8 = undefined;
        const a = self.h1.final();
        const b = self.h2.final();
        @memcpy(out[0..8], std.mem.asBytes(&a));
        @memcpy(out[8..16], std.mem.asBytes(&b));
        return out;
    }

    /// Order-independent 128-bit accumulator combining independent two-lane element digests via
    /// both XOR and wrapping addition so multisets and unordered sets keep full 128-bit entropy.
    pub const SetMixer = struct {
        xor1: u64 = 0,
        add1: u64 = 0,
        xor2: u64 = 0,
        add2: u64 = 0,

        pub fn add(self: *SetMixer, elem: *StateHasher) void {
            const d = elem.final();
            const a = std.mem.readInt(u64, d[0..8], .little);
            const b = std.mem.readInt(u64, d[8..16], .little);
            self.xor1 ^= a;
            self.add1 +%= a;
            self.xor2 ^= b;
            self.add2 +%= b;
        }

        pub fn finish(self: *const SetMixer, out: *StateHasher) void {
            out.int(self.xor1);
            out.int(self.add1);
            out.int(self.xor2);
            out.int(self.add2);
        }
    };
};

const DirItem = struct {
    node: u32,
    len: u16,
    heap: ?[]u8 = null,
    buf: [inline_cap]u8 = undefined,

    const inline_cap = 42;

    fn init(gpa: Allocator, name: []const u8, node: u32) error{OutOfMemory}!DirItem {
        var out: DirItem = .{
            .node = node,
            .len = 0,
        };
        if (name.len <= inline_cap) {
            out.len = @intCast(name.len);
            @memcpy(out.buf[0..name.len], name);
        } else {
            out.heap = try gpa.dupe(u8, name);
        }
        return out;
    }

    fn slice(self: *const DirItem) []const u8 {
        if (self.heap) |h| return h;
        return self.buf[0..self.len];
    }

    fn deinit(self: *DirItem, gpa: Allocator) void {
        if (self.heap) |h| gpa.free(h);
    }
};

/// Sorted directory entries keeping short filenames inline so node clones copy one array.
const DirEntries = struct {
    items: std.ArrayList(DirItem) = .empty,
    has_heap: bool = false,

    const empty: DirEntries = .{};

    fn count(self: *const DirEntries) usize {
        return self.items.items.len;
    }

    fn find(self: *const DirEntries, name: []const u8) struct { index: usize, found: bool } {
        var lo: usize = 0;
        var hi: usize = self.items.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.items.items[mid].slice(), name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ .index = mid, .found = true },
            }
        }
        return .{ .index = lo, .found = false };
    }

    fn get(self: *const DirEntries, name: []const u8) ?u32 {
        const pos = self.find(name);
        return if (pos.found) self.items.items[pos.index].node else null;
    }

    fn set(self: *DirEntries, gpa: Allocator, name: []const u8, node: u32) void {
        const pos = self.find(name);
        if (pos.found) {
            self.items.items[pos.index].node = node;
            return;
        }
        const item = DirItem.init(gpa, name, node) catch oom();
        if (item.heap != null) self.has_heap = true;
        self.items.insert(gpa, pos.index, item) catch oom();
    }

    fn remove(self: *DirEntries, gpa: Allocator, name: []const u8) void {
        const pos = self.find(name);
        if (!pos.found) return;
        var removed = self.items.orderedRemove(pos.index);
        removed.deinit(gpa);
    }

    fn clone(self: *const DirEntries, gpa: Allocator) error{OutOfMemory}!DirEntries {
        var out: DirEntries = .{ .has_heap = self.has_heap };
        errdefer out.deinit(gpa);
        try out.items.appendSlice(gpa, self.items.items);
        if (self.has_heap) {
            for (out.items.items) |*item| item.heap = null;
            for (self.items.items, 0..) |*src_item, i| {
                if (src_item.heap) |h| {
                    out.items.items[i].heap = try gpa.dupe(u8, h);
                }
            }
        }
        return out;
    }

    fn deinit(self: *DirEntries, gpa: Allocator) void {
        if (self.has_heap) {
            for (self.items.items) |*item| item.deinit(gpa);
        }
        self.items.deinit(gpa);
    }

    fn eql(self: *const DirEntries, other: *const DirEntries) bool {
        if (self.items.items.len != other.items.items.len) return false;
        for (self.items.items, other.items.items) |*a, *b| {
            if (a.node != b.node or !std.mem.eql(u8, a.slice(), b.slice())) return false;
        }
        return true;
    }

    fn copyFrom(self: *DirEntries, gpa: Allocator, src: *const DirEntries) void {
        if (self.eql(src)) return;
        if (self.has_heap) {
            for (self.items.items) |*item| item.deinit(gpa);
        }
        self.items.clearRetainingCapacity();
        self.has_heap = src.has_heap;
        self.items.appendSlice(gpa, src.items.items) catch oom();
        if (src.has_heap) {
            for (self.items.items) |*item| item.heap = null;
            for (src.items.items, 0..) |*src_item, i| {
                if (src_item.heap) |h| {
                    self.items.items[i].heap = gpa.dupe(u8, h) catch oom();
                }
            }
        }
    }
};

const Node = struct {
    kind: Kind,
    /// What a read sees.
    data: std.ArrayList(u8) = .empty,
    /// What a crash leaves.
    disk: std.ArrayList(u8) = .empty,
    /// A directory's entries as reads see them, and as a crash leaves them, kept sorted by
    /// name so directory clones and canonical hashes avoid per-key allocations.
    entries: DirEntries = .empty,
    disk_entries: DirEntries = .empty,
    mode: u32,
    uid: sys.Uid,
    mtime_ns: i128,
    locked_by: ?Fd = null,
    /// True whenever in-memory `data`/`entries` may differ from `disk`/`disk_entries`.
    dirty: bool = false,
    /// True after a `fail_dropping` flush left un-flushed changes in cache without pending records.
    dropped: bool = false,

    fn clone(n: *const Node, gpa: Allocator) error{OutOfMemory}!Node {
        var out: Node = .{
            .kind = n.kind,
            .mode = n.mode,
            .uid = n.uid,
            .mtime_ns = n.mtime_ns,
            .locked_by = n.locked_by,
            .dirty = n.dirty,
            .dropped = n.dropped,
        };
        errdefer out.deinit(gpa);
        try out.data.appendSlice(gpa, n.data.items);
        try out.disk.appendSlice(gpa, n.disk.items);
        out.entries = try n.entries.clone(gpa);
        out.disk_entries = try n.disk_entries.clone(gpa);
        return out;
    }

    fn deinit(n: *Node, gpa: Allocator) void {
        n.data.deinit(gpa);
        n.disk.deinit(gpa);
        n.entries.deinit(gpa);
        n.disk_entries.deinit(gpa);
    }
};

/// One entry of one directory set to a node, or removed (borrowed call argument).
const EntrySpec = struct { dir: u32, name: []const u8, node: ?u32 };

/// Owned entry change stored inside `Pending`, keeping short names inline without heap churn.
const EntryChange = struct {
    dir: u32,
    node: ?u32,
    name_len: u16,
    name_heap: ?[]u8 = null,
    name_buf: [inline_cap]u8 = undefined,

    const inline_cap = 48;

    fn init(gpa: Allocator, dir: u32, name: []const u8, node: ?u32) error{OutOfMemory}!EntryChange {
        var out: EntryChange = .{
            .dir = dir,
            .node = node,
            .name_len = 0,
        };
        if (name.len <= inline_cap) {
            out.name_len = @intCast(name.len);
            @memcpy(out.name_buf[0..name.len], name);
        } else {
            out.name_heap = try gpa.dupe(u8, name);
        }
        return out;
    }

    fn slice(self: *const EntryChange) []const u8 {
        if (self.name_heap) |h| return h;
        return self.name_buf[0..self.name_len];
    }

    fn clone(self: *const EntryChange, gpa: Allocator) error{OutOfMemory}!EntryChange {
        return init(gpa, self.dir, self.slice(), self.node);
    }

    fn deinit(self: *EntryChange, gpa: Allocator) void {
        if (self.name_heap) |h| gpa.free(h);
    }
};

/// Owned write change stored inside `Pending`, keeping small writes inline without heap churn.
const WriteChange = struct {
    node: u32,
    offset: u64,
    handed: bool = false,
    len: usize,
    heap: ?[]u8 = null,
    buf: [inline_cap]u8 = undefined,

    const inline_cap = 256;

    fn init(gpa: Allocator, node: u32, offset: u64, bytes: []const u8) error{OutOfMemory}!WriteChange {
        var out: WriteChange = .{
            .node = node,
            .offset = offset,
            .len = bytes.len,
        };
        if (bytes.len <= inline_cap) {
            @memcpy(out.buf[0..bytes.len], bytes);
        } else {
            out.heap = try gpa.dupe(u8, bytes);
        }
        return out;
    }

    fn slice(self: *const WriteChange) []const u8 {
        if (self.heap) |h| return h;
        return self.buf[0..self.len];
    }

    fn clone(self: *const WriteChange, gpa: Allocator) error{OutOfMemory}!WriteChange {
        var out = try init(gpa, self.node, self.offset, self.slice());
        out.handed = self.handed;
        return out;
    }

    fn deinit(self: *WriteChange, gpa: Allocator) void {
        if (self.heap) |h| gpa.free(h);
    }
};

/// A change made but not flushed, in the order it was made.
const Pending = union(enum) {
    write: WriteChange,
    truncate: struct { node: u32, len: u64, handed: bool = false },
    /// The entries a call changed in one step: one, or the two of a rename.
    entries: struct { first: ?EntryChange, second: ?EntryChange },

    /// The file the change is of, when it was handed over.
    fn handedOf(p: *const Pending) ?u32 {
        return switch (p.*) {
            inline .write, .truncate => |*x| if (x.handed) x.node else null,
            .entries => null,
        };
    }

    fn clone(p: *const Pending, gpa: Allocator) error{OutOfMemory}!Pending {
        return switch (p.*) {
            .write => |*w| .{ .write = try w.clone(gpa) },
            .truncate => |t| .{ .truncate = t },
            .entries => |*e| blk: {
                const first: ?EntryChange = if (e.first) |*c| try c.clone(gpa) else null;
                errdefer if (first) |c| {
                    var tmp = c;
                    tmp.deinit(gpa);
                };
                const second: ?EntryChange = if (e.second) |*c| try c.clone(gpa) else null;
                break :blk .{ .entries = .{ .first = first, .second = second } };
            },
        };
    }

    fn deinit(p: *Pending, gpa: Allocator) void {
        switch (p.*) {
            .write => |*w| w.deinit(gpa),
            .truncate => {},
            .entries => |*e| {
                if (e.first) |*c| c.deinit(gpa);
                if (e.second) |*c| c.deinit(gpa);
            },
        }
    }
};

const OpenFile = struct {
    node: u32,
    read: bool,
    write: bool,
    append: bool,
    offset: u64 = 0,
    /// Opened before a crash: the process that held it is gone, and only `close` takes it.
    dead: bool = false,
};

pub const SimSys = struct {
    gpa: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    fds: std.AutoArrayHashMapUnmanaged(Fd, OpenFile) = .empty,
    next_fd: Fd = 3,
    /// Calls counted so far, all of them and by kind.
    calls: u64 = 0,
    op_calls: std.EnumArray(Op, u64) = .initFill(0),
    fault: ?Fault = null,
    /// Whether the fault was reached.
    struck: bool = false,
    /// The cut of the torn or partial write the fault struck.
    torn_cut: ?u64 = null,
    crashed: bool = false,
    /// Closes of a descriptor that was never open, or was closed already.
    bad_closes: u64 = 0,
    wall_ns: i64,
    awake_ns: u64 = 1_000_000_000,
    uid: sys.Uid = 501,
    prng: std.Random.DefaultPrng,
    /// Where a relative path starts.
    cwd: []const u8,
    /// Shown the bytes of every `writeAll` and `pwriteAll`, before the call is counted or a fault
    /// strikes it: what a process tried to write, whether it then reached the cache whole, cut
    /// short or not at all. Not counted.
    write_hook: ?WriteHook = null,
    /// Optional trace list capturing `CallMeta` for every non-crashed `enter` call.
    trace_ops: ?*std.ArrayList(CallMeta) = null,
    /// Optional snapshot destination filled once right before a `.crash` fault halts.
    crash_fork: ?*SimSys = null,

    pub const WriteHook = struct {
        ctx: *anyopaque,
        see: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    };

    pub const Options = struct {
        seed: u64 = 1,
        wall_ns: i64 = 1_764_288_000_000_000_000,
        /// The working directory: an absolute path the test makes, that outlives the machine.
        cwd: []const u8 = "/",
    };

    /// A machine with only its root directory, already on disk.
    pub fn init(gpa: Allocator, opts: Options) SimSys {
        std.debug.assert(opts.cwd.len > 0);
        std.debug.assert(opts.cwd[0] == '/');
        var s: SimSys = .{ .gpa = gpa, .wall_ns = opts.wall_ns, .prng = .init(opts.seed), .cwd = opts.cwd };
        s.nodes.append(gpa, .{ .kind = .directory, .mode = 0o755, .uid = s.uid, .mtime_ns = s.wall_ns }) catch oom();
        return s;
    }

    pub fn deinit(self: *SimSys) void {
        for (self.nodes.items) |*n| n.deinit(self.gpa);
        self.nodes.deinit(self.gpa);
        for (self.pending.items) |*p| p.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.fds.deinit(self.gpa);
    }

    /// Returns an independent deep copy of this machine using `gpa`, with `write_hook` cleared.
    pub fn clone(self: *const SimSys, gpa: Allocator) error{OutOfMemory}!SimSys {
        var out: SimSys = .{
            .gpa = gpa,
            .next_fd = self.next_fd,
            .calls = self.calls,
            .op_calls = self.op_calls,
            .fault = self.fault,
            .struck = self.struck,
            .torn_cut = self.torn_cut,
            .crashed = self.crashed,
            .bad_closes = self.bad_closes,
            .wall_ns = self.wall_ns,
            .awake_ns = self.awake_ns,
            .uid = self.uid,
            .prng = self.prng,
            .cwd = self.cwd,
            .write_hook = null,
            .trace_ops = null,
        };
        errdefer out.deinit();
        try out.nodes.ensureTotalCapacity(gpa, self.nodes.items.len);
        for (self.nodes.items) |*n| {
            out.nodes.appendAssumeCapacity(try n.clone(gpa));
        }
        try out.pending.ensureTotalCapacity(gpa, self.pending.items.len);
        for (self.pending.items) |*p| {
            out.pending.appendAssumeCapacity(try p.clone(gpa));
        }
        out.fds = try self.fds.clone(gpa);
        return out;
    }

    fn visitNodeCanonical(
        self: *const SimSys,
        raw_id: u32,
        canon_map: []u32,
        canon_next: *u32,
        hash_mtime: bool,
        h: *StateHasher,
    ) void {
        if (canon_map[raw_id] != std.math.maxInt(u32)) return;
        const cid = canon_next.*;
        canon_next.* += 1;
        canon_map[raw_id] = cid;

        const n = &self.nodes.items[raw_id];
        h.int(@as(u8, @backingInt(n.kind)));
        h.int(n.mode);
        h.int(n.uid);
        if (hash_mtime) h.int(n.mtime_ns);
        h.int(@as(u8, @intFromBool(n.locked_by != null)));
        h.int(n.data.items.len);
        h.update(n.data.items);
        h.int(n.disk.items.len);
        h.update(n.disk.items);

        if (n.kind == .directory) {
            inline for (.{ &n.entries, &n.disk_entries }) |map| {
                const entries = map.items.items;
                h.int(entries.len);
                for (entries) |*item| {
                    const k = item.slice();
                    const child = item.node;
                    h.int(k.len);
                    h.update(k);
                    self.visitNodeCanonical(child, canon_map, canon_next, hash_mtime, h);
                    h.int(canon_map[child]);
                }
            }
        }
    }

    /// Hashes the canonical reachable, pending, and open-descriptor state of this machine into
    /// `h`, returning the raw-to-canonical node table owned by `gpa` for `hashFd`. Exact bytes
    /// and directory entries are always hashed, including `.new-*` files. When `pending` is
    /// non-empty, `self.prng` is included so randomized crash modes keep full seed diversity.
    pub fn hashCanonical(
        self: *const SimSys,
        gpa: Allocator,
        hash_mtime: bool,
        h: *StateHasher,
    ) error{OutOfMemory}![]u32 {
        h.int(@as(u8, @intFromBool(self.crashed)));
        h.int(self.bad_closes);
        h.int(self.wall_ns);
        h.int(self.awake_ns);
        h.int(self.uid);
        if (self.pending.items.len > 0) {
            h.update(std.mem.asBytes(&self.prng.s));
        }

        const canon_map = try gpa.alloc(u32, self.nodes.items.len);
        errdefer gpa.free(canon_map);
        @memset(canon_map, std.math.maxInt(u32));
        var canon_next: u32 = 0;

        self.visitNodeCanonical(root_node, canon_map, &canon_next, hash_mtime, h);

        h.int(self.pending.items.len);
        for (self.pending.items) |*p| {
            h.int(@as(u8, @backingInt(std.meta.activeTag(p.*))));
            h.int(@as(u8, @intFromBool(p.handedOf() != null)));
            switch (p.*) {
                .write => |*w| {
                    self.visitNodeCanonical(w.node, canon_map, &canon_next, hash_mtime, h);
                    h.int(canon_map[w.node]);
                    h.int(w.offset);
                    const s = w.slice();
                    h.int(s.len);
                    h.update(s);
                },
                .truncate => |t| {
                    self.visitNodeCanonical(t.node, canon_map, &canon_next, hash_mtime, h);
                    h.int(canon_map[t.node]);
                    h.int(t.len);
                },
                .entries => |*e| {
                    inline for (.{ e.first, e.second }) |maybe| {
                        h.int(@as(u8, @intFromBool(maybe != null)));
                        if (maybe) |*c| {
                            self.visitNodeCanonical(c.dir, canon_map, &canon_next, hash_mtime, h);
                            h.int(canon_map[c.dir]);
                            h.int(@as(u8, @intFromBool(c.node != null)));
                            if (c.node) |cn| {
                                self.visitNodeCanonical(cn, canon_map, &canon_next, hash_mtime, h);
                                h.int(canon_map[cn]);
                            }
                            const nm = c.slice();
                            h.int(nm.len);
                            h.update(nm);
                        }
                    }
                },
            }
        }

        const fd_count = self.fds.count();
        h.int(fd_count);
        h.int(self.openFds());
        var stack_fds: [64]Fd = undefined;
        const heap_fds: ?[]Fd = if (fd_count > stack_fds.len) try gpa.alloc(Fd, fd_count) else null;
        defer if (heap_fds) |hf| gpa.free(hf);
        const sorted_fds: []Fd = if (heap_fds) |hf| hf else stack_fds[0..fd_count];
        @memcpy(sorted_fds, self.fds.keys());
        std.mem.sort(Fd, sorted_fds, {}, std.sort.asc(Fd));

        // Visit any unlinked nodes referenced by open/dead FDs in canonical FD order so every
        // full node field is hashed and aliased vs distinct unlinked nodes receive exact IDs.
        var unlinked_visited: u32 = 0;
        for (sorted_fds) |fd| {
            const f = self.fds.get(fd).?;
            if (canon_map[f.node] == std.math.maxInt(u32)) {
                unlinked_visited += 1;
                self.visitNodeCanonical(f.node, canon_map, &canon_next, hash_mtime, h);
            }
        }
        h.int(unlinked_visited);

        var fd_mix: StateHasher.SetMixer = .{};
        for (self.fds.keys(), self.fds.values()) |fd, f| {
            var fh: StateHasher = .{};
            fh.int(canon_map[f.node]);
            const holds_lock = self.nodes.items[f.node].locked_by == fd;
            const flags: [5]u8 = .{
                @intFromBool(f.read),
                @intFromBool(f.write),
                @intFromBool(f.append),
                @intFromBool(f.dead),
                @intFromBool(holds_lock),
            };
            fh.update(&flags);
            fh.int(f.offset);
            fd_mix.add(&fh);
        }
        fd_mix.finish(h);
        return canon_map;
    }

    /// Hashes the canonical descriptor properties of `fd` using `canon_map` from `hashCanonical`.
    pub fn hashFd(self: *const SimSys, fd: Fd, canon_map: []const u32, h: *StateHasher) void {
        if (fd < 0) {
            h.int(@as(u8, 0));
            return;
        }
        const f = self.fds.get(fd) orelse {
            h.int(@as(u8, 1));
            return;
        };
        h.int(@as(u8, 2));
        const holds_lock = self.nodes.items[f.node].locked_by == fd;
        h.int(@as(u8, @intFromBool(holds_lock)));
        if (canon_map[f.node] != std.math.maxInt(u32)) {
            h.int(@as(u8, 1));
            h.int(canon_map[f.node]);
        } else {
            h.int(@as(u8, 0));
            const un = &self.nodes.items[f.node];
            h.int(@as(u8, @backingInt(un.kind)));
            h.int(un.mode);
            h.int(un.uid);
            h.int(@as(u8, @intFromBool(un.locked_by != null)));
            h.int(un.data.items.len);
            h.update(un.data.items);
            h.int(un.disk.items.len);
            h.update(un.disk.items);
        }
        h.int(@as(u8, @intFromBool(f.read)));
        h.int(@as(u8, @intFromBool(f.write)));
        h.int(@as(u8, @intFromBool(f.append)));
        h.int(@as(u8, @intFromBool(f.dead)));
        h.int(f.offset);
    }

    /// Hashes the readable contents, names, and access permissions of the directory at `path`,
    /// or returns null when the machine is crashed, `path` is missing, is not a directory, or
    /// holds a subdirectory.
    pub fn dirContentHash(self: *const SimSys, path: []const u8) ?[16]u8 {
        if (self.crashed) return null;
        const dir_id = self.resolve(path) orelse return null;
        const dir = &self.nodes.items[dir_id];
        if (dir.kind != .directory) return null;
        var h: StateHasher = .{};
        h.int(dir.mode);
        h.int(dir.uid);
        h.int(self.uid);
        h.int(dir.entries.items.items.len);
        for (dir.entries.items.items) |*item| {
            const name = item.slice();
            const child = &self.nodes.items[item.node];
            if (child.kind != .file) return null;
            h.int(name.len);
            h.update(name);
            h.int(child.mode);
            h.int(child.uid);
            h.int(child.data.items.len);
            h.update(child.data.items);
        }
        return h.final();
    }

    /// The machine, as the engine's code takes it.
    pub fn ops(self: *SimSys) sys.Sys {
        return .{ .ctx = self, .vtable = &vtable };
    }

    // -----------------------------------------------------------------------------------------
    // What a test does to the machine
    // -----------------------------------------------------------------------------------------

    /// The machine stops: every change not flushed is lost, every descriptor is gone and every
    /// lock released. Calls fail until `restart`.
    pub fn crash(self: *SimSys) void {
        self.crashKeeping(0, 0);
    }

    /// The machine stops as in `crash`, but keeps the first `changes` not flushed, and `bytes`
    /// of the one after them when it is a write.
    pub fn crashKeeping(self: *SimSys, changes: usize, bytes: u64) void {
        const keep = @min(changes, self.pending.items.len);
        for (self.pending.items[0..keep]) |*p| self.toDisk(p, .whole);
        if (keep < self.pending.items.len and bytes > 0) self.toDisk(&self.pending.items[keep], .{ .cut = bytes });
        self.halt();
    }

    /// The machine stops with a part of what was not flushed kept, the part picked by the seed.
    pub fn crashTorn(self: *SimSys) void {
        const r = self.prng.random();
        const kept = r.uintAtMost(usize, self.pending.items.len);
        const bytes: u64 = if (kept < self.pending.items.len) switch (self.pending.items[kept]) {
            .write => |*w| r.uintLessThan(u64, w.len + 1),
            .truncate, .entries => 0,
        } else 0;
        self.crashKeeping(kept, bytes);
    }

    /// The machine stops after every change to entries and lengths not flushed reached the
    /// disk, and no byte written: a file that a write made longer keeps its new length, with
    /// zeros past its old end, as a file system that writes a file's size before its bytes.
    pub fn crashZeroFill(self: *SimSys) void {
        for (self.pending.items) |*p| self.toDisk(p, .zeros);
        self.halt();
    }

    /// The machine stops after any part of what was not flushed reached the disk, in no order:
    /// `r` picks for each change whether it is kept, and for a write kept whether whole, cut
    /// short or as zeros. What was flushed is always kept: a flush is the only order a disk
    /// keeps.
    pub fn crashOutOfOrder(self: *SimSys, r: std.Random) void {
        for (self.pending.items) |*p| {
            const keep: Keep = switch (p.*) {
                .write => |*w| switch (r.uintLessThan(u8, 4)) {
                    0 => .lost,
                    1 => .whole,
                    2 => .{ .cut = r.uintLessThan(u64, w.len + 1) },
                    else => .zeros,
                },
                .truncate, .entries => if (r.boolean()) .whole else .lost,
            };
            self.toDisk(p, keep);
        }
        self.halt();
    }

    pub fn crashAs(self: *SimSys, how: Crash) void {
        switch (how) {
            .lose_all => self.crash(),
            .keep_first => self.crashTorn(),
            .zero_fill => self.crashZeroFill(),
            .out_of_order => self.crashOutOfOrder(self.prng.random()),
        }
    }

    /// The machine stops: reads see what is on disk, the changes not flushed are gone, every
    /// descriptor is dead and every lock released.
    fn halt(self: *SimSys) void {
        for (self.pending.items) |*p| p.deinit(self.gpa);
        self.pending.clearRetainingCapacity();
        for (self.nodes.items) |*n| {
            if (n.dirty) {
                n.data.clearRetainingCapacity();
                n.data.appendSlice(self.gpa, n.disk.items) catch oom();
                n.entries.copyFrom(self.gpa, &n.disk_entries);
                n.dirty = false;
                n.dropped = false;
            }
            n.locked_by = null;
        }
        for (self.fds.values()) |*f| f.dead = true;
        self.crashed = true;
    }

    /// The machine starts again after a crash. Descriptors of before stay dead.
    pub fn restart(self: *SimSys) void {
        self.crashed = false;
    }

    /// Changes made and not flushed.
    pub fn pendingCount(self: *const SimSys) usize {
        return self.pending.items.len;
    }

    /// Descriptors this run opened and has not closed.
    pub fn openFds(self: *const SimSys) usize {
        var n: usize = 0;
        for (self.fds.values()) |f| n += @intFromBool(!f.dead);
        return n;
    }

    /// Fails unless every descriptor was closed once.
    pub fn expectNoLeaks(self: *const SimSys) error{ FdLeaked, BadClose }!void {
        if (self.fds.count() != 0) return error.FdLeaked;
        if (self.bad_closes != 0) return error.BadClose;
    }

    pub fn advance(self: *SimSys, ns: u64) void {
        self.awake_ns += ns;
        self.wall_ns += @intCast(ns);
    }

    /// Sets the wall clock, forward or back, as a clock the user or the network changed.
    pub fn setWall(self: *SimSys, ns: i64) void {
        self.wall_ns = ns;
    }

    /// Makes the directories of `path`, an absolute path, already on disk, as a machine where
    /// they were made long ago. Not counted, and never struck by a fault.
    pub fn mkdirDurable(self: *SimSys, path: []const u8) void {
        std.debug.assert(path.len > 0);
        std.debug.assert(path[0] == '/');
        var at = root_node;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (self.nodes.items[at].entries.get(name)) |n| {
                at = n;
                continue;
            }
            const n = self.newNode(.directory, 0o700);
            self.settleEntries(at, name, .lost);
            self.setEntry(&self.nodes.items[at].entries, name, n);
            self.setEntry(&self.nodes.items[at].disk_entries, name, n);
            at = n;
        }
    }

    /// A file at the absolute `path` with `bytes`, already on disk, over any change to it not
    /// flushed. Not counted.
    pub fn writeDurable(self: *SimSys, path: []const u8, bytes: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        self.mkdirDurable(parent);
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        const n = self.nodes.items[dir].entries.get(name) orelse blk: {
            const new = self.newNode(.file, 0o600);
            self.settleEntries(dir, name, .lost);
            self.setEntry(&self.nodes.items[dir].entries, name, new);
            self.setEntry(&self.nodes.items[dir].disk_entries, name, new);
            break :blk new;
        };
        self.settleFile(n, .lost);
        const node = &self.nodes.items[n];
        node.data.clearRetainingCapacity();
        node.data.appendSlice(self.gpa, bytes) catch oom();
        node.disk.clearRetainingCapacity();
        node.disk.appendSlice(self.gpa, bytes) catch oom();
    }

    /// The bytes of a file as a read would see them, or null when it is not there. Not counted.
    pub fn contents(self: *const SimSys, path: []const u8) ?[]const u8 {
        const n = self.resolve(path) orelse return null;
        return self.nodes.items[n].data.items;
    }

    /// A file reachable by a path, as a read sees it.
    pub const File = struct { path: []u8, bytes: []const u8 };

    /// Every file reachable from the root, as reads see them, by path. The caller frees each
    /// path and the list; the bytes are the machine's, valid until its next call. Not counted.
    pub fn files(self: *const SimSys, gpa: Allocator) error{OutOfMemory}![]File {
        var out: std.ArrayList(File) = .empty;
        errdefer {
            for (out.items) |f| gpa.free(f.path);
            out.deinit(gpa);
        }
        const Dir = struct { node: u32, path: []u8 };
        var stack: std.ArrayList(Dir) = .empty;
        defer {
            for (stack.items) |d| gpa.free(d.path);
            stack.deinit(gpa);
        }
        try stack.append(gpa, .{ .node = root_node, .path = try gpa.dupe(u8, "") });
        while (stack.pop()) |dir| {
            defer gpa.free(dir.path);
            const node = &self.nodes.items[dir.node];
            for (node.entries.items.items) |*item| {
                const name = item.slice();
                const child = item.node;
                const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir.path, name });
                switch (self.nodes.items[child].kind) {
                    .directory => stack.append(gpa, .{ .node = child, .path = path }) catch |err| {
                        gpa.free(path);
                        return err;
                    },
                    .file => out.append(gpa, .{ .path = path, .bytes = self.nodes.items[child].data.items }) catch |err| {
                        gpa.free(path);
                        return err;
                    },
                }
            }
        }
        std.mem.sort(File, out.items, {}, struct {
            fn less(_: void, a: File, b: File) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        return out.toOwnedSlice(gpa);
    }

    /// Every byte any file ever held still keeps, in the cache and on the disk, whether a path
    /// reaches it or not: a file removed keeps its bytes on a real disk until they are written
    /// over. Calls `visit` on each run of bytes. Not counted.
    pub fn eachKeptBytes(self: *const SimSys, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) void) void {
        for (self.nodes.items) |*n| switch (n.kind) {
            .file => {
                visit(ctx, n.data.items);
                visit(ctx, n.disk.items);
            },
            .directory => {},
        };
        for (self.pending.items) |*p| switch (p.*) {
            .write => |*w| visit(ctx, w.slice()),
            .truncate, .entries => {},
        };
    }

    pub fn exists(self: *const SimSys, path: []const u8) bool {
        return self.resolve(path) != null;
    }

    /// Changes the mode of a file or directory, as `chmod` would. Not counted.
    pub fn chmod(self: *SimSys, path: []const u8, mode: u32) void {
        const n = self.resolve(path).?;
        self.nodes.items[n].mode = mode & 0o7777;
    }

    /// Changes the owner of a file or directory, as `chown` by another user would. Not counted.
    pub fn chown(self: *SimSys, path: []const u8, uid: sys.Uid) void {
        const n = self.resolve(path).?;
        self.nodes.items[n].uid = uid;
    }

    /// Removes a file or a directory at the absolute `path` and everything under it, on disk
    /// too and over any change to its entry not flushed, as a user who deleted it would. Not
    /// counted.
    pub fn removeDurable(self: *SimSys, path: []const u8) void {
        const parent = std.fs.path.dirnamePosix(path) orelse "/";
        const dir = self.resolve(parent).?;
        const name = std.fs.path.basenamePosix(path);
        self.settleEntries(dir, name, .lost);
        removeEntry(self.gpa, &self.nodes.items[dir].entries, name);
        removeEntry(self.gpa, &self.nodes.items[dir].disk_entries, name);
    }

    /// Moves a file or a directory from the absolute `from` to the absolute `to`, which must not
    /// be there, on disk too and over any change to either entry not flushed, as a user who
    /// moved it would. It stays the same file: a descriptor open on it still reaches it. Not
    /// counted.
    pub fn moveDurable(self: *SimSys, from: []const u8, to: []const u8) void {
        const n = self.resolve(from).?;
        std.debug.assert(self.resolve(to) == null);
        const src = self.resolve(std.fs.path.dirnamePosix(from) orelse "/").?;
        const src_name = std.fs.path.basenamePosix(from);
        const dst = self.resolve(std.fs.path.dirnamePosix(to) orelse "/").?;
        const dst_name = std.fs.path.basenamePosix(to);
        self.settleEntries(src, src_name, .lost);
        self.settleEntries(dst, dst_name, .lost);
        removeEntry(self.gpa, &self.nodes.items[src].entries, src_name);
        removeEntry(self.gpa, &self.nodes.items[src].disk_entries, src_name);
        self.setEntry(&self.nodes.items[dst].entries, dst_name, n);
        self.setEntry(&self.nodes.items[dst].disk_entries, dst_name, n);
    }

    // -----------------------------------------------------------------------------------------
    // Inside the machine
    // -----------------------------------------------------------------------------------------

    const Plan = enum { go, refuse, crash_after, torn, partial, drop };

    /// Counts a call and applies the fault that strikes it.
    fn enter(self: *SimSys, op: Op) Plan {
        return self.enterCall(op, false);
    }

    fn enterCall(self: *SimSys, op: Op, no_write: bool) Plan {
        if (self.crashed) return .refuse;
        self.calls += 1;
        self.op_calls.getPtr(op).* += 1;
        if (self.trace_ops) |list| {
            list.append(self.gpa, .{
                .op = op,
                .pending_len = @intCast(self.pending.items.len),
                .no_write = no_write,
            }) catch oom();
        }
        const f = self.fault orelse return .go;
        const n = if (f.op) |only| (if (only == op) self.op_calls.get(op) else return .go) else self.calls;
        if (n != f.at) return .go;
        self.fault = null;
        self.struck = true;
        self.torn_cut = f.cut;
        return switch (f.effect) {
            .fail => .refuse,
            .fail_partial => switch (op) {
                .write, .pwrite => .partial,
                else => .refuse,
            },
            .fail_dropping => switch (op) {
                .flush, .flush_dir => .drop,
                else => .refuse,
            },
            .crash => {
                if (self.crash_fork) |dst| {
                    dst.* = self.clone(self.gpa) catch oom();
                    self.crash_fork = null;
                }
                self.crash();
                return .refuse;
            },
            .crash_after => .crash_after,
            .torn => .torn,
            .crash_partial => {
                self.crashTorn();
                return .refuse;
            },
            .crash_zero_fill => {
                self.crashZeroFill();
                return .refuse;
            },
            .crash_out_of_order => {
                self.crashOutOfOrder(self.prng.random());
                return .refuse;
            },
        };
    }

    /// The end of a call struck after it was made, or before it for a call that writes nothing.
    fn after(self: *SimSys, plan: Plan) bool {
        switch (plan) {
            .go, .refuse, .partial, .drop => return false,
            .crash_after => self.crash(),
            .torn => self.crashKeeping(self.pending.items.len, 0),
        }
        return true;
    }

    fn newNode(self: *SimSys, kind: Kind, mode: u32) u32 {
        const n: u32 = @intCast(self.nodes.items.len);
        self.nodes.append(self.gpa, .{ .kind = kind, .mode = mode, .uid = self.uid, .mtime_ns = self.wall_ns }) catch oom();
        return n;
    }

    fn setEntry(self: *SimSys, map: *DirEntries, name: []const u8, node: u32) void {
        map.set(self.gpa, name, node);
    }

    /// Changes an entry as reads see it, and keeps the change for the disk.
    fn changeEntries(self: *SimSys, first: EntrySpec, second: ?EntrySpec) void {
        for ([_]?EntrySpec{ first, second }) |maybe| {
            const ch = maybe orelse continue;
            const dir_node = &self.nodes.items[ch.dir];
            dir_node.dirty = true;
            const map = &dir_node.entries;
            if (ch.node) |n| self.setEntry(map, ch.name, n) else removeEntry(self.gpa, map, ch.name);
        }
        self.pending.append(self.gpa, .{ .entries = .{
            .first = EntryChange.init(self.gpa, first.dir, first.name, first.node) catch oom(),
            .second = if (second) |s| EntryChange.init(self.gpa, s.dir, s.name, s.node) catch oom() else null,
        } }) catch oom();
    }

    /// Applies what a crash or a flush keeps of one change not flushed to the disk.
    fn toDisk(self: *SimSys, p: *const Pending, keep: Keep) void {
        switch (keep) {
            .lost => return,
            .whole, .cut, .zeros => {},
        }
        switch (p.*) {
            .write => |*w| {
                const node = &self.nodes.items[w.node];
                node.dirty = true;
                const disk = &node.disk;
                const bytes = w.slice();
                switch (keep) {
                    .lost => {},
                    .whole => writeAt(self.gpa, disk, w.offset, bytes),
                    .cut => |c| writeAt(self.gpa, disk, w.offset, bytes[0..@intCast(@min(c, bytes.len))]),
                    .zeros => if (disk.items.len < w.offset + bytes.len) resize(self.gpa, disk, w.offset + bytes.len),
                }
            },
            .truncate => |t| {
                const node = &self.nodes.items[t.node];
                node.dirty = true;
                resize(self.gpa, &node.disk, t.len);
            },
            .entries => |*e| {
                if (e.first) |*ch| {
                    self.nodes.items[ch.dir].dirty = true;
                    self.entryToDisk(ch);
                }
                if (e.second) |*ch| {
                    self.nodes.items[ch.dir].dirty = true;
                    self.entryToDisk(ch);
                }
            },
        }
    }

    fn entryToDisk(self: *SimSys, ch: *const EntryChange) void {
        const map = &self.nodes.items[ch.dir].disk_entries;
        const name = ch.slice();
        if (ch.node) |n| self.setEntry(map, name, n) else removeEntry(self.gpa, map, name);
    }

    /// Takes the changes to the bytes and length of `node` not flushed out of the list, in the
    /// order they were made: onto the disk with `.whole`, dropped with `.lost`.
    fn settleFile(self: *SimSys, node: u32, keep: Keep) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const mine = switch (self.pending.items[i]) {
                .write => |w| w.node == node,
                .truncate => |t| t.node == node,
                .entries => false,
            };
            if (!mine) {
                i += 1;
                continue;
            }
            var p = self.pending.orderedRemove(i);
            self.toDisk(&p, keep);
            p.deinit(self.gpa);
        }
        const n = &self.nodes.items[node];
        if (keep == .lost) {
            n.dropped = true;
            n.dirty = true;
        } else if (keep == .whole and !n.dropped) {
            n.dirty = false;
        }
    }

    /// Takes what was handed over out of the list, in the order it was made: onto the disk with `.whole`,
    /// dropped with `.lost`. Its files stay `dirty`: other changes of theirs may be left.
    fn settleHanded(self: *SimSys, keep: Keep) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const node = self.pending.items[i].handedOf() orelse {
                i += 1;
                continue;
            };
            self.nodes.items[node].dirty = true;
            if (keep == .lost) self.nodes.items[node].dropped = true;
            var p = self.pending.orderedRemove(i);
            self.toDisk(&p, keep);
            p.deinit(self.gpa);
        }
    }

    /// Takes the changes to the entries of `dir` not flushed out of the list, in the order they
    /// were made, those of the entry `only` alone when it is given: onto the disk with `.whole`,
    /// dropped with `.lost`. The other half of a rename stays.
    fn settleEntries(self: *SimSys, dir: u32, only: ?[]const u8, keep: Keep) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            switch (self.pending.items[i]) {
                .write, .truncate => {},
                .entries => |*e| {
                    inline for (.{ "first", "second" }) |side| {
                        if (@field(e, side)) |*ch| if (ch.dir == dir and (only == null or std.mem.eql(u8, ch.slice(), only.?))) {
                            switch (keep) {
                                .lost => {},
                                .whole, .cut, .zeros => self.entryToDisk(ch),
                            }
                            ch.deinit(self.gpa);
                            @field(e, side) = null;
                        };
                    }
                    if (e.first == null and e.second == null) {
                        _ = self.pending.orderedRemove(i);
                        continue;
                    }
                },
            }
            i += 1;
        }
        if (only == null) {
            const d = &self.nodes.items[dir];
            if (keep == .lost) {
                d.dropped = true;
                d.dirty = true;
            } else if (keep == .whole and !d.dropped) {
                d.dirty = false;
            }
        }
    }

    /// The node at `abs` (an absolute path) as reads see it, or null.
    fn resolveAbs(self: *const SimSys, abs: []const u8) ?u32 {
        var stack: [64]u32 = undefined;
        var depth: usize = 1;
        stack[0] = root_node;
        var it = std.mem.tokenizeScalar(u8, abs, '/');
        while (it.next()) |name| {
            const at = &self.nodes.items[stack[depth - 1]];
            if (at.kind != .directory) return null;
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (depth > 1) depth -= 1;
                continue;
            }
            const next = at.entries.get(name) orelse return null;
            if (depth == stack.len) return null;
            stack[depth] = next;
            depth += 1;
        }
        return stack[depth - 1];
    }

    /// Keeps relative-path formatting (and its 4 KiB buffer) out of the hot absolute-path frame.
    noinline fn resolveRelative(self: *const SimSys, path: []const u8) ?u32 {
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ self.cwd, path }) catch return null;
        return self.resolveAbs(abs);
    }

    /// The node at `path` as reads see it, or null.
    fn resolve(self: *const SimSys, path: []const u8) ?u32 {
        std.debug.assert(path.len > 0);
        if (path[0] == '/') return self.resolveAbs(path);
        return self.resolveRelative(path);
    }

    const Parent = struct { dir: u32, name: []const u8 };

    noinline fn parentOfRelative(self: *const SimSys, path: []const u8, name: []const u8) error{ NotFound, NotDir }!Parent {
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ self.cwd, path }) catch return error.NotFound;
        const dir = self.resolveAbs(std.fs.path.dirnamePosix(abs) orelse "/") orelse return error.NotFound;
        if (self.nodes.items[dir].kind != .directory) return error.NotDir;
        return .{ .dir = dir, .name = name };
    }

    /// The directory that holds `path`, which must be there, and the name in it.
    fn parentOf(self: *const SimSys, path: []const u8) error{ NotFound, NotDir }!Parent {
        const name = std.fs.path.basenamePosix(path);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NotDir;
        if (path[0] != '/') return self.parentOfRelative(path, name);
        const dir = self.resolveAbs(std.fs.path.dirnamePosix(path) orelse "/") orelse return error.NotFound;
        if (self.nodes.items[dir].kind != .directory) return error.NotDir;
        return .{ .dir = dir, .name = name };
    }

    /// Whether this user may read, or write, a node: the owner's bits for its owner, the
    /// others' bits for anyone else.
    fn allows(self: *const SimSys, n: u32, write: bool) bool {
        const node = &self.nodes.items[n];
        const bits: u32 = if (node.uid == self.uid) 0o600 else 0o006;
        const want: u32 = if (write) 0o222 else 0o444;
        return node.mode & bits & want != 0;
    }

    fn file(self: *SimSys, fd: Fd) ?*OpenFile {
        const f = self.fds.getPtr(fd) orelse return null;
        if (f.dead) return null;
        return f;
    }

    fn dirNode(self: *SimSys, fd: Fd) ?u32 {
        const f = self.file(fd) orelse return null;
        if (self.nodes.items[f.node].kind != .directory) return null;
        return f.node;
    }

    fn validLeaf(name: []const u8) bool {
        return name.len > 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and std.mem.indexOfScalar(u8, name, '/') == null;
    }

    fn doOpen(self: *SimSys, path: []const u8, mode: sys.OpenMode, dir_only: bool) sys.OpenError!Fd {
        if (dir_only and std.mem.eql(u8, path, "/")) {
            if (!self.allows(root_node, false)) return error.AccessDenied;
            const fd = self.next_fd;
            self.next_fd += 1;
            self.fds.put(self.gpa, fd, .{ .node = root_node, .read = true, .write = false, .append = false }) catch oom();
            return fd;
        }
        const parent = self.parentOf(path) catch |err| switch (err) {
            error.NotFound => return error.NotFound,
            error.NotDir => return error.OpenFailed,
        };
        return self.doOpenIn(parent.dir, parent.name, mode, dir_only);
    }

    fn doOpenIn(self: *SimSys, dir: u32, name: []const u8, mode: sys.OpenMode, dir_only: bool) sys.OpenError!Fd {
        if (!validLeaf(name)) return error.OpenFailed;
        const access: struct { read: bool, write: bool, create: bool, exclusive: bool, trunc: bool, append: bool } = switch (mode) {
            .read => .{ .read = true, .write = false, .create = false, .exclusive = false, .trunc = false, .append = false },
            .write_create => .{ .read = false, .write = true, .create = true, .exclusive = false, .trunc = true, .append = false },
            .write_existing => .{ .read = false, .write = true, .create = false, .exclusive = false, .trunc = false, .append = false },
            .read_write_create => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = false, .append = false },
            .read_write_new => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = true, .append = false },
            .create_exclusive => .{ .read = true, .write = true, .create = true, .exclusive = true, .trunc = false, .append = false },
            .append_create => .{ .read = true, .write = true, .create = true, .exclusive = false, .trunc = false, .append = true },
        };
        const found = self.nodes.items[dir].entries.get(name);
        const n = if (found) |n| blk: {
            if (access.exclusive) return error.AlreadyExists;
            const node = &self.nodes.items[n];
            if (dir_only and node.kind != .directory) return error.AccessDenied;
            if (!dir_only and node.kind == .directory) return if (access.write) error.OpenFailed else error.AccessDenied;
            if (access.read and !self.allows(n, false)) return error.AccessDenied;
            if (access.write and !self.allows(n, true)) return error.AccessDenied;
            // A file empty in the cache may still hold bytes on disk, after a flush that dropped
            // its changes: the truncation is a change of its own all the same.
            if (access.trunc and (node.data.items.len > 0 or node.disk.items.len > 0)) {
                node.data.clearRetainingCapacity();
                node.mtime_ns = self.wall_ns;
                node.dirty = true;
                self.pending.append(self.gpa, .{ .truncate = .{ .node = n, .len = 0 } }) catch oom();
            }
            break :blk n;
        } else blk: {
            if (!access.create or dir_only) return error.NotFound;
            if (!self.allows(dir, true)) return error.AccessDenied;
            const n = self.newNode(.file, 0o600);
            self.changeEntries(.{ .dir = dir, .name = name, .node = n }, null);
            break :blk n;
        };
        const fd = self.next_fd;
        self.next_fd += 1;
        self.fds.put(self.gpa, fd, .{ .node = n, .read = access.read, .write = access.write, .append = access.append }) catch oom();
        return fd;
    }

    fn doWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError!void {
        const f = self.file(fd) orelse return error.WriteFailed;
        if (!f.write) return error.WriteFailed;
        const node = &self.nodes.items[f.node];
        const offset = if (at) |o| o else if (f.append) node.data.items.len else f.offset;
        writeAt(self.gpa, &node.data, offset, bytes);
        node.mtime_ns = self.wall_ns;
        node.dirty = true;
        if (at == null) f.offset = offset + bytes.len;
        self.pending.append(self.gpa, .{ .write = WriteChange.init(self.gpa, f.node, offset, bytes) catch oom() }) catch oom();
    }

    /// A write struck by a torn fault: a part of it reaches the cache, then the machine stops
    /// with everything not flushed kept.
    fn tornWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError {
        if (bytes.len > 0) {
            const cut: usize = if (self.torn_cut) |c| @intCast(@min(c, bytes.len - 1)) else self.prng.random().uintLessThan(usize, bytes.len);
            self.doWrite(fd, bytes[0..cut], at) catch |err| switch (err) {
                // A write the descriptor refuses changes nothing; the machine stops all the same.
                error.WriteFailed => {},
            };
        }
        self.crashKeeping(self.pending.items.len, 0);
        return error.WriteFailed;
    }

    /// A write struck by `fail_partial`: a first part of it reaches the cache, then it fails.
    fn partialWrite(self: *SimSys, fd: Fd, bytes: []const u8, at: ?u64) sys.WriteError {
        if (bytes.len == 0) return error.WriteFailed;
        const cut: usize = if (self.torn_cut) |c| @intCast(@min(c, bytes.len - 1)) else self.prng.random().uintLessThan(usize, bytes.len);
        if (cut > 0) self.doWrite(fd, bytes[0..cut], at) catch |err| switch (err) {
            // A write the descriptor refuses changes nothing.
            error.WriteFailed => {},
        };
        return error.WriteFailed;
    }

    fn doRead(self: *SimSys, fd: Fd, buf: []u8, at: ?u64) sys.ReadError!usize {
        const f = self.file(fd) orelse return error.ReadFailed;
        if (!f.read) return error.ReadFailed;
        const node = &self.nodes.items[f.node];
        if (node.kind == .directory) return error.ReadFailed;
        const offset = at orelse f.offset;
        const len = node.data.items.len;
        const from: usize = @intCast(@min(offset, len));
        const n = @min(buf.len, len - from);
        @memcpy(buf[0..n], node.data.items[from..][0..n]);
        if (at == null) f.offset = from + n;
        return n;
    }

    fn info(self: *const SimSys, n: u32) sys.Info {
        const node = &self.nodes.items[n];
        return .{
            .dev = 1,
            .ino = n,
            .uid = node.uid,
            .mode = node.mode,
            .size = node.data.items.len,
            .kind = switch (node.kind) {
                .file => .file,
                .directory => .directory,
            },
            .mtime_ns = node.mtime_ns,
        };
    }

    fn doMkdir(self: *SimSys, path: []const u8, exclusive: bool) sys.WriteError!void {
        const parent = self.parentOf(path) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
        return self.doMkdirIn(parent.dir, parent.name, exclusive);
    }

    fn doMkdirIn(self: *SimSys, dir: u32, name: []const u8, exclusive: bool) sys.WriteError!void {
        if (!validLeaf(name)) return error.WriteFailed;
        if (self.nodes.items[dir].entries.get(name) != null) {
            if (exclusive) return error.WriteFailed;
            return;
        }
        if (!self.allows(dir, true)) return error.WriteFailed;
        const n = self.newNode(.directory, 0o700);
        self.changeEntries(.{ .dir = dir, .name = name, .node = n }, null);
    }

    const RenameMode = enum { replace, preserve, swap };

    fn doRename(self: *SimSys, from: []const u8, to: []const u8, swap: bool) sys.WriteError!sys.Placed {
        const src = self.parentOf(from) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
        const dst = self.parentOf(to) catch |err| switch (err) {
            error.NotFound, error.NotDir => return error.WriteFailed,
        };
        return self.doRenameIn(src.dir, src.name, dst.dir, dst.name, if (swap) .swap else .replace) catch |err| switch (err) {
            error.WriteFailed, error.AlreadyExists => return error.WriteFailed,
        };
    }

    fn doRenameIn(self: *SimSys, src_dir: u32, src_name: []const u8, dst_dir: u32, dst_name: []const u8, how: RenameMode) (sys.WriteError || error{AlreadyExists})!sys.Placed {
        if (!validLeaf(src_name) or !validLeaf(dst_name)) return error.WriteFailed;
        const moved = self.nodes.items[src_dir].entries.get(src_name) orelse return error.WriteFailed;
        const over = self.nodes.items[dst_dir].entries.get(dst_name);
        if (over) |o| {
            if (how == .preserve) return error.AlreadyExists;
            if (o == moved) return .renamed;
            const a = self.nodes.items[moved].kind;
            const b = self.nodes.items[o].kind;
            if (how == .replace) {
                if (a != b) return error.WriteFailed;
                if (b == .directory and self.nodes.items[o].entries.count() != 0) return error.WriteFailed;
            }
        }
        if (how == .swap) if (over) |o| {
            self.changeEntries(
                .{ .dir = dst_dir, .name = dst_name, .node = moved },
                .{ .dir = src_dir, .name = src_name, .node = o },
            );
            return .swapped;
        };
        // The new name first, then the old one gone: one step, as the disk sees it.
        self.changeEntries(
            .{ .dir = dst_dir, .name = dst_name, .node = moved },
            .{ .dir = src_dir, .name = src_name, .node = null },
        );
        return .renamed;
    }

    fn doRealpath(self: *const SimSys, path: []const u8, buf: *[sys.path_max]u8) sys.OpenError![]const u8 {
        _ = self.resolve(path) orelse return error.NotFound;
        var abs_buf: [sys.path_max]u8 = undefined;
        const abs = if (path.len > 0 and path[0] == '/')
            path
        else
            std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ self.cwd, path }) catch return error.NameTooLong;
        var parts: [64][]const u8 = undefined;
        var depth: usize = 0;
        var it = std.mem.tokenizeScalar(u8, abs, '/');
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                depth -|= 1;
                continue;
            }
            if (depth == parts.len) return error.NameTooLong;
            parts[depth] = name;
            depth += 1;
        }
        var w: std.Io.Writer = .fixed(buf);
        if (depth == 0) w.writeAll("/") catch |err| switch (err) {
            error.WriteFailed => return error.NameTooLong,
        };
        for (parts[0..depth]) |p| w.print("/{s}", .{p}) catch |err| switch (err) {
            error.WriteFailed => return error.NameTooLong,
        };
        return w.buffered();
    }

    // -----------------------------------------------------------------------------------------
    // The table
    // -----------------------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *SimSys {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: sys.Sys.VTable = .{
        .open = open,
        .openAt = openAt,
        .openDir = openDir,
        .openDirAt = openDirAt,
        .close = close,
        .writeAll = writeAll,
        .pwriteAll = pwriteAll,
        .readFull = readFull,
        .preadFull = preadFull,
        .flush = flush,
        .flushDir = flushDir,
        .flushDirFd = flushDirFd,
        .truncate = truncate,
        .unlink = unlink,
        .unlinkAt = unlinkAt,
        .rmdir = rmdir,
        .rmdirAt = rmdirAt,
        .rename = rename,
        .renameAt = renameAt,
        .renamePreserveAt = renamePreserveAt,
        .renameOrSwap = renameOrSwap,
        .renameOrSwapAt = renameOrSwapAt,
        .mkdirPrivate = mkdirPrivate,
        .mkdirExclusive = mkdirExclusive,
        .mkdirExclusiveAt = mkdirExclusiveAt,
        .stat = stat,
        .statAt = statAt,
        .fstat = fstat,
        .listDir = listDir,
        .filesAmong = filesAmong,
        .filesAmongAt = filesAmongAt,
        .lockExclusive = lockExclusive,
        .realpath = realpath,
        .geteuid = geteuid,
        .wallNs = wallNs,
        .awakeNs = awakeNs,
        .randomBytes = randomBytes,
        .peerIdentity = peerIdentity,
        .handOver = handOver,
    };

    /// Every peer of a simulated machine is the same program, the same on every run: Ravine's
    /// app as a development build signs it, ad hoc. Not counted.
    fn peerIdentity(_: *anyopaque, _: Fd, out: *peer_auth.Identity) void {
        out.* = sim_peer;
    }

    fn open(ctx: *anyopaque, path: [:0]const u8, mode: sys.OpenMode) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enterCall(.open, mode == .read);
        if (plan == .refuse) return error.OpenFailed;
        const result = self.doOpen(path, mode, false);
        return self.handedOut(plan, result);
    }

    fn openAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8, mode: sys.OpenMode) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enterCall(.open, mode == .read);
        if (plan == .refuse) return error.OpenFailed;
        const d = self.dirNode(dir) orelse return error.OpenFailed;
        const result = self.doOpenIn(d, name, mode, false);
        return self.handedOut(plan, result);
    }

    /// A descriptor made by a call after which the machine stopped never reached the process.
    fn handedOut(self: *SimSys, plan: Plan, result: sys.OpenError!Fd) sys.OpenError!Fd {
        if (!self.after(plan)) return result;
        if (result) |fd| {
            _ = self.fds.swapRemove(fd);
        } else |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => {},
        }
        return error.OpenFailed;
    }

    fn openDir(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enter(.open_dir);
        if (plan == .refuse) return error.OpenFailed;
        const result = self.doOpen(path, .read, true);
        return self.handedOut(plan, result);
    }

    fn openDirAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8) sys.OpenError!Fd {
        const self = of(ctx);
        const plan = self.enter(.open_dir);
        if (plan == .refuse) return error.OpenFailed;
        const d = self.dirNode(dir) orelse return error.OpenFailed;
        const result = self.doOpenIn(d, name, .read, true);
        return self.handedOut(plan, result);
    }

    fn close(ctx: *anyopaque, fd: Fd) void {
        const self = of(ctx);
        const f = self.fds.get(fd) orelse {
            self.bad_closes += 1;
            return;
        };
        const node = &self.nodes.items[f.node];
        if (node.locked_by == fd) node.locked_by = null;
        _ = self.fds.swapRemove(fd);
    }

    fn writeAll(ctx: *anyopaque, fd: Fd, bytes: []const u8) sys.WriteError!void {
        const self = of(ctx);
        if (self.write_hook) |h| h.see(h.ctx, bytes);
        const plan = self.enterCall(.write, bytes.len == 0);
        switch (plan) {
            .refuse, .drop => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, null),
            .partial => return self.partialWrite(fd, bytes, null),
            .go, .crash_after => {},
        }
        const result = self.doWrite(fd, bytes, null);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn pwriteAll(ctx: *anyopaque, fd: Fd, bytes: []const u8, offset: u64) sys.WriteError!void {
        const self = of(ctx);
        if (self.write_hook) |h| h.see(h.ctx, bytes);
        const plan = self.enterCall(.pwrite, bytes.len == 0);
        switch (plan) {
            .refuse, .drop => return error.WriteFailed,
            .torn => return self.tornWrite(fd, bytes, offset),
            .partial => return self.partialWrite(fd, bytes, offset),
            .go, .crash_after => {},
        }
        const result = self.doWrite(fd, bytes, offset);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn readFull(ctx: *anyopaque, fd: Fd, buf: []u8) sys.ReadError!usize {
        const self = of(ctx);
        const plan = self.enter(.read);
        if (plan == .refuse) return error.ReadFailed;
        const result = self.doRead(fd, buf, null);
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn preadFull(ctx: *anyopaque, fd: Fd, buf: []u8, offset: u64) sys.ReadError!usize {
        const self = of(ctx);
        const plan = self.enter(.pread);
        if (plan == .refuse) return error.ReadFailed;
        const result = self.doRead(fd, buf, offset);
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn flush(ctx: *anyopaque, fd: Fd) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush);
        if (plan == .refuse or plan == .partial) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const f = self.file(fd) orelse return error.WriteFailed;
        if (plan == .drop) {
            self.settleHanded(.lost);
            self.settleFile(f.node, .lost);
            return error.WriteFailed;
        }
        self.settleHanded(.whole);
        self.settleFile(f.node, .whole);
        if (self.after(plan)) return error.WriteFailed;
    }

    /// For the faults and the counts, a call of `flush`: one that would fail does here, and only what the
    /// file itself holds is dropped.
    fn handOver(ctx: *anyopaque, fd: Fd) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush);
        const f = self.file(fd) orelse return error.WriteFailed;
        if (plan == .drop) self.settleFile(f.node, .lost);
        if (plan == .go or plan == .crash_after) for (self.pending.items) |*p| switch (p.*) {
            inline .write, .truncate => |*x| x.handed = x.handed or x.node == f.node,
            .entries => {},
        };
        if (self.after(plan) or plan != .go) return error.WriteFailed;
    }

    fn flushDir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush_dir);
        if (plan == .refuse or plan == .partial) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const dir = self.resolve(path) orelse return error.WriteFailed;
        if (self.nodes.items[dir].kind != .directory) return error.WriteFailed;
        if (plan == .drop) {
            self.settleHanded(.lost);
            self.settleEntries(dir, null, .lost);
            return error.WriteFailed;
        }
        self.settleHanded(.whole);
        self.settleEntries(dir, null, .whole);
        if (self.after(plan)) return error.WriteFailed;
    }

    fn flushDirFd(ctx: *anyopaque, fd: Fd) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.flush_dir);
        if (plan == .refuse or plan == .partial) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const dir = self.dirNode(fd) orelse return error.WriteFailed;
        if (plan == .drop) {
            self.settleHanded(.lost);
            self.settleEntries(dir, null, .lost);
            return error.WriteFailed;
        }
        self.settleHanded(.whole);
        self.settleEntries(dir, null, .whole);
        if (self.after(plan)) return error.WriteFailed;
    }

    fn truncate(ctx: *anyopaque, fd: Fd, len: u64) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.truncate);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const f = self.file(fd) orelse return error.WriteFailed;
        if (!f.write) return error.WriteFailed;
        const node = &self.nodes.items[f.node];
        resize(self.gpa, &node.data, len);
        node.dirty = true;
        self.pending.append(self.gpa, .{ .truncate = .{ .node = f.node, .len = len } }) catch oom();
        if (self.after(plan)) return error.WriteFailed;
    }

    fn unlink(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.unlink);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result: sys.WriteError!void = blk: {
            const parent = self.parentOf(path) catch |err| switch (err) {
                error.NotFound => break :blk {},
                error.NotDir => break :blk error.WriteFailed,
            };
            const n = self.nodes.items[parent.dir].entries.get(parent.name) orelse break :blk {};
            if (self.nodes.items[n].kind == .directory) break :blk error.WriteFailed;
            self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = null }, null);
        };
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn unlinkAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.unlink);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result: sys.WriteError!void = blk: {
            const d = self.dirNode(dir) orelse break :blk error.WriteFailed;
            if (!validLeaf(name)) break :blk error.WriteFailed;
            const n = self.nodes.items[d].entries.get(name) orelse break :blk {};
            if (self.nodes.items[n].kind == .directory) break :blk error.WriteFailed;
            self.changeEntries(.{ .dir = d, .name = name, .node = null }, null);
        };
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn rmdir(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rmdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result: sys.WriteError!void = blk: {
            const parent = self.parentOf(path) catch |err| switch (err) {
                error.NotFound => break :blk {},
                error.NotDir => break :blk error.WriteFailed,
            };
            const n = self.nodes.items[parent.dir].entries.get(parent.name) orelse break :blk {};
            const node = &self.nodes.items[n];
            if (node.kind != .directory or node.entries.count() != 0) break :blk error.WriteFailed;
            self.changeEntries(.{ .dir = parent.dir, .name = parent.name, .node = null }, null);
        };
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn rmdirAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rmdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result: sys.WriteError!void = blk: {
            const d = self.dirNode(dir) orelse break :blk error.WriteFailed;
            if (!validLeaf(name)) break :blk error.WriteFailed;
            const n = self.nodes.items[d].entries.get(name) orelse break :blk {};
            const node = &self.nodes.items[n];
            if (node.kind != .directory or node.entries.count() != 0) break :blk error.WriteFailed;
            self.changeEntries(.{ .dir = d, .name = name, .node = null }, null);
        };
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn rename(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rename);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doRename(from, to, false);
        if (self.after(plan)) return error.WriteFailed;
        _ = try result;
    }

    fn renameAt(ctx: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.rename);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const sd = self.dirNode(from_dir) orelse return error.WriteFailed;
        const dd = self.dirNode(to_dir) orelse return error.WriteFailed;
        const result = self.doRenameIn(sd, from, dd, to, .replace);
        if (self.after(plan)) return error.WriteFailed;
        _ = result catch |err| switch (err) {
            error.WriteFailed, error.AlreadyExists => return error.WriteFailed,
        };
    }

    fn renamePreserveAt(ctx: *anyopaque, from_dir: Fd, from: [:0]const u8, to_dir: Fd, to: [:0]const u8) (sys.WriteError || error{AlreadyExists})!void {
        const self = of(ctx);
        const plan = self.enter(.rename);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const sd = self.dirNode(from_dir) orelse return error.WriteFailed;
        const dd = self.dirNode(to_dir) orelse return error.WriteFailed;
        const result = self.doRenameIn(sd, from, dd, to, .preserve);
        if (self.after(plan)) return error.WriteFailed;
        _ = try result;
    }

    fn renameOrSwap(ctx: *anyopaque, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
        const self = of(ctx);
        const plan = self.enter(.rename_or_swap);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doRename(from, to, true);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn renameOrSwapAt(ctx: *anyopaque, dir: Fd, from: [:0]const u8, to: [:0]const u8) sys.WriteError!sys.Placed {
        const self = of(ctx);
        const plan = self.enter(.rename_or_swap);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const d = self.dirNode(dir) orelse return error.WriteFailed;
        const result = self.doRenameIn(d, from, d, to, .swap);
        if (self.after(plan)) return error.WriteFailed;
        return result catch |err| switch (err) {
            error.WriteFailed, error.AlreadyExists => return error.WriteFailed,
        };
    }

    fn mkdirPrivate(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.mkdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doMkdir(path, false);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn mkdirExclusive(ctx: *anyopaque, path: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.mkdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const result = self.doMkdir(path, true);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn mkdirExclusiveAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8) sys.WriteError!void {
        const self = of(ctx);
        const plan = self.enter(.mkdir);
        if (plan == .refuse) return error.WriteFailed;
        if (plan == .torn) {
            _ = self.after(plan);
            return error.WriteFailed;
        }
        const d = self.dirNode(dir) orelse return error.WriteFailed;
        const result = self.doMkdirIn(d, name, true);
        if (self.after(plan)) return error.WriteFailed;
        return result;
    }

    fn stat(ctx: *anyopaque, path: [:0]const u8) sys.OpenError!sys.Info {
        const self = of(ctx);
        const plan = self.enter(.stat);
        if (plan == .refuse) return error.OpenFailed;
        const result: sys.OpenError!sys.Info = if (self.resolve(path)) |n| self.info(n) else error.NotFound;
        if (self.after(plan)) return error.OpenFailed;
        return result;
    }

    fn statAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8) sys.OpenError!sys.Info {
        const self = of(ctx);
        const plan = self.enter(.stat);
        if (plan == .refuse) return error.OpenFailed;
        const result: sys.OpenError!sys.Info = blk: {
            const d = self.dirNode(dir) orelse break :blk error.OpenFailed;
            if (!validLeaf(name)) break :blk error.OpenFailed;
            const n = self.nodes.items[d].entries.get(name) orelse break :blk error.NotFound;
            break :blk self.info(n);
        };
        if (self.after(plan)) return error.OpenFailed;
        return result;
    }

    fn fstat(ctx: *anyopaque, fd: Fd) sys.ReadError!sys.Info {
        const self = of(ctx);
        const plan = self.enter(.fstat);
        if (plan == .refuse) return error.ReadFailed;
        const result: sys.ReadError!sys.Info = if (self.file(fd)) |f| self.info(f.node) else error.ReadFailed;
        if (self.after(plan)) return error.ReadFailed;
        return result;
    }

    fn listDir(ctx: *anyopaque, gpa: Allocator, path: [:0]const u8) sys.ListError![][]u8 {
        const self = of(ctx);
        const plan = self.enter(.list_dir);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        const n = self.resolve(path) orelse return error.NotFound;
        const node = &self.nodes.items[n];
        if (node.kind != .directory) return error.AccessDenied;
        if (!self.allows(n, false)) return error.AccessDenied;
        const names = try gpa.alloc([]u8, node.entries.count());
        var made: usize = 0;
        errdefer {
            for (names[0..made]) |name| gpa.free(name);
            gpa.free(names);
        }
        for (node.entries.items.items) |*item| {
            names[made] = try gpa.dupe(u8, item.slice());
            made += 1;
        }
        return names;
    }

    fn filesAmong(ctx: *anyopaque, path: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
        std.debug.assert(names.len <= 32);
        const self = of(ctx);
        const plan = self.enter(.files_among);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        const n = self.resolve(path) orelse return error.NotFound;
        return self.filesAmongNode(n, names);
    }

    fn filesAmongAt(ctx: *anyopaque, dir: Fd, name: [:0]const u8, names: []const []const u8) sys.OpenError!?u32 {
        std.debug.assert(names.len <= 32);
        const self = of(ctx);
        const plan = self.enter(.files_among);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        const d = self.dirNode(dir) orelse return error.OpenFailed;
        if (!validLeaf(name)) return error.OpenFailed;
        const n = self.nodes.items[d].entries.get(name) orelse return error.NotFound;
        return self.filesAmongNode(n, names);
    }

    fn filesAmongNode(self: *const SimSys, n: u32, names: []const []const u8) sys.OpenError!?u32 {
        const node = &self.nodes.items[n];
        if (node.kind != .directory) return error.AccessDenied;
        if (!self.allows(n, false)) return error.AccessDenied;
        var held: u32 = 0;
        for (node.entries.items.items) |*item| {
            const name = item.slice();
            const child = item.node;
            const i = for (names, 0..) |want, i| {
                if (std.mem.eql(u8, want, name)) break i;
            } else return null;
            if (self.nodes.items[child].kind != .file) return null;
            held |= @as(u32, 1) << @intCast(i);
        }
        return held;
    }

    fn lockExclusive(ctx: *anyopaque, fd: Fd) sys.LockError!void {
        const self = of(ctx);
        const plan = self.enter(.lock);
        if (plan == .refuse) return error.LockFailed;
        if (self.after(plan)) return error.LockFailed;
        const f = self.file(fd) orelse return error.LockFailed;
        const node = &self.nodes.items[f.node];
        if (node.locked_by) |holder| {
            if (holder != fd and self.file(holder) != null) return error.AlreadyLocked;
        }
        node.locked_by = fd;
    }

    fn realpath(ctx: *anyopaque, path: [:0]const u8, buf: *[sys.path_max]u8) sys.OpenError![]const u8 {
        const self = of(ctx);
        const plan = self.enter(.realpath);
        if (plan == .refuse) return error.OpenFailed;
        if (self.after(plan)) return error.OpenFailed;
        return self.doRealpath(path, buf);
    }

    fn geteuid(ctx: *anyopaque) sys.Uid {
        return of(ctx).uid;
    }

    fn wallNs(ctx: *anyopaque) sys.ClockError!i64 {
        const self = of(ctx);
        const plan = self.enter(.wall_clock);
        if (plan == .refuse) return error.ClockFailed;
        if (self.after(plan)) return error.ClockFailed;
        return self.wall_ns;
    }

    fn awakeNs(ctx: *anyopaque) sys.ClockError!u64 {
        const self = of(ctx);
        const plan = self.enter(.awake_clock);
        if (plan == .refuse) return error.ClockFailed;
        if (self.after(plan)) return error.ClockFailed;
        return self.awake_ns;
    }

    fn randomBytes(ctx: *anyopaque, buf: []u8) sys.EntropyError!void {
        of(ctx).prng.random().bytes(buf);
    }
};

/// Memory runs out only in a test that is broken: the simulation has nothing to stand on then.
fn oom() noreturn {
    @panic("the simulated machine is out of memory");
}

/// Writes `bytes` at `offset`, growing the file with zeros up to it; a write of no bytes changes
/// nothing, as `pwrite` of none.
fn writeAt(gpa: Allocator, list: *std.ArrayList(u8), offset: u64, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const at: usize = @intCast(offset);
    if (list.items.len < at + bytes.len) resize(gpa, list, at + bytes.len);
    @memcpy(list.items[at..][0..bytes.len], bytes);
}

/// Cuts a file to `len` bytes, or grows it with zeros.
fn resize(gpa: Allocator, list: *std.ArrayList(u8), len: u64) void {
    const n: usize = @intCast(len);
    const old = list.items.len;
    list.resize(gpa, n) catch oom();
    if (n > old) @memset(list.items[old..], 0);
}

fn removeEntry(gpa: Allocator, map: *DirEntries, name: []const u8) void {
    map.remove(gpa, name);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn writeFile(s: *const sys.Sys, path: [:0]const u8, bytes: []const u8, flush_it: bool) !void {
    const fd = try s.open(path, .write_create);
    defer s.close(fd);
    try s.writeAll(fd, bytes);
    if (flush_it) try s.flush(fd);
}

test "what was handed over is durable once a flush of another file passes, and lost for good when one drops it" {
    for ([_]enum { none, passes, drops }{ .none, .passes, .drops }) |flushed| {
        var first: SimSys = .init(testing.allocator, .{});
        defer first.deinit();
        const before = first.ops();
        const a = try before.open("/a", .create_exclusive);
        const b = try before.open("/b", .create_exclusive);
        try before.flushDir("/");
        try before.writeAll(a, "handed");
        try before.handOver(a);
        try before.writeAll(a, " and not");
        var sim = try first.clone(testing.allocator);
        defer sim.deinit();
        const s = sim.ops();
        if (flushed == .drops) sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail_dropping };
        if (flushed != .none) s.flush(b) catch |err| try testing.expectEqual(error.WriteFailed, err);
        if (flushed == .drops) try s.flush(b);
        sim.crash();
        sim.restart();
        try testing.expectEqualStrings(if (flushed == .passes) "handed" else "", sim.contents("/a") orelse return error.TestUnexpectedResult);
    }
}

test "a write not flushed is lost in a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "old");
    try writeFile(&s, "/d/f", "new bytes", false);
    try testing.expectEqualStrings("new bytes", sim.contents("/d/f").?);
    sim.crash();
    try testing.expectError(error.OpenFailed, s.open("/d/f", .read));
    sim.restart();
    try testing.expectEqualStrings("old", sim.contents("/d/f").?);
    try sim.expectNoLeaks();
}

test "a flushed file in a directory never flushed is lost in a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    try writeFile(&s, "/d/f", "bytes", true);
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/f"));

    // A directory made and flushed, in a parent never flushed, goes with what is in it.
    try s.mkdirPrivate("/d/sub");
    try writeFile(&s, "/d/sub/f", "bytes", true);
    try s.flushDir("/d/sub");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/sub"));
}

test "a flushed file in a flushed directory survives a crash" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    try writeFile(&s, "/d/f", "bytes", true);
    try s.flushDir("/d");
    // A rename not flushed is lost; flushed, it stays.
    try s.rename("/d/f", "/d/g");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("bytes", sim.contents("/d/f").?);
    try testing.expect(!sim.exists("/d/g"));
    try s.rename("/d/f", "/d/g");
    try s.flushDir("/d");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("bytes", sim.contents("/d/g").?);
    try testing.expect(!sim.exists("/d/f"));
    try sim.expectNoLeaks();
}

test "a crash keeps a prefix of what was not flushed, in order" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "");
    const fd = try s.open("/d/f", .read_write_create);
    try s.pwriteAll(fd, "first ", 0);
    try s.pwriteAll(fd, "second", 6);
    try testing.expectEqual(@as(usize, 2), sim.pendingCount());
    // The first write whole, and three bytes of the second.
    sim.crashKeeping(1, 3);
    s.close(fd);
    sim.restart();
    try testing.expectEqualStrings("first sec", sim.contents("/d/f").?);
    try sim.expectNoLeaks();

    // A torn fault cuts the write it strikes, and keeps it last.
    sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .torn };
    const fd2 = try s.open("/d/f", .read_write_create);
    try testing.expectError(error.WriteFailed, s.pwriteAll(fd2, "0123456789", 9));
    s.close(fd2);
    try testing.expect(sim.struck and sim.crashed);
    sim.restart();
    const after = sim.contents("/d/f").?;
    try testing.expect(after.len >= 9 and after.len < 19);
    try testing.expectEqualStrings("first sec", after[0..9]);
    try testing.expect(std.mem.startsWith(u8, "0123456789", after[9..]));
}

test "a fault strikes the k-th call, and a sweep reaches every call" {
    const Run = struct {
        fn run(s: *const sys.Sys) !void {
            try s.mkdirPrivate("/d");
            try s.flushDir("/");
            try s.writeFileAtomic("/d", "f", "hello");
            const back = try s.readFileAlloc(testing.allocator, "/d/f", 100);
            defer testing.allocator.free(back);
            if (!std.mem.eql(u8, back, "hello")) return error.TestUnexpectedResult;
        }
    };
    var total: u64 = 0;
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        try Run.run(&sim.ops());
        total = sim.calls;
        try sim.expectNoLeaks();
    }
    try testing.expect(total >= 8);
    for (1..total + 1) |k| {
        for (std.enums.values(Effect)) |effect| {
            var sim: SimSys = .init(testing.allocator, .{ .seed = k });
            defer sim.deinit();
            sim.fault = .{ .at = k, .effect = effect };
            const s = sim.ops();
            if (Run.run(&s)) |_| {
                return error.TestUnexpectedResult;
            } else |err| switch (err) {
                error.WriteFailed, error.OpenFailed, error.ReadFailed => {},
                else => return err,
            }
            try testing.expect(sim.struck);
            // A failed call leaves no descriptor open; a crash leaves none alive.
            try testing.expectEqual(@as(usize, 0), sim.openFds());
            sim.restart();
            // What a reader finds after it is the old file or the new one, never a part.
            if (sim.contents("/d/f")) |bytes| try testing.expectEqualStrings("hello", bytes);
        }
    }
}

test "a descriptor left open or closed twice is found" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const fd = try s.open("/d/f", .read_write_create);
    try testing.expectError(error.FdLeaked, sim.expectNoLeaks());
    s.close(fd);
    try sim.expectNoLeaks();
    s.close(fd);
    try testing.expectError(error.BadClose, sim.expectNoLeaks());
}

test "locks, modes, owners, clocks and entropy" {
    var sim: SimSys = .init(testing.allocator, .{ .seed = 7 });
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const a = try s.open("/d/lock", .read_write_create);
    const b = try s.open("/d/lock", .read_write_create);
    try s.lockExclusive(a);
    try testing.expectError(error.AlreadyLocked, s.lockExclusive(b));
    s.close(a);
    try s.lockExclusive(b);
    // A crash releases every lock.
    sim.crash();
    s.close(b);
    sim.restart();
    const c = try s.open("/d/lock", .read_write_create);
    try s.lockExclusive(c);
    s.close(c);

    sim.chmod("/d", 0o755);
    try testing.expect((try s.stat("/d")).sharedWithOthers());
    sim.chown("/d/lock", 0);
    try testing.expectEqual(@as(sys.Uid, 0), (try s.stat("/d/lock")).uid);
    try testing.expectError(error.AccessDenied, s.open("/d/lock", .read));

    const t0 = try s.wallNs();
    sim.advance(5);
    try testing.expectEqual(t0 + 5, try s.wallNs());
    sim.setWall(t0 - 1_000_000_000);
    try testing.expectEqual(t0 - 1_000_000_000, try s.wallNs());
    sim.fault = .{ .at = 1, .op = .awake_clock, .effect = .fail };
    try testing.expectError(error.ClockFailed, s.awakeNs());
    try testing.expect((try s.awakeNs()) > 0);

    var x: [8]u8 = undefined;
    var y: [8]u8 = undefined;
    try s.randomBytes(&x);
    var again: SimSys = .init(testing.allocator, .{ .seed = 7 });
    defer again.deinit();
    try again.ops().randomBytes(&y);
    try testing.expectEqualSlices(u8, &x, &y);
    try testing.expectError(error.NotFound, s.listDir(testing.allocator, "/nowhere"));
    try testing.expectError(error.AccessDenied, s.listDir(testing.allocator, "/d/lock"));
    const among = [_][]const u8{ "a", "b" };
    try testing.expectError(error.NotFound, s.filesAmong("/nowhere", &among));
    try testing.expectError(error.AccessDenied, s.filesAmong("/d/lock", &among));
    try sim.expectNoLeaks();
}

test "a rename across directories, a swap and a real path" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/a");
    sim.mkdirDurable("/b");
    sim.writeDurable("/a/x", "x");
    sim.writeDurable("/b/y", "y");
    try testing.expectEqual(sys.Placed.swapped, try s.renameOrSwap("/a/x", "/b/y"));
    try testing.expectEqualStrings("y", sim.contents("/a/x").?);
    try testing.expectEqualStrings("x", sim.contents("/b/y").?);
    // Only the half in the flushed directory survives.
    try s.flushDir("/b");
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("x", sim.contents("/a/x").?);
    try testing.expectEqualStrings("x", sim.contents("/b/y").?);
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("/a/x", try s.realpath("/b/../a/./x", &buf));
    try testing.expectError(error.NotFound, s.realpath("/a/none", &buf));
}

test "a write that made a file longer leaves zeros where only its length reached the disk" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "abc");
    const fd = try s.open("/d/f", .read_write_create);
    // Within the old length: the bytes on disk stay. Past it: the new length, as zeros.
    try s.pwriteAll(fd, "XY", 0);
    try s.pwriteAll(fd, "defgh", 3);
    s.close(fd);
    // A file made and written: its entry and its length, never its bytes.
    try writeFile(&s, "/d/new", "hello", false);
    sim.crashZeroFill();
    sim.restart();
    try testing.expectEqualStrings("abc\x00\x00\x00\x00\x00", sim.contents("/d/f").?);
    try testing.expectEqualStrings("\x00\x00\x00\x00\x00", sim.contents("/d/new").?);

    // The same, as a fault before a call.
    sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .crash_zero_fill };
    try testing.expectError(error.WriteFailed, writeFile(&s, "/d/g", "bytes", true));
    sim.restart();
    try testing.expectEqualStrings("\x00\x00\x00\x00\x00", sim.contents("/d/g").?);
    try sim.expectNoLeaks();
}

test "a write that fails part way leaves its first part in the cache, and the machine goes on" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "");
    {
        const fd = try s.open("/d/f", .read_write_create);
        defer s.close(fd);
        sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .fail_partial, .cut = 4 };
        try testing.expectError(error.WriteFailed, s.pwriteAll(fd, "0123456789", 0));
        try testing.expect(sim.struck and !sim.crashed);
        try testing.expectEqualStrings("0123", sim.contents("/d/f").?);
        // A part written is a change like any other: durable once flushed.
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("0123", sim.contents("/d/f").?);

    // A write at the descriptor's offset moves it by the part written.
    const fd = try s.open("/d/f", .read_write_create);
    defer s.close(fd);
    sim.fault = .{ .at = sim.op_calls.get(.write) + 1, .op = .write, .effect = .fail_partial, .cut = 1 };
    try testing.expectError(error.WriteFailed, s.writeAll(fd, "ab"));
    try s.writeAll(fd, "Z");
    try testing.expectEqualStrings("aZ23", sim.contents("/d/f").?);
}

/// Whether `got` is what a crash may leave of `want` written into an empty file: nothing, a
/// first part of it, or as many zeros.
fn isPartOf(want: []const u8, got: []const u8) bool {
    if (std.mem.startsWith(u8, want, got)) return true;
    return got.len == want.len and std.mem.allEqual(u8, got, 0);
}

test "a crash in no order keeps any part of what was not flushed, and all that was" {
    var later_kept_alone = false;
    var later_entry_kept_alone = false;
    var cut = false;
    var zeros = false;
    for (1..200) |seed| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = seed });
        defer sim.deinit();
        const s = sim.ops();
        sim.writeDurable("/d/a", "");
        sim.writeDurable("/d/b", "");
        sim.mkdirDurable("/e");
        try writeFile(&s, "/d/kept", "durable", true);
        try s.flushDir("/d");
        try writeFile(&s, "/d/a", "first", false);
        try writeFile(&s, "/d/b", "second", false);
        try writeFile(&s, "/e/one", "", false);
        try writeFile(&s, "/e/two", "", false);
        sim.crashOutOfOrder(sim.prng.random());
        sim.restart();
        try testing.expectEqualStrings("durable", sim.contents("/d/kept").?);
        const a = sim.contents("/d/a").?;
        const b = sim.contents("/d/b").?;
        try testing.expect(isPartOf("first", a));
        try testing.expect(isPartOf("second", b));
        later_kept_alone = later_kept_alone or (a.len == 0 and std.mem.eql(u8, b, "second"));
        later_entry_kept_alone = later_entry_kept_alone or (!sim.exists("/e/one") and sim.exists("/e/two"));
        cut = cut or (a.len > 0 and a.len < 5);
        zeros = zeros or (b.len == 6 and b[0] == 0);
    }
    try testing.expect(later_kept_alone and later_entry_kept_alone and cut and zeros);
}

test "a flush that fails may drop what it would have made durable, and no later flush makes it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    sim.writeDurable("/d/f", "old");
    // `fail` leaves the change waiting: the next flush makes it durable.
    {
        const fd = try s.open("/d/f", .write_existing);
        defer s.close(fd);
        try s.pwriteAll(fd, "one", 0);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail };
        try testing.expectError(error.WriteFailed, s.flush(fd));
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("one", sim.contents("/d/f").?);

    // `fail_dropping` drops it: reads still see it, the next flush succeeds, a crash takes it.
    {
        const fd = try s.open("/d/f", .write_existing);
        defer s.close(fd);
        try s.pwriteAll(fd, "two", 0);
        sim.fault = .{ .at = sim.op_calls.get(.flush) + 1, .op = .flush, .effect = .fail_dropping };
        try testing.expectError(error.WriteFailed, s.flush(fd));
        try testing.expect(!sim.crashed);
        try testing.expectEqualStrings("two", sim.contents("/d/f").?);
        try s.flush(fd);
    }
    sim.crash();
    sim.restart();
    try testing.expectEqualStrings("one", sim.contents("/d/f").?);

    // The same for a directory's entries.
    try writeFile(&s, "/d/g", "g", true);
    sim.fault = .{ .at = sim.op_calls.get(.flush_dir) + 1, .op = .flush_dir, .effect = .fail_dropping };
    try testing.expectError(error.WriteFailed, s.flushDir("/d"));
    try testing.expect(sim.exists("/d/g"));
    try s.flushDir("/d");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/g"));
    try sim.expectNoLeaks();
}

test "a relative path starts at the working directory" {
    var sim: SimSys = .init(testing.allocator, .{ .cwd = "/work" });
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/work");
    try s.mkdirPrivate("data");
    try writeFile(&s, "data/f", "bytes", true);
    try s.flushDir("data");
    try testing.expectEqualStrings("bytes", sim.contents("/work/data/f").?);
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("/work/data/f", try s.realpath("data/./f", &buf));
    // `.` is the working directory, and `/` the root: only flushing `.` keeps `data`.
    try s.flushDir("/");
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/work/data"));
    try s.mkdirPrivate("data");
    try s.flushDir(".");
    sim.crash();
    sim.restart();
    try testing.expect(sim.exists("/work/data"));
    try sim.expectNoLeaks();
}

test "the write hook sees every write, whether it is refused, cut short or made" {
    const Seen = struct {
        bytes: u64 = 0,
        writes: u64 = 0,
        fn see(ctx: *anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            self.bytes += bytes.len;
        }
    };
    var seen: Seen = .{};
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.write_hook = .{ .ctx = &seen, .see = Seen.see };
    const s = sim.ops();
    sim.mkdirDurable("/d");
    const fd = try s.open("/d/f", .read_write_create);
    defer s.close(fd);
    try s.writeAll(fd, "made");
    sim.fault = .{ .at = sim.op_calls.get(.write) + 1, .op = .write, .effect = .fail };
    try testing.expectError(error.WriteFailed, s.writeAll(fd, "refused"));
    sim.fault = .{ .at = sim.op_calls.get(.pwrite) + 1, .op = .pwrite, .effect = .fail_partial, .cut = 2 };
    try testing.expectError(error.WriteFailed, s.pwriteAll(fd, "cut short", 0));
    try testing.expectEqual(@as(u64, 3), seen.writes);
    try testing.expectEqual(@as(u64, "made".len + "refused".len + "cut short".len), seen.bytes);
    // Nothing a test does to the machine itself is shown.
    sim.writeDurable("/d/g", "durable");
    try testing.expectEqual(@as(u64, 3), seen.writes);
}

test "a directory read for named files sees which of them it holds, and null for anything else" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const s = sim.ops();
    const names = [_][]const u8{ "a", "b" };
    sim.mkdirDurable("/d");
    try testing.expectEqual(@as(?u32, 0), try s.filesAmong("/d", &names));
    sim.writeDurable("/d/b", "x");
    try testing.expectEqual(@as(?u32, 0b10), try s.filesAmong("/d", &names));
    sim.mkdirDurable("/d/a");
    try testing.expectEqual(@as(?u32, null), try s.filesAmong("/d", &names));
    sim.mkdirDurable("/e");
    sim.writeDurable("/e/a", "x");
    sim.writeDurable("/e/other", "x");
    try testing.expectEqual(@as(?u32, null), try s.filesAmong("/e", &names));
    try testing.expectError(error.AccessDenied, s.filesAmong("/e/a", &names));
    sim.fault = .{ .at = sim.op_calls.get(.files_among) + 1, .op = .files_among, .effect = .fail };
    try testing.expectError(error.OpenFailed, s.filesAmong("/d", &names));
    try sim.expectNoLeaks();
}

test "the new files writeFileAtomic left before their rename are removed, and nothing else" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/d");
    const s = sim.ops();
    // What a stop before the rename leaves.
    sim.fault = .{ .at = 1, .op = .rename, .effect = .torn };
    try testing.expectError(error.WriteFailed, s.writeFileAtomic("/d", "f", "hello"));
    sim.restart();
    const kept = [_][]const u8{ "/d/f.new-1f", "/d/.new-", "/d/.new-1F", "/d/.new-xyz", "/d/.new-0123456789abcdef0", "/d/head" };
    for (kept) |p| sim.writeDurable(p, "x");
    try s.removeNewFiles(testing.allocator, "/d");
    const files = try sim.files(testing.allocator);
    defer {
        for (files) |f| testing.allocator.free(f.path);
        testing.allocator.free(files);
    }
    try testing.expectEqual(kept.len, files.len);
    for (kept) |p| try testing.expect(sim.exists(p));
}

test "a cloned simulated machine diverges independently from its snapshot without leaking" {
    var sim: SimSys = .init(testing.allocator, .{ .seed = 9 });
    defer sim.deinit();
    const s = sim.ops();
    sim.mkdirDurable("/d");
    try writeFile(&s, "/d/kept", "durable", true);
    try s.flushDir("/d");
    const fd = try s.open("/d/open", .read_write_create);
    try s.writeAll(fd, "pending");
    try s.rename("/d/kept", "/d/renamed");

    var copy = try sim.clone(testing.allocator);
    defer copy.deinit();
    try testing.expectEqual(sim.calls, copy.calls);
    try testing.expectEqual(sim.pendingCount(), copy.pendingCount());
    try testing.expectEqualStrings("pending", copy.contents("/d/open").?);

    // Mutate the clone: flush and close on the clone must not alter the original.
    const cs = copy.ops();
    try cs.flush(fd);
    cs.close(fd);
    try cs.flushDir("/d");
    copy.crash();
    copy.restart();
    try testing.expectEqualStrings("pending", copy.contents("/d/open").?);
    try testing.expect(copy.exists("/d/renamed"));
    try copy.expectNoLeaks();

    // Original still has pending writes, open fd, and pre-flush rename.
    s.close(fd);
    sim.crash();
    sim.restart();
    try testing.expect(!sim.exists("/d/open"));
    try testing.expect(sim.exists("/d/kept"));
    try testing.expect(!sim.exists("/d/renamed"));
    try sim.expectNoLeaks();
}

test "dirContentHash returns null when crashed and hashCanonical captures unlinked nodes, locks, .new-* files, and pending PRNG" {
    const canonOf = struct {
        fn digest(sim: *const SimSys) ![16]u8 {
            var h: StateHasher = .{};
            const map = try sim.hashCanonical(testing.allocator, false, &h);
            testing.allocator.free(map);
            return h.final();
        }
    }.digest;

    // 1. dirContentHash returns null on a crashed machine.
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.writeDurable("/d/a", "hello");
        try testing.expect(sim.dirContentHash("/d") != null);
        sim.crash();
        try testing.expect(sim.dirContentHash("/d") == null);
        sim.restart();
        try testing.expect(sim.dirContentHash("/d") != null);
    }

    // 2. Exact .new-<hex> entries are hashed, never collapsed to a single presence bit.
    {
        var a: SimSys = .init(testing.allocator, .{});
        defer a.deinit();
        var b: SimSys = .init(testing.allocator, .{});
        defer b.deinit();
        a.writeDurable("/d/.new-0123456789abcdef", "one");
        b.writeDurable("/d/.new-0123456789abcdef", "two");
        try testing.expect(!std.mem.eql(u8, &try canonOf(&a), &try canonOf(&b)));

        var c: SimSys = .init(testing.allocator, .{});
        defer c.deinit();
        c.writeDurable("/d/.new-fedcba9876543210", "one");
        try testing.expect(!std.mem.eql(u8, &try canonOf(&a), &try canonOf(&c)));
    }

    // 3. Exact lock ownership across two FDs on the same file is distinguished.
    {
        var a: SimSys = .init(testing.allocator, .{});
        defer a.deinit();
        var b: SimSys = .init(testing.allocator, .{});
        defer b.deinit();
        a.writeDurable("/d/f", "x");
        b.writeDurable("/d/f", "x");
        const sa = a.ops();
        const sb = b.ops();
        const fa1 = try sa.open("/d/f", .read_write_create);
        defer sa.close(fa1);
        const fa2 = try sa.open("/d/f", .read);
        defer sa.close(fa2);
        try sa.lockExclusive(fa1);

        const fb1 = try sb.open("/d/f", .read_write_create);
        defer sb.close(fb1);
        const fb2 = try sb.open("/d/f", .read);
        defer sb.close(fb2);
        try sb.lockExclusive(fb2);

        try testing.expect(!std.mem.eql(u8, &try canonOf(&a), &try canonOf(&b)));
    }

    // 4. Aliased vs distinct unlinked nodes with identical bytes are distinguished.
    {
        var aliased: SimSys = .init(testing.allocator, .{});
        defer aliased.deinit();
        aliased.writeDurable("/d/u", "same");
        const sa = aliased.ops();
        const a1 = try sa.open("/d/u", .read);
        defer sa.close(a1);
        const a2 = try sa.open("/d/u", .read);
        defer sa.close(a2);
        aliased.removeDurable("/d/u");

        var distinct: SimSys = .init(testing.allocator, .{});
        defer distinct.deinit();
        distinct.writeDurable("/d/u1", "same");
        distinct.writeDurable("/d/u2", "same");
        const sd = distinct.ops();
        const d1 = try sd.open("/d/u1", .read);
        defer sd.close(d1);
        const d2 = try sd.open("/d/u2", .read);
        defer sd.close(d2);
        distinct.removeDurable("/d/u1");
        distinct.removeDurable("/d/u2");

        try testing.expect(!std.mem.eql(u8, &try canonOf(&aliased), &try canonOf(&distinct)));
    }

    // 5. Pending changes include PRNG state; flushed state ignores PRNG differences.
    {
        var a: SimSys = .init(testing.allocator, .{ .seed = 1 });
        defer a.deinit();
        var b: SimSys = .init(testing.allocator, .{ .seed = 2 });
        defer b.deinit();
        a.writeDurable("/d/f", "x");
        b.writeDurable("/d/f", "x");
        try testing.expectEqualSlices(u8, &try canonOf(&a), &try canonOf(&b));

        const sa = a.ops();
        const sb = b.ops();
        try writeFile(&sa, "/d/f", "pending", false);
        try writeFile(&sb, "/d/f", "pending", false);
        try testing.expect(!std.mem.eql(u8, &try canonOf(&a), &try canonOf(&b)));
    }
}

test "resolve rejects dot and dotdot through non-directory and open rejects directory when not dir_only" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.writeDurable("/d/f", "hello");
    const s = sim.ops();
    try testing.expectError(error.NotFound, s.stat("/d/f/."));
    try testing.expectError(error.NotFound, s.stat("/d/f/.."));
    try testing.expectError(error.NotFound, s.stat("/d/f/../f"));
    try testing.expectError(error.AccessDenied, s.open("/d", .read));
    try testing.expectError(error.OpenFailed, s.open("/d", .write_create));
    const dfd = try s.openDir("/d");
    s.close(dfd);
    try sim.expectNoLeaks();
}
