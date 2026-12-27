//! What the lines of a computer's record say of where the lines of its helper's sources belong, read
//! a line at a time in the order of the record.
//!
//! The helper has four sources (`Which`): the boundary, the disk tap, Ravine's kernel and the
//! program's account of its calls. What they say comes to the record by another road than the line
//! of the checkpoint that holds it, so where a line is says nothing. A source of version
//! `tagged_version` names, in each line, the checkpoint that what it says came after (`since`), the
//! newest the disk then held; the stretch of a checkpoint holds the lines from the checkpoint taken
//! just before it, on the same computer, up to it. The mark of a moment, a `control` line, goes in
//! before the first line after that moment: once a mark names a checkpoint or a newer one, its
//! helper's lines of that source from before it have all come, but for a mark that says some may still
//! come (`unread`), with a gap before it. `Tap` reads one source, and `Taps` all four, each by the same
//! rules.
//!
//! Each start of a computer has a helper of its own, one process, whose first line is a mark: where
//! the disk was as it started. The engine's lines say when a helper may run and when it is known
//! gone: `computer_state`, the start of an operation that takes a checkpoint, the checkpoints, and
//! that the computer went back to one. A helper gone may have had lines no one read, and an ordinary
//! power-off ends its process as a crash does. So what a stretch says is, from the least to the
//! most:
//!
//! - nothing, once every line of it has come;
//! - that lines may still come (`Said.waits`), while the helper it was taken of may run;
//! - a gap: a line of the record that says so, or, when no line does, that the helper was gone
//!   (`Said.lost`).
//!
//! A gap may hold lines from the newest mark read of its helper up to an end: the next mark, or the
//! next checkpoint asked for once its helper is gone. It is told in each stretch it may reach into.
//!
//! A restore has its save taken by the helper that runs, stops it afterwards, and starts another
//! from the save: what the first did in between names the same checkpoint as what the second does,
//! and its files were put away with the disk. It is of no stretch.

const std = @import("std");
const receipts = @import("export.zig");

const Line = receipts.Line;

/// The field of an engine's line that says it was written again, in place of one the record lost.
pub const written_again = "written_again";

/// The first line missing where `l` says that the record lost its lines from there to its end, as a
/// start found it (`recorder.Scope`): whatever sources wrote them.
fn lostFrom(l: *const Line) ?u64 {
    if (!std.mem.eql(u8, l.kind, "gap") or !receipts.fromOutside(l, "recorder")) return null;
    if (l.object.get("count") != null or l.object.get("named") == null) return null;
    return receipts.intField(l.object, "first_line");
}

/// A source of the helper's.
pub const Which = enum {
    boundary,
    disk_tap,
    kernel_ring,
    program_account,

    /// The source as the record's lines name it, one object of JSON.
    pub fn json(w: Which) []const u8 {
        return switch (w) {
            .boundary => "{\"outside\":\"boundary\"}",
            .disk_tap => "{\"outside\":\"disk_tap\"}",
            .kernel_ring => "{\"inside\":\"kernel_ring\"}",
            .program_account => "{\"inside\":\"cli_report\"}",
        };
    }

    /// What a receipt lacks when lines of the source are missing, in its own words.
    pub fn lacks(w: Which) []const u8 {
        return switch (w) {
            .boundary => "hosts and calls",
            .disk_tap => "file changes",
            .kernel_ring => "reports of Ravine's kernel",
            .program_account => "reports of programs",
        };
    }

    /// The source a value of `source` names; null for any other.
    fn named(v: std.json.Value) ?Which {
        const o = switch (v) {
            .object => |o| o,
            else => return null,
        };
        if (receipts.strField(o, "outside")) |who| {
            if (std.mem.eql(u8, who, "boundary")) return .boundary;
            if (std.mem.eql(u8, who, "disk_tap")) return .disk_tap;
        } else if (receipts.strField(o, "inside")) |who| {
            if (std.mem.eql(u8, who, "kernel_ring")) return .kernel_ring;
            if (std.mem.eql(u8, who, "cli_report")) return .program_account;
        }
        return null;
    }

    /// The source that wrote `l`: null for any other.
    pub fn of(l: *const Line) ?Which {
        return named(l.object.get("source") orelse return null);
    }

    /// `of`, from the bytes of a stored line alone: the recorder writes the source before anything
    /// a source or a program chose.
    fn ofRaw(raw: []const u8) ?Which {
        const field = ",\"source\":";
        const at = std.mem.indexOf(u8, raw, field) orelse return null;
        const rest = raw[at + field.len ..];
        for (std.enums.values(Which)) |w| if (std.mem.startsWith(u8, rest, w.json())) return w;
        return null;
    }
};

/// What a line of a source says of where it belongs, read from its bytes alone.
pub const Tag = struct {
    which: Which,
    since: u64,

    /// `since` is the last field a helper writes.
    pub fn of(raw: []const u8) ?Tag {
        if (raw.len < 2 or raw[raw.len - 1] != '}') return null;
        var at = raw.len - 1;
        while (at > 0 and std.ascii.isDigit(raw[at - 1])) at -= 1;
        if (!std.mem.endsWith(u8, raw[0..at], ",\"since\":")) return null;
        const since = std.fmt.parseInt(u64, raw[at .. raw.len - 1], 10) catch return null;
        return .{ .which = Which.ofRaw(raw) orelse return null, .since = since };
    }
};

