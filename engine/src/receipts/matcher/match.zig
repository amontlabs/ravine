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
//!   any run's. A gap outside it reaches nothing, but for a fact no report accounts for that can show
//!   an act of before the moment: data lands up to a write's minute after it, and a UDP socket reports
//!   its first send alone. A gap of the lifecycle ring before a report makes what the report's process
//!   is unknown: a fork or a `ptrace` attach may be lost.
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
//! - A restore or a fork leaves the reports from before its checkpoint in the count they were made in,
//!   and a checkpoint keeps none of them, since it can be gone back to long after they were let go: it keeps
//!   which inodes those of the last minutes named (`past.zig`). An act of just before it can still land in
//!   the new count: its transaction was under way, its data waited in memory, its packet goes out again.
//!   Where one could be what no report of the new count accounts for, the fact is a gap and not a hidden
//!   act (`couldBeOlder`). So is content that can hold some of before the checkpoint beside what a report of
//!   the new count says (`holdsOlder`). A name, a mode, a time or a cut is that of whoever set it last, and
//!   stays its run's.
//! - A change of the time of access alone, or of a block of the filesystem's own, names nothing a
//!   report could be held against (`no_key`).
//! - A write report accounts for its file's changes of time, size or blocks in its own
//!   transaction, for its changes of time or size alone in the one before, and for the file's
//!   content up to the first commit, from its transaction on, that lands the file's data and is
//!   not wholly a raw write: within `write_window_ns` of its transaction's commit, or up to the
//!   transaction a sync of the file after it made commit, and never past it. A truncate to zero,
//!   or an unlink of the file's last name, ends that account. A write of the next transaction,
//!   reported by then, can have landed in place while the one before was being committed: a gap,
//!   unless what lands is said to be the same run's without it.
//! - Linux writes a file back in parts, and a commit can fall between two. What lands within a
//!   write's reach after the commit that ended its account, that no report accounts for, is a gap:
//!   it can be the rest of it. The making of a file stands for a write there too. Of what was
//!   written before a cut, or before the last name was removed, nothing is left to land.
//! - A size set to another length than nothing accounts for one block of data written in place in
//!   its transaction: the kernel zeroes the rest of the block the file ends in from now on, or the
//!   one it ended in before it grew, and writes it before the transaction commits.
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
//!
//! No fact, sync or name walks all the reports or facts of its file: `lists.zig` puts those of a
//! file in order at the first question of a round, and each is then answered by a search.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");
const procs_mod = @import("procs.zig");
const files_mod = @import("files.zig");
const lists_mod = @import("lists.zig");
const past_mod = @import("past.zig");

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
const Author = procs_mod.Author;
const Change = files_mod.Change;
const List = lists_mod.List;
const Ended = files_mod.Ended;
const Fold = lists_mod.Fold;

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
/// How long after its first packet a TCP socket sends it again: 67 s for the last of Linux's six times
/// (`tcp_syn_retries`), and a little more.
pub const packet_window_ns: u64 = 70 * std.time.ns_per_s;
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
    /// The inode of a file made and removed within one transaction is taken for one whose removal was
    /// let go.
    slot_is_a_gap,
    /// An inode freed is its last remover's, whatever names of it are left or could be.
    names_left_ignored,
    /// With no place left for the runs of a file's writes, the question is refused.
    full_table_stops,
    /// What was reported before the checkpoint a count starts from is taken for never reported.
    older_is_hidden,
    /// Content that can hold some of before the checkpoint a count starts from is of who wrote it since.
    older_is_the_next_ones,
    /// A report lost before a checkpoint is of no fact after it.
    loss_ends_at_checkpoint,
    /// Data that lands while the transaction before that of its write is being committed is of nobody.
    ahead_is_hidden,
    /// What lands of a file after the first part did is of nobody.
    rest_is_hidden,
    /// The block a file is cut in, whose rest the kernel zeroes, is of nobody.
    zeroed_is_hidden,
    /// Data written in place is dated by the commit it is counted with.
    landing_waits_for_commit,
};

pub const Size = types.Size;

/// What the helper saw at one time: how far the ring was drained and the boundary's number.
pub const Mark = struct { count: Count, drained: Number, boundary: u64 };

const is_test = @import("builtin").is_test;
const nil: u32 = std.math.maxInt(u32);
const never: Tid = std.math.maxInt(Tid);
/// The mark of a commit whose facts were not given to the matcher's rules yet.
const unmarked: Number = std.math.maxInt(Number);

/// A commit the disk source delivered, with the helper's mark and its time, on a clock that never
/// goes back, when the helper read one. `landed` is when the first of the data written in place that is
/// counted with it landed: no transaction has to run for that, so the commit can come any time later.
const CommitSeen = struct { count: Count, commit: Tid, mark: Number, time: ?u64, landed: ?u64 = null };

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

    fn covers(a: Parts, b: Parts) bool {
        return b.less(a).isNone();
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

/// How many names a file has.
const Left = union(enum) {
    known: i32,
    /// It was there before anything was seen of it.
    before: void,
    /// One can stand, or have been removed, in a directory whose names the disk source did not see.
    unseen: void,

    fn isNone(self: Left) bool {
        return switch (self) {
            .known => |n| n <= 0,
            .before, .unseen => false,
        };
    }
};

/// What of a fact of a file the rules read.
const HeldFile = struct {
    file: ?FileKey,
    /// The directory a name was made in.
    made_in: u64,
    change: Change,
    size: u64,
    mode: u16,
    /// How many names the inode has, when the fact says it.
    links: ?u16,
    op: types.FileOp,
    parts: Parts,
    is: packed struct(u16) {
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
        /// Its inode was freed, and was not this file's before the transaction either.
        unused: bool,
        /// Its blocks may be a file's.
        unsure: bool,
        _pad: u6 = 0,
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
            .made_in = switch (f.op) {
                .create, .link, .rename => if (f.entry) |*e| e.parent else 0,
                .change, .write, .unowned, .unlink => 0,
            },
            .change = change,
            .size = f.size,
            .mode = f.mode,
            .links = f.links,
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
                .unused = f.op == .change and f.beside.unused,
                .unsure = f.op == .unowned and f.beside.unsure,
            },
            .range_count = f.range_count,
            .ranges = f.ranges,
        };
    }

    fn blocks(self: *const HeldFile) []const types.Blocks {
        return self.ranges[0..self.range_count];
    }

    /// Whether it shows a file made with no name: `O_TMPFILE`, or one whose name was removed within its
    /// transaction while a program held it open.
    fn isUnnamed(self: *const HeldFile) bool {
        return self.op == .create and self.change.isNone();
    }

    /// Counts what the fact of commit `commit` did to the file's names.
    fn count(self: *const HeldFile, names: *files_mod.Names, commit: Tid) void {
        if (self.is.name) names.freed_at = 0;
        if (self.is.freed and names.freed_at == 0) names.freed_at = commit;
        switch (self.op) {
            .create => {
                names.whole = true;
                names.made_at = commit;
                if (!self.change.isNone()) names.make(self.made_in, commit);
            },
            .link => names.make(self.made_in, commit),
            .unlink => names.remove(),
            .rename => {
                names.count -|= 1;
                names.make(self.made_in, commit);
            },
            .change, .write, .unowned => {},
        }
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
    /// It was given with no commit.
    in_place: bool = false,
    next: u32 = nil,
    opinion: ?FactOpinion = null,
    /// It has its opinion before its turn: a fact given before it asked for it.
    early: bool = false,
    /// Its blocks are wholly raw writes, and it ended the open account of its file's writes: both
    /// known once it is decided.
    raw_only: bool = false,
    ends: bool = false,
    /// A raw write that touches its blocks may have been spent before, on a fact left out.
    raw_unsure: bool = false,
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
    /// No row is left after it for its source: every fact of the source from the first on is left out
    /// in it, until it is said.
    last: bool = false,
    /// A bit of `kept` is for as many places as this power of two: one, but in a last row that ran past
    /// its places. Of those places together, one dropped line beside a line kept is then said too.
    shift: u6 = 0,
    /// How far past the first place the last line is.
    reach: u64 = 0,
    kept: [words]u64 = @splat(0),

    const words = 14;
    const places = 64 * words;

    /// The line `far` past the first one is of a fact left out. Not less far than one before it.
    fn add(self: *Row, far: u64) void {
        while (far >> self.shift >= places) {
            var half: [words]u64 = @splat(0);
            for (0..places) |i| {
                if (self.kept[i / 64] >> @intCast(i % 64) & 1 != 0) half[i / 128] |= @as(u64, 1) << @intCast(i / 2 % 64);
            }
            self.kept = half;
            self.shift += 1;
        }
        const at = far >> self.shift;
        self.kept[@intCast(at / 64)] |= @as(u64, 1) << @intCast(at % 64);
        self.reach = @max(self.reach, far);
    }

    /// How many lines the row says.
    fn lines(self: *const Row) u32 {
        var bits: u64 = 0;
        for (self.kept) |word| bits += @popCount(word);
        // Those of the last bit end at the last line.
        const n = ((bits - 1) << self.shift) + (self.reach - (self.reach >> self.shift << self.shift)) + 1;
        return @intCast(@min(n, std.math.maxInt(u32)));
    }

    /// How far past the first place the line `nth` of the row is.
    fn offset(self: *const Row, nth: u32) u64 {
        var left = nth >> @intCast(@min(self.shift, 31));
        for (self.kept, 0..) |word, i| {
            const n = @popCount(word);
            if (left >= n) {
                left -= n;
                continue;
            }
            var w = word;
            for (0..left) |_| w &= w - 1;
            return ((i * 64 + @ctz(w)) << self.shift) + (nth & ((@as(u64, 1) << self.shift) - 1));
        }
        return self.reach;
    }
};

/// A row, until its commit is applied.
const Skip = struct { line: u64, closed: bool, row: Row };

/// What of a count the matcher let go of for want of room, that a fact to come could have been
/// matched with, or the disk source of its own.
const Forgotten = struct {
    /// The transactions of the reports of files let go, the first and the last, and the last's time.
    file: ?struct { lo: Tid, tid: Tid, time: ?u64 } = null,
    /// By protocol, the numbers of the reports of sockets let go whose connection's line did not come
    /// or can come again, the first and the last: a connection with none may be of one of them.
    sockets: [2]?struct { lo: Number, hi: Number } = @splat(null),
    /// The numbers of the raw writes there was no room for, the first and the last: data that landed in
    /// the window of one can have been its.
    raws: ?struct { lo: Number, hi: Number } = null,
    /// The last commit whose data was put down to a raw write that a fact left out may have spent before: it
    /// can have been written to the file as any other. 0 for none.
    raw_unsure: Tid = 0,
    /// A connection was let go: a packet the device reports may be one of it.
    connection: bool = false,
    /// The disk source forgot which blocks a file holds.
    blocks: bool = false,
    /// There was no room for something of the count, whatever it was.
    room: bool = false,
    /// The commits a fact was left out of, the first not settled and the last, and the mark of the last
    /// once it has one.
    left_out: ?struct { lo: Tid, hi: Tid, mark: Number = unmarked } = null,

    fn noteSocket(self: *Forgotten, proto: types.Proto, n: Number) void {
        const x = &self.sockets[@backingInt(proto)];
        x.* = if (x.*) |s| .{ .lo = @min(s.lo, n), .hi = @max(s.hi, n) } else .{ .lo = n, .hi = n };
    }

    fn noteRaw(self: *Forgotten, n: Number) void {
        self.raws = if (self.raws) |r| .{ .lo = @min(r.lo, n), .hi = @max(r.hi, n) } else .{ .lo = n, .hi = n };
    }

    fn noteFile(self: *Forgotten, tid: Tid, time: ?u64) void {
        if (self.file) |*f| {
            f.lo = @min(f.lo, tid);
            if (tid < f.tid) return;
            f.tid = tid;
            f.time = time;
        } else self.file = .{ .lo = tid, .tid = tid, .time = time };
    }
};

