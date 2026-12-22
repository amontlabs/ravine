//! The matcher (`reports-matched-to-facts`, `matching-reports-to-facts-v2`): reports of the
//! kernel, drained by the helper, held against the facts of the disk source and of the boundary.
//!
//! The rules, each from the decision or from the trial `MatcherRing`:
//!
//! - Keys are exact, never nearness in time, path or host name. A report matches a fact only in
//!   its own count: a restore and a fork take the guest's file keys and kernel numbers back, and
//!   open a new count once the paused guest's ring is drained.
//! - A fact is not matched yet until the disk source has delivered every commit up to its own,
//!   since the comparer gives back late what a crash lost, and the ring is drained past its mark
//!   and the marks of every fact of those commits, since a report of them may still be in the
//!   ring. Then one opinion is written, once, in the record's order. What a decision reads (names, a file's state, the first landing of its data,
//!   the first commit after a raw write) is read in commit order, whatever order facts came in.
//! - A fact's gap window runs from the kernel number at the moment of the last checkpoint or
//!   restore it comes after, never at that checkpoint's line, to its mark; it reaches back to the
//!   earliest report that accounts for the fact when that report came before the moment. A gap of
//!   the act ring in it makes the fact unattributed: gap, since the lost report could have been
//!   any run's. A gap outside it reaches nothing. A gap of the lifecycle ring before a report
//!   makes what the report's process is unknown: a fork or a `ptrace` attach may be lost.
//! - Name reports account for the facts of names in their transaction; attribute reports for
//!   the changes of mode or size in theirs. Both are folded per transaction and held against the
//!   names made and removed and the state the disk shows after it.
//! - A change of an inode can say several things at once (`Parts`): each has its own report, or
//!   the change is unattributed (`no_report`), whatever the others have. An attribute set accounts
//!   for what it says it set. Where no report is about a part by itself, it is an effect of another
//!   act of its commit: a name made, moved or removed accounts for its directory's change of size,
//!   time and blocks, and for a change of its file's inode that names nothing; so does data that
//!   lands. What no report is about, such as an extended attribute, has none.
//! - An inode freed is its last remover's, in the commit of the removal or in a later one: what is
//!   said of the last name removed is said of it. When that was let go, it is a gap.
//! - A change of the time of access alone, or of a block of the filesystem's own, names nothing a
//!   report could be held against (`no_key`).
//! - A write report accounts for its file's changes of time, size or blocks in its own
//!   transaction, for its changes of time or size alone in the one before, and for the file's
//!   content up to the first commit, from its transaction on, that lands the file's data and is
//!   not wholly a raw write: within `write_window_ns` of its transaction's commit, or up to the
//!   transaction a sync of the file after it made commit, and never past it. A truncate to zero,
//!   or an unlink of the file's last name, ends that account.
//! - A file's creating report accounts for the first landing of its data within
//!   `create_window` commits, so overlayfs copy-up, which writes a file's data with no write
//!   report, is its creator's. A hard link creates no data.
//! - A raw write accounts for the `write` facts whose blocks it touches and the unowned blocks it
//!   covers in the first commit after it that touches them, and for no later one. A raw write
//!   to the filesystem's own blocks (a fact the disk source marks `metadata`) makes that fact a
//!   gap.
//! - TCP joins the boundary's line to the socket's SYN by initial sequence number and remote
//!   address and port; UDP to the socket's first send by source port, the original one before
//!   Docker's translation when the device report carries it. A line with neither can be held
//!   against no report, and says so (`no_key`): it is not the sign of a hidden act.
//! - A fact is attributed to a run only when reports of that run's processes alone account for
//!   it; never shared out. A process touched by another (`ptrace`, a remote memory write) makes
//!   every later fact its reports account for unverified.
//!
//! What it keeps is bounded, and what is settled is let go:
//!
//! - A helper takes the opinions as they are written (`next`, `took`) and then lets go
//!   (`letGo`). Up to the settled commit every fact and every report of a name or an attribute has
//!   its opinion, and every fact still to come is of a later commit. A fact up to it is let go once
//!   what a later one asks of it is noted: on each open report of its file, the first commit that
//!   ended the report's account, and in `files.zig` the file's names, mode and size.
//! - A report is let go once it has its opinion and no fact to come can be its own: a name's or an
//!   attribute's once its transaction is settled, a write's once its data landed or the sync that
//!   bounds it is passed (past its minute a sync can still bring it), a sync once the writes it settles are gone, a raw write once a commit
//!   touched its blocks.
//! - What stays open for good (a write whose data never lands, a connection nothing passed) stays
//!   while there is room. Once three quarters of the reports are kept, writes past their minute go
//!   first, then the oldest. A fact that one of these could have
//!   accounted for is then a gap, as if the ring had lost it.
//! - A fact there is no room for is never dropped unsaid: its line gets `gap` in its place, and so
//!   does every fact that rests on what it would have said.
//!
//! With no one taking the opinions nothing is let go, and the tables fill.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");
const procs_mod = @import("procs.zig");
const files_mod = @import("files.zig");

const Count = types.Count;
const Number = types.Number;
const Tid = types.Tid;
const RunId = types.RunId;
const Reason = types.Reason;
const Report = types.Report;
const FileFact = types.FileFact;
const FileKey = types.FileKey;
const Moment = types.Moment;
const FactOpinion = types.FactOpinion;
const ReportOpinion = types.ReportOpinion;
const limits = types.limits;
const Counts = counts_mod.Counts;
const Procs = procs_mod.Procs;
const Author = procs_mod.Author;
const Files = files_mod.Files;
const Change = files_mod.Change;

pub const Error = types.Error || error{
    /// A restore or a fork asked for a new count while the paused guest's ring still held
    /// reports of the old one.
    RingNotDrained,
    /// A restore or a fork asked for a new count before the disk source delivered every commit
    /// the paused guest made in the old one.
    DiskNotDelivered,
};

/// How long after a write's transaction committed its data can first land: twice Linux's 30 s
/// `dirty_expire_centisecs`. A time, not a count of commits: another run's frequent syncs
/// (SQLite, Postgres) make dozens of commits within it.
pub const write_window_ns: u64 = 60 * std.time.ns_per_s;
/// The same bound in commits, for commits whose time is not known.
pub const write_commits: Tid = 64;
/// How many commits after a file's creation the first landing of its data is its creator's.
pub const create_window: Tid = 2;

/// A fault planted on purpose, to show `matcher-sim` catches it. None ships: `Matcher` is the
/// matcher with none.
pub const Planted = enum {
    none,
    /// A fact's gap window starts at the kernel number at the checkpoint's line, as Wave 3C's
    /// model had it, not at the moment.
    window_at_line,
    /// A restore keeps the count it had.
    one_count_across_restore,
    /// A fact is decided before the ring is drained past its mark.
    opinion_before_drain,
    /// A fact with no report and a gap in its window is given to the run of the latest report.
    smear_onto_latest_run,
    /// A gap reaches every fact of its count, in its window or not.
    gap_reaches_everything,
    /// A report no fact accounts for when it is first looked at has no opinion for good.
    report_settled_at_once,
    /// The last opinion taken is given again.
    opinion_given_twice,
    /// The last fact waits for one more.
    last_fact_waits,
    /// Every fact is a gap.
    nothing_is_sure,
};

/// The tables whose size a history can reach: `matcher-sim` runs the matcher with small ones too.
pub const Size = struct {
    reports: u32 = limits.reports,
    facts: u32 = limits.facts,
    commits: u32 = limits.commits,
    raws: u32 = limits.raws,
    skips: u32 = limits.skips,
};

/// What the helper saw at one time: how far the ring was drained and the boundary's number.
pub const Mark = struct { count: Count, drained: Number, boundary: u64 };

const nil: u32 = std.math.maxInt(u32);
const never: Tid = std.math.maxInt(Tid);
/// The mark of a commit whose facts were not given to the matcher's rules yet.
const unmarked: Number = std.math.maxInt(Number);

/// A commit the disk source delivered, with the helper's mark and its time, on a clock that never
/// goes back, when the helper read one.
const CommitSeen = struct { count: Count, commit: Tid, mark: Number, time: ?u64 };

/// What a change of an inode can change: each part has its own report.
const Parts = packed struct(u8) {
    mode: bool = false,
    size: bool = false,
    /// The time of the last change of content.
    time: bool = false,
    blocks: bool = false,
    owner: bool = false,
    /// An extended attribute or a flag.
    attributes: bool = false,
    /// Something of the inode none of the others is: how many names it has, its change time.
    rest: bool = false,
    _pad: u1 = 0,

    const all: Parts = .{ .mode = true, .size = true, .time = true, .blocks = true, .owner = true, .attributes = true, .rest = true };
    /// What writing content changes, and what making or removing a name does to its directory.
    const content: Parts = .{ .size = true, .time = true, .blocks = true, .rest = true };

    fn bits(self: Parts) u8 {
        return @bitCast(self);
    }

    fn isNone(self: Parts) bool {
        return self.bits() == 0;
    }

    fn meets(a: Parts, b: Parts) bool {
        return a.bits() & b.bits() != 0;
    }

    fn less(a: Parts, b: Parts) Parts {
        return @bitCast(a.bits() & ~b.bits());
    }

    fn with(a: Parts, b: Parts) Parts {
        return @bitCast(a.bits() | b.bits());
    }

    fn of(f: *const FileFact) Parts {
        if (f.op != .change) return .{ .rest = true };
        const named: Parts = .{
            .mode = f.what.mode,
            .size = f.what.size,
            .time = f.what.mtime or f.beside.time,
            .blocks = f.what.blocks,
            .owner = f.beside.owner,
            .attributes = f.beside.attributes,
        };
        return if (named.isNone()) .{ .rest = true } else named;
    }
};

/// What of a report the rules read. A name is kept as what the report does to the file's names.
const Held = union(enum) {
    /// `change` is what it does in `parent`, `old` in `old_parent`, where a rename took it from.
    name: struct { file: FileKey, change: Change, old: Change, parent: u64, old_parent: u64, op: types.NameOp },
    setattr: struct { file: FileKey, size: ?u64, mode: ?u16, sets: Parts },
    /// `time` is its transaction's, once the matcher let that commit go.
    /// `may`: a mapping it can be written through, not a write.
    write: struct { file: FileKey, time: ?u64 = null, may: bool },
    sync: struct { file: FileKey, head: Number },
    blkwrite: struct { offset: u64, len: u64 },
    tcp_syn: struct { dst: u128, isn: u32, dport: u16 },
    udp_send: struct { dst: u128, sport: ?u16, dport: u16 },
    egress: struct { src: u128, dst: u128, isn: u32, sport: ?u16, dport: u16, original_sport: ?u16, proto: types.Proto },
    /// A report nothing is held against.
    plain: void,

    pub fn file(self: *const Held) ?FileKey {
        return switch (self.*) {
            .name => |*x| x.file,
            .setattr => |*x| x.file,
            .write => |*x| x.file,
            .sync => |*x| x.file,
            .blkwrite, .tcp_syn, .udp_send, .egress, .plain => null,
        };
    }
};

const Kept = struct {
    n: Number,
    line: u64,
    /// The report's place among all the reports given.
    index: u64,
    count: Count,
    author: Author,
    /// The first commit let go, from its transaction on, that ended its account; for a raw write,
    /// the first that touched its blocks.
    closed_at: Tid = never,
    /// The first commit let go, from the one before its transaction on, that changed its file's
    /// content.
    content_at: Tid = never,
    /// The next report of the same file or connection.
    next: u32 = nil,
    /// The next name report of the same directory and transaction, for its directory and for the
    /// one it moved from: a link is a place times two, plus which of the two it goes on by.
    next_dir: [2]u32 = .{ nil, nil },
    body: Held,
};

const Class = enum(u8) { plain, name, attribute, write, sync, raw, connection };

const Flags = packed struct(u8) {
    /// It has its opinion.
    settled: bool = false,
    /// Its opinion was taken.
    taken: bool = false,
    /// It accounts for a decided fact.
    accounted: bool = false,
    /// Nothing reads it any more: its place is free at the next compaction.
    gone: bool = false,
    /// It makes room for others: it goes once its opinion is taken, whatever could read it.
    leaving: bool = false,
    /// A commit let go ended its account.
    ended: bool = false,
    _pad: u2 = 0,
};

/// What of a fact of a file the rules read.
const HeldFile = struct {
    file: ?FileKey,
    change: Change,
    size: u64,
    mode: u16,
    op: types.FileOp,
    parts: Parts,
    is: packed struct(u8) {
        name: bool,
        content: bool,
        truncate: bool,
        lands: bool,
        /// It names blocks of the filesystem's own.
        metadata: bool,
        /// It is the filesystem's own, whether it names blocks or not.
        own: bool,
        /// Its inode was freed.
        freed: bool,
        /// Only its time of access changed.
        accessed: bool,
    },
    range_count: u8,
    ranges: [limits.ranges_per_fact]types.Blocks,

    fn of(f: *const FileFact) HeldFile {
        var change: Change = .{};
        switch (f.op) {
            .create, .link => if (f.entry) |*e| change.add(files_mod.nameId(e)),
            .unlink => if (f.entry) |*e| change.remove(files_mod.nameId(e)),
            .rename => {
                if (f.old) |*e| change.remove(files_mod.nameId(e));
                if (f.entry) |*e| change.add(files_mod.nameId(e));
            },
            .change, .write, .unowned => {},
        }
        return .{
            .file = f.file,
            .change = change,
            .size = f.size,
            .mode = f.mode,
            .op = f.op,
            .parts = .of(f),
            .is = .{
                .name = switch (f.op) {
                    .create, .link, .unlink, .rename => true,
                    .change, .write, .unowned => false,
                },
                .content = f.isContent(),
                .truncate = f.isTruncate(),
                .lands = f.landsData(),
                .metadata = f.isMetadata(),
                .own = f.metadata,
                .freed = f.op == .change and f.beside.freed,
                .accessed = f.op == .change and f.beside.accessed,
            },
            .range_count = f.range_count,
            .ranges = f.ranges,
        };
    }

    fn blocks(self: *const HeldFile) []const types.Blocks {
        return self.ranges[0..self.range_count];
    }

    /// How many names the file has more after it.
    fn links(self: *const HeldFile) i32 {
        return switch (self.op) {
            .create => @intFromBool(!self.change.isNone()),
            .link => 1,
            .unlink => -1,
            .rename, .change, .write, .unowned => 0,
        };
    }
};

