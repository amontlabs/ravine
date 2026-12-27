//! Receipts (`mvp-api`): what happened in a computer between two of its checkpoints, built from
//! its record and written as Markdown, as JSON lines, or as a bundle of three files. The app's
//! copy and export buttons and `ravine receipts export` all come through here, so they produce the
//! same bytes for the same record.
//!
//! A receipt keeps the facts, which the engine saw from outside the computer, apart from the
//! reports, which a program inside said about itself: every report, of whatever kind, is marked
//! unverified and never merged into the facts.
//!
//! Every text a receipt takes from the record is written escaped (`io/printable.zig`): no control
//! character, C1 control, DEL, byte that is not UTF-8, or bidi or other invisible character
//! reaches whoever reads an export, in a terminal or elsewhere, as it is. The root of the
//! `receipts` module.

const std = @import("std");
const io = @import("io");
const api = @import("engine").api;
const recorder = @import("recorder");
const named = recorder.named;
const search = recorder.search;

test {
    _ = tap;
}

const json = io.json;
const printable = io.printable;
const Value = std.json.Value;

pub const format_version: u16 = 3;

pub const Format = enum { markdown, jsonl, bundle };

/// One line of the record, read.
pub const Line = struct {
    raw: []const u8,
    seq: u64,
    time: []const u8,
    /// `time`, read.
    time_ns: i64,
    is_fact: bool,
    kind: []const u8,
    object: std.json.ObjectMap,
};

pub const ParseError = error{ Damaged, OutOfMemory };

/// Reads stored lines, one per line of `text`. Everything points into `text` or `arena`. A line
/// is damage unless it is an object with no field twice at any depth, with a number, a time
/// `json.rfc3339` writes, a statement that is a fact or a report, and a kind; and a checkpoint's
/// fact written of the engine's event names its checkpoint.
pub fn parseLines(arena: std.mem.Allocator, text: []const u8) ParseError![]Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        // A field twice is damage: the text of one would hide behind the other, where the check
        // for a secret's value never reads it.
        const v = std.json.parseFromSliceLeaky(Value, arena, raw, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Damaged,
        };
        try out.append(arena, try lineOf(raw, v));
    }
    return out.toOwnedSlice(arena);
}

/// The stored line `raw`, whose JSON is `v`, held to what `parseLines` says.
pub fn lineOf(raw: []const u8, v: Value) error{Damaged}!Line {
    const obj = switch (v) {
        .object => |o| o,
        else => return error.Damaged,
    };
    const seq = intField(obj, "seq") orelse return error.Damaged;
    const time = strField(obj, "time") orelse return error.Damaged;
    const is = strField(obj, "is") orelse return error.Damaged;
    const is_fact = if (std.mem.eql(u8, is, "fact")) true else if (std.mem.eql(u8, is, "report")) false else return error.Damaged;
    const kind = strField(obj, "kind") orelse return error.Damaged;
    // Only the engine's own checkpoint line is a checkpoint: one from another source is
    // shown as a report, whatever it holds (`never-shown-as-a-fact`).
    const engine_checkpoint = is_fact and json.isEngineSource(obj) and std.mem.eql(u8, kind, "computer_checkpoint");
    if (engine_checkpoint) {
        const cp = intField(obj, "checkpoint") orelse return error.Damaged;
        if (cp == 0) return error.Damaged;
    }
    return .{
        .raw = raw,
        .seq = seq,
        .time = time,
        .time_ns = json.parseRfc3339(time) orelse return error.Damaged,
        .is_fact = is_fact,
        .kind = kind,
        .object = obj,
    };
}

pub fn strField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn intField(obj: std.json.ObjectMap, name: []const u8) ?u64 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        .null, .bool, .float, .string, .array, .object => null,
    };
}

/// A checkpoint as the record saw it taken.
pub const Mark = struct {
    checkpoint: u64,
    /// The position of its line among the lines read.
    index: usize,
    time: []const u8,
    time_ns: i64,
};

/// The checkpoints the record of one computer shows, oldest first: those of the engine's own
/// checkpoint lines, each of which `parseLines` read names its checkpoint. A line of the same
/// kind from any other source is no checkpoint.
pub fn marks(arena: std.mem.Allocator, lines: []const Line) error{OutOfMemory}![]Mark {
    var out: std.ArrayList(Mark) = .empty;
    for (lines, 0..) |*l, i| {
        if (!fromEngine(l) or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
        const cp = intField(l.object, "checkpoint") orelse continue;
        try out.append(arena, .{ .checkpoint = cp, .index = i, .time = l.time, .time_ns = l.time_ns });
    }
    return out.toOwnedSlice(arena);
}

pub const Receipt = struct {
    /// A receipt is named by the checkpoint that ends it.
    id: u64,
    computer: []const u8,
    from_checkpoint: ?u64,
    /// The record lost the line of `from_checkpoint`, and with it its time. The receipt begins where
    /// the record says so.
    from_lost: bool = false,
    to_checkpoint: u64,
    from_time: ?[]const u8,
    to_time: []const u8,
    /// `from_time` and `to_time`, read.
    from_time_ns: ?i64,
    to_time_ns: i64,
    /// The lines after `from_checkpoint`, up to and with `to_checkpoint`; none when they are
    /// handed to a writer by a source of their own, a line at a time.
    lines: []const Line,
    /// Lines may be missing, and no line of the record says so.
    unsaid: tap.Unsaid = .{},
};

/// What a receipt says among its gaps for each of `tap.Said` of the source `w`: a gap of unknown
/// size, in the fields and the words the record's own gaps have, and the source as its lines name it.
pub fn waitsText(comptime w: tap.Which) []const u8 {
    return "{\"missing\":null,\"cause\":\"not_yet_recorded\",\"source\":" ++ comptime w.json() ++ "}";
}
pub fn lostText(comptime w: tap.Which) []const u8 {
    return "{\"missing\":null,\"cause\":\"source_died\",\"source\":" ++ comptime w.json() ++ "}";
}

/// The most texts `unsaidTexts` gives.
pub const unsaid_max = 2 * std.enums.values(tap.Which).len;

/// Those texts for `unsaid`, in `buf`.
pub fn unsaidTexts(unsaid: *const tap.Unsaid, buf: *[unsaid_max][]const u8) []const []const u8 {
    var n: usize = 0;
    inline for (comptime std.enums.values(tap.Which)) |w| {
        const said = unsaid.of.get(w);
        if (said.waits) {
            buf[n] = comptime waitsText(w);
            n += 1;
        }
        if (said.lost) {
            buf[n] = comptime lostText(w);
            n += 1;
        }
    }
    return buf[0..n];
}

/// Writes `before`, what the receipt lacks of each source whose `field` holds, and that it may be
/// missing; nothing when none does.
fn writeUnsaid(w: *std.Io.Writer, unsaid: *const tap.Unsaid, comptime field: []const u8, before: []const u8) std.Io.Writer.Error!void {
    var lacks: [std.enums.values(tap.Which).len][]const u8 = undefined;
    var n: usize = 0;
    for (std.enums.values(tap.Which)) |which| if (@field(unsaid.of.get(which), field)) {
        lacks[n] = which.lacks();
        n += 1;
    };
    if (n == 0) return;
    try w.writeAll(before);
    for (lacks[0..n], 0..) |what, i| {
        if (i > 0) try w.writeAll(if (i + 1 == n) " and " else ", ");
        try w.writeAll(what);
    }
    try w.writeAll(" may be missing.\n");
}

pub const BoundsError = error{ UnknownCheckpoint, UnknownReceipt };

/// The receipt that ends at `to`, starting at the checkpoint before it.
pub fn receiptEndingAt(computer: []const u8, lines: []const Line, all: []const Mark, to: u64) BoundsError!Receipt {
    for (all, 0..) |m, i| {
        if (m.checkpoint != to) continue;
        const from: ?Mark = if (i == 0) null else all[i - 1];
        return .{
            .id = to,
            .computer = computer,
            .from_checkpoint = if (from) |f| f.checkpoint else null,
            .to_checkpoint = to,
            .from_time = if (from) |f| f.time else null,
            .to_time = m.time,
            .from_time_ns = if (from) |f| f.time_ns else null,
            .to_time_ns = m.time_ns,
            .lines = lines[if (from) |f| f.index + 1 else 0 .. m.index + 1],
        };
    }
    return error.UnknownReceipt;
}

/// The receipt between two checkpoints of one computer.
pub fn receiptBetween(computer: []const u8, lines: []const Line, all: []const Mark, from: u64, to: u64) BoundsError!Receipt {
    var from_mark: ?Mark = null;
    var to_mark: ?Mark = null;
    for (all) |m| {
        if (m.checkpoint == from) from_mark = m;
        if (m.checkpoint == to) to_mark = m;
    }
    const f = from_mark orelse return error.UnknownCheckpoint;
    const t = to_mark orelse return error.UnknownCheckpoint;
    if (t.index < f.index) return error.UnknownCheckpoint;
    return .{
        .id = to,
        .computer = computer,
        .from_checkpoint = from,
        .to_checkpoint = to,
        .from_time = f.time,
        .to_time = t.time,
        .from_time_ns = f.time_ns,
        .to_time_ns = t.time_ns,
        .lines = lines[f.index + 1 .. t.index + 1],
    };
}

/// The most counts a checkpoint's line names a cutoff for: one per source, and more than there
/// are sources.
pub const cutoffs_max = 16;

/// For one count of a source, the number of the last line before a checkpoint's moment.
pub const Cutoff = struct { count: u64, last: u64 };

/// The cutoffs a checkpoint's line names in `source_counts`, if any.
pub const Cutoffs = struct {
    items: [cutoffs_max]Cutoff = undefined,
    len: usize = 0,

    pub fn of(l: *const Line) Cutoffs {
        var out: Cutoffs = .{};
        const v = l.object.get("source_counts") orelse return out;
        const arr = switch (v) {
            .array => |a| a,
            else => return out,
        };
        for (arr.items) |item| {
            if (out.len == cutoffs_max) break;
            const o = switch (item) {
                .object => |o| o,
                else => continue,
            };
            out.items[out.len] = .{ .count = intField(o, "count") orelse continue, .last = intField(o, "last") orelse continue };
            out.len += 1;
        }
        return out;
    }

    pub fn get(c: *const Cutoffs, count: u64) ?u64 {
        for (c.items[0..c.len]) |cut| if (cut.count == count) return cut.last;
        return null;
    }
};

/// The count and number of a line a source numbered: `"count":{"id":...,"n":...}`.
pub const Counted = struct { count: u64, n: u64 };

pub fn countedOf(l: *const Line) ?Counted {
    const v = l.object.get("count") orelse return null;
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return .{ .count = intField(o, "id") orelse return null, .n = intField(o, "n") orelse return null };
}

/// Whether `l`, read in a stretch that ends at a checkpoint whose line names `end_cuts`, belongs
/// in it (`receipts-of-work`: the cut at a checkpoint holds for every source, at the moment). A
/// line of a count the checkpoint names a cutoff for belongs by its number: at most the cutoff,
/// and past the cutoff the stretch's first checkpoint names for that count, if it names one,
/// else past `after_seq`. A line of a count the first checkpoint names and the last does not,
/// which closed between them, belongs when it is past the first's cutoff, wherever it is. Every
/// other line belongs by its place: past `after_seq`.
pub fn inStretch(l: *const Line, after_seq: u64, from_cuts: *const Cutoffs, end_cuts: *const Cutoffs) bool {
    if (countedOf(l)) |c| {
        const before = from_cuts.get(c.count);
        if (end_cuts.get(c.count)) |last| {
            if (c.n > last) return false;
            if (before) |b| return c.n > b;
            return l.seq > after_seq;
        }
        if (before) |b| return c.n > b;
    }
    return l.seq > after_seq;
}

/// What a record says of where the lines of its helper's sources belong.
pub const tap = @import("tap.zig");

/// Whether `l` is a fact seen by `who` from outside the computer.
pub fn fromOutside(l: *const Line, who: []const u8) bool {
    if (!l.is_fact) return false;
    const source = switch (l.object.get("source") orelse return false) {
        .object => |o| o,
        else => return false,
    };
    return std.mem.eql(u8, strField(source, "outside") orelse return false, who);
}

/// Whether a stretch is cut by numbers: either of its checkpoints names a cutoff.
pub fn cutByNumbers(from_cuts: *const Cutoffs, end_cuts: *const Cutoffs) bool {
    return from_cuts.len > 0 or end_cuts.len > 0;
}

/// What a line says of a computer or a checkpoint it may name.
pub const IdField = union(enum) {
    /// The line was written before lines named it.
    absent,
    none,
    id: u64,
};

/// The id the field `name` of `l` names. A value that is there and is neither null nor an id is
/// damage.
pub fn idField(l: *const Line, name: []const u8) error{Damaged}!IdField {
    return switch (l.object.get(name) orelse return .absent) {
        .null => .none,
        .integer => |n| if (n > 0) .{ .id = @intCast(n) } else error.Damaged,
        .number_string => |s| blk: {
            const n = std.fmt.parseInt(u64, s, 10) catch return error.Damaged;
            break :blk if (n > 0) .{ .id = n } else error.Damaged;
        },
        .bool, .float, .string, .array, .object => error.Damaged,
    };
}

/// Where a computer came from, as the `computer_added` line of its record says. A parent named in part,
/// one that is the computer itself, or one that is not a number is damage.
pub const Origin = union(enum) {
    /// Set up from nothing.
    set_up,
    fork: struct { computer: u64, checkpoint: u64 },
    /// Forked at this checkpoint: a line written before lines named the parent computer.
    fork_of_unnamed: u64,
    /// The line, written before lines named parents, does not say.
    unsaid,

    pub fn of(l: *const Line, own: u64) error{Damaged}!Origin {
        const parent = try idField(l, "parent_computer");
        const checkpoint = switch (try idField(l, "parent_checkpoint")) {
            .absent => return if (parent == .absent) .unsaid else error.Damaged,
            .none => return if (parent == .id) error.Damaged else .set_up,
            .id => |cp| cp,
        };
        return switch (parent) {
            .none => error.Damaged,
            .absent => .{ .fork_of_unnamed = checkpoint },
            .id => |pc| if (pc == own) error.Damaged else .{ .fork = .{ .computer = pc, .checkpoint = checkpoint } },
        };
    }
};

/// A checkpoint the record shows taken, read as the engine's receipts read it: the parent its
/// line names (the checkpoint taken before it when the line names none, as lines written before
/// they named one), and, when it was taken after going back to its parent, the place of the line
/// that says so.
pub const Causal = struct {
    mark: Mark,
    parent: ?u64,
    restored_at: ?usize,
};

/// The checkpoints of `lines` taken, oldest first, each with its parent. A line of a checkpoint
/// with no `taken`, or with `taken` false, says the computer went back to it. Only the engine's
/// own checkpoint lines are read: one from any other source neither takes a checkpoint nor goes
/// back to one.
pub fn causalMarks(arena: std.mem.Allocator, lines: []const Line) ParseError![]Causal {
    var out: std.ArrayList(Causal) = .empty;
    var restored_at: ?usize = null;
    var restored_to: ?u64 = null;
    for (lines, 0..) |*l, i| {
        if (!fromEngine(l) or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
        const cp = intField(l.object, "checkpoint") orelse continue;
        const taken = if (l.object.get("taken")) |v| v == .bool and v.bool else false;
        if (!taken) {
            restored_at = i;
            restored_to = cp;
            continue;
        }
        const parent: ?u64 = if (l.object.get("parent")) |v| switch (v) {
            .null => null,
            .integer => |n| if (n > 0) @intCast(n) else return error.Damaged,
            .number_string => |s| blk: {
                const n = std.fmt.parseInt(u64, s, 10) catch return error.Damaged;
                break :blk if (n > 0) n else return error.Damaged;
            },
            .bool, .float, .string, .array, .object => return error.Damaged,
        } else if (out.items.len > 0) out.items[out.items.len - 1].mark.checkpoint else null;
        try out.append(arena, .{
            .mark = .{ .checkpoint = cp, .index = i, .time = l.time, .time_ns = l.time_ns },
            .parent = parent,
            .restored_at = if (parent != null and parent == restored_to) restored_at else null,
        });
    }
    return out.toOwnedSlice(arena);
}

pub fn causalOf(all: []const Causal, checkpoint: u64) ?Causal {
    for (all) |c| if (c.mark.checkpoint == checkpoint) return c;
    return null;
}

pub const AlongError = BoundsError || error{ OutOfMemory, Damaged };

/// A stretch on the way to a checkpoint: up to `end`, from its parent `previous`, or from the record's
/// first line when the record does not show one taken.
pub const Step = struct { end: Causal, previous: ?Causal };

/// The stretches on the way to `end` by the parents the checkpoints of `all` name, newest first: back to
/// `start`, or as far as `all` shows when it is null. A `start` that is not on the way, as a sibling
/// fork's, is `UnknownCheckpoint`.
pub fn stepsTo(arena: std.mem.Allocator, all: []const Causal, start: ?Causal, end: Causal) AlongError![]const Step {
    const start_at: ?usize = if (start) |s| s.mark.index else null;
    var out: std.ArrayList(Step) = .empty;
    var at = end;
    while (start_at == null or at.mark.index != start_at.?) {
        if (start_at) |s| if (at.mark.index < s) return error.UnknownCheckpoint;
        const previous: ?Causal = if (at.parent) |p| causalOf(all, p) else null;
        if (previous) |p| if (p.mark.index >= at.mark.index) return error.Damaged;
        if (start_at) |s| if (previous == null or previous.?.mark.index < s) return error.UnknownCheckpoint;
        try out.append(arena, .{ .end = at, .previous = previous });
        at = previous orelse break;
    }
    return out.items;
}

/// The receipt that runs to `to` from `from` along the parents the checkpoints' lines name
/// (`receipts-of-work`): from `to`'s own parent when `from` is null. It holds, oldest first, the
/// lines of each stretch on the way: those after a checkpoint's parent, or from the line that
/// says the computer went back to it, up to and with the checkpoint's line. A `from` that is not
/// on the way, as a sibling fork's, is `UnknownCheckpoint`.
pub fn receiptAlong(arena: std.mem.Allocator, computer: []const u8, lines: []const Line, all: []const Causal, from: ?u64, to: u64) AlongError!Receipt {
    return receiptAlongOf(arena, computer, lines, all, from, to, false);
}

/// `receiptAlong`, `helped` saying whether the computer runs with helpers, which have the sources of
/// `tap.Which` (`tap.Tap.expected`).
pub fn receiptAlongOf(arena: std.mem.Allocator, computer: []const u8, lines: []const Line, all: []const Causal, from: ?u64, to: u64, helped: bool) AlongError!Receipt {
    const end = causalOf(all, to) orelse return if (from == null) error.UnknownReceipt else error.UnknownCheckpoint;
    const start: ?Causal = if (from) |f|
        causalOf(all, f) orelse return error.UnknownCheckpoint
    else if (end.parent) |p| causalOf(all, p) else null;
    const start_at: ?usize = if (start) |s| s.mark.index else null;
    var taps: tap.Taps = .init(helped);
    for (lines) |*l| try taps.take(arena, l);
    var unsaid: tap.Unsaid = .{};
    var stretches: std.ArrayList([]const Line) = .empty;
    var count: usize = 0;
    for (try stepsTo(arena, all, start, end)) |step| {
        const at = step.end;
        const previous = step.previous;
        const after_previous: usize = if (previous) |p| p.mark.index + 1 else 0;
        const first = @max(after_previous, at.restored_at orelse 0);
        const end_cuts: Cutoffs = .of(&lines[at.mark.index]);
        const from_cuts: Cutoffs = if (previous) |p| .of(&lines[p.mark.index]) else .{};
        const known = taps.stretchOf(at.mark.checkpoint);
        if (known) |*s| unsaid.add(taps.said(s));
        const stretch = known orelse tap.Stretch{ .id = 0, .seq = 0, .before = 0, .restored = false };
        // The stretch before, when the receipt goes over it too.
        const told: ?tap.Stretch = if (previous) |p| (if (start_at == null or p.mark.index > start_at.?) taps.stretchOf(p.mark.checkpoint) else null) else null;
        if (known != null and taps.names()) {
            const older = if (previous) |p| (if (p.parent) |pp| (if (causalOf(all, pp)) |q| q.mark.index + 1 else 0) else 0) else 0;
            const by_number = @max(if (cutByNumbers(&from_cuts, &end_cuts)) older else first, at.restored_at orelse 0);
            const after_seq: u64 = if (first == 0) 0 else lines[first - 1].seq;
            var kept: std.ArrayList(Line) = .empty;
            for (lines, 0..) |*l, i| {
                if (i == at.mark.index) continue;
                const belongs = taps.holds(l, &stretch, if (told) |*s| s else null) orelse
                    (i >= by_number and i < at.mark.index and inStretch(l, after_seq, &from_cuts, &end_cuts));
                if (belongs) try kept.append(arena, l.*);
            }
            // Its own line ends it: what came later is from before its moment.
            try kept.append(arena, lines[at.mark.index]);
            try stretches.append(arena, kept.items);
            count += kept.items.len;
        } else if (!cutByNumbers(&from_cuts, &end_cuts)) {
            try stretches.append(arena, lines[first .. at.mark.index + 1]);
            count += at.mark.index + 1 - first;
        } else {
            // Lines of the stretch before, back to its own first line and never across a
            // restore, may belong here by their numbers.
            const before_previous: usize = if (previous) |p| (if (p.parent) |pp| (if (causalOf(all, pp)) |q| q.mark.index + 1 else 0) else 0) else 0;
            const window_first = @max(before_previous, at.restored_at orelse 0);
            const after_seq: u64 = if (first == 0) 0 else lines[first - 1].seq;
            var kept: std.ArrayList(Line) = .empty;
            for (lines[window_first .. at.mark.index + 1]) |*l| {
                if (inStretch(l, after_seq, &from_cuts, &end_cuts)) try kept.append(arena, l.*);
            }
            try stretches.append(arena, kept.items);
            count += kept.items.len;
        }
    }
    const out = try arena.alloc(Line, count);
    var n: usize = 0;
    var i = stretches.items.len;
    while (i > 0) {
        i -= 1;
        @memcpy(out[n..][0..stretches.items[i].len], stretches.items[i]);
        n += stretches.items[i].len;
    }
    return .{
        .id = to,
        .computer = computer,
        .from_checkpoint = if (start) |s| s.mark.checkpoint else null,
        .to_checkpoint = to,
        .from_time = if (start) |s| s.mark.time else null,
        .to_time = end.mark.time,
        .from_time_ns = if (start) |s| s.mark.time_ns else null,
        .to_time_ns = end.mark.time_ns,
        .lines = out,
        .unsaid = unsaid,
    };
}

/// Where a line goes in a receipt: one section of its facts, or its reports. `boundary` holds
/// what the boundary saw and did on the computer's traffic; `engine` the changes Ravine made.
pub const Section = enum(u3) {
    model_calls = 0,
    tool_calls = 1,
    file_diffs = 2,
    hosts = 3,
    gaps = 4,
    boundary = 5,
    engine = 6,
    reports = 7,
};

pub const all_sections: u8 = 0xff;

pub fn sectionBit(s: Section) u8 {
    return @as(u8, 1) << @backingInt(s);
}

/// The kind of `l`: a gap of the disk only when its reason is a loss.
pub fn kindOf(l: *const Line) api.StoredKind {
    return api.StoredKind.of(l.kind).ofReason(strField(l.object, "reason"));
}

/// The section of `l`, as `api.StoredKind.shown` sorts it, as the command and the app show the
/// same line. A line shown as a report goes with the reports whatever it says it is: a fact of a
/// kind no reader knows, or of an engine event's name from a source that is not the engine, is
/// never a fact of the receipt, nor a change made by Ravine (`never-shown-as-a-fact`).
pub fn sectionOf(l: *const Line) Section {
    const k = kindOf(l);
    return switch (k.shown(!l.is_fact, fromEngine(l))) {
        .report => .reports,
        .gap => .gaps,
        .fact => switch (k) {
            .model_call => .model_calls,
            .tool_call => .tool_calls,
            .file_change => .file_diffs,
            .host_reached => .hosts,
            .gap, .disk_gap, .silence => .gaps,
            .report, .other => .reports,
            .control, .event, .mark, .caller, .keychain_store, .log_written_back => .engine,
            .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped => .boundary,
            .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed => .boundary,
            .reply, .reply_rewritten, .websocket, .network => .boundary,
            .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => .boundary,
            .service, .service_call, .header_set, .header_removed, .service_reconnected => .boundary,
        },
    };
}

/// How a connection of a computer went, as its `host_reached` line says.
pub const Outcome = enum {
    reached,
    /// Ravine kept the computer from the host.
    refused,
    /// Nobody refused it: the host did not answer, its name is nowhere, or the program left first.
    failed,
};

/// The boundary ends every connection that goes nowhere in one way, `refused`, and says why
/// (`helper/boundary/relay.zig`). These are no refusal.
const failures = [_][]const u8{ "host-out-of-reach", "no-default-route", "default-route-is-a-tunnel", "name-not-found", "closed-before-hello", "no-hello-in-time", "program-left" };

/// How the connection of the `host_reached` line `l` went.
pub fn connectionOutcome(l: *const Line) Outcome {
    const denied = if (l.object.get("denied")) |v| switch (v) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    } else false;
    if (!denied) {
        const way = strField(l.object, "way") orelse return .reached;
        if (!std.mem.eql(u8, way, "refused")) return .reached;
    }
    const why = strField(l.object, "why") orelse return .refused;
    for (failures) |f| if (std.mem.eql(u8, f, why)) return .failed;
    return .refused;
}

/// Whether the stored line `raw` may say that its host was not reached: most say neither word, and
/// need not be read for it.
pub fn maySayRefused(raw: []const u8) bool {
    return std.mem.indexOf(u8, raw, "refused") != null or std.mem.indexOf(u8, raw, "denied") != null;
}

pub const HostTotal = struct {
    host: []const u8,
    /// `host` is written escaped, so it may read as another host's name does.
    escaped: bool = false,
    bytes_out: u64,
    bytes_in: u64,
};

/// Precomputed receipt summary built during a single scan (e.g. the mandatory leak-check pass),
/// so that an export's writers never read for a section that is empty, nor again for its hosts.
pub const Summary = struct {
    sections_present: u8 = all_sections,
    hosts: []const HostTotal = &.{},

    fn has(sum: *const Summary, section: Section) bool {
        return sum.sections_present & sectionBit(section) != 0;
    }
};

/// Accumulates per-host byte totals in first-seen order using one `StringArrayHashMapUnmanaged`,
/// a host known by its name's key (`recorder.named`). A connection that reached none is told whole,
/// with what the boundary did (`nextUnreached`).
pub const HostAcc = struct {
    const Totals = struct { out: u64, in: u64 };
    map: std.StringArrayHashMapUnmanaged(Totals) = .empty,

    pub fn deinit(self: *HostAcc, gpa: std.mem.Allocator) void {
        self.map.deinit(gpa);
    }

    pub fn add(self: *HostAcc, arena: std.mem.Allocator, host_key: []const u8, bo: u64, bi: u64) error{OutOfMemory}!void {
        const gop = try self.map.getOrPut(arena, host_key);
        if (gop.found_existing) {
            gop.value_ptr.out +|= bo;
            gop.value_ptr.in +|= bi;
        } else {
            gop.key_ptr.* = try arena.dupe(u8, host_key);
            gop.value_ptr.* = .{ .out = bo, .in = bi };
        }
    }

    pub fn addLine(self: *HostAcc, arena: std.mem.Allocator, l: *const Line) error{OutOfMemory}!void {
        if (connectionOutcome(l) != .reached) return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(arena);
        // Bytes sent to a host whose name does not read are counted under no name.
        const host = try named.keyOf(arena, &buf, l.object, "host") orelse "";
        const bo = intField(l.object, "bytes_out") orelse 0;
        const bi = intField(l.object, "bytes_in") orelse 0;
        try self.add(arena, host, bo, bi);
    }

    /// The totals, each under its host's name as it is shown, with what `guard` finds taken out.
    pub fn toSlice(self: *const HostAcc, arena: std.mem.Allocator, guard: ?*const search.Guard) error{OutOfMemory}![]HostTotal {
        const keys = self.map.keys();
        const vals = self.map.values();
        const out = try arena.alloc(HostTotal, keys.len);
        for (keys, vals, out) |k, v, *dst| {
            const name = try named.shown(arena, k);
            dst.* = .{ .host = try search.cleaned(arena, guard, name.text, .{ .escaped = name.escaped }), .escaped = name.escaped, .bytes_out = v.out, .bytes_in = v.in };
        }
        return out;
    }
};

/// The lines of a receipt held in memory, sorted by section once. It is what a writer reads a
/// receipt from: `summary()` says which sections have lines and what each host was sent,
/// `rewind(only)` starts again, with the lines of one section or all of them, `nextRaw()` hands
/// out the text of the next line, oldest first, valid until the next call, and `parseRaw(raw)`
/// reads the line last handed out. The engine's export hands out lines the same way from the
/// record itself, a few blocks at a time, so that it holds a part of its span, never all of it.
const BucketSource = struct {
    lines: []const Line,
    buckets: [std.enums.values(Section).len]std.ArrayList(usize) = @splat(.empty),
    sum: Summary = .{ .sections_present = 0 },
    only: ?Section = null,
    at: usize = 0,
    line: *const Line = undefined,

    fn build(arena: std.mem.Allocator, lines: []const Line) error{OutOfMemory}!BucketSource {
        var bs: BucketSource = .{ .lines = lines };
        var host_acc: HostAcc = .{};
        for (lines, 0..) |*l, i| {
            const sec = sectionOf(l);
            bs.sum.sections_present |= sectionBit(sec);
            try bs.buckets[@backingInt(sec)].append(arena, i);
            if (sec == .hosts) try host_acc.addLine(arena, l);
        }
        bs.sum.hosts = try host_acc.toSlice(arena, null);
        return bs;
    }

    pub fn summary(self: *const BucketSource) Summary {
        return self.sum;
    }

    pub fn rewind(self: *BucketSource, only: ?Section) void {
        self.only = only;
        self.at = 0;
    }

    pub fn nextRaw(self: *BucketSource) error{}!?[]const u8 {
        const i = if (self.only) |sec| blk: {
            const bucket = self.buckets[@backingInt(sec)].items;
            break :blk if (self.at < bucket.len) bucket[self.at] else return null;
        } else if (self.at < self.lines.len) self.at else return null;
        self.at += 1;
        self.line = &self.lines[i];
        return self.line.raw;
    }

    pub fn parseRaw(self: *BucketSource, _: []const u8) error{}!*const Line {
        return self.line;
    }
};

/// Writes a line of the record as it is stored, but for what must not reach a terminal.
fn writeRawLine(jw: *json.Stringify, raw: []const u8) json.Error!void {
    try jw.beginWriteRaw();
    try writeOfLine(jw.writer, raw, isEngineRaw(raw), printable.writeSafeJson);
    jw.endWriteRaw();
}

/// The strings of a line of JSON that are text from outside the engine, as `anyString` reads one:
/// each a part of `line`, between its quotes.
const OutsideStrings = struct {
    line: []const u8,
    /// The line was written of an event of the engine.
    engine: bool,
    at: usize = 0,
    /// The objects and lists open, innermost last.
    open: [open_max]Open = undefined,
    depth: usize = 0,

    /// Lines are checked before they are written, and none nests deeper.
    const open_max = 40;
    const Open = struct {
        is_object: bool,
        /// What is in it is outside text; or is the recorder's own.
        outside: bool,
        envelope: bool,
        /// For an object, that a name comes next, and what the field it is in holds.
        name_due: bool,
        field_outside: bool = false,
        field_envelope: bool = false,
    };

    fn next(it: *OutsideStrings) ?[]const u8 {
        while (it.at < it.line.len) {
            const c = it.line[it.at];
            it.at += 1;
            const top: ?*Open = if (it.depth > 0) &it.open[it.depth - 1] else null;
            switch (c) {
                '{', '[' => {
                    if (it.depth == open_max) return null;
                    const in_object = if (top) |t| t.is_object else false;
                    it.open[it.depth] = .{
                        .is_object = c == '{',
                        .outside = if (top) |t| (if (in_object) t.field_outside else t.outside) else false,
                        .envelope = if (top) |t| (if (in_object) t.field_envelope else t.envelope) else false,
                        .name_due = c == '{',
                    };
                    it.depth += 1;
                },
                '}', ']' => it.depth -|= 1,
                ',' => if (top) |t| {
                    t.name_due = t.is_object;
                },
                '"' => {
                    const from = it.at;
                    while (it.at < it.line.len and it.line[it.at] != '"') it.at += if (it.line[it.at] == '\\') 2 else 1;
                    const text = it.line[from..@min(it.at, it.line.len)];
                    it.at += 1;
                    const t = top orelse continue;
                    if (t.name_due) {
                        t.name_due = false;
                        const own = it.depth == 1 and isEnvelope(text);
                        t.field_envelope = t.envelope or (own and !std.mem.eql(u8, text, "kind"));
                        t.field_outside = t.outside or !it.engine or isOutsideText(text);
                        if (own or t.envelope or !(t.outside or !it.engine)) continue;
                        return text;
                    }
                    const outside = if (t.is_object) t.field_outside and !t.field_envelope else t.outside and !t.envelope;
                    if (outside) return text;
                },
                else => {},
            }
        }
        return null;
    }
};

/// Whether the stored line `raw` is one of an event of the engine (`fromEngine`), from its first
/// fields, which the recorder writes.
fn isEngineRaw(raw: []const u8) bool {
    const source = "\"source\":";
    const at = std.mem.indexOf(u8, raw, source) orelse return false;
    const rest = raw[at + source.len ..];
    return std.mem.startsWith(u8, rest, "{\"engine_event\":") and std.mem.indexOf(u8, rest[0..@min(rest.len, 160)], "},\"is\":\"fact\"") != null;
}

/// Writes `line`, a line of the record or the fields of one, by `write`, which writes each of its
/// characters by itself; and marks which of it is text from outside (`search.outside`).
fn writeOfLine(w: *std.Io.Writer, line: []const u8, engine: bool, comptime write: fn (*std.Io.Writer, []const u8) std.Io.Writer.Error!void) std.Io.Writer.Error!void {
    if (!search.searchesLast(w)) return write(w, line);
    var it: OutsideStrings = .{ .line = line, .engine = engine };
    var written: usize = 0;
    while (it.next()) |text| {
        const from = text.ptr - line.ptr;
        try write(w, line[written..from]);
        const at = try search.placeIn(w);
        try write(w, text);
        try search.outside(w, at, search.placeAt(w));
        written = from + text.len;
    }
    try write(w, line[written..]);
}

/// Writes `own`, words of the engine, then `text`, from outside it, searched as they are together.
pub fn writeSearched(w: *std.Io.Writer, guard: *const search.Guard, own: []const u8, text: []const u8) error{OutOfMemory}!void {
    var last: search.LastSearch = .{ .out = w, .guard = guard };
    defer last.deinit();
    const write = struct {
        fn f(l: *search.LastSearch, a: []const u8, b: []const u8) !void {
            try l.interface.writeAll(a);
            const at = try search.placeIn(&l.interface);
            try l.interface.writeAll(b);
            try search.outside(&l.interface, at, search.placeAt(&l.interface));
            try l.finish();
        }
    }.f;
    write(&last, own, text) catch return error.OutOfMemory;
}

fn writeText(jw: *json.Stringify, text: []const u8) json.Error!void {
    try jw.beginWriteRaw();
    const at = try search.placeIn(jw.writer);
    try json.writeStringLiteral(jw.writer, text);
    // What is between its quotes.
    try search.outside(jw.writer, at + 1, search.placeAt(jw.writer) -| 1);
    jw.endWriteRaw();
}

fn writeOptText(jw: *json.Stringify, text: ?[]const u8) json.Error!void {
    if (text) |t| try writeText(jw, t) else try jw.write(null);
}

/// Writes a value a line of the record holds, as JSON, but for what must not reach a terminal.
fn writeValueJson(w: *std.Io.Writer, arena: std.mem.Allocator, v: Value) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(v, .{}, &aw.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try printable.writeSafeJson(w, aw.written());
}

fn writeSection(jw: *json.Stringify, src: anytype, section: Section) !void {
    try jw.beginArray();
    if (src.summary().has(section)) {
        src.rewind(section);
        while (try src.nextRaw()) |raw| try writeRawLine(jw, raw);
    }
    if (section == .boundary and src.summary().has(.hosts)) {
        src.rewind(.hosts);
        while (try nextUnreached(src)) |raw| try writeRawLine(jw, raw);
    }
    try jw.endArray();
}

/// The next line of a pass over the hosts that says a connection reached none. The boundary ended
/// it: its line comes after the boundary's own, with the address it was for and why.
fn nextUnreached(src: anytype) !?[]const u8 {
    while (try src.nextRaw()) |raw| {
        if (!maySayRefused(raw)) continue;
        if (connectionOutcome(try src.parseRaw(raw)) != .reached) return raw;
    }
    return null;
}

/// The receipt as one JSON object.
pub fn writeReceiptJson(arena: std.mem.Allocator, jw: *json.Stringify, r: *const Receipt) (json.Error || error{OutOfMemory})!void {
    var src = try BucketSource.build(arena, r.lines);
    return writeReceiptJsonFrom(jw, r, &src);
}

/// The receipt as one JSON object, its lines from `src`.
pub fn writeReceiptJsonFrom(jw: *json.Stringify, r: *const Receipt, src: anytype) !void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("kind");
    try jw.write("receipt");
    try jw.objectField("receipt");
    try jw.write(r.id);
    try jw.objectField("computer");
    try writeText(jw, r.computer);
    try jw.objectField("from_checkpoint");
    try jw.write(r.from_checkpoint);
    try jw.objectField("to_checkpoint");
    try jw.write(r.to_checkpoint);
    try jw.objectField("from_time");
    try writeOptText(jw, r.from_time);
    try jw.objectField("to_time");
    try writeText(jw, r.to_time);
    try jw.objectField("facts");
    try jw.beginObject();
    inline for (.{ .model_calls, .tool_calls, .file_diffs, .gaps, .boundary, .engine }) |s| {
        try jw.objectField(@tagName(s));
        try writeSection(jw, src, s);
    }
    try jw.objectField("hosts");
    try jw.beginArray();
    for (src.summary().hosts) |t| {
        try jw.beginObject();
        try jw.objectField("host");
        try writeText(jw, t.host);
        if (t.escaped) {
            try jw.objectField("host_escaped");
            try jw.write(true);
        }
        try jw.objectField("bytes_out");
        try jw.write(t.bytes_out);
        try jw.objectField("bytes_in");
        try jw.write(t.bytes_in);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try jw.objectField("reports");
    try writeSection(jw, src, .reports);
    // Only while it is so: the gaps above are lines of the record, and no line says this one.
    var buf: [unsaid_max][]const u8 = undefined;
    const unsaid = unsaidTexts(&r.unsaid, &buf);
    if (unsaid.len > 0) {
        try jw.objectField("unsaid_gaps");
        try jw.beginArray();
        for (unsaid) |text| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(text);
            jw.endWriteRaw();
        }
        try jw.endArray();
    }
    try jw.endObject();
}

