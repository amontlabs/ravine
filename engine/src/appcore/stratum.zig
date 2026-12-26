//! What the aperture shows: of a computer at work, the last minutes of its record, with a few of its lines
//! as particles; of a receipt, how its lines share out between the kinds.

const std = @import("std");
const io = @import("io");
const receipts = @import("receipts");
const grain = @import("grain.zig");
const record_log = @import("record_log.zig");

const printable = io.printable;
const Kind = grain.Kind;
const Entry = record_log.Entry;
const RecordLog = record_log.RecordLog;

/// A line counts for five minutes, and a computer that does nothing for two is idle.
pub const window_ns = 300 * std.time.ns_per_s;
pub const idle_ns = 120 * std.time.ns_per_s;
/// Quantization step for `next_change_ns`: dense bursts crossing the 5-minute cutoff expire
/// together once per second instead of firing one wakeup per line.
pub const change_step_ns = std.time.ns_per_s;
/// The most particles shown.
pub const slots_max = 12;
/// How many of the last lines a gap stays recent among, however old it is.
const recent_lines = 40;
/// The kinds the aperture shows, which come first in `Kind`.
const kinds = @backingInt(Kind.unreadable) + 1;
/// No time comes when what is shown changes by itself.
pub const never = std.math.maxInt(i64);

/// `RavineStratumCounts`.
pub const Counts = extern struct {
    /// The lines of each kind.
    of_kind: [kinds]u32 = @splat(0),
    total: u64 = 0,
    /// Those no particle stands for.
    overflow: u64 = 0,
    /// When the counts are others with no line come.
    next_change_ns: i64 = never,
    is_idle: bool = false,
    has_gap: bool = false,
    reserved: [6]u8 = @splat(0),

    fn count(c: *Counts, kind: Kind) *u32 {
        return &c.of_kind[@backingInt(kind)];
    }
};

/// `RavineApertureParticle`.
pub const Particle = extern struct {
    /// The line it stands for: its number, or that of the line before one that names none.
    seq: u64,
    computer: u64,
    /// Where it is, on axes from -1 to 1.
    u: f64,
    v: f64,
    kind: u32,
    summary_len: u32,
    summary: [184]u8,

    fn of(e: *const Entry, computer: u64) Particle {
        const kind = e.kind();
        // One that names no number stands apart from the line it follows.
        const key = @as(u32, @truncate(e.at.seq)) +% @as(u32, @truncate(e.at.sub));
        const u, const v = place(kind, hashed(key *% 7 +% 13), hashed(key *% 13 +% 5));
        var out: Particle = .{ .seq = e.at.seq, .computer = computer, .u = u, .v = v, .kind = @backingInt(kind), .summary_len = 0, .summary = @splat(0) };
        const text = (switch (kind) {
            .unreadable => std.fmt.bufPrint(&out.summary, "{s}", .{title(kind)}),
            .model, .tool, .file, .host, .denied, .report, .gap, .control, .other => if (e.name().len > 0)
                std.fmt.bufPrint(&out.summary, "{s}" ++ separator ++ "{s}", .{ title(kind), e.name() })
            else
                std.fmt.bufPrint(&out.summary, "{s}" ++ separator ++ "#{d}", .{ title(kind), e.at.seq }),
        }) catch |err| switch (err) {
            // `name_max` leaves room for the longest title.
            error.NoSpaceLeft => unreachable,
        };
        out.summary_len = @intCast(text.len);
        return out;
    }
};

/// `RavineReceiptSlot`: a particle of a receipt, which stands for a share of its kind and for no one line.
pub const Slot = extern struct { u: f32, v: f32, kind: u32, reserved: u32 = 0 };

const separator = " \u{b7} ";

fn title(kind: Kind) []const u8 {
    return switch (kind) {
        .model => "Model",
        .tool => "Tool",
        .file => "File",
        .host => "Host reached",
        .denied => "Host refused",
        .report => "Unverified report",
        .gap => "Gap in the record",
        .unreadable => "A line this app cannot read",
        .control, .other => "",
    };
}

/// The most characters of a name, and the most bytes of it once escaped.
const name_chars_max = 120;
pub const name_max = @typeInfo(@FieldType(Particle, "summary")).array.len - "Host refused".len - separator.len;

