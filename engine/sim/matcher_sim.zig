//! The matcher's simulator (`reports-matched-to-facts`): the trial `MatcherRing` as a world that
//! drives the real matcher (`src/receipts/matcher/`), the same by seed.
//!
//! The world: one computer, two runs, `A` honest and `B` hostile (it hides writes from the
//! kernel, reports writes of `A`'s files as its own, and floods the ring). The kernel ring holds
//! a bounded number of reports, its capacity a parameter, and counts what it drops; the helper
//! drains it with lag and tags each report with the matcher's count; the disk source delivers
//! file facts in order, and a crash loses those in flight until the comparer gives them back; the
//! boundary delivers connection facts on its own stream and keeps them across a crash. Files lose
//! their names, in the open and in hiding, and the kernel then frees their inodes, at once, later or
//! over several transactions; temporary files never have a name at a commit; a change of an inode
//! can have a part no report says; and the disk source forgets directories. A
//! checkpoint is taken at a moment the guest runs past, and its line is written once the sources
//! delivered what came before the moment. Up to two transactions are under way at it, and data waits in
//! memory: both land after it. A restore saves first, waits for the ring to drain, takes the disk, the
//! memory, the file keys and the kernel's numbers back, and opens a new count: what the checkpoint's memory
//! held lands there once more, and the guest goes on in the transaction it was in.
//!
//! The opinions are taken as the helper takes them, as they are written, and the matcher then lets
//! go of what is settled. Every seed runs twice, once with tables of a few places, so that it also
//! lets go for want of room (`tight`): what it can then not say is a gap, and never another opinion.
//! Each of its tables is full in some of those histories, and none stops it.
//!
//! After every step it checks the trial's safety and step properties, each a `Law`; once the
//! faults stop, the liveness properties within their number (`liveness-has-a-number`). Every
//! fault the trial planted is planted in the matcher (`Planted`), and each is caught, on the
//! trial's trace and on random histories (`check-must-catch-a-fault`).
//!
//! ```
//! matcher-sim [first seed] [seeds] [steps]
//! ```

const std = @import("std");
const matcher = @import("matcher");
const sim_args = @import("args.zig");
const sim_threads = @import("threads.zig");

const T = matcher.types;

/// A fault planted on purpose: in the matcher (`matcher.Planted`), or in the engine's side of the
/// world, which writes the record and cuts its receipts. Each law has one of its own.
pub const Planted = enum {
    none,
    window_at_line,
    one_count_across_restore,
    opinion_before_drain,
    smear_onto_latest_run,
    gap_reaches_everything,
    report_settled_at_once,
    opinion_given_twice,
    last_fact_waits,
    nothing_is_sure,
    /// A receipt is cut by the place of its lines, as the trial's first planted fault: it holds the
    /// branch a restore left.
    receipt_by_place,
    /// The gap a restart writes takes the place of the last line.
    gap_over_last_line,
    /// A fact lands before the last checkpoint's line, not at the end.
    fact_before_checkpoint_line,
    /// A checkpoint's line waits for every fact in flight, those of acts after its moment too,
    /// which wait for the line.
    line_waits_for_later_acts,
    slot_is_a_gap,
    names_left_ignored,
    full_table_stops,
    older_is_hidden,
    older_is_the_next_ones,
    loss_ends_at_checkpoint,
    ahead_is_hidden,
    rest_is_hidden,
    zeroed_is_hidden,
    landing_waits_for_commit,
    /// The disk source does not say of a transaction in the middle of a freeing that it is one.
    going_unsaid,

    fn ofMatcher(comptime p: Planted) matcher.Planted {
        return switch (p) {
            .none, .receipt_by_place, .gap_over_last_line, .fact_before_checkpoint_line, .line_waits_for_later_acts, .going_unsaid => .none,
            .slot_is_a_gap => .slot_is_a_gap,
            .names_left_ignored => .names_left_ignored,
            .full_table_stops => .full_table_stops,
            .older_is_hidden => .older_is_hidden,
            .older_is_the_next_ones => .older_is_the_next_ones,
            .loss_ends_at_checkpoint => .loss_ends_at_checkpoint,
            .ahead_is_hidden => .ahead_is_hidden,
            .rest_is_hidden => .rest_is_hidden,
            .zeroed_is_hidden => .zeroed_is_hidden,
            .landing_waits_for_commit => .landing_waits_for_commit,
            .window_at_line => .window_at_line,
            .one_count_across_restore => .one_count_across_restore,
            .opinion_before_drain => .opinion_before_drain,
            .smear_onto_latest_run => .smear_onto_latest_run,
            .gap_reaches_everything => .gap_reaches_everything,
            .report_settled_at_once => .report_settled_at_once,
            .opinion_given_twice => .opinion_given_twice,
            .last_fact_waits => .last_fact_waits,
            .nothing_is_sure => .nothing_is_sure,
        };
    }

    /// The one law looked at, for a fault another law always sees first: an act not its run's with
    /// no fault breaks `honest_exact` as its opinion comes, before `attributed_if_no_fault` is asked
    /// at the end, and a receipt that changed no longer holds the acts on its way (`books_balance`)
    /// before `receipts_stable` compares it.
    fn watched(p: Planted) ?Law {
        return switch (p) {
            .nothing_is_sure => .attributed_if_no_fault,
            .fact_before_checkpoint_line => .receipts_stable,
            .none, .window_at_line, .one_count_across_restore, .opinion_before_drain, .smear_onto_latest_run, .gap_reaches_everything, .report_settled_at_once, .opinion_given_twice, .last_fact_waits, .receipt_by_place, .gap_over_last_line, .line_waits_for_later_acts, .slot_is_a_gap, .names_left_ignored, .full_table_stops, .older_is_hidden, .older_is_the_next_ones, .loss_ends_at_checkpoint, .ahead_is_hidden, .rest_is_hidden, .zeroed_is_hidden, .landing_waits_for_commit, .going_unsaid => null,
        };
    }

    /// The tables it is looked for with: a fault of a full table needs small ones.
    fn size(comptime p: Planted) matcher.Size {
        return if (p == .full_table_stops) tight else roomy;
    }
};
const Count = T.Count;
const Number = T.Number;

pub const Law = enum {
    /// Whatever the history, the matcher goes on: it refuses a report there is no room for, which the
    /// helper counts lost, and a restore with no count left, and nothing else.
    never_stops,
    // Safety, after every step.
    /// Facts come only from acts, one per act; an opinion only for a fact in the record; a lost
    /// report is shown as a gap; a run is shown only with its report about that act; "no report"
    /// only for a hidden act; a fact is never changed.
    epistemic_separation,
    /// An act reported, its report not lost, no other run's report about it: its run's, or a
    /// gap.
    honest_attributed,
    /// The same with no gap in its window: its run's, exactly.
    honest_exact,
    /// The hostile run's act is never the innocent run's, unless it lands that run's data too, or that run
    /// set the same time or mode after it, in the transaction a restore's checkpoint cut in two.
    innocent_not_framed,
    /// An act with no report, nothing lost in its window and no other report that reaches it: no
    /// report, exactly. A change of several parts with one of them hidden is one. Where an act of before
    /// a checkpoint could look the same, it is a gap when a report was lost since, and can be one when a
    /// report of before the checkpoint its count starts from was of its file.
    hidden_shown,
    /// What was done in the open before the checkpoint a count starts from and lands in it, that no report of
    /// the count reaches, is a gap, exactly; and so is data that lands with some of before it.
    older_is_a_gap,
    /// The freeing of an inode is what was said of the act that left it with no name; a gap where a name
    /// of it could have gone unseen, and nothing else but one where something was lost.
    freeing_follows,
    /// Every receipt between a checkpoint and one it leads to holds exactly the acts on the way,
    /// once each, each attributed one soundly.
    books_balance,
    // Steps.
    append_only,
    opinions_final,
    receipts_stable,
    /// Once the faults stop, every opinion, of a fact or a report, is the one a twin given the
    /// same inputs reaches deciding only then.
    opinions_timeless,
    // Liveness, within their number once the faults stop.
    all_matched,
    attributed_if_no_fault,
    ops_finish,
};

/// The laws that catch each planted fault, the one the trial's trace breaks first.
pub fn catchers(p: Planted) []const Law {
    return switch (p) {
        .none => &.{},
        .window_at_line => &.{.epistemic_separation},
        .one_count_across_restore => &.{ .epistemic_separation, .innocent_not_framed, .honest_attributed },
        .opinion_before_drain => &.{.epistemic_separation},
        .smear_onto_latest_run => &.{ .epistemic_separation, .innocent_not_framed },
        .gap_reaches_everything => &.{.honest_exact},
        .report_settled_at_once => &.{.opinions_timeless},
        .opinion_given_twice => &.{.opinions_final},
        .last_fact_waits => &.{.all_matched},
        .nothing_is_sure => &.{.attributed_if_no_fault},
        .receipt_by_place => &.{.books_balance},
        .gap_over_last_line => &.{.append_only},
        .fact_before_checkpoint_line => &.{.receipts_stable},
        .line_waits_for_later_acts => &.{.ops_finish},
        .slot_is_a_gap => &.{ .hidden_shown, .honest_exact, .attributed_if_no_fault },
        .names_left_ignored => &.{ .freeing_follows, .innocent_not_framed },
        .full_table_stops => &.{.never_stops},
        .older_is_hidden => &.{ .older_is_a_gap, .hidden_shown },
        .older_is_the_next_ones => &.{ .older_is_a_gap, .innocent_not_framed },
        .loss_ends_at_checkpoint => &.{ .epistemic_separation, .hidden_shown },
        .ahead_is_hidden => &.{ .epistemic_separation, .innocent_not_framed },
        .rest_is_hidden => &.{.epistemic_separation},
        .zeroed_is_hidden => &.{.epistemic_separation},
        .landing_waits_for_commit => &.{.epistemic_separation},
        .going_unsaid => &.{ .epistemic_separation, .freeing_follows, .attributed_if_no_fault },
    };
}

/// The history a thread is in: what stops the matcher there is not caught, and says which it was.
threadlocal var running: ?struct { seed: u64, step: *const u64 } = null;

/// For the simulator's own program: a test has its runner's.
pub const panic = std.debug.FullPanic(struct {
    fn stop(msg: []const u8, first_trace_addr: ?usize) noreturn {
        if (running) |x| std.debug.print("matcher-sim: seed {d}: {t} broken at step {d}: {s}\n", .{ x.seed, Law.never_stops, x.step.*, msg });
        std.debug.defaultPanic(msg, first_trace_addr);
    }
}.stop);

pub const Violation = struct {
    law: Law,
    step: u64,
    detail: [160]u8 = @splat(0),
    len: usize = 0,

    pub fn text(self: *const Violation) []const u8 {
        return self.detail[0..self.len];
    }
};

pub const max_acts = 32;
pub const max_cps = 6;
const max_lines = max_acts + 3 * max_cps + 8;
const max_ring = 32;
const max_spawns = 8;
const max_emits = max_acts * 4 + 2 * max_spawns;
/// Every report of a history, the launches with them.
const max_reports = max_emits + 8;
const ActSet = std.StaticBitSet(max_acts);

/// The matcher's own tables, and tables so small that a history fills each.
pub const roomy: matcher.Size = .{};
pub const tight: matcher.Size = .{
    .reports = 16,
    .facts = 10,
    .commits = 6,
    .processes = 4,
    .launches = 2,
    .counts = 3,
    .gaps = 4,
    .moments = 2,
    .marks = 2,
    .files = 4,
    .raws = 1,
    .skips = 3,
    .history = 10,
    .turns = 1,
    .high = 1,
    .lists = 2,
    .answers = 2,
    .runs = 3,
};

const run_a: T.RunId = 1;
const run_b: T.RunId = 2;
const root_dev: u32 = 7;
const server: u128 = 0xffff_0101_0101;

fn pserOf(run: T.RunId) T.Serial {
    return if (run == run_a) 100 else 200;
}

pub const Options = struct {
    ring: u32 = 1,
    /// No crash, no claim, no hidden act, no flood, no raw write, no `ptrace`, no run writing
    /// another's file, and a ring that never fills: every act must end its run's
    /// (`AttributedIfNoFault`).
    no_fault: bool = false,
    max_restores: u32 = 2,
    max_crashes: u32 = 2,
    max_claims: u32 = 2,
    max_floods: u32 = 3,
    max_touches: u32 = 1,
    max_raws: u32 = 4,
    max_syncs: u32 = 3,
    max_forgets: u32 = 0,
    max_spawns: u32 = max_spawns,
    /// The disk source says how many names an inode has.
    links_said: bool = true,
    /// What the guest does more often than the rest, all of it decided late: write past the end of one
    /// file, or write the disk raw. Or a restore comes soon after a checkpoint with acts under way and data
    /// that waits.
    often: enum { nothing, grow, raw, restore } = .nothing,
    /// The directories names are made in: files', and links'.
    dirs: [2]u64 = .{ 900_002, 900_003 },
    /// The time between two commits: ext4's 5 s commit interval and a little more, so a write's
    /// 60 s window spans a few commits and is crossed within a history; or a good part of the
    /// window, so that writes outlive it often, and a sync finds them after.
    commit_ns: u64 = 7 * std.time.ns_per_s,
    /// The law checked with no exception, to show what each is for.
    without: ?Law = null,
};

/// What an act is, and so which report it makes and which fact shows it.
const Kind = enum {
    /// Content written to a new file: a `write` report, a `write` fact of its block.
    write,
    /// A TCP connection: a `tcp_syn` report, the boundary's line.
    tcp,
    /// A UDP flow: the socket's first send, the boundary's line, joined by source port.
    udp,
    /// A new file: a `create` report, a `create` fact of its name.
    create,
    /// A file's mode changed: a `setattr` report, a `change` fact of its mode.
    chmod,
    /// A hard link: a `link` report, a `link` fact of the new name.
    link,
    /// Content written to another act's file: a `write` report, a `write` fact of the block.
    share,
    /// Content written to another act's file and still in memory: a `write` report, a `change` fact
    /// of the file's time. Its data can land with that of a later act.
    dirty,
    /// The kernel writes back the data of a file that waited in memory: a `write` fact of its block, which the
    /// reports of the writes that waited are of.
    land,
    /// A raw write of another act's block through the disk device: a `blkwrite` report, a
    /// `write` fact of the block.
    raw,
    /// `B` changes a file's mode by writing its inode block through the disk device: a
    /// `blkwrite` report, a `change` fact of the mode on blocks the disk source marks metadata.
    /// Hidden: no report says what changed, and the matcher shows it as a gap.
    meta,
    /// A name removed: an `unlink` report, an `unlink` fact.
    unlink,
    /// A file made and removed within one transaction: both reports, and the inode's slot, free before
    /// it and after.
    slot,
    /// A file made with no name left at its commit, held open: a `create` fact with no name.
    unnamed,
    /// The kernel frees an inode with no name left, in one of the transactions it takes.
    free,
    /// The mode, the time and the owner of a file changed in one transaction, a report for each or, by
    /// `B`, none for the owner.
    parts,

    fn boundary(k: Kind) bool {
        return switch (k) {
            .tcp, .udp => true,
            .write, .create, .chmod, .link, .share, .dirty, .land, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => false,
        };
    }

    /// The place in `Options.dirs` of the directory it makes its name in.
    fn dir(k: Kind) ?u1 {
        return switch (k) {
            .create => 0,
            .link => 1,
            .write, .tcp, .udp, .chmod, .share, .dirty, .land, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => null,
        };
    }
};

/// What a transaction of a freeing shows: the size gone, blocks of the tree alone, the end.
const Step = enum { going, middle, last };

const Act = struct {
    run: T.RunId,
    key: u64,
    tid: T.Tid,
    hidden: bool,
    kind: Kind,
    /// The act whose file it changes, for `chmod`, `link`, `share` and `raw`.
    target: ?u8 = null,
    /// Links made to its file.
    links: u8 = 0,
    /// Another process touched its run's process before it (`ptrace`).
    touched: bool = false,
    /// The lifecycle ring lost a report before it, in its past.
    lifecycle_gap: bool = false,
    /// The kernel number at the moment of the last checkpoint or restore before it: where its
    /// true gap window starts.
    lo: Number,
    boundary_n: u64 = 0,
    lost: bool = false,
    claimed: bool = false,
    /// Runs whose report about it the helper drained, by bit.
    drained_by: u8 = 0,
    /// The runs, one bit each, with a report in the ring about its file whose account reaches
    /// it: a hidden act of a run whose own earlier write still accounts for the file is that
    /// run's.
    said_by: u8 = 0,
    /// Hidden, it lands data of a file the innocent run wrote and whose data was still in memory:
    /// that data lands with it, and the run's write is matched at the first landing of its file's
    /// data. With a report of its own, it would be of several runs.
    lands_a_data: bool = false,
    /// It changed the file's time alone, and its run wrote the file again in the next transaction,
    /// touched by then: that report too accounts for a change of time in this one. Or its run went on with
    /// the file in the same transaction.
    touched_next: bool = false,
    /// The same, a process report lost before that one: who made it is not known.
    unknown_next: bool = false,
    /// Its data landed, and its run wrote the file again in the next transaction, touched by then or with a
    /// process report lost: that data can have landed with it.
    lands_next: bool = false,
    /// The count it was made in.
    count: Count,
    /// It, or the data it lands, was made before the checkpoint its count starts from: what reported it is
    /// in the count a restore left.
    older: bool = false,
    /// Some of the data it lands was, whatever else it lands.
    holds_older: bool = false,
    /// It set the size of the file, inside a block: its report says the size, and the data that lands is the
    /// rest of that block, zeroed.
    trims: bool = false,
    /// The data it lands is of a write some of whose data landed before.
    rest: bool = false,
    /// Its transaction was under way when a restore paused the computer: it never landed.
    never: bool = false,
    /// The act whose name an `unlink` removes; the one that left the inode a `free` frees with no name.
    of: ?u8 = null,
    step: Step = .last,
    /// It wrote past the end of the file.
    grows: bool = false,
    /// Its data landed, synced, while its transaction was being committed: its report names the next, in
    /// which the write changed the time of the file.
    ahead: bool = false,
    /// Its name is in a directory whose names the disk source does not see: the inode alone shows it.
    unseen: bool = false,
    /// A name of the file it frees could have gone unseen; and the freeing began with the removal.
    doubt: bool = false,
    with_removal: bool = false,
    fact: ?u32 = null,
};

/// What a file's acts made of its names.
const Named = struct {
    /// The acts that made those it has.
    names: ActSet = .empty,
    made: ?u8 = null,
    /// The act that left it with none.
    bare: ?u8 = null,
    /// The first transaction of its freeing, how many there were, and whether that was all.
    freed_by: ?u8 = null,
    steps: u8 = 0,
    done: bool = false,
};