/// What a stretch says of each source when no line of the record does.
pub const Unsaid = struct {
    of: std.EnumArray(Which, Said) = .initFill(.{}),

    pub fn add(u: *Unsaid, other: Unsaid) void {
        for (std.enums.values(Which)) |w| u.of.getPtr(w).add(other.of.get(w));
    }

    /// The same of `w` alone.
    pub fn only(u: *const Unsaid, w: Which) Unsaid {
        var out: Unsaid = .{};
        out.of.set(w, u.of.get(w));
        return out;
    }
};

/// What a stretch says of one source when no line of the record does.
pub const Said = struct {
    waits: bool = false,
    lost: bool = false,

    pub fn add(s: *Said, other: Said) void {
        s.waits = s.waits or other.waits;
        s.lost = s.lost or other.lost;
    }
};

/// A checkpoint taken: what comes after `before`, the one taken just before it on the same
/// computer or 0, up to it. `restored`: the computer went back to its parent in between.
pub const Stretch = struct { id: u64, seq: u64, before: u64, restored: bool };

/// What a record says of where the lines of each source of its helpers belong.
pub const Taps = struct {
    of: std.EnumArray(Which, Tap),
    /// Where the record lost its lines up to what was its end then, in order.
    losses: std.ArrayList(Loss) = .empty,

    /// The lines lost may have been of each checkpoint whose own line was among them, written again
    /// after it, and of the next one taken: what ran went on while the engine was gone.
    pub const Loss = struct {
        /// The line that says so.
        seq: u64,
        /// The last checkpoint taken before it, and the first after it that is no line written again.
        after: u64,
        upto: u64 = Tap.no_end,

        fn reaches(g: *const Loss, s: *const Stretch) bool {
            return g.after < s.id and g.upto > s.before;
        }

        fn toldBy(g: *const Loss, s: *const Stretch, told: ?*const Stretch) bool {
            return g.reaches(s) and !(if (told) |before| g.reaches(before) else false);
        }
    };

    /// `expected`: `Tap.expected`, the same for each source of a helper.
    pub fn init(expected: bool) Taps {
        return .{ .of = .initFill(.{ .expected = expected }) };
    }

    pub fn deinit(ts: *Taps, gpa: std.mem.Allocator) void {
        for (&ts.of.values) |*t| t.deinit(gpa);
        ts.losses.deinit(gpa);
        ts.losses = .empty;
    }

    /// Another that says the same, and goes on by itself.
    pub fn clone(ts: *const Taps, gpa: std.mem.Allocator) error{OutOfMemory}!Taps {
        var out: Taps = .init(false);
        errdefer out.deinit(gpa);
        for (&ts.of.values, &out.of.values) |*t, *o| try t.cloneInto(o, gpa);
        out.losses = try ts.losses.clone(gpa);
        return out;
    }

    /// Whether a line of this kind says something here beyond what `Tag.of` reads of it: no other
    /// need be read whole.
    pub fn reads(kind: []const u8, is_report: bool) bool {
        // The mark of a moment is a line of its source, and so a report of one inside.
        if (std.mem.eql(u8, "control", kind)) return true;
        if (is_report) return false;
        for ([_][]const u8{ "mark", "gap", "computer_state", "operation_started", "computer_checkpoint" }) |k| {
            if (std.mem.eql(u8, k, kind)) return true;
        }
        return false;
    }

    /// Takes in the next line of the record: whole, or not at all when there is no memory.
    pub fn take(ts: *Taps, gpa: std.mem.Allocator, l: *const Line) error{OutOfMemory}!void {
        for (&ts.of.values) |*t| try t.room(gpa);
        try ts.losses.ensureUnusedCapacity(gpa, 1);
        if (receipts.fromEngine(l)) {
            ts.takenAfterLoss(l);
            for (&ts.of.values) |*t| t.engineLine(l);
        } else if (lostFrom(l) != null) {
            ts.losses.appendAssumeCapacity(.{ .seq = l.seq, .after = ts.of.getPtrConst(.disk_tap).lastTaken() });
        } else if (receipts.fromOutside(l, "recorder")) {
            ts.countLine(l);
        } else if (Which.of(l)) |w| try ts.of.getPtr(w).ownLine(gpa, l);
    }

    /// Takes in a line that names a checkpoint, and is no mark: as `take`.
    pub fn fact(ts: *Taps, gpa: std.mem.Allocator, seq: u64, tag: Tag) error{OutOfMemory}!void {
        return ts.of.getPtr(tag.which).fact(gpa, seq, tag.since);
    }

    /// Ends the last loss at the checkpoint `l` takes, unless its line is one written again.
    fn takenAfterLoss(ts: *Taps, l: *const Line) void {
        if (ts.losses.items.len == 0 or !std.mem.eql(u8, l.kind, "computer_checkpoint")) return;
        const last = &ts.losses.items[ts.losses.items.len - 1];
        if (last.upto != Tap.no_end or !isTrue(l, "taken") or isTrue(l, written_again)) return;
        last.upto = receipts.intField(l.object, "checkpoint") orelse return;
    }

    /// The line that says what the record lost last before line `seq`.
    pub fn lossBefore(ts: *const Taps, seq: u64) ?u64 {
        var i = ts.losses.items.len;
        while (i > 0) {
            i -= 1;
            if (ts.losses.items[i].seq < seq) return ts.losses.items[i].seq;
        }
        return null;
    }

    /// What the recorder says of a count.
    fn countLine(ts: *Taps, l: *const Line) void {
        const count_o = switch (l.object.get("count") orelse return) {
            .object => |o| o,
            else => return,
        };
        const id = receipts.intField(count_o, "id") orelse return;
        if (std.mem.eql(u8, l.kind, "gap")) {
            // A gap of unknown size is its count's end.
            const whole = if (l.object.get("missing")) |v| v == .null else false;
            for (&ts.of.values) |*t| if (t.countOf(id)) |c| {
                const h = c.helper orelse return;
                return if (whole) t.lost(l.seq, id, h) else t.gap(l.seq, id, h);
            };
            return;
        }
        if (!std.mem.eql(u8, l.kind, "mark")) return;
        const what = receipts.strField(l.object, "mark") orelse return;
        if (std.mem.eql(u8, what, "count_end")) {
            for (&ts.of.values) |*t| if (t.countOf(id) != null) return t.ended(id);
            return;
        }
        if (!std.mem.eql(u8, what, "count_open")) return;
        const w = Which.named(count_o.get("source") orelse return) orelse return;
        const tagged = (receipts.intField(l.object, "source_version") orelse 0) >= Tap.tagged_version;
        ts.of.getPtr(w).opened(l.seq, id, processOf(l), tagged);
        // Every source of a helper is of one version, and an older helper may lack one: nothing is
        // waited for of a source that would name no checkpoint. But the disk tap named them before
        // the others did, so one of those says nothing of it.
        if (!tagged) for (std.enums.values(Which)) |other| {
            if (other == .disk_tap and w != .disk_tap) continue;
            const t = ts.of.getPtr(other);
            if (t.time.stands == .unheard) t.time.stands = .ended;
        };
    }

    /// Whether some line of the record names a checkpoint, or may: else each stretch is cut by the
    /// places of its lines.
    pub fn names(ts: *const Taps) bool {
        if (ts.losses.items.len > 0) return true;
        for (&ts.of.values) |*t| if (t.helpers.items.len > 0) return true;
        return false;
    }

    /// The stretch that ends at checkpoint `id`: the engine's lines alone say it, so it is the same
    /// for each source.
    pub fn stretchOf(ts: *const Taps, id: u64) ?Stretch {
        return ts.of.getPtrConst(.disk_tap).stretchOf(id);
    }

    /// What comes after the last checkpoint taken: no line says yet where it ends.
    pub fn open(ts: *const Taps) Stretch {
        const t = ts.of.getPtrConst(.disk_tap);
        return .{ .id = Tap.no_end, .seq = Tap.no_end, .before = t.lastTaken(), .restored = t.went_back };
    }

    /// The first line from which those of the source `w` that name the checkpoint `since` in the count
    /// `count`, if they name one, belong to the stretch `s`; null when none of them does.
    pub fn firstOf(ts: *const Taps, w: Which, count: ?u64, since: u64, s: *const Stretch) ?u64 {
        return ts.of.getPtrConst(w).firstOf(count, since, s);
    }

    /// Whether `l` belongs to the stretch `s`; null for a line that is cut by its place or its
    /// number, as all others are. `told` is the stretch before `s` in the same answer, if any: a gap
    /// that reaches both is told there, once. The stretches a gap reaches follow one another, so
    /// no earlier one need be asked.
    pub fn holds(ts: *const Taps, l: *const Line, s: *const Stretch, told: ?*const Stretch) ?bool {
        if (Which.of(l)) |w| return ts.of.getPtrConst(w).holds(l, s);
        if (lostFrom(l) != null) for (ts.losses.items) |*g| if (g.seq == l.seq) return g.toldBy(s, told);
        const t, const count = ts.gapCount(l) orelse return null;
        if (count.helper == null) return null;
        // One let go is told by no line (`said`).
        const g = t.gapAt(l.seq) orelse return false;
        return g.toldBy(s, told);
    }

    /// The count whose lines a line of the recorder says are missing, and its source.
    fn gapCount(ts: *const Taps, l: *const Line) ?struct { *const Tap, *const Tap.Count } {
        if (!std.mem.eql(u8, l.kind, "gap") or !receipts.fromOutside(l, "recorder")) return null;
        const id = switch (l.object.get("count") orelse return null) {
            .object => |o| receipts.intField(o, "id") orelse return null,
            else => return null,
        };
        for (&ts.of.values) |*t| if (t.countOf(id)) |count| return .{ t, count };
        return null;
    }

    /// Whether `l` says that changes of the disk are missing: a gap of the disk tap's count, one it
    /// says itself, or lines of the record lost, for any source's may be among them.
    pub fn saysFilesMissing(ts: *const Taps, l: *const Line) bool {
        if (lostFrom(l) != null) return true;
        if (std.mem.eql(u8, l.kind, "disk_gap")) return receipts.fromOutside(l, "disk_tap");
        const t, _ = ts.gapCount(l) orelse return false;
        return t == ts.of.getPtrConst(.disk_tap);
    }

    /// The lines that hold all `holds` may keep for `s`: after the first number, up to the second.
    pub fn window(ts: *const Taps, s: *const Stretch, told: ?*const Stretch) ?[2]u64 {
        var out: ?[2]u64 = null;
        for (&ts.of.values) |*t| if (t.window(s, told)) |w| {
            out = if (out) |o| .{ @min(o[0], w[0]), @max(o[1], w[1]) } else w;
        };
        for (ts.losses.items) |*g| if (g.toldBy(s, told)) {
            out = if (out) |o| .{ @min(o[0], g.seq - 1), @max(o[1], g.seq) } else .{ g.seq - 1, g.seq };
        };
        return out;
    }

    /// What the stretch `s` says that no line of the record does.
    pub fn said(ts: *const Taps, s: *const Stretch) Unsaid {
        var out: Unsaid = .{};
        for (std.enums.values(Which)) |w| out.of.set(w, ts.of.getPtrConst(w).said(s));
        return out;
    }
};

