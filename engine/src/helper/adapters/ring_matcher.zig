//! The kernel's reports and the disk source's facts, fed to the matcher (`reports-matched-to-facts`,
//! `matching-reports-to-facts-v2`, `file-changes-from-outside-v2`).
//!
//! Reports come from the report rings (`helper_daemon.ring_drain`), one `Record` at a time, each
//! decoded field by field as Ravine's kernel writes it (`vm/kernel/patches/0001` to `0007`):
//!
//!   kind          report pser    what the matcher is told
//!   fork          tid (creator)  child = pser, thread = RAVINE_F_THREAD
//!   exec          pser           argv = the record's text, cut after its last whole argument
//!   exit          pser           a process's exit; a thread's (RAVINE_F_THREAD) is no exit of it
//!   create, link, unlink, rename_over
//!                 pser           name: file (dev, ino, gen), tid, entry (aux = directory, text)
//!   rename        pser           name: entry (aux, new name), old (old directory, old name), from
//!                                the text `new\0old\0` and the old directory's 8 bytes, little
//!                                endian
//!   tmpfile       pser           name: no entry
//!   setattr       pser           mode = aux & 0xffff and size = aux >> 16, each when aux32 says it
//!                                was set: the kernel gives both as they are in memory, and the
//!                                disk holds a size only once the data is written back (no size at
//!                                the kernel's limit, 2^48 - 1)
//!   write, mmap_write, mmap_shared
//!                 pser           write: file, tid, mapped for the two mappings; mmap_shared says
//!                                only that the file can be written through one (`may`)
//!   sync          pser           sync: file, next_tid = aux32, head = the number below which the
//!                                file ring's records came, at the head word in aux
//!   blkwrite      pser           blkwrite: offset = ino, len = aux, whatever aux32's way
//!   tcp_syn       pser           flow: v4 ino = saddr | daddr << 32, v6 ino and aux = daddr;
//!                                gen = sport | dport << 16; isn = tid
//!   udp_send      pser           flow as tcp_syn's, IPv4 only
//!   egress        pser (0)       proto = aux32 (6, 17), flow as tcp_syn's, isn = tid, UDP's
//!                                original sport = aux >> 32 when RAVINE_F_UDP
//!   connect       pser           proto by dev (SOCK_STREAM, SOCK_DGRAM); aux32 = family << 16 |
//!                                port; v4 ino = daddr, v6 ino and aux = daddr
//!   ptrace, memwrite
//!                 pser           touch: target = tid, the tracee's or the target's serial
//!   cgroup, rawsock              nothing: no body of the matcher holds them, counted
//!
//! Addresses keep their network order in memory, so the bytes of `ino` and `aux` read little
//! endian are the address in order; ports are in host order. An address is given to the matcher
//! as IPv6, IPv4 mapped (`::ffff:a.b.c.d`).
//!
//! The matcher reads both rings on one scale of numbers. The kernel numbers each ring's slots on
//! its own, pieces among them, so the bridge gives the numbers: one to each record it is handed,
//! in the order the rings are drained, and one to each record the kernel said it dropped or the
//! reader passed over just before it, each told to the matcher as lost in the record's ring
//! before the matcher hears the ring is drained past it. A slot passed over may have been a
//! piece: it is counted lost as a record, which can only widen a gap. A record the matcher
//! cannot hold (a table full, a text longer than it keeps, a name with no text) is lost the
//! same way at its own number, never dropped unsaid. The matcher refuses no loss.
//!
//! A process's own report comes before what it does: the kernel commits its fork before it runs.
//! The rings are two, so before a record of the file ring is numbered the process ring is read up
//! to where it stood. A commit of the disk is given its mark only once both rings were read past
//! where they stood after it was applied, whatever a drain's budget: until then the report of the
//! act behind one of its facts may be unread. What the kernel dropped by then and no record said
//! yet stands in the ring's head, and is told lost at that moment, once.
//!
//! A commit's time is the computer's own as the kernel's records tell it, for the bound on how long
//! after a write its data can land, and so is the time that data written in place lands at. A pause of the computer moves its clock on at once, with
//! nothing written meanwhile: a step from one record to the next counts for at most `step_max_ns`.
//!
//! A record reserved before the last restore or fork (`stale`) is not fed to the new count; the
//! drops it carries are counted lost in it, since nothing says which count they belonged to.
//!
//! A raw write (`blkwrite`) accounts for facts only when it is to the root disk: the bridge is
//! given the root disk's block devices, and a raw write to another (a loop device) is counted and
//! not fed. Its range must be a length past zero that runs neither past 64 bits nor past the
//! disk's size, or it is malformed and lost.
//!
//! The disk source's facts come from the journal's observer, a transaction at a time, each
//! transaction ending with its commit, also one that gave no fact. The matcher has each as it
//! comes and looks at none before `flushFacts`, which the helper calls after it drained the rings:
//! the mark a commit carries is the bridge's next number then, at or past every report of the acts
//! behind it. A data block written in place (the observer's commit 0) joins the next commit the
//! observer applies, the first by which the disk holds it, quiet or not. A gap of the observer is a
//! disk gap of that commit (`Matcher.diskGap`): every file fact from it on is unattributed (`gap`)
//! and no name report of it gets an opinion, while the boundary's facts are untouched. One that
//! only says the observer forgot which blocks a file holds, to make room for a newer file's, leaves
//! every other file as sure as before (`Matcher.forgetBlocks`).