/// What the reports that account for one fact say, however many there are.
const Summary = struct {
    /// What of the fact no report accounts for yet.
    needs: Parts = .{ .rest = true },
    any: bool = false,
    run: ?RunId = null,
    several: bool = false,
    touched: bool = false,
    /// Why the first report that accounts for it has no run, and its number.
    reason: ?Reason = null,
    reason_n: Number = std.math.maxInt(Number),
    /// A report says the name the fact shows.
    told: bool = true,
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
            .none => |why| if (self.reason == null or n < self.reason_n) {
                self.reason = why;
                self.reason_n = n;
            },
        }
    }

    /// The reports `other` was made of, each for all it says, account for `covers` here too.
    fn addAll(self: *Summary, other: *const Summary, covers: Parts) void {
        if (!other.any) return;
        self.needs = self.needs.less(covers);
        self.any = true;
        self.gap = self.gap or other.gap;
        self.touched = self.touched or other.touched;
        self.several = self.several or other.several or (self.run != null and other.run != null and self.run.? != other.run.?);
        if (self.run == null) self.run = other.run;
        if (other.reason != null and (self.reason == null or other.reason_n < self.reason_n)) {
            self.reason = other.reason;
            self.reason_n = other.reason_n;
        }
        self.lowest = @min(self.lowest, other.lowest);
    }

    /// What a part of the reports say, `other`, whose needs are what those of `self` left.
    fn merge(self: *Summary, other: *const Summary) void {
        self.needs = other.needs;
        self.any = self.any or other.any;
        self.gap = self.gap or other.gap;
        self.touched = self.touched or other.touched;
        self.several = self.several or other.several or (self.run != null and other.run != null and self.run.? != other.run.?);
        if (self.run == null) self.run = other.run;
        if (self.reason == null) self.reason = other.reason;
        self.lowest = @min(self.lowest, other.lowest);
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

/// What accounts for a fact decided this round: another of the same file and commit that says the
/// same has the same answer. It stands with the file's lists.
const Answered = struct {
    says: Says,
    sum: Summary,

    /// All that an answer hangs on beside the file and the commit.
    const Says = struct { mark: Number, op: types.FileOp, parts: u8, is: u16, raw_only: bool, needs: u8, any: bool, gap: bool, told: bool, nameless: bool, in_place: bool };
};

/// What writes of one file that lie together, in the order of their transactions, have in common: a
/// fact takes them, or leaves them, all at once.
const Run = struct {
    /// What they say as those that account for a fact.
    sum: Summary = .{},
    n_lo: Number = std.math.maxInt(Number),
    n_hi: Number = 0,
    closed_lo: Tid = never,
    closed_hi: Tid = 0,
    /// The times of their transactions, and whether one has one and one has none.
    time_lo: u64 = std.math.maxInt(u64),
    time_hi: u64 = 0,
    timed: bool = false,
    untimed: bool = false,
    /// Each was said to account for a fact.
    accounted: bool = false,

    fn of(a: Run, b: Run) Run {
        var x = a;
        x.sum.addAll(&b.sum, .{});
        x.n_lo = @min(a.n_lo, b.n_lo);
        x.n_hi = @max(a.n_hi, b.n_hi);
        x.closed_lo = @min(a.closed_lo, b.closed_lo);
        x.closed_hi = @max(a.closed_hi, b.closed_hi);
        x.time_lo = @min(a.time_lo, b.time_lo);
        x.time_hi = @max(a.time_hi, b.time_hi);
        x.timed = a.timed or b.timed;
        x.untimed = a.untimed or b.untimed;
        return x;
    }
};

/// What the facts not decided yet hold a sync back by.
const OpenFacts = struct { round: u64 = 0, count: Count = 0, commit: u64 = std.math.maxInt(u64), mark: Number = std.math.maxInt(Number) };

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
        const Counts = counts_mod.CountsSized(size);
        const Procs = procs_mod.ProcsSized(size);
        const Files = files_mod.FilesSized(size);
        const Lists = lists_mod.Lists(size, Answered, Run);

        /// The device of the filesystem the disk source reads.
        root_dev: u32,
        /// The byte offset of the root partition on the disk, for raw writes.
        partition_offset: u64,
        counts: Counts,
        procs: Procs,
        files: Files,
        hasher: files_mod.Hasher,

        // Reports, in the order they were given. The parts read over the whole table lie apart.
        kept: [size.reports]Kept,
        flags: [size.reports]Flags,
        classes: [size.reports]Class,
        /// The transaction a name, an attribute or a write names; the one a sync waits for.
        tids: [size.reports]Tid,
        said: [size.reports]ReportOpinion,
        report_len: u32,
        report_next: u64,
        /// Reports neither gone nor free, and how many of them are syncs.
        report_live: u32,
        sync_live: u32,
        /// The first report whose own opinion may still be open, and the first not taken.
        open_reports: u32,
        untaken_reports: u32,
        report_heads: [report_buckets]u32,
        report_tails: [report_buckets]u32,
        dir_heads: [dir_buckets]u32,
        /// The raw writes no settled commit has touched the blocks of, in the order of their
        /// offsets, and how far those up to each reach.
        raws: [size.raws]u32,
        raw_ends: [size.raws]u64,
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
        /// The last row of the boundary's, and of the disk's, is among them.
        past_rows: [2]bool,
        /// Data written in place was left out, with no line in the record: the next commit misses it.
        skipped_loose: bool,
        /// The line of the last fact kept, of the boundary's lines and of the disk's.
        last_line: [2]u64,

        commits: [size.commits]CommitSeen,
        commit_len: u32,
        marks: [size.marks]Mark,
        mark_len: u32,

        /// By count, the settled commit: every fact and every name of a commit up to it has its
        /// opinion, and no fact of one is still to come.
        settled: [size.counts]Tid,
        forgotten: [size.counts]Forgotten,
        /// The files whose blocks the disk source forgot in this count, once it forgot one.
        blind: files_mod.BlindSized(size),
        /// The author of the report with the highest number, for the fault `smear_onto_latest_run`.
        latest: ?struct { count: Count, n: Number, author: Author },
        /// The second of the commits' time, or the commit, at which every write kept was last looked
        /// at.
        looked_at: u64,
        lists: Lists,
        open_facts: OpenFacts,
        /// The reports and facts looked at one by one, for the tests that hold the work to it.
        steps: if (is_test) u64 else void,
        round: u64,
        /// Something a report's opinion can hang on changed since reports were last settled.
        unsettled: bool,
        current: Count,
        /// The latest time given in it: the comparer gives a commit back after later ones.
        clock: ?u64,
        /// When the first data written in place since the last commit landed.
        landed_at: ?u64,
        /// What was reported in it lately, and what was before the checkpoint it starts from.
        recent: past_mod.Recent,
        past: past_mod.Past,
        /// The computer stopped for good: what is still open gets no opinion.
        finished: bool,

        /// Sets up a matcher in place, with the boot's count open. Field by field: the matcher
        /// takes megabytes, and a literal of the whole would be built on the stack first in a
        /// debug build. The tables keep their bytes undefined; their lengths say what is held, and
        /// a table takes memory only as far as it was ever filled. `secret` is drawn anew for each
        /// matcher: it is what no guest can know of where its tables put a key.
        pub fn init(self: *Self, root_dev: u32, partition_offset: u64, secret: u128) Error!void {
            // A field added to any of these is set here too, or this stops compiling.
            comptime std.debug.assert(@typeInfo(Self).@"struct".field_names.len == 58);
            comptime std.debug.assert(@typeInfo(Counts).@"struct".field_names.len == 8);
            // A last row for each source.
            comptime std.debug.assert(size.skips >= 2);
            self.root_dev = root_dev;
            self.partition_offset = partition_offset;
            self.counts.len = 0;
            self.counts.gap_len = 0;
            self.counts.moment_len = 0;
            self.procs.init();
            self.hasher = .of(secret);
            self.files.init(self.hasher);
            self.report_len = 0;
            self.report_next = 0;
            self.report_live = 0;
            self.sync_live = 0;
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
            self.past_rows = @splat(false);
            self.skipped_loose = false;
            self.last_line = @splat(0);
            self.commit_len = 0;
            self.mark_len = 0;
            @memset(&self.settled, 0);
            @memset(&self.forgotten, .{});
            self.latest = null;
            self.lists.init(self.hasher);
            self.open_facts = .{};
            self.steps = if (is_test) 0 else {};
            self.looked_at = 0;
            self.round = 1;
            self.unsettled = false;
            self.current = 0;
            self.finished = false;
            self.clock = null;
            self.landed_at = null;
            self.recent.begin(null, 0);
            self.past.clear();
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

        /// Whether everything of count `c` had its room: none was refused, left out or let go for
        /// want of it.
        pub fn hadRoom(self: *const Self, c: Count) bool {
            const info = &self.counts.infos[c];
            return !self.forgotten[c].room and !info.gaps_joined and !info.moments_gone and !self.files.forgotten[c].replaced;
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

        fn fileBucket(self: *const Self, c: Count, key: FileKey) usize {
            // The low bits choose a row of `Files`: these are others.
            return @intCast((self.hasher.file(c, key) >> 24) & (report_buckets - 1));
        }

        fn connectionBucket(self: *const Self, comptime n: usize, proto: types.Proto, dst: u128, dport: u16, isn: u32) usize {
            return @intCast((self.hasher.connection(proto, dst, dport, isn) >> 8) & (n - 1));
        }

        fn dirBucket(self: *const Self, dir: u64, tid: Tid) usize {
            return @intCast(self.hasher.names(dir, tid) & (dir_buckets - 1));
        }

        fn bucketOf(self: *const Self, r: *const Kept) ?usize {
            return switch (r.body) {
                .name, .setattr, .write, .sync => self.fileBucket(r.count, r.body.file().?),
                .tcp_syn => |*s| self.connectionBucket(report_buckets, .tcp, s.dst, s.dport, s.isn),
                .udp_send => |*s| self.connectionBucket(report_buckets, .udp, s.dst, s.dport, 0),
                .egress => |*e| self.connectionBucket(report_buckets, e.proto, e.dst, e.dport, switch (e.proto) {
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
            if (self.bucketOf(r)) |b| {
                if (self.report_tails[b] == nil) self.report_heads[b] = j else self.kept[self.report_tails[b]].next = j;
                self.report_tails[b] = j;
            }
            switch (r.body) {
                .name => |*nm| {
                    for ([_]u64{ nm.parent, nm.old_parent }, 0..) |dir, which| {
                        if (which == 1 and dir == nm.parent) break;
                        const b = self.dirBucket(dir, self.tids[j]);
                        r.next_dir[which] = self.dir_heads[b];
                        self.dir_heads[b] = j * 2 + @as(u32, @intCast(which));
                    }
                },
                .blkwrite => |*b| {
                    var at = self.raw_len;
                    while (at > 0 and self.kept[self.raws[at - 1]].body.blkwrite.offset > b.offset) at -= 1;
                    std.mem.copyBackwards(u32, self.raws[at + 1 .. self.raw_len + 1], self.raws[at..self.raw_len]);
                    self.raws[at] = j;
                    self.raw_len += 1;
                    self.reachOfRaws(at);
                },
                .setattr, .write, .sync, .tcp_syn, .udp_send, .egress, .plain => {},
            }
        }

        /// Says how far the raw writes up to each reach, from place `from` on.
        fn reachOfRaws(self: *Self, from: u32) void {
            for (from..self.raw_len) |i| {
                const b = self.kept[self.raws[i]].body.blkwrite;
                const end = b.offset +| b.len;
                self.raw_ends[i] = if (i == 0) end else @max(end, self.raw_ends[i - 1]);
            }
        }

        /// The raw writes that touch the blocks of a fact, the last first.
        const RawsOf = struct {
            m: *const Self,
            h: *const HeldFile,
            range: u32 = 0,
            at: ?u32 = null,

            fn next(it: *RawsOf) ?u32 {
                while (it.range < it.h.range_count) {
                    const b = it.h.ranges[it.range];
                    const lo = it.m.partition_offset +| (b.start *| types.block_size);
                    const hi = it.m.partition_offset +| ((b.start +| b.len) *| types.block_size);
                    var at = it.at orelse @as(u32, @intCast(std.sort.partitionPoint(u32, it.m.raws[0..it.m.raw_len], At{ .m = it.m, .offset = hi }, At.before)));
                    while (at > 0 and it.m.raw_ends[at - 1] > lo) {
                        at -= 1;
                        const j = it.m.raws[at];
                        const w = it.m.kept[j].body.blkwrite;
                        if (w.offset +| w.len <= lo or it.m.flags[j].gone or it.isBefore(w.offset, w.len)) continue;
                        it.at = at;
                        return j;
                    }
                    it.at = null;
                    it.range += 1;
                }
                return null;
            }

            /// Whether a range before this one touches it too: it was given then.
            fn isBefore(it: *const RawsOf, offset: u64, len: u64) bool {
                for (it.h.ranges[0..it.range]) |b| {
                    const lo = it.m.partition_offset +| (b.start *| types.block_size);
                    const hi = it.m.partition_offset +| ((b.start +| b.len) *| types.block_size);
                    if (offset < hi and lo < offset +| len) return true;
                }
                return false;
            }

            const At = struct {
                m: *const Self,
                offset: u64,

                fn before(a: At, j: u32) bool {
                    return a.m.kept[j].body.blkwrite.offset < a.offset;
                }
            };
        };

        fn rawsOf(self: *const Self, h: *const HeldFile) RawsOf {
            return .{ .m = self, .h = h };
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
            return self.chain(self.fileBucket(c, key));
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
            // The reports moved.
            self.lists.begin();
        }

        fn leave(self: *Self, j: u32) void {
            const r = &self.kept[j];
            if (r.count == self.current and !self.finished) if (self.lastWrite(j)) |w| {
                const x = &self.files.get(r.count, r.body.file().?).last_write;
                if (x.* == null or x.*.?.isBefore(w.tid, w.n)) x.* = w;
            };
            self.flags[j].gone = true;
            self.report_live -= 1;
            if (self.classes[j] == .sync) self.sync_live -= 1;
        }

        // --- what comes in ----------------------------------------------------------------

        /// A report the helper drained. Reports come in the order of their numbers, and a loss is
        /// told before the reports numbered after it. `TooMany` when there is no room for it: the
        /// helper counts it lost. A process's report always reaches the table of processes.
        pub fn report(self: *Self, r: Report) Error!void {
            if (r.count >= self.counts.len) return error.UnknownCount;
            self.unsettled = true;
            self.remember(r.count, r.n, &r.body);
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
                    self.doubtRaw(&k);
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
                self.forgotten[r.count].room = true;
                // The number it leaves missing says when it was made; what it could account for is later.
                switch (class) {
                    .name, .attribute, .write => {
                        self.forgotten[r.count].noteFile(tid, self.timeOf(r.count, tid));
                        if (class == .write) self.waitFor(r.count, k.body.write.file, tid);
                    },
                    .connection => self.noteSocket(&k, false),
                    .raw => self.forgotten[r.count].noteRaw(r.n),
                    .plain, .sync => {},
                }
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
            if (class == .sync) self.sync_live += 1;
            self.linkReport(j);
            switch (k.body) {
                // The first commit after it that touches its blocks may be there already.
                .blkwrite => |b| for (self.facts[0..self.fact_len]) |*f| switch (f.body) {
                    .file => |*h| if (f.count == r.count and f.mark > r.n and self.touchesBlocks(h, b.offset, b.len)) {
                        self.kept[j].closed_at = @min(self.kept[j].closed_at, f.commit);
                    },
                    .connection, .left_out => {},
                },
                .egress => self.meetConnection(j),
                .name, .setattr, .write, .sync, .tcp_syn, .udp_send, .plain => {},
            }
        }

        /// Keeps what report `n` names for the checkpoints to come, and for one it came before.
        fn remember(self: *Self, c: Count, n: Number, body: *const types.Body) void {
            const of: past_mod.Recent.Of = switch (body.*) {
                .name => |*x| .{ .joined = x.tid },
                .setattr => |*x| .{ .joined = x.tid },
                // It names the transaction that last changed the file's inode, which can be an older one.
                .write => |*x| .{ .names = x.tid },
                .blkwrite, .tcp_syn, .udp_send => .unsaid,
                .fork, .exec, .exit, .sync, .egress, .connect, .touch => return,
            };
            if (c == self.current) self.noteIn(self.recent.now(n, of), body);
            for (self.counts.lateFor(c, n)) |*p| self.noteIn(p, body);
        }

        fn noteIn(self: *const Self, p: *past_mod.Past, body: *const types.Body) void {
            switch (body.*) {
                .name => |*nm| {
                    p.add(self.hasher, nm.file.ino);
                    p.add(self.hasher, nm.entry.parent);
                    if (nm.old) |*o| p.add(self.hasher, o.parent);
                },
                .setattr => |*x| p.add(self.hasher, x.file.ino),
                .write => |*x| p.add(self.hasher, x.file.ino),
                .blkwrite => p.raw = true,
                .tcp_syn => p.packet = true,
                .udp_send => p.datagram = true,
                .fork, .exec, .exit, .sync, .egress, .connect, .touch => {},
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
                const held = if (self.counts.infos[k.count].parent) |p| p.held else 0;
                if (tid <= held) {
                    // The checkpoint the count started from holds that transaction: no commit of the count
                    // is held against it.
                    k.closed_at = tid;
                } else if (self.commitSeen(k.count, tid) == null) {
                    // How long ago it was is not known: its commit was let go.
                    k.author.of = .{ .none = .gap };
                    self.forgotten[k.count].room = true;
                }
            }
            switch (class) {
                .name, .attribute => {
                    opinion.* = .{ .none = .nothing_to_compare };
                    k.author.of = .{ .none = .gap };
                },
                .write => {
                    const ended_at = if (self.files.find(k.count, k.body.write.file)) |f| f.ended_at else 0;
                    if (ended_at >= tid) {
                        k.closed_at = ended_at;
                    } else if (tid <= self.files.unknownTo(k.count, k.body.write.file)) k.author.of = .{ .none = .gap };
                },
                .plain, .sync, .raw, .connection => {},
            }
        }

        /// `ring` lost `len` reports from number `from` on, in count `c`. The helper tells the
        /// matcher of a loss before it says the ring is drained past it.
        pub fn lost(self: *Self, c: Count, ring: types.Ring, from: Number, len: Number) Error!void {
            try self.counts.lost(c, ring, from, len);
            if (ring == .act and len > 0) {
                if (c == self.current) self.recent.now(from +| (len - 1), .unsaid).lose();
                for (self.counts.lateFor(c, from)) |*p| p.lose();
            }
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
            // A connection begun after it is of no packet from before the checkpoint its count starts from.
            const info = try self.counts.info(m.count);
            if (info.parent) |*p| if (p.packets_to == null) if (p.time) |from| if (self.clock) |now| {
                if (m.count == self.current and now -| from > packet_window_ns) p.packets_to = m.boundary;
            };
            if (self.mark_len == size.marks) {
                std.mem.copyForwards(Mark, self.marks[0 .. size.marks - 1], self.marks[1..]);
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
            if (self.fact_len + self.pending >= size.facts - size.skips or self.past_rows[1]) return self.leaveOut(c, line, tid, true);
            self.facts[size.facts - 1 - self.pending] = .{ .line = line, .count = c, .commit = tid, .in_place = tid == 0, .body = .{ .file = .of(f) } };
            if (line > 0) self.last_line[1] = line;
            self.pending += 1;
        }

        /// Data is being written in place at `time`, on the clock of `flush`: the facts of it come next, with
        /// no transaction. The earliest since the last commit counts, for all that the next is the first to hold.
        pub fn landsAt(self: *Self, time: ?u64) void {
            if (planted != .landing_waits_for_commit) self.landed_at = self.landed_at orelse time;
        }

        /// Notes the line of a fact there is no room for. It joins the last row of the same source
        /// while no fact was kept between them. The last two rows of the table are one for each source:
        /// what comes after the first line of such a row is all left out in it.
        fn leaveOut(self: *Self, c: Count, line: u64, tid: Tid, disk: bool) void {
            self.forgotten[c].room = true;
            if (tid > 0) self.leftOut(c, tid);
            if (line == 0) {
                // No line of it is there to hold an opinion against.
                if (disk and tid == 0) self.skipped_loose = true;
                return;
            }
            const which = @intFromBool(disk);
            var i = self.skip_len;
            while (i > 0) {
                i -= 1;
                const s = &self.skips[i];
                if (s.row.disk != disk) continue;
                const far = line -| s.line;
                if (!s.row.last and (far == 0 or far >= Row.places or self.last_line[which] > s.line)) break;
                s.row.add(far);
                s.closed = !disk;
                return;
            }
            const last = self.skip_len + 2 - @intFromBool(self.past_rows[1 - which]) >= size.skips;
            self.skips[self.skip_len] = .{ .line = line, .closed = !disk, .row = .{ .disk = disk, .last = last } };
            self.skips[self.skip_len].row.add(0);
            self.skip_len += 1;
            self.past_rows[which] = last;
        }

        /// Transaction `tid` was applied, with every fact given of it: the data written in place
        /// before it is on the disk by it.
        pub fn applied(self: *Self, c: Count, tid: Tid) Error!void {
            try self.counts.applied(c, tid);
            const at_place = self.landed_at;
            self.landed_at = null;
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
            if (self.commit_len == size.commits) self.dropCommits();
            if (self.commit_len == size.commits) {
                // Its names are never compared, and its facts are a gap.
                self.leftOut(c, tid);
                return;
            }
            const at = self.commitPlace(c, tid);
            if (at < self.commit_len and self.commits[at].count == c and self.commits[at].commit == tid) {
                self.commits[at].mark = unmarked;
                if (at_place) |t| self.commits[at].landed = @min(self.commits[at].landed orelse t, t);
                return;
            }
            std.mem.copyBackwards(CommitSeen, self.commits[at + 1 .. self.commit_len + 1], self.commits[at..self.commit_len]);
            self.commits[at] = .{ .count = c, .commit = tid, .mark = unmarked, .time = null, .landed = at_place };
            self.commit_len += 1;
        }

        /// Commit `tid` misses a fact: what rests on what it would have said is not known, and
        /// neither is any file's state.
        fn leftOut(self: *Self, c: Count, tid: Tid) void {
            const was = self.forgotten[c].left_out;
            const lo = if (was) |h| (if (h.hi > self.settled[c]) @min(h.lo, tid) else tid) else tid;
            const hi = if (was) |h| @max(h.hi, tid) else tid;
            self.forgotten[c].left_out = .{ .lo = lo, .hi = hi };
            self.forgotten[c].room = true;
            self.files.forgetAll(c, hi);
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
            if (time) |t| {
                self.clock = @max(self.clock orelse 0, t);
                self.recent.pass(through, t, write_window_ns / 2, @max(write_window_ns, packet_window_ns));
                try self.counts.timed(c, through, t);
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
            if (self.forgotten[c].left_out) |*x| if (x.mark == unmarked and x.hi <= through) {
                x.mark = mark_n;
                for (self.raws[0..self.raw_len]) |j| self.doubtRaw(&self.kept[j]);
            };
            self.unsettled = true;
        }

        /// A fact left out can have been the first to touch the blocks of a raw write from before its
        /// mark, which is spent on it: whether the next is still its own is not known.
        fn doubtRaw(self: *const Self, r: *Kept) void {
            const x = self.forgotten[r.count].left_out orelse return;
            if (r.n < x.mark) r.author.of = .{ .none = .gap };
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
                self.facts[self.fact_len] = .{ .line = s.line, .lines = s.row.lines(), .count = self.current, .body = .{ .left_out = s.row } };
                self.join(0);
                if (s.row.last) self.past_rows[@intFromBool(s.row.disk)] = false;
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
            switch (f.body) {
                .file => |*h| if (self.raw_len > 0) {
                    var it = self.rawsOf(h);
                    while (it.next()) |j| {
                        const r = &self.kept[j];
                        if (r.count == f.count and r.n < mark_n) r.closed_at = @min(r.closed_at, f.commit);
                    }
                },
                .connection, .left_out => {},
            }
        }

        fn factBucket(self: *const Self, f: *const KeptFact) ?usize {
            return switch (f.body) {
                .file => |*h| if (h.file) |key| @as(usize, @intCast((self.hasher.file(f.count, key) >> 40) & (fact_buckets - 1))) else null,
                .connection => |*k| self.connectionBucket(fact_buckets, k.proto, k.flow.dst, k.flow.dport, switch (k.proto) {
                    .tcp => k.isn orelse 0,
                    .udp => 0,
                }),
                .left_out => null,
            };
        }

        fn linkFact(self: *Self, i: u32) void {
            self.facts[i].next = nil;
            const b = self.factBucket(&self.facts[i]) orelse return;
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
            const b: usize = @intCast((self.hasher.file(c, key) >> 40) & (fact_buckets - 1));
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
            if (self.fact_len + self.pending >= size.facts - size.skips or self.past_rows[0]) {
                self.leaveOut(c, line, 0, false);
                return;
            }
            self.facts[self.fact_len] = .{ .line = line, .count = c, .body = .{ .connection = conn } };
            if (line > 0) self.last_line[0] = line;
            self.join(mark_n);
            // The device's reports of its packets are matched as soon as the boundary saw it.
            var it = self.chain(self.connectionBucket(report_buckets, conn.proto, conn.flow.dst, conn.flow.dport, switch (conn.proto) {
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
            const b = self.connectionBucket(fact_buckets, e.proto, e.dst, e.dport, switch (e.proto) {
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
            const past = try self.counts.addMoment(m, if (m.count == self.current) self.clock else null);
            if (m.count == self.current) self.recent.all(past) else past.setUnknown();
        }

        /// A restore to the checkpoint whose moment is `to`, or a fork from it: a new count,
        /// once the paused guest's ring is drained up to `ring_head`, the kernel's next number,
        /// and the disk source delivered every commit up to `disk_head`, the paused guest's last.
        /// The old count's open reports then get their last opinion from what it holds.
        /// The restored guest starts from the checkpoint's disk and memory: no dirty page of the
        /// count it leaves survives into the new one, so no write report of the old count can
        /// land there, and the new count's facts are matched only with its own reports. What the
        /// checkpoint's own memory still held lands there, and is a gap. Its files are as files from before
        /// the first commit: nothing is known of them.
        pub fn restore(self: *Self, to: Moment, ring_head: Number, disk_head: Tid) Error!Count {
            const info = try self.counts.infoConst(self.current);
            if (info.drained < ring_head) return error.RingNotDrained;
            if (info.delivered < disk_head) return error.DiskNotDelivered;
            self.unsettled = true;
            if (planted == .one_count_across_restore) return self.current;
            // What the new count brings can empty the table of files, and which of them the disk source
            // forgot is kept for the open count alone: all that waits is decided first. It can be, with the
            // ring drained and the disk delivered.
            _ = try self.decide();
            self.current = try self.counts.openAt(to);
            self.clock = null;
            self.landed_at = null;
            if (self.counts.pastOf(&to)) |p| self.past = p.* else {
                self.past.setUnknown();
                self.forgotten[self.current].room = true;
            }
            self.recent.begin(&self.past, to.commit);
            self.settled[self.current] = to.held();
            if (!self.procs.restored(&self.counts, self.current)) {
                self.forgotten[self.current].room = true;
                try self.counts.lost(self.current, .lifecycle, to.kernel, 1);
            }
            return self.current;
        }

        /// The computer stopped for good: every report still open gets its last opinion.
        pub fn finish(self: *Self) Error!void {
            self.finished = true;
            self.unsettled = true;
            self.beginRound();
            try self.settleReports();
        }

        // --- deciding facts ---------------------------------------------------------------

        /// What was found out about files and facts is found out again.
        fn beginRound(self: *Self) void {
            self.round += 1;
            self.lists.begin();
        }

        /// Decides every fact that can be, in the order they were given, and every report that can
        /// be. Returns how many facts got their opinion.
        pub fn decide(self: *Self) Error!u32 {
            self.beginRound();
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
                if (f.opinion != null and !f.early) return error.AlreadyDecided;
                if (!f.early) f.opinion = try self.decideFact(i);
                self.decided += 1;
                n +|= f.lines;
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

        /// When what fact `f` shows was done, at the latest, when that is known.
        fn timeOfFact(self: *const Self, f: *const KeptFact) ?u64 {
            const s = self.commitSeen(f.count, f.commit) orelse return null;
            return if (f.in_place) s.landed orelse s.time else s.time;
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
                    f.raw_unsure = f.raw_only and self.isRawUnsure(f, h);
                    if (f.raw_unsure) self.forgotten[f.count].raw_unsure = @max(self.forgotten[f.count].raw_unsure, f.commit);
                    if (h.file) |key| {
                        const l = self.listOf(f.count, key);
                        f.ends = !self.couldBeRaw(f, f.raw_only) and endsAccount(h, f.raw_only, if (h.op == .unlink) self.leftUpTo(l, f.commit) else .before);
                        if (f.ends) f.ends_below = self.endsBelow(l, f);
                    }
                    try self.accountsFile(i, &sum);
                    if (self.couldMiss(f)) sum.gap = true;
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
                (f.body == .connection and !sum.any and self.lostSocket(f, lo)) or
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
            const said = sum.opinion();
            const older = if (said.eql(.{ .unattributed = .no_report }))
                self.couldBeRest(i, &sum) or try self.couldBeOlder(i, &sum, place, lo)
            else if (said.eql(.{ .unattributed = .no_key })) false else try self.holdsOlder(i);
            return if (older) .{ .unattributed = .gap } else said;
        }

        /// Whether the content fact `i` shows can hold some that was written before the checkpoint its count
        /// starts from, by whoever: then the reports known are not of all of it.
        fn holdsOlder(self: *Self, i: u32) Error!bool {
            const p = self.counts.infos[self.facts[i].count].parent orelse return false;
            if (planted == .older_is_the_next_ones) return false;
            return self.isInPast(i) and try self.landsOlder(i, p.commit, p.time);
        }

        /// Whether fact `i` is of a transaction under way at the checkpoint its count starts from, that a report
        /// of before it can be of too.
        fn isCut(self: *const Self, i: u32) bool {
            const f = &self.facts[i];
            const p = self.counts.infos[f.count].parent orelse return false;
            return f.commit <= p.commit and self.isInPast(i);
        }

        /// Whether what fact `i` shows can be what a report from the minutes before the checkpoint its count
        /// starts from was of.
        fn isInPast(self: *const Self, i: u32) bool {
            const f = &self.facts[i];
            // All that waited was decided as the count closed.
            if (f.count != self.current) return true;
            const p = &self.past;
            return p.any or switch (f.body) {
                .file => |*h| (h.range_count > 0 and p.raw) or (if (h.file) |key| p.has(self.hasher, key.ino) else false),
                .connection => |*k| switch (k.proto) {
                    .tcp => p.packet,
                    .udp => p.datagram,
                },
                .left_out => true,
            };
        }

        /// Whether a report that is not known, from before the fact's window (`lo`), could account for what no
        /// report known does: one the act ring lost before a checkpoint the fact could show an act of before,
        /// or any from before the checkpoint its count starts from.
        fn couldBeOlder(self: *Self, i: u32, sum: *const Summary, place: Counts.Place, lo: Number) Error!bool {
            const c = self.facts[i].count;
            const info = &self.counts.infos[c];
            const lossy = planted != .loss_ends_at_checkpoint and self.counts.gapIn(c, info.start, lo);
            if (info.parent == null and !lossy) return false;
            // The older a checkpoint, the fewer facts can show an act of before it.
            var at = self.counts.moment_len;
            while (at > 0) {
                at -= 1;
                const m = &self.counts.moments[at];
                if (m.count != c or !place.isAfter(m)) continue;
                const from = if (planted == .window_at_line) m.kernel_at_line else m.kernel;
                if (!try self.reachesBack(i, sum, m.commit, self.counts.times[at], false)) return lossy and self.counts.gapIn(c, from, lo);
            }
            if (planted != .older_is_hidden) if (info.parent) |p| if (self.isInPast(i) and try self.reachesBack(i, sum, p.commit, p.time, true)) return true;
            return lossy;
        }

        /// Whether an act from before a moment can be what fact `i` shows: `begun` is the last transaction
        /// begun by then, `time` that of the first commits from it on. `restored`: the count starts there, and
        /// a packet the boundary saw before is new to it.
        fn reachesBack(self: *Self, i: u32, sum: *const Summary, begun: Tid, time: ?u64, restored: bool) Error!bool {
            const f = &self.facts[i];
            const h = switch (f.body) {
                .file => |*x| x,
                .connection => |*k| return switch (k.proto) {
                    .tcp => restored and k.boundary_n <= (self.counts.infos[f.count].parent.?.packets_to orelse return true),
                    // A UDP socket reports its first send alone, and can speak again however long after.
                    .udp => true,
                },
                .left_out => return false,
            };
            // Past the transactions under way then, only data written before it can land.
            return f.commit <= begun or (landedBy(h).covers(sum.needs) and try self.landsOlder(i, begun, time));
        }

        /// What data that lands after its write changes: no time, which is a later write's.
        fn landedBy(h: *const HeldFile) Parts {
            return if (h.op == .change) .{ .size = true, .blocks = true, .rest = true } else .all;
        }

        /// Whether data written before its commit can be what fact `i` shows. Of a file made since, or cut, none
        /// is.
        fn canLand(self: *Self, i: u32) bool {
            const f = &self.facts[i];
            const h = switch (f.body) {
                .file => |*x| x,
                .connection, .left_out => return false,
            };
            if (h.op == .create or h.is.truncate or h.is.freed) return false;
            if (h.is.content or h.op == .unowned) return true;
            // The inode's own change, beside the data; alone where the disk source does not know the blocks.
            const key = h.file orelse return false;
            if (h.op != .change or !h.parts.rest) return false;
            return self.lists.inCommit(self.listOf(f.count, key), f.commit).?.lands or self.isBlind(f.count, key.ino, f.commit);
        }

        /// Whether what fact `i` shows, beside what the reports of `sum` account for, can be the rest of data
        /// some of which landed before.
        fn couldBeRest(self: *Self, i: u32, sum: *const Summary) bool {
            const f = &self.facts[i];
            const h = switch (f.body) {
                .file => |*x| x,
                .connection, .left_out => return false,
            };
            const key = h.file orelse return false;
            if (planted == .rest_is_hidden or !landedBy(h).covers(sum.needs) or !self.canLand(i)) return false;
            const l = self.listOf(f.count, key);
            const here = self.lists.inCommit(l, f.commit).?;
            if (here.rest) |x| if (x.mark == f.mark and x.in_place == f.in_place) return x.lands;
            const lands = self.restLands(l, f);
            here.rest = .{ .mark = f.mark, .in_place = f.in_place, .lands = lands };
            return lands;
        }

        /// Whether the last write of the file given by fact `f` reaches its commit, with nothing between that
        /// leaves none of it to land. What can be of an earlier write can be of that one.
        fn restLands(self: *Self, l: *List, f: *const KeptFact) bool {
            const c = f.commit;
            const known = self.files.find(l.count, l.key);
            var w = if (known) |x| x.last_write else self.files.forgotten[l.count].last_write;
            // Let go for want of room, one from after the fact took the place of those from before it.
            if (w) |x| if (x.tid > c) return true;
            const ids = self.lists.idsOf(l.writes_by_tid);
            var at = if (c == never) ids.len else self.tidPlace(ids, c + 1);
            while (at > 0 and !inWindow(&self.kept[ids[at - 1]], f)) : (at -= 1) self.walked(1);
            const made = if (l.making != nil and inWindow(&self.kept[l.making], f) and self.tids[l.making] <= c) l.making else nil;
            for ([_]u32{ made, if (at > 0) ids[at - 1] else nil }) |j| {
                if (j == nil) continue;
                const x = self.lastWrite(j) orelse continue;
                if (w == null or w.?.isBefore(x.tid, x.n)) w = x;
            }
            const x = w orelse return false;
            const cut: Ended = if (self.lists.upTo(l, c -| 1)) |y| y.cut else if (known) |y| y.cut else .{};
            if (cut.ends(x.tid, x.n)) return false;
            self.joinSyncs(l, f.mark);
            const reach = @min(x.reach, self.lists.leastPast(l, x.n) orelse never);
            if (reach != never) return c <= reach;
            return self.inWriteReach(l.count, x.tid, x.time, c, self.timeOfFact(f));
        }

        /// Report `j` as a write whose data can land; null when it is none, or names a transaction that the
        /// checkpoint its count starts from holds. Overlayfs copies a file up with no write report: its making
        /// is one, for as many commits as a making accounts for with no times.
        fn lastWrite(self: *const Self, j: u32) ?files_mod.Last {
            const r = &self.kept[j];
            const tid = self.tids[j];
            if (self.counts.infos[r.count].parent) |p| if (tid <= p.held) return null;
            const time = self.timeOf(r.count, tid);
            return switch (r.body) {
                .write => |*w| .{ .tid = tid, .n = r.n, .time = w.time orelse time },
                .name => |*nm| if (creates(nm.op)) .{ .tid = tid, .n = r.n, .time = time, .reach = if (time == null) tid +| create_window else never } else null,
                .setattr, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => null,
            };
        }

        /// Whether data written before a moment, as `reachesBack` has it, can be of the content fact `i` shows.
        fn landsOlder(self: *Self, i: u32, begun: Tid, time: ?u64) Error!bool {
            if (!self.canLand(i)) return false;
            const f = &self.facts[i];
            const c = f.commit;
            if (c <= begun) return true;
            const of = f.body.file.file;
            if (of) |key| {
                const l = self.listOf(f.count, key);
                const names = if (self.lists.upTo(l, c)) |x| x.known else files_mod.Names{};
                if (names.whole and names.made_at > begun) return false;
            }
            if (self.inWriteReach(f.count, begun, time, c, self.timeOfFact(f))) return true;
            // Later, a sync brings what was still waiting, once.
            const key = of orelse return false;
            const l = self.listOf(f.count, key);
            if (self.lists.endedBefore(l, c)) |e| if (e.at > begun) return false;
            if (self.files.find(f.count, key)) |x| if (x.ended_at > begun) return false;
            self.joinSyncs(l, f.mark);
            return l.joined > 0 and l.latest >= c;
        }

        /// Whether a fact of the disk's or a report of a file that is not there could change what is said of
        /// the fact.
        fn couldMiss(self: *const Self, f: *const KeptFact) bool {
            return self.counts.diskGapUpTo(f.count, f.commit) or self.leftOutOf(f) or self.couldBeForgotten(f);
        }

        /// Whether a fact was left out of the fact's commit.
        fn leftOutOf(self: *const Self, f: *const KeptFact) bool {
            const h = self.forgotten[f.count].left_out orelse return false;
            return f.commit >= h.lo and f.commit <= h.hi;
        }

        /// Whether a report let go for want of room could have accounted for the fact.
        fn couldBeForgotten(self: *const Self, f: *const KeptFact) bool {
            const r = self.forgotten[f.count].file orelse return false;
            return f.commit +| 1 >= r.lo and (f.commit < r.tid or self.inWriteReach(f.count, r.tid, r.time, f.commit, self.timeOfFact(f)));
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
                // A name no report says can be one its maker gave it in hiding.
                .made_unsaid => if (!of_name or sum.told) self.account(sum, j, says, covers),
                // The report lost could be another run's, of the same act.
                .kernel_gap => sum.gap = true,
                .matched_seen => if (!of_name or self.isNameSeen(j)) {
                    self.account(sum, j, says, covers);
                } else if (f.body.file.change.isNone()) {
                    // A file made with no name shown can be the one the report names there.
                    sum.gap = true;
                },
                // A name no report says is no other name's gap.
                .mismatch => if (self.isNameHidden(j) and (!of_name or sum.told)) {
                    sum.gap = true;
                },
                // The disk shows a file that never had a name at a commit: it is its maker's, and one
                // made and removed within the transaction is of all that did it.
                .cancelled_out => if (f.body.file.is.unused or (f.body.file.isUnnamed() and creates(r.body.name.op))) self.account(sum, j, says, covers),
            }
        }

        fn inWindow(r: *const Kept, f: *const KeptFact) bool {
            return r.count == f.count and r.n < f.mark;
        }

        fn accountsFile(self: *Self, i: u32, sum: *Summary) Error!void {
            const f = &self.facts[i];
            const h = &f.body.file;
            const c = f.commit;
            var raws = self.rawsOf(h);
            while (if (self.raw_len > 0) raws.next() else null) |j| {
                const r = &self.kept[j];
                if (!inWindow(r, f) or r.closed_at < c) continue;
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
                if (h.is.unsure and !sum.any) sum.gap = true;
                return;
            };
            const here = self.lists.inCommit(self.listOf(f.count, key), c).?;
            const says: Answered.Says = .{
                .mark = f.mark,
                .op = h.op,
                .parts = h.parts.bits(),
                .is = @bitCast(h.is),
                .raw_only = f.raw_only,
                .needs = sum.needs.bits(),
                .any = sum.any,
                .gap = sum.gap,
                // A name in a directory whose blocks are forgotten is not seen, nor who gave a file those it
                // was made with: which are said matters.
                .told = !h.is.name or !(self.forgotten[f.count].blocks or here.made) or self.isNameTold(f, key),
                .nameless = h.change.isNone(),
                .in_place = f.in_place,
            };
            var answers = self.lists.answersOf(here);
            while (answers.next()) |x| {
                self.walked(1);
                if (std.meta.eql(x.says, says)) return sum.merge(&x.sum);
            }
            var own: Summary = .{ .needs = sum.needs, .gap = sum.gap, .told = says.told };
            try self.accountsKeyed(i, key, sum.any, &own);
            self.lists.roomForAnswer();
            // The orders may have been begun again since.
            self.lists.keepAnswer(self.lists.inCommit(self.listOf(f.count, key), c).?, .{ .says = says, .sum = own });
            sum.merge(&own);
        }

        /// The reports of the file that account for fact `i`. `raw`: a raw write does too.
        fn accountsKeyed(self: *Self, i: u32, key: FileKey, raw: bool, sum: *Summary) Error!void {
            const f = &self.facts[i];
            const h = &f.body.file;
            const c = f.commit;
            if (h.is.accessed) {
                if (!raw) sum.reason = .no_key;
                return;
            }
            const l = self.listOf(f.count, key);
            // A file made is its maker's, whoever wrote it, moved it or removed it in the same transaction:
            // with no report of its making, no other stands for that one.
            if ((h.op == .create or (h.is.unused and planted != .slot_is_a_gap)) and !self.isMakingTold(l, f)) return;
            if (h.is.freed) return self.accountsFreeing(i, l, sum);
            const ended = self.lists.endedBefore(l, c);
            const data = h.is.content and !f.raw_only and !h.is.truncate;
            const c_time = self.timeOfFact(f);
            if (h.is.name or data) for (self.within(l.names, if (data) c -| create_window else c, c)) |j| {
                const r = &self.kept[j];
                if (!inWindow(r, f)) continue;
                if (h.is.name and self.tids[j] == c) {
                    try self.accountFolded(sum, j, f, .all);
                } else if (data and creates(r.body.name.op) and self.reaches(j, c, ended)) {
                    if (self.tids[j] > self.doubtBefore(l, c)) {
                        try self.accountFolded(sum, j, f, .content);
                        continue;
                    }
                    var part: Summary = .{ .told = sum.told };
                    try self.accountFolded(&part, j, f, .content);
                    sum.addAll(&part, .content);
                    if (part.any or part.gap) sum.gap = true;
                }
            };
            if (h.op == .change) for (self.within(l.attributes, c, c)) |j| {
                if (inWindow(&self.kept[j], f)) try self.accountFolded(sum, j, f, self.kept[j].body.setattr.sets);
            };
            const is_block = h.range_count == 1 and h.ranges[0].len == 1;
            if (h.op == .write and is_block) for (self.within(l.attributes, c, c)) |j| {
                if (inWindow(&self.kept[j], f) and self.zeroesRest(j)) try self.accountFolded(sum, j, f, .all);
            };
            if (!f.raw_only) {
                // Data that lands after its write moves no time: that is a later write's.
                const landed: Parts = if (h.op == .change) .{ .size = true, .blocks = true, .rest = true } else .all;
                // Data lands at a writeback from the write's transaction on, never before, and only its
                // first landing is the write's: up to the transaction a sync of the file after it made
                // commit, and without one within the window.
                if (data) try self.accountsOpen(sum, i, l, ended, c_time, landed);
                // One `write(2)` can change the time in one transaction and the size in the next: the
                // report names the last, and accounts for a change of time or size alone in the one
                // before, unless one from before a checkpoint can be of that. Its data, and blocks allocated
                // for it, never land before it.
                const near: Parts = switch (h.op) {
                    .change => if (h.is.truncate) .{} else .content,
                    .write => .all,
                    .create, .unowned, .link, .unlink, .rename => .{},
                };
                if (!near.isNone()) for (self.within(l.writes_by_tid, c, c)) |j| {
                    if (inWindow(&self.kept[j], f)) self.accountWrite(sum, j, h.parts, near);
                };
                if (h.op == .change and !h.is.truncate and !h.parts.blocks and c < never and !self.isCut(i)) for (self.within(l.writes_by_tid, c + 1, c + 1)) |j| {
                    if (inWindow(&self.kept[j], f)) self.accountWrite(sum, j, h.parts, .{ .size = true, .time = true });
                };
                if (h.op == .write and !raw and c < never) {
                    var beside: Summary = .{};
                    // One transaction runs while the one before it is being committed. Data synced in place
                    // then is counted with the first and its report names the second.
                    if (planted != .ahead_is_hidden) for (self.within(l.writes_by_tid, c + 1, c + 1)) |j| {
                        if (inWindow(&self.kept[j], f)) beside.add(self.kept[j].author, self.kept[j].n, .all);
                    };
                    // The block a size set zeroes the rest of can be one of several, and land as early.
                    for (self.within(l.attributes, c, c + 1)) |j| {
                        if (self.tids[j] == c and is_block) continue;
                        if (inWindow(&self.kept[j], f) and self.zeroesRest(j)) beside.add(self.kept[j].author, self.kept[j].n, .all);
                    }
                    var both = sum.*;
                    both.addAll(&beside, .all);
                    if (!both.opinion().eql(sum.opinion())) sum.gap = true;
                }
            }
            if (data and !sum.gap and self.couldWait(l, f, key)) sum.gap = true;
            if (!sum.needs.isNone() and !sum.gap and h.op == .change) try self.accountsEffect(i, l, sum, c_time, ended);
        }

        /// Whether attribute report `j` sets a size inside a block, or can: the kernel zeroes the rest of the
        /// block the file ends in, or ended in before it grew. Nothing is left to zero of one cut to nothing.
        fn zeroesRest(self: *const Self, j: u32) bool {
            const x = &self.kept[j].body.setattr;
            return planted != .zeroed_is_hidden and x.sets.size and x.size != 0;
        }

        /// Whether a report says that the file was made in the fact's transaction.
        fn isMakingTold(self: *Self, l: *const List, f: *const KeptFact) bool {
            for (self.within(l.names, f.commit, f.commit)) |j| {
                if (inWindow(&self.kept[j], f) and creates(self.kept[j].body.name.op)) return true;
            }
            return false;
        }

        // --- a file's lists ---------------------------------------------------------------

        /// The reports and facts of a file in order, made at the first question of a round.
        fn listOf(self: *Self, c: Count, key: FileKey) *List {
            if (self.lists.find(c, key)) |l| return l;
            const l = self.lists.make(c, key);
            const all = &self.lists.gathered;
            var n: u32 = 0;
            var writes: u32 = 0;
            var names: u32 = 0;
            var attributes: u32 = 0;
            var it = self.reportsOf(c, key);
            while (it.next()) |j| {
                self.walked(1);
                if (!self.isOf(j, c, key)) continue;
                all[n] = j;
                n += 1;
                switch (self.classes[j]) {
                    .write => writes += 1,
                    .name => {
                        names += 1;
                        if (creates(self.kept[j].body.name.op) and (l.making == nil or self.tids[l.making] <= self.tids[j])) l.making = j;
                    },
                    .attribute => attributes += 1,
                    .sync, .plain, .raw, .connection => {},
                }
            }
            l.writes = self.lists.span(writes);
            l.writes_by_tid = self.lists.span(writes);
            l.names = self.lists.span(names);
            l.attributes = self.lists.span(attributes);
            l.syncs = self.lists.span(n - writes - names - attributes);
            var at = [_]u32{ l.writes.lo, l.names.lo, l.attributes.lo, l.syncs.lo };
            for (all[0..n]) |j| {
                const to = &at[
                    switch (self.classes[j]) {
                        .write => 0,
                        .name => 1,
                        .attribute => 2,
                        .sync, .plain, .raw, .connection => 3,
                    }
                ];
                self.lists.ids[to.*] = j;
                to.* += 1;
            }
            @memcpy(self.lists.idsOf(l.writes_by_tid), self.lists.idsOf(l.writes));
            for ([_]lists_mod.Span{ l.writes_by_tid, l.names, l.attributes }) |s| self.sortByTid(s);
            self.showFacts(l);
            if (l.shown.len > 0) {
                // Of a fact kept, none asks for a write whose account ended before the first of them.
                const first = self.lists.shownOf(l)[0].commit;
                const by_tid = self.lists.idsOf(l.writes_by_tid);
                while (l.open_from < by_tid.len and self.kept[by_tid[l.open_from]].closed_at < first) l.open_from += 1;
            }
            return l;
        }

        /// Counts what a test holds the work to.
        fn walked(self: *Self, n: u64) void {
            if (is_test) self.steps += n;
        }

        fn sortByTid(self: *Self, s: lists_mod.Span) void {
            const ids = self.lists.idsOf(s);
            const Before = struct {
                fn less(m: *const Self, a: u32, b: u32) bool {
                    return m.tids[a] < m.tids[b] or (m.tids[a] == m.tids[b] and a < b);
                }
            };
            if (!std.sort.isSorted(u32, ids, @as(*const Self, self), Before.less)) std.sort.pdq(u32, ids, @as(*const Self, self), Before.less);
        }

        /// The facts of the file, a record for each commit.
        fn showFacts(self: *Self, l: *List) void {
            const all = &self.lists.gathered;
            var n: u32 = 0;
            var it = self.factsOf(l.count, l.key);
            while (it.next()) |i| {
                self.walked(1);
                all[n] = i;
                n += 1;
            }
            const Before = struct {
                fn less(m: *const Self, a: u32, b: u32) bool {
                    return m.facts[a].commit < m.facts[b].commit or (m.facts[a].commit == m.facts[b].commit and a < b);
                }
            };
            if (!std.sort.isSorted(u32, all[0..n], @as(*const Self, self), Before.less)) std.sort.pdq(u32, all[0..n], @as(*const Self, self), Before.less);
            l.shown = .{ .lo = self.lists.shown_len, .len = 0 };
            const known = self.files.find(l.count, l.key);
            var last: lists_mod.Shown = .{
                .commit = 0,
                .known = if (known) |x| x.names else .{},
                .doubt_at = if (known) |x| x.doubt_at else self.files.forgotten[l.count].doubt_at,
                .state = if (known) |x| x.state else null,
                .state_at = if (known) |x| x.state_at else 0,
                .cut = if (known) |x| x.cut else .{},
            };
            const names = self.lists.idsOf(l.names);
            // What those up to the facts let go made is noted, and some of them are gone.
            var told: usize = if (known) |x| self.tidPlace(names, x.state_at +| 1) else 0;
            var from: u32 = 0;
            while (from < n) {
                const commit_n = self.facts[all[from]].commit;
                last.commit = commit_n;
                last.names = .{};
                last.named = false;
                last.made = false;
                last.lands = false;
                last.did = .{};
                last.taken = .{};
                // How many names the inode has now, when it is said; and whether it changed, as a link made
                // changes it, or was made.
                var links: ?u16 = null;
                var changed = false;
                var to = from;
                while (to < n and self.facts[all[to]].commit == commit_n) : (to += 1) {
                    const h = &self.facts[all[to]].body.file;
                    self.countNames(l.count, h, &last.known, commit_n);
                    last.names.sum +%= h.change.sum;
                    if (h.is.name) last.named = true;
                    if (h.op == .create or h.is.unused) last.made = true;
                    if (h.is.lands) last.lands = true;
                    links = h.links orelse links;
                    if ((h.op == .change and !h.is.freed and !h.is.accessed) or h.op == .create) changed = true;
                    if (h.op == .unlink or h.isUnnamed()) last.removal = all[to];
                    switch (h.op) {
                        .create, .change => if (last.state == null or commit_n >= last.state_at) {
                            last.state = .{ .mode = h.mode, .size = h.size };
                            last.state_at = commit_n;
                        },
                        .write, .unowned, .link, .unlink, .rename => {},
                    }
                }
                const here = l.shown.len;
                if (self.forgotten[l.count].blocks) while (told < names.len and self.tids[names[told]] <= commit_n) {
                    if (self.madeUnseen(names, &told)) last.known.unseen = true;
                };
                // Where the names of some directory are not seen, one more than was seen, or one less, went
                // there. With no number said, any change no report is of can have been that, beside whatever
                // else it shows.
                if (!last.known.unseen and self.anyBlind(l.count, commit_n)) {
                    last.known.unseen = if (links) |has| last.known.whole and has != last.known.count else changed and !self.isReported(l, commit_n);
                }
                const left = self.leftOf(l.count, &last.known);
                for (all[from..to]) |i| {
                    const g = &self.facts[i];
                    const h = &g.body.file;
                    const raw_only = if (g.opinion != null) g.raw_only else self.rawOnly(g, h);
                    const taken = i < self.taken_facts;
                    if (h.is.content and !raw_only) {
                        last.did.content = true;
                        if (taken) last.taken.content = true;
                    }
                    const could_be_raw = self.couldBeRaw(g, raw_only);
                    if ((h.op == .unlink and left == .unseen) or could_be_raw) {
                        last.did.doubt = true;
                        if (taken) last.taken.doubt = true;
                        last.doubt_at = commit_n;
                    }
                    if (if (g.opinion != null) g.ends else !could_be_raw and endsAccount(h, raw_only, left)) {
                        const below = if (g.opinion != null) g.ends_below else self.endsBelow(l, g);
                        last.did.end(below);
                        if (taken) last.taken.end(below);
                        if (!h.is.lands) last.cut = last.cut.later(.{ .at = commit_n, .below = below });
                    }
                }
                if (last.did.ends) last.last_end = here;
                if (last.did.content) last.last_content = here;
                self.lists.shown[self.lists.shown_len] = last;
                self.lists.shown_len += 1;
                l.shown.len += 1;
                from = to;
            }
        }

        /// Those of the reports in `s`, in the order of their transactions, of one from `lo` to `hi`.
        fn within(self: *Self, s: lists_mod.Span, lo: Tid, hi: Tid) []const u32 {
            const ids = self.lists.idsOf(s);
            const from = self.tidPlace(ids, lo);
            const to = if (hi == never) ids.len else self.tidPlace(ids, hi + 1);
            self.walked(to - from);
            return ids[from..to];
        }

        /// The first of the reports `ids` of transaction `tid` or a later one.
        fn tidPlace(self: *const Self, ids: []const u32, tid: Tid) usize {
            const Before = struct {
                m: *const Self,
                tid: Tid,

                fn before(a: @This(), j: u32) bool {
                    return a.m.tids[j] < a.tid;
                }
            };
            return std.sort.partitionPoint(u32, ids, Before{ .m = self, .tid = tid }, Before.before);
        }

        /// The writes of the file of a transaction up to the fact's, whose account no fact ended before
        /// it (`ended`, the last that ended one) and whose data can land in its commit, account for
        /// `covers` of it.
        fn accountsOpen(self: *Self, sum: *Summary, i: u32, l: *List, ended: ?Ended, c_time: ?u64, covers: Parts) Error!void {
            const f = &self.facts[i];
            const c = f.commit;
            const ids = self.lists.idsOf(l.writes_by_tid);
            if (!f.body.file.parts.meets(covers)) return;
            var from: usize = l.open_from;
            if (ended) |e| {
                const Before = struct {
                    m: *const Self,
                    e: Ended,

                    fn before(a: @This(), j: u32) bool {
                        return a.e.ends(a.m.tids[j], a.m.kept[j].n);
                    }
                };
                from = @max(from, std.sort.partitionPoint(u32, ids, Before{ .m = self, .e = e }, Before.before));
            }
            const to = if (c == never) ids.len else self.tidPlace(ids, c + 1);
            if (from >= to) return;
            // Of those from before a removal that may have ended their account, that one made the data
            // is not known.
            const doubt = self.doubtBefore(l, c);
            const sure = if (doubt > 0) @max(from, @min(to, self.tidPlace(ids, doubt + 1))) else from;
            var part: Summary = .{};
            try self.ask(.{ .sum = &part, .i = i, .l = l, .ids = ids, .from = @intCast(from), .to = @intCast(sure), .c_time = c_time, .covers = covers });
            sum.addAll(&part, covers);
            if (part.any) sum.gap = true;
            try self.ask(.{ .sum = sum, .i = i, .l = l, .ids = ids, .from = @intCast(sure), .to = @intCast(to), .c_time = c_time, .covers = covers });
        }

        fn ask(self: *Self, q: Question) Error!void {
            const l = q.l;
            if (q.from >= q.to) return;
            // A few, and those the first question of a file is about, are taken one by one; many commits
            // that ask for the same take them together.
            if (q.to - q.from <= Lists.few) return self.askEach(&q, q.from, q.to);
            if (!l.asked) {
                l.asked = true;
                return self.askEach(&q, q.from, q.to);
            }
            self.joinSyncs(l, self.facts[q.i].mark);
            const runs = self.lists.runsOf(l) orelse {
                if (planted == .full_table_stops) return error.TooMany;
                return self.askEach(&q, q.from, q.to);
            };
            if (!runs.made) _ = self.makeRuns(q.ids, runs.all, 0, Lists.leavesOf(l));
            self.askRuns(&q, runs.all, 0, Lists.leavesOf(l));
        }

        const Question = struct { sum: *Summary, i: u32, l: *List, ids: []const u32, from: u32, to: u32, c_time: ?u64, covers: Parts };

        /// What the writes in `ids` that lie in the runs of the lowest level from `lo` to `hi` have in
        /// common, those of each half noted after it.
        fn makeRuns(self: *Self, ids: []const u32, runs: []Run, lo: u32, hi: u32) Run {
            if (hi - lo > 1) {
                const mid = lo + (hi - lo) / 2;
                const second = 2 * (mid - lo);
                runs[0] = .of(self.makeRuns(ids, runs[1..second], lo, mid), self.makeRuns(ids, runs[second..], mid, hi));
                return runs[0];
            }
            var x: Run = .{};
            for (ids[lo * Lists.run_len .. @min(ids.len, hi * Lists.run_len)]) |j| {
                self.walked(1);
                const w = &self.kept[j];
                x.sum.add(w.author, w.n, .{});
                if (self.couldHaveLanded(j)) x.sum.gap = true;
                x.n_lo = @min(x.n_lo, w.n);
                x.n_hi = @max(x.n_hi, w.n);
                x.closed_lo = @min(x.closed_lo, w.closed_at);
                x.closed_hi = @max(x.closed_hi, w.closed_at);
                if (w.body.write.time orelse self.timeOf(w.count, self.tids[j])) |t| {
                    x.time_lo = @min(x.time_lo, t);
                    x.time_hi = @max(x.time_hi, t);
                    x.timed = true;
                } else x.untimed = true;
            }
            runs[0] = x;
            return x;
        }

        fn askRuns(self: *Self, q: *const Question, runs: []Run, lo: u32, hi: u32) void {
            const first = @max(q.from, lo * Lists.run_len);
            const past = @min(q.to, hi * Lists.run_len);
            if (first >= past) return;
            self.walked(1);
            const whole = first == lo * Lists.run_len and past == @min(q.ids.len, hi * Lists.run_len);
            if (self.takesRun(q, &runs[0], self.tids[q.ids[first]], self.tids[q.ids[past - 1]])) |all| {
                if (!all) return;
                if (whole) {
                    q.sum.addAll(&runs[0].sum, q.covers);
                    return self.noteAccounted(q.ids, runs, lo, hi);
                }
            }
            if (hi - lo == 1) return self.askEach(q, first, past);
            const mid = lo + (hi - lo) / 2;
            const second = 2 * (mid - lo);
            self.askRuns(q, runs[1..second], lo, mid);
            self.askRuns(q, runs[second..], mid, hi);
        }

        /// Whether the fact takes all the writes of a run, of transactions from `lo` to `hi`, or none of
        /// them; null when it can be some. As `askEach` asks of each.
        fn takesRun(self: *Self, q: *const Question, x: *const Run, lo: Tid, hi: Tid) ?bool {
            const f = &self.facts[q.i];
            const c = f.commit;
            if (x.n_lo >= f.mark or x.closed_hi < c) return false;
            // The later a write was made, the fewer syncs came after it, so the further it reaches.
            const near = self.lists.leastPast(q.l, x.n_lo);
            const far = self.lists.leastPast(q.l, x.n_hi);
            const lands: ?bool = if (far) |reach|
                (if (c <= near.?) true else if (c > reach) false else null)
            else if (near != null)
                null
            else if (q.c_time != null and x.timed and x.untimed)
                null
            else if (q.c_time != null and x.timed)
                (if (q.c_time.? -| x.time_lo <= write_window_ns) true else if (q.c_time.? -| x.time_hi > write_window_ns) false else null)
            else
                (if (c - lo <= write_commits) true else if (c - hi > write_commits) false else null);
            if (lands == false) return false;
            return if (lands == true and x.n_hi < f.mark and x.closed_lo >= c) true else null;
        }

        /// The same for the writes from place `from` to `to` of the question, one by one.
        fn askEach(self: *Self, q: *const Question, from: u32, to: u32) void {
            const f = &self.facts[q.i];
            self.walked(to - from);
            for (q.ids[from..to]) |j| {
                const w = &self.kept[j];
                if (inWindow(w, f) and w.closed_at >= f.commit and self.landsHere(q.l, q.i, j, q.c_time)) self.accountWrite(q.sum, j, f.body.file.parts, q.covers);
            }
        }

        fn noteAccounted(self: *Self, ids: []const u32, runs: []Run, lo: u32, hi: u32) void {
            if (runs[0].accounted) return;
            runs[0].accounted = true;
            self.walked(1);
            if (hi - lo == 1) {
                for (ids[lo * Lists.run_len .. @min(ids.len, hi * Lists.run_len)]) |j| self.flags[j].accounted = true;
                return self.walked(Lists.run_len);
            }
            const mid = lo + (hi - lo) / 2;
            const second = 2 * (mid - lo);
            self.noteAccounted(ids, runs[1..second], lo, mid);
            self.noteAccounted(ids, runs[second..], mid, hi);
        }

        /// The syncs of the file numbered below `below` are looked at, and no other.
        fn joinSyncs(self: *Self, l: *List, below: Number) void {
            const ids = self.lists.idsOf(l.syncs);
            if (ids.len == 0) return;
            if (l.heads == nil) {
                const heads = self.lists.syncHeads(l);
                for (ids, heads) |k, *h| h.* = self.kept[k].body.sync.head;
                if (!std.sort.isSorted(Number, heads, {}, std.sort.asc(Number))) std.sort.pdq(Number, heads, {}, std.sort.asc(Number));
                self.lists.unjoin(l);
            } else if (below < l.below) self.lists.unjoin(l);
            l.below = below;
            while (l.joined < ids.len and self.kept[ids[l.joined]].n < below) {
                self.walked(1);
                const k = ids[l.joined];
                self.lists.join(l, self.kept[k].body.sync.head, self.tids[k]);
            }
        }

        /// The freeing of an inode is its last remover's: what is said of the last removal of one of
        /// its names is said of it, and of a file that never had one, what is said of its making. An
        /// inode that was not in use before is held against the reports of that transaction.
        fn accountsFreeing(self: *Self, i: u32, l: *List, sum: *Summary) Error!void {
            const f = &self.facts[i];
            if (f.body.file.is.unused and planted != .slot_is_a_gap) {
                for (self.within(l.names, f.commit, f.commit)) |j| {
                    if (inWindow(&self.kept[j], f)) try self.accountFolded(sum, j, f, .all);
                }
                return;
            }
            if (planted != .names_left_ignored) switch (self.leftUpTo(l, f.commit)) {
                // A name of it is still there by what the disk showed: who removed that one was not said.
                .known => |n| if (n > 0) return,
                .before => {},
                .unseen => {
                    sum.gap = true;
                    return;
                },
            };
            const known = self.files.find(f.count, l.key);
            const names = if (self.lists.upTo(l, f.commit)) |x| x.known else if (known) |x| x.names else files_mod.Names{};
            var at: ?Tid = if (known) |x| (if (x.removed != null) x.removed_at else null) else null;
            var said = if (known) |x| x.removed else null;
            var open: ?u32 = null;
            const shown = self.lists.upTo(l, f.commit);
            if (shown) |x| if (x.removal) |g| if (at == null or self.facts[g].commit >= at.?) {
                at = self.facts[g].commit;
                said = self.facts[g].opinion;
                open = g;
            };
            const removed = at orelse {
                // No removal was seen: it was let go, or was before the count began.
                sum.gap = true;
                return;
            };
            // A fact left out since can have been of a later removal, unless the freeing began with this one.
            if (self.forgotten[f.count].left_out) |x| if (removed < names.freed_at and removed <= x.hi and x.lo <= f.commit) {
                sum.gap = true;
                return;
            };
            // Of a file from before anything was seen, a name could have been in a directory not seen,
            // and removed since: unless the freeing began with the removal.
            if (planted != .names_left_ignored and !names.whole and removed < names.freed_at and self.anyBlind(f.count, f.commit)) {
                sum.gap = true;
                return;
            }
            if (removed < f.commit) {
                if (said) |o| return sum.as(o);
                // Given back after a crash, it comes after this one: what will be said of it.
                // It says that at its turn, whatever is let go until then.
                if (open) |g| {
                    self.facts[g].opinion = try self.decideFact(g);
                    self.facts[g].early = true;
                    return sum.as(self.facts[g].opinion.?);
                }
            }
            for (self.within(l.names, removed, removed)) |j| {
                if (inWindow(&self.kept[j], f)) try self.accountFolded(sum, j, f, .all);
            }
        }

        /// Whether the data that lands could be that of a write let go: one a sync of the file, which
        /// makes the fact's commit or a later one, brought past its minute, or one of a file whose
        /// blocks the disk source forgot.
        fn couldWait(self: *Self, l: *List, f: *const KeptFact, key: FileKey) bool {
            if (self.isBlind(f.count, key.ino, f.commit)) return true;
            const from = if (self.files.find(f.count, key)) |x| x.waiting else self.files.forgotten[f.count].waiting;
            if (from == 0 or from > f.commit) return false;
            self.joinSyncs(l, f.mark);
            return l.joined > 0 and l.latest >= f.commit;
        }

        /// What of a change of an inode nothing above accounts for, as an effect of another act of
        /// its commit.
        fn accountsEffect(self: *Self, i: u32, l: *List, sum: *Summary, c_time: ?u64, ended: ?Ended) Error!void {
            const f = &self.facts[i];
            const h = &f.body.file;
            const key = l.key;
            const c = f.commit;
            if (h.parts.rest) {
                for (self.within(l.names, c, c)) |j| {
                    if (inWindow(&self.kept[j], f)) try self.accountFolded(sum, j, f, .{ .rest = true });
                }
                // Of a file whose blocks are not known, no landing is seen but by this change.
                if (self.lists.inCommit(l, c)) |x| if (x.lands or self.isBlind(f.count, key.ino, c)) try self.accountsOpen(sum, i, l, ended, c_time, .{ .rest = true });
            }
            // A name is made, moved or removed in a directory, whose inode then changes with it.
            var link = self.dir_heads[self.dirBucket(key.ino, c)];
            while (link != nil) {
                const j = link / 2;
                const which = link % 2;
                self.walked(1);
                const r = &self.kept[j];
                link = r.next_dir[which];
                if (self.flags[j].gone or self.tids[j] != c or !inWindow(r, f) or !h.parts.meets(.content)) continue;
                const nm = &r.body.name;
                if ((if (which == 0) nm.parent else nm.old_parent) != key.ino or nm.file.dev != key.dev) continue;
                if (self.forgotten[f.count].left_out) |o| if (c <= o.hi) {
                    sum.gap = true;
                    continue;
                };
                switch (try self.fold(f.count, nm.file, c, f.mark)) {
                    .matched, .cancelled_out, .nothing, .made_unsaid => self.account(sum, j, h.parts, .content),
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

        /// Write report `j` accounts for the fact: a gap when its data could have landed before with
        /// no fact that says so.
        fn accountWrite(self: *Self, sum: *Summary, j: u32, says: Parts, covers: Parts) void {
            if (!says.meets(covers)) return;
            self.account(sum, j, says, covers);
            if (self.couldHaveLanded(j)) sum.gap = true;
        }

        /// Whether the data of write `j` could have landed with no fact that says so.
        fn couldHaveLanded(self: *const Self, j: u32) bool {
            const w = &self.kept[j];
            if (self.isBlind(w.count, w.body.write.file.ino, self.tids[j])) return true;
            // A sync that bounded it may be gone.
            if (if (self.files.find(w.count, w.body.write.file)) |x| x.unsynced_below > w.n else self.files.forgotten[w.count].unsynced_below > w.n) return true;
            const h = self.forgotten[w.count].left_out orelse return false;
            return self.tids[j] <= h.hi;
        }

        fn creates(op: types.NameOp) bool {
            return switch (op) {
                .create, .tmpfile => true,
                .link, .unlink, .rename, .rename_over => false,
            };
        }

        /// Whether data landing in the fact's commit is within the reach of write `j`: up to the
        /// transaction a sync of the file, reported after it and before the fact's mark, made
        /// commit (the earliest, when several did), since its data is on the disk by then.
        fn landsHere(self: *Self, l: *List, i: u32, j: u32, c_time: ?u64) bool {
            const f = &self.facts[i];
            const w = &self.kept[j];
            if (self.syncReach(l, j, f.mark)) |reach| return f.commit <= reach;
            return self.inWriteReach(f.count, self.tids[j], w.body.write.time, f.commit, c_time);
        }

        /// The transaction the earliest sync after write `j`, of those numbered below `below`, made
        /// commit.
        fn syncReach(self: *Self, l: *List, j: u32, below: Number) ?Tid {
            if (l.syncs.len == 0) return null;
            self.joinSyncs(l, below);
            return self.lists.leastPast(l, self.kept[j].n);
        }

        /// The number the reports of the fact's own transaction are below that it ended the account
        /// of: a program that cuts a file and writes it (`> file`) can have both in one, and the
        /// data then lands in the next. A cut no report says ended them all.
        fn endsBelow(self: *Self, l: *const List, f: *const KeptFact) Number {
            const h = &f.body.file;
            const most = std.math.maxInt(Number);
            if (!h.is.truncate or h.is.freed) return most;
            var last: ?Number = null;
            for (self.within(l.attributes, f.commit, f.commit)) |j| {
                const r = &self.kept[j];
                if (inWindow(r, f) and r.body.setattr.size == 0) last = @max(last orelse 0, r.n);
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

        /// Whether a fact ended the account of its file's writes, `left` names of it left after its
        /// commit when they are all known: it cut the file to nothing, removed its last name, or landed
        /// data that is not wholly raw writes. A hard link's name removed leaves the write in place.
        fn endsAccount(h: *const HeldFile, raw_only: bool, left: Left) bool {
            if (h.is.truncate) return true;
            if (h.op == .unlink and left.isNone()) return true;
            return h.is.lands and !raw_only;
        }

        /// How many names the file has once commit `upto` was applied.
        fn leftUpTo(self: *Self, l: *const List, upto: Tid) Left {
            if (self.lists.upTo(l, upto)) |x| return self.leftOf(l.count, &x.known);
            return self.leftOf(l.count, &(self.files.find(l.count, l.key) orelse return .before).names);
        }

        /// Counts what a fact of commit `tid` did to the names of its file. Of one made before a fact was
        /// left out, that fact can have said more: its names are not all known.
        fn countNames(self: *const Self, c: Count, h: *const HeldFile, names: *files_mod.Names, tid: Tid) void {
            h.count(names, tid);
            if (self.forgotten[c].left_out) |x| if (h.op == .create and tid <= x.hi) {
                names.whole = false;
            };
        }

        fn leftOf(self: *const Self, c: Count, names: *const files_mod.Names) Left {
            if (!names.whole) return .before;
            if (names.unseen) return .unseen;
            for (names.dirs[0..names.dir_len], names.since[0..names.dir_len]) |dir, since| {
                if (self.isBlind(c, dir, since)) return .unseen;
            }
            if (names.more) |since| if (self.anyBlind(c, since)) return .unseen;
            return .{ .known = names.count };
        }

        /// Whether the disk source did not see all of some directory or file in commit `tid`.
        fn anyBlind(self: *const Self, c: Count, tid: Tid) bool {
            return self.forgotten[c].blocks and (c != self.current or self.blind.any(tid));
        }

        /// Whether a report of the file names transaction `tid`.
        fn isReported(self: *const Self, l: *const List, tid: Tid) bool {
            for ([_]lists_mod.Span{ l.names, l.attributes, l.writes_by_tid }) |s| {
                const ids = self.lists.ids[s.lo..][0..s.len];
                const at = self.tidPlace(ids, tid);
                if (at < ids.len and self.tids[ids[at]] == tid) return true;
            }
            return false;
        }

        /// Whether the reports of the transaction of `names[at]`, a file's, made a name where the disk
        /// source did not see it, and left it there. Moves `at` past them.
        fn madeUnseen(self: *const Self, names: []const u32, at: *usize) bool {
            const tid = self.tids[names[at.*]];
            var unseen: Change = .{};
            var made = false;
            while (at.* < names.len and self.tids[names[at.*]] == tid) : (at.* += 1) {
                const r = &self.kept[names[at.*]];
                const nm = &r.body.name;
                if (self.isBlind(r.count, nm.parent, tid)) {
                    unseen.sum +%= nm.change.sum;
                    switch (nm.op) {
                        .create, .link, .rename => made = true,
                        .tmpfile, .unlink, .rename_over => {},
                    }
                }
                if (self.isBlind(r.count, nm.old_parent, tid)) unseen.sum +%= nm.old.sum;
            }
            return made and !unseen.isNone();
        }

        /// The last commit before `c` that removed a name of the file while one more could stand
        /// unseen, or be gone unseen: whether it ended the account of a write from before it is not
        /// known. 0 for none.
        fn doubtBefore(self: *Self, l: *const List, c: Tid) Tid {
            if (c == 0) return 0;
            if (self.lists.upTo(l, c - 1)) |x| return x.doubt_at;
            const at = if (self.files.find(l.count, l.key)) |x| x.doubt_at else self.files.forgotten[l.count].doubt_at;
            return if (at < c) at else 0;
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
                // Those before the first that reaches past the start cover nothing of it.
                const from = std.sort.partitionPoint(u64, self.raw_ends[0..self.raw_len], pos, struct {
                    fn before(at: u64, reach: u64) bool {
                        return reach <= at;
                    }
                }.before);
                for (self.raws[from..self.raw_len]) |j| {
                    if (pos >= end) break;
                    const r = &self.kept[j];
                    const w = r.body.blkwrite;
                    if (w.offset > pos) break;
                    if (self.flags[j].gone or !inWindow(r, f) or r.closed_at < f.commit) continue;
                    // A range past the end of 64 bits ends there: the sum never wraps.
                    pos = @max(pos, w.offset +| w.len);
                }
                if (pos < end) return false;
            }
            return true;
        }

        /// Whether a raw write that covers blocks of a fact may have been spent before it, on a fact left out.
        fn isRawUnsure(self: *const Self, f: *const KeptFact, h: *const HeldFile) bool {
            if (self.forgotten[f.count].left_out == null) return false;
            var it = self.rawsOf(h);
            while (it.next()) |j| {
                const r = &self.kept[j];
                if (inWindow(r, f) and r.closed_at >= f.commit and r.author.of == .none and r.author.of.none == .gap) return true;
            }
            return false;
        }

        /// Whether the data a fact shows landed could be that of a raw write there was no room for, in the
        /// fact's window, or of one that may have been spent before: then what was written to the file before
        /// can still land.
        fn couldBeRaw(self: *const Self, f: *const KeptFact, raw_only: bool) bool {
            if (raw_only and (f.raw_unsure or (f.opinion == null and self.isRawUnsure(f, &f.body.file)))) return true;
            const x = self.forgotten[f.count].raws orelse return false;
            if (raw_only or !f.body.file.is.lands or x.lo >= f.mark) return false;
            return x.hi >= self.counts.windowStart(f.count, .{ .commit = f.commit }, false) catch |err| switch (err) {
                error.UnknownCount, error.TooMany, error.AlreadyDecided, error.TooLong => 0,
            };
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
            var it = self.chain(self.connectionBucket(report_buckets, c.proto, c.flow.dst, c.flow.dport, switch (c.proto) {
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
        }

        /// Whether a socket's report let go for room is one of those the connection could have had. A UDP
        /// socket reports its first send alone, and the boundary can say its port again however long after:
        /// no checkpoint between the two ends that doubt.
        fn lostSocket(self: *const Self, f: *const KeptFact, lo: Number) bool {
            const proto = f.body.connection.proto;
            const x = self.forgotten[f.count].sockets[@backingInt(proto)] orelse return false;
            return x.lo < f.mark and switch (proto) {
                .tcp => x.hi >= lo,
                .udp => true,
            };
        }

        /// Folds the name and attribute reports of `key` in transaction `tid`, numbered below
        /// `below`, and holds what they come to against what the disk shows of the transaction:
        /// the names it made and removed, and the state it left.
        fn fold(self: *Self, c: Count, key: FileKey, tid: Tid, below: Number) Error!Fold {
            const l = self.listOf(c, key);
            // The first of its reports of the transaction: a file has one place for each.
            const names = self.lists.idsOf(l.names);
            var at = self.tidPlace(names, tid);
            if (at == names.len or self.tids[names[at]] != tid) at = names.len + self.tidPlace(self.lists.idsOf(l.attributes), tid);
            const memo = &self.lists.foldsOf(l)[at];
            if (memo.result) |x| if (memo.below == below) return x;
            const result = self.foldAnew(l, tid, below);
            memo.* = .{ .below = below, .result = result };
            return result;
        }

        fn foldAnew(self: *Self, l: *const List, tid: Tid, below: Number) Fold {
            const c = l.count;
            var told: Change = .{};
            // Of the names in directories whose blocks the disk source knows.
            var told_seen: Change = .{};
            var made = false;
            var names = false;
            var only_removed = true;
            // The kernel reports a change a program repeats once: the attributes the transaction left
            // can be those of any of its reports, and a write can come after one that is not said.
            const st = if (self.lists.upTo(l, tid)) |x| x.state else if (self.files.find(c, l.key)) |x| x.state else null;
            var wrote = false;
            for (self.within(l.writes_by_tid, tid, tid)) |j| {
                wrote = self.kept[j].n < below;
                if (wrote) break;
            }
            var attributes = false;
            var mode: enum { unsaid, shown, not_shown } = .unsaid;
            var length: enum { unsaid, shown, not_shown } = .unsaid;
            var first_n: ?Number = null;
            for ([_]lists_mod.Span{ l.names, l.attributes }) |s| for (self.within(s, tid, tid)) |j| {
                const r = &self.kept[j];
                if (r.n >= below) continue;
                if (first_n == null or r.n < first_n.?) first_n = r.n;
                switch (r.body) {
                    .name => |*nm| {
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
                    .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .plain => {},
                }
            };
            const here = self.lists.inCommit(l, tid);
            const shown: Change = if (here) |x| x.names else .{};
            const seen = if (here) |x| x.named else false;
            // A kernel gap from the group's first report to the commit's mark may have cut it.
            if (first_n) |lo| {
                if (self.counts.gapIn(c, lo, below)) return .kernel_gap;
            }
            if (made and told.isNone() and shown.isNone()) return .cancelled_out;
            const all = told.eql(shown);
            const unsaid = !made and if (here) |x| x.made else false;
            if (!all and !told_seen.eql(shown) and !unsaid) {
                // The names of a file from before anything was seen are not known: nor is that the
                // disk still shows the one said removed.
                if (only_removed and !seen and self.leftUpTo(l, tid) == .before) return .nothing;
                return .mismatch;
            }
            if (attributes and st == null and !names) return .nothing;
            if (mode == .not_shown or (length == .not_shown and !wrote)) return .mismatch;
            if (all) return .matched;
            return if (unsaid) .made_unsaid else .matched_seen;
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
            var ready: [size.counts]?Tid = @splat(null);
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
                .mismatch => if (self.isNameHidden(j))
                    .{ .none = .disk_gap }
                else if (try self.lostFellow(j, seen.mark))
                    .{ .none = .kernel_gap }
                else
                    .mismatch,
                .made_unsaid => .{ .none = if (try self.lostFellow(j, seen.mark)) .kernel_gap else .nothing_to_compare },
                .cancelled_out => .{ .none = .cancelled_out },
                .kernel_gap => .{ .none = .kernel_gap },
                .nothing => .{ .none = .nothing_to_compare },
            };
        }

        /// Whether another report of the file and transaction of report `j` can have been lost: by the
        /// ring, since the moment the transaction comes after and up to its commit's mark, or let go for
        /// room; or be of the count a restore left. What those kept come to is then no lie.
        fn lostFellow(self: *const Self, j: u32, below: Number) Error!bool {
            const c = self.kept[j].count;
            const tid = self.tids[j];
            // One from before the checkpoint the count starts from.
            if (self.counts.infos[c].parent) |p| if (tid <= p.commit) return true;
            if (self.forgotten[c].file) |x| if (tid >= x.lo and tid <= x.tid) return true;
            return self.counts.gapIn(c, try self.counts.windowStart(c, .{ .commit = tid }, false), below);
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
        fn isNameTold(self: *Self, f: *const KeptFact, key: FileKey) bool {
            const change = f.body.file.change;
            if (change.isNone()) return true;
            const l = self.listOf(f.count, key);
            const names = self.lists.idsOf(l.names);
            const known = l.told != nil;
            const told = self.lists.toldOf(l);
            if (!known) {
                var from: usize = 0;
                for (names, 1..) |j, to| {
                    self.walked(1);
                    const nm = &self.kept[j].body.name;
                    for (told[3 * (to - 1) ..][0..3], [_]u128{ nm.change.sum, nm.old.sum, nm.change.sum +% nm.old.sum }) |*x, sum| x.* = @truncate(sum);
                    if (to < names.len and self.tids[names[to]] == self.tids[j]) continue;
                    std.sort.pdq(u64, told[3 * from .. 3 * to], {}, std.sort.asc(u64));
                    from = to;
                }
            }
            const from = self.tidPlace(names, f.commit);
            const to = if (f.commit == never) names.len else self.tidPlace(names, f.commit + 1);
            return std.sort.binarySearch(u64, told[3 * from .. 3 * to], @as(u64, @truncate(change.sum)), struct {
                fn order(want: u64, x: u64) std.math.Order {
                    return std.math.order(want, x);
                }
            }.order) != null;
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
            const open = self.openFacts(r.count);
            if (open.commit <= next_tid or open.mark <= r.n) {
                if (closed) return self.settle(j, .{ .none = .kernel_gap });
                return;
            }
            const l = self.listOf(r.count, key);
            const writes = self.lists.idsOf(l.writes);
            while (l.unsynced_from < writes.len and !self.isOpenWrite(writes[l.unsynced_from])) l.unsynced_from += 1;
            var first: ?struct { tid: Tid, content_at: Tid } = null;
            var to = l.unsynced_from;
            while (to < writes.len and self.kept[writes[to]].n < head) : (to += 1) {
                const w = writes[to];
                self.walked(1);
                if (self.isOpenWrite(w) and (first == null or self.tids[w] < first.?.tid)) first = .{ .tid = self.tids[w], .content_at = self.kept[w].content_at };
            }
            const from = first orelse {
                // Every write it settles is one a fact already accounts for: their data landed,
                // so the sync is matched when it is the first sync of the file after one of them.
                return self.settle(j, if (self.syncCoversAccounted(l, j)) .matched else .{ .none = .nothing_to_compare });
            };
            const last = if (self.lists.upTo(l, next_tid)) |x| x.last_content else null;
            const shown = from.content_at <= next_tid or (last != null and self.lists.shownOf(l)[last.?].commit >= from.tid -| 1);
            const verdict: ReportOpinion = if (shown) .matched else if (self.notAllSeen(r.count, key, from.tid)) |why| .{ .none = why } else .mismatch;
            try self.settle(j, verdict);
            for (writes[l.unsynced_from..to]) |w| {
                if (self.isOpenWrite(w)) try self.settle(w, verdict);
            }
            l.unsynced_from = to;
        }

        /// The least commit and the least mark of the facts of files of count `c` not decided yet.
        fn openFacts(self: *Self, c: Count) OpenFacts {
            if (self.open_facts.round == self.round and self.open_facts.count == c) return self.open_facts;
            var o: OpenFacts = .{ .round = self.round, .count = c };
            for (self.facts[self.decided..self.fact_len]) |*g| {
                if (g.count != c or g.commit == 0) continue;
                o.commit = @min(o.commit, @as(u64, g.commit));
                o.mark = @min(o.mark, g.mark);
            }
            self.open_facts = o;
            return o;
        }

        /// Why the content of a file could have changed since transaction `from` with no fact that
        /// says so; null when it could not.
        fn notAllSeen(self: *const Self, c: Count, key: FileKey, from: Tid) ?types.Silence {
            if (self.isBlind(c, key.ino, from)) return .disk_gap;
            // What the disk showed of it before is not remembered.
            const unknown = self.files.unknownTo(c, key);
            if (unknown > 0 and from <= unknown +| 1) return .nothing_to_compare;
            if (self.forgotten[c].left_out) |h| if (from <= h.hi +| 1) return .disk_gap;
            if (self.forgotten[c].raw_unsure > 0 and from <= self.forgotten[c].raw_unsure +| 1) return .disk_gap;
            if (if (self.files.find(c, key)) |x| x.short else self.files.forgotten[c].short) return .kernel_gap;
            if (self.forgotten[c].file) |f| if (from <= f.tid +| 1) return .kernel_gap;
            return null;
        }

        /// Whether report `w` is a write a sync can settle: accounted for by no fact, and with no
        /// opinion yet.
        fn isOpenWrite(self: *const Self, w: u32) bool {
            return !self.kept[w].body.write.may and !self.flags[w].accounted and !self.flags[w].settled;
        }

        /// Whether sync `j` is the first sync of its file after a write a fact accounts for,
        /// reported below its head.
        fn syncCoversAccounted(self: *Self, l: *List, j: u32) bool {
            const r = &self.kept[j];
            const head = r.body.sync.head;
            const syncs = self.lists.idsOf(l.syncs);
            while (l.synced_from < syncs.len and self.kept[syncs[l.synced_from]].n < r.n) : (l.synced_from += 1) {
                l.synced = @max(l.synced, self.kept[syncs[l.synced_from]].body.sync.head);
            }
            var synced = l.synced;
            var written: Number = 0;
            if (self.files.find(r.count, l.key)) |x| {
                synced = @max(synced, x.synced_below);
                if (x.accounted_below <= head) written = x.accounted_below;
            }
            const writes = self.lists.idsOf(l.writes);
            const known = l.accounted != nil;
            const accounted = self.lists.accountedOf(l);
            if (!known) for (writes, accounted, 1..) |w, *a, i| {
                self.walked(1);
                a.* = if (self.flags[w].accounted) @intCast(i) else if (i > 1) accounted[i - 2] else 0;
            };
            const Before = struct {
                m: *const Self,
                head: Number,

                fn before(a: @This(), w: u32) bool {
                    return a.m.kept[w].n < a.head;
                }
            };
            const below = std.sort.partitionPoint(u32, writes, Before{ .m = self, .head = head }, Before.before);
            if (below > 0 and accounted[below - 1] > 0) written = @max(written, self.kept[writes[accounted[below - 1] - 1]].n +| 1);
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
            self.beginRound();
            if (self.commit_len > size.commits / 2) self.dropCommits();
            self.letFactsGo();
            self.letReportsGo();
            if (self.report_live > size.reports / 4 * 3) try self.makeRoom();
            const gone = self.report_len - self.report_live;
            if (gone > 0 and (self.report_live == 0 or gone >= size.reports / 8 or gone > self.report_live)) self.compactReports();
        }

        fn letFactsGo(self: *Self) void {
            if (self.taken_facts == 0) return;
            for (0..self.taken_facts) |i| {
                const f = &self.facts[i];
                if (f.count != self.current or f.body != .file or f.commit > self.settled[f.count]) continue;
                self.noteReports(self.listOf(f.count, f.body.file.file orelse continue));
            }
            // Connections stay a while: the device may report a packet of one again.
            var connections: u32 = 0;
            for (self.facts[0..self.taken_facts]) |*f| switch (f.body) {
                .connection => |*k| connections += @intFromBool(f.count == self.current and k.hasKey()),
                .file, .left_out => {},
            };
            const spare = connections -| size.facts / 16;
            var dropped: u32 = 0;
            var to: u32 = 0;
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
                    if (f.count == self.current and f.body == .file) if (f.body.file.file) |key| self.noteFact(f, key);
                    continue;
                }
                if (to != i) self.facts[to] = f.*;
                to += 1;
            }
            const n = self.fact_len - to;
            if (n == 0) return;
            if (dropped > 0) self.forgotten[self.current].connection = true;
            self.fact_len = to;
            self.decided -= n;
            self.taken_facts -= n;
            @memset(&self.fact_heads, nil);
            @memset(&self.fact_tails, nil);
            for (0..to) |i| self.linkFact(@intCast(i));
            // The facts moved.
            self.lists.begin();
        }

        /// What the facts of a file let go leave on each of its open reports: the first of their
        /// commits, from its transaction on, that ended its account, and the first, from the one before
        /// on, that changed the content.
        fn noteReports(self: *Self, l: *List) void {
            if (l.noted) return;
            l.noted = true;
            // No fact of a commit past the settled one is let go.
            var all = self.lists.shownOf(l);
            while (all.len > 0 and all[all.len - 1].commit > self.settled[l.count]) all.len -= 1;
            for (all) |*x| if (x.taken.doubt) {
                const at = &self.files.get(l.count, l.key).doubt_at;
                at.* = @max(at.*, x.commit);
            };
            // The report that says it goes too.
            if (all.len > 0 and all[all.len - 1].known.unseen) self.files.get(l.count, l.key).names.unseen = true;
            for ([_]lists_mod.Span{ l.writes_by_tid, l.names }) |s| {
                var end: usize = 0;
                var after: usize = 0;
                var changed: usize = 0;
                for (self.lists.idsOf(s)) |j| {
                    self.walked(1);
                    const r = &self.kept[j];
                    const tid = self.tids[j];
                    while (changed < all.len and (!all[changed].taken.content or all[changed].commit < tid -| 1)) changed += 1;
                    if (changed < all.len) r.content_at = @min(r.content_at, all[changed].commit);
                    while (end < all.len and (!all[end].taken.ends or all[end].commit < tid)) end += 1;
                    if (end == all.len) continue;
                    var at = end;
                    if (!(Ended{ .at = all[end].commit, .below = all[end].taken.below }).ends(tid, r.n)) {
                        // The cut came before it: the next end is its own.
                        after = @max(after, end + 1);
                        while (after < all.len and !all[after].taken.ends) after += 1;
                        at = after;
                    }
                    if (at == all.len) continue;
                    r.closed_at = @min(r.closed_at, all[at].commit);
                    self.flags[j].ended = true;
                }
            }
        }

        /// What a fact let go leaves to its file: its names and its state.
        fn noteFact(self: *Self, f: *const KeptFact, key: FileKey) void {
            const h = &f.body.file;
            const c = f.commit;
            const content = h.is.content and !f.raw_only;
            const x = self.files.get(f.count, key);
            self.countNames(f.count, h, &x.names, c);
            if ((h.op == .unlink or h.isUnnamed()) and (x.removed == null or c >= x.removed_at)) {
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
                if (c >= x.waiting) x.waiting = 0;
                if (!h.is.lands) x.cut = x.cut.later(.{ .at = c, .below = f.ends_below });
            }
            if (content) x.content_at = @max(x.content_at, c);
        }

        /// Report `r` of a socket goes for want of room: what a connection to come could have asked of
        /// it. `accounted`: its line came.
        fn noteSocket(self: *Self, r: *const Kept, accounted: bool) void {
            const x = &self.forgotten[r.count];
            switch (r.body) {
                // A TCP socket has one first packet, so one line.
                .tcp_syn => if (!accounted) x.noteSocket(.tcp, r.n),
                // The boundary can say a UDP socket's port again.
                .udp_send => x.noteSocket(.udp, r.n),
                // The port the socket had before Docker changed it goes with it.
                .egress => |*e| if (e.proto == .udp) x.noteSocket(.udp, r.n),
                .name, .setattr, .write, .sync, .blkwrite, .plain => {},
            }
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
                if (flags.leaving) self.noteSocket(r, flags.accounted);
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
                            if (!over) self.waitFor(r.count, r.body.write.file, tid);
                            if (flags.accounted) {
                                const x = self.files.get(r.count, r.body.write.file);
                                x.accounted_below = @max(x.accounted_below, r.n +| 1);
                            }
                        },
                        .sync => {
                            if (self.settlesKept(j)) continue;
                            const x = self.files.get(r.count, r.body.sync.file);
                            x.synced_below = @max(x.synced_below, r.body.sync.head);
                            // Those of the writes before it: it goes after them.
                            if (x.last_write) |*w| if (w.n < r.body.sync.head) {
                                w.reach = @min(w.reach, tid);
                            };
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
            self.reachOfRaws(0);
        }

        /// Whether no fact to come can be write `j`'s: its data landed, or its file was cut or
        /// removed, or the transaction a sync of it made commit is settled.
        fn isOver(self: *Self, j: u32) bool {
            const r = &self.kept[j];
            const s = self.settled[r.count];
            if (r.closed_at <= s) return true;
            if (self.sync_live == 0) return false;
            const reach = self.syncReach(self.listOf(r.count, r.body.write.file), j, std.math.maxInt(Number)) orelse return false;
            return reach <= s;
        }

        fn hasOpenSync(self: *Self, j: u32) bool {
            if (self.sync_live == 0) return false;
            const l = self.listOf(self.kept[j].count, self.kept[j].body.write.file);
            if (l.open_sync == null) {
                l.open_sync = for (self.lists.idsOf(l.syncs)) |k| {
                    self.walked(1);
                    if (!self.flags[k].settled) break true;
                } else false;
            }
            return l.open_sync.?;
        }

        /// Whether a write sync `j` bounds is still kept.
        fn settlesKept(self: *Self, j: u32) bool {
            const s = &self.kept[j];
            const l = self.listOf(s.count, s.body.sync.file);
            const writes = self.lists.idsOf(l.writes);
            while (l.kept_from < writes.len and self.flags[writes[l.kept_from]].gone) l.kept_from += 1;
            return l.kept_from < writes.len and self.kept[writes[l.kept_from]].n < s.body.sync.head;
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

        /// A write of file `key` in transaction `tid` goes while a sync can still bring its data, however
        /// late: the file waits for it.
        fn waitFor(self: *Self, c: Count, key: FileKey, tid: Tid) void {
            const x = self.files.get(c, key);
            x.waiting = @max(x.waiting, tid, 1);
        }

        /// Lets reports go until at most five eighths of the table is open, those that lose least
        /// first: the opinion of each is that it has none.
        fn makeRoom(self: *Self) Error!void {
            const want = size.reports / 8 * 5;
            const s = self.settled[self.current];
            const latest = self.lastTimed(s);
            // Sockets whose connection's line came, of which nothing is lost; then writes past their
            // minute: a landing a sync brings after that is a gap from now on.
            for (0..self.report_len) |jj| {
                if (self.report_live <= want) return;
                const j: u32 = @intCast(jj);
                const flags = self.flags[j];
                if (flags.gone or self.classes[j] != .connection or !flags.taken) continue;
                self.forgotten[self.kept[j].count].room = true;
                self.noteSocket(&self.kept[j], flags.accounted);
                self.leave(j);
            }
            for (0..self.report_len) |jj| {
                if (self.report_live <= want) return;
                const j: u32 = @intCast(jj);
                const flags = self.flags[j];
                if (flags.gone or self.classes[j] != .write or !flags.taken or !self.isExpired(j, s, latest)) continue;
                self.waitFor(self.kept[j].count, self.kept[j].body.write.file, self.tids[j]);
                self.forgotten[self.kept[j].count].room = true;
                self.leave(j);
            }
            var open: u32 = 0;
            for (0..self.report_len) |jj| {
                const j: u32 = @intCast(jj);
                if (self.flags[j].gone or self.flags[j].settled) continue;
                if (self.report_live - open <= want) return;
                if (self.classes[j] != .write or self.tids[j] > s) continue;
                const r = &self.kept[j];
                const left = self.leftUpTo(self.listOf(r.count, r.body.write.file), s);
                const over = self.isOver(j) or left.isNone() or self.isExpired(j, s, latest);
                if (!over) continue;
                self.waitFor(r.count, r.body.write.file, self.tids[j]);
                self.files.get(r.count, r.body.write.file).short = true;
                try self.settle(j, .{ .none = .nothing_to_compare });
                self.flags[j].leaving = true;
                self.forgotten[r.count].room = true;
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
                        if (self.classes[j] == .write) {
                            self.waitFor(r.count, r.body.write.file, tid);
                            self.files.get(r.count, r.body.write.file).short = true;
                        }
                    },
                    .raw => {
                        self.forgotten[r.count].noteRaw(r.n);
                        try self.counts.lost(r.count, .act, r.n, 1);
                    },
                    // It is noted once it is gone: its line can still come before that.
                    .connection => {},
                }
                try self.settle(j, .{ .none = .kernel_gap });
                self.flags[j].leaving = true;
                self.forgotten[r.count].room = true;
                open += 1;
            }
        }
    };
}
