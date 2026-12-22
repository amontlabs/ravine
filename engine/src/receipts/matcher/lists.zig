//! The reports and the facts of one file, put in order once in a round: what each fact, sync or
//! name asks of them is then found by a search. A file can have tens of thousands of each (a log
//! synced a thousand times a second, an inode with 65,000 names), and each asks something of the
//! others: no question walks them all.
//!
//! - Its writes, in the order they were given and by transaction; its names and attributes by
//!   transaction.
//! - Its syncs, with the least transaction made to commit by those past a number.
//! - Its facts, a record for each commit: what the commit showed, and what all up to it come to.
//!
//! An order stands for a round: the matcher begins another whenever a report or a fact is added,
//! let go or moved.

const std = @import("std");
const types = @import("types.zig");
const files_mod = @import("files.zig");

const Count = types.Count;
const Number = types.Number;
const Tid = types.Tid;
const FileKey = types.FileKey;
const Change = files_mod.Change;

pub const nil = std.math.maxInt(u32);
const most = std.math.maxInt(Number);

/// A run of places in one of the tables.
pub const Span = struct {
    lo: u32 = 0,
    len: u32 = 0,
};

/// What a file's facts of one commit showed, and what those up to it come to.
pub const Shown = struct {
    commit: Tid,
    /// The names made and removed, and whether any was.
    names: Change = .{},
    named: bool = false,
    /// Data landed.
    lands: bool = false,
    did: Did = .{},
    /// The same of those of its facts whose opinion was taken: they are let go next.
    taken: Did = .{},
    // From here on, what all the facts up to this commit come to.
    links: i32,
    whole: bool,
    state: ?files_mod.State,
    state_at: Tid,
    /// The last fact that removed a name, and the last commits that ended the account and changed
    /// the content, by their place among the file's.
    removal: ?u32 = null,
    last_end: ?u32 = null,
    last_content: ?u32 = null,

    pub const Did = struct {
        /// It ended the account of the file's writes: those of its own transaction only when
        /// numbered below `below`.
        ends: bool = false,
        below: Number = 0,
        content: bool = false,

        pub fn end(self: *Did, below: Number) void {
            self.ends = true;
            self.below = @max(self.below, below);
        }
    };
};

/// The last commit that ended the account of a file's reports, those of its own transaction only
/// when numbered below `below`.
pub const Ended = struct {
    at: Tid,
    below: Number,

    pub fn ends(self: Ended, tid: Tid, n: Number) bool {
        return tid < self.at or (tid == self.at and n < self.below);
    }
};

/// What a file's name and attribute reports of one transaction come to beside what the disk shows.
pub const Fold = enum {
    matched,
    /// So do those of names in directories the disk source sees: of the others it says nothing.
    matched_seen,
    mismatch,
    cancelled_out,
    kernel_gap,
    /// The disk never said what they are to be held against.
    nothing,
};

/// The lists of one file.
pub const List = struct {
    count: Count,
    key: FileKey,
    /// The next list of the same slot.
    next: u32,
    /// By place in the table of reports: its writes as given, then by transaction, and so its names
    /// and its attributes, its syncs as given.
    writes: Span = .{},
    writes_by_tid: Span = .{},
    names: Span = .{},
    attributes: Span = .{},
    syncs: Span = .{},
    /// The writes by transaction before this one had their account ended by facts let go.
    open_from: u32 = 0,
    shown: Span = .{},

    // Of the syncs: their numbers in order, and the least transaction of those past each, for the
    // syncs numbered below `below`, the first `joined` given.
    heads: u32 = nil,
    joined: u32 = 0,
    below: Number = 0,
    /// The greatest transaction one of those makes commit.
    latest: Tid = 0,
    /// One of them has no opinion yet, once asked.
    open_sync: ?bool = null,

    /// The writes as given before this one have an opinion, or a fact accounts for them.
    unsynced_from: u32 = 0,
    /// The writes before this one are gone.
    kept_from: u32 = 0,
    /// Of each write as given, the last before it that a fact accounts for: made at the first sync.
    accounted: u32 = nil,
    /// The syncs as given before this one were seen, and the greatest of their numbers.
    synced_from: u32 = 0,
    synced: Number = 0,
    /// Its facts let go were noted on its reports.
    noted: bool = false,
    /// The last folds asked for.
    folds: [4]Folded = @splat(.{}),

    pub const Folded = struct { tid: Tid = 0, below: Number = 0, result: ?Fold = null };
};