/// What a particle of the line `l` names beside its kind, in `buf`: the start of it, shown as a row shows
/// it. Empty for a kind that names nothing.
pub fn nameOf(buf: *[name_max]u8, kind: Kind, l: *const receipts.Line) []const u8 {
    const field = switch (kind) {
        .model => "model",
        .tool => "tool",
        .file => "path",
        .host, .denied => "host",
        .report, .gap, .unreadable, .control, .other => return "",
    };
    const more = "\u{2026}";
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - more.len]);
    var it: printable.Iterator = .{ .bytes = receipts.strField(l.object, field) orelse return "" };
    var chars: usize = 0;
    while (true) : (chars += 1) {
        const at = it.at;
        const written = w.end;
        if (it.next() == null) return w.buffered();
        if (chars < name_chars_max) if (printable.writeEscaped(&w, it.bytes[at..it.at])) |_| continue else |err| switch (err) {
            error.WriteFailed => w.end = written,
        };
        @memcpy(buf[w.end..][0..more.len], more);
        return buf[0 .. w.end + more.len];
    }
}

/// Where a particle of `kind` is, `x` and `y` from 0 to 1 within the kind's own place.
fn place(kind: Kind, x: f64, y: f64) struct { f64, f64 } {
    return switch (kind) {
        .model => .{ -0.62 + x * 0.92, -0.5 + (y - 0.5) * 0.14 },
        .tool => .{ -0.76 + x, 0.02 + (y - 0.5) * 0.14 },
        .file => .{ -0.6 + x * 1.02, 0.54 + (y - 0.5) * 0.1 },
        .host => .{ 0.62 + (x - 0.5) * 0.08, (y - 0.5) * 0.62 },
        .denied => .{ 0.34 + (x - 0.5) * 0.1, (y - 0.5) * 0.5 },
        .report => .{ -0.74 + x * 0.7, -0.22 + (y - 0.5) * 0.1 },
        .gap => .{ -0.52 + x * 0.4, 0.29 },
        .unreadable => .{ 0.02 + x * 0.2, 0.29 },
        .control, .other => .{ 0, 0 },
    };
}

/// A number from 0 to 1 made of `key`, the one the design's workbench makes: JavaScript multiplies as an
/// `f64` before it cuts to 32 bits.
fn hashed(key: u32) f64 {
    const mixed = mix(mix(key));
    return @as(f64, @floatFromInt((mixed >> 16) ^ mixed)) / 4_294_967_296;
}

fn mix(value: u32) u32 {
    const signed: i32 = @bitCast((value >> 16) ^ value);
    const product: i64 = @intFromFloat(@as(f64, @floatFromInt(signed)) * 0x45d9f3b);
    return @truncate(@as(u64, @bitCast(product)));
}

/// How many particles a kind that must be seen keeps for its own; null for one that takes what is left.
fn reservedFor(kind: Kind) ?u32 {
    return switch (kind) {
        .denied => 2,
        .gap, .unreadable => 1,
        .model, .tool, .file, .host, .report, .control, .other => null,
    };
}

/// The first moment at which `window` has passed since `time_ns`: a line at its very end is still in it.
/// Null past the last there is.
fn endOf(time_ns: i64, window: i64) ?i64 {
    return std.math.add(i64, time_ns, window + 1) catch |err| switch (err) {
        error.Overflow => null,
    };
}

/// Rounds `at` up to the next `change_step_ns` boundary, preserving `never` and avoiding overflow.
fn coalesceChange(at: i64) i64 {
    if (at == never) return never;
    const rem = @mod(at, change_step_ns);
    if (rem == 0) return at;
    return std.math.add(i64, at, change_step_ns - rem) catch |err| switch (err) {
        error.Overflow => never,
    };
}