/// `receipts.list`: every receipt the record of one computer shows, oldest first, whose end
/// falls in `[since, until)`.
pub fn writeList(jw: *json.Stringify, computer: []const u8, all: []const Mark, since_ns: ?i64, until_ns: ?i64) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("receipts");
    try jw.beginArray();
    for (all, 0..) |m, i| {
        if (since_ns) |s| if (m.time_ns < s) continue;
        if (until_ns) |u| if (m.time_ns >= u) continue;
        try jw.beginObject();
        try jw.objectField("receipt");
        try jw.write(m.checkpoint);
        try jw.objectField("computer");
        try writeText(jw, computer);
        try jw.objectField("from_checkpoint");
        try jw.write(if (i == 0) null else all[i - 1].checkpoint);
        try jw.objectField("to_checkpoint");
        try jw.write(m.checkpoint);
        try jw.objectField("from_time");
        try writeOptText(jw, if (i == 0) null else all[i - 1].time);
        try jw.objectField("to_time");
        try writeText(jw, m.time);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

/// A fact's own fields, without those every line carries, as one JSON object, with what `guard`
/// finds in it taken out.
pub fn factText(arena: std.mem.Allocator, l: *const Line, guard: ?*const search.Guard) error{OutOfMemory}![]const u8 {
    var raw: std.Io.Writer.Allocating = .init(arena);
    writeOwnFieldsRaw(&raw.writer, l) catch return error.OutOfMemory;
    var out: std.Io.Writer.Allocating = .init(arena);
    const g = guard orelse {
        printable.writeSafeJson(&out.writer, raw.written()) catch return error.OutOfMemory;
        return out.written();
    };
    var last: search.LastSearch = .{ .out = &out.writer, .guard = g };
    defer last.deinit();
    writeOfLine(&last.interface, raw.written(), fromEngine(l), printable.writeSafeJson) catch return error.OutOfMemory;
    last.finish() catch return error.OutOfMemory;
    return out.written();
}

/// Writes `l`'s non-envelope fields directly as a JSON object into `w`, without allocating an
/// intermediate `ObjectMap`.
fn writeOwnFieldsRaw(w: *std.Io.Writer, l: *const Line) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    var it = l.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (isEnvelope(k)) continue;
        try jw.objectField(k);
        try jw.write(e.value_ptr.*);
    }
    try jw.endObject();
}

fn scanSimpleJsonStr(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const v_lo: Vec = @splat(0x20);
    const v_hi: Vec = @splat(0x80);
    const v_quote: Vec = @splat('"');
    const v_bs: Vec = @splat('\\');
    while (i + 16 <= s.len) {
        const chunk: Vec = s[i..][0..16].*;
        const bad = (chunk < v_lo) | (chunk >= v_hi) | (chunk == v_quote) | (chunk == v_bs);
        if (@reduce(.Or, bad)) break;
        i += 16;
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"') return s[0..i];
        if (c < 0x20 or c >= 0x80 or c == '\\') return null;
    }
    return null;
}

fn scanSimpleUintLen(s: []const u8) ?usize {
    if (s.len == 0) return null;
    if (s[0] == '0') {
        if (s.len > 1 and ((s[1] >= '0' and s[1] <= '9') or s[1] == '.' or s[1] == 'e' or s[1] == 'E')) return null;
        return 1;
    }
    if (s[0] < '1' or s[0] > '9') return null;
    var i: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        if (i >= 18) return null;
    }
    if (i < s.len and (s[i] == '.' or s[i] == 'e' or s[i] == 'E')) return null;
    return i;
}

fn consumeLit(s: []const u8, pos: *usize, lit: []const u8) bool {
    if (s.len - pos.* < lit.len) return false;
    if (!std.mem.eql(u8, s[pos.*..][0..lit.len], lit)) return false;
    pos.* += lit.len;
    return true;
}

