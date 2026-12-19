//! The names of each file on the disk, commit by commit, as the disk source shows them. A name
//! is a directory's inode and an entry name, so a directory renamed changes no name below it.
//! The disk goes back with a restore: a count opened by one starts from its parent's names at the
//! commit of the checkpoint's moment.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");

const Count = types.Count;
const Tid = types.Tid;
const FileKey = types.FileKey;
const Entry = types.Entry;
const limits = types.limits;
const Error = types.Error;
const Counts = counts_mod.Counts;

pub const NameSet = struct {
    items: [limits.names_per_file]Entry = undefined,
    len: u8 = 0,

    pub fn slice(self: *const NameSet) []const Entry {
        return self.items[0..self.len];
    }

    pub fn has(self: *const NameSet, e: *const Entry) bool {
        for (self.slice()) |*x| {
            if (x.eql(e)) return true;
        }
        return false;
    }

    pub fn add(self: *NameSet, e: Entry) Error!void {
        if (self.has(&e)) return;
        if (self.len == limits.names_per_file) return error.TooMany;
        self.items[self.len] = e;
        self.len += 1;
    }

    pub fn remove(self: *NameSet, e: *const Entry) void {
        var i: u8 = 0;
        while (i < self.len) {
            if (self.items[i].eql(e)) {
                self.items[i] = self.items[self.len - 1];
                self.len -= 1;
            } else i += 1;
        }
    }

    pub fn eql(a: *const NameSet, b: *const NameSet) bool {
        if (a.len != b.len) return false;
        for (a.slice()) |*x| {
            if (!b.has(x)) return false;
        }
        return true;
    }
};

/// A directory inode and an interned name index in `Names`'s string pool.
pub const InternedEntry = struct {
    parent: u64,
    name: u16,

    pub fn eql(a: *const InternedEntry, b: *const InternedEntry) bool {
        return a.parent == b.parent and a.name == b.name;
    }
};

pub const InternedNameSet = struct {
    items: [limits.names_per_file]InternedEntry = undefined,
    len: u8 = 0,

    pub fn slice(self: *const InternedNameSet) []const InternedEntry {
        return self.items[0..self.len];
    }

    pub fn has(self: *const InternedNameSet, e: *const InternedEntry) bool {
        for (self.slice()) |*x| {
            if (x.eql(e)) return true;
        }
        return false;
    }

    pub fn add(self: *InternedNameSet, e: InternedEntry) Error!void {
        if (self.has(&e)) return;
        if (self.len == limits.names_per_file) return error.TooMany;
        self.items[self.len] = e;
        self.len += 1;
    }

    pub fn remove(self: *InternedNameSet, e: *const InternedEntry) void {
        var i: u8 = 0;
        while (i < self.len) {
            if (self.items[i].eql(e)) {
                self.items[i] = self.items[self.len - 1];
                self.len -= 1;
            } else i += 1;
        }
    }
};

const none_idx: u16 = std.math.maxInt(u16);
const pool_cap: usize = 8192;
const pool_hash_cap: usize = 16384;
const pool_bytes_cap: usize = 512 * 1024;
const step_bucket_count: usize = 2048;
const known_bucket_count: usize = 512;

/// What one commit did to one file's names.
const Step = struct {
    count: Count,
    file: FileKey,
    commit: Tid,
    next: u16,
    removed: InternedNameSet,
    added: InternedNameSet,
};
const Known = struct { file: FileKey, entry: InternedEntry, next: u16 };