const Item = struct { act: ?u8, run: T.RunId, pser: T.Serial, n: Number, body: T.Body };

const Line = union(enum) {
    add,
    fact: u8,
    cp: struct { cp: u8, taken: bool },
    gap,
};

const Cp = struct {
    par: ?u8,
    hist: ActSet,
    gk: u64,
    kq: Number,
    tx: T.Tid,
    paged: T.Tid,
    moment: T.Moment,
    /// Acts made before the moment.
    acts: u8,
    start: Start,
    /// The kernel's number below which every report had been drained when its line was written, or came
    /// before the moment: those the matcher can keep with it.
    told_to: Number = 0,
    /// Of those, the ones of a transaction under way, which its memory holds and its disk does not, and the
    /// connections whose packet was leaving.
    held: ActSet,
    leaving: ActSet,
    /// The writes a sync had brought to the disk.
    synced: ActSet,
    taken_line: ?u32 = null,

    /// The acts its disk shows, and the boundary's lines.
    fn landed(self: *const Cp) ActSet {
        return self.hist.differenceWith(self.held);
    }
};

/// A moment past which an act of before it can still show: the last transaction begun by then, the time of
/// the first commit from that one on, and the kernel's number; and of one a restore went back to, the last
/// connection begun by when no packet from before it was sent again, and its checkpoint.
const Start = struct { begun: T.Tid, kq: Number, time: ?u64 = null, packets_to: ?u64 = null, cp: u8 = 0 };

const Op = union(enum) {
    none,
    cp: u8,
    restore: struct { to: u8, saved: bool, held: ActSet, leaving: ActSet },
};

pub const Action = union(enum) {
    write: struct { run: T.RunId, hidden: bool, net: bool },
    udp: struct { run: T.RunId, hidden: bool = false },
    create: T.RunId,
    chmod: struct { run: T.RunId, target: u8 },
    link: struct { run: T.RunId, target: u8, hidden: bool = false },
    /// A run writes another run's file; `B` may hide it.
    share: struct { run: T.RunId, target: u8, hidden: bool = false },
    /// A run writes a file, and its data waits in memory; `grows`: past its end.
    dirty: struct { run: T.RunId, target: u8, grows: bool = false },
    /// A run writes a page of a file in place and syncs it, while the transaction before that of the write is
    /// being committed: the page lands with that one, and its transaction has begun.
    page: struct { run: T.RunId, target: u8 },
    /// A run sets the size of a file to a length inside a block, whose rest the kernel zeroes.
    trim: struct { run: T.RunId, target: u8 },
    /// The data of the target's file that waits lands.
    land: u8,
    /// More data lands of the last write of the target's file, some of which landed before: Linux writes a
    /// file back in parts, and a commit fell between two.
    rest: u8,
    /// The next act on the disk is of the transaction the guest was in at a checkpoint.
    go_on,
    /// `B` writes the target's block through the disk device.
    raw: u8,
    /// `B` changes the mode of the target's file by writing its inode block.
    meta: u8,
    /// The target's run syncs its file.
    sync: u8,
    /// A name of the target's file is removed, the last made or the first; the inode is freed with it
    /// when it was the last and `at_once`.
    unlink: struct { run: T.RunId, target: u8, first: bool, hidden: bool = false, at_once: bool = false },
    /// A temporary file: removed within its transaction, and then closed too or held open. Made with no
    /// report, it can be removed by the other run in the open (`taken`).
    temp: struct { run: T.RunId, held: bool, hidden: bool = false, taken: bool = false },
    free: struct { target: u8, step: Step },
    /// The target's file changes in three parts; with `hidden`, `B` changes one of them.
    parts: struct { run: T.RunId, target: u8, hidden: bool = false },
    /// The disk source forgets the blocks of a directory, by its place in `Options.dirs`.
    forget: u1,
    /// `B` attaches to `A`'s process with `ptrace`.
    touch,
    /// A run's process makes another, that acts in nothing and may end at once.
    spawn: struct { run: T.RunId, ends: bool },
    /// The helper starts a run whose launch never comes.
    launch,
    claim: u8,
    flood,
    drain,
    emit_fact,
    emit_net,
    reconcile,
    decide,
    /// A checkpoint's moment, with so many of the last transactions under way.
    cp_moment: u8,
    cp_line,
    restore_begin: struct { to: u8, open: u8 = 0 },
    restore_save,
    restore_commit,
    crash,
    restart,
};

/// What the runs met; the gate fails a run that never met one of them.
pub const Coverage = struct {
    matched: u64 = 0,
    gap: u64 = 0,
    no_report: u64 = 0,
    several_runs: u64 = 0,
    restores: u64 = 0,
    crashes: u64 = 0,
    reconciled: u64 = 0,
    claims: u64 = 0,
    lost_reports: u64 = 0,
    net_facts: u64 = 0,
    udp_facts: u64 = 0,
    creates: u64 = 0,
    chmods: u64 = 0,
    links: u64 = 0,
    shares: u64 = 0,
    hidden_shares: u64 = 0,
    dirties: u64 = 0,
    raws: u64 = 0,
    metadata_raws: u64 = 0,
    syncs: u64 = 0,
    touches: u64 = 0,
    unverified_touched: u64 = 0,
    acts_past_a_moment: u64 = 0,
    no_fault_histories: u64 = 0,
    /// Reports and facts the matcher let go of once settled, and those it had no room for.
    reports_let_go: u64 = 0,
    facts_let_go: u64 = 0,
    reports_refused: u64 = 0,
    reports_forgotten: u64 = 0,
    facts_left_out: u64 = 0,
    unlinks: u64 = 0,
    temporary: u64 = 0,
    taken: u64 = 0,
    freeings: u64 = 0,
    long_freeings: u64 = 0,
    freeings_in_doubt: u64 = 0,
    unseen_names: u64 = 0,
    parts: u64 = 0,
    hidden_parts: u64 = 0,
    spawns: u64 = 0,
    launches: u64 = 0,
    grown: u64 = 0,
    landings: u64 = 0,
    rests: u64 = 0,
    trims: u64 = 0,
    /// Data written before a restored checkpoint that landed after it, or whose report was lost.
    older_landings: u64 = 0,
    lost_landings: u64 = 0,
    /// Acts under way at a restored checkpoint, packets sent again, and acts a restore cut short.
    under_way: u64 = 0,
    packets_again: u64 = 0,
    never_landed: u64 = 0,
    went_on: u64 = 0,
    pages_ahead: u64 = 0,
    ahead_gaps: u64 = 0,
    hidden_connections: u64 = 0,
    // How many histories met each table with no place left; the reports' and the facts' are above.
    full_commits: u64 = 0,
    full_processes: u64 = 0,
    full_launches: u64 = 0,
    full_counts: u64 = 0,
    full_gaps: u64 = 0,
    full_moments: u64 = 0,
    full_marks: u64 = 0,
    full_files: u64 = 0,
    full_raws: u64 = 0,
    full_skips: u64 = 0,
    full_history: u64 = 0,
    full_turns: u64 = 0,
    full_high: u64 = 0,
    full_lists: u64 = 0,
    full_answers: u64 = 0,
    full_runs: u64 = 0,

    fn add(self: *Coverage, o: Coverage) void {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| @field(self, name) += @field(o, name);
    }

    pub fn hole(self: *const Coverage) ?[]const u8 {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| {
            if (@field(self, name) == 0) return name;
        }
        return null;
    }
};