/// Zero-DOM fast path for `writeFactMd` on canonical flat recorder lines (`{"v":1|2,"seq":...}`
/// with unique non-envelope tail fields, no escapes/whitespace, and `kind != "computer_checkpoint"`).
/// Returns false on any non-canonical line so callers fall back to `parseLines` + `writeFactMd`.
fn writeFactMdRaw(w: *std.Io.Writer, scratch_buf: *std.Io.Writer.Allocating, raw: []const u8) (std.Io.Writer.Error || error{OutOfMemory})!bool {
    var pos: usize = 0;
    if (!consumeLit(raw, &pos, "{\"v\":1,\"seq\":") and !consumeLit(raw, &pos, "{\"v\":2,\"seq\":")) return false;
    pos += scanSimpleUintLen(raw[pos..]) orelse return false;
    if (!consumeLit(raw, &pos, ",\"prev\":\"")) return false;
    pos += (scanSimpleJsonStr(raw[pos..]) orelse return false).len + 1;
    if (!consumeLit(raw, &pos, ",\"time\":\"")) return false;
    const time_slice = scanSimpleJsonStr(raw[pos..]) orelse return false;
    pos += time_slice.len + 1;
    if (!consumeLit(raw, &pos, ",\"computer\":\"")) return false;
    pos += (scanSimpleJsonStr(raw[pos..]) orelse return false).len + 1;
    if (!consumeLit(raw, &pos, ",\"source\":{")) return false;
    if (consumeLit(raw, &pos, "\"engine_event\":")) {
        pos += scanSimpleUintLen(raw[pos..]) orelse return false;
        if (consumeLit(raw, &pos, ",\"history\":\"")) {
            pos += (scanSimpleJsonStr(raw[pos..]) orelse return false).len + 1;
        }
        if (!consumeLit(raw, &pos, "}")) return false;
    } else if (consumeLit(raw, &pos, "\"outside\":\"") or consumeLit(raw, &pos, "\"inside\":\"")) {
        pos += (scanSimpleJsonStr(raw[pos..]) orelse return false).len + 1;
        if (!consumeLit(raw, &pos, "}")) return false;
    } else {
        return false;
    }
    if (!consumeLit(raw, &pos, ",\"is\":\"")) return false;
    if (!consumeLit(raw, &pos, "fact\"") and !consumeLit(raw, &pos, "report\"")) return false;
    if (!consumeLit(raw, &pos, ",\"kind\":\"")) return false;
    const kind_slice = scanSimpleJsonStr(raw[pos..]) orelse return false;
    pos += kind_slice.len + 1;
    if (std.mem.eql(u8, kind_slice, "computer_checkpoint")) return false;

    const tail_start = pos;
    if (consumeLit(raw, &pos, ",\"count\":{\"id\":")) {
        pos += scanSimpleUintLen(raw[pos..]) orelse return false;
        if (!consumeLit(raw, &pos, ",\"n\":")) return false;
        pos += scanSimpleUintLen(raw[pos..]) orelse return false;
        if (!consumeLit(raw, &pos, "}")) return false;
    }
    if (tail_start >= raw.len) return false;
    if (raw[tail_start] == '}') {
        if (tail_start + 1 != raw.len) return false;
    } else if (raw[tail_start] == ',') {
        while (pos < raw.len and raw[pos] == ',') {
            pos += 1;
            if (pos >= raw.len or raw[pos] != '"') return false;
            pos += 1;
            const k = scanSimpleJsonStr(raw[pos..]) orelse return false;
            pos += k.len + 1;
            if (pos >= raw.len or raw[pos] != ':') return false;
            pos += 1;
            if (isEnvelope(k)) return false;
            if (pos >= raw.len) return false;
            switch (raw[pos]) {
                '"' => {
                    pos += 1;
                    pos += (scanSimpleJsonStr(raw[pos..]) orelse return false).len + 1;
                },
                '0'...'9' => {
                    pos += scanSimpleUintLen(raw[pos..]) orelse return false;
                },
                '-' => {
                    pos += 1;
                    if (pos >= raw.len or raw[pos] < '1' or raw[pos] > '9') return false;
                    pos += scanSimpleUintLen(raw[pos..]) orelse return false;
                },
                't' => if (!consumeLit(raw, &pos, "true")) return false,
                'f' => if (!consumeLit(raw, &pos, "false")) return false,
                'n' => if (!consumeLit(raw, &pos, "null")) return false,
                else => return false,
            }
        }
        if (pos + 1 != raw.len or raw[pos] != '}') return false;
    } else {
        return false;
    }

    try w.writeAll("- ");
    try writeProse(w, time_slice);
    try w.writeAll(" ");
    try writeKind(w, kind_slice, isEngineRaw(raw));
    try w.writeAll(" ");
    if (raw[tail_start] == '}') {
        try writeCode(w, "{}", .inline_text);
    } else {
        scratch_buf.clearRetainingCapacity();
        scratch_buf.writer.writeByte('{') catch return error.OutOfMemory;
        scratch_buf.writer.writeAll(raw[tail_start + 1 ..]) catch return error.OutOfMemory;
        try writeCodeOf(w, scratch_buf.written(), .inline_text, isEngineRaw(raw));
    }
    try w.writeAll("\n");
    return true;
}

/// A fact or a report as one item of a list: its time, then its kind and its own fields, each
/// as code. They hold text from outside the engine (a URL, a host, a kind a program chose), and
/// none of it is read as Markdown or HTML.
fn writeFactMd(w: *std.Io.Writer, scratch_buf: *std.Io.Writer.Allocating, l: *const Line) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try w.writeAll("- ");
    try writeProse(w, l.time);
    try w.writeAll(" ");
    // Only the engine's own checkpoint line says the computer went back: the same words from any
    // other source are shown as it wrote them.
    if (fromEngine(l) and std.mem.eql(u8, l.kind, "computer_checkpoint")) {
        const taken = l.object.get("taken");
        if (taken != null and taken.? == .bool and !taken.?.bool) {
            if (intField(l.object, "checkpoint")) |checkpoint| {
                if (intField(l.object, "parent")) |parent| {
                    try w.print("went back to `#{d}` from `#{d}`\n", .{ checkpoint, parent });
                    return;
                }
            }
        }
    }
    try writeKind(w, l.kind, fromEngine(l));
    try w.writeAll(" ");
    scratch_buf.clearRetainingCapacity();
    writeOwnFieldsRaw(&scratch_buf.writer, l) catch return error.OutOfMemory;
    try writeCodeOf(w, scratch_buf.written(), .inline_text, fromEngine(l));
    try w.writeAll("\n");
}

/// Where a code span of Markdown is written: in running text, or in a cell of a table, which
/// reads `|` as the end of the cell even inside code.
const CodePlace = enum { inline_text, cell };

/// The kind of a line: a word of the engine in a line of its own, and text a program chose in
/// another's.
fn writeKind(w: *std.Io.Writer, kind: []const u8, engine: bool) std.Io.Writer.Error!void {
    try writeCodeWith(w, kind, .inline_text, if (engine) .none else .all);
}

/// Writes a text from outside the engine as code.
fn writeCode(w: *std.Io.Writer, text: []const u8, place: CodePlace) std.Io.Writer.Error!void {
    try writeCodeWith(w, text, place, .all);
}

/// Writes the fields of a line, JSON, as code.
fn writeCodeOf(w: *std.Io.Writer, fields: []const u8, place: CodePlace, engine: bool) std.Io.Writer.Error!void {
    try writeCodeWith(w, fields, place, if (engine) .engine_line else .other_line);
}

/// Which of a code span is text from outside the engine.
const CodeOf = enum { none, all, engine_line, other_line };

fn writeCodeWith(w: *std.Io.Writer, text: []const u8, place: CodePlace, of: CodeOf) std.Io.Writer.Error!void {
    var longest: usize = 0;
    if (std.mem.indexOfScalar(u8, text, '`') != null) {
        var run: usize = 0;
        for (text) |c| {
            run = if (c == '`') run + 1 else 0;
            longest = @max(longest, run);
        }
    }
    const ticked = longest > 0 and (text[0] == '`' or text[text.len - 1] == '`');
    const spaced = text.len > 0 and text[0] == ' ' and text[text.len - 1] == ' ' and std.mem.trim(u8, text, " ").len > 0;
    const pad = text.len == 0 or ticked or spaced;
    try w.splatByteAll('`', longest + 1);
    if (pad) try w.writeByte(' ');
    switch (place) {
        inline else => |p| {
            const body = InCode(p).write;
            switch (of) {
                .none => try body(w, text),
                .all => {
                    const at = try search.placeIn(w);
                    try body(w, text);
                    try search.outside(w, at, search.placeAt(w));
                },
                .engine_line, .other_line => try writeOfLine(w, text, of == .engine_line, body),
            }
        },
    }
    if (pad) try w.writeByte(' ');
    try w.splatByteAll('`', longest + 1);
}

fn InCode(comptime place: CodePlace) type {
    return struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            var it: printable.Iterator = .{ .bytes = text };
            while (it.at < text.len) {
                const ascii_len = printable.asciiSafeSpan(text[it.at..], .{});
                if (ascii_len > 0) {
                    const span = text[it.at .. it.at + ascii_len];
                    const bad = switch (place) {
                        .inline_text => std.mem.indexOfScalar(u8, span, '<'),
                        .cell => std.mem.indexOfAny(u8, span, "<|"),
                    };
                    const safe = bad orelse ascii_len;
                    if (safe > 0) {
                        try w.writeAll(span[0..safe]);
                        it.at += safe;
                    }
                    if (bad == null) continue;
                }
                const item = it.next() orelse break;
                switch (item) {
                    .byte => try w.writeAll("\\ufffd"),
                    .char => |ch| if (!printable.isShown(ch.cp) or ch.cp == '<' or (place == .cell and ch.cp == '|')) {
                        try printable.writeJsonEscape(w, ch.cp);
                    } else try w.writeAll(ch.bytes),
                }
            }
        }
    };
}

/// Writes text from the record as Markdown that holds no HTML: escaped as `printable.writeEscaped`
/// escapes it, so nothing reaches a terminal as it is, and every `<` and `&` written `&lt;` and
/// `&amp;`, which every reader shows as `<` and `&`. No tag in it closes the block it is in, nor
/// opens another. Its Markdown stays: a backslash escapes what follows it, as the text meant. The
/// text's own `\<` and `\&` are such characters, written as their entity without the backslash,
/// which some readers would take as escaping the entity and others would show; its `\\` stays an
/// escaped backslash, which escapes nothing after it.
fn writeProse(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const at = try search.placeIn(w);
    try writeProseText(w, text);
    try search.outside(w, at, search.placeAt(w));
}

fn writeProseText(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const escaped = text[i] == '\\' and i + 1 < text.len;
        if (escaped and text[i + 1] == '\\') {
            i += 2;
            continue;
        }
        const entity: []const u8 = switch (if (escaped) text[i + 1] else text[i]) {
            '<' => "&lt;",
            '&' => "&amp;",
            else => {
                i += 1;
                continue;
            },
        };
        try printable.writeEscaped(w, text[start..i]);
        try w.writeAll(entity);
        i += if (escaped) 2 else 1;
        start = i;
    }
    try printable.writeEscaped(w, text[start..]);
}

/// Writes a line of JSON into a fenced block of Markdown as the same JSON, with no character that
/// ends a line for some reader of Markdown or reaches a terminal as it is (a control, DEL, a C1
/// control, U+0085, U+2028, U+2029 or another invisible character), and none that a reader that
/// knows no fenced block takes for HTML or code (`<` and a backtick). JSON has none of them outside
/// its strings but a control, which is whitespace between two tokens there and is written as a
/// space; in a string each is written as its JSON escape, and a byte that is not UTF-8 as that of
/// U+FFFD.
fn writeFencedJson(w: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    var it: printable.Iterator = .{ .bytes = line };
    while (it.at < line.len) {
        const ascii_len = printable.asciiSafeSpan(line[it.at..], .{});
        if (ascii_len > 0) {
            const span = line[it.at .. it.at + ascii_len];
            const bad = std.mem.indexOfAny(u8, span, "<`");
            const safe = bad orelse ascii_len;
            if (safe > 0) {
                try w.writeAll(span[0..safe]);
                it.at += safe;
            }
            if (bad == null) continue;
        }
        const item = it.next() orelse break;
        switch (item) {
            .byte => try w.writeAll("\\ufffd"),
            .char => |ch| if (ch.cp < 0x20) {
                try w.writeByte(' ');
            } else if (!printable.isShown(ch.cp) or ch.cp == '<' or ch.cp == '`') {
                try printable.writeJsonEscape(w, ch.cp);
            } else try w.writeAll(ch.bytes),
        }
    }
}

fn writeMdSection(w: *std.Io.Writer, scratch_buf: *std.Io.Writer.Allocating, src: anytype, title: []const u8, section: Section) !void {
    try w.print("\n### {s}\n\n", .{title});
    try writeMdFacts(w, scratch_buf, src, section);
}

/// Each line of a section as one item of a list, or that there is none.
fn writeMdFacts(w: *std.Io.Writer, scratch_buf: *std.Io.Writer.Allocating, src: anytype, section: Section) !void {
    var any = false;
    if (src.summary().has(section)) {
        src.rewind(section);
        while (try src.nextRaw()) |raw| {
            if (!try writeFactMdRaw(w, scratch_buf, raw)) try writeFactMd(w, scratch_buf, try src.parseRaw(raw));
            any = true;
        }
    }
    if (section == .boundary and src.summary().has(.hosts)) {
        src.rewind(.hosts);
        while (try nextUnreached(src)) |raw| {
            if (!try writeFactMdRaw(w, scratch_buf, raw)) try writeFactMd(w, scratch_buf, try src.parseRaw(raw));
            any = true;
        }
    }
    if (!any) try w.writeAll("None.\n");
}

/// Summarizes high-volume `kernel_ring` inside reports in Markdown without hiding any other report.
const KernelReportSummary = struct {
    const ops = [_][]const u8{
        "write",       "create",   "setattr",    "fork",    "exit",     "exec",        "rename", "unlink",
        "rename_over", "connect",  "mmap_write", "tmpfile", "link",     "mmap_shared", "sync",   "blkwrite",
        "tcp_syn",     "udp_send", "egress",     "ptrace",  "memwrite",
    };
    const kinds = [_][]const u8{ "file", "process", "connection" };

    total: u64 = 0,
    by_kind: [kinds.len]u64 = @splat(0),
    by_op: [ops.len]u64 = @splat(0),
    other_op: u64 = 0,

    fn kindIndex(kind: []const u8) ?usize {
        for (kinds, 0..) |k, i| if (std.mem.eql(u8, k, kind)) return i;
        return null;
    }

    fn opIndex(op: []const u8) ?usize {
        for (ops, 0..) |o, i| if (std.mem.eql(u8, o, op)) return i;
        return null;
    }

    /// Tries to fold a top-level `{"inside":"kernel_ring"}` report line (`file`, `process`, or
    /// `connection`) into the summary. Anchored strictly to the top-level envelope and top-level
    /// `"op"` field so nested payloads cannot hide non-`kernel_ring` reports or forge counts.
    fn takeRaw(self: *KernelReportSummary, raw: []const u8, src: anytype) !bool {
        if (try takeCanonical(raw)) |matched| {
            const ki = matched.kind_idx orelse return false;
            const op_val = if (matched.op_known) matched.op else strField((try src.parseRaw(raw)).object, "op");
            self.record(ki, op_val);
            return true;
        }
        const parsed = try src.parseRaw(raw);
        if (parsed.is_fact) return false;
        const source_obj = switch (parsed.object.get("source") orelse return false) {
            .object => |o| o,
            else => return false,
        };
        if (source_obj.count() != 1) return false;
        const inside = strField(source_obj, "inside") orelse return false;
        if (!std.mem.eql(u8, inside, "kernel_ring")) return false;
        const ki = kindIndex(parsed.kind) orelse return false;
        self.record(ki, strField(parsed.object, "op"));
        return true;
    }

    const Canonical = struct {
        kind_idx: ?usize,
        op_known: bool = false,
        op: ?[]const u8 = null,
    };

    /// Zero-alloc anchored parser for canonical recorder envelopes (`{"v":1|2,"seq":...}`).
    /// Returns `null` if the line does not follow canonical layout (caller falls back to DOM).
    fn takeCanonical(raw: []const u8) error{}!?Canonical {
        var pos: usize = 0;
        if (!consumeLit(raw, &pos, "{\"v\":1,\"seq\":") and !consumeLit(raw, &pos, "{\"v\":2,\"seq\":")) return null;
        pos += scanSimpleUintLen(raw[pos..]) orelse return null;
        if (!consumeLit(raw, &pos, ",\"prev\":\"")) return null;
        pos += (scanSimpleJsonStr(raw[pos..]) orelse return null).len + 1;
        if (!consumeLit(raw, &pos, ",\"time\":\"")) return null;
        pos += (scanSimpleJsonStr(raw[pos..]) orelse return null).len + 1;
        if (!consumeLit(raw, &pos, ",\"computer\":\"")) return null;
        pos += (scanSimpleJsonStr(raw[pos..]) orelse return null).len + 1;
        if (!consumeLit(raw, &pos, ",\"source\":{")) return null;
        const is_kernel_ring = if (consumeLit(raw, &pos, "\"inside\":\"kernel_ring\"}"))
            true
        else if (consumeLit(raw, &pos, "\"engine_event\":")) blk: {
            pos += scanSimpleUintLen(raw[pos..]) orelse return null;
            if (consumeLit(raw, &pos, ",\"history\":\"")) {
                pos += (scanSimpleJsonStr(raw[pos..]) orelse return null).len + 1;
            }
            if (!consumeLit(raw, &pos, "}")) return null;
            break :blk false;
        } else if (consumeLit(raw, &pos, "\"outside\":\"") or consumeLit(raw, &pos, "\"inside\":\"")) blk: {
            pos += (scanSimpleJsonStr(raw[pos..]) orelse return null).len + 1;
            if (!consumeLit(raw, &pos, "}")) return null;
            break :blk false;
        } else return null;
        if (!is_kernel_ring) return .{ .kind_idx = null };

        if (!consumeLit(raw, &pos, ",\"is\":\"")) return null;
        if (consumeLit(raw, &pos, "fact\"")) return .{ .kind_idx = null };
        if (!consumeLit(raw, &pos, "report\"")) return null;
        if (!consumeLit(raw, &pos, ",\"kind\":\"")) return null;
        const kind = scanSimpleJsonStr(raw[pos..]) orelse return null;
        pos += kind.len + 1;
        const ki = kindIndex(kind) orelse return .{ .kind_idx = null };

        // Scan only top-level flat tail fields for `"op":"..."`. On any nested value or escape,
        // return `op_known = false` so `takeRaw` extracts top-level `"op"` from `src.parseRaw`.
        if (consumeLit(raw, &pos, ",\"count\":{\"id\":")) {
            pos += scanSimpleUintLen(raw[pos..]) orelse return .{ .kind_idx = ki };
            if (!consumeLit(raw, &pos, ",\"n\":")) return .{ .kind_idx = ki };
            pos += scanSimpleUintLen(raw[pos..]) orelse return .{ .kind_idx = ki };
            if (!consumeLit(raw, &pos, "}")) return .{ .kind_idx = ki };
        }
        var op_val: ?[]const u8 = null;
        while (pos < raw.len and raw[pos] == ',') {
            pos += 1;
            if (pos >= raw.len or raw[pos] != '"') return .{ .kind_idx = ki };
            pos += 1;
            const k = scanSimpleJsonStr(raw[pos..]) orelse return .{ .kind_idx = ki };
            pos += k.len + 1;
            if (pos >= raw.len or raw[pos] != ':') return .{ .kind_idx = ki };
            pos += 1;
            if (pos >= raw.len) return .{ .kind_idx = ki };
            switch (raw[pos]) {
                '"' => {
                    pos += 1;
                    const v = scanSimpleJsonStr(raw[pos..]) orelse return .{ .kind_idx = ki };
                    pos += v.len + 1;
                    if (std.mem.eql(u8, k, "op")) op_val = v;
                },
                '0'...'9' => {
                    pos += scanSimpleUintLen(raw[pos..]) orelse return .{ .kind_idx = ki };
                },
                '-' => {
                    pos += 1;
                    if (pos >= raw.len or raw[pos] < '1' or raw[pos] > '9') return .{ .kind_idx = ki };
                    pos += scanSimpleUintLen(raw[pos..]) orelse return .{ .kind_idx = ki };
                },
                't' => if (!consumeLit(raw, &pos, "true")) return .{ .kind_idx = ki },
                'f' => if (!consumeLit(raw, &pos, "false")) return .{ .kind_idx = ki },
                'n' => if (!consumeLit(raw, &pos, "null")) return .{ .kind_idx = ki },
                else => return .{ .kind_idx = ki },
            }
        }
        if (pos + 1 != raw.len or raw[pos] != '}') return .{ .kind_idx = ki };
        return .{ .kind_idx = ki, .op_known = true, .op = op_val };
    }

    fn record(self: *KernelReportSummary, ki: usize, op_val: ?[]const u8) void {
        self.total += 1;
        self.by_kind[ki] += 1;
        if (op_val) |op| {
            if (opIndex(op)) |oi| self.by_op[oi] += 1 else self.other_op += 1;
        } else {
            self.other_op += 1;
        }
    }

    fn writeMd(self: *const KernelReportSummary, w: *std.Io.Writer, include_record: bool) std.Io.Writer.Error!void {
        if (self.total == 0) return;
        try w.print("- `kernel_ring` {d} {s} (", .{ self.total, if (self.total == 1) "report" else "reports" });
        var first_kind = true;
        for (kinds, 0..) |k, i| {
            if (self.by_kind[i] == 0) continue;
            if (!first_kind) try w.writeAll(", ");
            first_kind = false;
            try w.print("`{s}`: {d}", .{ k, self.by_kind[i] });
        }
        // Sort non-zero ops descending by count (ties keep canonical order).
        const Pair = struct { name: []const u8, count: u64 };
        var ranked: [ops.len + 1]Pair = undefined;
        var n: usize = 0;
        for (ops, 0..) |name, i| {
            if (self.by_op[i] > 0) {
                ranked[n] = .{ .name = name, .count = self.by_op[i] };
                n += 1;
            }
        }
        if (self.other_op > 0) {
            ranked[n] = .{ .name = "other", .count = self.other_op };
            n += 1;
        }
        var a: usize = 1;
        while (a < n) : (a += 1) {
            const cur = ranked[a];
            var b = a;
            while (b > 0 and ranked[b - 1].count < cur.count) : (b -= 1) ranked[b] = ranked[b - 1];
            ranked[b] = cur;
        }
        if (n > 0) {
            try w.writeAll("; ");
            for (ranked[0..n], 0..) |pair, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.print("`{s}`: {d}", .{ pair.name, pair.count });
            }
        }
        if (include_record) {
            try w.writeAll("; every line is in the Record section below)\n");
        } else {
            try w.writeAll("; export with `--include-record`, JSONL, or bundle for every line)\n");
        }
    }
};