/// A fact kept until what rests on it is settled.
pub const KeptFact = struct {
    /// Its line in the record, or the first of `lines` in a row left out together.
    line: u64,
    lines: u32 = 1,
    /// Its place among all the facts given.
    index: u64 = 0,
    count: Count,
    mark: Number = unmarked,
    /// Its commit; 0 for a connection, and for data written in place until a commit follows.
    commit: Tid = 0,
    next: u32 = nil,
    opinion: ?FactOpinion = null,
    /// Its blocks are wholly raw writes, and it ended the open account of its file's writes: both
    /// known once it is decided.
    raw_only: bool = false,
    ends: bool = false,
    /// It ended that of the reports of its own transaction numbered below this alone: the cut that
    /// it shows came before the others.
    ends_below: Number = std.math.maxInt(Number),
    body: union(enum) {
        file: HeldFile,
        connection: types.Connection,
        /// Facts there was no room for.
        left_out: Row,
    },
};

/// Facts there was no room for, the disk source's or the boundary's: which places from the first on
/// have a line of one. A line the record dropped has none.
const Row = struct {
    disk: bool,
    /// Every place from the first on, with no room left for another row.
    whole: bool = false,
    kept: [words]u64 = @splat(0),

    const words = 14;
    const places = 64 * words;

    /// How far past the first place the line `nth` of the row is.
    fn offset(self: *const Row, nth: u32) u64 {
        if (self.whole) return nth;
        var left = nth;
        for (self.kept, 0..) |word, i| {
            const n = @popCount(word);
            if (left >= n) {
                left -= n;
                continue;
            }
            var w = word;
            for (0..left) |_| w &= w - 1;
            return i * 64 + @ctz(w);
        }
        return 0;
    }
};

/// A row, until its commit is applied.
const Skip = struct { line: u64, lines: u32, closed: bool, row: Row };

/// What of a count the matcher let go of for want of room, that a fact to come could have been
/// matched with, or the disk source of its own.
const Forgotten = struct {
    /// The transactions of the reports of files let go, the first and the last, and the last's time.
    file: ?struct { lo: Tid, tid: Tid, time: ?u64 } = null,
    /// A report of a socket was let go: a connection with none may be its own.
    socket: bool = false,
    /// A connection was let go: a packet the device reports may be one of it.
    connection: bool = false,
    /// The disk source forgot which blocks a file holds.
    blocks: bool = false,
    /// The commits a fact was left out of, the first not settled and the last.
    left_out: ?struct { lo: Tid, hi: Tid } = null,

    fn noteFile(self: *Forgotten, tid: Tid, time: ?u64) void {
        if (self.file) |*f| {
            f.lo = @min(f.lo, tid);
            if (tid < f.tid) return;
            f.tid = tid;
            f.time = time;
        } else self.file = .{ .lo = tid, .tid = tid, .time = time };
    }
};

/// The outcome of folding a file's name and attribute reports of one transaction.
const Fold = enum {
    matched,
    /// So do those of names in directories the disk source sees: of the others it says nothing.
    matched_seen,
    mismatch,
    cancelled_out,
    kernel_gap,
    /// The disk never said what they are to be held against.
    nothing,
};

/// What the reports that account for one fact say, however many there are.
const Summary = struct {
    /// What of the fact no report accounts for yet.
    needs: Parts = .{ .rest = true },
    any: bool = false,
    run: ?RunId = null,
    several: bool = false,
    touched: bool = false,
    reason: ?Reason = null,
    /// The lowest number of a report that accounts for it.
    lowest: Number = std.math.maxInt(Number),
    /// What accounts for it is not known: a gap may have cut the reports of its file's transaction,
    /// raw writes to the filesystem's own blocks touch it, or a report or a fact the matcher had no
    /// room for could change the answer.
    gap: bool = false,

    /// What was said of another fact is said of this one.
    fn as(self: *Summary, o: FactOpinion) void {
        switch (o) {
            .matched => |x| self.run = x,
            .unverified_touched => self.touched = true,
            .unattributed => |why| switch (why) {
                .no_report => return,
                .gap => self.gap = true,
                .several_runs, .no_run, .serial_reused, .no_serial, .no_key => self.reason = why,
            },
        }
        self.any = true;
        self.needs = .{};
    }

    fn add(self: *Summary, author: Author, n: Number, covers: Parts) void {
        self.needs = self.needs.less(covers);
        self.any = true;
        self.lowest = @min(self.lowest, n);
        if (author.touched) {
            self.touched = true;
            return;
        }
        switch (author.of) {
            .run => |x| {
                if (self.run) |y| {
                    if (x != y) self.several = true;
                } else self.run = x;
            },
            .none => |why| if (self.reason == null) {
                self.reason = why;
            },
        }
    }

    fn opinion(self: *const Summary) FactOpinion {
        if (!self.any) return .{ .unattributed = self.reason orelse .no_report };
        // An act no report says stands beside those that are said.
        if (!self.needs.isNone()) return .{ .unattributed = .no_report };
        if (self.touched) return .unverified_touched;
        if (self.reason) |why| return .{ .unattributed = why };
        if (self.several) return .{ .unattributed = .several_runs };
        if (self.run) |x| return .{ .matched = x };
        return .{ .unattributed = .no_report };
    }
};

/// An opinion written and not taken yet.
pub const Said = union(enum) {
    /// `disk`: the line is one of the disk source's, else one of the boundary's.
    fact: struct { index: u64, line: u64, disk: bool, opinion: FactOpinion },
    report: struct { index: u64, count: Count, n: Number, line: u64, opinion: ReportOpinion },
};

/// Where a taker of opinions stands: `took` marks everything before it.
pub const Cursor = struct { fact: u32, line: u32, report: u32 };

/// The syncs of one file reported below a number, and what was last asked of its facts: a file
/// can have thousands of open writes (a log beside a database that syncs), and each asks the same.
const SyncList = struct {
    round: u64 = 0,
    count: Count = 0,
    key: FileKey = undefined,
    below: Number = 0,
    len: u8 = 0,
    /// It has more than are listed.
    more: bool = false,
    /// One of them has no opinion yet.
    open: bool = false,
    heads: [32]Number = undefined,
    nexts: [32]Tid = undefined,
};

/// The last commit that ended the account of a file's reports, those of its own transaction only
/// when numbered below `below`.
const Ended = struct {
    at: Tid,
    below: Number,

    fn ends(self: Ended, tid: Tid, n: Number) bool {
        return tid < self.at or (tid == self.at and n < self.below);
    }
};

/// What accounted for the last fact decided: another of the same file and commit that says the
/// same has the same answer.
const Answered = struct { round: u64, count: Count, key: FileKey, commit: Tid, mark: Number, op: types.FileOp, parts: Parts, is: @FieldType(HeldFile, "is"), sum: Summary };

const report_buckets = 32768;
const dir_buckets = 16384;
const fact_buckets = 16384;

pub const Matcher = MatcherOf(.none);

pub fn MatcherOf(comptime planted: Planted) type {
    return MatcherSized(planted, .{});
}