const std = @import("std");
const daemon = @import("helper_daemon");
const matcher = @import("matcher");
const storage = @import("storage");

const ring_drain = daemon.ring_drain;
const observer = storage.observer;
const types = matcher.types;
const Number = types.Number;
const Count = types.Count;
const Tid = types.Tid;
const FileFact = types.FileFact;

/// What the bridge did with what it was handed, for the helper's own counters.
pub const Stats = struct {
    /// Records handed, stale or not.
    records: u64 = 0,
    /// Reports the matcher took.
    reports: u64 = 0,
    /// Records reserved before the last restore or fork, not fed.
    stale_skipped: u64 = 0,
    /// Records the kernel dropped, as the records after them said, counted lost.
    dropped: u64 = 0,
    /// Records whose drop count reached the kernel's limit: at least one more was counted lost.
    dropped_more: u64 = 0,
    /// Slots the reader passed over, counted lost.
    passed_over: u64 = 0,
    /// Numbers counted lost for drops a stale record carried.
    stale_lost: u64 = 0,
    /// A thread's exit, which is no process's.
    thread_exits: u64 = 0,
    /// Cgroup moves: runs are found by the chain of creators, not by cgroups.
    cgroup: u64 = 0,
    /// Raw and packet sockets made: no body of the matcher holds them, so a packet such a socket
    /// sends has no report and its fact is unattributed (`no_report`).
    rawsock: u64 = 0,
    /// A `connect` of a socket neither TCP nor UDP: nothing it says joins a fact.
    connect_other: u64 = 0,
    /// A record of a kind no report has, or with fields no kernel writes: counted lost.
    malformed: u64 = 0,
    /// A name report whose name did not come whole, is longer than the matcher keeps, or is
    /// missing: counted lost.
    names_lost: u64 = 0,
    /// An exec whose arguments were cut to the last whole one the matcher keeps.
    argv_cut: u64 = 0,
    /// A raw block change of a way the kernel does not name (aux32 past 4): still a change.
    blk_unknown_way: u64 = 0,
    /// Raw writes to a disk that is not the root disk: they account for no fact of it.
    other_dev_blkwrites: u64 = 0,
    /// Records counted lost when a count ended (`finishCount`).
    finish_lost: u64 = 0,
    /// The matcher refused a report: counted lost.
    too_many: u64 = 0,
    unknown_count: u64 = 0,
    too_long: u64 = 0,
    matcher_other: u64 = 0,

    /// Facts of the disk source handed, and those read from a journal with no checksums.
    disk_facts: u64 = 0,
    disk_unchecked: u64 = 0,
    /// Gaps the observer said.
    disk_gaps: u64 = 0,
    /// Commits the observer said were applied.
    disk_commits_seen: u64 = 0,
    /// Commits told to the matcher as lost by the disk source.
    disk_lost_commits: u64 = 0,
    /// Facts of data written in place that no commit followed before a restore or a fork.
    disk_orphans: u64 = 0,
};

/// File-ring records whose numbers are kept, to read a sync's head.
pub const seqs_kept = 512;

/// The number of each recent record of the file ring, by its 32-bit sequence number.
const Seqs = struct {
    seq: [seqs_kept]u32 = undefined,
    first: [seqs_kept]Number = undefined,
    start: usize = 0,
    len: usize = 0,
    /// A record was let go to make room.
    evicted: bool = false,

    fn put(s: *Seqs, seq: u32, n: Number) void {
        if (s.len == seqs_kept) {
            s.start = (s.start + 1) % seqs_kept;
            s.len -= 1;
            s.evicted = true;
        }
        const at = (s.start + s.len) % seqs_kept;
        s.seq[at] = seq;
        s.first[at] = n;
        s.len += 1;
    }

    /// The first number of the first record at or past `head`, the gaps before it included;
    /// null when it may have been let go, or no record is.
    fn below(s: *const Seqs, head: u32) ?Number {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const at = (s.start + i) % seqs_kept;
            // Sequence numbers wrap: `seq` is at or past `head` when it is less than half the
            // space after it.
            if (s.seq[at] -% head < 0x8000_0000) {
                if (i == 0 and s.evicted) return null;
                return s.first[at];
            }
        }
        return null;
    }
};

/// The most the time moves from one record to the next.
pub const step_max_ns: u64 = 10 * std.time.ns_per_s;

/// A place of each ring, the drops its head counted there, and the last commit applied by then.
const Goal = struct { at: [ring_drain.rings]u64, drops: [ring_drain.rings]u64, through: Tid };

/// The root disk, as the kernel names it (`new_encode_dev`): every device number its kernel may
/// give the disk the root filesystem lies on, and its size in bytes, past which no raw write
/// lands. A file report on any of them names a file of the filesystem the disk source reads.
pub const Disk = struct {
    devs: []const u32,
    bytes: u64,
};

pub const InitError = types.Error || error{
    /// A disk of no bytes: every raw write would be past its end.
    EmptyDisk,
};

/// What one record says, for the matcher.
const Decoded = union(enum) {
    report: struct { pser: types.Serial, body: types.Body },
    /// Nothing for the matcher; its number is drained.
    none,
    /// It could have said something the matcher cannot be told: its number is lost.
    lost,
};