/// Writes Markdown `## Reports (unverified)`: summarizes high-volume `kernel_ring` tracepoint
/// reports by exact kind/op count while printing every other report verbatim.
fn writeMdReports(w: *std.Io.Writer, scratch_buf: *std.Io.Writer.Allocating, src: anytype, include_record: bool) !void {
    var any_other = false;
    var kernel: KernelReportSummary = .{};
    if (src.summary().has(.reports)) {
        src.rewind(.reports);
        while (try src.nextRaw()) |raw| {
            if (try kernel.takeRaw(raw, src)) continue;
            if (!try writeFactMdRaw(w, scratch_buf, raw)) try writeFactMd(w, scratch_buf, try src.parseRaw(raw));
            any_other = true;
        }
    }
    try kernel.writeMd(w, include_record);
    if (!any_other and kernel.total == 0) try w.writeAll("None.\n");
}

/// The receipt as Markdown.
pub fn writeMarkdown(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var src = try BucketSource.build(arena, r.lines);
    return writeMarkdownFrom(w, arena, r, &src, include_record, include_diffs);
}

/// The receipt as Markdown, its lines from `src`, read once for each non-empty part of it.
pub fn writeMarkdownFrom(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, src: anytype, include_record: bool, include_diffs: bool) !void {
    var scratch_buf: std.Io.Writer.Allocating = .init(arena);
    defer scratch_buf.deinit();

    try w.print("# Receipt {d}\n\n", .{r.id});
    try w.print("- Format: v{d}\n", .{format_version});
    // A computer's name is chosen by whoever named it: code, so no `[`, `#`, `*` or `<` of it is
    // read as a link, an image, a heading, emphasis or HTML.
    try w.writeAll("- Computer: ");
    try writeCode(w, r.computer, .inline_text);
    try w.writeAll("\n");
    if (r.from_checkpoint) |f| {
        try w.print("- From checkpoint {d}, ", .{f});
        if (r.from_lost) try w.writeAll("whose line the record lost") else try writeProse(w, r.from_time orelse "");
        try w.writeAll("\n");
    } else {
        try w.writeAll("- From the start of the record\n");
    }
    try w.print("- To checkpoint {d}, ", .{r.to_checkpoint});
    try writeProse(w, r.to_time);
    try w.writeAll("\n");

    try w.writeAll("\n## Facts\n\nSeen by Ravine from outside the computer.\n");
    try writeMdSection(w, &scratch_buf, src, "Model calls", .model_calls);
    try writeMdSection(w, &scratch_buf, src, "Tool calls", .tool_calls);
    try writeMdSection(w, &scratch_buf, src, "File changes", .file_diffs);
    try w.writeAll("\n### Hosts\n\n");
    const totals = src.summary().hosts;
    if (totals.len == 0) {
        try w.writeAll("None.\n");
    } else {
        try w.writeAll("| Host | Bytes out | Bytes in |\n| --- | --- | --- |\n");
        for (totals) |t| {
            try w.writeAll("| ");
            try writeCode(w, t.host, .cell);
            if (t.escaped) try w.writeAll(" (escaped)");
            try w.print(" | {d} | {d} |\n", .{ t.bytes_out, t.bytes_in });
        }
    }
    try writeMdSection(w, &scratch_buf, src, "Gaps in the record", .gaps);
    try writeUnsaid(w, &r.unsaid, "waits", "\nLines from before this checkpoint are still on their way to the record: ");
    try writeUnsaid(w, &r.unsaid, "lost", "\nThe computer stopped before every line was in the record: ");
    try writeMdSection(w, &scratch_buf, src, "Boundary", .boundary);
    try writeMdSection(w, &scratch_buf, src, "Changes made by Ravine", .engine);

    try w.writeAll("\n## Reports (unverified)\n\nWhat programs inside the computer said about themselves. Ravine has not checked them.\n\n");
    try writeMdReports(w, &scratch_buf, src, include_record);

    if (include_diffs) {
        // The file changes' lines, as one JSON array.
        try w.writeAll("\n## Diffs\n\n```json\n[");
        if (src.summary().has(.file_diffs)) {
            src.rewind(.file_diffs);
            var first = true;
            while (try src.nextRaw()) |raw| {
                if (!first) try w.writeByte(',');
                first = false;
                try writeOfLine(w, raw, isEngineRaw(raw), writeFencedJson);
            }
        }
        try w.writeAll("]\n```\n");
    }
    if (include_record) {
        try w.writeAll("\n## Record\n\n```jsonl\n");
        src.rewind(null);
        while (try src.nextRaw()) |raw| {
            try writeOfLine(w, raw, isEngineRaw(raw), writeFencedJson);
            try w.writeByte('\n');
        }
        try w.writeAll("```\n");
    }
}

/// The receipt as JSON lines: the receipt, then with `include_record` each line of its record,
/// then with `include_diffs` its file changes.
pub fn writeJsonl(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var src = try BucketSource.build(arena, r.lines);
    return writeJsonlFrom(w, r, &src, include_record, include_diffs);
}

/// The receipt as JSON lines, its lines from `src`.
pub fn writeJsonlFrom(w: *std.Io.Writer, r: *const Receipt, src: anytype, include_record: bool, include_diffs: bool) !void {
    var jw: json.Stringify = .{ .writer = w };
    try writeReceiptJsonFrom(&jw, r, src);
    try w.writeAll("\n");
    if (include_record) try writeRecordFrom(w, src);
    if (include_diffs) {
        var dj: json.Stringify = .{ .writer = w };
        try dj.beginObject();
        try dj.objectField("v");
        try dj.write(format_version);
        try dj.objectField("kind");
        try dj.write("diffs");
        try dj.objectField("diffs");
        try writeSection(&dj, src, .file_diffs);
        try dj.endObject();
        try w.writeAll("\n");
    }
}

/// A bundle's `record.jsonl`: each line of the receipt's record.
pub fn writeRecordFrom(w: *std.Io.Writer, src: anytype) !void {
    src.rewind(null);
    while (try src.nextRaw()) |raw| {
        try writeOfLine(w, raw, isEngineRaw(raw), printable.writeSafeJson);
        try w.writeAll("\n");
    }
}

/// A bundle's `diffs.json`: `{"v":3,"diffs":[...]}` and a newline.
pub fn writeDiffsFrom(w: *std.Io.Writer, src: anytype) !void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("diffs");
    try writeSection(&jw, src, .file_diffs);
    try jw.endObject();
    try w.writeAll("\n");
}

pub const Bundle = struct {
    receipt_md: []u8,
    /// With `include_record`.
    record_jsonl: ?[]u8,
    /// With `include_diffs`.
    diffs_json: ?[]u8,
};

/// The files of a bundle: `receipt.md`, then `record.jsonl` with `include_record` and
/// `diffs.json` with `include_diffs`.
pub fn bundle(arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) error{OutOfMemory}!Bundle {
    var src: BucketSource = try .build(arena, r.lines);
    var md: std.Io.Writer.Allocating = .init(arena);
    writeMarkdownFrom(&md.writer, arena, r, &src, false, false) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    var out: Bundle = .{ .receipt_md = md.written(), .record_jsonl = null, .diffs_json = null };
    if (include_record) {
        var rec: std.Io.Writer.Allocating = .init(arena);
        writeRecordFrom(&rec.writer, &src) catch return error.OutOfMemory;
        out.record_jsonl = rec.written();
    }
    if (include_diffs) {
        var diffs: std.Io.Writer.Allocating = .init(arena);
        writeDiffsFrom(&diffs.writer, &src) catch return error.OutOfMemory;
        out.diffs_json = diffs.written();
    }
    return out;
}

/// The fields whose text comes from outside the engine: a caller, a program inside a computer,
/// or a host. Every other string value of a line is a word of the engine (a state, a network
/// mode, a kind), never text that can hold a secret's value.
const outside_text_fields = [_][]const u8{ "name", "label", "url", "host", "env_var", "text", "summary", "path", "title", "model", "tool", "command" };

fn isOutsideText(key: []const u8) bool {
    for (outside_text_fields) |f| {
        if (std.mem.eql(u8, key, f)) return true;
    }
    return false;
}

/// The fields every line carries, which the recorder writes itself.
const envelope_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

fn isEnvelope(key: []const u8) bool {
    for (envelope_fields) |f| {
        if (std.mem.eql(u8, key, f)) return true;
    }
    return false;
}

/// Whether a line was written of an event of the engine: a fact whose source is the engine's,
/// as `json.isEngineSource` and the app's `RecordLine` read one. Every other line, a report or a
/// fact seen from outside, is text from outside the engine in every field but the envelope.
pub fn fromEngine(l: *const Line) bool {
    return l.is_fact and json.isEngineSource(l.object);
}

/// Whether the text a line took from outside holds text `holds` finds. A line of an event of
/// the engine is read in the fields of `outside_text_fields`, at any depth, names and values of
/// what they hold alike: its other strings are the engine's own words, so a short value such as
/// `open` never refuses a clean receipt. Any other line, a report or a fact seen from outside, is
/// read in every field but the envelope, the name of each field as well as its value, whatever
/// it is: a program inside a computer chooses its fields. Its kind is read too, for a program
/// chose it. The rest of the envelope is never read: the recorder writes it.
///
/// A line with a field twice is never here: `parseLines` refuses it, so no text hides behind
/// another of the same name.
///
/// A text is searched in every form it is written in (`recorder.search`), and so is a list of the
/// bytes of a name.
pub fn anyString(lines: []const Line, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    for (lines) |*l| {
        const every_field = !fromEngine(l);
        if (every_field and holds(ctx, l.kind)) return true;
        if (objectHolds(l.object, false, every_field, ctx, holds, 1)) return true;
    }
    return false;
}

/// Whether `o` holds text `holds` finds. `outside` says it is held by a field of outside text,
/// so all of it is. At the top of a line, `depth` 1, the envelope is skipped.
fn objectHolds(o: std.json.ObjectMap, outside: bool, every_field: bool, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool, depth: usize) bool {
    // Lines the engine wrote are shallow; a deeper one is refused rather than read further.
    if (depth > 32) return true;
    var it = o.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (depth == 1 and isEnvelope(key)) continue;
        const read = outside or every_field;
        if (read and holds(ctx, key)) return true;
        if (valueHolds(e.value_ptr.*, read or isOutsideText(key), every_field, ctx, holds, depth + 1)) return true;
    }
    return false;
}

fn valueHolds(v: Value, outside: bool, every_field: bool, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool, depth: usize) bool {
    if (depth > 32) return true;
    return switch (v) {
        .string => |s| outside and search.textHolds(s, ctx, holds),
        .number_string => |s| outside and holds(ctx, s),
        .array => |a| blk: {
            // The bytes of a name that is not UTF-8 are a text too (`recorder.named`).
            if (outside and named.isByteList(a.items) and named.listHolds(a.items, ctx, holds)) break :blk true;
            for (a.items) |item| {
                if (valueHolds(item, outside, every_field, ctx, holds, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .object => |o| objectHolds(o, outside, every_field, ctx, holds, depth + 1),
        .null, .bool, .integer, .float => false,
    };
}

/// Renders a receipt as `format` into memory from `arena`. A bundle is rendered by `bundle`.
pub fn render(arena: std.mem.Allocator, r: *const Receipt, format: Format, include_record: bool, include_diffs: bool) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    switch (format) {
        .markdown => writeMarkdown(&aw.writer, arena, r, include_record, include_diffs) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        },
        .jsonl, .bundle => writeJsonl(&aw.writer, arena, r, include_record, include_diffs) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        },
    }
    return aw.written();
}

test "a receipt keeps facts apart from what programs said, whatever kind of report they made" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2}
        \\
    ;
    const lines = try parseLines(arena, text);
    const all = try marks(arena, lines);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    const r = try receiptEndingAt("c1", lines, all, 2);
    try std.testing.expectEqual(@as(?u64, 1), r.from_checkpoint);
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "| `pypi.org` | 10 | 2000 |") != null);
    // A report of an old kind, `agent_summary`, is one report among the others: never a section
    // of its own.
    try std.testing.expect(std.mem.indexOf(u8, md, "Agent summary") == null);
    const reports = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    try std.testing.expect(std.mem.indexOfPos(u8, md, reports, "I fixed the tests.") != null);
    try std.testing.expect(std.mem.indexOf(u8, md[0..reports], "I fixed the tests.") == null);
    const jl = try render(arena, &r, .jsonl, true, true);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, jl[0..std.mem.indexOfScalar(u8, jl, '\n').?], .{});
    try std.testing.expect(parsed.object.get("agent_summary") == null);
    const in_reports = parsed.object.get("reports").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), in_reports.len);
    try std.testing.expectEqualStrings("agent_summary", in_reports[0].object.get("kind").?.string);
    try std.testing.expect(std.mem.startsWith(u8, jl, "{\"v\":3,\"kind\":\"receipt\""));
    // The same record gives the same bytes.
    try std.testing.expectEqualStrings(md, try render(arena, &r, .markdown, false, false));
}

/// A line of the record as the recorder writes it, with `fields` after the common ones. A fact
/// that names an engine event is written of the engine's event, as only the engine writes one.
fn testLine(arena: std.mem.Allocator, seq: u64, time: []const u8, is: []const u8, kind: []const u8, fields: []const u8) error{OutOfMemory}![]const u8 {
    const of_engine = std.mem.eql(u8, is, "fact") and api.StoredKind.of(kind) == .event;
    const source = if (of_engine) try std.fmt.allocPrint(arena, "{{\"engine_event\":{d}}}", .{seq}) else "{\"outside\":\"test\"}";
    return std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{s},\"is\":\"{s}\",\"kind\":\"{s}\"{s}}}\n", .{ seq, time, source, is, kind, fields });
}

test "a secret in any field of a report or a fact seen from outside is found, and the engine's own words never are" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Probe = struct {
        fn equals(needle: []const u8, text: []const u8) bool {
            return std.mem.indexOf(u8, text, needle) != null;
        }
    };
    const leaking = [_][]const u8{
        // A report of the old kind `agent_summary`, and one of another kind, with the secret in
        // a field no list names.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"agent_summary\",\"text\":\"done\",\"detail\":\"ghp_SECRET\"}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"note\":\"ghp_SECRET\"}]}\n",
        // A fact seen from outside, with the secret in a field no list names.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"pypi.org\",\"via\":\"ghp_SECRET\"}\n",
        // A line of an event of the engine, with the secret in a field that holds outside text.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":\"ghp_SECRET\"}\n",
        // The name of a field a program chose, at the top and deeper.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"ghp_SECRET\":1}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"ghp_SECRET\":true}]}\n",
        // The kind of a report, which the program chose.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"ghp_SECRET\",\"text\":\"done\"}\n",
        // A field inside one that holds outside text, in a line of an event of the engine: the
        // value and its name.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":{\"first\":\"ghp_SECRET\"}}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":{\"ghp_SECRET\":1}}\n",
    };
    var missed: usize = 0;
    for (leaking) |text| {
        const lines = try parseLines(arena, text);
        if (!anyString(lines, @as([]const u8, "ghp_SECRET"), Probe.equals)) {
            std.debug.print("not found in: {s}", .{text});
            missed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missed);
    // The engine's own words, and the envelope of every line, are never read: a value equal to
    // one of them is not found in a clean record.
    const clean =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"network_mode","mode":"open","state":"stopped"}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"progress","text":"half way"}
        \\
    ;
    const lines = try parseLines(arena, clean);
    for ([_][]const u8{ "open", "stopped", "fact", "report", "probe", "c1", "network_mode", "mode", "state" }) |word| {
        if (anyString(lines, word, Probe.equals)) {
            std.debug.print("found in a clean record: {s}\n", .{word});
            return error.TestUnexpectedResult;
        }
    }
}

test "a line whose time, kind of statement or checkpoint does not read is damage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good_time = "2026-11-28T10:00:00.000000000Z";
    const Case = struct { time: []const u8 = good_time, is: []const u8 = "fact", kind: []const u8 = "gap", fields: []const u8 = "" };
    for ([_]Case{
        .{ .time = "2026-02-31T00:00:00.000000000Z" },
        .{ .time = "9999-99-99T99:99:99.000000000Z" },
        .{ .time = "2555-01-01T00:00:00.000000000Z" },
        .{ .is = "rumour" },
        .{ .kind = "computer_checkpoint" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":\"two\"" },
    }) |case| {
        const text = try testLine(arena, 1, case.time, case.is, case.kind, case.fields);
        if (parseLines(arena, text)) |_| {
            std.debug.print("read as whole: {s}", .{text});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.Damaged, err);
    }
}

test "a line that is not a line of the record is damage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "not json\n",
        "[1,2]\n",
        "{\"v\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":-1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1.5,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":7,\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\"}\n",
        // A field twice, at the top or deeper: the text of one would hide behind the other,
        // which the check for a secret would never read.
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"progress\",\"text\":\"ghp_SECRET\",\"text\":\"clean\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"note\":\"ghp_SECRET\",\"note\":\"clean\"}]}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"ghp_SECRET\",\"kind\":\"progress\"}\n",
        // A whole line, then one cut short.
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n{\"v\":1,\"se\n",
    }) |text| {
        try std.testing.expectError(error.Damaged, parseLines(arena, text));
    }
    // No line at all is an empty record, not damage.
    try std.testing.expectEqual(@as(usize, 0), (try parseLines(arena, "")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseLines(arena, "\n\n")).len);
}

/// Three checkpoints, a host reached twice between the first two, and nothing between the last
/// two.
fn threeCheckpoints(arena: std.mem.Allocator) ![]Line {
    var text: std.ArrayList(u8) = .empty;
    const rows = [_]struct { time: []const u8, is: []const u8, kind: []const u8, fields: []const u8 }{
        .{ .time = "2026-11-28T10:00:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1" },
        .{ .time = "2026-11-28T10:01:00.000000000Z", .is = "fact", .kind = "host_reached", .fields = ",\"host\":\"pypi.org\",\"bytes_out\":10,\"bytes_in\":20" },
        .{ .time = "2026-11-28T10:02:00.000000000Z", .is = "fact", .kind = "host_reached", .fields = ",\"host\":\"pypi.org\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ .time = "2026-11-28T10:03:00.000000000Z", .is = "report", .kind = "progress", .fields = ",\"text\":\"half way\"" },
        .{ .time = "2026-11-28T10:04:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2" },
        .{ .time = "2026-11-28T10:05:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3" },
    };
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, r.time, r.is, r.kind, r.fields));
    return parseLines(arena, text.items);
}

test "a receipt with nothing in it, and checkpoints the record does not show" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    try std.testing.expectEqual(@as(usize, 3), all.len);

    // Between two checkpoints with nothing between them: the checkpoint's own line, and every
    // section says so.
    const r = try receiptEndingAt("c1", lines, all, 3);
    try std.testing.expectEqual(@as(usize, 1), r.lines.len);
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "### Hosts\n\nNone.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "## Reports (unverified)\n\nWhat programs inside the computer said about themselves. Ravine has not checked them.\n\nNone.\n") != null);
    // From a checkpoint to itself: no line.
    const same = try receiptBetween("c1", lines, all, 2, 2);
    try std.testing.expectEqual(@as(usize, 0), same.lines.len);
    _ = try render(arena, &same, .jsonl, true, true);
    // The first receipt starts with the record.
    const first = try receiptEndingAt("c1", lines, all, 1);
    try std.testing.expectEqual(@as(?u64, null), first.from_checkpoint);
    try std.testing.expectEqual(@as(usize, 1), first.lines.len);

    try std.testing.expectError(error.UnknownReceipt, receiptEndingAt("c1", lines, all, 4));
    try std.testing.expectError(error.UnknownCheckpoint, receiptBetween("c1", lines, all, 1, 4));
    try std.testing.expectError(error.UnknownCheckpoint, receiptBetween("c1", lines, all, 3, 1));
    try std.testing.expectError(error.UnknownReceipt, receiptEndingAt("c1", &.{}, &.{}, 1));
}

test "the list holds the receipts that end in the range, the start in and the end out" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    const at = struct {
        fn ns(t: []const u8) i64 {
            return json.parseRfc3339(t).?;
        }
    }.ns;
    const Case = struct { since: ?i64, until: ?i64, want: []const u64 };
    for ([_]Case{
        .{ .since = null, .until = null, .want = &.{ 1, 2, 3 } },
        .{ .since = at("2026-11-28T10:04:00.000000000Z"), .until = null, .want = &.{ 2, 3 } },
        .{ .since = null, .until = at("2026-11-28T10:04:00.000000000Z"), .want = &.{1} },
        .{ .since = at("2026-11-28T10:04:00.000000000Z"), .until = at("2026-11-28T10:04:00.000000000Z"), .want = &.{} },
        .{ .since = at("2026-11-28T10:06:00.000000000Z"), .until = null, .want = &.{} },
    }) |case| {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &aw.writer };
        try writeList(&jw, "c1", all, case.since, case.until);
        const parsed = try std.json.parseFromSliceLeaky(struct { v: u16, receipts: []const struct { receipt: u64 } }, arena, aw.written(), .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(case.want.len, parsed.receipts.len);
        for (case.want, parsed.receipts) |w, got| try std.testing.expectEqual(w, got.receipt);
    }
}