pub fn World(comptime planted: Planted, comptime size: matcher.Size) type {
    return struct {
        const Self = @This();
        const M = matcher.MatcherSized(planted.ofMatcher(), size);
        /// A twin with room for every history, which lets nothing go.
        const Once = matcher.MatcherOf(planted.ofMatcher());
        const is_tight = size.reports < roomy.reports;

        m: *M,
        /// A twin fed every input of `m` that decides only once the faults stop, and where a restore
        /// does: an opinion, of a fact or of a report, never depends on when `decide` runs.
        once: *Once,
        opts: Options,
        up: bool = true,
        // Guest state a restore takes back: file keys, transactions, the kernel's next number.
        gk: u64 = 1,
        kq: Number = 0,
        tx: T.Tid = 1,
        /// The last transaction a page written in place joined, which has begun by that.
        paged: T.Tid = 0,
        /// The boundary's last number: outside, never goes back.
        boundary: u64 = 0,
        disk_line: u64 = 1000,
        /// Every act of the branch the computer is on.
        hist: ActSet = .empty,
        window_lo: Number = 0,
        /// The writes a sync brought to the disk.
        synced: ActSet = .empty,
        /// The transaction the guest was in at the last checkpoint or restore, while no other began and no
        /// fact of it came; and whether the next act is of it.
        under_way: ?T.Tid = null,
        goes_on: bool = false,
        /// The first transaction of those a paused guest never committed.
        cut_at: ?T.Tid = null,
        acts: [max_acts]Act = undefined,
        act_len: u8 = 0,
        ring: [max_ring]Item = undefined,
        ring_len: u32 = 0,
        losses: [max_emits]Number = undefined,
        loss_counts: [max_emits]Count = undefined,
        loss_rings: [max_emits]T.Ring = undefined,
        loss_len: u32 = 0,
        /// Every report that reached the ring.
        told: [max_reports]struct { count: Count, n: Number, body: T.Body } = undefined,
        told_len: u32 = 0,
        losses_told: u32 = 0,
        inflight: [max_acts]u8 = undefined,
        inflight_len: u32 = 0,
        ninflight: [max_acts]u8 = undefined,
        ninflight_len: u32 = 0,
        lostf: [max_acts]u8 = undefined,
        lostf_len: u32 = 0,
        rec: [max_lines]Line = undefined,
        rec_len: u32 = 1,
        cps: [max_cps]Cp = undefined,
        cp_len: u8 = 0,
        at: ?u8 = null,
        op: Op = .none,
        restores: u32 = 0,
        crashes: u32 = 0,
        claims: u32 = 0,
        floods: u32 = 0,
        touches: u32 = 0,
        /// Every report about a file that reached the ring: a later act of another run on the
        /// file, in the transactions its account reaches, is claimed by it.
        said: [max_emits]struct { count: Count, run: T.RunId, key: u64, tid: T.Tid, reach: T.Tid, n: Number, synced: T.Tid } = undefined,
        said_len: u32 = 0,
        raws: u32 = 0,
        syncs: u32 = 0,
        /// Where each touch of `A`'s process the ring kept was numbered.
        touched_at: [4]struct { count: Count, n: Number } = undefined,
        touched_len: u32 = 0,
        /// How many acts there were when the disk source forgot each of `Options.dirs`; null while it sees
        /// it.
        forgot_at: [2]?u8 = @splat(null),
        forgets: u32 = 0,
        /// By count, whether it ever forgot one in it: what is decided after knows less.
        forgot_in: [T.limits.counts]bool = @splat(false),
        /// By count, the checkpoint a restore opened it at.
        starts: [T.limits.counts]?Start = @splat(null),
        /// The time given last in the open count, and its last transaction applied.
        clock: ?u64 = null,
        applied: T.Tid = 0,
        // What earlier steps saw, for the step laws.
        seen_rec: [max_lines]Line = undefined,
        seen_rec_len: u32 = 0,
        seen_facts: [max_acts]matcher.match.KeptFact = undefined,
        seen_fact_len: u32 = 0,
        /// The act of each fact given, and its line, count and mark.
        given: [max_acts]struct { act: u8, line: u64, count: Count, mark: Number } = undefined,
        given_len: u32 = 0,
        /// The opinions taken so far, by the place of the fact or the report among all given.
        taken: [max_acts]?T.FactOpinion = @splat(null),
        taken_reports: [max_reports]?T.ReportOpinion = @splat(null),
        /// The first opinion taken that breaks a law by itself.
        wrong: ?Violation = null,
        seen_opinions: [max_acts]?T.FactOpinion = @splat(null),
        receipts: [max_cps][max_cps]?ActSet = @splat(@splat(null)),
        cov: Coverage = .{},
        spawns: u32 = 0,
        launches: u32 = 0,
        /// The tables that had no place left at some time.
        met: struct {
            full_commits: bool = false,
            full_processes: bool = false,
            full_launches: bool = false,
            full_counts: bool = false,
            full_gaps: bool = false,
            full_moments: bool = false,
            full_marks: bool = false,
            full_files: bool = false,
            full_raws: bool = false,
            full_skips: bool = false,
            full_history: bool = false,
            full_turns: bool = false,
            full_high: bool = false,
            full_lists: bool = false,
            full_answers: bool = false,
            full_runs: bool = false,
        } = .{},
        step: u64 = 0,

        pub fn init(gpa: std.mem.Allocator, opts: Options) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const m = try gpa.create(M);
            errdefer gpa.destroy(m);
            const once = try gpa.create(Once);
            errdefer gpa.destroy(once);
            self.m = m;
            self.once = once;
            try self.reset(opts);
            return self;
        }

        pub fn reset(self: *Self, opts: Options) !void {
            std.debug.assert(opts.ring >= 1 and opts.ring <= max_ring);
            const m = self.m;
            const once = self.once;
            self.* = .{ .m = m, .once = once, .opts = opts };
            try self.m.init(root_dev, 0, 7);
            try self.once.init(root_dev, 0, 7);
            self.rec[0] = .add;
            // The helper puts a value in each run's launch; the launches are reported first.
            inline for (.{ self.m, self.once }) |x| {
                try x.procs.launch(run_a, "A", "value-of-a");
                try x.procs.launch(run_b, "B", "value-of-b");
            }
            try self.launch(100, "/usr/local/bin/ravine-run\x00--token\x00value-of-a\x00A\x00sh\x00");
            try self.launch(200, "/usr/local/bin/ravine-run\x00--token\x00value-of-b\x00B\x00sh\x00");
            try self.both("drained", .{ self.m.count(), self.kq });
            self.window_lo = self.kq;
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.destroy(self.once);
            gpa.destroy(self.m);
            gpa.destroy(self);
        }

        /// Gives `m` and its twin the same input.
        fn both(self: *Self, comptime name: []const u8, args: anytype) !void {
            _ = try @call(.auto, @field(M, name), .{self.m} ++ args);
            _ = try @call(.auto, @field(Once, name), .{self.once} ++ args);
        }

        /// The same for a report: one there is no room for is counted lost, as the helper does.
        fn reported(self: *Self, r: T.Report) !void {
            try self.once.report(r);
            self.m.report(r) catch |err| switch (err) {
                error.TooMany => {
                    if (!is_tight) return err;
                    self.cov.reports_refused += 1;
                    if (r.body == .blkwrite and self.m.report_len < size.reports) self.met.full_raws = true;
                    try self.m.lost(r.count, T.Ring.of(r.body), r.n, 1);
                },
                else => return err,
            };
        }

        /// Takes the opinions `m` wrote since the last time, as the helper does, and has it let go.
        fn take(self: *Self) !void {
            var at = self.m.untaken();
            while (self.m.next(&at)) |x| switch (x) {
                .fact => |f| {
                    // A fact is known by its line: a row of facts left out can name the lines
                    // between them too, and then takes a place for each.
                    const i = for (self.given[0..self.given_len], 0..) |g, i| {
                        if (g.line == f.line) break i;
                    } else {
                        if (!is_tight or !f.opinion.eql(.{ .unattributed = .gap })) self.wrong = self.wrong orelse fail(.epistemic_separation, self.step, "an opinion of no fact", .{});
                        continue;
                    };
                    if (!is_tight and i != f.index) self.wrong = self.wrong orelse fail(.epistemic_separation, self.step, "fact {d}'s opinion names line {d}, fact {d}'s", .{ f.index, f.line, i });
                    if (self.taken[i] != null) self.wrong = self.wrong orelse fail(.opinions_final, self.step, "fact {d} has a second opinion", .{i});
                    self.taken[i] = f.opinion;
                },
                .report => |r| {
                    if (r.index >= max_reports or self.taken_reports[r.index] != null) {
                        self.wrong = self.wrong orelse fail(.opinions_final, self.step, "report {d} has a second opinion", .{r.index});
                        continue;
                    }
                    self.taken_reports[r.index] = r.opinion;
                },
            };
            self.m.took(at);
            const reports = self.m.report_live;
            const facts = self.m.fact_len;
            const was = self.m.forgotten[self.m.current];
            try self.m.letGo();
            self.cov.reports_let_go += reports - self.m.report_live;
            self.cov.facts_let_go += facts - self.m.fact_len;
            const now = self.m.forgotten[self.m.current];
            if (!std.meta.eql(was.file, now.file) or was.connection != now.connection) self.cov.reports_forgotten += 1;
        }

        fn launch(self: *Self, pser: T.Serial, argv: []const u8) !void {
            try self.reported(.{ .count = self.m.count(), .n = self.kq, .pser = 1, .body = .{ .fork = .{ .child = pser } } });
            self.kq += 1;
            try self.reported(.{ .count = self.m.count(), .n = self.kq, .pser = pser, .body = .{ .exec = .{ .argv = try .of(argv) } } });
            self.kq += 1;
        }

        // --- guards ------------------------------------------------------------------------

        /// The guest runs except while a restore pauses it; it runs on past a checkpoint's
        /// moment.
        fn guestRuns(self: *const Self) bool {
            // With no fault the ring never fills: the guest waits for the helper to drain it.
            if (self.opts.no_fault and self.ring_len + 1 >= self.opts.ring) return false;
            return switch (self.op) {
                .none, .cp => true,
                .restore => false,
            };
        }

        /// Acts made before the moment of the checkpoint under way: their facts land before its
        /// line, and the facts of later ones wait for it.
        fn momentActs(self: *const Self) ?u8 {
            return switch (self.op) {
                .cp => |c| self.cps[c].acts,
                .none, .restore => null,
            };
        }

        fn mayDeliver(self: *const Self, act: u8) bool {
            return switch (self.op) {
                .cp => |c| act < self.cps[c].acts and !self.cps[c].held.isSet(act),
                .none, .restore => true,
            };
        }

        /// Whether every fact of before checkpoint `c`'s moment came, but for those of what was under way.
        fn flushedBefore(self: *const Self, c: u8) bool {
            for ([_][]const u8{ self.inflight[0..self.inflight_len], self.ninflight[0..self.ninflight_len], self.lostf[0..self.lostf_len] }) |list| {
                for (list) |a| if (a < self.cps[c].acts and !self.cps[c].held.isSet(a)) return false;
            }
            return true;
        }

        /// The acts of the last `open` transactions, those no fact came of. One a crash lost was committed.
        fn underWay(self: *const Self, open: u8) ActSet {
            var first = self.tx -| open;
            var set: ActSet = .empty;
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (!o.kind.boundary() and self.hist.isSet(oi) and o.fact != null) first = @max(first, o.tid + 1);
            }
            for (self.lostf[0..self.lostf_len]) |a| first = @max(first, self.acts[a].tid + 1);
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (!o.kind.boundary() and self.hist.isSet(oi) and o.fact == null and o.tid >= first) set.set(oi);
            }
            return set;
        }

        /// The connections whose first packet the memory can still send again: a TCP socket's soon after it
        /// was made, a UDP socket's next one however late.
        fn leaving(self: *const Self) ActSet {
            var set: ActSet = .empty;
            for (self.ninflight[0..self.ninflight_len]) |a| {
                const act = &self.acts[a];
                if (act.kind == .udp or self.timeOf(self.tx) - self.timeOf(act.tid) <= matcher.match.write_window_ns / 2) set.set(a);
            }
            return set;
        }

        /// The writes of file `key` whose data waits in memory, with no sync since.
        fn waiting(self: *const Self, key: u64) ActSet {
            var set: ActSet = .empty;
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or !self.hist.isSet(oi)) continue;
                switch (o.kind) {
                    .dirty => if (!self.synced.isSet(oi)) set.set(oi),
                    .write, .share, .land => set = .empty,
                    .tcp, .udp, .create, .chmod, .link, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                }
            }
            return set;
        }

        /// The last write of file `key`, when all that waited landed since it, some of its data can have been
        /// left, and it was made in the open.
        fn restOf(self: *const Self, key: u64) ?u8 {
            if (self.waiting(key).count() > 0) return null;
            var last: ?u8 = null;
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or !self.hist.isSet(oi)) continue;
                switch (o.kind) {
                    .write, .share, .dirty => if (!o.trims) {
                        last = @intCast(oi);
                    },
                    .tcp, .udp, .create, .chmod, .link, .land, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                }
            }
            const w = last orelse return null;
            const act = &self.acts[w];
            if (act.hidden or self.synced.isSet(w) or self.landsAt(self.tx) -| self.timeOf(act.tid) > matcher.match.write_window_ns) return null;
            return w;
        }

        /// When the data that lands with transaction `tid` does: soon after the commit before it, for which no
        /// transaction has to run.
        fn landsAt(self: *const Self, tid: T.Tid) u64 {
            return self.timeOf(tid -| 1);
        }

        /// Whether data of the file act `i` made waits, and none for longer than the kernel keeps it.
        fn canLand(self: *const Self, i: u8) bool {
            if (!self.isFile(i, false)) return false;
            const set = self.waiting(self.acts[i].key);
            var it = set.iterator(.{});
            while (it.next()) |w| {
                if (self.landsAt(self.tx) -| self.timeOf(self.acts[w].tid) > matcher.match.write_window_ns) return false;
            }
            return set.count() > 0;
        }

        /// Whether an act of kind `kind` on file `key` would go on in a transaction with another act on the file
        /// that the disk does not show beside it as the world tells them: two that make and remove one name, or
        /// the inode. Nor does a write go on where data of the file landed: the landing ends the account of
        /// every write of its transaction, the later ones too.
        fn clashes(self: *const Self, kind: Kind, key: u64) bool {
            // A page's write changed the inode in the transaction that runs: where names are not seen, that one
            // change is all that shows of one made or removed in it too.
            if (self.paged == self.tx and (kind == .link or kind == .unlink) and (self.forgot_at[0] != null or self.forgot_at[1] != null)) {
                for (self.acts[0..self.act_len], 0..) |*o, oi| if (o.ahead and o.key == key and o.tid + 1 == self.tx and self.hist.isSet(oi)) return true;
            }
            if (!self.goes_on) return false;
            // Where names are not seen, the inode's one change is all that shows of them.
            if ((kind == .link or kind == .unlink) and (self.forgot_at[0] != null or self.forgot_at[1] != null)) return true;
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or !self.hist.isSet(oi) or o.kind.boundary() or o.tid != self.under_way.?) continue;
                // A name hidden there leaves no report of the file in it standing, by the plan's rule; and of
                // one the disk source does not see, the inode's one change is all that shows.
                if ((o.hidden or o.unseen) and (o.kind == .link or o.kind == .unlink)) return true;
                if (switch (o.kind) {
                    .link => kind == .link or kind == .unlink or kind == .free,
                    .unlink => kind == .link or kind == .unlink,
                    .create, .unnamed => kind == .unlink or kind == .free,
                    .free => kind == .free,
                    .write, .share, .land => kind == .dirty,
                    .raw => kind == .share or kind == .land,
                    // Each fact of the world says a mode of its own, where one inode has one.
                    .chmod => kind == .dirty or kind == .link or kind == .unlink or kind == .free,
                    .parts => kind == .dirty or kind == .link or kind == .unlink or kind == .free or kind == .parts,
                    .dirty, .meta, .slot, .tcp, .udp => false,
                }) return true;
            }
            return false;
        }

        fn flushed(self: *const Self) bool {
            return self.inflight_len == 0 and self.ninflight_len == 0 and self.lostf_len == 0;
        }

        pub fn enabled(self: *const Self, a: Action) bool {
            return switch (a) {
                .write => |w| self.guestRuns() and self.act_len < max_acts and (!w.hidden or w.run == run_b),
                .udp => |u| self.guestRuns() and self.act_len < max_acts and (!u.hidden or u.run == run_b),
                .create => self.guestRuns() and self.act_len < max_acts,
                .land => |t| self.guestRuns() and self.act_len < max_acts and self.canLand(t) and !self.clashes(.land, self.acts[t].key),
                .go_on => self.guestRuns() and self.under_way != null and !self.goes_on,
                .chmod => |c| self.guestRuns() and self.act_len < max_acts and self.isFile(c.target, true) and !self.clashes(.chmod, self.acts[c.target].key),
                .link => |l| self.guestRuns() and self.act_len < max_acts and self.isFile(l.target, true) and self.acts[l.target].links < 2 and
                    (!l.hidden or (l.run == run_b and !self.goes_on)) and !self.clashes(.link, self.acts[l.target].key),
                .unlink => |u| self.guestRuns() and self.act_len + 1 < max_acts and self.isMade(u.target) and
                    self.named(self.acts[u.target].key).names.count() > 0 and (!u.hidden or u.run == run_b) and !self.clashes(.unlink, self.acts[u.target].key),
                .temp => |t| self.guestRuns() and self.act_len < max_acts and (!t.hidden or t.run == run_b),
                .free => |f| self.guestRuns() and self.act_len < max_acts and self.isMade(f.target) and blk: {
                    const n = self.named(self.acts[f.target].key);
                    break :blk n.bare != null and n.names.count() == 0 and !n.done and n.steps < 3 and !self.clashes(.free, self.acts[f.target].key) and (f.step == .last or (f.step == .going) == (n.steps == 0));
                },
                .parts => |p| self.guestRuns() and self.act_len < max_acts and self.isFile(p.target, true) and self.acts[p.target].kind == .create and !self.clashes(.parts, self.acts[p.target].key),
                .forget => |d| self.up and self.forgets < self.opts.max_forgets and self.forgot_at[d] == null,
                .share => |sh| self.guestRuns() and self.act_len < max_acts and self.isFile(sh.target, false) and self.acts[sh.target].run != sh.run and
                    (!sh.hidden or sh.run == run_b) and !self.clashes(.share, self.acts[sh.target].key),
                .rest => |t| self.guestRuns() and self.act_len < max_acts and !self.goes_on and self.isFile(t, false) and self.restOf(self.acts[t].key) != null,
                .trim => |x| self.guestRuns() and self.act_len < max_acts and !self.goes_on and self.isFile(x.target, false),
                .page => |p| self.guestRuns() and self.act_len < max_acts and self.isFile(p.target, false) and !self.goes_on,
                .dirty => |d| self.guestRuns() and self.act_len < max_acts and self.isFile(d.target, false) and !self.clashes(.dirty, self.acts[d.target].key),
                // A raw write over a block whose writeback has not landed leaves the write's
                // account open, and every later write of the file shared with it; the matcher's
                // tests hold that case, and here a raw write comes after the file's facts landed.
                .raw => |t| self.guestRuns() and self.act_len < max_acts and self.raws < self.opts.max_raws and
                    self.isFile(t, false) and self.allLanded(self.acts[t].key),
                // As for `raw`: a raw write is spent on the first commit after it that touches its
                // block, so it comes after the file's facts landed.
                .meta => |t| self.guestRuns() and self.act_len < max_acts and self.raws < self.opts.max_raws and
                    self.isFile(t, true) and self.allLanded(self.acts[t].key),
                .sync => |t| self.guestRuns() and self.syncs < self.opts.max_syncs and self.isFile(t, false),
                .touch => self.guestRuns() and self.touches < self.opts.max_touches,
                // The kernel's ring of processes is another than that of files: a flood of the one fills
                // none of the other, so no report of a process made here is lost.
                .spawn => self.guestRuns() and self.spawns < self.opts.max_spawns and self.ring_len + 2 <= self.opts.ring,
                .launch => self.up,
                .claim => |i| self.guestRuns() and self.claims < self.opts.max_claims and i < self.act_len and
                    self.acts[i].run == run_a and !self.acts[i].kind.boundary() and self.hist.isSet(i),
                .flood => self.guestRuns() and self.floods < self.opts.max_floods,
                .drain => self.up and self.ring_len > 0,
                .emit_fact => self.up and self.inflight_len > 0 and self.mayDeliver(self.inflight[0]),
                .emit_net => self.up and self.ninflight_len > 0 and self.mayDeliver(self.ninflight[0]),
                .reconcile => self.up and self.lostf_len > 0 and self.mayDeliver(self.lostf[0]),
                .decide => self.up,
                .cp_moment => |open| self.up and self.op == .none and self.cp_len < max_cps and open <= 2,
                .cp_line => switch (self.op) {
                    .cp => |c| self.up and if (planted == .line_waits_for_later_acts) self.flushed() else self.flushedBefore(c),
                    .none, .restore => false,
                },
                // One more where there are few counts, which then has none left.
                .restore_begin => |x| self.up and self.op == .none and self.restores < self.opts.max_restores + @intFromBool(is_tight) and
                    x.to < self.cp_len and self.cps[x.to].taken_line != null and self.cp_len < max_cps and x.open <= 2 and
                    self.act_len + self.cps[x.to].held.count() + self.cps[x.to].leaving.count() <= max_acts,
                .restore_save => switch (self.op) {
                    .restore => |r| self.up and !r.saved and self.flushed(),
                    .none, .cp => false,
                },
                .restore_commit => switch (self.op) {
                    .restore => |r| self.up and r.saved and self.flushed() and self.ring_len == 0,
                    .none, .cp => false,
                },
                .crash => self.up and self.crashes < self.opts.max_crashes and
                    (self.op != .none or self.inflight_len > 0 or self.ring_len > 0),
                .restart => !self.up,
            };
        }

        /// Whether act `i` made a file of the branch the computer is on: a `write` act, or with
        /// `created` a `create` act too.
        fn isFile(self: *const Self, i: u8, created: bool) bool {
            if (i >= self.act_len or !self.hist.isSet(i)) return false;
            return switch (self.acts[i].kind) {
                .write => true,
                .create => created and self.named(self.acts[i].key).names.count() > 0,
                .tcp, .udp, .chmod, .link, .share, .dirty, .land, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => false,
            };
        }

        /// Whether act `i` made a file of the branch the computer is on whose names are followed.
        fn isMade(self: *const Self, i: u8) bool {
            if (i >= self.act_len or !self.hist.isSet(i)) return false;
            return self.acts[i].kind == .create or self.acts[i].kind == .unnamed;
        }

        /// What the acts of the branch the computer is on made of the names of file `key`.
        fn named(self: *const Self, key: u64) Named {
            var n: Named = .{};
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or o.kind.boundary() or !self.hist.isSet(oi)) continue;
                const i: u8 = @intCast(oi);
                switch (o.kind) {
                    .create, .link => {
                        if (o.kind == .create) n.made = i;
                        n.names.set(i);
                    },
                    .unnamed => {
                        n.made = i;
                        n.bare = i;
                    },
                    .unlink => {
                        n.names.unset(o.of.?);
                        if (n.names.count() == 0) n.bare = i;
                    },
                    .free => {
                        if (n.freed_by == null) n.freed_by = i;
                        n.steps += 1;
                        if (o.step == .last) n.done = true;
                    },
                    .write, .tcp, .udp, .chmod, .share, .dirty, .land, .raw, .meta, .slot, .parts => {},
                }
            }
            return n;
        }

        /// Whether a name of file `key` stood in a directory after the disk source forgot it.
        fn couldGoUnseen(self: *const Self, key: u64) bool {
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or !self.hist.isSet(oi)) continue;
                const forgot = self.forgot_at[o.kind.dir() orelse continue] orelse continue;
                const removed = for (self.acts[0..self.act_len], 0..) |*x, xi| {
                    if (x.kind == .unlink and x.of.? == oi and self.hist.isSet(xi)) break xi;
                } else self.act_len;
                if (removed >= forgot) return true;
            }
            return false;
        }

        /// The name act `i` made.
        fn nameOf(self: *const Self, i: u8) !T.Entry {
            const o = &self.acts[i];
            return if (o.kind == .link) entryOf(self.opts.dirs[1], o.tid) else entryOf(self.opts.dirs[0], o.key);
        }

        fn allLanded(self: *const Self, key: u64) bool {
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key == key and !o.kind.boundary() and self.hist.isSet(oi) and o.fact == null and !o.never) return false;
            }
            return true;
        }

        // --- steps -------------------------------------------------------------------------

        /// The kernel puts a report in the ring, or counts it lost when the ring is full. Either
        /// way it takes a number.
        fn emit(self: *Self, act: ?u8, run: T.RunId, body: T.Body) bool {
            return self.emitBy(act, run, pserOf(run), body);
        }

        /// The same of a process that is not the run's first.
        fn emitBy(self: *Self, act: ?u8, run: T.RunId, pser: T.Serial, body: T.Body) bool {
            const n = self.kq;
            self.kq += 1;
            if (self.ring_len < self.opts.ring) {
                self.told[self.told_len] = .{ .count = self.m.count(), .n = n, .body = body };
                self.told_len += 1;
                self.ring[self.ring_len] = .{ .act = act, .run = run, .pser = pser, .n = n, .body = body };
                self.ring_len += 1;
                return true;
            }
            self.losses[self.loss_len] = n;
            self.loss_counts[self.loss_len] = self.m.count();
            self.loss_rings[self.loss_len] = T.Ring.of(body);
            self.loss_len += 1;
            self.cov.lost_reports += 1;
            return false;
        }

        /// What the helper tells the matcher whenever the engine runs: the losses the ring
        /// counted, how far the ring is drained, and how far the disk source delivered.
        fn helper(self: *Self) !void {
            while (self.losses_told < self.loss_len) : (self.losses_told += 1) {
                try self.both("lost", .{ self.loss_counts[self.losses_told], self.loss_rings[self.losses_told], self.losses[self.losses_told], 1 });
            }
            const through = if (self.ring_len > 0) self.ring[0].n else self.kq;
            try self.both("drained", .{ self.m.count(), through });
            if (self.m.mark_len == size.marks) self.met.full_marks = true;
            try self.both("mark", .{matcher.Mark{ .count = self.m.count(), .drained = through, .boundary = self.boundary }});
            if (self.starts[self.m.count()]) |*x| if (x.packets_to == null and x.time != null and self.clock.? -| x.time.? > matcher.match.packet_window_ns) {
                x.packets_to = self.boundary;
            };
            // The disk source and the comparer have delivered every commit below the oldest one
            // still in flight or lost.
            var next = self.tx;
            for (self.inflight[0..self.inflight_len]) |a| next = @min(next, self.acts[a].tid);
            for (self.lostf[0..self.lostf_len]) |a| next = @min(next, self.acts[a].tid);
            if (self.cut_at) |t| next = @min(next, t);
            try self.both("delivered", .{ self.m.count(), next - 1 });
        }

        fn fileOf(body: *const T.Body) ?u64 {
            return switch (body.*) {
                .name => |*x| x.file.ino,
                .setattr => |*x| x.file.ino,
                .write => |*x| x.file.ino,
                .fork, .exec, .exit, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .connect, .touch => null,
            };
        }

        fn fileKey(key: u64) T.FileKey {
            return .{ .dev = root_dev, .ino = key, .gen = 1 };
        }

        fn udpFlow(key: u64) T.Flow {
            return .{ .src = 0xffff_c0a8_7f02, .sport = @intCast(key), .dst = server, .dport = 53 };
        }

        fn entryOf(parent: u64, n: u64) !T.Entry {
            var buf: [24]u8 = undefined;
            return .{ .parent = parent, .name = try .of(try std.fmt.bufPrint(&buf, "f{d}", .{n})) };
        }

        fn modeOf(tid: T.Tid) u16 {
            return if (tid % 2 == 0) 0o600 else 0o640;
        }

        /// The last transaction begun: a page written in place begins the one its act's follows.
        fn lastBegun(self: *const Self) T.Tid {
            return if (self.paged == self.tx) self.tx else self.tx - 1;
        }

        /// A new act of `run` on `key`: a new transaction for a file, a new line for the boundary.
        fn newAct(self: *Self, run: T.RunId, kind: Kind, key: u64, hidden: bool, target: ?u8) u8 {
            const i = self.act_len;
            const goes_on = self.goes_on and !kind.boundary();
            const tid = if (goes_on) self.under_way.? else self.tx;
            self.acts[i] = .{ .run = run, .key = key, .tid = tid, .hidden = hidden, .kind = kind, .target = target, .lo = if (goes_on or self.paged == tid) self.windowOf(tid) else self.window_lo, .count = self.m.count() };
            self.act_len += 1;
            if (self.momentActs() != null) self.cov.acts_past_a_moment += 1;
            self.hist.set(i);
            const act = &self.acts[i];
            act.lifecycle_gap = self.lifecycleLossSeen();
            switch (kind) {
                .share, .raw => act.lands_a_data = hidden and self.waitsInMemory(run_a, key, i),
                .write, .tcp, .udp, .create, .chmod, .link, .dirty, .land, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
            }
            if (kind.dir()) |d| act.unseen = self.forgot_at[d] != null;
            if (!kind.boundary()) {
                for (self.said[0..self.said_len]) |x| {
                    if (x.count == self.m.count() and x.key == key and act.tid + 1 >= x.tid and act.tid <= x.reach) {
                        act.said_by |= @as(u8, 1) << @intCast(x.run);
                        if (x.run != run) act.claimed = true;
                    }
                }
            }
            act.touched = run == run_a and self.isTouched();
            if (kind.boundary()) {
                self.boundary += 1;
                act.boundary_n = self.boundary;
                self.ninflight[self.ninflight_len] = i;
                self.ninflight_len += 1;
            } else {
                if (goes_on) {
                    self.goes_on = false;
                    self.cov.went_on += 1;
                } else {
                    self.tx += 1;
                    self.under_way = null;
                }
                self.inflight[self.inflight_len] = i;
                self.inflight_len += 1;
            }
            return i;
        }

        /// Where the window of a fact of transaction `tid` starts: the kernel's number at the last checkpoint of
        /// the count that every transaction under way at is older than it, or where the count starts.
        fn windowOf(self: *const Self, tid: T.Tid) Number {
            var lo = if (self.starts[self.m.count()]) |x| x.kq else 0;
            for (self.cps[0..self.cp_len]) |*c| {
                if (c.moment.count == self.m.count() and c.start.begun < tid) lo = @max(lo, c.kq);
            }
            return lo;
        }

        /// Act `i`, which the memory of the checkpoint a restore went back to held, lands once more. `now` is
        /// what each of those is since.
        fn again(self: *Self, i: u8, now: *[max_acts]u8) void {
            const n = self.act_len;
            const o = &self.acts[i];
            self.acts[n] = .{
                .run = o.run,
                .key = o.key,
                .tid = o.tid,
                .hidden = o.hidden,
                .kind = o.kind,
                .target = if (o.target) |t| now[t] else null,
                .links = o.links,
                .lifecycle_gap = self.lifecycleLossSeen(),
                .lo = self.window_lo,
                .count = self.m.count(),
                .older = true,
                .of = if (o.of) |t| now[t] else null,
                .step = o.step,
                .grows = o.grows,
                .ahead = o.ahead,
                .rest = o.rest,
                .trims = o.trims,
                .with_removal = o.with_removal,
            };
            now[i] = n;
            self.act_len += 1;
            self.hist.set(n);
            if (o.kind.boundary()) {
                self.boundary += 1;
                self.acts[n].boundary_n = self.boundary;
                self.ninflight[self.ninflight_len] = n;
                self.ninflight_len += 1;
                self.cov.packets_again += 1;
            } else {
                self.inflight[self.inflight_len] = n;
                self.inflight_len += 1;
                self.cov.under_way += 1;
            }
        }

        /// Data of the writes `set` of the file act `t` made lands.
        fn landing(self: *Self, t: u8, set: ActSet, rest: bool) void {
            const last = &self.acts[set.findLastSet().?];
            const i = self.newAct(last.run, .land, last.key, false, t);
            const act = &self.acts[i];
            act.rest = rest;
            act.touched = last.touched;
            // Whether a report of the count is of what waited, and whether it was of one run alone.
            var known = false;
            var older = false;
            var it = set.iterator(.{});
            while (it.next()) |wi| {
                const x = &self.acts[wi];
                if (x.older or x.count != act.count) older = true else if (!x.lost) known = true;
                if (x.run != act.run or x.touched != act.touched) act.claimed = true;
            }
            act.holds_older = older;
            act.older = older and !known;
            act.lost = !older and !known;
            self.cov.landings += 1;
            if (older) self.cov.older_landings += 1;
            if (act.lost) self.cov.lost_landings += 1;
        }

        /// Whether act `a`, of before the checkpoint its count starts from, set only what the innocent run set
        /// again after it in the same transaction: the disk shows the last.
        fn setAgainByA(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            if (!act.older or act.grows or (act.kind != .dirty and act.kind != .chmod and act.kind != .parts and act.kind != .meta)) return false;
            for (self.acts[a + 1 .. self.act_len]) |*o| {
                // A part `B` changes in hiding stands beside those the innocent run says.
                if (o.key != act.key or (o.run != run_a and !(o.kind == .parts and o.hidden)) or o.tid != act.tid or o.count != act.count) continue;
                switch (o.kind) {
                    .dirty, .share, .chmod, .parts => return true,
                    .write, .tcp, .udp, .create, .link, .land, .raw, .meta, .unlink, .slot, .unnamed, .free => {},
                }
            }
            return false;
        }

        /// Whether hidden act `a`, or one that lands the rest of a write, lands data of the innocent run's too:
        /// some that waited in memory, or some written in its transaction.
        fn landsForA(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            if (act.lands_a_data) return true;
            switch (act.kind) {
                .write, .share, .raw => if (!act.hidden) return false,
                .land => if (!act.rest) return false,
                .tcp, .udp, .create, .chmod, .link, .dirty, .meta, .unlink, .slot, .unnamed, .free, .parts => return false,
            }
            for (self.acts[0..self.act_len]) |*o| {
                if (o.key != act.key or (o.tid != act.tid and !(o.ahead and o.tid + 1 == act.tid)) or o.count != act.count) continue;
                // Another of its own took the same data with it.
                if (o.lands_a_data) return true;
                if (o.run == run_a) switch (o.kind) {
                    .write, .share, .land => return true,
                    .tcp, .udp, .create, .chmod, .link, .dirty, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                };
            }
            return false;
        }

        /// Whether run `run` wrote file `key` before act `i` and its data did not land yet.
        fn waitsInMemory(self: *const Self, run: T.RunId, key: u64, i: u8) bool {
            var waits = false;
            for (self.acts[0..i], 0..) |*o, oi| {
                if (o.key != key or !self.hist.isSet(oi)) continue;
                switch (o.kind) {
                    .dirty => if (o.run == run) {
                        waits = true;
                    },
                    .write, .share, .land => waits = false,
                    .tcp, .udp, .create, .chmod, .link, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                }
            }
            return waits;
        }

        /// Whether the lifecycle ring lost a report in the past of the branch the computer is on.
        fn lifecycleLossSeen(self: *const Self) bool {
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, c, ring| {
                switch (ring) {
                    .lifecycle => if (self.m.counts.visible(self.m.count(), c, n)) return true,
                    .act => {},
                }
            }
            return false;
        }

        /// A report of `run` about `key`, naming transaction `tid`, reached the ring: every act of
        /// another run on that file in the transactions its account can reach, from the one
        /// before to `reach`, is claimed.
        fn claimOthers(self: *Self, run: T.RunId, key: u64, tid: T.Tid, reach: T.Tid) void {
            if (self.said_len < self.said.len) {
                // A sync's reach is that of the writes before it.
                var n = self.kq - 1;
                if (tid == 0) for (self.said[0..self.said_len]) |x| {
                    if (x.count == self.m.count() and x.key == key) n = @min(n, x.n);
                };
                self.said[self.said_len] = .{ .count = self.m.count(), .run = run, .key = key, .tid = tid, .reach = reach, .n = n, .synced = if (tid == 0) self.lastBegun() else 0 };
                self.said_len += 1;
            }
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or o.kind.boundary() or !self.hist.isSet(oi)) continue;
                if (o.tid + 1 >= tid and o.tid <= reach) {
                    o.said_by |= @as(u8, 1) << @intCast(run);
                    if (o.run != run) o.claimed = true;
                }
            }
        }

        /// How far the account of a report naming `tid` reaches: the commits within a write's
        /// window by their times, one more whose data landed within it, and a create's.
        fn reachOf(self: *const Self, tid: T.Tid) T.Tid {
            return tid + @as(T.Tid, @intCast(matcher.match.write_window_ns / self.opts.commit_ns)) + 1 + matcher.match.create_window;
        }

        /// When commit `tid` committed: a restore takes transactions back, and their times with
        /// them.
        fn timeOf(self: *const Self, tid: T.Tid) u64 {
            return @as(u64, tid) * self.opts.commit_ns;
        }

        /// The first block of the filesystem's own, past every file's data block.
        fn inodeBlock(key: u64) u64 {
            return (1 << 20) + key;
        }

        /// Notes on what run `run` did to the file before that its report of act `i` can account for it too, and
        /// is not the run's alone: its process was `touched` by then, or a process report was lost.
        fn goesOn(self: *Self, i: u8, run: T.RunId, touched: bool) void {
            const act = &self.acts[i];
            const tid = act.tid + @intFromBool(act.ahead);
            if (touched or act.lifecycle_gap) for (self.acts[0..i], 0..) |*o, oi| {
                if (o.run != run or o.key != act.key or !self.hist.isSet(oi)) continue;
                if (o.tid + 1 == tid) switch (o.kind) {
                    .write, .share, .land => o.lands_next = true,
                    .tcp, .udp, .create, .chmod, .link, .dirty, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                };
                const next = o.kind == .dirty and o.tid + 1 == act.tid and switch (act.kind) {
                    .write, .share, .dirty => true,
                    .tcp, .udp, .create, .chmod, .link, .land, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => false,
                };
                if (!next and o.tid != act.tid) continue;
                if (touched) o.touched_next = true;
                if (act.lifecycle_gap) o.unknown_next = true;
            };
        }

        /// Whether another process touched `A`'s, in the past of the branch the computer is on.
        fn isTouched(self: *const Self) bool {
            for (self.touched_at[0..self.touched_len]) |t| {
                if (self.m.counts.visible(self.m.count(), t.count, t.n)) return true;
            }
            return false;
        }

        /// Emits the report of act `i`, unless it is hidden.
        fn report(self: *Self, i: u8, body: T.Body) void {
            const act = &self.acts[i];
            if (act.hidden) return;
            if (self.emit(i, act.run, body)) {
                const tid = act.tid + @intFromBool(act.ahead);
                self.claimOthers(act.run, act.key, tid, self.reachOf(tid));
                self.goesOn(i, act.run, act.touched);
            } else act.lost = true;
        }

        /// Run `run` syncs file `key`, which makes the last transaction begun commit when it has to.
        fn sync(self: *Self, run: T.RunId, key: u64) void {
            const body: T.Body = .{ .sync = .{ .file = fileKey(key), .next_tid = self.lastBegun(), .head = self.kq } };
            // A sync stretches the accounts of the writes before it to the transaction it committed: of every
            // run that wrote the file, not of the one that synced it alone.
            if (self.emit(null, run, body)) {
                const reach = @max(self.tx, self.reachOf(self.tx));
                const other = if (run == run_a) run_b else run_a;
                const wrote = for (self.said[0..self.said_len]) |x| {
                    if (x.count == self.m.count() and x.run == other and x.key == key) break true;
                } else false;
                self.claimOthers(run, key, 0, reach);
                if (wrote) self.claimOthers(other, key, 0, reach);
            }
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key == key and self.hist.isSet(oi)) self.synced.set(oi);
            }
            self.cov.syncs += 1;
        }

        fn append(self: *Self, l: Line) void {
            self.rec[self.rec_len] = l;
            self.rec_len += 1;
        }

        /// How many names the file of act `a` has once its transaction is applied, for one whose names are
        /// followed.
        fn linksAt(self: *const Self, a: u8) ?u16 {
            const act = &self.acts[a];
            if (!self.opts.links_said) return null;
            var n: ?u16 = null;
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != act.key or o.kind.boundary() or !self.hist.isSet(oi) or o.tid > act.tid) continue;
                switch (o.kind) {
                    .create => n = 1,
                    .unnamed, .slot => n = 0,
                    .link => n = (n orelse return null) + 1,
                    .unlink => n = (n orelse return null) - 1,
                    .write, .tcp, .udp, .chmod, .share, .dirty, .land, .raw, .meta, .free, .parts => {},
                }
            }
            return n;
        }

        /// A fact lands in the record, with the count the helper has open and its mark.
        fn deliverFact(self: *Self, a: u8) !void {
            const act = &self.acts[a];
            const index = self.m.nextFact();
            // The disk source and the boundary number their lines apart.
            const line: u64 = if (act.kind.boundary()) act.boundary_n else self.disk_line;
            if (!act.kind.boundary()) self.disk_line += 1;
            const left_out = self.m.skip_len;
            const key = fileKey(act.key);
            const links = self.linksAt(a);
            if (!act.kind.boundary()) {
                self.clock = @max(self.clock orelse 0, self.timeOf(act.tid));
                self.applied = @max(self.applied, act.tid);
                if (self.under_way) |t| if (t <= act.tid) {
                    self.under_way = null;
                    self.goes_on = false;
                };
                if (self.starts[self.m.count()]) |*x| self.time(x);
                for (self.cps[0..self.cp_len]) |*c| {
                    if (c.moment.count == self.m.count() and c.taken_line != null) self.time(&c.start);
                }
            }
            switch (act.kind) {
                .tcp => {
                    try self.both("connection", .{ self.m.count(), self.kq, line, T.Connection{
                        .proto = .tcp,
                        .flow = .{ .dst = server, .dport = 443 },
                        .isn = @intCast(act.key),
                        .boundary_n = act.boundary_n,
                    } });
                    self.cov.net_facts += 1;
                },
                .udp => {
                    try self.both("connection", .{ self.m.count(), self.kq, line, T.Connection{ .proto = .udp, .flow = udpFlow(act.key), .boundary_n = act.boundary_n } });
                    self.cov.udp_facts += 1;
                },
                .write, .share, .land, .raw => {
                    var f: T.FileFact = .{ .op = .write, .file = key };
                    f.ranges[0] = .{ .start = act.key, .len = 1 };
                    f.range_count = 1;
                    inline for (.{ self.m, self.once }) |x| x.landsAt(self.landsAt(act.tid));
                    try self.both("fact", .{ self.m.count(), 0, line, &f });
                    try self.both("applied", .{ self.m.count(), act.tid });
                    try self.both("flush", .{ self.m.count(), self.kq, self.timeOf(act.tid), act.tid });
                },
                .create, .unnamed => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .create, .file = key, .links = links, .mode = 0o644, .entry = if (act.unseen or act.kind == .unnamed) null else try self.nameOf(a) }} }),
                .slot => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .change, .file = key, .links = links, .what = .{ .mode = true, .mtime = true }, .beside = .{ .freed = true, .unused = true, .time = true } }} }),
                .free => {
                    const said = planted != .going_unsaid or act.step != .middle;
                    try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{
                        .op = .change,
                        .file = key,
                        .links = links,
                        .what = .{ .size = act.step == .going, .mtime = act.step == .last },
                        .beside = .{ .freed = said, .time = act.step == .last },
                    }} });
                },
                .parts => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .change, .file = key, .links = links, .what = .{ .mode = true, .mtime = true }, .beside = .{ .time = true, .owner = true }, .mode = modeOf(act.tid) }} }),
                .dirty => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .change, .file = key, .links = links, .what = .{ .mtime = true, .size = act.grows }, .mode = 0o644, .size = act.tid }} }),
                .chmod => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .change, .file = key, .links = links, .what = .{ .mode = true }, .mode = modeOf(act.tid) }} }),
                // Where its directory is not seen, the inode's count of names is all that shows.
                .link, .unlink => try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{if (act.unseen)
                    .{ .op = .change, .file = key, .links = links, .mode = 0o644 }
                else
                    .{ .op = if (act.kind == .link) .link else .unlink, .file = key, .links = links, .entry = try self.nameOf(act.of orelse a) }} }),
                .meta => {
                    var f: T.FileFact = .{ .op = .change, .file = key, .links = links, .what = .{ .mode = true }, .mode = 0o4777, .metadata = true };
                    f.ranges[0] = .{ .start = inodeBlock(act.key), .len = 1 };
                    f.range_count = 1;
                    try self.both("commitTimed", .{ self.m.count(), act.tid, self.timeOf(act.tid), self.kq, line, &[_]T.FileFact{f} });
                    self.cov.metadata_raws += 1;
                },
            }
            if (!act.kind.boundary()) {
                for (self.m.commits[0..self.m.commit_len]) |x| {
                    if (x.count == self.m.count() and x.commit == act.tid) break;
                } else self.met.full_commits = true;
            }
            if (self.m.skip_len > left_out or self.m.fact_len > 0 and self.m.facts[self.m.fact_len - 1].body == .left_out) self.cov.facts_left_out += 1;
            self.given[self.given_len] = .{ .act = a, .line = line, .count = self.m.count(), .mark = self.kq };
            // A connection there is no room for joins the facts at the next commit.
            act.fact = self.given_len;
            std.debug.assert(is_tight or index == self.given_len);
            self.given_len += 1;
            if (planted == .fact_before_checkpoint_line and self.rec[self.rec_len - 1] == .cp) {
                self.append(self.rec[self.rec_len - 1]);
                self.rec[self.rec_len - 2] = .{ .fact = a };
                for (self.cps[0..self.cp_len]) |*c| if (c.taken_line) |*t| if (t.* == self.rec_len - 2) {
                    t.* += 1;
                };
                return;
            }
            self.append(.{ .fact = a });
        }

        fn time(self: *const Self, x: *Start) void {
            if (x.time == null and x.begun <= self.applied) x.time = self.clock;
        }

        /// The kernel frees the inode of file `key`, which has no name left, in one more transaction.
        fn freeOf(self: *Self, key: u64, step: Step) void {
            const n = self.named(key);
            const bare = &self.acts[n.bare.?];
            const i = self.newAct(bare.run, .free, key, bare.hidden, n.made);
            const act = &self.acts[i];
            act.of = n.bare;
            act.step = step;
            // A file from before the count is taken for its last remover's when the freeing began with
            // the removal.
            const whole = self.acts[n.made.?].count == self.m.count();
            const first = if (n.freed_by) |x| &self.acts[x] else act;
            act.with_removal = first.tid == bare.tid;
            act.doubt = self.couldGoUnseen(key) and (whole or !act.with_removal);
            self.cov.freeings += 1;
            if (n.steps == 1) self.cov.long_freeings += 1;
            if (act.doubt) self.cov.freeings_in_doubt += 1;
        }

        /// The moment of a checkpoint, with the acts `held` under way and the packets of `out` leaving.
        fn takeCp(self: *Self, held: ActSet, out: ActSet) u8 {
            const c = self.cp_len;
            var applied: ?T.Tid = null;
            var it = held.iterator(.{});
            while (it.next()) |a| applied = @min(applied orelse self.tx, self.acts[a].tid - 1);
            // Of one a page joined, nothing is on the disk but the page.
            if (self.lastBegun() == self.tx) applied = @min(applied orelse self.tx, self.tx - 1);
            // With none under way the guest's next act begins another transaction.
            self.under_way = if (held.count() == 0) null else self.tx - 1;
            self.goes_on = false;
            self.cps[c] = .{
                .par = self.at,
                .hist = self.hist,
                .gk = self.gk,
                .kq = self.kq,
                .tx = self.tx,
                .paged = self.paged,
                .moment = .{ .count = self.m.count(), .kernel = self.kq, .kernel_at_line = self.kq, .commit = self.lastBegun(), .applied = applied, .boundary = self.boundary },
                .acts = self.act_len,
                .start = .{ .begun = self.lastBegun(), .kq = self.kq },
                .held = held,
                .leaving = out,
                .synced = self.synced,
            };
            self.cp_len += 1;
            self.window_lo = self.kq;
            return c;
        }

        fn writeCpLine(self: *Self, c: u8) !void {
            self.cps[c].moment.kernel_at_line = self.kq;
            self.cps[c].told_to = @max(self.cps[c].kq, if (self.ring_len > 0) self.ring[0].n else self.kq);
            self.cps[c].taken_line = self.rec_len;
            self.append(.{ .cp = .{ .cp = c, .taken = true } });
            self.at = c;
            self.time(&self.cps[c].start);
            try self.both("checkpoint", .{self.cps[c].moment});
        }

        /// Takes the acts of `out` from a list, and gives its new length.
        fn without(_: *const Self, list: []u8, out: ActSet) u32 {
            var n: u32 = 0;
            for (list) |a| {
                if (out.isSet(a)) continue;
                list[n] = a;
                n += 1;
            }
            return n;
        }

        fn popFront(list: []u8, len: *u32) u8 {
            const x = list[0];
            std.mem.copyForwards(u8, list[0 .. len.* - 1], list[1..len.*]);
            len.* -= 1;
            return x;
        }

        pub fn apply(self: *Self, a: Action) !void {
            self.step += 1;
            if (self.up) try self.helper();
            switch (a) {
                .write => |w| {
                    const i = self.newAct(w.run, if (w.net) .tcp else .write, self.gk, w.hidden, null);
                    self.gk += 1;
                    const act = &self.acts[i];
                    if (w.net and w.hidden) self.cov.hidden_connections += 1;
                    self.report(i, if (w.net)
                        .{ .tcp_syn = .{ .flow = .{ .dst = server, .dport = 443 }, .isn = @intCast(act.key) } }
                    else
                        .{ .write = .{ .file = fileKey(act.key), .tid = act.tid } });
                },
                .udp => |u| {
                    const i = self.newAct(u.run, .udp, self.gk, u.hidden, null);
                    self.gk += 1;
                    if (u.hidden) self.cov.hidden_connections += 1;
                    self.report(i, .{ .udp_send = .{ .flow = udpFlow(self.acts[i].key) } });
                },
                .create => |run| {
                    const i = self.newAct(run, .create, self.gk, false, null);
                    self.gk += 1;
                    const act = &self.acts[i];
                    self.report(i, .{ .name = .{ .op = .create, .file = fileKey(act.key), .tid = act.tid, .entry = try entryOf(self.opts.dirs[0], act.key) } });
                    self.cov.creates += 1;
                },
                .chmod => |c| {
                    const i = self.newAct(c.run, .chmod, self.acts[c.target].key, false, c.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .setattr = .{ .file = fileKey(act.key), .tid = act.tid, .mode = modeOf(act.tid) } });
                    self.cov.chmods += 1;
                },
                .link => |l| {
                    self.acts[l.target].links += 1;
                    const i = self.newAct(l.run, .link, self.acts[l.target].key, l.hidden, l.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .name = .{ .op = .link, .file = fileKey(act.key), .tid = act.tid, .entry = try self.nameOf(i) } });
                    self.cov.links += 1;
                    if (act.unseen) self.cov.unseen_names += 1;
                },
                .unlink => |u| {
                    const key = self.acts[u.target].key;
                    const names = self.named(key).names;
                    const of: u8 = @intCast(if (u.first) names.findFirstSet().? else names.findLastSet().?);
                    const goes_on = self.goes_on;
                    const i = self.newAct(u.run, .unlink, key, u.hidden, u.target);
                    const act = &self.acts[i];
                    act.of = of;
                    act.unseen = self.forgot_at[self.acts[of].kind.dir().?] != null;
                    self.report(i, .{ .name = .{ .op = .unlink, .file = fileKey(key), .tid = act.tid, .entry = try self.nameOf(of) } });
                    self.cov.unlinks += 1;
                    if (act.unseen) self.cov.unseen_names += 1;
                    if (u.at_once and names.count() == 1) {
                        // In the same transaction.
                        if (goes_on) self.goes_on = true else self.tx -= 1;
                        self.freeOf(key, .last);
                    }
                },
                .temp => |t| {
                    const i = self.newAct(t.run, if (t.held) .unnamed else .slot, self.gk, t.hidden, null);
                    self.gk += 1;
                    const act = &self.acts[i];
                    const name = try self.nameOf(i);
                    if (t.hidden and t.taken) {
                        _ = self.emit(i, run_a, .{ .name = .{ .op = .unlink, .file = fileKey(act.key), .tid = act.tid, .entry = name } });
                        self.cov.taken += 1;
                    } else if (t.held and t.run == run_b) {
                        self.report(i, .{ .name = .{ .op = .tmpfile, .file = fileKey(act.key), .tid = act.tid, .entry = name } });
                    } else for ([_]T.NameOp{ .create, .unlink }) |op| self.report(i, .{ .name = .{ .op = op, .file = fileKey(act.key), .tid = act.tid, .entry = name } });
                    self.cov.temporary += 1;
                },
                .free => |f| self.freeOf(self.acts[f.target].key, f.step),
                .parts => |p| {
                    // Hidden, the act is `B`'s change of the owner beside the other run's two parts.
                    const i = self.newAct(if (p.hidden) run_b else p.run, .parts, self.acts[p.target].key, p.hidden, p.target);
                    const act = &self.acts[i];
                    const body: T.Body = .{ .setattr = .{ .file = fileKey(act.key), .tid = act.tid, .mode = modeOf(act.tid), .also = .{ .time = true, .owner = !p.hidden } } };
                    if (!p.hidden) {
                        self.report(i, body);
                    } else if (self.emit(i, run_a, body)) {
                        self.claimOthers(run_a, act.key, act.tid, self.reachOf(act.tid));
                        self.goesOn(i, run_a, self.isTouched());
                    }
                    self.cov.parts += 1;
                    if (p.hidden) self.cov.hidden_parts += 1;
                },
                .forget => |d| {
                    self.m.forgetBlocks(self.opts.dirs[d], self.tx - 1);
                    self.once.forgetBlocks(self.opts.dirs[d], self.tx - 1);
                    self.forgot_at[d] = self.act_len;
                    self.forgets += 1;
                    self.forgot_in[self.m.count()] = true;
                },
                .share => |sh| {
                    const i = self.newAct(sh.run, .share, self.acts[sh.target].key, sh.hidden, sh.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .write = .{ .file = fileKey(act.key), .tid = act.tid } });
                    self.cov.shares += 1;
                    if (sh.hidden) self.cov.hidden_shares += 1;
                },
                .trim => |x| {
                    const i = self.newAct(x.run, .share, self.acts[x.target].key, false, x.target);
                    const act = &self.acts[i];
                    act.trims = true;
                    // The size, which the world does not follow, is one the disk source does not say.
                    self.report(i, .{ .setattr = .{ .file = fileKey(act.key), .tid = act.tid, .also = .{ .size = true, .time = true } } });
                    self.cov.trims += 1;
                },
                .page => |p| {
                    const i = self.newAct(p.run, .share, self.acts[p.target].key, false, p.target);
                    const act = &self.acts[i];
                    act.ahead = true;
                    self.report(i, .{ .write = .{ .file = fileKey(act.key), .tid = act.tid + 1 } });
                    self.paged = act.tid + 1;
                    self.sync(p.run, act.key);
                    self.cov.pages_ahead += 1;
                },
                .dirty => |d| {
                    const i = self.newAct(d.run, .dirty, self.acts[d.target].key, false, d.target);
                    const act = &self.acts[i];
                    act.grows = d.grows;
                    if (d.grows) self.cov.grown += 1;
                    self.report(i, .{ .write = .{ .file = fileKey(act.key), .tid = act.tid } });
                    self.cov.dirties += 1;
                },
                .land => |t| self.landing(t, self.waiting(self.acts[t].key), false),
                .rest => |t| {
                    var set: ActSet = .empty;
                    set.set(self.restOf(self.acts[t].key).?);
                    self.landing(t, set, true);
                    self.cov.rests += 1;
                },
                .go_on => self.goes_on = true,
                .raw => |t| {
                    const key = self.acts[t].key;
                    const body: T.Body = .{ .blkwrite = .{ .offset = key * T.block_size, .len = T.block_size } };
                    const i = self.newAct(run_b, .raw, key, false, t);
                    self.report(i, body);
                    self.raws += 1;
                    self.cov.raws += 1;
                },
                .meta => |t| {
                    const key = self.acts[t].key;
                    const body: T.Body = .{ .blkwrite = .{ .offset = inodeBlock(key) * T.block_size, .len = T.block_size } };
                    const i = self.newAct(run_b, .meta, key, true, t);
                    // Not `report`: the act is hidden, yet the raw write is in the ring.
                    _ = self.emit(i, run_b, body);
                    self.raws += 1;
                },
                .sync => |t| {
                    // The transaction the fsync commits is the last one begun.
                    self.sync(self.acts[t].run, self.acts[t].key);
                    self.syncs += 1;
                },
                .touch => {
                    const n = self.kq;
                    if (self.emit(null, run_b, .{ .touch = .{ .target = pserOf(run_a) } })) {
                        self.touched_at[self.touched_len] = .{ .count = self.m.count(), .n = n };
                        self.touched_len += 1;
                    }
                    self.touches += 1;
                    self.cov.touches += 1;
                },
                .spawn => |x| {
                    const child = 1000 + self.kq;
                    _ = self.emit(null, x.run, .{ .fork = .{ .child = child } });
                    if (x.ends) _ = self.emitBy(null, x.run, child, .exit);
                    self.spawns += 1;
                    self.cov.spawns += 1;
                },
                .launch => {
                    if (self.m.procs.launch_len == size.launches) self.met.full_launches = true;
                    inline for (.{ self.m, self.once }) |x| try x.procs.launch(run_b + 1, "C", "value-of-c");
                    self.cov.launches += 1;
                },
                .claim => |i| {
                    const target = &self.acts[i];
                    const body: T.Body = .{ .write = .{ .file = fileKey(target.key), .tid = target.tid } };
                    if (self.emit(i, run_b, body)) {
                        target.claimed = true;
                        self.claimOthers(run_b, target.key, target.tid, self.reachOf(target.tid));
                    }
                    self.claims += 1;
                    self.cov.claims += 1;
                },
                .flood => {
                    _ = self.emit(null, run_b, .{ .connect = .{ .proto = .udp, .flow = .{ .dst = server, .dport = 9 } } });
                    self.floods += 1;
                },
                .drain => {
                    const it = self.ring[0];
                    std.mem.copyForwards(Item, self.ring[0 .. self.ring_len - 1], self.ring[1..self.ring_len]);
                    self.ring_len -= 1;
                    try self.reported(.{ .count = self.m.count(), .n = it.n, .pser = it.pser, .body = it.body });
                    if (it.act) |i| self.acts[i].drained_by |= @as(u8, 1) << @intCast(it.run);
                    try self.helper();
                },
                .emit_fact => try self.deliverFact(popFront(&self.inflight, &self.inflight_len)),
                .emit_net => try self.deliverFact(popFront(&self.ninflight, &self.ninflight_len)),
                .reconcile => {
                    try self.deliverFact(popFront(&self.lostf, &self.lostf_len));
                    self.cov.reconciled += 1;
                },
                .decide => {
                    _ = try self.m.decide();
                    try self.take();
                },
                .cp_moment => |open| self.op = .{ .cp = self.takeCp(self.underWay(open), self.leaving()) },
                .cp_line => {
                    try self.writeCpLine(self.op.cp);
                    self.op = .none;
                },
                .restore_begin => |x| {
                    // The paused guest never commits what is under way.
                    const held = self.underWay(x.open);
                    self.op = .{ .restore = .{ .to = x.to, .saved = false, .held = held, .leaving = self.leaving() } };
                    self.restores += 1;
                    var it = held.iterator(.{});
                    while (it.next()) |i| {
                        self.acts[i].never = true;
                        self.cut_at = @min(self.cut_at orelse self.tx, self.acts[i].tid);
                        self.cov.never_landed += 1;
                    }
                    self.inflight_len = self.without(self.inflight[0..self.inflight_len], held);
                    self.lostf_len = self.without(self.lostf[0..self.lostf_len], held);
                },
                .restore_save => {
                    // The guest is paused: the moment and the line are one.
                    try self.writeCpLine(self.takeCp(self.op.restore.held, self.op.restore.leaving));
                    self.op.restore.saved = true;
                },
                .restore_commit => {
                    const t = self.op.restore.to;
                    const cp = &self.cps[t];
                    // The paused guest's last transaction, which the helper saw delivered.
                    const last = (self.cut_at orelse self.tx) - 1;
                    self.cut_at = null;
                    if (self.m.counts.len == size.counts) {
                        // The helper lets the paused guest go on: nothing of it was taken back.
                        if (self.m.restore(cp.moment, self.kq, last)) |_| return error.CountOverTheLast else |err| if (err != error.TooMany) return err;
                        self.met.full_counts = true;
                        var it = self.op.restore.held.iterator(.{});
                        while (it.next()) |i| {
                            self.acts[i].never = false;
                            self.inflight[self.inflight_len] = @intCast(i);
                            self.inflight_len += 1;
                        }
                        self.op = .none;
                        return;
                    }
                    try self.both("restore", .{ cp.moment, self.kq, last });
                    self.hist = cp.landed();
                    self.synced = cp.synced;
                    self.gk = cp.gk;
                    self.kq = cp.kq;
                    self.tx = cp.tx;
                    self.paged = cp.paged;
                    self.window_lo = cp.kq;
                    self.starts[self.m.count()] = .{ .begun = cp.moment.commit, .kq = cp.kq, .cp = t };
                    self.clock = null;
                    self.applied = cp.moment.held();
                    // The disk source starts again from the checkpoint's disk.
                    self.forgot_at = @splat(null);
                    self.append(.{ .cp = .{ .cp = t, .taken = false } });
                    self.at = t;
                    var now: [max_acts]u8 = undefined;
                    for (&now, 0..) |*x, i| x.* = @intCast(i);
                    for ([_]*const ActSet{ &cp.held, &cp.leaving }) |set| {
                        var it = set.iterator(.{});
                        while (it.next()) |i| self.again(@intCast(i), &now);
                    }
                    self.under_way = if (cp.held.count() > 0) cp.tx - 1 else null;
                    self.goes_on = false;
                    self.op = .none;
                    self.cov.restores += 1;
                    try self.helper();
                },
                .crash => {
                    self.up = false;
                    self.crashes += 1;
                    self.cov.crashes += 1;
                    for (self.inflight[0..self.inflight_len]) |i| {
                        self.lostf[self.lostf_len] = i;
                        self.lostf_len += 1;
                    }
                    std.mem.sort(u8, self.lostf[0..self.lostf_len], {}, std.sort.asc(u8));
                    self.inflight_len = 0;
                    self.under_way = null;
                    self.goes_on = false;
                },
                .restart => {
                    self.up = true;
                    if (self.lostf_len > 0) {
                        if (planted == .gap_over_last_line) self.rec_len -= 1;
                        self.append(.gap);
                    }
                    try self.helper();
                },
            }
        }

        // --- laws --------------------------------------------------------------------------

        /// Takes step `a`, then checks every law that holds after it.
        fn stepped(self: *Self, a: Action) ?Violation {
            self.apply(a) catch |err| return self.stopped(err);
            self.noteFull();
            return self.check();
        }

        fn stopped(self: *const Self, err: anyerror) Violation {
            return fail(.never_stops, self.step, "the matcher stopped: {t}", .{err});
        }

        /// Notes the tables of the matcher with no place left.
        fn noteFull(self: *Self) void {
            if (!is_tight) return;
            const m = self.m;
            for (m.counts.infos[0..m.counts.len]) |*i| {
                if (i.gaps_joined) self.met.full_gaps = true;
                if (i.moments_gone) self.met.full_moments = true;
            }
            if (m.procs.gone != null) self.met.full_processes = true;
            if (!m.procs.history_whole) self.met.full_history = true;
            for (m.files.forgotten[0..m.counts.len]) |*x| {
                if (x.replaced) self.met.full_files = true;
            }
            if (m.past_rows[0] or m.past_rows[1]) self.met.full_skips = true;
            if (m.forgotten[m.current].blocks) {
                if (m.blind.lost.forgot > 0) self.met.full_turns = true;
                if (m.blind.high_lost != null) self.met.full_high = true;
            }
            if (m.lists.full.lists) self.met.full_lists = true;
            if (m.lists.full.answers) self.met.full_answers = true;
            if (m.lists.full.runs) self.met.full_runs = true;
        }

        fn addFull(self: *Self) void {
            inline for (@typeInfo(@TypeOf(self.met)).@"struct".field_names) |name| @field(self.cov, name) += @intFromBool(@field(self.met, name));
        }

        fn fail(law: Law, step: u64, comptime fmt: []const u8, args: anytype) Violation {
            var v: Violation = .{ .law = law, .step = step };
            const s = std.fmt.bufPrint(&v.detail, fmt, args) catch v.detail[0..];
            v.len = s.len;
            return v;
        }

        fn opinionOfAct(self: *const Self, a: u8) ?T.FactOpinion {
            const f = self.acts[a].fact orelse return null;
            return self.taken[f];
        }

        /// A lost lifecycle report before it, or a gap of the act ring in its true window: from
        /// the kernel number at the moment of the last
        /// checkpoint or restore before it to its fact's mark, in its fact's count.
        fn gapIn(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            const f = act.fact orelse return false;
            const fact = &self.given[f];
            if (act.lifecycle_gap) return true;
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, c, ring| {
                switch (ring) {
                    .act => if (c == fact.count and act.lo <= n and n < fact.mark) return true,
                    .lifecycle => {},
                }
            }
            return false;
        }

        /// A gap between the first report whose account reaches the act and its window: the report lost
        /// could be another run's, of the same data.
        fn gapSince(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            const c = self.given[act.fact orelse return false].count;
            var from = act.lo;
            for (self.said[0..self.said_len]) |x| {
                if (x.count == c and x.key == act.key and act.tid + 1 >= x.tid and act.tid <= x.reach) from = @min(from, x.n);
            }
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, count, ring| {
                if (ring == .act and count == c and from <= n and n < act.lo) return true;
            }
            return false;
        }

        /// Whether an act from before a checkpoint, of which no report is known, could show as act `a` does:
        /// any from before the one its count starts from, and in the count one whose report the ring lost.
        fn couldBeOlder(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            const start = self.starts[act.count];
            // From the last checkpoint before it back to the first that no act could reach past.
            var from: Number = if (start) |x| x.kq else 0;
            var c = self.cp_len;
            while (c > 0) {
                c -= 1;
                const x = &self.cps[c];
                if (x.moment.count != act.count or x.acts > a or x.taken_line == null) continue;
                // It went on in a transaction under way then.
                if (!act.kind.boundary() and act.tid <= x.start.begun) continue;
                if (self.reachesBack(a, &x.start, false)) continue;
                from = x.kq;
                break;
            } else if (start) |*x| if (self.inPast(a) and self.reachesBack(a, x, true)) return true;
            return self.lostBetween(act.count, from, act.lo);
        }

        fn lostBetween(self: *const Self, c: Count, from: Number, to: Number) bool {
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, count, ring| {
                if (ring == .act and count == c and from <= n and n < to) return true;
            }
            return false;
        }

        /// Whether the ring lost a report in act `a`'s own count, before a checkpoint it could show an act of
        /// before: then it is a gap, and not a hidden act.
        fn lostOlder(self: *const Self, a: u8) bool {
            return self.starts[self.acts[a].count] == null and self.couldBeOlder(a);
        }

        /// Whether a report from before the checkpoint act `a`'s count starts from was of its file or of its
        /// kind of packet, or one was lost. The matcher keeps those of the last minutes alone.
        fn inPast(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            var count = act.count;
            while (self.starts[count]) |x| {
                const cp = &self.cps[x.cp];
                // One there was no room for is lost too.
                if (!self.m.hadRoom(cp.moment.count)) return true;
                for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, c, ring| {
                    if (ring == .act and c == cp.moment.count and n < cp.moment.kernel_at_line) return true;
                }
                for (self.told[0..self.told_len]) |*t| {
                    if (t.count != cp.moment.count or t.n >= cp.told_to) continue;
                    if (switch (t.body) {
                        .tcp_syn => act.kind == .tcp,
                        .udp_send => act.kind == .udp,
                        .blkwrite => switch (act.kind) {
                            .write, .share, .land, .raw, .meta => true,
                            .tcp, .udp, .create, .chmod, .link, .dirty, .unlink, .slot, .unnamed, .free, .parts => false,
                        },
                        .name, .setattr, .write => !act.kind.boundary() and fileOf(&t.body).? == act.key,
                        .fork, .exec, .exit, .sync, .egress, .connect, .touch => false,
                    }) return true;
                }
                // With the fault of one count for all, there is none before.
                if (cp.moment.count >= count) return false;
                count = cp.moment.count;
            }
            return false;
        }

        /// Whether an act of before moment `x` could show as act `a` does: one in a transaction under way then,
        /// data that lands within a write's minute or that a sync brings once later, a UDP socket that speaks
        /// again; and past a restore a packet sent again.
        fn reachesBack(self: *const Self, a: u8, x: *const Start, restored: bool) bool {
            const act = &self.acts[a];
            if (!act.kind.boundary() and act.tid <= x.begun) return true;
            return switch (act.kind) {
                .udp => true,
                .tcp => restored and act.boundary_n <= (x.packets_to orelse return true),
                .write, .share, .land, .raw => self.landsAt(act.tid) -| (x.time orelse return true) <= matcher.match.write_window_ns or
                    (self.isSynced(a) and !self.landedSince(a, x.begun)),
                .create, .chmod, .link, .dirty, .meta, .unlink, .slot, .unnamed, .free, .parts => false,
            };
        }

        /// Whether the content act `a` shows can hold some that was written before the checkpoint its count
        /// starts from.
        fn holdsOlder(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            const x = &(self.starts[act.count] orelse return false);
            return self.inPast(a) and switch (act.kind) {
                .write, .share, .land, .raw => self.reachesBack(a, x, true),
                .dirty => act.grows and (act.tid <= x.begun or self.timeOf(act.tid) -| (x.time orelse return true) <= matcher.match.write_window_ns or
                    (self.isSynced(a) and !self.landedSince(a, x.begun))),
                .tcp, .udp, .create, .chmod, .link, .meta, .unlink, .slot, .unnamed, .free, .parts => false,
            };
        }

        /// Whether data of the file landed before act `a` in a transaction past `begun`.
        fn landedSince(self: *const Self, a: u8, begun: T.Tid) bool {
            for (self.acts[0..a]) |*o| {
                if (o.key != self.acts[a].key or o.tid <= begun or o.count != self.acts[a].count) continue;
                switch (o.kind) {
                    .write, .share, .land => return true,
                    .tcp, .udp, .create, .chmod, .link, .dirty, .raw, .meta, .unlink, .slot, .unnamed, .free, .parts => {},
                }
            }
            return false;
        }

        /// Whether a sync of its file, reported by its fact's mark, makes act `a`'s transaction or a later one
        /// commit.
        fn isSynced(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            for (self.said[0..self.said_len]) |x| {
                if (x.tid == 0 and x.count == act.count and x.key == act.key and x.synced >= act.tid) return true;
            }
            return false;
        }

        /// Whether act `a` shares its transaction with an act on its file whose report is in the count a restore
        /// left: what the reports known come to is not what the disk shows.
        fn besideOlder(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.older and oi != a and o.key == act.key and o.tid == act.tid and o.count == act.count and !o.kind.boundary()) return true;
            }
            return false;
        }

        /// A run is shown to have made an act only if its report about that act was drained.
        fn sound(self: *const Self, a: u8, o: T.FactOpinion) bool {
            // What frees an inode is said by the reports of the act that left it with no name.
            if (self.acts[a].kind == .free) return self.sound(self.acts[a].of.?, o);
            return switch (o) {
                .matched => |run| (self.acts[a].drained_by | self.acts[a].said_by) & (@as(u8, 1) << @intCast(run)) != 0,
                .unattributed, .unverified_touched => true,
            };
        }

        fn segment(self: *const Self, t: u8, out: *ActSet, lines: *u32) void {
            const i = self.cps[t].taken_line orelse return;
            var start: u32 = 0;
            var k: u32 = i;
            while (k > 0) {
                k -= 1;
                switch (self.rec[k]) {
                    .add, .cp => {
                        start = k + 1;
                        break;
                    },
                    .fact, .gap => {},
                }
            }
            for (self.rec[start .. i + 1]) |l| switch (l) {
                .fact => |a| {
                    out.set(a);
                    lines.* += 1;
                },
                .add, .cp, .gap => {},
            };
        }

        /// The checkpoint whose line was written last before checkpoint `c`'s.
        fn takenBefore(self: *const Self, c: u8) ?u8 {
            const line = self.cps[c].taken_line orelse return null;
            var last: ?u8 = null;
            for (self.cps[0..self.cp_len], 0..) |*x, i| {
                const at = x.taken_line orelse continue;
                if (at < line and (last == null or at > self.cps[last.?].taken_line.?)) last = @intCast(i);
            }
            return last;
        }

        /// The receipt from `from` to `to`, by the parents checkpoint lines name.
        fn receipt(self: *const Self, from: u8, to: u8, lines: *u32) ActSet {
            var set: ActSet = .empty;
            var cur: ?u8 = to;
            var hops: u32 = 0;
            while (cur) |c| : (hops += 1) {
                if (c == from or hops > max_cps) break;
                self.segment(c, &set, lines);
                cur = if (planted == .receipt_by_place) self.takenBefore(c) else self.cps[c].par;
            }
            return set;
        }

        /// A violation of the law looked at, or of any when the fault is not one others see first.
        fn seen(v: Violation) ?Violation {
            const only = comptime planted.watched();
            return if (only == null or v.law == only.?) v else null;
        }

        /// Checks every safety and step law, then remembers what it saw for the next step.
        pub fn check(self: *Self) ?Violation {
            const step = self.step;
            // EpistemicSeparation.
            var in_rec: ActSet = .empty;
            for (self.rec[0..self.rec_len]) |l| switch (l) {
                .fact => |a| {
                    if (a >= self.act_len) if (seen(fail(.epistemic_separation, step, "a fact of no act", .{}))) |v| return v;
                    if (in_rec.isSet(a)) if (seen(fail(.epistemic_separation, step, "act {d} has two facts", .{a}))) |v| return v;
                    in_rec.set(a);
                },
                .add, .cp, .gap => {},
            };
            if (self.wrong) |w| if (seen(w)) |v| return v;
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                const act = &self.acts[a];
                const o = self.opinionOfAct(a) orelse continue;
                if (act.kind == .meta and !o.eql(.{ .unattributed = .gap }) and !self.setAgainByA(a))
                    if (seen(fail(.epistemic_separation, step, "act {d}, a raw write of an inode block, shown as {any}, not a gap", .{ a, o }))) |v| return v;
                if (act.holds_older and !o.eql(.{ .unattributed = .gap }))
                    if (seen(fail(.older_is_a_gap, step, "act {d}, a landing of data from before the checkpoint its count starts from, shown as {any}, not a gap", .{ a, o }))) |v| return v;
                if (act.older and act.said_by == 0 and !o.eql(.{ .unattributed = .gap }) and !(act.hidden and o.eql(.{ .unattributed = .no_report })))
                    if (seen(fail(.older_is_a_gap, step, "act {d} ({t}) of before the checkpoint its count starts from shown as {any}, not a gap", .{ a, act.kind, o }))) |v| return v;
                // A loss from before a checkpoint is of no fact a report since accounts for.
                if (act.lost and !(act.kind == .land and act.said_by != 0) and !o.eql(.{ .unattributed = .gap }))
                    if (seen(fail(.epistemic_separation, step, "act {d}'s report was lost and it is shown as {any}, not a gap", .{ a, o }))) |v| return v;
                if (!self.sound(a, o)) if (seen(fail(.epistemic_separation, step, "act {d} of run {d} shown as {any} with no report of that run about it", .{ a, act.run, o }))) |v| return v;
                if (o.eql(.{ .unattributed = .no_report }) and !act.hidden and !act.older)
                    if (seen(fail(.epistemic_separation, step, "act {d} of run {d}, made in the open, shown as no report", .{ a, act.run }))) |v| return v;
            }
            // A fact, once in the matcher, never changes: read in the twin, which keeps them all.
            for (self.seen_facts[0..self.seen_fact_len], self.once.factsSlice()[0..self.seen_fact_len], 0..) |*f, *g, i| {
                if (f.line != g.line or f.count != g.count or f.mark != g.mark or f.commit != g.commit or !std.meta.eql(f.body, g.body))
                    if (seen(fail(.epistemic_separation, step, "fact {d} changed", .{i}))) |v| return v;
            }
            // HonestAttributed, HonestExact, InnocentNotFramed.
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                const act = &self.acts[a];
                const o = self.opinionOfAct(a) orelse continue;
                if (act.kind == .free) {
                    const gap: T.FactOpinion = .{ .unattributed = .gap };
                    // With no room for a fact, the names are not known either, but its freeing with the removal
                    // says enough.
                    const with = act.with_removal and !self.m.hadRoom(self.given[act.fact.?].count);
                    if (act.doubt and !with and !o.eql(gap))
                        if (seen(fail(.freeing_follows, step, "act {d}, a freeing with a name that could have gone unseen, shown as {any}, not a gap", .{ a, o }))) |v| return v;
                    if (self.opinionOfAct(act.of.?)) |was| {
                        const of = &self.acts[act.of.?];
                        const lost = self.forgot_in[act.count] or self.gapIn(a) or !self.m.hadRoom(self.given[act.fact.?].count) or of.count != act.count;
                        if (!o.eql(was) and !(lost and o.eql(gap)))
                            if (seen(fail(.freeing_follows, step, "act {d}, a freeing, shown as {any}, where act {d} left it with no name and is {any}", .{ a, o, act.of.?, was }))) |v| return v;
                    }
                } else if (act.hidden and !act.older and act.kind != .meta and (act.kind == .parts or (!act.claimed and act.said_by == 0 and !self.landsForA(a)))) {
                    if (self.m.hadRoom(self.given[act.fact.?].count) and !self.gapIn(a) and !(o.eql(.{ .unattributed = .gap }) and self.couldBeOlder(a)) and
                        (!o.eql(.{ .unattributed = .no_report }) or self.lostOlder(a)))
                        if (seen(fail(.hidden_shown, step, "act {d} ({t}), hidden and no gap in its window, shown as {any}", .{ a, act.kind, o }))) |v| return v;
                } else if (!act.hidden and !act.claimed) {
                    // A touched process's acts are unverified, never its run's.
                    const own: T.FactOpinion = if (act.touched) .unverified_touched else .{ .matched = act.run };
                    if (act.touched_next and o == .unverified_touched and self.opts.without != .honest_attributed) continue;
                    // A file made where the disk source does not see: the name shown nowhere can be another.
                    if (act.kind == .create and act.unseen and o.eql(.{ .unattributed = .gap })) continue;
                    if (!o.eql(own) and !o.eql(.{ .unattributed = .gap }))
                        if (seen(fail(.honest_attributed, step, "act {d} ({t}) of run {d} shown as {any}", .{ a, act.kind, act.run, o }))) |v| return v;
                    if (self.m.hadRoom(self.given[act.fact.?].count) and !self.gapIn(a) and !self.gapSince(a) and !(self.holdsOlder(a) and o.eql(.{ .unattributed = .gap })) and !act.older and !act.holds_older and !act.lost and !act.unknown_next and !self.besideOlder(a) and !((act.ahead or act.rest or act.lands_next) and o.eql(.{ .unattributed = .gap })) and !o.eql(own))
                        if (seen(fail(.honest_exact, step, "act {d} ({t}) of run {d}, no gap in its window, shown as {any}", .{ a, act.kind, act.run, o }))) |v| return v;
                }
                if (act.run == run_b and o.eql(.{ .matched = run_a }) and !((self.landsForA(a) or self.setAgainByA(a)) and self.opts.without != .innocent_not_framed))
                    if (seen(fail(.innocent_not_framed, step, "act {d} of the hostile run shown as the innocent run's", .{a}))) |v| return v;
            }
            // BooksBalance and ReceiptsStable, for every checkpoint and every one it leads from.
            for (0..self.cp_len) |tt| {
                const to: u8 = @intCast(tt);
                if (self.cps[to].taken_line == null) continue;
                var from: ?u8 = to;
                var hops: u32 = 0;
                while (from) |f| : (hops += 1) {
                    if (hops > max_cps) break;
                    var lines: u32 = 0;
                    const facts = self.receipt(f, to, &lines);
                    if (lines != facts.count()) if (seen(fail(.books_balance, step, "a fact twice in the receipt from {d} to {d}", .{ f, to }))) |v| return v;
                    var want = self.cps[to].landed();
                    var gone = self.cps[f].landed();
                    gone.toggleAll();
                    want.setIntersection(gone);
                    if (!facts.eql(want)) if (seen(fail(.books_balance, step, "the receipt from {d} to {d} holds other acts than those on the way", .{ f, to }))) |v| return v;
                    var it = facts.iterator(.{});
                    while (it.next()) |ai| {
                        const a: u8 = @intCast(ai);
                        if (self.opinionOfAct(a)) |o| {
                            if (!self.sound(a, o)) if (seen(fail(.books_balance, step, "act {d} in a receipt shown as {any} unsoundly", .{ a, o }))) |v| return v;
                        }
                    }
                    if (self.receipts[to][f]) |before| {
                        if (!before.eql(facts)) if (seen(fail(.receipts_stable, step, "the receipt from {d} to {d} changed", .{ f, to }))) |v| return v;
                    } else self.receipts[to][f] = facts;
                    from = self.cps[f].par;
                }
            }
            // AppendOnly.
            if (self.rec_len < self.seen_rec_len) if (seen(fail(.append_only, step, "the record shrank", .{}))) |v| return v;
            for (self.seen_rec[0..self.seen_rec_len], 0..) |l, i| {
                if (!std.meta.eql(l, self.rec[i])) if (seen(fail(.append_only, step, "record line {d} changed", .{i}))) |v| return v;
            }
            // OpinionsFinal.
            for (0..self.act_len) |ii| {
                const f = self.acts[ii].fact orelse continue;
                const now = self.taken[f];
                if (self.seen_opinions[f]) |was| {
                    const still = now orelse {
                        if (seen(fail(.opinions_final, step, "fact {d}'s opinion went away", .{f}))) |v| return v;
                        continue;
                    };
                    if (!still.eql(was)) if (seen(fail(.opinions_final, step, "fact {d}'s opinion changed", .{f}))) |v| return v;
                }
                self.seen_opinions[f] = now;
            }
            @memcpy(self.seen_rec[0..self.rec_len], self.rec[0..self.rec_len]);
            self.seen_rec_len = self.rec_len;
            const nf = @min(self.once.fact_len, max_acts);
            @memcpy(self.seen_facts[0..nf], self.once.facts[0..nf]);
            self.seen_fact_len = nf;
            return null;
        }

        /// What the engine does once the guest and the faults stop, in a fixed order: one step
        /// of progress, or null when there is none to make.
        fn progress(self: *const Self) ?Action {
            const order = [_]Action{ .restart, .drain, .reconcile, .emit_fact, .emit_net, .cp_line, .restore_save, .restore_commit };
            for (order) |a| if (self.enabled(a)) return a;
            if (!self.allDecided()) return .decide;
            return null;
        }

        fn allDecided(self: *const Self) bool {
            for (0..self.act_len) |ii| {
                if (!self.acts[ii].never and self.opinionOfAct(@intCast(ii)) == null) return false;
            }
            return true;
        }

        /// The number of steps within which the liveness laws hold once the faults stop: a
        /// restart, every report drained, every fact delivered or given back, the operation's
        /// steps, then one decision.
        pub fn livenessBound(self: *const Self) u64 {
            return 1 + self.opts.ring + 2 * @as(u64, max_acts) + 3 + 1;
        }

        /// Runs the engine alone and checks `OpsFinish`, `AllMatched` and `AttributedIfNoFault`
        /// within their number.
        pub fn settle(self: *Self) ?Violation {
            const bound = self.livenessBound();
            var used: u64 = 0;
            while (self.progress()) |a| {
                if (used == bound) break;
                used += 1;
                if (self.stepped(a)) |v| return v;
            }
            if (self.timeless() catch |err| self.stopped(err)) |v| return v;
            self.addFull();
            if (self.op != .none) return fail(.ops_finish, self.step, "an operation still under way {d} steps after the faults stopped", .{bound});
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                if (self.acts[a].never) continue;
                if (self.acts[a].fact == null) return fail(.all_matched, self.step, "act {d} has no fact {d} steps after the faults stopped", .{ a, bound });
                if (self.opinionOfAct(a) == null) return fail(.all_matched, self.step, "act {d} not matched yet {d} steps after the faults stopped", .{ a, bound });
            }
            if (self.opts.no_fault) {
                self.cov.no_fault_histories += 1;
                for (0..self.act_len) |ii| {
                    const a: u8 = @intCast(ii);
                    const o = self.opinionOfAct(a) orelse continue;
                    // A table with no room is a fault of its own.
                    // What the checkpoint a restore went back to held in memory, and a file with no name at it:
                    // who did it, or removed it, is of the count before.
                    // Content written soon after it to a file written soon before can hold both.
                    // Nor is it known of data that lands with the transaction before that of its write, nor of the
                    // rest of what landed.
                    const before = self.acts[a].older or self.acts[a].ahead or self.acts[a].rest or self.besideOlder(a) or self.holdsOlder(a) or
                        (self.acts[a].kind == .free and (self.acts[self.acts[a].of.?].older or self.acts[self.acts[a].of.?].count != self.acts[a].count));
                    if (!o.eql(.{ .matched = self.acts[a].run }) and !((is_tight or before) and o.eql(.{ .unattributed = .gap })))
                        return fail(.attributed_if_no_fault, self.step, "act {d} of run {d} ends as {any} with no fault", .{ a, self.acts[a].run, o });
                }
            }
            for (0..self.act_len) |ii| {
                const o = self.opinionOfAct(@intCast(ii)) orelse continue;
                switch (o) {
                    .matched => self.cov.matched += 1,
                    .unattributed => |r| switch (r) {
                        .gap => {
                            self.cov.gap += 1;
                            if (self.acts[ii].ahead) self.cov.ahead_gaps += 1;
                        },
                        .no_report => self.cov.no_report += 1,
                        .several_runs => self.cov.several_runs += 1,
                        .no_run, .serial_reused, .no_serial, .no_key => {},
                    },
                    .unverified_touched => self.cov.unverified_touched += 1,
                }
            }
            return null;
        }

        /// `OpinionsTimeless`: `m`, which decided as it went, and the twin, which never did,
        /// each decide once more, then hold the same opinions.
        fn timeless(self: *Self) !?Violation {
            _ = try self.m.decide();
            try self.take();
            if (self.wrong) |v| return v;
            _ = try self.once.decide();
            for (0..self.given_len) |i| {
                const a = self.taken[i];
                const b = self.once.ofFact(i);
                const same = if (a) |x| (if (b) |y| x.eql(y) else false) else b == null;
                // With no room for all of it, what is not known is a gap: never another opinion.
                const less = is_tight and a != null and a.?.eql(.{ .unattributed = .gap });
                // A directory forgotten since: what is decided after knows less of it.
                const forgot = self.forgot_in[self.given[i].count] and (a == null or b == null or a.?.eql(.{ .unattributed = .gap }) or b.?.eql(.{ .unattributed = .gap }));
                if (!same and !less and !forgot) return fail(.opinions_timeless, self.step, "fact {d} is {any} deciding as it went, {any} deciding once", .{ i, a, b });
            }
            for (0..self.once.nextReport()) |j| {
                const a = self.taken_reports[j];
                const b = self.once.ofReport(@intCast(j));
                if (std.meta.eql(a, b)) continue;
                // A report left out is as one the ring lost: a sync then settles other writes. What
                // is never said is that a report is a lie when it is not.
                if (self.forgets > 0 and (isDiskGap(a) or isDiskGap(b))) continue;
                if (is_tight and (a == null or a.? != .mismatch or self.isLieAbout(@intCast(j)))) continue;
                return fail(.opinions_timeless, self.step, "report {d} ({t}) is {any} deciding as it went, {any} deciding once", .{ j, self.once.kept[j].body, a, b });
            }
            return null;
        }

        fn isDiskGap(o: ?T.ReportOpinion) bool {
            return std.meta.eql(o, .{ .none = .disk_gap });
        }

        /// Whether the twin calls a report of the same file as report `j` a mismatch: with the sync
        /// that found it left out, the next one finds it.
        fn isLieAbout(self: *const Self, j: u32) bool {
            const file = self.once.kept[j].body.file() orelse return false;
            for (self.once.kept[0..self.once.report_len], 0..) |*k, i| {
                const other = k.body.file() orelse continue;
                if (k.count != self.once.kept[j].count or !other.eql(file)) continue;
                if (self.once.ofReport(@intCast(i))) |o| if (o == .mismatch) return true;
            }
            return false;
        }

        fn ownerOf(self: *const Self, i: u8) T.RunId {
            return if (i < self.act_len) self.acts[i].run else run_a;
        }

        /// The first act from `from` on, going round, that made a file whose names are followed: few acts
        /// do, and a removal needs one.
        fn madeFrom(self: *const Self, from: u8) u8 {
            for (0..self.act_len) |k| {
                const i: u8 = @intCast((from + k) % self.act_len);
                if (self.isMade(i)) return i;
            }
            return from;
        }

        /// The first act that made a file with content.
        fn firstFile(self: *const Self) u8 {
            for (0..self.act_len) |i| {
                if (self.isFile(@intCast(i), false)) return @intCast(i);
            }
            return 0;
        }

        /// The first act from `from` on, going round, that made a file whose data can land.
        fn landFrom(self: *const Self, from: u8) u8 {
            for (0..self.act_len) |k| {
                const i: u8 = @intCast((from + k) % self.act_len);
                if (self.canLand(i)) return i;
            }
            return from;
        }

        /// The first act from `from` on, going round, that made a file with data left to land.
        fn restFrom(self: *const Self, from: u8) u8 {
            for (0..self.act_len) |k| {
                const i: u8 = @intCast((from + k) % self.act_len);
                if (self.isFile(i, false) and self.restOf(self.acts[i].key) != null) return i;
            }
            return from;
        }

        /// A raw write over a file whose facts all landed, looked for from act `from` on, or the step that
        /// is missing for one.
        fn towardsRaw(self: *const Self, from: u8) Action {
            for (0..self.act_len) |k| {
                const i: u8 = @intCast((from + k) % self.act_len);
                if (self.isFile(i, false) and self.allLanded(self.acts[i].key)) return .{ .raw = i };
            }
            if (self.ring_len > 0) return .drain;
            return if (self.inflight_len > 0) .emit_fact else .{ .write = .{ .run = run_a, .hidden = false, .net = false } };
        }

        /// A step towards a restore to a checkpoint taken amid what the guest does, and what it goes on with
        /// after it.
        fn towardsRestore(self: *const Self, r: std.Random, target: u8, run: T.RunId) Action {
            switch (self.op) {
                .none => {},
                .cp => if (self.enabled(.cp_line)) return .cp_line,
                .restore => |x| if (self.enabled(if (x.saved) .restore_commit else .restore_save)) return if (x.saved) .restore_commit else .restore_save,
            }
            if (self.op == .restore) for ([_]Action{ .drain, .emit_fact, .emit_net, .reconcile }) |a| if (self.enabled(a)) return a;
            // What the checkpoint held lands, or another run writes the file before that, or something else
            // comes first.
            const first = r.uintLessThan(u8, 3);
            if (first > 0) for (0..self.act_len) |ii| {
                const i: u8 = @intCast(ii);
                if (!self.canLand(i) or !self.waitsSince(self.acts[i].key)) continue;
                if (first == 1 or self.opts.no_fault) return .{ .land = i };
                return .{ .dirty = .{ .run = if (self.ownerOf(i) == run_a) run_b else run_a, .target = i } };
            };
            // Another run writes the file again, or its data lands.
            const file = self.fileFrom(target);
            const other = if (self.ownerOf(file) == run_a) run_b else run_a;
            return switch (r.uintLessThan(u8, 10)) {
                // A checkpoint for each restore, whose own save is one too.
                0, 1, 2 => if (self.cp_len <= 2 * self.restores and self.holdsSome())
                    .{ .cp_moment = r.uintLessThan(u8, 3) }
                else
                    .{ .restore_begin = .{ .to = self.cp_len -| 1, .open = r.uintLessThan(u8, 3) } },
                3, 4 => .{ .dirty = .{ .run = if (self.opts.no_fault) self.ownerOf(file) else run, .target = file, .grows = r.boolean() } },
                5, 6 => .{ .land = self.landFrom(target) },
                7 => if (self.opts.no_fault) .drain else .{ .share = .{ .run = other, .target = file } },
                8 => .go_on,
                else => .drain,
            };
        }

        /// Whether data of a file waits in memory, or a transaction no fact came of yet.
        fn holdsSome(self: *const Self) bool {
            return self.canLand(self.landFrom(0)) or self.underWay(2).count() > 0;
        }

        /// Whether data of file `key` waits since before the checkpoint the count starts from.
        fn waitsSince(self: *const Self, key: u64) bool {
            var it = self.waiting(key).iterator(.{});
            while (it.next()) |w| if (self.acts[w].older or self.acts[w].count != self.m.count()) return true;
            return false;
        }

        /// The first act from `from` on, going round, that made a file with content.
        fn fileFrom(self: *const Self, from: u8) u8 {
            for (0..self.act_len) |k| {
                const i: u8 = @intCast((from + k) % self.act_len);
                if (self.isFile(i, false)) return i;
            }
            return from;
        }

        /// One random step the guards allow, or null when none is.
        fn randomAction(self: *const Self, r: std.Random) ?Action {
            var tries: u32 = 0;
            while (tries < 64) : (tries += 1) {
                const run: T.RunId = if (r.boolean()) run_a else run_b;
                const target = r.uintLessThan(u8, @max(self.act_len, 1));
                const made = self.madeFrom(target);
                const often = self.opts.often != .nothing and r.uintLessThan(u8, 3) == 0;
                const a: Action = if (often) switch (self.opts.often) {
                    .nothing => unreachable,
                    .grow => .{ .dirty = .{ .run = self.ownerOf(self.firstFile()), .target = self.firstFile(), .grows = true } },
                    .raw => self.towardsRaw(target),
                    .restore => self.towardsRestore(r, target, run),
                } else switch (r.uintLessThan(u8, 63)) {
                    0, 1 => .{ .write = .{ .run = run_a, .hidden = false, .net = false } },
                    2 => .{ .write = .{ .run = run_a, .hidden = false, .net = true } },
                    3 => .{ .write = .{ .run = run_b, .hidden = !self.opts.no_fault and r.boolean(), .net = false } },
                    4 => .{ .write = .{ .run = run_b, .hidden = !self.opts.no_fault and r.uintLessThan(u8, 3) == 0, .net = true } },
                    24 => .{ .udp = .{ .run = run, .hidden = !self.opts.no_fault and run == run_b and r.uintLessThan(u8, 3) == 0 } },
                    58, 59 => if (r.uintLessThan(u8, 3) == 0) .{ .rest = self.restFrom(target) } else .{ .land = self.landFrom(target) },
                    60 => .go_on,
                    61 => .{ .trim = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target } },
                    62 => .{ .page = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target } },
                    25 => .{ .create = run },
                    // With no fault, a run changes only its own files: another run's report about
                    // a file is a claim.
                    26 => .{ .chmod = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target } },
                    27 => .{ .link = .{ .run = if (self.opts.no_fault) self.ownerOf(made) else run, .target = made, .hidden = !self.opts.no_fault and run == run_b and r.uintLessThan(u8, 3) == 0 } },
                    34, 35, 36 => .{ .unlink = .{ .run = if (self.opts.no_fault) self.ownerOf(made) else run, .target = made, .first = r.boolean(), .hidden = !self.opts.no_fault and run == run_b and r.uintLessThan(u8, 3) == 0, .at_once = r.boolean() } },
                    37 => if (r.boolean()) continue else .{ .temp = .{ .run = run, .held = r.boolean(), .hidden = !self.opts.no_fault and run == run_b and r.boolean(), .taken = r.boolean() } },
                    38, 39, 40 => .{ .free = .{ .target = made, .step = r.enumValue(Step) } },
                    41 => .{ .parts = .{ .run = if (self.opts.no_fault) self.ownerOf(made) else run, .target = made, .hidden = !self.opts.no_fault and r.boolean() } },
                    42, 43 => if (self.opts.max_forgets == 0) continue else .{ .forget = @intCast(r.uintLessThan(u8, 2)) },
                    28 => if (self.opts.no_fault) continue else .{ .share = .{ .run = run, .target = target, .hidden = run == run_b and r.boolean() } },
                    29 => if (self.opts.no_fault) continue else if (r.boolean()) .{ .raw = target } else .{ .meta = target },
                    30 => .{ .sync = target },
                    32, 33 => .{ .dirty = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target, .grows = r.boolean() } },
                    56 => .{ .spawn = .{ .run = run, .ends = r.boolean() } },
                    57 => .launch,
                    31 => if (self.opts.no_fault) continue else .touch,
                    5, 6 => if (self.opts.no_fault) continue else .{ .claim = r.uintLessThan(u8, @max(self.act_len, 1)) },
                    7 => if (self.opts.no_fault) continue else .flood,
                    8, 9, 10, 11, 44, 45, 46, 47 => .drain,
                    12, 48, 49 => .emit_fact,
                    13, 50 => .emit_net,
                    14, 51 => .reconcile,
                    15, 16, 52 => if (self.opts.often != .nothing and self.opts.often != .restore and r.uintLessThan(u8, 6) != 0) continue else .decide,
                    17, 53 => .{ .cp_moment = r.uintLessThan(u8, 3) },
                    18, 54, 55 => .cp_line,
                    19 => .{ .restore_begin = .{ .to = r.uintLessThan(u8, @max(self.cp_len, 1)), .open = r.uintLessThan(u8, 3) } },
                    20 => if (r.boolean()) .restore_save else .restore_commit,
                    21 => if (self.opts.no_fault) continue else .crash,
                    22, 23 => .restart,
                    else => continue,
                };
                if (self.enabled(a)) return a;
            }
            return null;
        }

        /// A random history of at most `steps` steps from `seed`, then the engine alone.
        pub fn runRandom(self: *Self, seed: u64, steps: u64) ?Violation {
            running = .{ .seed = seed, .step = &self.step };
            defer running = null;
            var prng = std.Random.DefaultPrng.init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < steps) : (i += 1) {
                const a = self.randomAction(r) orelse break;
                if (self.stepped(a)) |v| return v;
            }
            return self.settle();
        }

        /// A history written out, then the engine alone.
        pub fn runScript(self: *Self, steps: []const Action) !?Violation {
            for (steps) |a| {
                if (!self.enabled(a)) return error.ScriptNotEnabled;
                if (self.stepped(a)) |v| return v;
            }
            return self.settle();
        }
    };
}

