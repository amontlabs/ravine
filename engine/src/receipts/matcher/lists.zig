//! The reports and the facts of one file, put in order once in a round: what each fact, sync or
//! name asks of them is then found by a search. A file can have tens of thousands of each (a log
//! synced a thousand times a second, an inode with 65,000 names), and each asks something of the
//! others: no question walks them all.
//!
//! - Its writes, in the order they were given and by transaction; its names and attributes by
//!   transaction.
//! - Its syncs, with the least transaction made to commit by those past a number.
//! - Its facts, a record for each commit: what the commit showed, what all up to it come to, and what
//!   accounts for those of them asked for so far.
//!
//! What is found out about a file stands with that file's orders: two files asked for by turns never
//! take each other's place.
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
const Ended = files_mod.Ended;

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
    /// The file was made in it, whether it was gone again by then or not.
    made: bool = false,
    /// Data landed.
    lands: bool = false,
    did: Did = .{},
    /// The same of those of its facts whose opinion was taken: they are let go next.
    taken: Did = .{},
    // From here on, what all the facts up to this commit come to.
    known: files_mod.Names,
    /// The last that removed a name while one more could stand unseen, or be gone unseen; 0 for none.
    doubt_at: Tid,
    state: ?files_mod.State,
    state_at: Tid,
    /// The last fact that removed a name, and the last commits that ended the account and changed
    /// the content, by their place among the file's.
    removal: ?u32 = null,
    last_end: ?u32 = null,
    last_content: ?u32 = null,
    /// The last that cut the file or removed its last name.
    cut: Ended,
    /// Whether the rest of a write can land in it, once asked for its facts with the mark `mark`, of data
    /// written in place or not.
    rest: ?struct { mark: Number, in_place: bool, lands: bool } = null,
    /// What accounts for those of its facts asked for, the last asked for first.
    answers: u32 = nil,

    pub const Did = struct {
        /// It ended the account of the file's writes: those of its own transaction only when
        /// numbered below `below`.
        ends: bool = false,
        below: Number = 0,
        content: bool = false,
        /// It removed a name while one more could stand unseen, or be gone unseen: it may have ended
        /// the account.
        doubt: bool = false,

        pub fn end(self: *Did, below: Number) void {
            self.ends = true;
            self.below = @max(self.below, below);
        }
    };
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
    /// The file was made in the transaction with no report of it: which names it had before those the
    /// reports made, moved or removed is not known.
    made_unsaid,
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
    /// Its last report of its making.
    making: u32 = nil,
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
    /// What its reports of each transaction come to, at the place of the first name of the transaction,
    /// else of the first attribute, those after the names.
    folds: u32 = nil,
    /// The names its reports say, by transaction and in order: three for each name report.
    told: u32 = nil,
    /// Its writes by transaction in runs of `run_len`, and what those of each run have in common: made
    /// at the second question.
    runs: u32 = nil,
    asked: bool = false,
};

/// What the reports of one file and transaction numbered below `below` come to, once asked.
pub const Folded = struct { below: Number = 0, result: ?Fold = null };