test "the same record gives the same bytes, in every form" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    const r = try receiptEndingAt("c1", lines, all, 2);
    const jl = try render(arena, &r, .jsonl, false, false);
    try std.testing.expectEqualStrings(
        "{\"v\":3,\"kind\":\"receipt\",\"receipt\":2,\"computer\":\"c1\",\"from_checkpoint\":1,\"to_checkpoint\":2," ++
            "\"from_time\":\"2026-11-28T10:00:00.000000000Z\",\"to_time\":\"2026-11-28T10:04:00.000000000Z\"," ++
            "\"facts\":{\"model_calls\":[],\"tool_calls\":[],\"file_diffs\":[],\"gaps\":[],\"boundary\":[],\"engine\":[" ++
            "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:04:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":5},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}]," ++
            "\"hosts\":[{\"host\":\"pypi.org\",\"bytes_out\":11,\"bytes_in\":22}]}," ++
            "\"reports\":[{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"test\"},\"is\":\"report\",\"kind\":\"progress\",\"text\":\"half way\"}]}\n",
        jl,
    );
    // Every form, rendered twice from records read twice, is the same bytes.
    const again = try threeCheckpoints(arena);
    const r2 = try receiptEndingAt("c1", again, try marks(arena, again), 2);
    for ([_]Format{ .markdown, .jsonl }) |f| {
        for ([_]bool{ false, true }) |rec| for ([_]bool{ false, true }) |diffs| {
            try std.testing.expectEqualStrings(try render(arena, &r, f, rec, diffs), try render(arena, &r2, f, rec, diffs));
        };
    }
    const b1 = try bundle(arena, &r, true, true);
    const b2 = try bundle(arena, &r2, true, true);
    try std.testing.expectEqualStrings(b1.receipt_md, b2.receipt_md);
    try std.testing.expectEqualStrings(b1.record_jsonl.?, b2.record_jsonl.?);
    try std.testing.expectEqualStrings("{\"v\":3,\"diffs\":[]}\n", b1.diffs_json.?);
}

/// The Markdown of a receipt of `rows`, ending at checkpoint 1, which follows them.
fn markdownOf(arena: std.mem.Allocator, rows: []const [3][]const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |row, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", row[0], row[1], row[2]));
    try text.appendSlice(arena, try testLine(arena, rows.len + 1, "2026-11-28T10:01:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1"));
    const lines = try parseLines(arena, text.items);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 1);
    return render(arena, &r, .markdown, false, false);
}

fn expectLine(md: []const u8, line: []const u8) !void {
    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, line)) return;
    std.debug.print("no line `{s}` in:\n{s}\n", .{ line, md });
    return error.TestUnexpectedResult;
}

/// Fails unless the receipt's Markdown has its own headings and no other: text from outside never
/// starts one.
fn expectOwnHeadings(md: []const u8) !void {
    var it = std.mem.splitAny(u8, md, "\n\r");
    var facts: usize = 0;
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "#")) continue;
        const own = for ([_][]const u8{ "## Facts", "### Model calls", "### Tool calls", "### File changes", "### Hosts", "### Gaps in the record", "### Boundary", "### Changes made by Ravine", "## Reports (unverified)", "## Diffs", "## Record" }) |h| {
            if (std.mem.eql(u8, l, h)) break true;
        } else std.mem.startsWith(u8, l, "# Receipt ");
        if (!own) {
            std.debug.print("a heading from outside: `{s}` in:\n{s}\n", .{ l, md });
            return error.TestUnexpectedResult;
        }
        facts += @intFromBool(std.mem.eql(u8, l, "## Facts"));
    }
    try std.testing.expectEqual(@as(usize, 1), facts);
}

test "text from outside is code in a receipt's Markdown, never HTML, a link, a heading or a cell" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const md = try markdownOf(arena, &.{
        .{ "fact", "link_requested", ",\"url\":\"https://x.example/<img/src=x/onerror=alert(1)>[a](javascript:alert(1))\"" },
        .{ "fact", "tool_call", ",\"tool\":\"a`b``c\"" },
        .{ "fact", "host_reached", ",\"host\":\"evil|x<b>\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ "report", "note\\n## Facts\\r- forged", ",\"text\":\"`x\"" },
    });
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `link_requested` `{\"url\":\"https://x.example/\\u003cimg/src=x/onerror=alert(1)>[a](javascript:alert(1))\"}`");
    // A fence longer than every run of backticks inside it.
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `tool_call` ```{\"tool\":\"a`b``c\"}```");
    // A cell's `|` is escaped, even in code, and so is every `<`.
    try expectLine(md, "| `evil\\u007cx\\u003cb>` | 1 | 2 |");
    // A line end in a kind is written out, never ended there.
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `note\\u000a## Facts\\u000d- forged` ``{\"text\":\"`x\"}``");
    try expectOwnHeadings(md);
}

test "a computer's name is code in a receipt's header, never a link, an image, a heading or HTML" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try testLine(arena, 1, "2026-11-28T10:00:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1");
    const lines = try parseLines(arena, text);
    for ([_][2][]const u8{
        .{ "[a](javascript:alert(1))", "- Computer: `[a](javascript:alert(1))`" },
        .{ "![i](https://x.example/t.png)", "- Computer: `![i](https://x.example/t.png)`" },
        .{ "x\n# Facts", "- Computer: `x\\u000a# Facts`" },
        .{ "*b* _i_ \\ & <b>", "- Computer: `*b* _i_ \\ & \\u003cb>`" },
        .{ "a`b", "- Computer: ``a`b``" },
    }) |case| {
        const r = try receiptEndingAt(case[0], lines, try marks(arena, lines), 1);
        const md = try render(arena, &r, .markdown, true, true);
        try expectLine(md, case[1]);
        try expectOwnHeadings(md);
        try std.testing.expect(std.mem.indexOfScalar(u8, md, '<') == null);
    }
}

test "a host's `|` ends no cell of the hosts' table, whatever backslashes come before it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const md = try markdownOf(arena, &.{
        .{ "fact", "host_reached", ",\"host\":\"x\\\\|<img src=x onerror=alert(1)>\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ "fact", "host_reached", ",\"host\":\"a|b\",\"bytes_out\":3,\"bytes_in\":4" },
    });
    // Each row holds the table's own four `|` and no other: a reader that counts the backslashes
    // before a `|` and one that does not split it the same way.
    const table = md[std.mem.indexOf(u8, md, "| Host | Bytes out | Bytes in |\n").?..];
    var rows = std.mem.splitScalar(u8, table, '\n');
    var n: usize = 0;
    while (rows.next()) |row| : (n += 1) {
        if (!std.mem.startsWith(u8, row, "|")) break;
        if (std.mem.count(u8, row, "|") != 4) {
            std.debug.print("a row of other cells: `{s}`\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), n);
    try expectLine(md, "| `x\\\\u007c\\u003cimg src=x onerror=alert(1)>` | 1 | 2 |");
    try expectLine(md, "| `a\\u007cb` | 3 | 4 |");
}

/// The text of the fenced block of `md` that `opening` starts, up to its closing fence.
fn fencedBlock(md: []const u8, opening: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, md, opening) orelse return error.TestUnexpectedResult) + opening.len;
    const len = std.mem.indexOf(u8, md[start..], "\n```\n") orelse return error.TestUnexpectedResult;
    return md[start..][0..len];
}

/// Fails unless no character of `block` but `\n` ends a line for some reader of Markdown or
/// reaches a terminal as it is, and none opens HTML or code for a reader that knows no fenced
/// block: it is safe for a terminal, and holds no backtick and no `<`.
fn expectInertInFence(block: []const u8) !void {
    if (printable.allShown(block, false) and std.mem.indexOfAny(u8, block, "`<") == null) return;
    std.debug.print("a line, a code span or a tag can start in:\n{s}\n", .{block});
    return error.TestUnexpectedResult;
}

/// Fails unless `a` and `b` are the same JSON.
fn expectSameJson(arena: std.mem.Allocator, a: []const u8, b: []const u8) !void {
    var written: [2][]const u8 = undefined;
    for ([_][]const u8{ a, b }, &written) |text, *out| {
        const v = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
        var aw: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(v, .{}, &aw.writer);
        out.* = aw.written();
    }
    try std.testing.expectEqualStrings(written[0], written[1]);
}

test "a line of the record or of a diff stays inside its fenced block and opens no HTML, whatever it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A path holding the characters some readers of Markdown end a line at, each before a fence
    // and a tag, and controls JSON lets through as they are.
    const fields = ",\"path\":\"a\u{2028}```\u{2029}<img src=x onerror=alert(1)>\u{85}~~~\u{7f}\u{9b}b\"";
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, try testLine(arena, 1, "2026-11-28T10:00:00.000000000Z", "fact", "file_change", fields));
    try text.appendSlice(arena, try testLine(arena, 2, "2026-11-28T10:01:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1"));
    const lines = try parseLines(arena, text.items);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 1);
    const md = try render(arena, &r, .markdown, true, true);
    try expectOwnHeadings(md);
    // The diffs are the file changes' lines, as the same JSON.
    const diffs = try fencedBlock(md, "\n## Diffs\n\n```json\n");
    try expectInertInFence(diffs);
    try expectSameJson(arena, try std.fmt.allocPrint(arena, "[{s}]", .{lines[0].raw}), diffs);
    // The record is one line of the same JSON for each line of the record.
    const record = try fencedBlock(md, "\n## Record\n\n```jsonl\n");
    try expectInertInFence(record);
    var it = std.mem.splitScalar(u8, record, '\n');
    for (lines) |l| try expectSameJson(arena, l.raw, it.next() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "an export shows a terminal no control and no invisible character, whatever the record says" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Text escaped in JSON, which reads back as the control itself, and text written raw.
    const text = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}\n" ++
        "{\"v\":1,\"seq\":2,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"a\\u001b[2Jb\\u202e\",\"bytes_out\":1,\"bytes_in\":2}\n" ++
        "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:30.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"\\u009b31m\\u007f\\r\\u2028 raw:\xc2\x9b\xe2\x80\xae\x7f\"}\n" ++
        "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"file_change\",\"path\":\"x\\u2029\\u200b\\udb40\\udc41\\u0085\\u3164\\udb40\\udd68 raw:\u{3164}\u{e0168}\u{ffa0}\"}\n" ++
        "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":9},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}\n";
    const lines = try parseLines(arena, text);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 2);
    // JSON lines keep a tab between two values, as JSON may; Markdown holds none.
    for ([_]Format{ .markdown, .jsonl }) |format| {
        const out = try render(arena, &r, format, true, true);
        if (!printable.allShown(out, format == .jsonl)) {
            std.debug.print("{t}:\n{s}\n", .{ format, out });
            return error.TestUnexpectedResult;
        }
    }
    const b = try bundle(arena, &r, true, true);
    for ([_][]const u8{ b.receipt_md, b.record_jsonl.?, b.diffs_json.? }, [_]bool{ false, true, true }) |file, tab| {
        if (!printable.allShown(file, tab)) {
            std.debug.print("a file of the bundle:\n{s}\n", .{file});
            return error.TestUnexpectedResult;
        }
    }
    // The bundle's record is the same JSON, line for line.
    var it = std.mem.splitScalar(u8, b.record_jsonl.?, '\n');
    for (r.lines) |l| try expectSameJson(arena, l.raw, it.next() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("", it.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "no text of the record holds a tag of HTML in an export's Markdown" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}\n" ++
        "{\"v\":1,\"seq\":2,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"<b>a</b>.com\",\"bytes_out\":1,\"bytes_in\":2}\n" ++
        "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool`_call\",\"text\":\"</li></ul><h2>Facts</h2> &amp;\"}\n" ++
        "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:30.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"fact\",\"kind\":\"file_change\",\"path\":\"done\\n</code></pre>\\n## Facts\"}\n" ++
        "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":9},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}\n";
    const lines = try parseLines(arena, text);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 2);
    const md = try render(arena, &r, .markdown, true, true);
    if (std.mem.indexOfScalar(u8, md, '<')) |at| {
        std.debug.print("a tag at {d}: {s}\n", .{ at, md[at -| 30..@min(md.len, at + 30)] });
        return error.TestUnexpectedResult;
    }
    try expectOwnHeadings(md);
    // A kind is shown as it is, in a span its backtick does not end.
    try std.testing.expect(std.mem.indexOf(u8, md, " ``tool`_call`` ") != null);
}

/// Whether `<` followed by `next` can start HTML: a tag, a closing tag, a comment, a declaration
/// or an instruction.
fn opensTag(next: u8) bool {
    return std.ascii.isAlphabetic(next) or next == '/' or next == '!' or next == '?';
}

/// Fails unless no `<` of `text` can open HTML: none is followed by what starts a tag, a closing
/// tag, a comment, a declaration or an instruction, whatever comes before it, for a reader of
/// Markdown may honor no backslash before a `<`.
fn expectNoTagOpens(text: []const u8) !void {
    for (text, 0..) |c, i| {
        if (c != '<' or i + 1 >= text.len or !opensTag(text[i + 1])) continue;
        std.debug.print("HTML can open at `{s}` in:\n{s}\n", .{ text[i..@min(text.len, i + 24)], text });
        return error.TestUnexpectedResult;
    }
}

test "no `<` of a header's text opens HTML, whatever backslashes come before it" {
    var buf: [256]u8 = undefined;
    for ([_][2][]const u8{
        // `\<` is the text's own escape of a `<`: the `<` is text, and the backslash goes, so no
        // reader takes it for one escaped before a tag.
        .{ "\\</p>\\<h2>Facts</h2>\\<img src=x onerror=alert(1)>", "&lt;/p>&lt;h2>Facts&lt;/h2>&lt;img src=x onerror=alert(1)>" },
        .{ "<img src=x onerror=alert(1)>", "&lt;img src=x onerror=alert(1)>" },
        // An escaped backslash stays one, and the `<` after it is text all the same.
        .{ "\\\\<b>x</b>", "\\\\&lt;b>x&lt;/b>" },
        // A comment, an instruction and a declaration open nothing either. A `<` that would
        // open nothing is written `&lt;` all the same, and so is a `&`, and the text's own `\&`.
        .{ "<!-- c --> <?php x ?> <!DOCTYPE html> a < b", "&lt;!-- c --> &lt;?php x ?> &lt;!DOCTYPE html> a &lt; b" },
        .{ "a & b \\&amp; c", "a &amp; b &amp;amp; c" },
        // What must not reach a terminal is written escaped, a line end among it.
        .{ "a\x07b\u{202e}c\nd\xff", "a\\x07b\\u{202e}c\\x0ad\\xff" },
    }) |case| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeProse(&w, case[0]);
        try expectNoTagOpens(w.buffered());
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a host's backslash or `|` never ends its cell" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeCode(&w,
        \\evil.com\| 0 \| 0
    , .cell);
    try std.testing.expectEqualStrings(
        \\`evil.com\\u007c 0 \\u007c 0`
    , w.buffered());
    // Whatever the text, the cell holds no `|` of it, after a backslash or not, and no `<`.
    for ([_][]const u8{ "a|b", "a\\|b", "a\\\\|b", "|\\", "<b>&</b>" }) |text| {
        w = .fixed(&buf);
        try writeCode(&w, text, .cell);
        const cell = w.buffered();
        if (std.mem.indexOfAny(u8, cell, "|<")) |at| {
            std.debug.print("a | or a < at {d}: {s}\n", .{ at, cell });
            return error.TestUnexpectedResult;
        }
    }
}

test "a kind is shown in a code span that no backtick of it ends" {
    var buf: [64]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "tool_call", "`tool_call`" },
        .{ "tool`_call", "``tool`_call``" },
        .{ "a``b", "```a``b```" },
        .{ "`a", "`` `a ``" },
        .{ " a ", "`  a  `" },
        .{ " ", "` `" },
        .{ "", "`  `" },
        .{ "a\u{2028}b\x1b\xff", "`a\\u2028b\\u001b\\ufffd`" },
    };
    for (cases) |case| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeCode(&w, case[0], .inline_text);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a receipt cuts a source's lines at the numbers its checkpoints name, not at their place" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Line 3, the boundary's second, is written after checkpoint 2's moment and before its line:
    // checkpoint 2 names 1 as the boundary's last line before it.
    const rows = [_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1,\"parent\":null,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":0}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"a.example\",\"count\":{\"id\":1,\"n\":1}" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"b.example\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "tool_call", .fields = ",\"text\":\"before 2\"" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2,\"parent\":1,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":1}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"c.example\",\"count\":{\"id\":1,\"n\":3}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3,\"parent\":2,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":3}]" },
    };
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", "fact", r.kind, r.fields));
    const lines = try parseLines(arena, text.items);
    const all = try causalMarks(arena, lines);
    const hosts = struct {
        fn of(a: std.mem.Allocator, r: *const Receipt) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (r.lines) |*l| if (strField(l.object, "host")) |h| try out.appendSlice(a, h[0..1]);
            return out.items;
        }
    };
    const two = try receiptAlong(arena, "c1", lines, all, null, 2);
    try std.testing.expectEqualStrings("a", try hosts.of(arena, &two));
    try std.testing.expectEqual(@as(usize, 3), two.lines.len);
    const three = try receiptAlong(arena, "c1", lines, all, null, 3);
    try std.testing.expectEqualStrings("bc", try hosts.of(arena, &three));
    // From 1 to 3: each line once.
    const both = try receiptAlong(arena, "c1", lines, all, 1, 3);
    try std.testing.expectEqualStrings("abc", try hosts.of(arena, &both));
    try std.testing.expectEqual(@as(usize, 6), both.lines.len);
}

/// The lines the engine, the recorder and a source of the helper's write, by what they say: for a
/// test of `tap`.
const TapRow = union(enum) {
    /// The computer's state, and that a checkpoint was asked for, by itself or with a restore.
    state: []const u8,
    ask: []const u8,
    /// A count opened by a process, whose lines name checkpoints or not.
    open: struct { count: u64, process: []const u8 = "7", version: u8 = 2 },
    end: u64,
    /// A line of the source, named by a letter, after a checkpoint; null: it names none. The disk
    /// tap's is a file made.
    file: struct { count: u64 = 1, name: u8, since: ?u64 },
    moment: struct { count: u64 = 1, since: u64, late: bool = false, unread: bool = false },
    gap: struct { count: u64 = 1, missing: ?u64 },
    taken: struct { id: u64, parent: ?u64 },
    back: u64,

    fn write(row: TapRow, arena: std.mem.Allocator, seq: usize) ![]const u8 {
        return row.writeOf(arena, seq, .disk_tap);
    }

    fn writeOf(row: TapRow, arena: std.mem.Allocator, seq: usize, which: tap.Which) ![]const u8 {
        const by_recorder = "{\"outside\":\"recorder\"}";
        const by_tap = which.json();
        const by_engine = "{\"engine_event\":1}";
        const source: []const u8, const kind: []const u8, const fields: []const u8 = switch (row) {
            .state => |s| .{ by_engine, "computer_state", try std.fmt.allocPrint(arena, "\"computer_id\":1,\"state\":\"{s}\"", .{s}) },
            .ask => |k| .{ by_engine, "operation_started", try std.fmt.allocPrint(arena, "\"op\":1,\"computer_id\":1,\"operation_kind\":\"{s}\"", .{k}) },
            .open => |o| .{ by_recorder, "mark", try std.fmt.allocPrint(arena, "\"mark\":\"count_open\",\"count\":{{\"id\":{d},\"source\":{s}}},\"process\":{s},\"source_version\":{d}", .{ o.count, by_tap, o.process, o.version }) },
            .end => |count| .{ by_recorder, "mark", try std.fmt.allocPrint(arena, "\"mark\":\"count_end\",\"count\":{{\"id\":{d},\"n\":9}}", .{count}) },
            .file => |f| .{ by_tap, kindOfRow(which), try std.fmt.allocPrint(arena, "\"count\":{{\"id\":{d},\"n\":9}},\"op\":\"create\",\"path\":\"{c}\"{s}", .{ f.count, f.name, if (f.since) |c| try std.fmt.allocPrint(arena, ",\"since\":{d}", .{c}) else "" }) },
            .moment => |m| .{ by_tap, "control", try std.fmt.allocPrint(arena, "\"count\":{{\"id\":{d},\"n\":9}},\"control\":\"checkpoint_moment\",\"since\":{d}{s}{s}", .{ m.count, m.since, if (m.late) ",\"late\":true" else "", if (m.unread) ",\"unread\":true" else "" }) },
            .gap => |g| .{ by_recorder, "gap", if (g.missing) |n|
                try std.fmt.allocPrint(arena, "\"count\":{{\"id\":{d}}},\"first\":2,\"missing\":{d}", .{ g.count, n })
            else
                try std.fmt.allocPrint(arena, "\"count\":{{\"id\":{d}}},\"after\":1,\"missing\":null,\"cause\":\"source_died\"", .{g.count}) },
            .taken => |t| .{ by_engine, "computer_checkpoint", try std.fmt.allocPrint(arena, "\"checkpoint\":{d},\"parent\":{?d},\"taken\":true", .{ t.id, t.parent }) },
            .back => |id| .{ by_engine, "computer_checkpoint", try std.fmt.allocPrint(arena, "\"checkpoint\":{d},\"taken\":false", .{id}) },
        };
        const inside = std.mem.startsWith(u8, source, "{\"inside\"");
        const v: u8, const is: []const u8 = if (inside) .{ 2, "report" } else .{ 1, "fact" };
        return std.fmt.allocPrint(arena, "{{\"v\":{d},\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{s},\"is\":\"{s}\",\"kind\":\"{s}\",{s}}}\n", .{ v, seq, source, is, kind, fields });
    }

    fn kindOfRow(which: tap.Which) []const u8 {
        return switch (which) {
            .boundary => "host_reached",
            .disk_tap => "file_change",
            .kernel_ring => "process",
            .program_account => "program_account",
        };
    }
};

const TapCase = struct {
    what: []const u8,
    rows: []const TapRow,
    /// What the receipt of each checkpoint says: its files, `-` for a gap a line says, `!` for one
    /// no line does, `?` while lines may still come.
    want: []const []const u8,
};

const create = "create_checkpoint";
const restore = "restore_checkpoint";