/// A test's copy of what the matcher was told of the rings: each report and each loss.
pub const Heard = struct {
    reports: std.ArrayList(types.Report) = .empty,
    losses: std.ArrayList(Loss) = .empty,
    /// There was no memory for one of them.
    short: bool = false,

    pub const Loss = struct { count: Count, ring: types.Ring, from: Number, len: u64 };
};
const is_test = @import("builtin").is_test;

/// Asks for the place in the record of the line that the record last read by `tap` took: 0 when it
/// took none, or its line was dropped.
pub const LinesAt = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque) u64,
};

pub const Bridge = struct {
    m: *matcher.Matcher,
    count: Count,
    /// The number the next record gets.
    next: Number,
    /// The number the count opened at: a sync whose head is not known reads from it.
    start: Number,
    stats: Stats = .{},
    seqs: Seqs = .{},
    /// The last commit the observer said was applied in this count.
    last_commit: ?Tid = null,
    /// The newest commit the observer applied or gave up: the disk source has said all it will of
    /// each up to it.
    said_through: ?Tid = null,
    /// The last commit given its mark, and the last whose reports were all read.
    flushed_through: Tid = 0,
    read_through: Tid = 0,
    /// Where the rings must be read to before the commits applied so far are given their mark.
    goal: ?Goal = null,
    /// The rings being read, for the process ring to be read before a file's record; null while
    /// none is.
    rings: ?struct { reader: *ring_drain.Reader, region: ring_drain.Region } = null,
    /// A drain read them once: the reports of a commit may be in them.
    has_rings: bool = false,
    /// The last record's time, and the time the computer ran as they tell it; null before any.
    last_ts: u64 = 0,
    clock: ?u64 = null,
    /// By ring, drops told lost from its head that the next record will say again.
    told: [ring_drain.rings]u64 = @splat(0),
    /// The record line the next event of the disk takes: a fact and a gap take one each, a commit
    /// none. Whoever numbers the lines for the record sets it before an event whose line it knows.
    next_line: u64,
    /// The root disk the disk source reads: what a raw write must change to account for a fact.
    disk: Disk,
    /// Reads every record as it is read, before the matcher hears it: the helper's lines of the
    /// kernel's reports for the record.
    tap: ?ring_drain.Sink = null,
    /// Where the line of each of the kernel's reports is, once `tap` read it.
    lines_at: ?LinesAt = null,
    heard: if (is_test) ?*Heard else void = if (is_test) null else {},

    /// A bridge over `m`, at the count `m` has open, with the record's next fact at `first_line`.
    pub fn init(m: *matcher.Matcher, first_line: u64, disk: Disk) InitError!Bridge {
        if (disk.bytes == 0) return error.EmptyDisk;
        const c = m.count();
        const start = (try m.counts.infoConst(c)).start;
        return .{ .m = m, .count = c, .next = start, .start = start, .next_line = first_line, .disk = disk };
    }

    /// What the matcher holds of the bridge's count; null when it does not know it.
    fn countInfo(self: *const Bridge) ?matcher.counts.CountInfo {
        return self.m.counts.infoConst(self.count) catch |err| switch (err) {
            error.UnknownCount, error.TooMany, error.AlreadyDecided, error.TooLong => null,
        };
    }

    fn onRootDisk(self: *const Bridge, dev: u32) bool {
        for (self.disk.devs) |d| {
            if (d == dev) return true;
        }
        return false;
    }

    /// The file a report names. A file on the root disk is named by the device the disk source
    /// names its facts by, whichever of the disk's numbers the guest's kernel gave it at boot.
    fn fileOf(self: *const Bridge, r: *const ring_drain.Record) types.FileKey {
        const dev = if (self.onRootDisk(r.dev)) self.m.root_dev else r.dev;
        return .{ .dev = dev, .ino = r.ino, .gen = r.gen };
    }

    /// The number the next record gets: the kernel's next number, as a checkpoint's moment and
    /// a fact's mark say it, once the rings are drained.
    pub fn kernelNext(self: *const Bridge) Number {
        return self.next;
    }

    pub fn sink(self: *Bridge) ring_drain.Sink {
        return .{ .ctx = self, .record = recordOf };
    }

    fn recordOf(ctx: *anyopaque, r: *const ring_drain.Record) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx));
        self.takeRecord(r);
    }

    // --- Reports.

    pub fn onRecord(self: *Bridge, r: *const ring_drain.Record) void {
        self.takeRecord(r);
        self.settle();
    }

    fn takeRecord(self: *Bridge, r: *const ring_drain.Record) void {
        switch (r.ring) {
            .file => self.readProcesses(),
            .proc => {},
        }
        if (self.tap) |t| t.record(t.ctx, r);
        self.stats.records += 1;
        const ring = matcherRing(r.ring);
        const line = if (self.lines_at) |at| at.line(at.ctx) else 0;
        const lost = lossBefore(r) - self.takeTold(r);
        if (r.stale) {
            self.stats.stale_skipped += 1;
            if (lost > 0) {
                self.stats.stale_lost += lost;
                self.lose(ring, lost);
            }
            return;
        }
        self.clock = if (self.clock) |c| c + @min(r.ts -| self.last_ts, step_max_ns) else 0;
        self.last_ts = @max(self.last_ts, r.ts);
        self.stats.dropped += r.gap_before;
        if (r.gap_more) self.stats.dropped_more += 1;
        self.stats.passed_over += r.passed_over_before;
        const first = self.next;
        if (lost > 0) self.lose(ring, lost);
        const n = self.next;
        self.next += 1;
        switch (r.ring) {
            .file => self.seqs.put(@truncate(r.seq), first),
            .proc => {},
        }
        switch (self.decode(r)) {
            .report => |rep| self.feed(ring, n, line, rep.pser, rep.body),
            .none => {},
            .lost => self.loseAt(ring, n, 1),
        }
    }

    /// The drops a record says that were told lost before it came.
    fn takeTold(self: *Bridge, r: *const ring_drain.Record) u64 {
        const told = &self.told[@backingInt(r.ring)];
        const n = @min(told.*, r.gap_before);
        told.* = 0;
        return n;
    }

    /// Numbers lost just before a record: what the kernel dropped, at least one more when its
    /// count reached the limit, and the slots the reader passed over.
    fn lossBefore(r: *const ring_drain.Record) u64 {
        return @as(u64, r.gap_before) + @intFromBool(r.gap_more) + r.passed_over_before;
    }

    fn matcherRing(ring: ring_drain.Ring) types.Ring {
        return switch (ring) {
            .proc => .lifecycle,
            .file => .act,
        };
    }

    /// `len` numbers from the next one on are lost in `ring`.
    fn lose(self: *Bridge, ring: types.Ring, len: u64) void {
        const from = self.next;
        self.next += len;
        self.loseAt(ring, from, len);
    }

    fn loseAt(self: *Bridge, ring: types.Ring, from: Number, len: u64) void {
        if (is_test) {
            if (self.heard) |h| h.losses.append(std.testing.allocator, .{ .count = self.count, .ring = ring, .from = from, .len = len }) catch |err| switch (err) {
                error.OutOfMemory => h.short = true,
            };
        }
        self.m.lost(self.count, ring, from, len) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    /// Tells the matcher every number below the next is drained or lost.
    fn settle(self: *Bridge) void {
        const through = self.next;
        // The matcher looks at every open report again once it is told: a drain that read nothing
        // tells it nothing.
        if (self.countInfo()) |info| if (info.drained >= through) return;
        self.m.drained(self.count, through) catch |err| switch (err) {
            error.UnknownCount, error.TooMany, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    fn feed(self: *Bridge, ring: types.Ring, n: Number, line: u64, pser: types.Serial, body: types.Body) void {
        const report: types.Report = .{ .count = self.count, .n = n, .pser = pser, .line = line, .body = body };
        self.m.report(report) catch |err| {
            switch (err) {
                error.TooMany => self.stats.too_many += 1,
                error.UnknownCount => self.stats.unknown_count += 1,
                error.TooLong => self.stats.too_long += 1,
                error.AlreadyDecided, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
            }
            self.loseAt(ring, n, 1);
            return;
        };
        self.stats.reports += 1;
        if (is_test) {
            if (self.heard) |h| h.reports.append(std.testing.allocator, report) catch |err| switch (err) {
                error.OutOfMemory => h.short = true,
            };
        }
    }

    fn decode(self: *Bridge, r: *const ring_drain.Record) Decoded {
        const pser: types.Serial = r.pser;
        const v6 = r.flags & ring_drain.f_v6 != 0;
        switch (r.kind) {
            .fork => return .{ .report = .{
                .pser = r.tid,
                .body = .{ .fork = .{ .child = r.pser, .thread = r.flags & ring_drain.f_thread != 0 } },
            } },
            .exec => {
                const argv = self.argvOf(r);
                return .{ .report = .{ .pser = pser, .body = .{ .exec = .{ .argv = argv } } } };
            },
            .exit => {
                if (r.flags & ring_drain.f_thread != 0) {
                    self.stats.thread_exits += 1;
                    return .none;
                }
                return .{ .report = .{ .pser = pser, .body = .exit } };
            },
            .create => return self.named(r, .create),
            .link => return self.named(r, .link),
            .unlink => return self.named(r, .unlink),
            .rename_over => return self.named(r, .rename_over),
            .rename => return self.renamed(r),
            .tmpfile => return .{ .report = .{ .pser = pser, .body = .{ .name = .{
                .op = .tmpfile,
                .file = self.fileOf(r),
                .tid = r.tid,
                .entry = .{ .parent = r.aux, .name = .{} },
            } } } },
            .setattr => {
                const size = r.aux >> 16;
                return .{ .report = .{ .pser = pser, .body = .{ .setattr = .{
                    .file = self.fileOf(r),
                    .tid = r.tid,
                    .mode = if (r.aux32 & attr_mode != 0) @intCast(r.aux & 0xffff) else null,
                    .size = if (r.aux32 & attr_size == 0 or size == size_limit) null else size,
                    .also = .{
                        .size = r.aux32 & attr_size != 0,
                        .time = r.aux32 & attr_mtime != 0,
                        .owner = r.aux32 & (attr_uid | attr_gid) != 0,
                    },
                } } } };
            },
            .write => return .{ .report = .{ .pser = pser, .body = .{ .write = .{ .file = self.fileOf(r), .tid = r.tid } } } },
            .mmap_write, .mmap_shared => return .{ .report = .{ .pser = pser, .body = .{ .write = .{
                .file = self.fileOf(r),
                .tid = r.tid,
                .mapped = true,
                .may = switch (r.kind) {
                    .mmap_shared => true,
                    else => false,
                },
            } } } },
            .sync => return .{ .report = .{ .pser = pser, .body = .{ .sync = .{
                .file = self.fileOf(r),
                .next_tid = r.aux32,
                .head = self.seqs.below(@truncate(r.aux)) orelse self.start,
            } } } },
            .blkwrite => {
                // A raw write to another disk (a loop device, a second disk) changes no block the
                // disk source reads: it accounts for none of its facts.
                if (!self.onRootDisk(r.dev)) {
                    self.stats.other_dev_blkwrites += 1;
                    return .none;
                }
                if (r.aux == 0) return self.malformed();
                const end = std.math.add(u64, r.ino, r.aux) catch return self.malformed();
                if (end > self.disk.bytes) return self.malformed();
                if (r.aux32 > blk_ways) self.stats.blk_unknown_way += 1;
                return .{ .report = .{ .pser = pser, .body = .{ .blkwrite = .{ .offset = r.ino, .len = r.aux } } } };
            },
            .tcp_syn => return .{ .report = .{ .pser = pser, .body = .{ .tcp_syn = .{ .flow = flowOf(r, v6), .isn = r.tid } } } },
            .udp_send => {
                if (v6) return self.malformed();
                return .{ .report = .{ .pser = pser, .body = .{ .udp_send = .{ .flow = flowOf(r, false) } } } };
            },
            .egress => {
                const proto: types.Proto = switch (r.aux32) {
                    ip_tcp => .tcp,
                    ip_udp => .udp,
                    else => return self.malformed(),
                };
                const original: ?u16 = if (r.flags & ring_drain.f_udp != 0) @intCast((r.aux >> 32) & 0xffff) else null;
                return .{ .report = .{ .pser = pser, .body = .{ .egress = .{
                    .proto = proto,
                    .flow = flowOf(r, v6),
                    .isn = r.tid,
                    .original_sport = original,
                } } } };
            },
            .connect => {
                const proto: types.Proto = switch (r.dev) {
                    sock_stream => .tcp,
                    sock_dgram => .udp,
                    else => {
                        self.stats.connect_other += 1;
                        return .none;
                    },
                };
                const family = r.aux32 >> 16;
                const want: u32 = if (v6) af_inet6 else af_inet;
                if (family != want) return self.malformed();
                const dst = if (v6) v6Of(r.ino, r.aux) else v4Of(@truncate(r.ino));
                return .{ .report = .{ .pser = pser, .body = .{ .connect = .{
                    .proto = proto,
                    .flow = .{ .dst = dst, .dport = @intCast(r.aux32 & 0xffff) },
                } } } };
            },
            .ptrace, .memwrite => return .{ .report = .{ .pser = pser, .body = .{ .touch = .{ .target = r.tid } } } },
            .cgroup => {
                self.stats.cgroup += 1;
                return .none;
            },
            .rawsock => {
                self.stats.rawsock += 1;
                return .none;
            },
            .piece => return self.malformed(),
            _ => return self.malformed(),
        }
    }

    fn malformed(self: *Bridge) Decoded {
        self.stats.malformed += 1;
        return .lost;
    }

    /// The arguments of an exec, up to the last whole one the matcher keeps: an argument cut by
    /// the kernel's limit, a missing piece or the matcher's is never given as a whole one.
    fn argvOf(self: *Bridge, r: *const ring_drain.Record) types.Text {
        const text = if (r.flags & ring_drain.f_fault != 0) "" else r.text;
        const window = text[0..@min(text.len, types.limits.text)];
        const end = if (std.mem.findScalarLast(u8, window, 0)) |last| last + 1 else 0;
        if (end < text.len) self.stats.argv_cut += 1;
        var argv: types.Text = .{};
        @memcpy(argv.buf[0..end], window[0..end]);
        argv.len = @intCast(end);
        return argv;
    }

    fn named(self: *Bridge, r: *const ring_drain.Record, op: types.NameOp) Decoded {
        const name = nameOf(r.text, r.text_whole) orelse {
            self.stats.names_lost += 1;
            return .lost;
        };
        return .{ .report = .{ .pser = r.pser, .body = .{ .name = .{
            .op = op,
            .file = self.fileOf(r),
            .tid = r.tid,
            .entry = .{ .parent = r.aux, .name = name },
        } } } };
    }

    fn renamed(self: *Bridge, r: *const ring_drain.Record) Decoded {
        const parts = renameOf(r.text, r.text_whole) orelse {
            self.stats.names_lost += 1;
            return .lost;
        };
        return .{ .report = .{ .pser = r.pser, .body = .{ .name = .{
            .op = .rename,
            .file = self.fileOf(r),
            .tid = r.tid,
            .entry = .{ .parent = r.aux, .name = parts.new },
            .old = .{ .parent = parts.old_dir, .name = parts.old },
        } } } };
    }

    // --- Facts of the disk.

    pub fn onDiskEvent(self: *Bridge, ev: observer.Event) void {
        const line = self.next_line;
        self.next_line += switch (ev) {
            .fact => 1,
            // The events the observer left out took their numbers.
            .gap => |g| switch (g.reason) {
                .left_out => g.events,
                .journal, .transaction, .replayed_transaction, .metadata_outside_journal, .structure, .name_too_long, .table_full, .evicted, .resync, .partial_block, .zeroes_unread, .names_unknown, .taken_back, .written_back => 1,
            },
            .commit => 0,
        };
        switch (ev) {
            .fact => |*f| {
                self.stats.disk_facts += 1;
                if (f.checksum_unchecked) self.stats.disk_unchecked += 1;
                // The clock is that of the last record read, so no later than now.
                if (f.commit == 0) self.m.landsAt(self.clock);
                self.m.fact(self.count, f.commit, line, &f.fact) catch |err| switch (err) {
                    error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
                };
            },
            .commit => |t| self.applied(t),
            .gap => |g| {
                // A transaction the observer gave up, or passed over to follow the log again, will
                // never be said applied: it counts as delivered, a gap. Any other gap is of a
                // block, a structure or a table, in a transaction still to come.
                const abandoned = switch (g.reason) {
                    // The log a kernel found is of transactions before this run, and none is missing.
                    .written_back => return,
                    .transaction, .replayed_transaction, .resync => g.commit != 0,
                    .journal, .metadata_outside_journal, .structure, .name_too_long, .table_full, .evicted, .partial_block, .zeroes_unread, .left_out, .names_unknown, .taken_back => false,
                };
                self.stats.disk_gaps += 1;
                const one_file = switch (g.reason) {
                    .evicted => true,
                    // A file with more runs of blocks than the observer keeps, or its own tables; a directory,
                    // or a block that says of none.
                    .table_full, .names_unknown => g.ino != 0,
                    .journal, .transaction, .replayed_transaction, .metadata_outside_journal, .structure, .name_too_long, .resync, .partial_block, .zeroes_unread, .left_out, .taken_back, .written_back => false,
                };
                if (one_file) return self.m.forgetBlocks(g.ino, g.commit);
                // A gap of a transaction names it; one of a block written in place reaches the
                // next commit, by which the disk holds it.
                self.lostCommit(if (g.commit != 0) g.commit else self.nextCommit(), abandoned);
            },
        }
    }

    /// The commit after the last one the observer said, by which data written in place now is
    /// on the disk.
    fn nextCommit(self: *const Bridge) Tid {
        if (self.last_commit) |t| return t +% 1;
        const info = self.countInfo() orelse return 1;
        return info.commit +% 1;
    }

    /// The disk source lost commit `tid`, or part of it. The matcher holds every file fact and
    /// name report from it on as a gap.
    /// `over` says the observer will never say it was applied: only then does it count as
    /// delivered. A gap of a transaction the observer could not read, of a block written in
    /// place, or of a fact of a commit not applied yet waits for that commit's own event.
    fn lostCommit(self: *Bridge, tid: Tid, over: bool) void {
        self.stats.disk_lost_commits += 1;
        self.m.diskGap(self.count, tid) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
        // The matcher holds it as a gap: a restore up to it waits for nothing that will come.
        if (over) self.saidThrough(tid);
    }

    fn saidThrough(self: *Bridge, tid: Tid) void {
        self.said_through = if (self.said_through) |t| @max(t, tid) else tid;
    }

    /// Commit `tid` was applied, with or without facts: the data written in place before it is
    /// on the disk by it, and joins it.
    fn applied(self: *Bridge, tid: Tid) void {
        self.stats.disk_commits_seen += 1;
        self.last_commit = tid;
        self.saidThrough(tid);
        self.m.applied(self.count, tid) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    /// Gives the commits the observer applied the bridge's next number as their mark, those whose
    /// reports were all read, and says the disk source delivered up to the last of them. The helper
    /// calls it once it drained the rings after the facts were seen.
    pub fn flushFacts(self: *Bridge) void {
        const applied_to = self.last_commit orelse self.flushed_through;
        const ready = if (self.has_rings) self.read_through else applied_to;
        if (ready > self.flushed_through) {
            self.flushed_through = ready;
            self.m.flush(self.count, self.next, self.clock, ready) catch |err| switch (err) {
                error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
            };
        }
        const said = self.said_through orelse return;
        const through = if (applied_to > self.flushed_through) @min(said, self.flushed_through) else said;
        // Told once: a lost commit keeps it as it is on every later flush.
        if (self.countInfo()) |info| if (info.delivered >= through) return;
        self.m.delivered(self.count, through) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    /// A checkpoint was taken: its moment is now, with the rings and the disk read up to it. The
    /// journal can have a transaction committing and another running past the last one applied,
    /// both begun before it: a fact is said to come after the moment only when it surely does.
    /// `connections` is the number of the last connection the boundary began, read once the rings
    /// were: a line says it when the connection ends.
    pub fn checkpoint(self: *Bridge, connections: u64) void {
        const begun: Tid = if (self.last_commit) |t| t +| 2 else std.math.maxInt(Tid);
        const held = if (self.countInfo()) |info| info.commit else 0;
        self.m.checkpoint(.{
            .count = self.count,
            .kernel = self.next,
            .kernel_at_line = self.next,
            .commit = begun,
            .applied = self.last_commit orelse held,
            .boundary = connections,
        }) catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => self.stats.matcher_other += 1,
        };
    }

    /// The computer stopped for good, and the rings were read for the last time: the disk holds the
    /// data written in place after its last commit, which no other will follow.
    pub fn finish(self: *Bridge) void {
        self.ringsGone();
        if (self.m.waiting() > 0) self.applied(self.nextCommit());
        self.flushFacts();
    }

    /// Nothing more will be read of the rings: what a commit waits for is not coming.
    pub fn ringsGone(self: *Bridge) void {
        self.has_rings = false;
        self.goal = null;
    }

    /// The guest's kernel reports, and nothing can read it: whoever made what the disk or the boundary
    /// saw since the last time may have been reported, so a report is lost among each.
    pub fn ringsUnread(self: *Bridge) void {
        self.ringsGone();
        self.lose(.act, 1);
        self.settle();
    }

    // --- The rings.

    /// Drains both rings, at most `budget` slots of each, and settles. The process ring is read
    /// further when a record of the file ring asks for it.
    pub fn drainRings(self: *Bridge, reader: *ring_drain.Reader, region: ring_drain.Region, budget: usize) [2]ring_drain.Stop {
        self.has_rings = true;
        self.rings = .{ .reader = reader, .region = region };
        defer self.rings = null;
        if (self.goal == null) if (self.last_commit) |t| if (t > self.read_through) {
            // The file ring's first: a process whose record is before it was reported before that.
            const f = headOf(reader, region, .file);
            const p = headOf(reader, region, .proc);
            self.goal = .{ .at = .{ p.at, f.at }, .drops = .{ p.drops, f.drops }, .through = t };
        };
        const a = reader.drain(region, .proc, budget, self.sink());
        const b = reader.drain(region, .file, budget, self.sink());
        self.settle();
        if (self.goal) |g| if (reader.cursor[0] >= g.at[0] and reader.cursor[1] >= g.at[1]) {
            for ([_]types.Ring{ .lifecycle, .act }, 0..) |ring, i| {
                // The record that will say them is still to come.
                if (reader.cursor[i] > g.at[i] or g.drops[i] <= self.told[i]) continue;
                self.lose(ring, g.drops[i] - self.told[i]);
                self.told[i] = g.drops[i];
            }
            self.settle();
            self.read_through = g.through;
            self.goal = null;
        };
        return .{ a, b };
    }

    /// Where a ring's next record will be, and how many the kernel dropped since the last. A head
    /// further than the ring holds is forged: nothing of it is waited for.
    fn headOf(reader: *const ring_drain.Reader, region: ring_drain.Region, ring: ring_drain.Ring) struct { at: u64, drops: u64 } {
        const i: usize = @backingInt(ring);
        const head = ring_drain.headWord(region, ring);
        const ahead = (head -% reader.cursor[i]) & ring_drain.seq_mask;
        if (ahead > reader.layout.nslots[i]) return .{ .at = reader.cursor[i], .drops = 0 };
        return .{ .at = reader.cursor[i] + ahead, .drops = (head >> 32) & ring_drain.drops_max };
    }

    /// Reads the process ring up to where it stands, before a record of the file ring is numbered.
    fn readProcesses(self: *Bridge) void {
        const rings = self.rings orelse return;
        const until = headOf(rings.reader, rings.region, .proc).at;
        // Once for each record of the file ring, with no time for the guest to write in between.
        const counted = rings.reader.counts_stalls;
        rings.reader.counts_stalls = false;
        defer rings.reader.counts_stalls = counted;
        while (rings.reader.cursor[0] < until) {
            const from = rings.reader.cursor[0];
            // One slot more than there are to read: with a range pinned, the reader keeps one of its
            // budget for the pins, or gives them every other drain of a single slot.
            _ = rings.reader.drain(rings.region, .proc, @intCast(until - from + 1), self.sink());
            // A slot reserved and not written yet: the reader waits for it across drains.
            if (rings.reader.cursor[0] == from) return;
        }
    }

    /// A restore to the checkpoint whose moment is `to`, or a fork from it, while every vCPU is
    /// stopped. What `Matcher.restore` asks is checked first, and the rings do not move nor a
    /// fact is fed when it is missing. Then the old count is closed whole
    /// (`finishCount`): every committed record is read, wherever it lies among slots reserved
    /// and never committed, and what no record will say (a record whose pieces never came, the
    /// slots reserved and never committed, drops the kernel counted in its head) is lost in it,
    /// with every slot still reserved kept pinned before the tail. Data written in place that
    /// no commit followed is a disk gap of it. The commits applied are flushed last, so that their
    /// mark is past every report read. Then the matcher opens the new count and the
    /// rings' generation changes, which lets the pins go: a record reserved before is stale. A
    /// refusal of the matcher there leaves the generation and the pins as they were, and
    /// everything read is in the old count, accounted. The new count's numbers go on from the
    /// moment's.
    pub fn onRestoreOrFork(self: *Bridge, reader: *ring_drain.Reader, region: ring_drain.Region, to: types.Moment, disk_head: Tid) matcher.Error!Count {
        // What `Matcher.restore` asks is checked before the rings move or a fact is fed: room for
        // a count, a moment of a count it knows, and the disk delivered up to `disk_head` once the
        // commits applied are flushed.
        if (self.m.counts.len >= types.limits.counts) return error.TooMany;
        if (to.count >= self.m.counts.len) return error.UnknownCount;
        const now = (try self.m.counts.infoConst(self.count)).delivered;
        if (@max(now, self.said_through orelse 0) < disk_head) return error.DiskNotDelivered;
        // The rings first: every report left in them is numbered below the mark the facts then get,
        // inside their window.
        const losses = reader.finishCount(region, self.sink());
        for (losses, [_]types.Ring{ .lifecycle, .act }) |l, ring| {
            const n = l.records + @intFromBool(l.more);
            if (n == 0) continue;
            self.stats.finish_lost += n;
            self.lose(ring, n);
        }
        self.settle();
        // Data written in place that no commit followed: its facts are a gap, as what the count's
        // disk would have shown of a commit that never came.
        const orphans = self.m.waiting();
        if (orphans > 0) {
            self.stats.disk_orphans += orphans;
            const t = self.nextCommit();
            self.lostCommit(t, true);
            self.applied(t);
        }
        // Everything the rings held was read.
        if (self.last_commit) |t| self.read_through = @max(self.read_through, t);
        self.flushFacts();
        // Refused here, the generation stays, and the slots still reserved stay pinned.
        const c = try self.m.restore(to, self.next, disk_head);
        _ = reader.bumpGeneration(region);
        self.count = c;
        self.next = to.kernel;
        self.start = to.kernel;
        self.seqs = .{};
        self.last_commit = null;
        self.said_through = null;
        self.flushed_through = to.held();
        self.read_through = to.held();
        self.goal = null;
        self.told = @splat(0);
        self.last_ts = 0;
        self.clock = null;
        return c;
    }
};

fn isEmpty(stop: ring_drain.Stop) bool {
    return switch (stop) {
        .empty => true,
        .pieces_pending, .budget => false,
    };
}

/// setattr's size is cut at 2^48 - 1: that value says only "this or more".
const size_limit: u64 = (1 << 48) - 1;
/// The attributes a setattr says were set, as Linux numbers them (`ATTR_MODE` and those after it).
const attr_mode = 1;
const attr_uid = 2;
const attr_gid = 4;
const attr_size = 8;
const attr_mtime = 32;
/// blkwrite's ways (`enum ravine_blk_op`): write, discard, secure erase, zero-out, punch.
const blk_ways = 4;
const ip_tcp = 6;
const ip_udp = 17;
const af_inet = 2;
const af_inet6 = 10;
const sock_stream = 1;
const sock_dgram = 2;

/// An IPv4 address the kernel copied in network order into a 32-bit field, IPv4 mapped.
pub fn v4Of(raw: u32) u128 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, raw, .little);
    return 0xffff_0000_0000 | @as(u128, std.mem.readInt(u32, &bytes, .big));
}

/// An IPv6 address whose bytes 0 to 7 the kernel copied into `lo` and 8 to 15 into `hi`.
pub fn v6Of(lo: u64, hi: u64) u128 {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], lo, .little);
    std.mem.writeInt(u64, bytes[8..16], hi, .little);
    return std.mem.readInt(u128, &bytes, .big);
}

