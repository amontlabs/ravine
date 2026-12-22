//! What the lines of a computer's record say of where its file changes belong, read a line at a time
//! in the order of the record.
//!
//! A file change comes to the record by another road than the line of the checkpoint that holds it,
//! so where its line is says nothing. A disk tap of version `tagged_version` names, in each line,
//! the checkpoint its change came after (`since`), the newest the disk then held; the stretch of a
//! checkpoint holds the changes from the checkpoint taken just before it, on the same computer, up
//! to it. The mark of a moment, a `control` line, goes in before the first line after that moment:
//! once a mark names a checkpoint or a newer one, its helper's lines from before it have all come.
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
//! from the save: the files the first wrote in between name the same checkpoint as the second's, and
//! were put away with the disk. They are of no stretch.

const std = @import("std");
const receipts = @import("export.zig");

const Line = receipts.Line;

pub const DiskTap = struct {
    /// Whether the computer's helpers have a disk tap: only then does one never heard of leave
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
    /// The gaps lines of the record say of counts that name checkpoints, in their order, and those
    /// no line says.
    gaps: std.ArrayList(Gap) = .empty,
    unsaid: std.ArrayList(Gap) = .empty,
    /// Where the gaps let go may reach, as `Gap.lo` and `Gap.hi`: nowhere, with none.
    let_go: struct { lo: u64 = no_end, hi: u64 = 0 } = .{},

    /// The version from which a disk tap's lines name checkpoints
    /// (`helper/runner/managed_record.zig`, `disk_moments_version`).
    pub const tagged_version = 2;
    /// What a mark's `control` says.
    pub const moment_control = "checkpoint_moment";

    /// The most gaps kept of each list: past it the oldest is let go. The checkpoints it may reach
    /// still say that files may be missing, by no line of the record.
    pub const gaps_max = 1024;

    const no_end = std.math.maxInt(u64);

    /// A checkpoint taken: what comes after `before`, the one taken just before it on the same
    /// computer or 0, up to it. `restored`: the computer went back to its parent in between.
    pub const Stretch = struct { id: u64, seq: u64, before: u64, restored: bool };

    /// What a stretch says when no line of the record does.
    pub const Said = struct {
        waits: bool = false,
        lost: bool = false,

        pub fn add(s: *Said, other: Said) void {
            s.waits = s.waits or other.waits;
            s.lost = s.lost or other.lost;
        }
    };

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
    /// opened at, that its time began at, and the newest mark read of it.
    const Helper = struct { process: u64, born: ?u64 = null, at: u64, from: u64, newest: u64 };
    /// A count of a disk tap; its helper, null when its lines name no checkpoint; and the newest
    /// mark read of the helper before the count opened: an older line in it is one sent again.
    const Count = struct { id: u64, helper: ?u32, held: ?u64 = null };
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

    pub fn deinit(t: *DiskTap, gpa: std.mem.Allocator) void {
        t.taken.deinit(gpa);
        t.helpers.deinit(gpa);
        t.counts.deinit(gpa);
        t.spans.deinit(gpa);
        t.gaps.deinit(gpa);
        t.unsaid.deinit(gpa);
        t.* = .{ .expected = t.expected };
    }

    // --- The record's lines.

    /// Whether a line of this kind, but a file change or a gap of the disk tap's own (`fact`), says
    /// something here: no other need be read for it.
    pub fn reads(kind: []const u8) bool {
        for ([_][]const u8{ "mark", "gap", "control", "computer_state", "operation_started", "computer_checkpoint" }) |k| {
            if (std.mem.eql(u8, k, kind)) return true;
        }
        return false;
    }

    /// Takes in the next line of the record: whole, or not at all when there is no memory.
    pub fn take(t: *DiskTap, gpa: std.mem.Allocator, l: *const Line) error{OutOfMemory}!void {
        try t.room(gpa);
        if (receipts.fromEngine(l)) return t.engineLine(l);
        if (receipts.fromOutside(l, "disk_tap")) {
            const count = (receipts.countedOf(l) orelse return).count;
            const since = receipts.intField(l.object, "since") orelse return;
            if (!isMark(l)) return t.fact(gpa, l.seq, since);
            const late = if (l.object.get("late")) |v| v == .bool and v.bool else false;
            return t.mark(count, since, late);
        }
        if (receipts.fromOutside(l, "recorder")) t.countLine(l);
    }

    /// Takes in a line of the disk tap that names the checkpoint `since`, and is no mark.
    pub fn fact(t: *DiskTap, gpa: std.mem.Allocator, seq: u64, since: u64) error{OutOfMemory}!void {
        try t.room(gpa);
        var i = t.spans.items.len;
        while (i > 0 and t.spans.items[i - 1].since > since) i -= 1;
        if (i > 0 and t.spans.items[i - 1].since == since) {
            t.spans.items[i - 1].last = seq;
        } else t.spans.insertAssumeCapacity(i, .{ .since = since, .first = seq, .last = seq });
    }

    /// The checkpoint a line of the disk tap names, read from its bytes alone: `since` is the last
    /// field a helper writes.
    pub fn sinceOf(raw: []const u8) ?u64 {
        if (raw.len < 2 or raw[raw.len - 1] != '}') return null;
        var at = raw.len - 1;
        while (at > 0 and std.ascii.isDigit(raw[at - 1])) at -= 1;
        if (!std.mem.endsWith(u8, raw[0..at], ",\"since\":")) return null;
        return std.fmt.parseInt(u64, raw[at .. raw.len - 1], 10) catch null;
    }

    /// Whether `l` is a mark: a word of Ravine's to itself, never shown as something that happened.
    pub fn isMark(l: *const Line) bool {
        if (!std.mem.eql(u8, l.kind, "control") or !receipts.fromOutside(l, "disk_tap")) return false;
        return std.mem.eql(u8, receipts.strField(l.object, "control") orelse return false, moment_control);
    }

    /// Room for what one line adds.
    fn room(t: *DiskTap, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        try t.taken.ensureUnusedCapacity(gpa, 1);
        try t.helpers.ensureUnusedCapacity(gpa, 1);
        try t.counts.ensureUnusedCapacity(gpa, 1);
        try t.spans.ensureUnusedCapacity(gpa, 1);
        try t.gaps.ensureUnusedCapacity(gpa, 1);
        try t.unsaid.ensureUnusedCapacity(gpa, 4);
    }

    fn engineLine(t: *DiskTap, l: *const Line) void {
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
            const was_taken = if (l.object.get("taken")) |v| v == .bool and v.bool else false;
            if (was_taken) t.checkpoint(l.seq, id) else t.back();
        }
    }

    fn countLine(t: *DiskTap, l: *const Line) void {
        const count_o = switch (l.object.get("count") orelse return) {
            .object => |o| o,
            else => return,
        };
        const id = receipts.intField(count_o, "id") orelse return;
        if (std.mem.eql(u8, l.kind, "gap")) {
            const c = t.countOf(id) orelse return;
            const h = c.helper orelse return;
            // A gap of unknown size is its count's end.
            const whole = if (l.object.get("missing")) |v| v == .null else false;
            return if (whole) t.lost(l.seq, id, h) else t.gap(l.seq, id, h);
        }
        if (!std.mem.eql(u8, l.kind, "mark")) return;
        const what = receipts.strField(l.object, "mark") orelse return;
        if (std.mem.eql(u8, what, "count_end")) return t.ended(id);
        if (!std.mem.eql(u8, what, "count_open")) return;
        const who = switch (count_o.get("source") orelse return) {
            .object => |o| receipts.strField(o, "outside") orelse return,
            else => return,
        };
        if (!std.mem.eql(u8, who, "disk_tap")) return;
        t.opened(l.seq, id, processOf(l), (receipts.intField(l.object, "source_version") orelse 0) >= tagged_version);
    }

    // --- What the engine says.

    fn lastTaken(t: *const DiskTap) u64 {
        return if (t.taken.getLastOrNull()) |s| s.id else 0;
    }

    fn asked(t: *DiskTap) void {
        if (!t.runs) t.closeTime();
        t.ran_when_asked = t.runs;
        for ([_][]Gap{ t.gaps.items, t.unsaid.items }) |list| for (list) |*g| {
            if (g.open and g.end == null) g.asked = true;
        };
    }

    fn checkpoint(t: *DiskTap, seq: u64, id: u64) void {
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
    fn back(t: *DiskTap) void {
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
    fn restarted(t: *DiskTap, sv: Save) void {
        t.closeTime();
        t.time = .{ .on = true, .from = sv.seq, .floor = sv.save };
        if (!t.runs) t.closeTime();
    }

    /// No gap of a helper from before the save reaches past it: every helper is, but the one whose
    /// time it is now.
    fn putAway(t: *DiskTap, sv: Save) void {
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
    fn closeTime(t: *DiskTap) void {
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

    fn neverHeard(t: *DiskTap, from: u64, floor: u64) void {
        if (!t.expected) return;
        t.keep(&t.unsaid, .{ .kind = .tail, .from = from, .lo = floor, .sure = true });
    }

    /// `helper` numbers no more lines.
    fn gone(t: *DiskTap, helper: ?u32) void {
        const h = helper orelse return;
        for (t.gaps.items) |*g| if (g.kind == .lost and g.helper == h and g.open) {
            g.sure = true;
            g.end = null;
            g.asked = false;
        };
    }

    // --- What the recorder says of a disk tap's counts.

    fn countOf(t: *const DiskTap, id: u64) ?*const Count {
        var i = t.counts.items.len;
        while (i > 0) {
            i -= 1;
            if (t.counts.items[i].id == id) return &t.counts.items[i];
        }
        return null;
    }

    fn opened(t: *DiskTap, seq: u64, id: u64, process: ?u64, tagged: bool) void {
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
        t.counts.appendAssumeCapacity(.{ .id = id, .helper = h, .held = if (helper.born != null) helper.newest else null });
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
    fn ended(t: *DiskTap, id: u64) void {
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

    fn tailOf(t: *const DiskTap, id: u64) ?usize {
        for (t.unsaid.items, 0..) |*g, i| if (g.count == id and id != 0) return i;
        return null;
    }

    fn gapOf(t: *const DiskTap, seq: u64, count: u64, h: u32, kind: @FieldType(Gap, "kind")) Gap {
        const helper = &t.helpers.items[h];
        return .{ .seq = seq, .last = seq, .kind = kind, .count = count, .helper = h, .from = helper.from, .lo = helper.newest, .sure = kind != .lost };
    }

    fn lost(t: *DiskTap, seq: u64, count: u64, h: u32) void {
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

    fn gap(t: *DiskTap, seq: u64, count: u64, h: u32) void {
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
    fn keep(t: *DiskTap, list: *std.ArrayList(Gap), g: Gap) void {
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

    // --- What the disk tap says.

    fn mark(t: *DiskTap, count: u64, since: u64, late: bool) void {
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

    /// A helper's first mark says where its disk was as it started. Checkpoints taken in its time
    /// and before that are an earlier helper's, never heard. One older than a save the computer
    /// went back from is of the helper from before.
    fn firstMark(t: *DiskTap, h: u32, since: u64) void {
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

    /// Whether some line of the record names a checkpoint, or may: else each stretch is cut by the
    /// places of its lines.
    pub fn names(t: *const DiskTap) bool {
        return t.helpers.items.len > 0;
    }

    pub fn stretchOf(t: *const DiskTap, id: u64) ?Stretch {
        const i = std.sort.binarySearch(Stretch, t.taken.items, id, struct {
            fn order(want: u64, s: Stretch) std.math.Order {
                return std.math.order(want, s.id);
            }
        }.order) orelse return null;
        return t.taken.items[i];
    }

    /// Whether `l` belongs to the stretch `s`; null for a line that is cut by its place or its
    /// number, as all others are. `told` is the stretch before `s` in the same answer, if any: a gap
    /// that reaches both is told there, once. The stretches a gap reaches follow one another, so
    /// no earlier one need be asked.
    pub fn holds(t: *const DiskTap, l: *const Line, s: *const Stretch, told: ?*const Stretch) ?bool {
        if (receipts.fromOutside(l, "disk_tap")) {
            if (isMark(l)) return false;
            const since = receipts.intField(l.object, "since") orelse return null;
            if (since < s.before or since >= s.id) return false;
            const counted = receipts.countedOf(l) orelse return true;
            const c = t.countOf(counted.count) orelse return true;
            // One sent again in a new count names an older checkpoint than a mark the record held
            // of an earlier one, and so held the line before it. Within a count no line is sent
            // twice, and each is taken at its word whatever its place.
            if (c.held) |held| if (since < held) return false;
            // What a helper from before the save wrote after it was put away.
            const h = c.helper orelse return true;
            if (s.restored) if (t.helpers.items[h].born) |born| if (born < s.before) return false;
            return true;
        }
        const count = t.gapCount(l) orelse return null;
        if (count.helper == null) return null;
        // One let go is told by no line (`said`).
        const g = t.gapAt(l.seq) orelse return false;
        return g.toldBy(s, told);
    }

    /// The disk tap's count whose lines a line of the recorder says are missing.
    fn gapCount(t: *const DiskTap, l: *const Line) ?*const Count {
        if (!std.mem.eql(u8, l.kind, "gap") or !receipts.fromOutside(l, "recorder")) return null;
        return t.countOf(switch (l.object.get("count") orelse return null) {
            .object => |o| receipts.intField(o, "id") orelse return null,
            else => return null,
        });
    }

    /// The gap kept that the line numbered `seq` says, one of a count whose lines name checkpoints.
    fn gapAt(t: *const DiskTap, seq: u64) ?*const Gap {
        const i = std.sort.partitionPoint(Gap, t.gaps.items, seq, struct {
            fn before(want: u64, g: Gap) bool {
                return g.last < want;
            }
        }.before);
        if (i == t.gaps.items.len) return null;
        const g = &t.gaps.items[i];
        return if (g.seq <= seq) g else null;
    }

    /// Whether `l` says that changes of the disk are missing: a gap of the disk tap's count, or one
    /// it says itself.
    pub fn saysMissing(t: *const DiskTap, l: *const Line) bool {
        if (std.mem.eql(u8, l.kind, "disk_gap")) return receipts.fromOutside(l, "disk_tap");
        return t.gapCount(l) != null;
    }

    /// The lines that hold all `holds` may keep for `s`: after the first number, up to the second.
    pub fn window(t: *const DiskTap, s: *const Stretch, told: ?*const Stretch) ?[2]u64 {
        var first: u64 = no_end;
        var last: u64 = 0;
        for (t.spans.items) |*sp| {
            if (sp.since < s.before) continue;
            if (sp.since >= s.id) break;
            first = @min(first, sp.first);
            last = @max(last, sp.last);
        }
        for (t.gaps.items) |*g| if (g.toldBy(s, told)) {
            first = @min(first, g.seq);
            last = @max(last, g.last);
        };
        return if (last == 0) null else .{ first - 1, last };
    }

    /// What the stretch `s` says that no line of the record does.
    pub fn said(t: *const DiskTap, s: *const Stretch) Said {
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

/// The process a count's opening names: any number of 64 bits, which JSON's reader gives as text
/// past what a signed one holds.
fn processOf(l: *const Line) ?u64 {
    return switch (l.object.get("process") orelse return null) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}