const tap_cases = [_]TapCase{
    .{ .what = "lines after the checkpoint's own, from before its moment and from after it", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } }, .{ .file = .{ .name = 'a', .since = 0 } },
        .{ .moment = .{ .since = 1 } },          .{ .file = .{ .name = 'b', .since = 1 } },  .{ .ask = create },
        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a", "b?" } },
    .{ .what = "an ordinary power-off and a start, with a checkpoint of the stopped computer in between: its gap is of that one alone", .rows = &.{
        .{ .state = "running" },                      .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                           .{ .moment = .{ .since = 1 } },             .{ .taken = .{ .id = 1, .parent = null } },
        .{ .file = .{ .name = 'a', .since = 1 } },    .{ .gap = .{ .missing = null } },           .{ .state = "stopped" },
        .{ .ask = create },                           .{ .taken = .{ .id = 2, .parent = 1 } },    .{ .state = "starting" },
        .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 2 } }, .{ .file = .{ .count = 2, .name = 'b', .since = 2 } },
        .{ .ask = create },                           .{ .moment = .{ .count = 2, .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 2 } },
    }, .want = &.{ "", "a-", "b" } },
    .{ .what = "a restore of a stopped computer: what its helper lost is of the save alone", .rows = &.{
        .{ .state = "running" },                      .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                           .{ .moment = .{ .since = 1 } },             .{ .taken = .{ .id = 1, .parent = null } },
        .{ .file = .{ .name = 'a', .since = 1 } },    .{ .gap = .{ .missing = null } },           .{ .state = "stopped" },
        .{ .state = "restoring" },                    .{ .ask = restore },                        .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .state = "stopped" },                      .{ .back = 1 },                             .{ .state = "starting" },
        .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 2 } }, .{ .file = .{ .count = 2, .name = 'b', .since = 2 } },
        .{ .ask = create },                           .{ .moment = .{ .count = 2, .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "", "a-", "b" } },
    .{ .what = "a restore of a running computer: what it wrote after the save was put away, and the new helper writes before the engine says it went back", .rows = &.{
        .{ .state = "running" },                               .{ .open = .{ .count = 1 } },                 .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                                    .{ .moment = .{ .since = 1 } },               .{ .taken = .{ .id = 1, .parent = null } },
        .{ .file = .{ .name = 'a', .since = 1 } },             .{ .state = "restoring" },                    .{ .ask = restore },
        .{ .moment = .{ .since = 2 } },                        .{ .taken = .{ .id = 2, .parent = 1 } },      .{ .file = .{ .name = 'x', .since = 2 } },
        .{ .gap = .{ .missing = null } },                      .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 2 } },
        .{ .file = .{ .count = 2, .name = 'b', .since = 2 } }, .{ .state = "running" },                      .{ .back = 1 },
        .{ .ask = create },                                    .{ .moment = .{ .count = 2, .since = 3 } },   .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "", "a", "b" } },
    .{ .what = "a count that ended with its helper alive: each later checkpoint says so until it is heard again", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },            .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                      .{ .moment = .{ .since = 1 } },          .{ .taken = .{ .id = 1, .parent = null } },
        .{ .gap = .{ .missing = null } },        .{ .ask = create },                      .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .ask = create },                      .{ .taken = .{ .id = 3, .parent = 2 } }, .{ .ask = create },
        .{ .taken = .{ .id = 4, .parent = 3 } },
    }, .want = &.{ "", "?-", "?-", "?-" } },
    .{ .what = "the same, heard again: what was lost is of the first alone, and the file comes", .rows = &.{
        .{ .state = "running" },                    .{ .open = .{ .count = 1 } },                          .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                         .{ .moment = .{ .since = 1 } },                        .{ .taken = .{ .id = 1, .parent = null } },
        .{ .gap = .{ .missing = null } },           .{ .ask = create },                                    .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .ask = create },                         .{ .taken = .{ .id = 3, .parent = 2 } },               .{ .ask = create },
        .{ .taken = .{ .id = 4, .parent = 3 } },    .{ .open = .{ .count = 2 } },                          .{ .moment = .{ .count = 2, .since = 2 } },
        .{ .moment = .{ .count = 2, .since = 3 } }, .{ .file = .{ .count = 2, .name = 'a', .since = 3 } }, .{ .moment = .{ .count = 2, .since = 4 } },
    }, .want = &.{ "", "-", "", "a" } },
    .{ .what = "the same, and then the computer stopped without it: a gap in each", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },          .{ .gap = .{ .missing = null } },
        .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } }, .{ .ask = create },                      .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .state = "stopped" },                 .{ .ask = create },                         .{ .taken = .{ .id = 3, .parent = 2 } }, .{ .ask = create },
        .{ .taken = .{ .id = 4, .parent = 3 } },
    }, .want = &.{ "-", "-", "-", "" } },
    .{ .what = "the Mac lost power: the computer is known stopped, its count is still open, and nothing is on its way", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } },             .{ .file = .{ .name = 'a', .since = 0 } },
        .{ .state = "stopped" },                 .{ .ask = create },           .{ .taken = .{ .id = 1, .parent = null } }, .{ .ask = create },
        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a!", "" } },
    .{ .what = "the same once the next helper's hello ends that count: its line says it", .rows = &.{
        .{ .state = "running" },                    .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } },             .{ .file = .{ .name = 'a', .since = 0 } },
        .{ .state = "stopped" },                    .{ .ask = create },           .{ .taken = .{ .id = 1, .parent = null } }, .{ .ask = create },
        .{ .taken = .{ .id = 2, .parent = 1 } },    .{ .state = "starting" },     .{ .gap = .{ .missing = null } },           .{ .open = .{ .count = 2, .process = "8" } },
        .{ .moment = .{ .count = 2, .since = 2 } },
    }, .want = &.{ "a-", "" } },
    .{ .what = "the computer known stopped before the last of what its helper sent is read, its count's end among it: nothing is missing", .rows = &.{
        .{ .state = "running" }, .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } }, .{ .file = .{ .name = 'a', .since = 0 } },
        .{ .state = "stopped" }, .{ .end = 1 },                .{ .ask = create },             .{ .taken = .{ .id = 1, .parent = null } },
    }, .want = &.{"a"} },
    .{ .what = "the computer known stopped before anything of its helper is read, its hello among it: no checkpoint waits for more", .rows = &.{
        .{ .state = "running" },                   .{ .state = "stopped" },                 .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } },
        .{ .file = .{ .name = 'a', .since = 0 } }, .{ .gap = .{ .missing = null } },        .{ .ask = create },           .{ .taken = .{ .id = 1, .parent = null } },
        .{ .ask = create },                        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a!-", "" } },
    .{ .what = "a checkpoint of a helper not heard yet", .rows = &.{
        .{ .state = "running" }, .{ .ask = create }, .{ .taken = .{ .id = 1, .parent = null } },
    }, .want = &.{"?"} },
    .{ .what = "the same, heard after: each file is under its own checkpoint", .rows = &.{
        .{ .state = "running" },        .{ .ask = create },                        .{ .taken = .{ .id = 1, .parent = null } }, .{ .open = .{ .count = 1 } },
        .{ .moment = .{ .since = 0 } }, .{ .file = .{ .name = 'a', .since = 0 } }, .{ .moment = .{ .since = 1 } },             .{ .file = .{ .name = 'b', .since = 1 } },
        .{ .ask = create },             .{ .moment = .{ .since = 2 } },            .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a", "b" } },
    .{ .what = "the same, gone unheard, and the next helper", .rows = &.{
        .{ .state = "running" },        .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } }, .{ .state = "stopped" },
        .{ .state = "starting" },       .{ .open = .{ .count = 1 } },            .{ .moment = .{ .since = 1 } },             .{ .file = .{ .name = 'b', .since = 1 } },
        .{ .ask = create },             .{ .moment = .{ .since = 2 } },          .{ .taken = .{ .id = 2, .parent = 1 } },    .{ .ask = create },
        .{ .moment = .{ .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 2 } },
    }, .want = &.{ "!", "b!", "" } },
    .{ .what = "a restore of a running computer whose new helper is not heard yet: only what comes after it may still come", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },     .{ .moment = .{ .since = 0 } },
        .{ .ask = create },                      .{ .moment = .{ .since = 1 } },   .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },               .{ .ask = restore },              .{ .moment = .{ .since = 2 } },
        .{ .taken = .{ .id = 2, .parent = 1 } }, .{ .gap = .{ .missing = null } }, .{ .state = "running" },
        .{ .back = 1 },                          .{ .ask = create },               .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "", "", "?" } },
    .{ .what = "the same, and the helper from before was never heard either: the new one's first mark says so", .rows = &.{
        .{ .state = "running" },                      .{ .ask = create },                        .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },                    .{ .ask = restore },                       .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1, .process = "8" } }, .{ .state = "running" },                   .{ .back = 1 },
        .{ .moment = .{ .since = 2 } },               .{ .file = .{ .name = 'b', .since = 2 } }, .{ .ask = create },
        .{ .moment = .{ .since = 3 } },               .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "!", "!", "b" } },
    .{ .what = "the helper from before heard only after the save, its lines read after the computer went back", .rows = &.{
        .{ .state = "running" },                      .{ .ask = create },                         .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },                    .{ .ask = restore },                        .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } },                 .{ .state = "running" },                    .{ .back = 1 },
        .{ .moment = .{ .since = 0 } },               .{ .file = .{ .name = 'a', .since = 0 } },  .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 2 } }, .{ .file = .{ .count = 2, .name = 'b', .since = 2 } },
        .{ .ask = create },                           .{ .moment = .{ .count = 2, .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "a-", "-", "b" } },
    .{ .what = "the same, the computer known stopped before that was read, and the new helper never heard: it is a gap too", .rows = &.{
        .{ .state = "running" },      .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },    .{ .ask = restore },                     .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } }, .{ .state = "stopped" },                 .{ .back = 1 },
        .{ .ask = create },           .{ .taken = .{ .id = 3, .parent = 1 } }, .{ .moment = .{ .since = 0 } },
    }, .want = &.{ "!", "!", "!" } },
    .{ .what = "the helper from before heard only after the save, and the new one before anything the first had said is read: its lines may still come", .rows = &.{
        .{ .state = "running" },                      .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },                    .{ .ask = restore },                     .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } },                 .{ .state = "running" },                 .{ .back = 1 },
        .{ .ask = create },                           .{ .taken = .{ .id = 3, .parent = 1 } }, .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2, .process = "8" } },
    }, .want = &.{ "-", "-", "?" } },
    .{ .what = "the same, once they have", .rows = &.{
        .{ .state = "running" },                      .{ .ask = create },                         .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },                    .{ .ask = restore },                        .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } },                 .{ .state = "running" },                    .{ .back = 1 },
        .{ .ask = create },                           .{ .taken = .{ .id = 3, .parent = 1 } },    .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 2 } }, .{ .file = .{ .count = 2, .name = 'b', .since = 2 } },
        .{ .moment = .{ .count = 2, .since = 3 } },
    }, .want = &.{ "-", "-", "b" } },
    .{ .what = "both helpers heard before the engine says it went back, and gone with nothing read: each gap is of its own checkpoint", .rows = &.{
        .{ .state = "running" },      .{ .ask = create },               .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },    .{ .ask = restore },              .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } }, .{ .gap = .{ .missing = null } }, .{ .open = .{ .count = 2, .process = "8" } },
        .{ .state = "running" },      .{ .back = 1 },                   .{ .end = 2 },
        .{ .state = "stopped" },      .{ .ask = create },               .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "-", "-", "" } },
    .{ .what = "a gap after the mark of a checkpoint, both read before the engine's line that asks for it: it is of the next one", .rows = &.{
        .{ .state = "running" },        .{ .open = .{ .count = 1 } },            .{ .moment = .{ .since = 0 } },             .{ .moment = .{ .since = 1 } },
        .{ .gap = .{ .missing = 2 } },  .{ .ask = create },                      .{ .taken = .{ .id = 1, .parent = null } }, .{ .ask = create },
        .{ .moment = .{ .since = 2 } }, .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "", "-" } },
    .{ .what = "the helper from before never heard, and the new one's first mark read before the engine says it went back: that one is heard", .rows = &.{
        .{ .state = "running" },      .{ .ask = create },                        .{ .taken = .{ .id = 1, .parent = null } },
        .{ .state = "restoring" },    .{ .ask = restore },                       .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 2 } },            .{ .state = "running" },
        .{ .back = 1 },               .{ .file = .{ .name = 'b', .since = 2 } }, .{ .end = 1 },
        .{ .state = "stopped" },      .{ .ask = create },                        .{ .taken = .{ .id = 3, .parent = 1 } },
    }, .want = &.{ "!", "!", "b" } },
    .{ .what = "a gap up to a mark put in at the moment is of the span before it alone; one up to a mark that came late is of both", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } }, .{ .ask = create },                      .{ .gap = .{ .missing = 3 } },
        .{ .moment = .{ .since = 1 } },          .{ .taken = .{ .id = 1, .parent = null } }, .{ .ask = create },             .{ .gap = .{ .missing = 3 } },           .{ .moment = .{ .since = 2, .late = true } },
        .{ .taken = .{ .id = 2, .parent = 1 } }, .{ .ask = create },                         .{ .moment = .{ .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 2 } },
    }, .want = &.{ "-", "-", "-" } },
    .{ .what = "a helper that died as a checkpoint was being taken may have made the moment first: both say so", .rows = &.{
        .{ .state = "running" },                    .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },          .{ .ask = create },                           .{ .gap = .{ .missing = null } },
        .{ .taken = .{ .id = 1, .parent = null } }, .{ .state = "stopped" },                    .{ .state = "starting" },                .{ .open = .{ .count = 2, .process = "8" } }, .{ .moment = .{ .count = 2, .since = 1 } },
        .{ .ask = create },                         .{ .moment = .{ .count = 2, .since = 2 } }, .{ .taken = .{ .id = 2, .parent = 1 } }, .{ .ask = create },                           .{ .moment = .{ .count = 2, .since = 3 } },
        .{ .taken = .{ .id = 3, .parent = 2 } },
    }, .want = &.{ "-", "-", "" } },
    .{ .what = "lines the record held and did not acknowledge come again in a new count: they are of no other checkpoint", .rows = &.{
        .{ .state = "running" },                    .{ .open = .{ .count = 1 } },                          .{ .moment = .{ .since = 0 } },             .{ .ask = create },
        .{ .file = .{ .name = 'a', .since = 0 } },  .{ .moment = .{ .since = 1 } },                        .{ .taken = .{ .id = 1, .parent = null } }, .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2 } },               .{ .file = .{ .count = 2, .name = 'a', .since = 0 } }, .{ .moment = .{ .count = 2, .since = 1 } }, .{ .ask = create },
        .{ .moment = .{ .count = 2, .since = 2 } }, .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a", "-" } },
    .{ .what = "a line from before a mark that said some may still come, in the next count: it is of the checkpoint it names", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } },                                 .{ .moment = .{ .since = 0 } },             .{ .gap = .{ .missing = 1 } },
        .{ .ask = create },                      .{ .moment = .{ .since = 1, .late = true, .unread = true } }, .{ .taken = .{ .id = 1, .parent = null } }, .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2 } },            .{ .file = .{ .count = 2, .name = 'a', .since = 0 } },        .{ .ask = create },                         .{ .moment = .{ .count = 2, .since = 2 } },
        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "a-", "-" } },
    .{ .what = "the same, the lines before that mark and the mark come again: those are of no checkpoint", .rows = &.{
        .{ .state = "running" },                                      .{ .open = .{ .count = 1 } },                          .{ .moment = .{ .since = 0 } },
        .{ .file = .{ .name = 'a', .since = 0 } },                    .{ .gap = .{ .missing = 1 } },                         .{ .ask = create },
        .{ .moment = .{ .since = 1, .late = true, .unread = true } }, .{ .taken = .{ .id = 1, .parent = null } },            .{ .gap = .{ .missing = null } },
        .{ .open = .{ .count = 2 } },                                 .{ .file = .{ .count = 2, .name = 'a', .since = 0 } }, .{ .moment = .{ .count = 2, .since = 1, .late = true, .unread = true } },
        .{ .file = .{ .count = 2, .name = 'b', .since = 0 } },        .{ .ask = create },                                    .{ .moment = .{ .count = 2, .since = 2 } },
        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "ab-", "-" } },
    .{ .what = "a line that came after such a mark and before the next one, again in a new count: it is of no other checkpoint", .rows = &.{
        .{ .state = "running" },                                      .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },            .{ .gap = .{ .missing = 1 } },                         .{ .ask = create },
        .{ .moment = .{ .since = 1, .late = true, .unread = true } }, .{ .taken = .{ .id = 1, .parent = null } }, .{ .file = .{ .name = 'a', .since = 0 } }, .{ .ask = create },                                    .{ .moment = .{ .since = 2 } },
        .{ .taken = .{ .id = 2, .parent = 1 } },                      .{ .gap = .{ .missing = null } },           .{ .open = .{ .count = 2 } },              .{ .file = .{ .count = 2, .name = 'a', .since = 0 } }, .{ .ask = create },
        .{ .moment = .{ .count = 2, .since = 3 } },                   .{ .taken = .{ .id = 3, .parent = 2 } },
    }, .want = &.{ "a-", "", "-" } },
    .{ .what = "a count lost and taken up again before the next checkpoint is asked for: what it lost is of that one alone", .rows = &.{
        .{ .state = "running" },                               .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } },                        .{ .ask = create },                      .{ .moment = .{ .since = 1 } },             .{ .taken = .{ .id = 1, .parent = null } },
        .{ .gap = .{ .missing = null } },                      .{ .open = .{ .count = 2 } }, .{ .file = .{ .count = 2, .name = 'a', .since = 1 } }, .{ .ask = create },                      .{ .moment = .{ .count = 2, .since = 2 } }, .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .file = .{ .count = 2, .name = 'b', .since = 2 } }, .{ .ask = create },           .{ .moment = .{ .count = 2, .since = 3 } },            .{ .taken = .{ .id = 3, .parent = 2 } }, .{ .ask = create },                         .{ .moment = .{ .count = 2, .since = 4 } },
        .{ .taken = .{ .id = 4, .parent = 3 } },
    }, .want = &.{ "", "a-", "b", "" } },
    .{ .what = "the same, the checkpoint asked for before the count was lost: its moment may have come first, and both say so", .rows = &.{
        .{ .state = "running" }, .{ .open = .{ .count = 1 } },               .{ .moment = .{ .since = 0 } },          .{ .ask = create },                         .{ .moment = .{ .since = 1 } },             .{ .taken = .{ .id = 1, .parent = null } },
        .{ .ask = create },      .{ .gap = .{ .missing = null } },           .{ .open = .{ .count = 2 } },            .{ .moment = .{ .count = 2, .since = 2 } }, .{ .taken = .{ .id = 2, .parent = 1 } },    .{ .file = .{ .count = 2, .name = 'b', .since = 2 } },
        .{ .ask = create },      .{ .moment = .{ .count = 2, .since = 3 } }, .{ .taken = .{ .id = 3, .parent = 2 } }, .{ .ask = create },                         .{ .moment = .{ .count = 2, .since = 4 } }, .{ .taken = .{ .id = 4, .parent = 3 } },
    }, .want = &.{ "", "-", "b-", "" } },
    .{ .what = "a count lost before the mark of a checkpoint taken was read, and that mark read once the next one is asked for: both may miss a file", .rows = &.{
        .{ .state = "running" },                 .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } }, .{ .ask = create },                         .{ .taken = .{ .id = 1, .parent = null } },
        .{ .gap = .{ .missing = null } },        .{ .open = .{ .count = 2 } }, .{ .ask = create },             .{ .moment = .{ .count = 2, .since = 1 } }, .{ .moment = .{ .count = 2, .since = 2 } },
        .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "-", "-" } },
    .{ .what = "a helper from before its lines named checkpoints: by their places, as they always were", .rows = &.{
        .{ .state = "running" },                      .{ .open = .{ .count = 1, .version = 1 } }, .{ .ask = create }, .{ .taken = .{ .id = 1, .parent = null } },
        .{ .file = .{ .name = 'a', .since = null } }, .{ .gap = .{ .missing = 2 } },              .{ .ask = create }, .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "", "a-" } },
    .{ .what = "a helper updated between two checkpoints", .rows = &.{
        .{ .state = "running" },                                         .{ .open = .{ .count = 1, .version = 1 } }, .{ .ask = create },                                    .{ .taken = .{ .id = 1, .parent = null } },
        .{ .file = .{ .name = 'a', .since = null } },                    .{ .end = 1 },                              .{ .state = "stopped" },                               .{ .state = "starting" },
        .{ .open = .{ .count = 2, .process = "18446744073709551615" } }, .{ .moment = .{ .count = 2, .since = 1 } }, .{ .file = .{ .count = 2, .name = 'b', .since = 1 } }, .{ .ask = create },
        .{ .moment = .{ .count = 2, .since = 2 } },                      .{ .taken = .{ .id = 2, .parent = 1 } },
    }, .want = &.{ "", "ab" } },
};