/// The orders of the files asked for in a round. `reports` and `facts` are the tables' sizes.
pub fn Lists(comptime reports: u32, comptime facts: u32) type {
    return struct {
        const Self = @This();

        round: u64,
        slots: [slot_count]Slot,
        lists: [list_count]List,
        list_len: u32,
        /// Places of reports.
        ids: [2 * reports]u32,
        id_len: u32,
        shown: [facts]Shown,
        shown_len: u32,
        /// The numbers of syncs in order, and a tree of the least transaction past each.
        heads: [reports]Number,
        least: [reports]Tid,
        head_len: u32,
        accounted: [reports]u32,
        accounted_len: u32,
        /// Where a file's reports, then its facts, are gathered while its lists are made.
        gathered: [@max(reports, facts)]u32,
        /// The names the reports of one file and transaction say, in order.
        told: [3 * reports]u64,
        told_len: u32,
        told_of: ?struct { count: Count, key: FileKey, tid: Tid },

        const slot_count = 16384;
        /// As many files as one transaction of 1,024 journal blocks can change, 16 inodes a block.
        const list_count = 16384;
        const Slot = struct { round: u64, first: u32 };

        pub fn init(self: *Self) void {
            for (&self.slots) |*s| s.* = .{ .round = 0, .first = nil };
            self.round = 0;
            self.begin();
        }

        /// Forgets every order.
        pub fn begin(self: *Self) void {
            self.round += 1;
            self.list_len = 0;
            self.id_len = 0;
            self.shown_len = 0;
            self.head_len = 0;
            self.accounted_len = 0;
            self.told_of = null;
        }

        fn slotOf(self: *Self, c: Count, key: FileKey) *Slot {
            const s = &self.slots[@intCast((files_mod.Files.hash(c, key) >> 13) % slot_count)];
            if (s.round != self.round) s.* = .{ .round = self.round, .first = nil };
            return s;
        }

        /// The lists of a file, when they were made this round.
        pub fn find(self: *Self, c: Count, key: FileKey) ?*List {
            var at = self.slotOf(c, key).first;
            while (at != nil) : (at = self.lists[at].next) {
                const l = &self.lists[at];
                if (l.count == c and l.key.eql(key)) return l;
            }
            return null;
        }

        /// Empty lists for a file that has none this round. A report and a fact are in the lists of one
        /// file, once, so the tables hold those of every file; when there are more files than lists,
        /// every other order is forgotten.
        pub fn make(self: *Self, c: Count, key: FileKey) *List {
            if (self.list_len == list_count) self.begin();
            const s = self.slotOf(c, key);
            const at = self.list_len;
            self.lists[at] = .{ .count = c, .key = key, .next = s.first };
            s.first = at;
            self.list_len += 1;
            return &self.lists[at];
        }

        pub fn idsOf(self: *Self, s: Span) []u32 {
            return self.ids[s.lo..][0..s.len];
        }

        pub fn shownOf(self: *Self, l: *const List) []Shown {
            return self.shown[l.shown.lo..][0..l.shown.len];
        }

        /// The last commit of the file's facts up to `upto`.
        pub fn upTo(self: *Self, l: *const List, upto: Tid) ?*const Shown {
            const all = self.shownOf(l);
            const at = std.sort.partitionPoint(Shown, all, upto, struct {
                fn before(t: Tid, x: Shown) bool {
                    return x.commit <= t;
                }
            }.before);
            return if (at == 0) null else &all[at - 1];
        }

        /// What commit `tid` showed of the file.
        pub fn inCommit(self: *Self, l: *const List, tid: Tid) ?*const Shown {
            const x = self.upTo(l, tid) orelse return null;
            return if (x.commit == tid) x else null;
        }

        /// The last commit before `c` that ended the account of the file's writes.
        pub fn endedBefore(self: *Self, l: *const List, c: Tid) ?Ended {
            if (c == 0) return null;
            const x = self.upTo(l, c - 1) orelse return null;
            const e = &self.shownOf(l)[x.last_end orelse return null];
            return .{ .at = e.commit, .below = e.did.below };
        }

        /// The syncs' numbers, in order, before the least transactions are known.
        pub fn syncHeads(self: *Self, l: *List) []Number {
            const len = l.syncs.len;
            l.heads = self.head_len;
            self.head_len += len;
            return self.heads[l.heads..][0..len];
        }

        fn rankOf(all: []const Number, head: Number) u32 {
            return @intCast(std.sort.partitionPoint(Number, all, head, struct {
                fn before(h: Number, x: Number) bool {
                    return x < h;
                }
            }.before));
        }

        /// The syncs joined so far are forgotten.
        pub fn unjoin(self: *Self, l: *List) void {
            l.joined = 0;
            l.latest = 0;
            @memset(self.least[l.heads..][0..l.syncs.len], std.math.maxInt(Tid));
        }

        /// A sync with number `head` that makes transaction `next` commit is looked at from now on.
        pub fn join(self: *Self, l: *List, head: Number, next: Tid) void {
            const len = l.syncs.len;
            const tree = self.least[l.heads..][0..len];
            l.joined += 1;
            l.latest = @max(l.latest, next);
            // A place of the tree holds the least of some of those from the last one down.
            var i = len - rankOf(self.heads[l.heads..][0..len], head);
            while (i <= len) : (i += i & (~i +% 1)) {
                if (tree[i - 1] <= next) return;
                tree[i - 1] = next;
            }
        }

        /// The least transaction made to commit by a sync joined whose number is past `n`.
        pub fn leastPast(self: *Self, l: *const List, n: Number) ?Tid {
            const len = l.syncs.len;
            if (l.joined == 0 or n == most) return null;
            const tree = self.least[l.heads..][0..len];
            var least: Tid = std.math.maxInt(Tid);
            var found = false;
            var i = len - rankOf(self.heads[l.heads..][0..len], n + 1);
            while (i > 0) : (i -= i & (~i +% 1)) {
                if (tree[i - 1] <= least) {
                    least = tree[i - 1];
                    found = true;
                }
            }
            // The greatest transaction there is stands for none, but where one was joined.
            return if (found and (least != std.math.maxInt(Tid) or l.latest == least)) least else null;
        }

        /// Room for one place for each write of the file.
        pub fn accountedOf(self: *Self, l: *List) []u32 {
            if (l.accounted == nil) {
                l.accounted = self.accounted_len;
                self.accounted_len += l.writes.len;
            }
            return self.accounted[l.accounted..][0..l.writes.len];
        }

        /// A place in `ids` for `n` reports.
        pub fn span(self: *Self, n: u32) Span {
            const s: Span = .{ .lo = self.id_len, .len = n };
            self.id_len += n;
            return s;
        }
    };
}