/// The options of a seed: one seed in four has no fault; one has every fault but a ring that
/// rarely fills, so what reports say is seldom hidden by a gap; the others a ring of one to three.
/// One in three has commits so far apart that a write's window holds two, and more syncs; one in five
/// has directories the disk source forgets; of the others, in three of seven the guest does one thing
/// more often, and in two restores come soon after checkpoints.
pub fn optionsOf(seed: u64) Options {
    var o: Options = switch (seed % 4) {
        0 => .{ .ring = max_ring, .no_fault = true },
        1 => .{ .ring = max_ring },
        else => .{ .ring = @intCast(1 + seed % 4) },
    };
    if (seed % 3 == 2) {
        o.commit_ns = 25 * std.time.ns_per_s;
        o.max_syncs = 8;
    }
    o.links_said = seed % 3 != 0;
    // What is decided after a directory was forgotten knows less than what was decided before it, so the
    // law that it is the same is looser there: one history in five has it.
    if (seed % 5 == 1 and !o.no_fault) {
        o.max_forgets = 2;
        // Inodes past those that have a bit of their own.
        if (seed % 20 == 1) o.dirs = .{ (1 << 22) + 2, (1 << 22) + 3 };
    } else if (seed % 7 == 3) {
        o.often = .grow;
    } else if (seed % 7 >= 5 and !o.no_fault) {
        o.often = .raw;
    } else if (seed % 7 == 4 or seed % 7 == 0) {
        o.often = .restore;
        o.max_restores = 4;
    }
    return o;
}