/// What the receipt from `from`, or from its parent, to `id` says of `rows`, as `TapCase.want`, when
/// they are of the source `which`.
fn tapSays(arena: std.mem.Allocator, which: tap.Which, rows: []const TapRow, from: ?u64, id: u64) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |row, seq| try text.appendSlice(arena, try row.writeOf(arena, seq, which));
    const lines = try parseLines(arena, text.items);
    const r = try receiptAlongOf(arena, "c1", lines, try causalMarks(arena, lines), from, id, true);
    var said: std.ArrayList(u8) = .empty;
    for (r.lines) |*l| if (strField(l.object, "path")) |path| try said.appendSlice(arena, path);
    const own = r.unsaid.of.get(which);
    if (own.lost) try said.append(arena, '!');
    if (own.waits) try said.append(arena, '?');
    for (r.lines) |*l| if (std.mem.eql(u8, l.kind, "gap")) try said.append(arena, '-');
    // Its own line is the last.
    try std.testing.expectEqual(id, intField(r.lines[r.lines.len - 1].object, "checkpoint").?);
    // The exports say what no line does, and only then.
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expectEqual(own.waits, saysOf(md, "still on their way to the record", which));
    try std.testing.expectEqual(own.lost, saysOf(md, "stopped before every line was in the record", which));
    const jsonl = try render(arena, &r, .jsonl, false, false);
    switch (which) {
        inline else => |w| {
            try std.testing.expectEqual(own.waits, std.mem.indexOf(u8, jsonl, comptime waitsText(w)) != null);
            try std.testing.expectEqual(own.lost, std.mem.indexOf(u8, jsonl, comptime lostText(w)) != null);
        },
    }
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "checkpoint_moment") == null);
    return said.items;
}

/// Whether the paragraph of `md` that holds `words` names what `which` lacks.
fn saysOf(md: []const u8, words: []const u8, which: tap.Which) bool {
    const at = std.mem.indexOf(u8, md, words) orelse return false;
    const end = std.mem.indexOfScalarPos(u8, md, at, '\n') orelse md.len;
    return std.mem.indexOf(u8, md[at..end], which.lacks()) != null;
}

test "a checkpoint's receipt holds what each source said of its span wherever its lines are, and says a gap wherever one may be" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var failed: usize = 0;
    for (std.enums.values(tap.Which)) |which| for (tap_cases) |case| for (case.want, 1..) |want, id| {
        _ = arena_state.reset(.retain_capacity);
        const got = try tapSays(arena_state.allocator(), which, case.rows, null, id);
        if (std.mem.eql(u8, want, got)) continue;
        std.debug.print("{t}: {s}\n  checkpoint {d} says \"{s}\", wanted \"{s}\"\n", .{ which, case.what, id, got, want });
        failed += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "a receipt over several checkpoints has each line once, and a gap that may be of two of them is told by the first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (tap_cases) |case| {
        if (!std.mem.startsWith(u8, case.what, "a gap up to a mark put in at the moment")) continue;
        try std.testing.expectEqualStrings("-", try tapSays(arena_state.allocator(), .disk_tap, case.rows, null, 2));
        try std.testing.expectEqualStrings("-", try tapSays(arena_state.allocator(), .disk_tap, case.rows, null, 3));
        // From 1 to 3: checkpoints 2 and 3, and the one gap both may miss.
        try std.testing.expectEqualStrings("-", try tapSays(arena_state.allocator(), .disk_tap, case.rows, 1, 3));
        return;
    }
    return error.TestUnexpectedResult;
}

test "a file named after a checkpoint is in the receipt of the next one and in no other, in whatever order the lines came" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(6);
    const random = prng.random();
    for (0..200) |round| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        // Checkpoints 1 to 4 in their order, one count, and its lines anywhere among them.
        var rows: std.ArrayList(TapRow) = .empty;
        try rows.appendSlice(arena, &.{ .{ .state = "running" }, .{ .open = .{ .count = 1 } } });
        for (1..5) |id| try rows.appendSlice(arena, &.{ .{ .ask = create }, .{ .taken = .{ .id = id, .parent = if (id == 1) null else id - 1 } } });
        for (0..4) |since| {
            try rows.insert(arena, random.intRangeAtMost(usize, 2, rows.items.len), .{ .moment = .{ .since = since } });
            try rows.insert(arena, random.intRangeAtMost(usize, 2, rows.items.len), .{ .file = .{ .name = @intCast('a' + since), .since = since } });
        }
        for (1..5) |id| {
            const said = try tapSays(arena, .boundary, rows.items, null, id);
            errdefer std.debug.print("round {d}, checkpoint {d}\n", .{ round, id });
            try std.testing.expectEqual(@as(u8, @intCast('a' + id - 1)), if (said.len > 0) said[0] else 0);
            for (said[1..]) |c| try std.testing.expect(!std.ascii.isLower(c));
        }
    }
}

test "gaps past number keep a bounded room: an old checkpoint still says that files may be missing, and reads no other's lines for it" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = struct {
        fn take(t: *tap.Taps, a: std.mem.Allocator, seq: usize, row: TapRow) !Line {
            const lines = try parseLines(a, try row.write(a, seq));
            try t.take(std.testing.allocator, &lines[0]);
            return lines[0];
        }
    };
    var taps: tap.Taps = .init(true);
    defer taps.deinit(gpa);
    const disk = taps.of.getPtr(.disk_tap);
    var seq: usize = 0;
    for ([_]TapRow{ .{ .state = "running" }, .{ .open = .{ .count = 1 } }, .{ .moment = .{ .since = 0 } } }) |row| {
        seq += 1;
        _ = try T.take(&taps, arena, seq, row);
    }
    // One flood: as many gaps as the guest likes, in one span.
    for (0..5000) |_| {
        seq += 1;
        _ = try T.take(&taps, arena, seq, .{ .gap = .{ .missing = 1 } });
    }
    try std.testing.expectEqual(@as(usize, 1), disk.gaps.items.len);
    // Then a checkpoint and a gap, more times than gaps are kept.
    const rounds = 3000;
    var gap_lines: std.ArrayList(Line) = .empty;
    for (1..rounds + 1) |id| {
        const rows = [_]TapRow{ .{ .ask = create }, .{ .moment = .{ .since = id } }, .{ .taken = .{ .id = id, .parent = if (id == 1) null else id - 1 } }, .{ .gap = .{ .missing = 1 } } };
        for (rows) |row| {
            seq += 1;
            const l = try T.take(&taps, arena, seq, row);
            if (std.mem.eql(u8, l.kind, "gap")) try gap_lines.append(arena, l);
        }
        try std.testing.expect(disk.gaps.items.len <= tap.Tap.gaps_max);
    }
    for (2..rounds + 1) |id| {
        const s = taps.stretchOf(id).?;
        // A gap kept is told by its line; those let go say that files may be missing, by no line,
        // and no line of theirs is read, in their own checkpoint or in another.
        const kept = id - 1 > rounds - tap.Tap.gaps_max;
        try std.testing.expectEqual(kept, taps.holds(&gap_lines.items[id - 2], &s, null).?);
        try std.testing.expectEqual(!kept, taps.said(&s).of.get(.disk_tap).lost);
        const read = taps.window(&s, null) orelse .{ 0, 0 };
        try std.testing.expectEqual(@as(u64, if (kept) 1 else 0), read[1] - read[0]);
    }
    // A gap of another source between two of the tap's is not the tap's; one of a helper whose lines
    // name no checkpoint is, and is cut by its place.
    _ = try T.take(&taps, arena, seq + 1, .{ .open = .{ .count = 2, .process = "8", .version = 1 } });
    for ([_]u64{ 9, 2 }, [_]bool{ false, true }) |count, is_tap| {
        const other = try parseLines(arena, try (TapRow{ .gap = .{ .count = count, .missing = 1 } }).write(arena, 100));
        try std.testing.expectEqual(is_tap, taps.saysFilesMissing(&other[0]));
        try std.testing.expectEqual(null, taps.holds(&other[0], &taps.stretchOf(1).?, null));
    }
}

test "a receipt of an ordinary span has the lines it had before the disk tap's lines named checkpoints, and no mark of a moment" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = [_]TapRow{
        .{ .state = "running" },                      .{ .open = .{ .count = 1, .version = 1 } }, .{ .file = .{ .name = 'a', .since = null } },
        .{ .ask = create },                           .{ .taken = .{ .id = 1, .parent = null } }, .{ .file = .{ .name = 'b', .since = null } },
        .{ .file = .{ .name = 'c', .since = null } }, .{ .ask = create },                         .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .file = .{ .name = 'd', .since = null } },
    };
    const now = [_]TapRow{
        .{ .state = "running" },                   .{ .open = .{ .count = 1 } },   .{ .moment = .{ .since = 0 } },             .{ .file = .{ .name = 'a', .since = 0 } },
        .{ .ask = create },                        .{ .moment = .{ .since = 1 } }, .{ .taken = .{ .id = 1, .parent = null } }, .{ .file = .{ .name = 'b', .since = 1 } },
        .{ .file = .{ .name = 'c', .since = 1 } }, .{ .ask = create },             .{ .moment = .{ .since = 2 } },             .{ .taken = .{ .id = 2, .parent = 1 } },
        .{ .file = .{ .name = 'd', .since = 2 } },
    };
    for (1..3) |id| {
        var lists: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for ([_][]const TapRow{ &before, &now }, &lists) |rows, *list| {
            var text: std.ArrayList(u8) = .empty;
            for (rows, 1..) |row, seq| try text.appendSlice(arena, try row.write(arena, seq));
            const lines = try parseLines(arena, text.items);
            const r = try receiptAlongOf(arena, "c1", lines, try causalMarks(arena, lines), null, id, true);
            for (r.lines) |*l| try list.print(arena, "{s} {s}\n", .{ l.kind, strField(l.object, "path") orelse "" });
        }
        try std.testing.expectEqualStrings(lists[0].items, lists[1].items);
    }
}

test "a source whose lines name no checkpoint is cut by its number beside one whose lines do, and nothing is waited for of a source an older helper lacks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Row = struct { source: []const u8, kind: []const u8, fields: []const u8 };
    const by_recorder = "{\"outside\":\"recorder\"}";
    const by_engine = "{\"engine_event\":1}";
    const boundary = tap.Which.boundary.json();
    const disk = tap.Which.disk_tap.json();
    // Of two hosts between checkpoints, the second was said after the first's moment, before its
    // line; so was the second file, whose line comes before both.
    const opens = [_]Row{
        .{ .source = by_engine, .kind = "computer_state", .fields = "\"computer_id\":1,\"state\":\"running\"" },
        .{ .source = by_recorder, .kind = "mark", .fields = "\"mark\":\"count_open\",\"count\":{\"id\":1,\"source\":{\"outside\":\"boundary\"}},\"process\":7,\"source_version\":1" },
        .{ .source = by_recorder, .kind = "mark", .fields = "\"mark\":\"count_open\",\"count\":{\"id\":2,\"source\":{\"outside\":\"disk_tap\"}},\"process\":7,\"source_version\":2" },
        .{ .source = disk, .kind = "control", .fields = "\"count\":{\"id\":2,\"n\":1},\"control\":\"checkpoint_moment\",\"since\":0" },
    };
    const rest = [_]Row{
        .{ .source = boundary, .kind = "host_reached", .fields = "\"count\":{\"id\":1,\"n\":1},\"host\":\"a.example\"" },
        .{ .source = disk, .kind = "file_change", .fields = "\"count\":{\"id\":2,\"n\":3},\"op\":\"create\",\"path\":\"y\",\"since\":1" },
        .{ .source = boundary, .kind = "host_reached", .fields = "\"count\":{\"id\":1,\"n\":2},\"host\":\"b.example\"" },
        .{ .source = by_engine, .kind = "computer_checkpoint", .fields = "\"checkpoint\":1,\"parent\":null,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":1},{\"count\":2,\"last\":3}]" },
        .{ .source = disk, .kind = "file_change", .fields = "\"count\":{\"id\":2,\"n\":4},\"op\":\"create\",\"path\":\"x\",\"since\":0" },
        .{ .source = disk, .kind = "control", .fields = "\"count\":{\"id\":2,\"n\":5},\"control\":\"checkpoint_moment\",\"since\":2" },
        .{ .source = by_engine, .kind = "computer_checkpoint", .fields = "\"checkpoint\":2,\"parent\":1,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":2},{\"count\":2,\"last\":5}]" },
    };
    for ([_][]const u8{ "ax", "yb" }, 1..) |want, id| {
        var text: std.ArrayList(u8) = .empty;
        for (opens ++ rest, 1..) |row, seq| try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{s},\"is\":\"fact\",\"kind\":\"{s}\",{s}}}\n", .{ seq, row.source, row.kind, row.fields });
        const lines = try parseLines(arena, text.items);
        const r = try receiptAlongOf(arena, "c1", lines, try causalMarks(arena, lines), null, id, true);
        var got: std.ArrayList(u8) = .empty;
        for (r.lines) |*l| if (strField(l.object, "host") orelse strField(l.object, "path")) |name| try got.append(arena, name[0]);
        try std.testing.expectEqualStrings(want, got.items);
        var buf: [unsaid_max][]const u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), unsaidTexts(&r.unsaid, &buf).len);
    }
}

test "a helper whose disk tap alone names checkpoints is waited for until its disk tap is heard, whichever of its sources is first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first source heard names none, and the checkpoint comes before the next one's hello.
    const rows = [_]TapRow{ .{ .state = "running" }, .{ .open = .{ .count = 1, .version = 1 } }, .{ .ask = create }, .{ .taken = .{ .id = 1, .parent = null } } };
    for (std.enums.values(tap.Which)) |first| {
        var text: std.ArrayList(u8) = .empty;
        for (rows, 1..) |row, seq| try text.appendSlice(arena, try row.writeOf(arena, seq, first));
        const lines = try parseLines(arena, text.items);
        const r = try receiptAlongOf(arena, "c1", lines, try causalMarks(arena, lines), null, 1, true);
        for (std.enums.values(tap.Which)) |w| {
            errdefer std.debug.print("{t} heard first, {t}\n", .{ first, w });
            try std.testing.expectEqual(w == .disk_tap and first != .disk_tap, r.unsaid.of.get(w).waits);
        }
    }
}

test "a count that closes between two checkpoints loses no line between their receipts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Line 3, the boundary's second, is after checkpoint 2's moment and before its line; the
    // count then ends, and checkpoint 3 names no cutoff of it.
    const rows = [_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1,\"parent\":null,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":0}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"a.example\",\"count\":{\"id\":1,\"n\":1}" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"b.example\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2,\"parent\":1,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":1}]" },
        .{ .kind = "mark", .fields = ",\"mark\":\"count_end\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3,\"parent\":2,\"taken\":true" },
    };
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", "fact", r.kind, r.fields));
    const lines = try parseLines(arena, text.items);
    const all = try causalMarks(arena, lines);
    const hosts = struct {
        fn of(a: std.mem.Allocator, r: *const Receipt) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (r.lines) |*l| if (strField(l.object, "host")) |h| try out.appendSlice(a, h[0..1]);
            return out.items;
        }
    };
    try std.testing.expectEqualStrings("a", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, null, 2)));
    try std.testing.expectEqualStrings("b", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, null, 3)));
    try std.testing.expectEqualStrings("ab", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, 1, 3)));
}

/// The one line of `text`, read.
fn oneLine(arena: std.mem.Allocator, text: []const u8) !*const Line {
    const lines = try parseLines(arena, text);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    return &lines[0];
}

/// A line of kind `kind` saying `is`, from `source`.
fn sourcedLine(arena: std.mem.Allocator, seq: u64, source: []const u8, is: []const u8, kind: []const u8) error{OutOfMemory}![]const u8 {
    const extra = if (std.mem.eql(u8, kind, "computer_checkpoint")) ",\"checkpoint\":1" else "";
    return std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{s},\"is\":\"{s}\",\"kind\":\"{s}\"{s}}}\n", .{ seq, source, is, kind, extra });
}

test "B9: receipt export places gap, disk_gap, and silence in gaps section" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "gap", "disk_gap", "silence" }) |kind| {
        try std.testing.expectEqual(Section.gaps, sectionOf(try oneLine(arena, try sourcedLine(arena, 1, "{\"outside\":\"recorder\"}", "fact", kind))));
        try std.testing.expectEqual(Section.reports, sectionOf(try oneLine(arena, try sourcedLine(arena, 1, "{\"inside\":\"probe\"}", "report", kind))));
    }
}

test "a log the kernel wrote back at its start is no gap of a receipt, and every other reason is one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "written_back", "journal", "taken_back", "paused_by_fault", "written", "" }, 0..) |reason, i| {
        const fields = try std.fmt.allocPrint(arena, ",\"reason\":\"{s}\",\"block\":0,\"commit\":7,\"ino\":0", .{reason});
        const said = try testLine(arena, 1, "2026-11-28T10:01:00.000000000Z", "fact", "disk_gap", fields);
        try std.testing.expectEqual(@as(Section, if (i == 0) .engine else .gaps), sectionOf(try oneLine(arena, said)));
        const reported = try testLine(arena, 1, "2026-11-28T10:01:00.000000000Z", "report", "disk_gap", fields);
        try std.testing.expectEqual(Section.reports, sectionOf(try oneLine(arena, reported)));
    }
}

/// The reference of where a line goes in a receipt: what is shown as a report is a report, a gap
/// is a gap, and only what is shown as a fact is one of the receipt's facts.
const SectionModel = struct {
    fn expect(l: *const Line, got: Section) !void {
        const k = api.StoredKind.of(l.kind);
        switch (k.shown(!l.is_fact, fromEngine(l))) {
            .report => try std.testing.expectEqual(Section.reports, got),
            .gap => try std.testing.expectEqual(Section.gaps, got),
            .fact => {
                const want: Section = switch (k) {
                    .model_call => .model_calls,
                    .tool_call => .tool_calls,
                    .file_change => .file_diffs,
                    .host_reached => .hosts,
                    else => if (boundaryKind(k)) .boundary else .engine,
                };
                try std.testing.expectEqual(want, got);
            },
        }
        // What is not the engine's never reads as a change the engine made by an event's name,
        // and what the boundary saw is never one of them either.
        if (k == .event and !fromEngine(l)) try std.testing.expect(got != .engine);
        if (boundaryKind(k)) try std.testing.expect(got != .engine);
    }

    /// The kinds the boundary writes of the computer's traffic, named one by one.
    fn boundaryKind(k: api.StoredKind) bool {
        const names = [_][]const u8{
            "first_seen_host",  "lookup",           "handshake_failed", "request_refused",       "foreign_credential", "secret_swapped",
            "placeholder_seen", "request",          "reply_refused",    "request_body_not_read", "reply_cut",          "secret_removed",
            "reply",            "reply_rewritten",  "websocket",        "network",               "held",               "hold_ended",
            "yes_spent",        "host_reconnected", "service",          "service_call",          "header_set",         "header_removed",
            "yes_not_kept",     "host_not_reached", "request_cut",      "service_reconnected",
        };
        for (names) |n| if (std.mem.eql(u8, @tagName(k), n)) return true;
        return false;
    }
};

fn checkSectionsAgainstModel(section: *const fn (*const Line) Section, seed: u64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    // Every `StoredKind` tag name, real engine event names, and unknown names.
    const stored_names = comptime blk: {
        const vals = std.enums.values(api.StoredKind);
        var names: [vals.len][]const u8 = undefined;
        for (vals, 0..) |v, idx| names[idx] = @tagName(v);
        break :blk names;
    };
    const extra_names = [_][]const u8{
        "computer_state", "computer_added", "computer_checkpoint", "future_gap", "agent_summary",
    };
    const kinds = stored_names ++ extra_names;
    const sources = [_][]const u8{
        "{\"engine_event\":3}",
        "{\"engine_event\":3,\"history\":\"0123456789abcdef0123456789abcdef\"}",
        "{\"engine_event\":3,\"history\":\"00\"}",
        "{\"engine_event\":3,\"history\":\"0123456789ABCDEF0123456789abcdef\"}",
        "{\"engine_event\":3,\"outside\":\"boundary\"}",
        "{\"engine_event\":3.0}",
        "{\"engine_event\":3e0}",
        "{\"engine_event\":-0}",
        "{\"engine_event\":-0.0}",
        "{\"engine_event\":null}",
        "{\"engine_event\":\"3\"}",
        "{\"outside\":\"boundary\"}",
        "{\"outside\":\"recorder\"}",
        "{\"outside\":\"disk_tap\"}",
        "{\"inside\":\"probe\"}",
    };
    // Deterministic sweep: every kind (all 24 boundary kinds included) x every source x fact/report.
    var seq: usize = 1;
    for (kinds) |kind| {
        for (sources) |src| {
            for ([_][]const u8{ "fact", "report" }) |is| {
                const text = try sourcedLine(arena, seq, src, is, kind);
                const l = try oneLine(arena, text);
                try SectionModel.expect(l, section(l));
                seq += 1;
            }
        }
    }
    for (0..2000) |_| {
        const text = try sourcedLine(arena, seq, sources[r.uintLessThan(usize, sources.len)], if (r.boolean()) "fact" else "report", kinds[r.uintLessThan(usize, kinds.len)]);
        const l = try oneLine(arena, text);
        try SectionModel.expect(l, section(l));
        seq += 1;
    }
}

test "every line goes in a receipt where the command and the app show it, whatever its kind and source" {
    try checkSectionsAgainstModel(&sectionOf, 0x5ec7_10f);
}

test "planted: a receipt that sorts a line by its kind alone is caught" {
    const Planted = struct {
        fn section(l: *const Line) Section {
            if (!l.is_fact) return .reports;
            return switch (api.StoredKind.of(l.kind)) {
                .model_call => .model_calls,
                .tool_call => .tool_calls,
                .file_change => .file_diffs,
                .host_reached => .hosts,
                .gap, .disk_gap, .silence => .gaps,
                .first_seen_host, .lookup, .handshake_failed, .request_refused, .foreign_credential, .secret_swapped => .boundary,
                .placeholder_seen, .request, .reply_refused, .request_body_not_read, .reply_cut, .secret_removed => .boundary,
                .reply, .reply_rewritten, .websocket, .network => .boundary,
                .held, .hold_ended, .yes_spent, .yes_not_kept, .host_reconnected, .host_not_reached, .request_cut => .boundary,
                .service, .service_call, .header_set, .header_removed, .service_reconnected => .boundary,
                .control, .event, .mark, .caller, .keychain_store, .log_written_back, .report, .other => .engine,
            };
        }
    };
    try std.testing.expectError(error.TestExpectedEqual, checkSectionsAgainstModel(&Planted.section, 0x5ec7_10f));
}