/// What the aperture shows of `log`, the record of `computer`, at `now_ns`: its counts, and in `out` its
/// particles, how many it answers. `unplaced_ns`: when the lines were read, if none held says when it was.
pub fn live(log: *const RecordLog, computer: u64, now_ns: i64, unplaced_ns: ?i64, counts: *Counts, out: *[slots_max]Particle) usize {
    const entries = log.entries.list.items;
    counts.* = .{};
    var reserved: usize = 0;
    var others: [slots_max]struct { entry: *const Entry, in_window: bool } = undefined;
    var others_len: usize = 0;
    var last_active: ?i64 = null;
    const first_ns = log.firstNs() orelse unplaced_ns;
    var before = entries.len;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = &entries[i];
        const kind = e.kind();
        if (before > i + 1) before = i + 1;
        if (before > 0 and entries[before - 1].line == null) before = log.readBefore(before);
        const time_ns = if (before > 0) entries[before - 1].line.?.row.time_ns else first_ns;
        const end = if (time_ns) |t| endOf(t, window_ns) else null;
        // A clock can step back, so a line read before may be out of the window and this one in it.
        const in_window = time_ns != null and if (end) |at| now_ns < at else true;
        if (in_window) counts.next_change_ns = @min(counts.next_change_ns, end orelse never);
        const is_control = switch (kind) {
            .control => true,
            .model, .tool, .file, .host, .denied, .report, .gap, .unreadable, .other => false,
        };
        if (time_ns) |t| if (is_control or kind.stratum() != null) {
            last_active = @max(last_active orelse t, t);
        };
        const newer = entries.len - i - 1;
        const is_gap = switch (kind) {
            .gap => true,
            .model, .tool, .file, .host, .denied, .report, .unreadable, .control, .other => false,
        };
        if (is_gap and (in_window or newer < recent_lines)) counts.has_gap = true;
        if (@backingInt(kind) < kinds) {
            const count = counts.count(kind);
            if (in_window) count.* += 1;
            if (reservedFor(kind)) |most| {
                if (in_window and count.* <= most) {
                    out[reserved] = .of(e, computer);
                    reserved += 1;
                }
            } else if (others_len < slots_max) {
                others[others_len] = .{ .entry = e, .in_window = in_window };
                others_len += 1;
            }
        }
        // No line further back is in the window or has a particle left, and no gap there is recent.
        if (log.timestamps_monotonic and time_ns != null and !in_window and others_len == slots_max and
            (counts.has_gap or newer + 1 >= recent_lines)) break;
    }

    var shown: usize = reserved;
    const rest = others[0..@min(others_len, slots_max - reserved)];
    for (rest, out[reserved..][0..rest.len]) |other, *particle| {
        particle.* = .of(other.entry, computer);
        shown += @intFromBool(other.in_window);
    }
    for (counts.of_kind) |count| counts.total += count;
    counts.overflow = counts.total - shown;
    if (last_active) |t| {
        const idle_at = endOf(t, idle_ns);
        counts.is_idle = if (idle_at) |at| now_ns >= at else false;
        if (!counts.is_idle) counts.next_change_ns = @min(counts.next_change_ns, idle_at orelse never);
    } else counts.is_idle = true;
    counts.next_change_ns = coalesceChange(counts.next_change_ns);
    return reserved + rest.len;
}

/// What the aperture shows of the receipt of `computer` up to its checkpoint `to`, whose lines are those of
/// `cuts`: its counts, and in `out` a particle for each kind that must be seen, and the others' shares of
/// what is left, how many it answers. The same receipt always looks the same.
pub fn receipt(cuts: []const record_log.Cut, computer: u64, to: u64, counts: *Counts, out: *[slots_max]Slot) usize {
    counts.* = .{};
    for (cuts) |*cut| {
        var lines = cut.iterate();
        while (lines.next()) |i| {
            const kind = cut.log.entries.list.items[i].kind();
            if (@backingInt(kind) < kinds) counts.count(kind).* += 1;
        }
    }
    counts.has_gap = counts.count(.gap).* > 0;
    var ordinary: u64 = 0;
    var given: [kinds]usize = @splat(0);
    var left: usize = slots_max;
    for (std.enums.values(Kind)[0..kinds], counts.of_kind, &given) |kind, count, *slots| {
        counts.total += count;
        if (reservedFor(kind) == null) {
            ordinary += count;
        } else if (count > 0) {
            slots.* = 1;
            left -= 1;
        }
    }
    if (ordinary > 0) {
        // Each its whole share, then one more to those that lack most of the next (Hamilton's method).
        var lacks: [kinds]f64 = @splat(-1);
        const to_share: f64 = @floatFromInt(left);
        for (std.enums.values(Kind)[0..kinds], counts.of_kind, &given, &lacks) |kind, count, *slots, *lack| if (reservedFor(kind) == null) {
            const share = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(ordinary)) * to_share;
            slots.* = @intFromFloat(share);
            lack.* = share - @floor(share);
            left -= slots.*;
        };
        while (left > 0) : (left -= 1) {
            const most = std.mem.indexOfMax(f64, &lacks);
            given[most] += 1;
            lacks[most] = -1;
        }
    }

    var name_buf: [2 * 20 + 1]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d}#{d}", .{ computer, to }) catch |err| switch (err) {
        // Two numbers of twenty digits at most.
        error.NoSpaceLeft => unreachable,
    };
    const seed = std.hash.Fnv1a_32.hash(name) % 97 + 1;
    var len: usize = 0;
    for (std.enums.values(Kind)[0..kinds], given) |kind, slots| for (0..slots) |_| {
        const u, const v = place(kind, halton(seed + len, 2), halton(seed + len, 3));
        out[len] = .{ .u = @floatCast(u), .v = @floatCast(v), .kind = @backingInt(kind) };
        len += 1;
    };
    counts.overflow = counts.total -| len;
    return len;
}

/// Halton's sequence: points that fill a place evenly, however many there are.
fn halton(index: usize, base: usize) f64 {
    var rest = index;
    var fraction: f64 = 1;
    var sum: f64 = 0;
    while (rest > 0) : (rest /= base) {
        fraction /= @floatFromInt(base);
        sum += fraction * @as(f64, @floatFromInt(rest % base));
    }
    return sum;
}