pub const Names = struct {
    known: [limits.known_names]Known = undefined,
    known_len: u32 = 0,
    steps: [limits.name_steps]Step = undefined,
    step_len: u32 = 0,
    pool_bytes: [pool_bytes_cap]u8 = undefined,
    pool_bytes_len: u32 = 0,
    /// Packed `(off << 8) | len` into `pool_bytes` for each interned name.
    pool_spans: [pool_cap]u32 = undefined,
    pool_len: u16 = 0,
    pool_hash: [pool_hash_cap]u16 = @splat(none_idx),
    step_heads: [step_bucket_count]u16 = @splat(none_idx),
    step_tails: [step_bucket_count]u16 = @splat(none_idx),
    known_heads: [known_bucket_count]u16 = @splat(none_idx),

    /// Resets `self` in place without constructing a large literal on the stack.
    pub fn reset(self: *Names) void {
        self.known_len = 0;
        self.step_len = 0;
        self.pool_bytes_len = 0;
        self.pool_len = 0;
        @memset(&self.pool_hash, none_idx);
        @memset(&self.step_heads, none_idx);
        @memset(&self.step_tails, none_idx);
        @memset(&self.known_heads, none_idx);
    }

    fn hashName(text: []const u8) usize {
        var h: u64 = 0xcbf29ce484222325;
        for (text) |b| h = (h ^ b) *% 0x100000001b3;
        return @intCast(h & (pool_hash_cap - 1));
    }

    fn fileHash(file: FileKey) u64 {
        var h: u64 = file.ino *% 0x9e3779b97f4a7c15;
        h ^= (@as(u64, file.dev) << 32) | file.gen;
        h ^= h >> 33;
        h *%= 0xff51afd7ed558ccd;
        return h ^ (h >> 33);
    }

    fn stepBucket(count: Count, file: FileKey) usize {
        const h = fileHash(file) ^ (@as(u64, count) *% 0x9e3779b97f4a7c15);
        return @intCast(h & (step_bucket_count - 1));
    }

    fn knownBucket(file: FileKey) usize {
        return @intCast(fileHash(file) & (known_bucket_count - 1));
    }

    fn nameSlice(self: *const Names, id: u16) []const u8 {
        const span = self.pool_spans[id];
        const off: usize = span >> 8;
        const len: usize = span & 0xff;
        return self.pool_bytes[off .. off + len];
    }

    fn internName(self: *Names, text: []const u8) Error!u16 {
        if (text.len > limits.name) return error.TooLong;
        var slot = hashName(text);
        while (true) {
            const idx = self.pool_hash[slot];
            if (idx == none_idx) break;
            if (std.mem.eql(u8, self.nameSlice(idx), text)) return idx;
            slot = (slot + 1) & (pool_hash_cap - 1);
        }
        if (self.pool_len == pool_cap) return error.TooMany;
        if (self.pool_bytes_len + text.len > pool_bytes_cap) return error.TooMany;
        const id = self.pool_len;
        const off = self.pool_bytes_len;
        @memcpy(self.pool_bytes[off .. off + text.len], text);
        self.pool_spans[id] = (off << 8) | @as(u32, @intCast(text.len));
        self.pool_bytes_len += @intCast(text.len);
        self.pool_len += 1;
        self.pool_hash[slot] = id;
        return id;
    }

    fn internEntry(self: *Names, entry: Entry) Error!InternedEntry {
        return .{ .parent = entry.parent, .name = try self.internName(entry.name.slice()) };
    }

    fn materializeEntry(self: *const Names, ie: InternedEntry) Entry {
        const text = self.nameSlice(ie.name);
        var name: types.Name = .{};
        @memcpy(name.buf[0..text.len], text);
        name.len = @intCast(text.len);
        return .{ .parent = ie.parent, .name = name };
    }

    /// A name the disk showed before the first count's first commit.
    pub fn knownAtStart(self: *Names, file: FileKey, entry: Entry) Error!void {
        if (self.known_len == limits.known_names) return error.TooMany;
        const ie = try self.internEntry(entry);
        const idx: u16 = @intCast(self.known_len);
        const b = knownBucket(file);
        self.known[idx] = .{ .file = file, .entry = ie, .next = self.known_heads[b] };
        self.known_heads[b] = idx;
        self.known_len += 1;
    }

    /// The file's interned names once commit `commit` of count `count` was applied.
    pub fn atInterned(self: *const Names, counts: *const Counts, count: Count, file: FileKey, commit: Tid) Error!InternedNameSet {
        const Link = struct { count: Count, limit: Tid };
        var chain: [limits.counts]Link = undefined;
        var chain_len: u32 = 0;
        var c = count;
        var limit = commit;
        while (chain_len < limits.counts) {
            chain[chain_len] = .{ .count = c, .limit = limit };
            chain_len += 1;
            const info = try counts.infoConst(c);
            const p = info.parent orelse break;
            c = p.count;
            limit = p.commit;
        }
        var set: InternedNameSet = .{};
        var kcur = self.known_heads[knownBucket(file)];
        while (kcur != none_idx) {
            const k = &self.known[kcur];
            kcur = k.next;
            if (k.file.eql(file)) try set.add(k.entry);
        }
        var link = chain_len;
        while (link > 0) {
            link -= 1;
            const l = chain[link];
            var after: ?Tid = null;
            var cur = self.step_heads[stepBucket(l.count, file)];
            while (cur != none_idx) {
                const st = &self.steps[cur];
                cur = st.next;
                if (st.commit > l.limit) break;
                if (st.count != l.count or !st.file.eql(file)) continue;
                if (after) |a| {
                    if (st.commit <= a) continue;
                }
                for (st.removed.slice()) |*e| set.remove(e);
                for (st.added.slice()) |e| try set.add(e);
                after = st.commit;
            }
        }
        return set;
    }

    /// The file's names once commit `commit` of count `count` was applied: the commits of its
    /// past replayed in their order, whatever order the disk source delivered them in (the
    /// comparer gives back late what a crash lost).
    pub fn at(self: *const Names, counts: *const Counts, count: Count, file: FileKey, commit: Tid) Error!NameSet {
        const interned = try self.atInterned(counts, count, file, commit);
        var set: NameSet = .{};
        for (interned.slice()) |ie| {
            set.items[set.len] = self.materializeEntry(ie);
            set.len += 1;
        }
        return set;
    }

    /// Records one commit's facts: per file, the names it removes and the names it gives.
    pub fn apply(self: *Names, count: Count, commit: Tid, facts: []const types.FileFact) Error!void {
        for (facts, 0..) |*f, i| {
            const file = f.file orelse continue;
            if (!isName(f)) continue;
            // Once per file and commit.
            const seen = for (facts[0..i]) |*g| {
                const gf = g.file orelse continue;
                if (isName(g) and gf.eql(file)) break true;
            } else false;
            if (seen) continue;
            if (self.step_len == limits.name_steps) return error.TooMany;
            var step: Step = .{
                .count = count,
                .file = file,
                .commit = commit,
                .next = none_idx,
                .removed = .{},
                .added = .{},
            };
            for (facts) |*g| {
                const gf = g.file orelse continue;
                if (!gf.eql(file)) continue;
                switch (g.op) {
                    .unlink => if (g.entry) |e| try step.removed.add(try self.internEntry(e)),
                    .rename => if (g.old) |e| try step.removed.add(try self.internEntry(e)),
                    .create, .link, .change, .write, .unowned => {},
                }
                switch (g.op) {
                    .create, .link, .rename => if (g.entry) |e| try step.added.add(try self.internEntry(e)),
                    .unlink, .change, .write, .unowned => {},
                }
            }
            const idx: u16 = @intCast(self.step_len);
            self.steps[idx] = step;
            self.step_len += 1;
            self.insertStep(stepBucket(count, file), idx, commit);
        }
    }

    /// Inserts `idx` into bucket `b`, keeping the chain sorted by ascending `commit` and
    /// preserving insertion order among ties.
    fn insertStep(self: *Names, b: usize, idx: u16, commit: Tid) void {
        const head = self.step_heads[b];
        if (head == none_idx) {
            self.step_heads[b] = idx;
            self.step_tails[b] = idx;
            return;
        }
        const tail = self.step_tails[b];
        if (self.steps[tail].commit <= commit) {
            self.steps[tail].next = idx;
            self.step_tails[b] = idx;
            return;
        }
        var prev: u16 = none_idx;
        var cur = head;
        while (cur != none_idx and self.steps[cur].commit <= commit) {
            prev = cur;
            cur = self.steps[cur].next;
        }
        self.steps[idx].next = cur;
        if (prev == none_idx) {
            self.step_heads[b] = idx;
        } else {
            self.steps[prev].next = idx;
        }
    }

    fn isName(f: *const types.FileFact) bool {
        return switch (f.op) {
            .create, .link, .unlink, .rename => true,
            .change, .write, .unowned => false,
        };
    }
};