/// Whether `l` is the mark of a moment: a word of Ravine's to itself, never shown as something that
/// happened.
pub fn isMark(l: *const Line) bool {
    if (!std.mem.eql(u8, l.kind, "control") or Which.of(l) == null) return false;
    return std.mem.eql(u8, receipts.strField(l.object, "control") orelse return false, Tap.moment_control);
}

/// What a record says of one source.
pub const Tap = struct {
    /// Whether the computer's helpers have the source: only then does one never heard of leave
    /// anything unsaid.
    expected: bool = false,
    /// Whether a helper may run, as the last `computer_state` says, and whether one did as the
    /// last checkpoint was asked for.
    runs: bool = false,
    ran_when_asked: bool = false,
    /// The computer went back to a checkpoint since the last one taken.
    went_back: bool = false,
    taken: std.ArrayList(Stretch) = .empty,
    time: Time = .{},
    helpers: std.ArrayList(Helper) = .empty,
    counts: std.ArrayList(Count) = .empty,
    /// The newest checkpoint a mark names.
    newest_mark: ?u64 = null,
    spans: std.ArrayList(Span) = .empty,
    /// Set when distinct `since` values exceed `spans_max`; lines past the cap widen
    /// `spans_overflow` so `window` fails closed without unbounded memory or O(N^2) inserts.
    spans_cut: bool = false,
    spans_overflow: struct { first: u64 = no_end, last: u64 = 0 } = .{},
    /// The gaps lines of the record say of counts that name checkpoints, in their order, and those
    /// no line says.
    gaps: std.ArrayList(Gap) = .empty,
    unsaid: std.ArrayList(Gap) = .empty,
    /// Where the gaps let go may reach, as `Gap.lo` and `Gap.hi`: nowhere, with none.
    let_go: struct { lo: u64 = no_end, hi: u64 = 0 } = .{},

    /// The version from which a source's lines name checkpoints
    /// (`helper/runner/managed_record.zig`, `moments_version`).
    pub const tagged_version = 2;
    /// What a mark's `control` says.
    pub const moment_control = "checkpoint_moment";

    /// The most gaps kept of each list: past it the oldest is let go. The checkpoints it may reach
    /// still say that lines may be missing, by no line of the record.
    pub const gaps_max = 1024;
    /// The most distinct checkpoint spans tracked individually in `spans`.
    pub const spans_max = 4096;

    const no_end = std.math.maxInt(u64);

    /// The time of one helper: whether it may still run, the line it began at, the newest
    /// checkpoint before it, and, once heard, the helper, its last count and how that stands.
    const Time = struct {
        on: bool = false,
        from: u64 = 0,
        floor: u64 = 0,
        helper: ?u32 = null,
        count: u64 = 0,
        /// `ended`: it said its last number, or its lines name no checkpoint.
        stands: enum { unheard, open, lost, ended } = .unheard,
        /// The computer, which ran, went back from the checkpoint `save`: whether this helper is
        /// the one from before or the one after is not known until its first mark.
        swap: ?Save = null,
    };
    const Save = struct { save: u64, seq: u64 };

    /// A helper heard: its process, the checkpoint its first mark named, the line its first count
    /// opened at, that its time began at, the newest mark read of it, or the checkpoint before it, and
    /// its marks read.
    const Helper = struct { process: u64, born: ?u64 = null, at: u64, from: u64, newest: u64, marks: Marks = .{} };
    /// The newest mark read of a helper, and the newest that says no line from before it is to come.
    const Marks = struct { any: ?u64 = null, whole: ?u64 = null };
    /// A count of the source; its helper, null when its lines name no checkpoint; the marks read of the
    /// helper before the count opened; and the last line of the count that is one of those again.
    const Count = struct { id: u64, helper: ?u32, held: Marks = .{}, again: u64 = 0 };
    /// The first and the last line that name a checkpoint.
    const Span = struct { since: u64, first: u64, last: u64 };

    const Gap = struct {
        /// The lines that say it: 0 for none.
        seq: u64 = 0,
        last: u64 = 0,
        /// `exact`: lines with numbers, missing. `lost`: a count's end. `tail`: what a helper gone
        /// may have had left.
        kind: enum { exact, lost, tail },
        /// The count and its helper, or neither for one never heard.
        count: u64 = 0,
        helper: ?u32 = null,
        /// The line its helper's time began at.
        from: u64,
        /// The checkpoints its lines may come after: from `lo` up to `hi`, `hi` left out.
        lo: u64,
        hi: u64 = no_end,
        /// `hi` may still come down.
        open: bool = true,
        /// No line it stands for is still to be numbered: the next checkpoint asked for ends it,
        /// or the one under way.
        sure: bool,
        /// A checkpoint was asked for since.
        asked: bool = false,
        /// Where a count lost ends if its helper, not known gone, takes its lines up again.
        end: ?u64 = null,
        /// Its helper was gone before its first mark was read, so its marks raise nothing: they do
        /// not say whose time it was.
        wide: bool = false,

        /// Where it ends once the checkpoint `id` is known taken: at it, when that was asked for
        /// after the gap was read, else past it. One read after a mark that names it comes after it.
        fn endOf(g: *const Gap, id: u64) u64 {
            return if (g.asked and g.lo < id) id else id +| 1;
        }

        fn endAt(g: *Gap, at: u64) void {
            g.hi = @min(g.hi, at);
            g.open = false;
        }

        fn reaches(g: *const Gap, s: *const Stretch) bool {
            return g.lo < s.id and g.hi > s.before;
        }

        fn toldBy(g: *const Gap, s: *const Stretch, told: ?*const Stretch) bool {
            return g.reaches(s) and !(if (told) |before| g.reaches(before) else false);
        }
    };

    fn deinit(t: *Tap, gpa: std.mem.Allocator) void {
        t.taken.deinit(gpa);
        t.helpers.deinit(gpa);
        t.counts.deinit(gpa);
        t.spans.deinit(gpa);
        t.gaps.deinit(gpa);
        t.unsaid.deinit(gpa);
        t.* = .{ .expected = t.expected };
    }

    fn cloneInto(t: *const Tap, out: *Tap, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        out.* = t.*;
        const lists = .{ "taken", "helpers", "counts", "spans", "gaps", "unsaid" };
        inline for (lists) |name| @field(out, name) = .empty;
        inline for (lists) |name| @field(out, name) = try @field(t, name).clone(gpa);
    }

    // --- The record's lines.

    /// Takes in a line of the source, once there is room for what it adds.
    fn ownLine(t: *Tap, gpa: std.mem.Allocator, l: *const Line) error{OutOfMemory}!void {
        const count = (receipts.countedOf(l) orelse return).count;
        const since = receipts.intField(l.object, "since") orelse return;
        if (!isMark(l)) return t.fact(gpa, l.seq, since);
        const late = if (l.object.get("late")) |v| v == .bool and v.bool else false;
        const unread = if (l.object.get("unread")) |v| v == .bool and v.bool else false;
        t.mark(count, since, late);
        t.markRead(l.seq, count, since, unread);
    }

    /// Takes in a line of the source that names the checkpoint `since`, and is no mark.
    fn fact(t: *Tap, gpa: std.mem.Allocator, seq: u64, since: u64) error{OutOfMemory}!void {
        try t.room(gpa);
        const i = std.sort.partitionPoint(Span, t.spans.items, since, struct {
            fn less(want: u64, sp: Span) bool {
                return sp.since < want;
            }
        }.less);
        if (i < t.spans.items.len and t.spans.items[i].since == since) {
            t.spans.items[i].first = @min(t.spans.items[i].first, seq);
            t.spans.items[i].last = @max(t.spans.items[i].last, seq);
        } else if (t.spans.items.len < spans_max) {
            t.spans.insertAssumeCapacity(i, .{ .since = since, .first = seq, .last = seq });
        } else {
            t.spans_cut = true;
            t.spans_overflow.first = @min(t.spans_overflow.first, seq);
            t.spans_overflow.last = @max(t.spans_overflow.last, seq);
        }
    }

    /// Room for what one line adds.
    fn room(t: *Tap, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        try t.taken.ensureUnusedCapacity(gpa, 1);
        try t.helpers.ensureUnusedCapacity(gpa, 1);
        try t.counts.ensureUnusedCapacity(gpa, 1);
        if (t.spans.items.len < spans_max) try t.spans.ensureUnusedCapacity(gpa, 1);
        try t.gaps.ensureUnusedCapacity(gpa, 1);
        try t.unsaid.ensureUnusedCapacity(gpa, 4);
    }

    fn engineLine(t: *Tap, l: *const Line) void {
        if (std.mem.eql(u8, l.kind, "computer_state")) {
            const state = receipts.strField(l.object, "state") orelse return;
            // A computer being made, restored or dropped keeps the helper it has until another
            // line says otherwise.
            for ([_][]const u8{ "setting_up", "restoring", "dropping" }) |s| if (std.mem.eql(u8, s, state)) return;
            if (std.mem.eql(u8, state, "stopped")) {
                t.runs = false;
                t.closeTime();
            } else {
                t.runs = true;
                if (!t.time.on) t.time = .{ .on = true, .from = l.seq, .floor = t.lastTaken() };
            }
        } else if (std.mem.eql(u8, l.kind, "operation_started")) {
            const kind = receipts.strField(l.object, "operation_kind") orelse return;
            for ([_][]const u8{ "create_checkpoint", "restore_checkpoint", "drop" }) |k| {
                if (std.mem.eql(u8, k, kind)) return t.asked();
            }
        } else if (std.mem.eql(u8, l.kind, "computer_checkpoint")) {
            const id = receipts.intField(l.object, "checkpoint") orelse return;
            if (isTrue(l, "taken")) t.checkpoint(l.seq, id) else t.back();
        }
    }

    // --- What the engine says.

    fn lastTaken(t: *const Tap) u64 {
        return if (t.taken.getLastOrNull()) |s| s.id else 0;
    }

    fn asked(t: *Tap) void {
        if (!t.runs) t.closeTime();
        t.ran_when_asked = t.runs;
        for ([_][]Gap{ t.gaps.items, t.unsaid.items }) |list| for (list) |*g| {
            if (g.open and g.end == null) g.asked = true;
        };
    }

    fn checkpoint(t: *Tap, seq: u64, id: u64) void {
        // A record that shows a checkpoint twice, or one older than the last, is cut by the first.
        if (id <= t.lastTaken()) return;
        for ([_][]Gap{ t.gaps.items, t.unsaid.items }) |list| for (list) |*g| {
            if (!g.open or g.end != null) continue;
            const at = g.endOf(id);
            if (g.sure) g.endAt(at) else g.end = at;
        };
        t.taken.appendAssumeCapacity(.{ .id = id, .seq = seq, .before = t.lastTaken(), .restored = t.went_back });
        t.went_back = false;
    }

    /// The computer went back to a checkpoint, from the last one taken. What ran before that is
    /// gone, and what it wrote after it was put away. If it ran, another helper runs now, or ran.
    fn back(t: *Tap) void {
        const last = t.taken.getLastOrNull() orelse return;
        const sv: Save = .{ .save = last.id, .seq = last.seq };
        // A time that begins at the save's own line is that other helper's, heard before this.
        if (t.ran_when_asked and t.time.from < sv.seq) {
            const unsure = if (t.time.helper) |h| t.helpers.items[h].born == null and t.helpers.items[h].at > sv.seq else false;
            if (unsure) {
                t.time.swap = sv;
                if (!t.time.on) t.neverHeard(sv.seq, sv.save);
            } else t.restarted(sv);
        }
        t.putAway(sv);
        t.went_back = true;
    }

    /// The helper that ran is gone, and one started from the save runs, or ran.
    fn restarted(t: *Tap, sv: Save) void {
        t.closeTime();
        t.time = .{ .on = true, .from = sv.seq, .floor = sv.save };
        if (!t.runs) t.closeTime();
    }

    /// No gap of a helper from before the save reaches past it: every helper is, but the one whose
    /// time it is now.
    fn putAway(t: *Tap, sv: Save) void {
        for ([_][]Gap{ t.gaps.items, t.unsaid.items }) |list| for (list) |*g| {
            if (g.from >= sv.seq) continue;
            const from_before = if (g.helper) |h| blk: {
                const helper = &t.helpers.items[h];
                break :blk h != t.time.helper or if (helper.born) |b| b < sv.save else helper.at < sv.seq;
            } else g.kind == .tail;
            if (from_before) g.endAt(sv.save);
        };
    }

    /// The time's helper is known gone: what it may have had left is a gap.
    fn closeTime(t: *Tap) void {
        if (!t.time.on) return;
        t.time.on = false;
        t.gone(t.time.helper);
        switch (t.time.stands) {
            .unheard => t.neverHeard(t.time.from, t.time.floor),
            .open => {
                const h = t.time.helper.?;
                const helper = &t.helpers.items[h];
                t.keep(&t.unsaid, .{ .kind = .tail, .count = t.time.count, .helper = h, .from = helper.from, .lo = helper.newest, .sure = true, .wide = helper.born == null });
            },
            .lost, .ended => {},
        }
        // The helper after the save too, never heard, if this turns out to be the one before.
        if (t.time.swap) |sv| t.neverHeard(sv.seq, sv.save);
    }

    fn neverHeard(t: *Tap, from: u64, floor: u64) void {
        if (!t.expected) return;
        t.keep(&t.unsaid, .{ .kind = .tail, .from = from, .lo = floor, .sure = true });
    }

    /// `helper` numbers no more lines.
    fn gone(t: *Tap, helper: ?u32) void {
        const h = helper orelse return;
        for (t.gaps.items) |*g| if (g.kind == .lost and g.helper == h and g.open) {
            g.sure = true;
            g.end = null;
            g.asked = false;
        };
    }

    // --- What the recorder says of the source's counts.

    fn countOf(t: *const Tap, id: u64) ?*const Count {
        return &t.counts.items[t.countAt(id) orelse return null];
    }

    fn countAt(t: *const Tap, id: u64) ?usize {
        var i = t.counts.items.len;
        while (i > 0) {
            i -= 1;
            if (t.counts.items[i].id == id) return i;
        }
        return null;
    }

    fn opened(t: *Tap, seq: u64, id: u64, process: ?u64, tagged: bool) void {
        if (!tagged) {
            t.gone(t.time.helper);
            t.counts.appendAssumeCapacity(.{ .id = id, .helper = null });
            t.time = .{ .on = true, .from = if (t.time.on) t.time.from else seq, .floor = t.lastTaken(), .count = id, .stands = .ended };
            return;
        }
        const known: ?u32 = for (t.helpers.items, 0..) |*h, i| {
            if (process != null and h.process == process.?) break @intCast(i);
        } else null;
        // A second helper heard across a restore: the first was the one from before the save.
        if (t.time.on and t.time.helper != known) if (t.time.swap) |sv| {
            t.time.swap = null;
            t.restarted(sv);
            t.putAway(sv);
        };
        const mine = t.time.on and if (t.time.helper) |h| h == known else t.time.stands == .unheard;
        const h: u32 = known orelse new: {
            t.helpers.appendAssumeCapacity(.{
                .process = process orelse 0,
                .at = seq,
                .from = if (mine) t.time.from else seq,
                .newest = if (mine) t.time.floor else t.lastTaken(),
            });
            break :new @intCast(t.helpers.items.len - 1);
        };
        const helper = &t.helpers.items[h];
        t.counts.appendAssumeCapacity(.{ .id = id, .helper = h, .held = helper.marks });
        if (!mine) {
            t.gone(t.time.helper);
            t.time = .{ .on = true, .from = seq, .floor = t.lastTaken(), .helper = h, .count = id, .stands = .open };
            return;
        }
        t.time.helper = h;
        t.time.count = id;
        t.time.stands = .open;
        // It takes its lines up again: what the count lost is what came before that.
        for (t.gaps.items) |*g| if (g.kind == .lost and g.helper == h and g.open) {
            if (g.end) |at| g.endAt(at) else g.sure = true;
        };
    }

    /// The count said its last number: nothing of it was left. A wide gap stands for an earlier
    /// helper too, which said none.
    fn ended(t: *Tap, id: u64) void {
        var i: usize = 0;
        while (i < t.unsaid.items.len) {
            const g = &t.unsaid.items[i];
            if (g.count != id or id == 0) {
                i += 1;
            } else if (g.wide) {
                g.count = 0;
                g.helper = null;
                i += 1;
            } else _ = t.unsaid.orderedRemove(i);
        }
        if (t.time.count == id) t.time.stands = .ended;
    }

    fn tailOf(t: *const Tap, id: u64) ?usize {
        for (t.unsaid.items, 0..) |*g, i| if (g.count == id and id != 0) return i;
        return null;
    }

    fn gapOf(t: *const Tap, seq: u64, count: u64, h: u32, kind: @FieldType(Gap, "kind")) Gap {
        const helper = &t.helpers.items[h];
        return .{ .seq = seq, .last = seq, .kind = kind, .count = count, .helper = h, .from = helper.from, .lo = helper.newest, .sure = kind != .lost };
    }

    fn lost(t: *Tap, seq: u64, count: u64, h: u32) void {
        if (t.tailOf(count)) |i| {
            // What was left unsaid has its line.
            var g = t.unsaid.orderedRemove(i);
            g.kind = .lost;
            g.seq = seq;
            g.last = seq;
            return t.keep(&t.gaps, g);
        }
        t.keep(&t.gaps, t.gapOf(seq, count, h, .lost));
        if (t.time.count == count) t.time.stands = .lost;
    }

    fn gap(t: *Tap, seq: u64, count: u64, h: u32) void {
        var g = t.gapOf(seq, count, h, .exact);
        if (t.tailOf(count)) |i| {
            g.hi = t.unsaid.items[i].hi;
            g.open = t.unsaid.items[i].open;
        }
        t.keep(&t.gaps, g);
    }

    /// Adds `g` to a list with room for it. A flood says one after the other in one span: those that
    /// differ by their lines alone are kept as one. A list at its most lets its oldest go: a guest
    /// cannot make it longer, and nothing goes unsaid.
    fn keep(t: *Tap, list: *std.ArrayList(Gap), g: Gap) void {
        if (g.kind == .exact and list.items.len > 0) {
            const last = &list.items[list.items.len - 1];
            var same = last.*;
            same.seq = g.seq;
            same.last = g.last;
            if (std.meta.eql(same, g)) {
                last.last = g.last;
                return;
            }
        }
        if (list.items.len == gaps_max) {
            const old = list.orderedRemove(0);
            t.let_go.lo = @min(t.let_go.lo, old.lo);
            t.let_go.hi = @max(t.let_go.hi, if (old.open) no_end else old.hi);
        }
        list.appendAssumeCapacity(g);
    }

    // --- What the source says.

    fn mark(t: *Tap, count: u64, since: u64, late: bool) void {
        const c = t.countOf(count) orelse return;
        const h = c.helper orelse return;
        if (t.helpers.items[h].born == null) t.firstMark(h, since);
        const helper = &t.helpers.items[h];
        for ([_][]Gap{ t.gaps.items, t.unsaid.items }) |list| for (list) |*g| {
            if (g.kind == .tail and g.count == count) {
                if (!g.wide) g.lo = @max(g.lo, since);
                continue;
            }
            // What a helper gone had on the wire may be read after the next one's lines: a mark
            // ends the gaps of helpers that began no later than its own.
            if (!g.open or g.from > helper.from) continue;
            // Of what another count lost, some may come after the mark of a checkpoint already taken;
            // none after that of one under way, when it was asked for since.
            g.endAt(if (g.count == count and !late) since else if (since > t.lastTaken()) g.endOf(since) else since +| 1);
        };
        helper.newest = @max(helper.newest, since);
        t.newest_mark = @max(t.newest_mark orelse 0, since);
    }

    /// The mark of `since` is the line numbered `seq`, for what is sent again (`notSentAgain`).
    fn markRead(t: *Tap, seq: u64, count: u64, since: u64, unread: bool) void {
        const i = t.countAt(count) orelse return;
        const c = &t.counts.items[i];
        if (c.held.any) |any| if (since <= any) {
            c.again = seq;
        };
        const marks = &t.helpers.items[c.helper orelse return].marks;
        marks.any = @max(marks.any orelse 0, since);
        if (!unread) marks.whole = @max(marks.whole orelse 0, since);
    }

    /// A helper's first mark says where its disk was as it started. Checkpoints taken in its time
    /// and before that are an earlier helper's, never heard. One older than a save the computer
    /// went back from is of the helper from before.
    fn firstMark(t: *Tap, h: u32, since: u64) void {
        t.helpers.items[h].born = since;
        if (t.time.helper != h) return;
        const swap = t.time.swap;
        t.time.swap = null;
        const older: ?Stretch = blk: {
            var i = t.taken.items.len;
            while (i > 0) {
                i -= 1;
                const s = t.taken.items[i];
                if (s.seq <= t.time.from) break :blk null;
                if (s.id <= since) break :blk s;
            }
            break :blk null;
        };
        if (older) |o| {
            t.neverHeard(t.time.from, t.time.floor);
            t.time.from = o.seq;
            t.time.floor = since;
            t.helpers.items[h].from = o.seq;
        } else if (swap) |sv| {
            if (sv.save > since and t.time.on) t.restarted(sv);
        }
        const sv = swap orelse return;
        if (since >= sv.save) {
            // This is the helper after the save: it is heard.
            var i: usize = 0;
            while (i < t.unsaid.items.len) {
                const g = &t.unsaid.items[i];
                if (g.helper == null and g.count == 0 and g.from == sv.seq) _ = t.unsaid.orderedRemove(i) else i += 1;
            }
        }
        t.putAway(sv);
    }

    // --- The answers.

    fn stretchOf(t: *const Tap, id: u64) ?Stretch {
        const i = std.sort.binarySearch(Stretch, t.taken.items, id, struct {
            fn order(want: u64, s: Stretch) std.math.Order {
                return std.math.order(want, s.id);
            }
        }.order) orelse return null;
        return t.taken.items[i];
    }

    /// Whether `l`, a line of the source, belongs to the stretch `s`; null when it names no
    /// checkpoint.
    fn holds(t: *const Tap, l: *const Line, s: *const Stretch) ?bool {
        if (isMark(l)) return false;
        const since = receipts.intField(l.object, "since") orelse return null;
        const count = if (receipts.countedOf(l)) |c| c.count else null;
        const first = t.firstOf(count, since, s) orelse return false;
        return l.seq >= first;
    }

    /// `Taps.firstOf`, of this source.
    fn firstOf(t: *const Tap, count: ?u64, since: u64, s: *const Stretch) ?u64 {
        if (since < s.before or since >= s.id) return null;
        const c = t.countOf(count orelse return 0) orelse return 0;
        const first = notSentAgain(c, since) orelse return null;
        // What a helper from before the save did after it was put away.
        const h = c.helper orelse return first;
        if (s.restored) if (t.helpers.items[h].born) |born| if (born < s.before) return null;
        return first;
    }

    /// The first line of the count `c` that names the checkpoint `since` and that the record did not hold in
    /// an earlier count; null when it held them all. A helper sends its lines in order, so the record held
    /// every line that is before a mark it held: those before that mark comes again, and those from before
    /// the moment of a mark that left none to come. After a mark that says some may still come, a line from
    /// before it may be one of those: it is shown, at worst twice, for no other line says what it does.
    /// Within a count no line is sent twice, and each is taken at its word whatever its place.
    fn notSentAgain(c: *const Count, since: u64) ?u64 {
        if (c.held.whole) |whole| if (since < whole) return null;
        return c.again;
    }

    /// The gap kept that the line numbered `seq` says, one of a count whose lines name checkpoints.
    fn gapAt(t: *const Tap, seq: u64) ?*const Gap {
        const i = std.sort.partitionPoint(Gap, t.gaps.items, seq, struct {
            fn before(want: u64, g: Gap) bool {
                return g.last < want;
            }
        }.before);
        if (i == t.gaps.items.len) return null;
        const g = &t.gaps.items[i];
        return if (g.seq <= seq) g else null;
    }

    /// The lines that hold all `holds` may keep for `s`: after the first number, up to the second.
    fn window(t: *const Tap, s: *const Stretch, told: ?*const Stretch) ?[2]u64 {
        var first: u64 = no_end;
        var last: u64 = 0;
        for (t.spans.items) |*sp| {
            if (sp.since < s.before) continue;
            if (sp.since >= s.id) break;
            first = @min(first, sp.first);
            last = @max(last, sp.last);
        }
        if (t.spans_cut and t.spans_overflow.last > 0) {
            first = @min(first, t.spans_overflow.first);
            last = @max(last, t.spans_overflow.last);
        }
        for (t.gaps.items) |*g| if (g.toldBy(s, told)) {
            first = @min(first, g.seq);
            last = @max(last, g.last);
        };
        return if (last == 0) null else .{ first - 1, last };
    }

    /// What the stretch `s` says that no line of the record does.
    fn said(t: *const Tap, s: *const Stretch) Said {
        var out: Said = .{ .lost = t.let_go.lo < s.id and t.let_go.hi > s.before };
        for (t.unsaid.items) |*g| if (g.reaches(s)) {
            out.lost = true;
            break;
        };
        if (!t.time.on or s.seq <= t.time.from) return out;
        switch (t.time.stands) {
            .unheard => if (!t.expected) return out,
            .open, .lost => {},
            .ended => return out,
        }
        out.waits = if (t.newest_mark) |m| m < s.id else true;
        return out;
    }
};

fn isTrue(l: *const Line, field: []const u8) bool {
    const v = l.object.get(field) orelse return false;
    return v == .bool and v.bool;
}

/// The process a count's opening names: any number of 64 bits, which JSON's reader gives as text
/// past what a signed one holds.
fn processOf(l: *const Line) ?u64 {
    return switch (l.object.get("process") orelse return null) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}