const testing = std.testing;

test "the least transaction of the syncs past a number is the one a walk of them finds" {
    const L = Lists(64, 8);
    const l = try testing.allocator.create(L);
    defer testing.allocator.destroy(l);
    l.init();
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..2000) |_| {
        l.begin();
        const len = r.intRangeAtMost(u32, 0, 40);
        const x = l.make(0, .{ .dev = 1, .ino = 2, .gen = 3 });
        x.syncs = .{ .lo = 0, .len = len };
        var given: [40]struct { head: Number, next: Tid } = undefined;
        const heads = l.syncHeads(x);
        for (given[0..len], heads) |*g, *h| {
            g.* = .{ .head = if (r.uintLessThan(u8, 9) == 0) most else r.uintLessThan(Number, 30), .next = if (r.uintLessThan(u8, 9) == 0) std.math.maxInt(Tid) else r.uintLessThan(Tid, 30) };
            h.* = g.head;
        }
        std.mem.sort(Number, heads, {}, std.sort.asc(Number));
        l.unjoin(x);
        for (0..len + 1) |joined| {
            for ([_]Number{ 0, r.uintLessThan(Number, 31), r.uintLessThan(Number, 31), most - 1, most }) |n| {
                var want: ?Tid = null;
                for (given[0..joined]) |g| {
                    if (g.head > n and (want == null or g.next < want.?)) want = g.next;
                }
                // Of those with the greatest transaction, only that one is there can be told.
                const got = l.leastPast(x, n);
                if (want != null and want.? == std.math.maxInt(Tid)) {
                    try testing.expect(got == null or got.? == std.math.maxInt(Tid));
                } else if (want) |t| {
                    try testing.expectEqual(t, got.?);
                } else try testing.expect(got == null or got.? == std.math.maxInt(Tid));
            }
            if (joined < len) l.join(x, given[joined].head, given[joined].next);
        }
    }
}