pub fn MatcherSized(comptime planted: Planted, comptime size: Size) type {
    return struct {
        const Self = @This();

        /// The device of the filesystem the disk source reads.
        root_dev: u32,
        /// The byte offset of the root partition on the disk, for raw writes.
        partition_offset: u64,
        counts: Counts,
        procs: Procs,
        files: Files,

        // Reports, in the order they were given. The parts read over the whole table lie apart.
        kept: [size.reports]Kept,
        flags: [size.reports]Flags,
        classes: [size.reports]Class,
        /// The transaction a name, an attribute or a write names; the one a sync waits for.
        tids: [size.reports]Tid,
        said: [size.reports]ReportOpinion,
        report_len: u32,
        report_next: u64,
        /// Reports neither gone nor free.
        report_live: u32,
        /// The first report whose own opinion may still be open, and the first not taken.
        open_reports: u32,
        untaken_reports: u32,
        report_heads: [report_buckets]u32,
        report_tails: [report_buckets]u32,
        dir_heads: [dir_buckets]u32,
        /// The raw writes no settled commit has touched the blocks of.
        raws: [size.raws]u32,
        raw_len: u32,

        // Facts, in the order they are decided. Those of a commit not marked yet lie at the end
        // of the table, the last first.
        facts: [size.facts]KeptFact,
        fact_len: u32,
        fact_next: u64,
        decided: u32,
        taken_facts: u32,
        taken_lines: u32,
        pending: u32,
        /// How many of those are of a commit that was applied.
        pending_closed: u32,
        fact_heads: [fact_buckets]u32,
        fact_tails: [fact_buckets]u32,
        skips: [size.skips]Skip,
        skip_len: u32,
        /// Data written in place was left out, with no line in the record: the next commit misses it.
        skipped_loose: bool,
        /// The line of the last fact kept, of the boundary's lines and of the disk's.
        last_line: [2]u64,

        commits: [size.commits]CommitSeen,
        commit_len: u32,
        marks: [limits.marks]Mark,
        mark_len: u32,

        /// By count, the settled commit: every fact and every name of a commit up to it has its
        /// opinion, and no fact of one is still to come.
        settled: [limits.counts]Tid,
        forgotten: [limits.counts]Forgotten,
        /// The files whose blocks the disk source forgot in this count, once it forgot one.
        blind: files_mod.Blind,
        /// The author of the report with the highest number, for the fault `smear_onto_latest_run`.
        latest: ?struct { count: Count, n: Number, author: Author },
        /// The folds one decision asked for, kept while nothing they read can change.
        folds: [64]struct { round: u64, count: Count, key: FileKey, tid: Tid, below: Number, fold: Fold },
        /// The second of the commits' time, or the commit, at which every write kept was last looked
        /// at.
        looked_at: u64,
        syncs: [16]SyncList,
        answered: ?Answered,
        round: u64,
        /// Something a report's opinion can hang on changed since reports were last settled.
        unsettled: bool,
        current: Count,
        /// The computer stopped for good: what is still open gets no opinion.
        finished: bool,

        /// Sets up a matcher in place, with the boot's count open. Field by field: the matcher
        /// takes megabytes, and a literal of the whole would be built on the stack first in a
        /// debug build. The tables keep their bytes undefined; their lengths say what is held, and
        /// a table takes memory only as far as it was ever filled.
        pub fn init(self: *Self, root_dev: u32, partition_offset: u64) Error!void {
            // A field added to any of these is set here too, or this stops compiling.
            comptime std.debug.assert(@typeInfo(Self).@"struct".field_names.len == 50);
            comptime std.debug.assert(@typeInfo(Counts).@"struct".field_names.len == 6);
            self.root_dev = root_dev;
            self.partition_offset = partition_offset;
            self.counts.len = 0;
            self.counts.gap_len = 0;
            self.counts.moment_len = 0;
            self.procs.init();
            self.files.init();
            self.report_len = 0;
            self.report_next = 0;
            self.report_live = 0;
            self.open_reports = 0;
            self.untaken_reports = 0;
            @memset(&self.report_heads, nil);
            @memset(&self.report_tails, nil);
            @memset(&self.dir_heads, nil);
            self.raw_len = 0;
            self.fact_len = 0;
            self.fact_next = 0;
            self.decided = 0;
            self.taken_facts = 0;
            self.taken_lines = 0;
            self.pending = 0;
            self.pending_closed = 0;
            @memset(&self.fact_heads, nil);
            @memset(&self.fact_tails, nil);
            self.skip_len = 0;
            self.skipped_loose = false;
            self.last_line = @splat(0);
            self.commit_len = 0;
            self.mark_len = 0;
            @memset(&self.settled, 0);
            @memset(&self.forgotten, .{});
            self.latest = null;
            for (&self.folds) |*f| f.round = 0;
            for (&self.syncs) |*s| s.* = .{};
            self.looked_at = 0;
            self.answered = null;
            self.round = 1;
            self.unsettled = false;
            self.current = 0;
            self.finished = false;
            self.current = try self.counts.open(null, 0, 0);
        }

        /// The count the helper tags what it drains with.
        pub fn count(self: *const Self) Count {
            return self.current;
        }

        /// The place the next fact, and the next report, takes among all those given.
        pub fn nextFact(self: *const Self) u64 {
            return self.fact_next;
        }

        pub fn nextReport(self: *const Self) u64 {
            return self.report_next;
        }

        /// The facts kept, those of a commit not marked yet left out.
        pub fn factsSlice(self: *const Self) []const KeptFact {
            return self.facts[0..self.fact_len];
        }

        /// The opinion of the fact at `index` among all those given: null while it is not matched
        /// yet, or once it was let go.
        pub fn ofFact(self: *const Self, index: u64) ?FactOpinion {
            const at = std.sort.partitionPoint(KeptFact, self.facts[0..self.fact_len], index, struct {
                fn before(i: u64, f: KeptFact) bool {
                    return f.index + f.lines <= i;
                }
            }.before);
            if (at == self.fact_len or self.facts[at].index > index) return null;
            return self.facts[at].opinion;
        }

        pub fn ofReport(self: *const Self, index: u64) ?ReportOpinion {
            const at = std.sort.partitionPoint(Kept, self.kept[0..self.report_len], index, struct {
                fn before(i: u64, r: Kept) bool {
                    return r.index < i;
                }
            }.before);
            if (at == self.report_len or self.kept[at].index != index or !self.flags[at].settled) return null;
            return self.said[at];
        }

        // --- the reports' table -----------------------------------------------------------

        fn fileBucket(c: Count, key: FileKey) usize {
            // The low bits choose a row of `Files`: these are others.
            return @intCast((Files.hash(c, key) >> 24) & (report_buckets - 1));
        }

        fn connectionBucket(comptime n: usize, proto: types.Proto, dst: u128, dport: u16, isn: u32) usize {
            var h: u64 = @truncate(dst ^ (dst >> 64));
            h ^= (@as(u64, dport) << 32) | isn;
            h = (h ^ @backingInt(proto)) *% 0x9e3779b97f4a7c15;
            return @intCast((h ^ (h >> 29)) >> 8 & (n - 1));
        }

        fn dirBucket(dir: u64, tid: Tid) usize {
            const h = (dir ^ (@as(u64, tid) << 40)) *% 0x9e3779b97f4a7c15;
            return @intCast((h ^ (h >> 31)) & (dir_buckets - 1));
        }

        fn bucketOf(r: *const Kept) ?usize {
            return switch (r.body) {
                .name, .setattr, .write, .sync => fileBucket(r.count, r.body.file().?),
                .tcp_syn => |*s| connectionBucket(report_buckets, .tcp, s.dst, s.dport, s.isn),
                .udp_send => |*s| connectionBucket(report_buckets, .udp, s.dst, s.dport, 0),
                .egress => |*e| connectionBucket(report_buckets, e.proto, e.dst, e.dport, switch (e.proto) {
                    .tcp => e.isn,
                    .udp => 0,
                }),
                .blkwrite, .plain => null,
            };
        }

        /// Puts report `j` in the lists its fact will look in.
        fn linkReport(self: *Self, j: u32) void {
            const r = &self.kept[j];
            r.next = nil;
            r.next_dir = .{ nil, nil };
            if (bucketOf(r)) |b| {
                if (self.report_tails[b] == nil) self.report_heads[b] = j else self.kept[self.report_tails[b]].next = j;
                self.report_tails[b] = j;
            }
            switch (r.body) {
                .name => |*nm| {
                    for ([_]u64{ nm.parent, nm.old_parent }, 0..) |dir, which| {
                        if (which == 1 and dir == nm.parent) break;
                        const b = dirBucket(dir, self.tids[j]);
                        r.next_dir[which] = self.dir_heads[b];
                        self.dir_heads[b] = j * 2 + @as(u32, @intCast(which));
                    }
                },
                .blkwrite => {
                    self.raws[self.raw_len] = j;
                    self.raw_len += 1;
                },
                .setattr, .write, .sync, .tcp_syn, .udp_send, .egress, .plain => {},
            }
        }

        /// The reports of a bucket that are still read, in the order they were given; those gone
        /// are taken out as they are met.
        const Chain = struct {
            m: *Self,
            bucket: usize,
            prev: u32 = nil,
            at: u32,

            fn next(it: *Chain) ?u32 {
                while (it.at != nil) {
                    const j = it.at;
                    it.at = it.m.kept[j].next;
                    if (!it.m.flags[j].gone) {
                        it.prev = j;
                        return j;
                    }
                    if (it.prev == nil) it.m.report_heads[it.bucket] = it.at else it.m.kept[it.prev].next = it.at;
                    if (it.at == nil) it.m.report_tails[it.bucket] = it.prev;
                }
                return null;
            }
        };

        fn chain(self: *Self, bucket: usize) Chain {
            return .{ .m = self, .bucket = bucket, .at = self.report_heads[bucket] };
        }

        fn reportsOf(self: *Self, c: Count, key: FileKey) Chain {
            return self.chain(fileBucket(c, key));
        }

        fn isOf(self: *const Self, j: u32, c: Count, key: FileKey) bool {
            const r = &self.kept[j];
            return r.count == c and (r.body.file() orelse return false).eql(key);
        }

        /// Moves the reports still read together, in their order.
        fn compactReports(self: *Self) void {
            var to: u32 = 0;
            var open: ?u32 = null;
            var first_untaken: ?u32 = null;
            for (0..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.flags[j].gone) continue;
                if (open == null and !self.flags[j].settled) open = to;
                if (first_untaken == null and !self.flags[j].taken) first_untaken = to;
                if (to != j) {
                    self.kept[to] = self.kept[j];
                    self.flags[to] = self.flags[j];
                    self.classes[to] = self.classes[j];
                    self.tids[to] = self.tids[j];
                    self.said[to] = self.said[j];
                }
                to += 1;
            }
            self.report_len = to;
            self.open_reports = open orelse to;
            self.untaken_reports = first_untaken orelse to;
            @memset(&self.report_heads, nil);
            @memset(&self.report_tails, nil);
            @memset(&self.dir_heads, nil);
            self.raw_len = 0;
            for (0..to) |j| self.linkReport(@intCast(j));
        }

        fn leave(self: *Self, j: u32) void {
            self.flags[j].gone = true;
            self.report_live -= 1;
        }

        // --- what comes in ----------------------------------------------------------------

        /// A report the helper drained. Reports come in the order of their numbers, and a loss is
        /// told before the reports numbered after it. `TooMany` when there is no room for it: the
        /// helper counts it lost. A process's report always reaches the table of processes.
        pub fn report(self: *Self, r: Report) Error!void {
            if (r.count >= self.counts.len) return error.UnknownCount;
            self.unsettled = true;
            const at: procs_mod.At = .{ .count = r.count, .n = r.n };
            switch (r.body) {
                .fork => |f| if (!f.thread) self.procs.fork(at, r.pser, f.child),
                .exec => |*e| self.procs.exec(at, r.pser, e.argv.slice()),
                .touch => |t| self.procs.touch(at, t.target),
                .exit => self.procs.exit(at, r.pser),
                .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .connect => {},
            }
            var author = self.procs.authorOf(r.pser);
            // A process report lost before it could have changed who that is.
            if (!author.touched and self.counts.lifecycleGapBefore(r.count, r.n)) author.of = .{ .none = .gap };
            if (planted == .smear_onto_latest_run) {
                if (self.latest == null or self.latest.?.count != r.count or r.n >= self.latest.?.n) self.latest = .{ .count = r.count, .n = r.n, .author = author };
            }
            var k: Kept = .{ .n = r.n, .line = r.line, .index = self.report_next, .count = r.count, .author = author, .body = .plain };
            var class: Class = .plain;
            var tid: Tid = 0;
            var opinion: ?ReportOpinion = null;
            switch (r.body) {
                .fork, .exec, .exit, .touch, .connect => opinion = .{ .none = .nothing_to_compare },
                .name => |*nm| {
                    var change: Change = .{};
                    var old: Change = .{};
                    switch (nm.op) {
                        .create, .link => change.add(files_mod.nameId(&nm.entry)),
                        .tmpfile => {},
                        .unlink, .rename_over => change.remove(files_mod.nameId(&nm.entry)),
                        .rename => {
                            if (nm.old) |*o| old.remove(files_mod.nameId(o));
                            change.add(files_mod.nameId(&nm.entry));
                        },
                    }
                    k.body = .{ .name = .{ .file = nm.file, .change = change, .old = old, .parent = nm.entry.parent, .old_parent = if (nm.old) |*o| o.parent else nm.entry.parent, .op = nm.op } };
                    class = .name;
                    tid = nm.tid;
                },
                .setattr => |*sa| {
                    const sized = sa.size != null or sa.also.size;
                    k.body = .{
                        .setattr = .{
                            .file = sa.file,
                            .size = sa.size,
                            .mode = sa.mode,
                            .sets = .{
                                .mode = sa.mode != null,
                                // A size set moves the time of content and frees or adds blocks.
                                .size = sized,
                                .blocks = sized,
                                .time = sized or sa.also.time,
                                .owner = sa.also.owner,
                                .rest = true,
                            },
                        },
                    };
                    class = .attribute;
                    tid = sa.tid;
                },
                .write => |*w| {
                    k.body = .{ .write = .{ .file = w.file, .may = w.may } };
                    class = .write;
                    tid = w.tid;
                },
                .sync => |*s| {
                    k.body = .{ .sync = .{ .file = s.file, .head = s.head } };
                    class = .sync;
                    tid = s.next_tid;
                },
                .blkwrite => |b| {
                    k.body = .{ .blkwrite = .{ .offset = b.offset, .len = b.len } };
                    class = .raw;
                },
                .tcp_syn => |*s| {
                    k.body = .{ .tcp_syn = .{ .dst = s.flow.dst, .isn = s.isn, .dport = s.flow.dport } };
                    class = .connection;
                },
                .udp_send => |*s| {
                    k.body = .{ .udp_send = .{ .dst = s.flow.dst, .sport = s.flow.sport, .dport = s.flow.dport } };
                    class = .connection;
                },
                .egress => |*e| {
                    k.body = .{ .egress = .{ .src = e.flow.src, .dst = e.flow.dst, .isn = e.isn, .sport = e.flow.sport, .dport = e.flow.dport, .original_sport = e.original_sport, .proto = e.proto } };
                    class = .connection;
                },
            }
            if (k.body.file()) |key| {
                if (key.dev != self.root_dev) {
                    k.body = .plain;
                    class = .plain;
                    opinion = .{ .none = .not_read_from_outside };
                } else self.meetLate(&k, class, tid, &opinion);
            }
            self.report_next += 1;
            if (self.report_len == size.reports and size.reports - self.report_live > size.reports / 16) self.compactReports();
            if (self.report_len == size.reports or (class == .raw and self.raw_len == size.raws)) {
                // One nothing is held against is no loss.
                if (class == .plain) return;
                return error.TooMany;
            }
            const j = self.report_len;
            self.kept[j] = k;
            self.flags[j] = .{ .settled = opinion != null, .ended = class == .write and k.closed_at != never };
            self.classes[j] = class;
            self.tids[j] = tid;
            if (opinion) |o| self.said[j] = o;
            self.report_len += 1;
            self.report_live += 1;
            self.linkReport(j);
            switch (k.body) {
                // The first commit after it that touches its blocks may be there already.
                .blkwrite => |b| for (self.facts[0..self.fact_len]) |*f| {
                    if (f.count == r.count and f.mark > r.n) self.touchedBy(j, b.offset, b.len, f);
                },
                .egress => self.meetConnection(j),
                .name, .setattr, .write, .sync, .tcp_syn, .udp_send, .plain => {},
            }
        }

        /// A report of a file whose transaction is settled already: what its fact asked was
        /// answered without it. A name or an attribute has nothing left to be held against; a
        /// write's account is over when the file's content was seen to land since.
        fn meetLate(self: *Self, k: *Kept, class: Class, tid: Tid, opinion: *?ReportOpinion) void {
            const s = self.settled[k.count];
            // The content a write's sync is held against starts one commit before its transaction.
            if (class == .write and tid > 0 and tid - 1 <= s) if (self.files.find(k.count, k.body.write.file)) |f| {
                if (f.content_at > 0 and f.content_at >= tid - 1) k.content_at = tid - 1;
            };
            if (tid > s) return;
            if (class == .write) {
                const opened = if (self.counts.infos[k.count].parent) |p| p.commit else 0;
                if (tid <= opened) {
                    // The checkpoint the count started from holds its data.
                    k.closed_at = tid;
                } else if (self.commitSeen(k.count, tid) == null) {
                    // How long ago it was is not known: its commit was let go.
                    k.author.of = .{ .none = .gap };
                }
            }
            switch (class) {
                .name, .attribute => {
                    opinion.* = .{ .none = .nothing_to_compare };
                    k.author.of = .{ .none = .gap };
                },
                .write => if (self.files.find(k.count, k.body.write.file)) |f| {
                    if (f.ended_at >= tid) k.closed_at = f.ended_at;
                } else if (tid <= self.files.forgotten_to) {
                    k.author.of = .{ .none = .gap };
                },
                .plain, .sync, .raw, .connection => {},
            }
        }

        /// `ring` lost `len` reports from number `from` on, in count `c`. The helper tells the
        /// matcher of a loss before it says the ring is drained past it.
        pub fn lost(self: *Self, c: Count, ring: types.Ring, from: Number, len: Number) Error!void {
            try self.counts.lost(c, ring, from, len);
            self.unsettled = true;
        }

        /// The disk source lost transaction `tid` of count `c`, or part of it: every fact of a
        /// file of that commit or a later one in `c` is unattributed (`gap`), and every report of
        /// a name, an attribute or a sync of such a commit gets no opinion (`disk_gap`). The
        /// boundary's facts are not the disk's: a disk gap reaches none of them.
        pub fn diskGap(self: *Self, c: Count, tid: Tid) Error!void {
            try self.counts.diskLost(c, tid);
            self.unsettled = true;
        }

        /// The disk source forgot, as it read commit `tid`, which blocks the file or directory of
        /// inode `ino` holds: until the inode changes again, data written to them in place is said of no
        /// file, and names made in them are not said. What is said of such a file, or of a block of no
        /// file, is a gap; that a report of it does not show on the disk makes it no lie.
        pub fn forgetBlocks(self: *Self, ino: u64, tid: Tid) void {
            if (!self.forgotten[self.current].blocks) self.blind.clear();
            self.forgotten[self.current].blocks = true;
            self.unsettled = true;
            self.blind.forget(ino, tid);
        }

        /// Whether the disk source could have shown something of inode `ino` in commit `tid` and not
        /// said it, having forgotten its blocks.
        fn isBlind(self: *const Self, c: Count, ino: u64, tid: Tid) bool {
            if (!self.forgotten[c].blocks or c != self.current) return self.forgotten[c].blocks;
            return self.blind.is(ino, tid);
        }

        /// Every report numbered below `through` in count `c` has been drained or counted lost.
        pub fn drained(self: *Self, c: Count, through: Number) Error!void {
            try self.counts.drainedTo(c, through);
            self.unsettled = true;
        }

        /// A mark. With the table full the oldest goes: a packet drained before it is never called
        /// a mismatch.
        pub fn mark(self: *Self, m: Mark) Error!void {
            if (self.mark_len == limits.marks) {
                std.mem.copyForwards(Mark, self.marks[0 .. limits.marks - 1], self.marks[1..]);
                self.mark_len -= 1;
            }
            self.marks[self.mark_len] = m;
            self.mark_len += 1;
            self.unsettled = true;
        }

        /// A fact of the disk source, at `line` of its lines, as it is seen: of transaction `tid`,
        /// or, for 0, data written in place, which the next commit applied is the first to hold.
        /// It waits for `applied` and `flush`.
        pub fn fact(self: *Self, c: Count, tid: Tid, line: u64, f: *const FileFact) Error!void {
            if (c >= self.counts.len) return error.UnknownCount;
            // The disk source reads an inode that changed again.
            if (f.metadata and c == self.current and self.forgotten[c].blocks) if (f.file) |key| switch (f.op) {
                .create, .change => self.blind.changed(key.ino, tid),
                .write, .unowned, .link, .unlink, .rename => {},
            };
            // The end of the table is kept for the rows of facts left out.
            if (self.fact_len + self.pending >= size.facts - size.skips) return self.leaveOut(c, line, tid, true);
            self.facts[size.facts - 1 - self.pending] = .{ .line = line, .count = c, .commit = tid, .body = .{ .file = .of(f) } };
            if (line > 0) self.last_line[1] = line;
            self.pending += 1;
        }

        /// Notes the line of a fact there is no room for. It joins the last row of the same source
        /// while no fact was kept between them.
        fn leaveOut(self: *Self, c: Count, line: u64, tid: Tid, disk: bool) void {
            if (tid > 0) self.leftOut(c, tid);
            if (line == 0) {
                // No line of it is there to hold an opinion against.
                if (disk and tid == 0) self.skipped_loose = true;
                return;
            }
            var i = self.skip_len;
            while (i > 0) {
                i -= 1;
                const s = &self.skips[i];
                if (s.row.disk != disk) continue;
                const far = line -| s.line;
                const room = self.skip_len < size.skips;
                if (far == 0 or far >= std.math.maxInt(u32) or (self.last_line[@intFromBool(disk)] > s.line and room)) break;
                if (!s.row.whole and far < Row.places) {
                    s.row.kept[@intCast(far / 64)] |= @as(u64, 1) << @intCast(far % 64);
                    s.lines += 1;
                } else {
                    if (room) break;
                    s.row.whole = true;
                    s.lines = @intCast(far + 1);
                }
                s.closed = !disk;
                return;
            }
            const at: u32 = @min(self.skip_len, size.skips - 1);
            self.skips[at] = .{ .line = line, .lines = 1, .closed = !disk, .row = .{ .disk = disk } };
            self.skips[at].row.kept[0] = 1;
            self.skip_len = at + 1;
        }

        /// Transaction `tid` was applied, with every fact given of it: the data written in place
        /// before it is on the disk by it.
        pub fn applied(self: *Self, c: Count, tid: Tid) Error!void {
            const info = try self.counts.info(c);
            for (self.pending_closed..self.pending) |i| {
                const f = &self.facts[size.facts - 1 - i];
                if (f.commit == 0) f.commit = tid;
            }
            self.pending_closed = self.pending;
            if (self.skipped_loose) self.leftOut(c, tid);
            self.skipped_loose = false;
            for (self.skips[0..self.skip_len]) |*s| {
                if (s.closed) continue;
                s.closed = true;
                self.leftOut(c, tid);
            }
            if (tid > info.commit) info.commit = tid;
            if (self.commit_len == size.commits) self.dropCommits();
            if (self.commit_len == size.commits) {
                // Its names are never compared, and its facts are a gap.
                self.leftOut(c, tid);
                return;
            }
            const at = self.commitPlace(c, tid);
            if (at < self.commit_len and self.commits[at].count == c and self.commits[at].commit == tid) {
                self.commits[at].mark = unmarked;
                return;
            }
            std.mem.copyBackwards(CommitSeen, self.commits[at + 1 .. self.commit_len + 1], self.commits[at..self.commit_len]);
            self.commits[at] = .{ .count = c, .commit = tid, .mark = unmarked, .time = null };
            self.commit_len += 1;
        }

        /// Commit `tid` misses a fact: what rests on what it would have said is not known, and
        /// neither is any file's state.
        fn leftOut(self: *Self, c: Count, tid: Tid) void {
            const was = self.forgotten[c].left_out;
            const lo = if (was) |h| (if (h.hi > self.settled[c]) @min(h.lo, tid) else tid) else tid;
            const hi = if (was) |h| @max(h.hi, tid) else tid;
            self.forgotten[c].left_out = .{ .lo = lo, .hi = hi };
            self.files.clear();
            self.files.forgotten_to = hi;
        }

        /// How many facts wait for the commit that applies them.
        pub fn waiting(self: *const Self) u32 {
            return self.pending - self.pending_closed;
        }

        /// The commits applied up to `through` since the last flush can be held against every report
        /// numbered below `mark_n`, the kernel's next number once the ring was read past where it
        /// stood after they were seen. `time` is the time then, on a clock that never goes back.
        pub fn flush(self: *Self, c: Count, mark_n: Number, time: ?u64, through: Tid) Error!void {
            if (c >= self.counts.len) return error.UnknownCount;
            for (self.commits[0..self.commit_len]) |*s| {
                if (s.count != c or s.mark != unmarked or s.commit > through) continue;
                s.mark = mark_n;
                s.time = time;
            }
            // The facts applied are the first given of those pending, so the last of the table, the
            // first at its very end: turned around and put before the others, they go down to the
            // facts to decide in the order they were given.
            var n: u32 = 0;
            while (n < self.pending_closed and self.facts[size.facts - 1 - n].commit <= through) n += 1;
            if (n > 0) {
                const rest = self.pending - n;
                const all = self.facts[size.facts - self.pending ..];
                std.mem.reverse(KeptFact, all[rest..]);
                if (rest > 0) std.mem.rotate(KeptFact, all, rest);
                std.mem.copyForwards(KeptFact, self.facts[self.fact_len..][0..n], all[0..n]);
                self.pending = rest;
                self.pending_closed -= n;
                for (0..n) |_| self.join(mark_n);
            }
            self.joinLeftOut();
            self.unsettled = true;
        }

        /// The rows of facts left out join those to decide, after the facts given before them, as
        /// far as there is room. Nothing they wait for could change their opinion.
        fn joinLeftOut(self: *Self) void {
            if (self.skip_len == 0 or self.pending_closed > 0) return;
            var kept: u32 = 0;
            for (self.skips[0..self.skip_len]) |s| {
                if (!s.closed or self.fact_len + self.pending == size.facts) {
                    self.skips[kept] = s;
                    kept += 1;
                    continue;
                }
                self.facts[self.fact_len] = .{ .line = s.line, .lines = s.lines, .count = self.current, .body = .{ .left_out = s.row } };
                self.join(0);
            }
            self.skip_len = kept;
        }

        /// The fact after the last one joins those to decide.
        fn join(self: *Self, mark_n: Number) void {
            const i = self.fact_len;
            const f = &self.facts[i];
            f.index = self.fact_next;
            f.mark = mark_n;
            self.fact_next += f.lines;
            self.fact_len += 1;
            self.linkFact(i);
            for (self.raws[0..self.raw_len]) |j| {
                const r = &self.kept[j];
                if (r.count == f.count and r.n < mark_n) self.touchedBy(j, r.body.blkwrite.offset, r.body.blkwrite.len, f);
            }
        }

        fn factBucket(f: *const KeptFact) ?usize {
            return switch (f.body) {
                .file => |*h| if (h.file) |key| @as(usize, @intCast((Files.hash(f.count, key) >> 40) & (fact_buckets - 1))) else null,
                .connection => |*k| connectionBucket(fact_buckets, k.proto, k.flow.dst, k.flow.dport, switch (k.proto) {
                    .tcp => k.isn orelse 0,
                    .udp => 0,
                }),
                .left_out => null,
            };
        }

        fn linkFact(self: *Self, i: u32) void {
            self.facts[i].next = nil;
            const b = factBucket(&self.facts[i]) orelse return;
            if (self.fact_tails[b] == nil) self.fact_heads[b] = i else self.facts[self.fact_tails[b]].next = i;
            self.fact_tails[b] = i;
        }

        /// The kept facts of a file, in the order they were given.
        const FactChain = struct {
            m: *const Self,
            c: Count,
            key: FileKey,
            at: u32,

            fn next(it: *FactChain) ?u32 {
                while (it.at != nil) {
                    const i = it.at;
                    const f = &it.m.facts[i];
                    it.at = f.next;
                    if (f.count != it.c) continue;
                    switch (f.body) {
                        .file => |*h| if (h.file) |k| if (k.eql(it.key)) return i,
                        .connection, .left_out => {},
                    }
                }
                return null;
            }
        };

        fn factsOf(self: *const Self, c: Count, key: FileKey) FactChain {
            const b: usize = @intCast((Files.hash(c, key) >> 40) & (fact_buckets - 1));
            return .{ .m = self, .c = c, .key = key, .at = self.fact_heads[b] };
        }

        /// One commit of the disk source, every fact of it, with the helper's mark. `first_line`
        /// is the record line of its first fact; the others follow.
        pub fn commit(self: *Self, c: Count, tid: Tid, mark_n: Number, first_line: u64, facts: []const FileFact) Error!void {
            for (facts, 0..) |*f, i| try self.fact(c, tid, first_line + i, f);
            try self.applied(c, tid);
            try self.flush(c, mark_n, null, tid);
        }

        /// The same, with the time of the commit, in nanoseconds: a write's account of its data is
        /// bounded by it.
        pub fn commitTimed(self: *Self, c: Count, tid: Tid, time: u64, mark_n: Number, first_line: u64, facts: []const FileFact) Error!void {
            for (facts, 0..) |*f, i| try self.fact(c, tid, first_line + i, f);
            try self.applied(c, tid);
            try self.flush(c, mark_n, time, tid);
        }

        /// The disk source has delivered every commit of count `c` up to `through`, those a
        /// crash lost given back by the comparer: a fact of a commit up to it can be decided.
        pub fn delivered(self: *Self, c: Count, through: Tid) Error!void {
            const info = try self.counts.info(c);
            if (through > info.delivered) info.delivered = through;
            self.unsettled = true;
        }

        /// A line of the boundary.
        pub fn connection(self: *Self, c: Count, mark_n: Number, line: u64, conn: types.Connection) Error!void {
            const info = try self.counts.info(c);
            if (conn.boundary_n > info.boundary) info.boundary = conn.boundary_n;
            self.unsettled = true;
            if (self.fact_len + self.pending >= size.facts - size.skips) {
                self.leaveOut(c, line, 0, false);
                return;
            }
            self.facts[self.fact_len] = .{ .line = line, .count = c, .body = .{ .connection = conn } };
            if (line > 0) self.last_line[0] = line;
            self.join(mark_n);
            // The device's reports of its packets are matched as soon as the boundary saw it.
            var it = self.chain(connectionBucket(report_buckets, conn.proto, conn.flow.dst, conn.flow.dport, switch (conn.proto) {
                .tcp => conn.isn orelse 0,
                .udp => 0,
            }));
            while (it.next()) |j| {
                if (self.kept[j].count == c and self.isPacketOf(j, &conn)) self.flags[j].accounted = true;
            }
        }

        fn meetConnection(self: *Self, j: u32) void {
            const r = &self.kept[j];
            const e = &r.body.egress;
            const b = connectionBucket(fact_buckets, e.proto, e.dst, e.dport, switch (e.proto) {
                .tcp => e.isn,
                .udp => 0,
            });
            var i = self.fact_heads[b];
            while (i != nil) : (i = self.facts[i].next) {
                const f = &self.facts[i];
                if (f.count != r.count) continue;
                switch (f.body) {
                    .connection => |*c| if (self.isPacketOf(j, c)) {
                        self.flags[j].accounted = true;
                        return;
                    },
                    .file, .left_out => {},
                }
            }
        }

        /// Whether report `j` is the device's of a packet of connection `c`.
        fn isPacketOf(self: *const Self, j: u32, c: *const types.Connection) bool {
            const e = switch (self.kept[j].body) {
                .egress => |*x| x,
                .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .plain => return false,
            };
            if (e.proto != c.proto or e.dst != c.flow.dst or e.dport != c.flow.dport) return false;
            return switch (e.proto) {
                .tcp => e.isn == c.isn,
                .udp => e.src == c.flow.src and e.sport == c.flow.sport,
            };
        }

        /// A checkpoint's line, with its moment.
        pub fn checkpoint(self: *Self, m: Moment) Error!void {
            try self.counts.addMoment(m);
        }

        /// A restore to the checkpoint whose moment is `to`, or a fork from it: a new count,
        /// once the paused guest's ring is drained up to `ring_head`, the kernel's next number,
        /// and the disk source delivered every commit up to `disk_head`, the paused guest's last.
        /// The old count's open reports then get their last opinion from what it holds.
        /// The restored guest starts from the checkpoint's disk and memory: no dirty page of the
        /// count it leaves survives into the new one, so no write report of the old count can
        /// land there, and the new count's facts are matched only with its own reports. Its files
        /// are as files from before the first commit: nothing is known of them.
        pub fn restore(self: *Self, to: Moment, ring_head: Number, disk_head: Tid) Error!Count {
            const info = try self.counts.infoConst(self.current);
            if (info.drained < ring_head) return error.RingNotDrained;
            if (info.delivered < disk_head) return error.DiskNotDelivered;
            self.unsettled = true;
            if (planted == .one_count_across_restore) return self.current;
            self.current = try self.counts.open(to.count, to.kernel, to.commit);
            self.settled[self.current] = to.commit;
            if (!self.procs.restored(&self.counts, self.current)) try self.counts.lost(self.current, .lifecycle, to.kernel, 1);
            return self.current;
        }

        /// The computer stopped for good: every report still open gets its last opinion.
        pub fn finish(self: *Self) Error!void {
            self.finished = true;
            self.unsettled = true;
            self.round += 1;
            try self.settleReports();
        }

        // --- deciding facts ---------------------------------------------------------------

        /// Decides every fact that can be, in the order they were given, and every report that can
        /// be. Returns how many facts got their opinion.
        pub fn decide(self: *Self) Error!u32 {
            self.round += 1;
            self.joinLeftOut();
            var n: u32 = 0;
            var ready: ?struct { count: Count, upto: Tid } = null;
            while (self.decided + @intFromBool(planted == .last_fact_waits) < self.fact_len) {
                const i = self.decided;
                const f = &self.facts[i];
                if (planted != .opinion_before_drain and !try self.counts.drainedPast(f.count, f.mark)) break;
                if (f.commit > 0) {
                    if (ready == null or ready.?.count != f.count) ready = .{ .count = f.count, .upto = try self.readyUpTo(f.count) };
                    if (f.commit > ready.?.upto) break;
                }
                if (f.opinion != null) return error.AlreadyDecided;
                f.opinion = try self.decideFact(i);
                self.decided += 1;
                n += f.lines;
            }
            if (n > 0) self.unsettled = true;
            var low = (try self.readyUpTo(self.current)) +| 1;
            for (self.facts[self.decided..self.fact_len]) |*f| {
                if (f.count == self.current and f.commit > 0) low = @min(low, f.commit);
            }
            self.settled[self.current] = @max(self.settled[self.current], low -| 1);
            try self.settleReports();
            return n;
        }

        /// The last commit of count `c` a decision can be about, reading every commit up to it:
        /// the disk source delivered them, and the ring is drained past the mark of each of their
        /// facts, so what reads them (a file's names, its first landing, a raw write's commit)
        /// reads the same whenever it runs.
        fn readyUpTo(self: *const Self, c: Count) Error!Tid {
            const info = try self.counts.infoConst(c);
            if (planted == .opinion_before_drain) return info.delivered;
            for (self.commits[self.commitPlace(c, self.settled[c])..self.commit_len]) |s| {
                if (s.count != c or s.commit > info.delivered) break;
                if (s.mark > info.drained) return s.commit -| 1;
            }
            return info.delivered;
        }

        /// Where commit `tid` of count `c` is among the commits, or would be.
        fn commitPlace(self: *const Self, c: Count, tid: Tid) u32 {
            const At = struct { c: Count, tid: Tid };
            return @intCast(std.sort.partitionPoint(CommitSeen, self.commits[0..self.commit_len], At{ .c = c, .tid = tid }, struct {
                fn before(at: At, s: CommitSeen) bool {
                    return s.count < at.c or (s.count == at.c and s.commit < at.tid);
                }
            }.before));
        }

        fn commitSeen(self: *const Self, c: Count, tid: Tid) ?CommitSeen {
            const at = self.commitPlace(c, tid);
            if (at == self.commit_len) return null;
            const s = self.commits[at];
            return if (s.count == c and s.commit == tid) s else null;
        }

        /// The time of commit `tid` of count `c`, when it is known.
        fn timeOf(self: *const Self, c: Count, tid: Tid) ?u64 {
            return (self.commitSeen(c, tid) orelse return null).time;
        }

        /// Whether a landing in commit `c` is within a write's reach from its transaction `tid`
        /// with no sync to bound it: by the commits' times, or by `write_commits` without them.
        fn inWriteReach(self: *const Self, cnt: Count, tid: Tid, tid_time: ?u64, c: Tid, c_time: ?u64) bool {
            if (c < tid) return false;
            if (c_time) |tc| {
                if (tid_time orelse self.timeOf(cnt, tid)) |tw| return tc -| tw <= write_window_ns;
            }
            return c - tid <= write_commits;
        }

        /// The one opinion of fact `i`. Notes what later facts and the reports' opinions need:
        /// whether its blocks are wholly raw writes, whether it ends its file's open account, and
        /// the reports that account for it.
        fn decideFact(self: *Self, i: u32) Error!FactOpinion {
            const f = &self.facts[i];
            var sum: Summary = .{ .needs = switch (f.body) {
                .file => |*h| h.parts,
                .connection, .left_out => .{ .rest = true },
            } };
            var place: Counts.Place = .{ .commit = f.commit };
            switch (f.body) {
                .file => |*h| {
                    f.raw_only = self.rawOnly(f, h);
                    f.ends = self.endsAccount(i);
                    f.ends_below = self.endsBelow(i);
                    try self.accountsFile(i, &sum);
                    if (self.counts.diskGapUpTo(f.count, f.commit) or self.leftOutOf(f) or self.couldBeForgotten(f)) sum.gap = true;
                },
                .connection => |*c| {
                    if (!c.hasKey()) return .{ .unattributed = .no_key };
                    place = .{ .boundary = c.boundary_n };
                    self.accountsConnection(f, c, &sum);
                },
                .left_out => sum.gap = true,
            }
            const lo = try self.counts.windowStart(f.count, place, planted == .window_at_line);
            // A report from before the moment that accounts for the fact reaches the window back
            // to itself: a gap after it could hold another run's report of the same act.
            const gap = sum.gap or planted == .nothing_is_sure or
                self.counts.gapIn(f.count, if (planted == .gap_reaches_everything) 0 else lo, f.mark) or
                (sum.lowest < lo and self.counts.gapIn(f.count, sum.lowest, lo));
            if (gap) {
                if (planted == .smear_onto_latest_run and !sum.any) {
                    if (self.latest) |l| if (l.count == f.count) switch (l.author.of) {
                        .run => |run| return .{ .matched = run },
                        .none => {},
                    };
                }
                return .{ .unattributed = .gap };
            }
            return sum.opinion();
        }

        /// Whether a fact was left out of the fact's commit.
        fn leftOutOf(self: *const Self, f: *const KeptFact) bool {
            const h = self.forgotten[f.count].left_out orelse return false;
            return f.commit >= h.lo and f.commit <= h.hi;
        }

        /// Whether a report let go for want of room could have accounted for the fact.
        fn couldBeForgotten(self: *const Self, f: *const KeptFact) bool {
            const r = self.forgotten[f.count].file orelse return false;
            return f.commit +| 1 >= r.lo and (f.commit < r.tid or self.inWriteReach(f.count, r.tid, r.time, f.commit, self.timeOf(f.count, f.commit)));
        }

        /// Report `j` accounts for `covers` of the fact being decided, when it is of what the fact
        /// says.
        fn account(self: *Self, sum: *Summary, j: u32, says: Parts, covers: Parts) void {
            if (!says.meets(covers)) return;
            self.flags[j].accounted = true;
            const r = &self.kept[j];
            sum.add(r.author, r.n, covers);
        }

        /// The same for a report of a name or an attribute, by what the reports of its file's
        /// transaction come to: not when the disk shows another thing, and a gap when one may be
        /// missing.
        fn accountFolded(self: *Self, sum: *Summary, j: u32, f: *const KeptFact, covers: Parts) Error!void {
            const says = f.body.file.parts;
            if (!says.meets(covers)) return;
            const of_name = f.body.file.is.name;
            const r = &self.kept[j];
            const tid = self.tids[j];
            const settled = tid <= self.settled[r.count];
            if (self.forgotten[r.count].left_out) |h| if (tid <= h.hi) {
                sum.gap = true;
                return;
            };
            const result: Fold = if (settled) switch (self.said[j]) {
                .matched => .matched,
                .mismatch => .mismatch,
                .none => |why| switch (why) {
                    .kernel_gap, .disk_gap => .kernel_gap,
                    // Of a file nothing is known of, or come too late to be held against anything:
                    // who made that one is a gap already.
                    .nothing_to_compare => .nothing,
                    .cancelled_out, .not_read_from_outside, .not_committed, .count_closed => .cancelled_out,
                },
            } else try self.fold(r.count, r.body.file().?, tid, f.mark);
            switch (result) {
                .matched, .nothing => self.account(sum, j, says, covers),
                // The report lost could be another run's, of the same act.
                .kernel_gap => sum.gap = true,
                .matched_seen => if (!of_name or self.isNameSeen(j)) {
                    self.account(sum, j, says, covers);
                } else if (f.body.file.change.isNone()) {
                    // A file made with no name shown can be the one the report names there.
                    sum.gap = true;
                },
                // A name no report says is no other name's gap.
                .mismatch => if (self.isNameHidden(j) and (!of_name or self.isNameTold(f))) {
                    sum.gap = true;
                },
                .cancelled_out => {},
            }
        }

        fn inWindow(r: *const Kept, f: *const KeptFact) bool {
            return r.count == f.count and r.n < f.mark;
        }

        fn accountsFile(self: *Self, i: u32, sum: *Summary) Error!void {
            const f = &self.facts[i];
            const h = &f.body.file;
            const c = f.commit;
            for (self.raws[0..self.raw_len]) |j| {
                const r = &self.kept[j];
                if (self.flags[j].gone or !inWindow(r, f) or r.closed_at < c) continue;
                if (!self.touchesBlocks(h, r.body.blkwrite.offset, r.body.blkwrite.len)) continue;
                switch (h.op) {
                    .write => {},
                    .unowned => if (!f.raw_only) continue,
                    .create, .change, .link, .unlink, .rename => {},
                }
                if (h.is.metadata) sum.gap = true else self.account(sum, j, h.parts, .all);
            }
            const key = h.file orelse {
                // A block of the filesystem's own changed by its journal: which act it served is
                // not said.
                if (h.is.own and !sum.any) sum.reason = .no_key;
                // It may be a file's whose blocks the disk source forgot.
                if (!h.is.own and !sum.any and self.forgotten[f.count].blocks and (f.count != self.current or self.blind.any(c))) sum.gap = true;
                return;
            };
            const alone = self.raw_len == 0;
            if (alone) if (self.answered) |*a| {
                const same = a.round == self.round and a.count == f.count and a.key.eql(key) and a.commit == c and a.mark == f.mark and a.op == h.op;
                if (same and a.parts.bits() == h.parts.bits() and @as(u8, @bitCast(a.is)) == @as(u8, @bitCast(h.is))) {
                    sum.* = a.sum;
                    return;
                }
            };
            defer if (alone) {
                self.answered = .{ .round = self.round, .count = f.count, .key = key, .commit = c, .mark = f.mark, .op = h.op, .parts = h.parts, .is = h.is, .sum = sum.* };
            };
            if (h.is.accessed) {
                if (!sum.any) sum.reason = .no_key;
                return;
            }
            if (h.is.freed) return self.accountsFreeing(i, sum);
            const ended = self.endedBefore(f.count, key, c);
            const data = h.is.content and !f.raw_only and !h.is.truncate;
            const c_time = self.timeOf(f.count, c);
            var it = self.reportsOf(f.count, key);
            while (it.next()) |j| {
                const r = &self.kept[j];
                if (!inWindow(r, f) or !self.isOf(j, f.count, key)) continue;
                const tid = self.tids[j];
                switch (r.body) {
                    .name => |*nm| {
                        if (tid == c and h.is.name) {
                            try self.accountFolded(sum, j, f, .all);
                        } else if (creates(nm.op) and data and tid <= c and c - tid <= create_window) {
                            if (self.reaches(j, c, ended)) try self.accountFolded(sum, j, f, .content);
                        }
                    },
                    .setattr => |*sa| if (tid == c and h.op == .change) try self.accountFolded(sum, j, f, sa.sets),
                    .write => {
                        if (f.raw_only) continue;
                        // Data lands at a writeback from the write's transaction on, never before,
                        // and only its first landing is the write's: up to the transaction a sync
                        // of the file after it made commit, and without one within the window.
                        const lands = data and tid <= c and self.reaches(j, c, ended) and self.landsHere(i, j, c_time);
                        // One `write(2)` can change the time in one transaction and the size in
                        // the next: the report names the last, and accounts for a change of time
                        // or size alone in the one before. Its data, and blocks allocated for it,
                        // never land before it.
                        const near: Parts = switch (h.op) {
                            .change => if (h.is.truncate) .{} else if (c == tid) .content else if (c < tid and tid - c == 1 and !h.parts.blocks) .{ .size = true, .time = true } else .{},
                            .write => if (c == tid) .all else .{},
                            .create, .unowned, .link, .unlink, .rename => .{},
                        };
                        // Data that lands after its write moves no time: that is a later write's.
                        const landed: Parts = if (!lands) .{} else if (h.op == .change) .{ .size = true, .blocks = true, .rest = true } else .all;
                        self.accountWrite(sum, j, h.parts, near.with(landed));
                    },
                    .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            if (data and !sum.gap and self.couldWait(f, key)) sum.gap = true;
            if (!sum.needs.isNone() and !sum.gap and h.op == .change) try self.accountsEffect(i, sum, c_time, ended);
        }

        /// The freeing of an inode is its last remover's: what is said of the last removal of one of
        /// its names is said of it.
        fn accountsFreeing(self: *Self, i: u32, sum: *Summary) Error!void {
            const f = &self.facts[i];
            const key = f.body.file.file.?;
            const known = self.files.find(f.count, key);
            var at: ?Tid = if (known) |x| (if (x.removed != null) x.removed_at else null) else null;
            var said = if (known) |x| x.removed else null;
            var facts = self.factsOf(f.count, key);
            while (facts.next()) |g| {
                const x = &self.facts[g];
                if (x.body.file.op != .unlink or x.commit > f.commit or (at != null and x.commit < at.?)) continue;
                at = x.commit;
                said = x.opinion;
            }
            const removed = at orelse {
                // No removal was seen: it was let go, or was before the count began, unless every
                // name it was given is known and still there.
                const left = self.namesAt(f.count, key, f.commit);
                if (left == null or left.? <= 0) sum.gap = true;
                return;
            };
            if (removed < f.commit) if (said) |o| return sum.as(o);
            var it = self.reportsOf(f.count, key);
            while (it.next()) |j| {
                if (self.classes[j] != .name or self.tids[j] != removed or !inWindow(&self.kept[j], f) or !self.isOf(j, f.count, key)) continue;
                try self.accountFolded(sum, j, f, .all);
            }
        }

        /// Whether the data that lands could be that of a write let go: one a sync of the file, which
        /// makes the fact's commit or a later one, brought past its minute, or one of a file whose
        /// blocks the disk source forgot.
        fn couldWait(self: *Self, f: *const KeptFact, key: FileKey) bool {
            if (self.isBlind(f.count, key.ino, f.commit)) return true;
            const some = if (self.files.find(f.count, key)) |x| x.waiting else self.files.forgotten_waiting;
            if (!some) return false;
            const syncs = self.syncsOf(f.count, key, f.mark);
            for (syncs.nexts[0..syncs.len]) |to| if (to >= f.commit) return true;
            return syncs.more;
        }

        /// The change of an inode that nothing above accounts for, as an effect of another act of
        /// its commit.
        fn accountsEffect(self: *Self, i: u32, sum: *Summary, c_time: ?u64, ended: ?Ended) Error!void {
            const f = &self.facts[i];
            const h = &f.body.file;
            const key = h.file.?;
            const c = f.commit;
            const landing = h.parts.rest and self.landsIn(f.count, key, c);
            var it = self.reportsOf(f.count, key);
            while (it.next()) |j| {
                const r = &self.kept[j];
                if (!inWindow(r, f) or !self.isOf(j, f.count, key)) continue;
                const tid = self.tids[j];
                switch (r.body) {
                    .name => if (tid == c) try self.accountFolded(sum, j, f, .{ .rest = true }),
                    .write => if (landing and tid <= c and self.reaches(j, c, ended) and self.landsHere(i, j, c_time)) self.accountWrite(sum, j, h.parts, .{ .rest = true }),
                    .setattr, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            // A name is made, moved or removed in a directory, whose inode then changes with it.
            var link = self.dir_heads[dirBucket(key.ino, c)];
            while (link != nil) {
                const j = link / 2;
                const which = link % 2;
                const r = &self.kept[j];
                link = r.next_dir[which];
                if (self.flags[j].gone or self.tids[j] != c or !inWindow(r, f) or !h.parts.meets(.content)) continue;
                const nm = &r.body.name;
                if ((if (which == 0) nm.parent else nm.old_parent) != key.ino or nm.file.dev != key.dev) continue;
                if (self.forgotten[f.count].left_out) |l| if (c <= l.hi) {
                    sum.gap = true;
                    continue;
                };
                switch (try self.fold(f.count, nm.file, c, f.mark)) {
                    .matched, .cancelled_out, .nothing => self.account(sum, j, h.parts, .content),
                    // Another name could have been made in a directory whose names are not seen.
                    .matched_seen => if (self.isBlind(f.count, key.ino, c)) {
                        sum.gap = true;
                    } else self.account(sum, j, h.parts, .content),
                    .kernel_gap => sum.gap = true,
                    .mismatch => if (self.isNameHidden(j)) {
                        sum.gap = true;
                    },
                }
            }
        }

        /// Whether the file's data lands in commit `c`.
        fn landsIn(self: *const Self, cnt: Count, key: FileKey, c: Tid) bool {
            var it = self.factsOf(cnt, key);
            while (it.next()) |g| {
                if (self.facts[g].commit == c and self.facts[g].body.file.is.lands) return true;
            }
            return false;
        }

        /// Write report `j` accounts for the fact: a gap when its data could have landed before with
        /// no fact that says so.
        fn accountWrite(self: *Self, sum: *Summary, j: u32, says: Parts, covers: Parts) void {
            if (!says.meets(covers)) return;
            self.account(sum, j, says, covers);
            const w = &self.kept[j];
            if (self.isBlind(w.count, w.body.write.file.ino, self.tids[j])) sum.gap = true;
            // A sync that bounded it may be gone.
            if (if (self.files.find(w.count, w.body.write.file)) |x| x.unsynced_below > w.n else self.files.forgotten_sync) sum.gap = true;
            const h = self.forgotten[self.kept[j].count].left_out orelse return;
            if (self.tids[j] <= h.hi) sum.gap = true;
        }

        fn creates(op: types.NameOp) bool {
            return switch (op) {
                .create, .tmpfile => true,
                .link, .unlink, .rename, .rename_over => false,
            };
        }

        /// The first commit after raw write `j` that touches its blocks is the one it accounts
        /// for: fact `f`, of a commit after it, is one of those.
        fn touchedBy(self: *Self, j: u32, offset: u64, len: u64, f: *const KeptFact) void {
            switch (f.body) {
                .file => |*h| if (self.touchesBlocks(h, offset, len)) {
                    self.kept[j].closed_at = @min(self.kept[j].closed_at, f.commit);
                },
                .connection, .left_out => {},
            }
        }

        /// Whether data landing in the fact's commit is within the reach of write `j`: up to the
        /// transaction a sync of the file, reported after it and before the fact's mark, made
        /// commit (the earliest, when several did), since its data is on the disk by then.
        fn landsHere(self: *Self, i: u32, j: u32, c_time: ?u64) bool {
            const f = &self.facts[i];
            const w = &self.kept[j];
            if (self.syncReach(j, f.mark)) |reach| return f.commit <= reach;
            return self.inWriteReach(f.count, self.tids[j], w.body.write.time, f.commit, c_time);
        }

        fn syncReach(self: *Self, j: u32, below: Number) ?Tid {
            const w = &self.kept[j];
            const key = w.body.write.file;
            const list = self.syncsOf(w.count, key, below);
            var reach: ?Tid = null;
            for (list.heads[0..list.len], list.nexts[0..list.len]) |head, tid| {
                if (head > w.n and (reach == null or tid < reach.?)) reach = tid;
            }
            if (!list.more) return reach;
            var it = self.reportsOf(w.count, key);
            while (it.next()) |k| {
                const s = &self.kept[k];
                if (self.classes[k] != .sync or s.n >= below or !self.isOf(k, w.count, key)) continue;
                if (s.body.sync.head > w.n and (reach == null or self.tids[k] < reach.?)) reach = self.tids[k];
            }
            return reach;
        }

        /// The syncs of a file numbered below `below`, looked for once a round.
        fn syncsOf(self: *Self, c: Count, key: FileKey, below: Number) *const SyncList {
            const list = &self.syncs[@intCast((Files.hash(c, key) >> 50) % self.syncs.len)];
            if (list.round == self.round and list.count == c and list.key.eql(key) and list.below == below) return list;
            list.* = .{ .round = self.round, .count = c, .key = key, .below = below };
            var it = self.reportsOf(c, key);
            while (it.next()) |k| {
                if (self.classes[k] != .sync or self.kept[k].n >= below or !self.isOf(k, c, key)) continue;
                if (!self.flags[k].settled) list.open = true;
                if (list.len == list.heads.len) {
                    list.more = true;
                    continue;
                }
                list.heads[list.len] = self.kept[k].body.sync.head;
                list.nexts[list.len] = self.tids[k];
                list.len += 1;
            }
            return list;
        }

        /// The last commit before `c` that landed the file's data (not wholly a raw write), cut it
        /// to nothing or unlinked its last name, of the facts kept: null when none did. Every commit
        /// before a fact's is delivered when it is decided, though one the comparer gave back may
        /// come after it in the record.
        fn endedBefore(self: *Self, cnt: Count, key: FileKey, c: Tid) ?Ended {
            var last: ?Ended = null;
            var it = self.factsOf(cnt, key);
            while (it.next()) |g| {
                const at = self.facts[g].commit;
                if (at >= c or (last != null and at < last.?.at) or !self.endsAccount(g)) continue;
                const below = self.endsBelow(g);
                last = .{ .at = at, .below = if (last != null and last.?.at == at) @max(last.?.below, below) else below };
            }
            return last;
        }

        /// The number the reports of the fact's own transaction are below that it ended the account
        /// of: a program that cuts a file and writes it (`> file`) can have both in one, and the
        /// data then lands in the next. A cut no report says ended them all.
        fn endsBelow(self: *Self, i: u32) Number {
            const f = &self.facts[i];
            const most = std.math.maxInt(Number);
            if (f.opinion != null) return f.ends_below;
            const h = &f.body.file;
            const key = h.file orelse return most;
            if (!h.is.truncate or h.is.freed) return most;
            var last: ?Number = null;
            var it = self.reportsOf(f.count, key);
            while (it.next()) |j| {
                if (self.tids[j] != f.commit or !inWindow(&self.kept[j], f) or !self.isOf(j, f.count, key)) continue;
                switch (self.kept[j].body) {
                    .setattr => |*sa| if (sa.size == 0) {
                        last = @max(last orelse 0, self.kept[j].n);
                    },
                    .name, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            return last orelse most;
        }

        /// Whether the account of report `j`, a write or a creation, still reaches commit `c`: none
        /// ended it from its transaction on, before `c`. `ended` is the last that ended one.
        fn reaches(self: *const Self, j: u32, c: Tid, ended: ?Ended) bool {
            const tid = self.tids[j];
            if (tid > c and tid - c > 1) return false;
            if (self.kept[j].closed_at < c) return false;
            return if (ended) |e| !e.ends(tid, self.kept[j].n) else true;
        }

        fn endsAccount(self: *Self, i: u32) bool {
            const f = &self.facts[i];
            if (f.opinion != null) return f.ends;
            const h = &f.body.file;
            if (h.is.truncate) return true;
            // A hard link's name removed leaves the file, and the write, in place.
            if (h.op == .unlink) if (h.file) |key| if (self.namesAt(f.count, key, f.commit)) |n| if (n <= 0) return true;
            return h.is.lands and !self.rawOnly(f, h);
        }

        /// How many names the file has once commit `upto` was applied; null when it was there
        /// before anything was seen of it, and its names are not all known.
        fn namesAt(self: *const Self, c: Count, key: FileKey, upto: Tid) ?i32 {
            var whole = false;
            var n: i32 = 0;
            if (self.files.find(c, key)) |x| {
                whole = x.whole;
                n = x.links;
            }
            var it = self.factsOf(c, key);
            while (it.next()) |i| {
                const f = &self.facts[i];
                if (f.commit > upto) continue;
                if (f.body.file.op == .create) whole = true;
                n +|= f.body.file.links();
            }
            return if (whole) n else null;
        }

        /// Whether every block of a `write` or `unowned` fact is covered by raw writes the
        /// kernel reported before its mark that it is the first commit to touch.
        fn rawOnly(self: *const Self, f: *const KeptFact, h: *const HeldFile) bool {
            switch (h.op) {
                .write, .unowned => {},
                .create, .change, .link, .unlink, .rename => return false,
            }
            if (h.range_count == 0 or self.raw_len == 0) return false;
            for (h.blocks()) |b| {
                var pos = self.partition_offset +| (b.start *| types.block_size);
                const end = self.partition_offset +| ((b.start +| b.len) *| types.block_size);
                while (pos < end) {
                    const from = pos;
                    for (self.raws[0..self.raw_len]) |j| {
                        const r = &self.kept[j];
                        if (self.flags[j].gone or !inWindow(r, f) or r.closed_at < f.commit) continue;
                        const w = r.body.blkwrite;
                        // A range past the end of 64 bits ends there: the sum never wraps.
                        if (w.offset <= pos and pos < w.offset +| w.len) pos = w.offset +| w.len;
                    }
                    if (pos == from) return false;
                }
            }
            return true;
        }

        fn touchesBlocks(self: *const Self, h: *const HeldFile, offset: u64, len: u64) bool {
            for (h.blocks()) |b| {
                const lo = self.partition_offset +| (b.start *| types.block_size);
                const hi = self.partition_offset +| ((b.start +| b.len) *| types.block_size);
                if (offset < hi and lo < offset +| len) return true;
            }
            return false;
        }

        fn accountsConnection(self: *Self, f: *const KeptFact, c: *const types.Connection, sum: *Summary) void {
            var it = self.chain(connectionBucket(report_buckets, c.proto, c.flow.dst, c.flow.dport, switch (c.proto) {
                .tcp => c.isn orelse 0,
                .udp => 0,
            }));
            switch (c.proto) {
                .tcp => while (it.next()) |j| {
                    const r = &self.kept[j];
                    if (!inWindow(r, f)) continue;
                    switch (r.body) {
                        .tcp_syn => |*s| if (s.isn == c.isn and s.dst == c.flow.dst and s.dport == c.flow.dport) self.account(sum, j, .all, .all),
                        .name, .setattr, .write, .sync, .blkwrite, .udp_send, .egress, .plain => {},
                    }
                },
                .udp => {
                    var sport = c.flow.sport;
                    while (it.next()) |j| {
                        const r = &self.kept[j];
                        if (!inWindow(r, f) or !self.isPacketOf(j, c)) continue;
                        if (r.body.egress.original_sport) |o| sport = o;
                    }
                    // The socket's latest first send from that port: a port is reused over time.
                    var best: ?u32 = null;
                    it = self.chain(it.bucket);
                    while (it.next()) |j| {
                        const r = &self.kept[j];
                        if (!inWindow(r, f)) continue;
                        switch (r.body) {
                            .udp_send => |*u| if (u.sport == sport and u.dst == c.flow.dst and u.dport == c.flow.dport) {
                                if (best == null or r.n >= self.kept[best.?].n) best = j;
                            },
                            .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .egress, .plain => {},
                        }
                    }
                    if (best) |j| self.account(sum, j, .all, .all);
                },
            }
            if (!sum.any and self.forgotten[f.count].socket) sum.gap = true;
        }

        /// Folds the name and attribute reports of `key` in transaction `tid`, numbered below
        /// `below`, and holds what they come to against what the disk shows of the transaction:
        /// the names it made and removed, and the state it left.
        fn fold(self: *Self, c: Count, key: FileKey, tid: Tid, below: Number) Error!Fold {
            const h = Files.hash(c, key) ^ (@as(u64, tid) *% 0x9e3779b97f4a7c15);
            const memo = &self.folds[@intCast((h >> 32) % self.folds.len)];
            if (memo.round == self.round and memo.count == c and memo.key.eql(key) and memo.tid == tid and memo.below == below) return memo.fold;
            const result = self.foldAnew(c, key, tid, below);
            memo.* = .{ .round = self.round, .count = c, .key = key, .tid = tid, .below = below, .fold = result };
            return result;
        }

        fn foldAnew(self: *Self, c: Count, key: FileKey, tid: Tid, below: Number) Fold {
            var told: Change = .{};
            // Of the names in directories whose blocks the disk source knows.
            var told_seen: Change = .{};
            var made = false;
            var names = false;
            var only_removed = true;
            // The kernel reports a change a program repeats once: the attributes the transaction left
            // can be those of any of its reports, and a write can come after one that is not said.
            const st = self.stateAfter(c, key, tid);
            var wrote = false;
            var attributes = false;
            var mode: enum { unsaid, shown, not_shown } = .unsaid;
            var length: enum { unsaid, shown, not_shown } = .unsaid;
            var first_n: ?Number = null;
            var it = self.reportsOf(c, key);
            while (it.next()) |j| {
                const r = &self.kept[j];
                if (self.tids[j] != tid or r.n >= below or !self.isOf(j, c, key)) continue;
                switch (r.body) {
                    .name => |*nm| {
                        if (first_n == null) first_n = r.n;
                        names = true;
                        told.sum +%= nm.change.sum +% nm.old.sum;
                        if (!self.isBlind(c, nm.parent, tid)) told_seen.sum +%= nm.change.sum;
                        if (!self.isBlind(c, nm.old_parent, tid)) told_seen.sum +%= nm.old.sum;
                        if (creates(nm.op)) made = true;
                        switch (nm.op) {
                            .unlink, .rename_over => {},
                            .create, .tmpfile, .link, .rename => only_removed = false,
                        }
                    },
                    .setattr => |sa| {
                        if (first_n == null) first_n = r.n;
                        attributes = true;
                        if (st) |x| {
                            if (sa.mode) |m| if ((x.mode & 0o7777) == (m & 0o7777)) {
                                mode = .shown;
                            } else if (mode == .unsaid) {
                                mode = .not_shown;
                            };
                            if (sa.size) |n| if (x.size == n) {
                                length = .shown;
                            } else if (length == .unsaid) {
                                length = .not_shown;
                            };
                        }
                    },
                    .write => wrote = true,
                    .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            var shown: Change = .{};
            var seen = false;
            var facts = self.factsOf(c, key);
            while (facts.next()) |i| {
                const f = &self.facts[i];
                if (f.commit != tid) continue;
                if (f.body.file.is.name) seen = true;
                shown.sum +%= f.body.file.change.sum;
            }
            // A kernel gap from the group's first report to the commit's mark may have cut it.
            if (first_n) |lo| {
                if (self.counts.gapIn(c, lo, below)) return .kernel_gap;
            }
            if (made and told.isNone() and shown.isNone()) return .cancelled_out;
            const all = told.eql(shown);
            if (!all and !told_seen.eql(shown)) {
                // The names of a file from before anything was seen are not known: nor is that the
                // disk still shows the one said removed.
                if (only_removed and !seen and self.namesAt(c, key, tid) == null) return .nothing;
                return .mismatch;
            }
            if (attributes and st == null and !names) return .nothing;
            if (mode == .not_shown or (length == .not_shown and !wrote)) return .mismatch;
            return if (all) .matched else .matched_seen;
        }

        /// The file's mode and size once commit `tid` was applied, from its facts of the latest
        /// commit up to it, whatever order they came in.
        fn stateAfter(self: *const Self, c: Count, key: FileKey, tid: Tid) ?files_mod.State {
            var st: ?files_mod.State = null;
            var at: Tid = 0;
            if (self.files.find(c, key)) |x| {
                st = x.state;
                at = x.state_at;
            }
            var it = self.factsOf(c, key);
            while (it.next()) |i| {
                const f = &self.facts[i];
                if (f.commit > tid or (st != null and f.commit < at)) continue;
                switch (f.body.file.op) {
                    .create, .change => {
                        st = .{ .mode = f.body.file.mode, .size = f.body.file.size };
                        at = f.commit;
                    },
                    .write, .unowned, .link, .unlink, .rename => {},
                }
            }
            return st;
        }

        // --- the reports' own opinions ----------------------------------------------------

        fn settle(self: *Self, j: u32, o: ReportOpinion) Error!void {
            if (self.flags[j].settled) return error.AlreadyDecided;
            self.flags[j].settled = true;
            self.said[j] = o;
        }

        /// Gives every report it can its opinion. Only when something it can hang on changed,
        /// and only from the first report still open.
        fn settleReports(self: *Self) Error!void {
            if (!self.unsettled) return;
            self.unsettled = false;
            var ready: [limits.counts]?Tid = @splat(null);
            // Syncs first: they settle the writes reported before them.
            for (self.open_reports..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.flags[j].settled or self.classes[j] != .sync) continue;
                try self.settleSync(j);
            }
            for (self.open_reports..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.flags[j].settled) continue;
                const c = self.kept[j].count;
                const closed = self.finished or c != self.current;
                const opinion: ?ReportOpinion = switch (self.classes[j]) {
                    .plain => .{ .none = .nothing_to_compare },
                    .sync => if (closed) .{ .none = .not_committed } else null,
                    .name, .attribute => blk: {
                        if (ready[c] == null) ready[c] = try self.readyUpTo(c);
                        // Its transaction is still to come.
                        if (!closed and self.tids[j] > ready[c].? and !self.counts.diskGapUpTo(c, self.tids[j])) break :blk null;
                        break :blk try self.settleName(j, ready[c].?, closed);
                    },
                    .write => if (self.flags[j].accounted) .matched else if (closed or planted == .report_settled_at_once) .{ .none = .count_closed } else null,
                    .raw => if (self.flags[j].accounted) .matched else if (closed or self.isSpent(j)) .{ .none = .nothing_to_compare } else null,
                    .connection => if (self.flags[j].accounted) .matched else try self.settleConnection(j, closed),
                };
                if (opinion) |o| try self.settle(j, o);
            }
            while (self.open_reports < self.report_len and self.flags[self.open_reports].settled) self.open_reports += 1;
        }

        /// Whether every fact of the one commit a raw write accounts for is decided.
        fn isSpent(self: *const Self, j: u32) bool {
            return self.kept[j].closed_at <= self.settled[self.kept[j].count];
        }

        fn settleName(self: *Self, j: u32, ready: Tid, closed: bool) Error!?ReportOpinion {
            const r = &self.kept[j];
            const tid = self.tids[j];
            if (self.counts.diskGapUpTo(r.count, tid)) return .{ .none = .disk_gap };
            const info = try self.counts.infoConst(r.count);
            if (tid > info.delivered) return if (closed) .{ .none = .not_committed } else null;
            if (self.forgotten[r.count].left_out) |h| if (tid <= h.hi) return .{ .none = .disk_gap };
            const seen = self.commitSeen(r.count, tid) orelse {
                // Every commit up to it is there, and its own was never said.
                return .{ .none = .nothing_to_compare };
            };
            if (tid > ready) return if (closed) .{ .none = .kernel_gap } else null;
            return switch (try self.fold(r.count, r.body.file().?, tid, seen.mark)) {
                .matched => .matched,
                .matched_seen => if (self.isNameSeen(j)) .matched else .{ .none = .disk_gap },
                .mismatch => if (self.isNameHidden(j)) .{ .none = .disk_gap } else .mismatch,
                .cancelled_out => .{ .none = .cancelled_out },
                .kernel_gap => .{ .none = .kernel_gap },
                .nothing => .{ .none = .nothing_to_compare },
            };
        }

        /// Whether a name the report made or removed is in a directory whose blocks the disk source
        /// forgot.
        fn isNameHidden(self: *const Self, j: u32) bool {
            const r = &self.kept[j];
            return switch (r.body) {
                .name => |*nm| self.isBlind(r.count, nm.parent, self.tids[j]) or self.isBlind(r.count, nm.old_parent, self.tids[j]),
                .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => false,
            };
        }

        /// Whether the disk source could see a name the report made or removed, or it is of none.
        fn isNameSeen(self: *const Self, j: u32) bool {
            const r = &self.kept[j];
            return switch (r.body) {
                .name => |*nm| !self.isBlind(r.count, nm.parent, self.tids[j]) or (!nm.old.isNone() and !self.isBlind(r.count, nm.old_parent, self.tids[j])),
                .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => true,
            };
        }

        /// Whether a report of the file says the name fact `f` shows made or removed; so for a file made
        /// with none shown.
        fn isNameTold(self: *Self, f: *const KeptFact) bool {
            const change = f.body.file.change;
            if (change.isNone()) return true;
            const key = f.body.file.file.?;
            var it = self.reportsOf(f.count, key);
            while (it.next()) |j| {
                if (self.tids[j] != f.commit or !self.isOf(j, f.count, key)) continue;
                switch (self.kept[j].body) {
                    .name => |*nm| {
                        const both: Change = .{ .sum = nm.change.sum +% nm.old.sum };
                        if (nm.change.eql(change) or nm.old.eql(change) or both.eql(change)) return true;
                    },
                    .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            return false;
        }

        /// A sync that returned: once every fact that can account for a write it settles is
        /// decided, matched if the file's content changed since the transaction of the writes it
        /// settles (those before it that no fact accounts for and with no opinion yet), else a
        /// mismatch for it and for each of them.
        fn settleSync(self: *Self, j: u32) Error!void {
            const r = &self.kept[j];
            const key = r.body.sync.file;
            const head = r.body.sync.head;
            const next_tid = self.tids[j];
            if (self.counts.diskGapUpTo(r.count, next_tid)) return self.settle(j, .{ .none = .disk_gap });
            const closed = self.finished or r.count != self.current;
            const info = try self.counts.infoConst(r.count);
            if (info.delivered < next_tid) {
                if (closed) return self.settle(j, .{ .none = .not_committed });
                return;
            }
            // A fact of a commit up to `next_tid`, or one whose mark the sync is not below (the
            // sync cannot bound what it does not see), may still account for a write it
            // settles. A fact delivered from now on has a mark past the sync's.
            for (self.facts[self.decided..self.fact_len]) |*g| {
                if (g.count != r.count or g.commit == 0) continue;
                if (g.commit <= next_tid or g.mark <= r.n) {
                    if (closed) return self.settle(j, .{ .none = .kernel_gap });
                    return;
                }
            }
            var first: ?struct { tid: Tid, content_at: Tid } = null;
            var it = self.reportsOf(r.count, key);
            while (it.next()) |w| {
                if (!self.isOpenWrite(w, r, head)) continue;
                const k = &self.kept[w];
                if (first == null or self.tids[w] < first.?.tid) first = .{ .tid = self.tids[w], .content_at = k.content_at };
            }
            const from = first orelse {
                // Every write it settles is one a fact already accounts for: their data landed,
                // so the sync is matched when it is the first sync of the file after one of them.
                return self.settle(j, if (self.syncCoversAccounted(j)) .matched else .{ .none = .nothing_to_compare });
            };
            var shown = from.content_at <= next_tid;
            var facts = self.factsOf(r.count, key);
            while (facts.next()) |i| {
                const g = &self.facts[i];
                if ((from.tid > g.commit and from.tid - g.commit > 1) or g.commit > next_tid) continue;
                if (g.body.file.is.content and !g.raw_only) shown = true;
            }
            const verdict: ReportOpinion = if (shown) .matched else if (self.notAllSeen(r.count, key, from.tid)) |why| .{ .none = why } else .mismatch;
            try self.settle(j, verdict);
            it = self.reportsOf(r.count, key);
            while (it.next()) |w| {
                if (self.isOpenWrite(w, r, head)) try self.settle(w, verdict);
            }
        }

        /// Why the content of a file could have changed since transaction `from` with no fact that
        /// says so; null when it could not.
        fn notAllSeen(self: *const Self, c: Count, key: FileKey, from: Tid) ?types.Silence {
            if (self.isBlind(c, key.ino, from)) return .disk_gap;
            // What the disk showed of it before is not remembered.
            const forgotten = self.files.forgotten_to;
            if (forgotten > 0 and from <= forgotten +| 1 and self.files.find(c, key) == null) return .nothing_to_compare;
            if (self.forgotten[c].left_out) |h| if (from <= h.hi +| 1) return .disk_gap;
            if (if (self.files.find(c, key)) |x| x.short else self.files.forgotten_short) return .kernel_gap;
            if (self.forgotten[c].file) |f| if (from <= f.tid +| 1) return .kernel_gap;
            return null;
        }

        /// Whether report `w` is a write sync `r` settles: numbered below its head, accounted for
        /// by no fact, and with no opinion yet.
        fn isOpenWrite(self: *const Self, w: u32, r: *const Kept, head: Number) bool {
            return self.classes[w] == .write and !self.kept[w].body.write.may and self.kept[w].n < head and !self.flags[w].accounted and !self.flags[w].settled and
                self.isOf(w, r.count, r.body.sync.file);
        }

        /// Whether sync `j` is the first sync of its file after a write a fact accounts for,
        /// reported below its head.
        fn syncCoversAccounted(self: *Self, j: u32) bool {
            const r = &self.kept[j];
            const key = r.body.sync.file;
            const head = r.body.sync.head;
            var synced: Number = 0;
            var written: Number = 0;
            if (self.files.find(r.count, key)) |x| {
                synced = x.synced_below;
                if (x.accounted_below <= head) written = x.accounted_below;
            }
            var it = self.reportsOf(r.count, key);
            while (it.next()) |k| {
                const x = &self.kept[k];
                if (!self.isOf(k, r.count, key)) continue;
                switch (x.body) {
                    .sync => |y| if (x.n < r.n) {
                        synced = @max(synced, y.head);
                    },
                    .write => if (x.n < head and self.flags[k].accounted) {
                        written = @max(written, x.n +| 1);
                    },
                    .name, .setattr, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            }
            return written > synced;
        }

        /// The socket's reports stay open until the boundary's line. The device's report of a
        /// packet: matched when the boundary saw it; a mismatch when the boundary passed the mark
        /// after the one that drained it without it.
        fn settleConnection(self: *const Self, j: u32, closed: bool) Error!?ReportOpinion {
            const r = &self.kept[j];
            const none: ?ReportOpinion = if (closed) .{ .none = .nothing_to_compare } else null;
            switch (r.body) {
                .egress => {},
                .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .plain => return none,
            }
            // Its line may be one of those let go.
            if (self.forgotten[r.count].connection) return none;
            var past = false;
            for (self.marks[0..self.mark_len]) |m| {
                if (m.count != r.count) continue;
                if (past) return if ((try self.counts.infoConst(r.count)).boundary >= m.boundary) .mismatch else none;
                past = m.drained > r.n;
            }
            return none;
        }

        // --- taking opinions, and letting go ----------------------------------------------

        /// Where the opinions not taken yet start.
        pub fn untaken(self: *const Self) Cursor {
            return .{ .fact = self.taken_facts, .line = self.taken_lines, .report = self.untaken_reports };
        }

        /// The next opinion written and not taken, moving `at` past it: those of facts first, in
        /// the order they were decided, then those of reports, in the order they were given. A
        /// row of facts left out gives one opinion a line.
        pub fn next(self: *const Self, at: *Cursor) ?Said {
            if (at.fact < self.decided) {
                const f = &self.facts[at.fact];
                const said: Said = .{ .fact = .{ .index = f.index + at.line, .line = f.line +| switch (f.body) {
                    .file, .connection => at.line,
                    .left_out => |*l| l.offset(at.line),
                }, .disk = switch (f.body) {
                    .file => true,
                    .connection => false,
                    .left_out => |*l| l.disk,
                }, .opinion = f.opinion.? } };
                at.line += 1;
                if (at.line == f.lines) {
                    at.fact += 1;
                    at.line = 0;
                }
                return said;
            }
            while (at.report < self.report_len) {
                const j = at.report;
                at.report += 1;
                const flags = self.flags[j];
                if (!flags.settled or flags.taken or flags.gone) continue;
                return .{ .report = .{ .index = self.kept[j].index, .count = self.kept[j].count, .n = self.kept[j].n, .line = self.kept[j].line, .opinion = self.said[j] } };
            }
            return null;
        }

        /// The opinions before `at` are where they are kept: they are never given again.
        pub fn took(self: *Self, at: Cursor) void {
            self.taken_facts = at.fact - @intFromBool(planted == .opinion_given_twice and at.fact > 0);
            self.taken_lines = at.line;
            for (self.untaken_reports..at.report) |j| {
                if (self.flags[j].settled) self.flags[j].taken = true;
            }
            while (self.untaken_reports < self.report_len and self.flags[self.untaken_reports].taken) self.untaken_reports += 1;
        }

        /// Lets go of everything settled that no decision to come reads, and makes room when what
        /// is open takes three quarters of the table. For the taker of the opinions, after `took`.
        pub fn letGo(self: *Self) Error!void {
            self.round += 1;
            if (self.commit_len > size.commits / 2) self.dropCommits();
            self.letFactsGo();
            self.letReportsGo();
            if (self.report_live > size.reports / 4 * 3) try self.makeRoom();
            const gone = self.report_len - self.report_live;
            if (gone > 0 and (self.report_live == 0 or gone >= size.reports / 8 or gone > self.report_live)) self.compactReports();
        }

        fn letFactsGo(self: *Self) void {
            if (self.taken_facts == 0) return;
            // Connections stay a while: the device may report a packet of one again.
            var connections: u32 = 0;
            for (self.facts[0..self.taken_facts]) |*f| switch (f.body) {
                .connection => |*k| connections += @intFromBool(f.count == self.current and k.hasKey()),
                .file, .left_out => {},
            };
            const spare = connections -| size.facts / 16;
            var dropped: u32 = 0;
            var to: u32 = 0;
            var noted: ?struct { key: FileKey, commit: Tid, ends: bool, below: Number, content: bool } = null;
            for (0..self.fact_len) |i| {
                const f = &self.facts[i];
                const stays = i >= self.taken_facts or (f.count == self.current and switch (f.body) {
                    .file => f.commit > self.settled[f.count],
                    .connection => |*k| blk: {
                        if (!k.hasKey()) break :blk false;
                        if (dropped == spare) break :blk true;
                        dropped += 1;
                        break :blk false;
                    },
                    .left_out => false,
                });
                if (!stays) {
                    if (f.count == self.current and f.body == .file) if (f.body.file.file) |key| {
                        const content = f.body.file.is.content and !f.raw_only;
                        // The facts of a file in one commit say the same to its reports.
                        const again = if (noted) |x| x.commit == f.commit and x.key.eql(key) and (!f.ends or (x.ends and x.below >= f.ends_below)) and (x.content or !content) else false;
                        self.noteFact(f, key, content, !again);
                        if (!again) noted = .{ .key = key, .commit = f.commit, .ends = f.ends, .below = f.ends_below, .content = content };
                    };
                    continue;
                }
                if (to != i) self.facts[to] = f.*;
                to += 1;
            }
            self.answered = null;
            const n = self.fact_len - to;
            if (n == 0) return;
            if (dropped > 0) self.forgotten[self.current].connection = true;
            self.fact_len = to;
            self.decided -= n;
            self.taken_facts -= n;
            @memset(&self.fact_heads, nil);
            @memset(&self.fact_tails, nil);
            for (0..to) |i| self.linkFact(@intCast(i));
        }

        /// What a fact let go leaves for the decisions to come: to each open report of its file,
        /// that its account ended or its content changed; to the file, its names and its state.
        /// `to_reports` is false when a fact said the same to them already.
        fn noteFact(self: *Self, f: *const KeptFact, key: FileKey, content: bool, to_reports: bool) void {
            const h = &f.body.file;
            const c = f.commit;
            var it = self.reportsOf(f.count, key);
            while (if (to_reports) it.next() else null) |j| {
                if (!self.isOf(j, f.count, key)) continue;
                const r = &self.kept[j];
                const tid = self.tids[j];
                switch (self.classes[j]) {
                    .name, .write => {
                        if (f.ends and (Ended{ .at = c, .below = f.ends_below }).ends(tid, r.n)) {
                            r.closed_at = @min(r.closed_at, c);
                            self.flags[j].ended = true;
                        }
                        if (content and tid <= c +| 1) r.content_at = @min(r.content_at, c);
                    },
                    .plain, .attribute, .sync, .raw, .connection => {},
                }
            }
            const x = self.files.get(f.count, key);
            if (h.op == .create) x.whole = true;
            x.links +|= h.links();
            if (h.op == .unlink and (x.removed == null or c >= x.removed_at)) {
                x.removed_at = c;
                x.removed = f.opinion;
            }
            switch (h.op) {
                .create, .change => if (c >= x.state_at) {
                    x.state = .{ .mode = h.mode, .size = h.size };
                    x.state_at = c;
                },
                .write, .unowned, .link, .unlink, .rename => {},
            }
            if (f.ends) {
                x.ended_at = @max(x.ended_at, c);
                x.waiting = false;
            }
            if (content) x.content_at = @max(x.content_at, c);
        }

        fn letReportsGo(self: *Self) void {
            const latest = self.lastTimed(self.settled[self.current]);
            // A matched write waits for its data for up to a minute, and there can be tens of
            // thousands: those whose account no fact ended are looked at once a second.
            const second = if (latest) |t| t / std.time.ns_per_s else self.settled[self.current];
            const all = second != self.looked_at;
            self.looked_at = second;
            for (0..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                const flags = self.flags[j];
                if (!flags.settled or !flags.taken or flags.gone) continue;
                const r = &self.kept[j];
                if (r.count == self.current and !self.finished and !flags.leaving) {
                    const s = self.settled[r.count];
                    const tid = self.tids[j];
                    switch (self.classes[j]) {
                        .plain => {},
                        .attribute => if (tid > s) continue,
                        .name => {
                            if (tid > s) continue;
                            if (creates(r.body.name.op) and s -| tid < create_window and r.closed_at > s) continue;
                        },
                        .write => {
                            if (tid > s) continue;
                            const over = flags.ended or (all and self.isOver(j));
                            if (!over and !(all and self.isBlind(r.count, r.body.write.file.ino, tid) and self.isExpired(j, s, latest))) continue;
                            if (self.hasOpenSync(j)) continue;
                            // Its data may still come, once the disk source knows the file again.
                            if (!over) self.files.get(r.count, r.body.write.file).waiting = true;
                            if (flags.accounted) {
                                const x = self.files.get(r.count, r.body.write.file);
                                x.accounted_below = @max(x.accounted_below, r.n +| 1);
                            }
                        },
                        .sync => {
                            if (self.settlesKept(j)) continue;
                            const x = self.files.get(r.count, r.body.sync.file);
                            x.synced_below = @max(x.synced_below, r.body.sync.head);
                        },
                        .raw => if (r.closed_at > s) continue,
                        // A second line of the same connection finds its socket again.
                        .connection => continue,
                    }
                }
                self.leave(j);
            }
            var raws: u32 = 0;
            for (self.raws[0..self.raw_len]) |j| {
                if (self.flags[j].gone) continue;
                self.raws[raws] = j;
                raws += 1;
            }
            self.raw_len = raws;
        }

        /// Whether no fact to come can be write `j`'s: its data landed, or its file was cut or
        /// removed, or the transaction a sync of it made commit is settled.
        fn isOver(self: *Self, j: u32) bool {
            const s = self.settled[self.kept[j].count];
            if (self.kept[j].closed_at <= s) return true;
            const reach = self.syncReach(j, std.math.maxInt(Number)) orelse return false;
            return reach <= s;
        }

        fn hasOpenSync(self: *Self, j: u32) bool {
            const w = &self.kept[j];
            return self.syncsOf(w.count, w.body.write.file, std.math.maxInt(Number)).open;
        }

        /// Whether a write sync `j` bounds is still kept.
        fn settlesKept(self: *Self, j: u32) bool {
            const s = &self.kept[j];
            var it = self.reportsOf(s.count, s.body.sync.file);
            while (it.next()) |k| {
                if (self.classes[k] == .write and self.kept[k].n < s.body.sync.head and self.isOf(k, s.count, s.body.sync.file)) return true;
            }
            return false;
        }

        /// Lets go of the commits settled, their time left with each write of theirs still open.
        fn dropCommits(self: *Self) void {
            var from: u32 = 0;
            while (from < self.commit_len) : (from += 1) {
                const s = &self.commits[from];
                if (s.count == self.current and (s.commit > self.settled[s.count] or s.mark == unmarked)) break;
            }
            if (from == 0) return;
            for (0..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.classes[j] != .write or self.flags[j].gone) continue;
                const r = &self.kept[j];
                if (r.body.write.time == null) r.body.write.time = self.timeOf(r.count, self.tids[j]);
            }
            std.mem.copyForwards(CommitSeen, self.commits[0 .. self.commit_len - from], self.commits[from..self.commit_len]);
            self.commit_len -= from;
        }

        /// The time of the last commit up to `s` whose time is known.
        fn lastTimed(self: *const Self, s: Tid) ?u64 {
            var at = self.commitPlace(self.current, s +| 1);
            while (at > 0) {
                at -= 1;
                const x = self.commits[at];
                if (x.count != self.current) return null;
                if (x.time) |t| return t;
            }
            return null;
        }

        /// Whether the data of write `j` can land in no commit after `s`, the last settled, at
        /// `latest`, but for a sync to come: its minute is over, or, with no times, its commits are.
        fn isExpired(self: *const Self, j: u32, s: Tid, latest: ?u64) bool {
            if (self.tids[j] > s) return false;
            const w = &self.kept[j];
            const written = w.body.write.time orelse self.timeOf(w.count, self.tids[j]);
            const now = latest orelse return written == null and s - self.tids[j] > write_commits;
            return now -| (written orelse return false) > write_window_ns;
        }

        /// Lets reports go until at most five eighths of the table is open, those that lose least
        /// first: the opinion of each is that it has none.
        fn makeRoom(self: *Self) Error!void {
            const want = size.reports / 8 * 5;
            const s = self.settled[self.current];
            const latest = self.lastTimed(s);
            // Sockets whose connection's line came, then writes past their minute: a landing a sync
            // brings after that is a gap from now on.
            for (0..self.report_len) |jj| {
                if (self.report_live <= want) return;
                const j: u32 = @intCast(jj);
                const flags = self.flags[j];
                if (flags.gone or self.classes[j] != .connection or !flags.taken) continue;
                self.forgotten[self.kept[j].count].socket = true;
                self.leave(j);
            }
            for (0..self.report_len) |jj| {
                if (self.report_live <= want) return;
                const j: u32 = @intCast(jj);
                const flags = self.flags[j];
                if (flags.gone or self.classes[j] != .write or !flags.taken or !self.isExpired(j, s, latest)) continue;
                self.files.get(self.kept[j].count, self.kept[j].body.write.file).waiting = true;
                self.leave(j);
            }
            var open: u32 = 0;
            for (0..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.flags[j].gone or self.flags[j].settled) continue;
                if (self.report_live - open <= want) return;
                if (self.classes[j] != .write or self.tids[j] > s) continue;
                const r = &self.kept[j];
                const left = self.namesAt(r.count, r.body.write.file, s);
                const over = self.isOver(j) or (left != null and left.? <= 0) or self.isExpired(j, s, latest);
                if (!over) continue;
                const x = self.files.get(r.count, r.body.write.file);
                x.waiting = true;
                x.short = true;
                try self.settle(j, .{ .none = .nothing_to_compare });
                self.flags[j].leaving = true;
                open += 1;
            }
            // Then the oldest: what they could have accounted for is a gap from now on.
            for (0..self.report_len) |jj| {
                if (self.report_live - open <= want) return;
                const j: u32 = @intCast(jj);
                if (self.flags[j].gone or self.flags[j].settled) continue;
                const r = &self.kept[j];
                const tid = self.tids[j];
                switch (self.classes[j]) {
                    .plain => {},
                    .sync => {
                        const x = self.files.get(r.count, r.body.sync.file);
                        x.unsynced_below = @max(x.unsynced_below, r.n +| 1);
                    },
                    .name, .attribute, .write => {
                        const time = (if (self.classes[j] == .write) r.body.write.time else null) orelse self.timeOf(r.count, tid);
                        self.forgotten[r.count].noteFile(tid, time);
                        if (self.classes[j] == .write) self.files.get(r.count, r.body.write.file).short = true;
                    },
                    .raw => try self.counts.lost(r.count, .act, r.n, 1),
                    .connection => self.forgotten[r.count].socket = true,
                }
                try self.settle(j, .{ .none = .kernel_gap });
                self.flags[j].leaving = true;
                open += 1;
            }
        }
    };
}