/// The orders of the files asked for in a round. `Answer` is what is kept of a fact's question, `Run`
/// what is kept of writes that lie together.
pub fn Lists(comptime size: types.Size, comptime Answer: type, comptime Run: type) type {
    return struct {
        const Self = @This();
        const reports = size.reports;
        const facts = size.facts;

        /// How many writes a run of the lowest level holds.
        pub const run_len = if (reports < 4096) 2 else 64;
        /// Writes it takes no longer to look at one by one: a file with no more has no runs.
        pub const few = if (reports < 4096) 2 else 8;

        hasher: files_mod.Hasher,
        round: u64,
        slots: [slot_count]Slot,
        lists: [size.lists]List,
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
        /// The names the reports of a file say, by transaction and in order.
        told: [3 * reports]u64,
        told_len: u32,
        folds: [reports]Folded,
        fold_len: u32,
        answers: [size.answers]Kept,
        answer_len: u32,
        runs: [size.runs]Run,
        run_count: u32,
        /// Those of its tables that had no place left at some time, for `matcher-sim`.
        full: struct { lists: bool, answers: bool, runs: bool },

        const slot_count = 16384;
        const Slot = struct { round: u64, first: u32 };
        const Kept = struct { answer: Answer, next: u32 };

        pub fn init(self: *Self, hasher: files_mod.Hasher) void {
            self.hasher = hasher;
            for (&self.slots) |*s| s.* = .{ .round = 0, .first = nil };
            self.round = 0;
            self.full = .{ .lists = false, .answers = false, .runs = false };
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
            self.told_len = 0;
            self.fold_len = 0;
            self.answer_len = 0;
            self.run_count = 0;
        }

        fn slotOf(self: *Self, c: Count, key: FileKey) *Slot {
            const s = &self.slots[@intCast((self.hasher.file(c, key) >> 13) % slot_count)];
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
            if (self.list_len == size.lists) {
                self.full.lists = true;
                self.begin();
            }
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

        /// The answers of the facts of one commit of a file, one after the other.
        pub const Answers = struct {
            lists: *const Self,
            at: u32,

            pub fn next(it: *Answers) ?*const Answer {
                if (it.at == nil) return null;
                const k = &it.lists.answers[it.at];
                it.at = k.next;
                return &k.answer;
            }
        };

        pub fn answersOf(self: *const Self, x: *const Shown) Answers {
            return .{ .lists = self, .at = x.answers };
        }

        /// Makes room for one more answer: with none left, every order is forgotten.
        pub fn roomForAnswer(self: *Self) void {
            if (self.answer_len < self.answers.len) return;
            self.full.answers = true;
            self.begin();
        }

        pub fn keepAnswer(self: *Self, x: *Shown, answer: Answer) void {
            self.answers[self.answer_len] = .{ .answer = answer, .next = x.answers };
            x.answers = self.answer_len;
            self.answer_len += 1;
        }

        /// Room for what the reports of each transaction of the file come to.
        pub fn foldsOf(self: *Self, l: *List) []Folded {
            const len = l.names.len + l.attributes.len;
            if (l.folds == nil) {
                l.folds = self.fold_len;
                self.fold_len += len;
                @memset(self.folds[l.folds..][0..len], .{});
            }
            return self.folds[l.folds..][0..len];
        }

        /// The runs of a file's writes, a tree: a run is followed by those of its first half, then by
        /// those of its second. `made`: they were made before this. Null when there is no place left for
        /// them.
        pub fn runsOf(self: *Self, l: *List) ?struct { all: []Run, made: bool } {
            const made = l.runs != nil;
            const len = placesFor(l.writes_by_tid.len);
            if (!made) {
                if (len > self.runs.len - self.run_count) {
                    self.full.runs = true;
                    return null;
                }
                l.runs = self.run_count;
                self.run_count += len;
            }
            return .{ .all = self.runs[l.runs..][0..len], .made = made };
        }

        /// How many runs of the lowest level the file's writes make.
        pub fn leavesOf(l: *const List) u32 {
            return leavesFor(l.writes_by_tid.len);
        }

        fn leavesFor(writes: u32) u32 {
            return @max(1, (writes + run_len - 1) / run_len);
        }

        /// How many places the runs of a file with so many writes take.
        fn placesFor(writes: u32) u32 {
            return 2 * leavesFor(writes) - 1;
        }

        /// Room for three names for each name report of the file.
        pub fn toldOf(self: *Self, l: *List) []u64 {
            const len = 3 * l.names.len;
            if (l.told == nil) {
                l.told = self.told_len;
                self.told_len += len;
            }
            return self.told[l.told..][0..len];
        }

        pub fn shownOf(self: *Self, l: *const List) []Shown {
            return self.shown[l.shown.lo..][0..l.shown.len];
        }

        /// The last commit of the file's facts up to `upto`.
        pub fn upTo(self: *Self, l: *const List, upto: Tid) ?*Shown {
            const all = self.shownOf(l);
            const at = std.sort.partitionPoint(Shown, all, upto, struct {
                fn before(t: Tid, x: Shown) bool {
                    return x.commit <= t;
                }
            }.before);
            return if (at == 0) null else &all[at - 1];
        }

        /// What commit `tid` showed of the file.
        pub fn inCommit(self: *Self, l: *const List, tid: Tid) ?*Shown {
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

test "the table of runs holds those of every file, whatever files the reports are of" {
    const reports = types.limits.reports;
    const L = Lists(.{}, void, void);
    // All the reports being writes of files with so many each, for every number.
    var most_places: u64 = 0;
    for (L.few + 1..reports + 1) |writes| {
        most_places = @max(most_places, L.placesFor(@intCast(writes)) * @as(u64, reports) / writes);
    }
    try testing.expect(most_places <= types.limits.runs);
}

test "the least transaction of the syncs past a number is the one a walk of them finds" {
    const L = Lists(.{ .reports = 64, .facts = 8 }, void, void);
    const l = try testing.allocator.create(L);
    defer testing.allocator.destroy(l);
    l.init(.of(7));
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