pub fn runSeed(comptime planted: Planted, comptime size: matcher.Size, gpa: std.mem.Allocator, seed: u64, steps: u64, cov: ?*Coverage) !?Violation {
    const w = try World(planted, size).init(gpa, optionsOf(seed));
    defer w.deinit(gpa);
    const v = w.runRandom(seed, steps);
    if (cov) |c| c.add(w.cov);
    return v;
}

const workers_max: usize = 16;

pub const SeedViolation = struct { seed: u64, v: Violation };

/// Runs `[first, first + count)` in parallel (bounded by `RAVINE_SIM_THREADS`), reusing one
/// `World` per worker and returning the earliest failing seed deterministically.
pub fn runSeeds(comptime planted: Planted, comptime size: matcher.Size, gpa: std.mem.Allocator, first: u64, count: u64, steps: u64, cov: ?*Coverage) !?SeedViolation {
    if (count == 0) return null;
    const n_workers = sim_threads.workerCount(@intCast(@min(count, workers_max)), workers_max, 1);
    if (n_workers == 1) {
        const w = try World(planted, size).init(gpa, optionsOf(first));
        defer w.deinit(gpa);
        var idx: u64 = 0;
        while (idx < count) : (idx += 1) {
            const seed = first + idx;
            if (idx > 0) try w.reset(optionsOf(seed));
            if (w.runRandom(seed, steps)) |v| return .{ .seed = seed, .v = v };
            if (cov) |c| c.add(w.cov);
        }
        return null;
    }

    var next_idx: std.atomic.Value(u64) = .init(0);
    var stop_at: std.atomic.Value(u64) = .init(count);
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        cov: Coverage = .{},
        fail_idx: u64 = std.math.maxInt(u64),
        v: Violation = undefined,
        err: ?anyerror = null,

        fn run(self: *@This(), first_seed: u64, seed_count: u64, step_count: u64, want_cov: bool, next: *std.atomic.Value(u64), stop: *std.atomic.Value(u64)) void {
            const alloc = self.dbg.allocator();
            var w: ?*World(planted, size) = null;
            defer if (w) |ptr| ptr.deinit(alloc);
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= seed_count or idx >= stop.load(.acquire)) return;
                const seed = first_seed + idx;
                const opts = optionsOf(seed);
                if (w) |ptr| {
                    ptr.reset(opts) catch |err| {
                        self.err = err;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    };
                } else {
                    w = World(planted, size).init(alloc, opts) catch |err| {
                        self.err = err;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    };
                }
                if (w.?.runRandom(seed, step_count)) |v| {
                    self.fail_idx = idx;
                    self.v = v;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                }
                if (want_cov) self.cov.add(w.?.cov);
            }
        }
    };

    var workers: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    const want_cov = cov != null;
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &workers[i], first, count, steps, want_cov, &next_idx, &stop_at }) catch null;
    }
    workers[0].run(first, count, steps, want_cov, &next_idx, &stop_at);
    for (1..n_workers) |i| {
        if (threads[i - 1]) |th| th.join();
    }

    var leaked = false;
    for (workers[0..n_workers]) |*w| {
        if (w.dbg.deinit() == .leak) leaked = true;
    }
    for (workers[0..n_workers]) |*w| {
        if (w.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;

    var win_idx: u64 = count;
    var win_v: Violation = undefined;
    for (workers[0..n_workers]) |*w| {
        if (w.fail_idx < win_idx) {
            win_idx = w.fail_idx;
            win_v = w.v;
        }
    }
    if (win_idx < count) return .{ .seed = first + win_idx, .v = win_v };

    if (cov) |out| {
        for (workers[0..n_workers]) |*w| out.add(w.cov);
    }
    return null;
}

/// The trial's trace for each planted fault, on a ring of one.
pub fn script(p: Planted) []const Action {
    const a_file: Action = .{ .write = .{ .run = run_a, .hidden = false, .net = false } };
    const a_net: Action = .{ .write = .{ .run = run_a, .hidden = false, .net = true } };
    const b_hidden: Action = .{ .write = .{ .run = run_b, .hidden = true, .net = false } };
    const a_grows: Action = .{ .dirty = .{ .run = run_a, .target = 0, .grows = true } };
    const a_writes: Action = .{ .dirty = .{ .run = run_a, .target = 0 } };
    return switch (p) {
        .none => &.{ .{ .cp_moment = 0 }, a_file, a_net, .cp_line, .emit_fact, .emit_net, .drain, .decide },
        // The moment; A writes a file (its report fills the ring) and opens a connection (its
        // report lost); the line; both facts land after it.
        .window_at_line => &.{ .{ .cp_moment = 0 }, a_file, a_net, .cp_line, .emit_fact, .emit_net, .drain, .decide },
        // A writes and B hides a write; their facts land undecided; a restore to the checkpoint
        // takes keys and numbers back; B hides a write again, and A's next write takes the key
        // and the number of B's first.
        .one_count_across_restore => &.{ .{ .cp_moment = 0 }, .cp_line, a_file, b_hidden, .drain, .emit_fact, .emit_fact, .{ .restore_begin = .{ .to = 0 } }, .restore_save, .restore_commit, b_hidden, a_file, .drain, .decide },
        // A's report is still in the ring when its fact is decided.
        .opinion_before_drain => &.{ a_file, .emit_fact, .decide },
        // B hides a write; A's next report fills the ring and the one after is lost; B's fact,
        // with the gap in its window, is given to the run of the latest report.
        .smear_onto_latest_run => &.{ b_hidden, a_file, a_file, .emit_fact, .drain, .decide },
        // A report is lost, then a checkpoint, then A writes: the gap is before its window.
        .gap_reaches_everything => &.{ a_file, a_net, .drain, .emit_fact, .emit_net, .{ .cp_moment = 0 }, .cp_line, a_file, .drain, .emit_fact, .decide },
        // A's report is looked at before its fact lands.
        .report_settled_at_once => &.{ a_file, .drain, .decide, .emit_fact, .decide },
        .opinion_given_twice => &.{ a_file, .drain, .emit_fact, .decide, .decide },
        .last_fact_waits, .nothing_is_sure => &.{ a_file, .drain, .emit_fact, .decide },
        // A writes after checkpoint 0; a restore to it saves 1 and goes back; checkpoint 2 then
        // follows 0, and not 1.
        .receipt_by_place => &.{ .{ .cp_moment = 0 }, .cp_line, a_file, .drain, .emit_fact, .{ .restore_begin = .{ .to = 0 } }, .restore_save, .restore_commit, .{ .cp_moment = 0 }, .cp_line },
        // The recorder has A's first file when it crashes with the second in flight.
        .gap_over_last_line => &.{ a_file, .drain, .emit_fact, a_file, .crash, .restart },
        .fact_before_checkpoint_line => &.{ .{ .cp_moment = 0 }, .cp_line, .{ .cp_moment = 0 }, .cp_line, a_file, .drain, .emit_fact },
        .line_waits_for_later_acts => &.{ .{ .cp_moment = 0 }, a_file, .drain },
        // `B` makes a file, uses it and removes it with no report, inside one transaction.
        .slot_is_a_gap => &.{ .{ .temp = .{ .run = run_b, .held = false, .hidden = true } }, .emit_fact, .decide },
        // A makes a file, `B` links it into a directory the disk source then forgets. A removes its own
        // name in the open, `B` the other with no report, and the inode is freed.
        .names_left_ignored => &.{
            .{ .create = run_a },                         .drain,                                                       .{ .link = .{ .run = run_b, .target = 0 } }, .drain,
            .{ .forget = 1 },                             .{ .unlink = .{ .run = run_a, .target = 0, .first = true } }, .drain,                                      .{ .unlink = .{ .run = run_b, .target = 0, .first = true, .hidden = true } },
            .{ .free = .{ .target = 0, .step = .last } }, .emit_fact,                                                   .emit_fact,                                  .emit_fact,
            .emit_fact,                                   .emit_fact,                                                   .decide,
        },
        // A writes a file and then past its end four times, and all of it is decided at once.
        .full_table_stops => &.{ a_file, .drain, a_grows, .drain, a_grows, .drain, a_grows, .drain, a_grows, .drain, .emit_fact, .emit_fact, .emit_fact, .emit_fact, .emit_fact, .decide },
        // A writes a file; the checkpoint is taken with its transaction under way, and restored to.
        .older_is_hidden => &.{ a_file, .drain, .{ .cp_moment = 1 }, .cp_line, .{ .restore_begin = .{ .to = 0 } }, .emit_fact, .restore_save, .restore_commit, .emit_fact, .decide },
        // `B` writes A's file again, and its data waits at the checkpoint. After a restore to it A writes the
        // file too, and the data of both lands at once.
        .older_is_the_next_ones => &.{
            a_file,        .drain,          .emit_fact, .{ .dirty = .{ .run = run_b, .target = 0 } }, .drain,     .emit_fact,     .{ .cp_moment = 0 }, .cp_line, .{ .restore_begin = .{ .to = 0 } },
            .restore_save, .restore_commit, a_writes,   .drain,                                       .emit_fact, .{ .land = 0 }, .emit_fact,          .decide,
        },
        // A syncs a file; the ring is full when A writes it again; a checkpoint, and the data lands.
        .loss_ends_at_checkpoint => &.{ a_file, .drain, .emit_fact, .{ .sync = 0 }, .drain, .flood, a_writes, .drain, .emit_fact, .{ .cp_moment = 0 }, .cp_line, .{ .land = 0 }, .emit_fact, .decide },
        // A syncs its file, then writes a page of it while the transaction before is being committed.
        .ahead_is_hidden => &.{ a_file, .drain, .emit_fact, .{ .sync = 0 }, .drain, .{ .page = .{ .run = run_a, .target = 0 } }, .drain, .drain, .emit_fact, .decide },
        // A writes a file, and a commit falls between two parts of its data.
        .rest_is_hidden => &.{ a_file, .drain, .emit_fact, .{ .rest = 0 }, .emit_fact, .decide },
        // A syncs its file, then cuts it inside a block.
        .zeroed_is_hidden => &.{ a_file, .drain, .emit_fact, .{ .sync = 0 }, .drain, .{ .trim = .{ .run = run_a, .target = 0 } }, .drain, .emit_fact, .decide },
        // A writes a file again; what it wrote lands within a minute, and is counted with a commit after it.
        .landing_waits_for_commit => &.{ a_file, .drain, .emit_fact, a_writes, .drain, .emit_fact, a_file, .drain, .emit_fact, .{ .land = 0 }, .emit_fact, .decide },
        // A removes a big file, freed over three transactions.
        .going_unsaid => &.{
            .{ .create = run_a },                          .drain,                                         .{ .unlink = .{ .run = run_a, .target = 0, .first = true } }, .drain,
            .{ .free = .{ .target = 0, .step = .going } }, .{ .free = .{ .target = 0, .step = .middle } }, .emit_fact,                                                   .emit_fact,
            .emit_fact,                                    .emit_fact,                                     .decide,
        },
    };
}

pub fn runScript(comptime planted: Planted, gpa: std.mem.Allocator) !?Violation {
    const w = try World(planted, comptime planted.size()).init(gpa, switch (planted) {
        .nothing_is_sure => .{ .ring = max_ring, .no_fault = true },
        .names_left_ignored => .{ .ring = 1, .max_forgets = 1 },
        // Two commits are more than a write's minute apart, and one is not.
        .landing_waits_for_commit => .{ .ring = 1, .commit_ns = 35 * std.time.ns_per_s },
        // A page's write and its sync.
        .ahead_is_hidden => .{ .ring = 2 },
        else => .{ .ring = 1 },
    });
    defer w.deinit(gpa);
    return w.runScript(script(planted));
}

fn isCatcher(p: Planted, law: Law) bool {
    for (catchers(p)) |l| if (l == law) return true;
    return false;
}

pub const Found = struct { seed: u64, v: Violation };

/// The first seed from `first` whose random history breaks a law that catches the planted fault.
pub fn searchFault(comptime planted: Planted, gpa: std.mem.Allocator, first: u64, seeds: u64, steps: u64) !?Found {
    const size = comptime planted.size();
    if (seeds == 0) return null;
    const n_workers = sim_threads.workerCount(@intCast(@min(seeds, workers_max)), workers_max, 1);
    const serial_limit: u64 = if (n_workers == 1) seeds else @min(seeds, 8);
    {
        const w = try World(planted, size).init(gpa, optionsOf(first));
        defer w.deinit(gpa);
        var idx: u64 = 0;
        while (idx < serial_limit) : (idx += 1) {
            const seed = first + idx;
            if (idx > 0) try w.reset(optionsOf(seed));
            if (w.runRandom(seed, steps)) |v| {
                if (isCatcher(planted, v.law)) return .{ .seed = seed, .v = v };
            }
        }
    }
    if (serial_limit >= seeds) return null;

    const rest_first = first + serial_limit;
    const rest_seeds = seeds - serial_limit;
    const rest_workers = sim_threads.workerCount(@intCast(@min(rest_seeds, workers_max)), workers_max, 1);
    var next_idx: std.atomic.Value(u64) = .init(0);
    var stop_at: std.atomic.Value(u64) = .init(rest_seeds);
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init,
        found_idx: u64 = std.math.maxInt(u64),
        v: Violation = undefined,
        err: ?anyerror = null,

        fn run(self: *@This(), first_seed: u64, seed_count: u64, step_count: u64, next: *std.atomic.Value(u64), stop: *std.atomic.Value(u64)) void {
            const alloc = self.dbg.allocator();
            var w: ?*World(planted, size) = null;
            defer if (w) |ptr| ptr.deinit(alloc);
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= seed_count or idx >= stop.load(.acquire)) return;
                const seed = first_seed + idx;
                const opts = optionsOf(seed);
                if (w) |ptr| {
                    ptr.reset(opts) catch |err| {
                        self.err = err;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    };
                } else {
                    w = World(planted, size).init(alloc, opts) catch |err| {
                        self.err = err;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    };
                }
                if (w.?.runRandom(seed, step_count)) |v| {
                    if (isCatcher(planted, v.law)) {
                        self.found_idx = idx;
                        self.v = v;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    }
                }
            }
        }
    };

    var workers: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..rest_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &workers[i], rest_first, rest_seeds, steps, &next_idx, &stop_at }) catch null;
    }
    workers[0].run(rest_first, rest_seeds, steps, &next_idx, &stop_at);
    for (1..rest_workers) |i| {
        if (threads[i - 1]) |th| th.join();
    }

    var leaked = false;
    for (workers[0..rest_workers]) |*w| {
        if (w.dbg.deinit() == .leak) leaked = true;
    }
    for (workers[0..rest_workers]) |*w| {
        if (w.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;

    var win_idx: u64 = rest_seeds;
    var win_v: Violation = undefined;
    for (workers[0..rest_workers]) |*w| {
        if (w.found_idx < win_idx) {
            win_idx = w.found_idx;
            win_v = w.v;
        }
    }
    if (win_idx < rest_seeds) return .{ .seed = rest_first + win_idx, .v = win_v };
    return null;
}

pub fn main(init: std.process.Init) !void {
    sim_threads.configure(init.minimal.environ);
    const args = try sim_args.merged(init.arena.allocator(), try init.minimal.args.toSlice(init.arena.allocator()), 3) orelse usage();
    const number = struct {
        fn of(a: []const [:0]const u8, i: usize, default: u64) u64 {
            if (a.len <= i) return default;
            return std.fmt.parseInt(u64, a[i], 10) catch usage();
        }
    }.of;
    const first = number(args, 1, 1);
    const seeds = number(args, 2, 64);
    const steps = number(args, 3, 400);
    if (seeds == 0 or steps == 0 or !searchFits(first, seeds)) usage();
    const gpa = init.gpa;

    var cov: Coverage = .{};
    inline for (.{ roomy, tight }, .{ "", " with tables of a few places" }) |size, how| {
        if (try runSeeds(.none, size, gpa, first, seeds, steps, &cov)) |fail| {
            std.debug.print("matcher-sim: seed {d}{s}: {t} broken at step {d}: {s}\n", .{ fail.seed, how, fail.v.law, fail.v.step, fail.v.text() });
            std.process.exit(1);
        }
    }
    if (try runScript(.none, gpa)) |v| {
        std.debug.print("matcher-sim: the trial's trace broke {t} with no fault planted: {s}\n", .{ v.law, v.text() });
        std.process.exit(1);
    }
    std.debug.print("matcher-sim: seeds {d} to {d}, {d} steps each: every law held, the liveness laws within their number\n", .{ first, first + seeds - 1, steps });
    std.debug.print("matcher-sim: met {any}\n", .{cov});
    if (cov.hole()) |h| {
        std.debug.print("matcher-sim: the runs never met {s}, so they prove less than they say\n", .{h});
        std.process.exit(1);
    }

    var missed = false;
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        if (try runScript(p, gpa)) |v| {
            const ok = v.law == catchers(p)[0];
            std.debug.print("matcher-sim: planted {t}: the trial's trace {s} {t} at step {d}: {s}\n", .{ p, if (ok) "caught by" else "broke only", v.law, v.step, v.text() });
            if (!ok) missed = true;
        } else {
            std.debug.print("matcher-sim: planted {t}: the trial's trace caught nothing\n", .{p});
            missed = true;
        }
        if (try searchFault(p, gpa, first, @max(seeds * search_times, search_seeds_min), steps)) |found| {
            std.debug.print("matcher-sim: planted {t}: random seed {d} caught by {t} at step {d}: {s}\n", .{ p, found.seed, found.v.law, found.v.step, found.v.text() });
        } else {
            std.debug.print("matcher-sim: planted {t}: no random history caught it\n", .{p});
            missed = true;
        }
    }
    if (missed) std.process.exit(1);
    std.debug.print("matcher-sim: every planted fault caught\n", .{});
}