const testing = std.testing;

test "names follow commits, and a restored count starts from its parent's" {
    var counts: Counts = .{};
    const boot = try counts.open(null, 0, 0);
    var n: Names = .{};
    const k: FileKey = .{ .dev = 1, .ino = 10, .gen = 1 };
    const a: Entry = .{ .parent = 2, .name = try .of("a") };
    const b: Entry = .{ .parent = 2, .name = try .of("b") };
    try n.knownAtStart(k, a);
    try n.apply(boot, 5, &.{.{ .op = .rename, .file = k, .entry = b, .old = a }});
    try testing.expect((try n.at(&counts, boot, k, 4)).has(&a));
    try testing.expect((try n.at(&counts, boot, k, 5)).has(&b));
    try testing.expect(!(try n.at(&counts, boot, k, 5)).has(&a));
    const restored = try counts.open(boot, 3, 4);
    try testing.expect((try n.at(&counts, restored, k, 9)).has(&a));
}

test "names are replayed in commit order, whatever order the commits came in" {
    var counts: Counts = .{};
    const boot = try counts.open(null, 0, 0);
    var n: Names = .{};
    const k: FileKey = .{ .dev = 1, .ino = 10, .gen = 1 };
    const a: Entry = .{ .parent = 2, .name = try .of("a") };
    const l: Entry = .{ .parent = 3, .name = try .of("l") };
    try n.apply(boot, 16, &.{.{ .op = .link, .file = k, .entry = l }});
    try n.apply(boot, 6, &.{.{ .op = .create, .file = k, .entry = a }});
    const at15 = try n.at(&counts, boot, k, 15);
    try testing.expect(at15.has(&a) and !at15.has(&l));
    const at16 = try n.at(&counts, boot, k, 16);
    try testing.expect(at16.has(&a) and at16.has(&l));
}