/// The flow of a `tcp_syn`, `udp_send` or `egress`: ports in `gen`, addresses in `ino` (and
/// `aux` for IPv6, where only the destination is said).
fn flowOf(r: *const ring_drain.Record, v6: bool) types.Flow {
    const sport: u16 = @intCast(r.gen & 0xffff);
    const dport: u16 = @intCast(r.gen >> 16);
    if (v6) return .{ .dst = v6Of(r.ino, r.aux), .sport = sport, .dport = dport };
    return .{
        .src = v4Of(@truncate(r.ino)),
        .sport = sport,
        .dst = v4Of(@truncate(r.ino >> 32)),
        .dport = dport,
    };
}

/// An entry's name, when it came whole, is not empty and the matcher keeps it.
fn nameOf(text: []const u8, whole: bool) ?types.Name {
    if (!whole or text.len == 0) return null;
    return types.Name.of(text) catch |err| switch (err) {
        error.TooLong, error.TooMany, error.UnknownCount, error.AlreadyDecided => null,
    };
}

pub const Rename = struct { new: types.Name, old: types.Name, old_dir: u64 };

/// A rename's text as patch 0001 writes it: the new name, a NUL, the old name, a NUL, and the
/// old directory's inode number in 8 bytes, little endian.
pub fn renameOf(text: []const u8, whole: bool) ?Rename {
    if (!whole or text.len < 4 + 8) return null;
    const names = text[0 .. text.len - 8];
    const old_dir = std.mem.readInt(u64, text[text.len - 8 ..][0..8], .little);
    if (names[names.len - 1] != 0) return null;
    const both = names[0 .. names.len - 1];
    const nul = std.mem.findScalar(u8, both, 0) orelse return null;
    const old = both[nul + 1 ..];
    if (std.mem.findScalar(u8, old, 0) != null) return null;
    return .{
        .new = nameOf(both[0..nul], true) orelse return null,
        .old = nameOf(old, true) orelse return null,
        .old_dir = old_dir,
    };
}