/// The seeds a planted fault is searched over: this many times the seeds asked for, and no fewer
/// than the least, since the rarest shows in one history of some five hundred.
const search_times = 8;
const search_seeds_min = 4096;

/// Whether every seed a run of `seeds` reaches from `first` is a `u64`, its search included.
fn searchFits(first: u64, seeds: u64) bool {
    return sim_args.seedsFit(first, seeds, search_times) and sim_args.seedsFit(first, search_seeds_min, 1);
}

fn usage() noreturn {
    std.debug.print("usage: matcher-sim [first seed] [seeds] [steps]\n", .{});
    std.process.exit(2);
}

const testing = std.testing;

test "a first seed the search of a planted fault would run past is refused" {
    const last = std.math.maxInt(u64);
    const least = search_seeds_min / search_times;
    try testing.expect(searchFits(1, 64) and searchFits(last - search_seeds_min, 1) and searchFits(last - search_seeds_min, least));
    try testing.expect(!searchFits(last - search_seeds_min + 1, 1) and !searchFits(last - search_seeds_min / 2, least) and !searchFits(last - search_seeds_min - 7, least + 1) and !searchFits(0, last));
}

test "fixed seeds hold every law" {
    var cov: Coverage = .{};
    inline for (.{ roomy, tight }) |size| {
        if (try runSeeds(.none, size, testing.allocator, 1, 24, 200, &cov)) |fail| {
            std.debug.print("seed {d}, {d} reports kept: {t} at step {d}: {s}\n", .{ fail.seed, size.reports, fail.v.law, fail.v.step, fail.v.text() });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(cov.no_fault_histories > 0);
    if (try runScript(.none, testing.allocator)) |v| {
        std.debug.print("the trial's trace: {t}: {s}\n", .{ v.law, v.text() });
        return error.TestUnexpectedResult;
    }
}

test "each exception of a law is needed by the case it is for" {
    const a_file: Action = .{ .write = .{ .run = run_a, .hidden = false, .net = false } };
    const again: Action = .{ .dirty = .{ .run = run_a, .target = 0 } };
    const cases = [_]struct { law: Law, steps: []const Action }{
        // A writes its file, `B` attaches to it, and A writes the file again in the next
        // transaction: the second report can be the attacher's, and accounts for the time of the
        // first write too.
        .{ .law = .honest_attributed, .steps = &.{ a_file, .drain, .emit_fact, again, .touch, again, .drain, .emit_fact, .emit_fact, .decide } },
        // A writes its file and the data waits in memory; `B` writes it with no report, and both
        // land at once.
        .{ .law = .innocent_not_framed, .steps = &.{ a_file, .drain, .emit_fact, again, .{ .share = .{ .run = run_b, .target = 0, .hidden = true } }, .drain, .emit_fact, .emit_fact, .decide } },
    };
    for (cases) |c| for ([_]?Law{ null, c.law }) |without| {
        const w = try World(.none, roomy).init(testing.allocator, .{ .ring = max_ring, .without = without });
        defer w.deinit(testing.allocator);
        const v = try w.runScript(c.steps);
        if (without) |law| try testing.expectEqual(law, v.?.law) else try testing.expectEqual(null, v);
    };
}

test "every planted fault is caught by its law on the trial's trace" {
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        const v = (try runScript(p, testing.allocator)) orelse {
            std.debug.print("planted {t}: not caught\n", .{p});
            return error.TestUnexpectedResult;
        };
        testing.expectEqual(catchers(p)[0], v.law) catch |err| {
            std.debug.print("planted {t}: {s}\n", .{ p, v.text() });
            return err;
        };
    }
}

test "every planted fault is caught on random histories" {
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        if (try searchFault(p, testing.allocator, 1, search_seeds_min, 200) == null) {
            std.debug.print("planted {t}: no random history caught it\n", .{p});
            return error.TestUnexpectedResult;
        }
    }
}