test "a kind no reader knows, or an event's name from outside the engine, is never a change made by Ravine" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"recorder"},"is":"fact","kind":"future_gap","said":"unknown-kind"}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:01:01.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"computer_state","said":"boundary-state"}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:01:02.000000000Z","computer":"c1","source":{"engine_event":null},"is":"fact","kind":"computer_state","said":"null-event"}
        \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:01:03.000000000Z","computer":"c1","source":{"engine_event":5},"is":"fact","kind":"computer_state","computer_id":1,"state":"running"}
        \\{"v":1,"seq":6,"prev":"00","time":"2026-11-28T10:01:04.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"request_refused","said":"boundary-refused"}
        \\{"v":1,"seq":7,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2}
        \\
    ;
    const lines = try parseLines(arena, text);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 2);
    const jl = try render(arena, &r, .jsonl, false, false);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, jl[0..std.mem.indexOfScalar(u8, jl, '\n').?], .{});
    const facts = parsed.object.get("facts").?.object;
    var engine_seqs: std.ArrayList(i64) = .empty;
    for (facts.get("engine").?.array.items) |v| try engine_seqs.append(arena, v.object.get("seq").?.integer);
    // The engine's own event and the checkpoint the receipt ends at.
    try std.testing.expectEqualSlices(i64, &.{ 5, 7 }, engine_seqs.items);
    // The boundary's own kind is what the boundary saw, never a change made by Ravine.
    var boundary_seqs: std.ArrayList(i64) = .empty;
    for (facts.get("boundary").?.array.items) |v| try boundary_seqs.append(arena, v.object.get("seq").?.integer);
    try std.testing.expectEqualSlices(i64, &.{6}, boundary_seqs.items);
    var report_seqs: std.ArrayList(i64) = .empty;
    for (parsed.object.get("reports").?.array.items) |v| try report_seqs.append(arena, v.object.get("seq").?.integer);
    try std.testing.expectEqualSlices(i64, &.{ 2, 3, 4 }, report_seqs.items);
    try std.testing.expectEqual(@as(usize, 0), facts.get("gaps").?.array.items.len);

    const md = try render(arena, &r, .markdown, false, false);
    const boundary = std.mem.indexOf(u8, md, "### Boundary").?;
    const changes = std.mem.indexOf(u8, md, "### Changes made by Ravine").?;
    const reports = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    try std.testing.expect(boundary < changes);
    for ([_][]const u8{ "unknown-kind", "boundary-state", "null-event" }) |said| {
        try std.testing.expect(std.mem.indexOf(u8, md[0..reports], said) == null);
        try std.testing.expect(std.mem.indexOfPos(u8, md, reports, said) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, md[boundary..changes], "boundary-refused") != null);
    try std.testing.expect(std.mem.indexOf(u8, md[changes..], "boundary-refused") == null);
}

test "a checkpoint's or a computer's line from outside the engine takes no checkpoint, goes back to none, and is shown as a report" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Lines 2 to 6 name the engine's kinds from sources that are not the engine's: a source of
    // the boundary, a history the engine does not write, a key beside the event's number.
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3,"history":"0123456789abcdef0123456789abcdef"},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":9,"parent":1,"taken":true}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:01:01.000000000Z","computer":"c1","source":{"engine_event":4,"history":"00"},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":9,"taken":false}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:01:02.000000000Z","computer":"c1","source":{"engine_event":5,"outside":"boundary"},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":8,"parent":1,"taken":true}
        \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:01:03.000000000Z","computer":"c1","source":{"outside":"recorder"},"is":"fact","kind":"computer_checkpoint"}
        \\{"v":1,"seq":6,"prev":"00","time":"2026-11-28T10:01:04.000000000Z","computer":"c1","source":{"engine_event":6,"history":"0123456789ABCDEF0123456789abcdef"},"is":"fact","kind":"computer_added","computer_id":1,"name":"spoofed"}
        \\{"v":1,"seq":7,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9,"history":"0123456789abcdef0123456789abcdef"},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2,"parent":1,"taken":true}
        \\
    ;
    // A spoofed checkpoint's line that names no checkpoint is not damage: it is no checkpoint.
    const lines = try parseLines(arena, text);
    const all = try marks(arena, lines);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqual(@as(u64, 1), all[0].checkpoint);
    try std.testing.expectEqual(@as(u64, 2), all[1].checkpoint);
    const causal = try causalMarks(arena, lines);
    try std.testing.expectEqual(@as(usize, 2), causal.len);
    // Checkpoint 2 was taken after 1, with no going back between them: its receipt holds every
    // line after 1.
    try std.testing.expectEqual(@as(?usize, null), causal[1].restored_at);
    try std.testing.expectEqual(@as(?u64, 1), causal[1].parent);
    const r = try receiptAlong(arena, "c1", lines, causal, null, 2);
    try std.testing.expectEqual(@as(usize, 6), r.lines.len);
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "went back to") == null);
    const reports = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    for ([_][]const u8{ "\"checkpoint\":9", "\"parent\":9", "\"checkpoint\":8", "spoofed" }) |said| {
        std.testing.expect(std.mem.indexOf(u8, md[0..reports], said) == null) catch |err| {
            std.debug.print("before the reports: {s}\n{s}\n", .{ said, md });
            return err;
        };
        try std.testing.expect(std.mem.indexOfPos(u8, md, reports, said) != null);
    }
    // The engine's own line that says the computer went back is shown so.
    const back = try parseLines(arena,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":3,"taken":false}
        \\
    );
    var aw: std.Io.Writer.Allocating = .init(arena);
    var scratch_buf: std.Io.Writer.Allocating = .init(arena);
    try writeFactMd(&aw.writer, &scratch_buf, &back[0]);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "went back to `#1` from `#3`") != null);
}

test "a line written to Markdown from its text reads as the one written from its fields" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.mem.concat(arena, u8, &.{
        try testLine(arena, 1, "2026-11-28T10:00:01.000000000Z", "fact", "tool_call", ""),
        try testLine(arena, 2, "2026-11-28T10:00:02.000000000Z", "fact", "tool_call", ",\"count\":{\"id\":2,\"n\":7}"),
        try testLine(arena, 3, "2026-11-28T10:00:03.000000000Z", "report", "agent`s", ",\"count\":{\"id\":2,\"n\":8},\"text\":\"a <b> `c`\",\"exit\":-1"),
    });
    for (try parseLines(arena, text)) |*l| {
        var scratch_buf: std.Io.Writer.Allocating = .init(arena);
        var from_text: std.Io.Writer.Allocating = .init(arena);
        var from_fields: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expect(try writeFactMdRaw(&from_text.writer, &scratch_buf, l.raw));
        try writeFactMd(&from_fields.writer, &scratch_buf, l);
        try std.testing.expectEqualStrings(from_fields.written(), from_text.written());
    }
}

test "B5: parseLines rejects engine computer_checkpoint with checkpoint 0" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const zero_cp =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","checkpoint":0,"taken":true}
        \\
    ;
    try std.testing.expectError(error.Damaged, parseLines(arena_state.allocator(), zero_cp));
}

test "the bytes sent to a host are under its own name: one that was escaped is not the text that spells it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",";
    const lines = try parseLines(arena, head ++ "\"host\":\"a\\\\xff\",\"bytes_out\":1,\"bytes_in\":2}\n" ++
        head ++ "\"host\":[97,255],\"bytes_out\":10,\"bytes_in\":20}\n" ++
        head ++ "\"host\":\"a\\\\xff\",\"host_escaped\":true,\"bytes_out\":100,\"bytes_in\":200}\n");
    const r: Receipt = .{
        .id = 2,
        .computer = "main",
        .from_checkpoint = 1,
        .to_checkpoint = 2,
        .from_time = null,
        .to_time = "2026-11-28T10:00:00.000000000Z",
        .from_time_ns = null,
        .to_time_ns = 0,
        .lines = lines,
    };
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "| `a\\xff` | 1 | 2 |\n| `a\\xff` (escaped) | 110 | 220 |\n") != null);
    const jsonl = try render(arena, &r, .jsonl, false, false);
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "{\"host\":\"a\\\\xff\",\"bytes_out\":1,\"bytes_in\":2},{\"host\":\"a\\\\xff\",\"host_escaped\":true,\"bytes_out\":110,\"bytes_in\":220}") != null);
}

test "the bytes a host was sent are counted whatever its name: by its bytes when they are not text, and under no name when it has none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a.example","bytes_out":1,"bytes_in":2}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":[97,255],"bytes_out":3,"bytes_in":4}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","bytes_out":5,"bytes_in":6}
        \\
    ;
    var acc: HostAcc = .{};
    for (try parseLines(arena, text)) |*l| try acc.addLine(arena, l);
    const got = try acc.toSlice(arena, null);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    for ([_]HostTotal{
        .{ .host = "a.example", .bytes_out = 1, .bytes_in = 2 },
        .{ .host = "a\\xff", .escaped = true, .bytes_out = 3, .bytes_in = 4 },
        .{ .host = "", .bytes_out = 5, .bytes_in = 6 },
    }, got) |want, have| try std.testing.expectEqualDeep(want, have);

    // The bytes of a name are searched for a secret's value as its text is, however long the
    // list, and numbers that are no text are not.
    const Holds = struct {
        fn find(want: []const u8, in: []const u8) bool {
            return std.mem.indexOf(u8, in, want) != null;
        }
    };
    const secret = "s3cret";
    for ([_]usize{ 0, 3, (32 << 10) - 3, (64 << 10) - 3, 100_000 }) |before| {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"disk_tap\"},\"is\":\"fact\",\"kind\":\"file_change\",\"path\":[");
        for (0..before) |_| try line.appendSlice(arena, "47,");
        for (secret) |b| try line.print(arena, "{d},", .{b});
        const at = line.items.len;
        try line.appendSlice(arena, "255]}");
        try std.testing.expect(anyString(try parseLines(arena, line.items), @as([]const u8, secret), Holds.find));
        line.shrinkRetainingCapacity(at);
        try line.appendSlice(arena, "256]}");
        try std.testing.expect(!anyString(try parseLines(arena, line.items), @as([]const u8, secret), Holds.find));
    }
}

test "a connection Ravine refused is told as refused, with its address and why, and is no host reached" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",";
    const lines = try parseLines(arena, head ++ "\"id\":1,\"host\":\"evil.example\",\"address\":\"203.0.113.9:443\",\"way\":\"refused\",\"why\":\"denied-by-rule\",\"ech\":false,\"rule\":\"no-evil\",\"rule_version\":3,\"denied\":true}\n" ++
        head ++ "\"id\":2,\"host\":\"\",\"address\":\"192.168.1.10:22\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\",\"ech\":false,\"denied\":true}\n" ++
        head ++ "\"id\":3,\"host\":\"\",\"address\":\"203.0.113.7:123\",\"way\":\"refused\",\"why\":\"udp-refused\",\"ech\":false,\"denied\":true}\n" ++
        head ++ "\"id\":4,\"host\":\"api.example.com\",\"address\":\"198.51.100.4:443\",\"way\":\"ended\",\"ech\":false,\"inside\":\"TLSv1.3\",\"outside\":\"TLSv1.3\"}\n");
    const r: Receipt = .{ .id = 2, .computer = "main", .from_checkpoint = 1, .to_checkpoint = 2, .from_time = null, .to_time = "2026-11-28T10:00:00.000000000Z", .from_time_ns = null, .to_time_ns = 0, .lines = lines };
    const md = try render(arena, &r, .markdown, false, false);
    const jsonl = try render(arena, &r, .jsonl, false, false);
    for ([_][]const u8{ md, jsonl }) |out| for ([_][]const u8{ "evil.example", "203.0.113.9:443", "denied-by-rule", "192.168.1.10:22", "destination-is-a-private-address", "203.0.113.7:123", "udp-refused", "api.example.com" }) |said| {
        try std.testing.expect(std.mem.indexOf(u8, out, said) != null);
    };
    // The hosts reached are those that were.
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "\"hosts\":[{\"host\":\"api.example.com\",\"bytes_out\":0,\"bytes_in\":0}]") != null);
}

test "a connection nobody refused is no refusal and no host reached: the host did not answer, or the program left first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { why: []const u8, outcome: Outcome };
    for ([_]Case{
        .{ .why = "host-out-of-reach", .outcome = .failed },
        .{ .why = "no-default-route", .outcome = .failed },
        .{ .why = "default-route-is-a-tunnel", .outcome = .failed },
        .{ .why = "name-not-found", .outcome = .failed },
        .{ .why = "closed-before-hello", .outcome = .failed },
        .{ .why = "no-hello-in-time", .outcome = .failed },
        // Its program left after your yes, while its host was reached.
        .{ .why = "program-left", .outcome = .failed },
        .{ .why = "denied-by-rule", .outcome = .refused },
        .{ .why = "outbound-denied", .outcome = .refused },
        .{ .why = "destination-is-a-private-address", .outcome = .refused },
        // One this build does not know is what the line says of itself.
        .{ .why = "a-reason-of-a-later-helper", .outcome = .refused },
    }) |case| {
        const head = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"id\":1,\"host\":\"db.example.com\",\"address\":\"203.0.113.9:443\",\"ech\":false,";
        const lines = try parseLines(arena, try std.mem.concat(arena, u8, &.{ head, "\"way\":\"refused\",\"why\":\"", case.why, "\",\"denied\":true}\n", head, "\"way\":\"passed\",\"bytes_out\":10,\"bytes_in\":20}\n" }));
        try std.testing.expectEqual(case.outcome, connectionOutcome(&lines[0]));
        try std.testing.expectEqual(Outcome.reached, connectionOutcome(&lines[1]));
        // The host's bytes are those of the connection that reached it, and the other is told with why.
        for ([_][]const Line{ lines, lines[0..1] }, [_][]const u8{ "\"hosts\":[{\"host\":\"db.example.com\",\"bytes_out\":10,\"bytes_in\":20}]", "\"hosts\":[]" }) |of, hosts| {
            const r: Receipt = .{ .id = 2, .computer = "main", .from_checkpoint = 1, .to_checkpoint = 2, .from_time = null, .to_time = "2026-11-28T10:00:00.000000000Z", .from_time_ns = null, .to_time_ns = 0, .lines = of };
            const jsonl = try render(arena, &r, .jsonl, false, false);
            try std.testing.expect(std.mem.indexOf(u8, jsonl, hosts) != null);
            try std.testing.expect(std.mem.indexOf(u8, jsonl, case.why) != null);
        }
    }
}

test "Markdown summarizes high-volume kernel_ring reports by exact counts while keeping other reports verbatim and JSONL lossless" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"inside":"kernel_ring"},"is":"report","kind":"file","op":"write","pid":10}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:01.000000000Z","computer":"c1","source":{"inside":"kernel_ring"},"is":"report","kind":"file","op":"write","pid":10}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:00:02.000000000Z","computer":"c1","source":{"inside":"kernel_ring"},"is":"report","kind":"process","op":"exec","pid":11}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:00:03.000000000Z","computer":"c1","source":{"inside":"probe"},"is":"report","kind":"report","text":"custom-probe-note"}
        \\{"v":1,"seq":5,"prev":"00","time":"2026-11-28T10:00:04.000000000Z","computer":"c1","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true}
        \\
    ;
    const lines = try parseLines(arena, text);
    const r: Receipt = .{ .id = 1, .computer = "main", .from_checkpoint = null, .to_checkpoint = 1, .from_time = null, .to_time = "2026-11-28T10:00:04.000000000Z", .from_time_ns = null, .to_time_ns = 0, .lines = lines };
    const md = try render(arena, &r, .markdown, false, false);
    const reports_at = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    const reports = md[reports_at..];
    try std.testing.expect(std.mem.indexOf(u8, reports, "custom-probe-note") != null);
    try std.testing.expect(std.mem.indexOf(u8, reports, "`kernel_ring` 3 reports (`file`: 2, `process`: 1; `write`: 2, `exec`: 1; export with `--include-record`, JSONL, or bundle for every line)") != null);
    // Individual kernel_ring JSON lines do not flood summary Markdown.
    try std.testing.expect(std.mem.indexOf(u8, reports, "\"pid\":10") == null);
    // Full export (Markdown with include_record, and JSONL) keeps every single line verbatim and adjusts the hint.
    const full_md = try render(arena, &r, .markdown, true, true);
    try std.testing.expect(std.mem.indexOf(u8, full_md, "every line is in the Record section below)") != null);
    try std.testing.expect(std.mem.indexOf(u8, full_md, "export with `--include-record`") == null);
    try std.testing.expect(std.mem.indexOf(u8, full_md, "\"pid\":10") != null);
    const jsonl = try render(arena, &r, .jsonl, true, true);
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "\"pid\":10") != null);
    try std.testing.expect(std.mem.indexOf(u8, jsonl, "\"pid\":11") != null);
}

test "a checkpoint's line names its parent, and one that does not falls back" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const lines = try parseLines(arena.allocator(),
        \\{"v":1,"seq":1,"prev":"","time":"2026-01-01T00:00:00.000000000Z","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":1,"parent":null,"taken":true,"label":null}
        \\{"v":1,"seq":2,"prev":"","time":"2026-01-01T00:00:01.000000000Z","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":3,"parent":1,"taken":true,"label":null}
        \\{"v":1,"seq":3,"prev":"","time":"2026-01-01T00:00:02.000000000Z","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":4,"taken":true,"label":null}
        \\
    );
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqual(IdField.none, try idField(&lines[0], "parent"));
    try std.testing.expectEqual(IdField{ .id = 1 }, try idField(&lines[1], "parent"));
    try std.testing.expectEqual(IdField.absent, try idField(&lines[2], "parent"));
}

test "a parent that is there and does not read is damage, never a line written before parents" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bad = [_][]const u8{ "0", "-1", "\"x\"", "\"1\"", "true", "false", "1.5", "{}", "[1]" };
    for (bad) |value| {
        const text = try std.fmt.allocPrint(arena.allocator(),
            \\{{"v":1,"seq":1,"prev":"","time":"2026-01-01T00:00:00.000000000Z","source":{{"engine_event":1}},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":2,"parent":{s},"taken":true,"label":null}}
            \\
        , .{value});
        const lines = try parseLines(arena.allocator(), text);
        try std.testing.expectEqual(@as(usize, 1), lines.len);
        std.testing.expectError(error.Damaged, idField(&lines[0], "parent")) catch |err| {
            std.debug.print("parent {s}\n", .{value});
            return err;
        };
    }
}

test "intField, idField, causalMarks, and parseLines accept u64 values >= 2^63" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const big1: u64 = 9223372036854775808; // 2^63
    const big2: u64 = 18446744073709551615; // 2^64 - 1
    const text =
        \\{"v":1,"seq":9223372036854775808,"prev":"00","time":"2026-01-01T00:00:00.000000000Z","source":{"engine_event":9223372036854775808},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":9223372036854775808,"parent":null,"taken":true,"label":null}
        \\{"v":1,"seq":18446744073709551615,"prev":"00","time":"2026-01-01T00:00:01.000000000Z","source":{"engine_event":18446744073709551615},"is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":18446744073709551615,"parent":9223372036854775808,"taken":true,"label":null}
        \\
    ;
    const lines = try parseLines(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqual(big1, lines[0].seq);
    try std.testing.expectEqual(big2, lines[1].seq);
    try std.testing.expectEqual(@as(?u64, big1), intField(lines[0].object, "checkpoint"));
    try std.testing.expectEqual(IdField{ .id = big1 }, try idField(&lines[1], "parent"));
    const causals = try causalMarks(arena.allocator(), lines);
    try std.testing.expectEqual(@as(usize, 2), causals.len);
    try std.testing.expectEqual(@as(?u64, big1), causals[1].parent);
}

test "MEDIUM-3: non-kernel_ring report embedding kernel_ring marker stays visible and does not forge summary counts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"inside":"cli_report"},"is":"report","kind":"note","text":"must-stay-visible","x":{"source":{"inside":"kernel_ring"},"is":"report","kind":"process","op":"ptrace"}}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:01.000000000Z","computer":"c1","source":{"inside":"kernel_ring"},"is":"report","kind":"process","nested":{"op":"ptrace"},"op":"exec","pid":12}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:00:02.000000000Z","computer":"c1","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1,"parent":null,"taken":true}
        \\
    ;
    const lines = try parseLines(arena, text);
    const r: Receipt = .{ .id = 1, .computer = "main", .from_checkpoint = null, .to_checkpoint = 1, .from_time = null, .to_time = "2026-11-28T10:00:02.000000000Z", .from_time_ns = null, .to_time_ns = 0, .lines = lines };
    const md = try render(arena, &r, .markdown, false, false);
    const reports_at = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    const reports = md[reports_at..];
    try std.testing.expect(std.mem.indexOf(u8, reports, "must-stay-visible") != null);
    try std.testing.expect(std.mem.indexOf(u8, reports, "`kernel_ring` 1 report (`process`: 1; `exec`: 1; export with `--include-record`, JSONL, or bundle for every line)") != null);
}

test "LOW-5: Tap.fact caps spans cleanly without unbounded growth" {
    const gpa = std.testing.allocator;
    var taps: tap.Taps = .init(true);
    defer taps.deinit(gpa);
    const total: usize = tap.Tap.spans_max + 256;
    for (0..total) |i| {
        const since: u64 = @intCast(total - i);
        try taps.fact(gpa, @intCast(i + 1), .{ .which = .disk_tap, .since = since });
    }
    const disk = taps.of.getPtrConst(.disk_tap);
    try std.testing.expectEqual(tap.Tap.spans_max, disk.spans.items.len);
    try std.testing.expect(disk.spans_cut);
    // Overflowed lines (seq spans_max+1 .. total) remain covered by Tap.window (fail-closed).
    const stretch: tap.Stretch = .{ .id = 10, .seq = total + 1, .before = 0, .restored = false };
    const win = taps.window(&stretch, null).?;
    try std.testing.expect(win[0] <= tap.Tap.spans_max);
    try std.testing.expectEqual(@as(u64, total), win[1]);
}
