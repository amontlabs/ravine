//! Which lines a host holds of one computer's record are of a stretch between two checkpoints, as
//! `receipts.tap` places them, which the engine makes its receipts with. A host gives the lines that tell
//! (`record_rows.Row.tells`), those it let go of since too, and the places its others name
//! (`record_rows.Place`), and never decides itself where a line belongs.

const std = @import("std");
const io = @import("io");
const receipts = @import("receipts");
const record_rows = @import("record_rows.zig");

const json = io.json;
const tap = receipts.tap;
const Line = receipts.Line;
const Place = record_rows.Place;
const ObjectMap = std.json.ObjectMap;

const no_end = std.math.maxInt(u64);

/// What a host holds of one record that says where its lines belong.
pub const Told = struct {
    /// The lines that tell, oldest first.
    lines: []const Line,
    /// The places the lines held name.
    places: []const Place,
    taps: tap.Taps,

    /// What `lines` tell, oldest first, of the lines of `places`, in memory of `arena`.
    pub fn of(arena: std.mem.Allocator, lines: []const Line, places: []const Place) error{OutOfMemory}!Told {
        var taps: tap.Taps = .init(false);
        for (lines) |*l| try taps.take(arena, l);
        return .{ .lines = lines, .places = places, .taps = taps };
    }

    /// Reads `lines`, each as stored, and `places` of `o`, in memory of `arena`.
    pub fn read(arena: std.mem.Allocator, o: ObjectMap) error{ Damaged, OutOfMemory }!Told {
        const stored = try arrayOf(o, "lines");
        const lines = try arena.alloc(Line, stored.len);
        for (lines, stored) |*l, v| l.* = try receipts.lineOf("", v);
        const named = try arrayOf(o, "places");
        const places = try arena.alloc(Place, named.len);
        for (places, named) |*place, v| {
            const p = try objectOf(v);
            place.* = .{
                .source = std.meta.stringToEnum(tap.Which, try json.reqStr(p, "source")) orelse return error.Damaged,
                .count = try optInt(p, "count"),
                .since = try json.reqInt(u64, p, "since"),
            };
        }
        return .of(arena, lines, places);
    }

    /// The lines of `stretches`, which follow one another, the oldest first, and are cut after line
    /// `after`, up to line `upto`. `before`: the stretch before them in the same answer. Null when every
    /// line is where its place says.
    pub fn kept(self: *const Told, arena: std.mem.Allocator, stretches: []const tap.Stretch, before: ?tap.Stretch, after: u64, upto: u64) error{OutOfMemory}!?Kept {
        if (stretches.len == 0 or !self.taps.names()) return null;
        var places: std.ArrayList([2]u64) = .empty;
        for (self.places, 0..) |place, i| for (stretches) |*s| {
            const first = self.taps.firstOf(place.source, place.count, place.since, s) orelse continue;
            try places.append(arena, .{ i, first });
        };
        var with: std.ArrayList(u64) = .empty;
        var without: std.ArrayList(u64) = .empty;
        for (self.lines) |*l| {
            // The others that tell are where they stand, or name their place.
            if (!receipts.fromOutside(l, "recorder") or !std.mem.eql(u8, l.kind, "gap")) continue;
            const is_in = l.seq > after and l.seq <= upto;
            const held = self.holds(l, stretches, before) orelse is_in;
            if (held != is_in) try (if (held) &with else &without).append(arena, l.seq);
        }
        return .{ .places = places.items, .with = with.items, .without = without.items };
    }

    fn holds(self: *const Told, l: *const Line, stretches: []const tap.Stretch, before: ?tap.Stretch) ?bool {
        var told = before;
        for (stretches) |*s| {
            if (self.taps.holds(l, s, if (told) |*t| t else null) orelse return null) return true;
            told = s.*;
        }
        return false;
    }
};

/// Which lines a stretch keeps where their places in the record do not say it. A line of a helper's source
/// that names its place is of it only when the place is in `places`.
pub const Kept = struct {
    /// Of the places given, each by its position, and the first line from which its lines are kept.
    places: []const [2]u64,
    /// The lines kept from outside the stretch's bounds, and those within them that are not.
    with: []const u64,
    without: []const u64,
};

/// What the lines held say of the files of the computer's disk.
pub const Files = struct {
    v: u16 = json.form_version,
    /// The checkpoint the disk was last at, taken or gone back to, and the line that says so.
    at: ?At,
    /// The lines since the last checkpoint taken, of those after the line of `at`.
    since: ?Kept,
    /// The lines that say changes of files are missing.
    gaps: []const u64,
    /// The counts of the sources that report no file: what they lack hides none.
    other_counts: []const u64,

    pub const At = struct { checkpoint: u64, seq: u64 };

    /// Answers `request`, `Told` as JSON.
    pub fn of(arena: std.mem.Allocator, request: []const u8) error{ Damaged, OutOfMemory }!Files {
        return ofTold(arena, &try .read(arena, try json.objectOf(arena, request)));
    }

    pub fn ofTold(arena: std.mem.Allocator, told: *const Told) error{ Damaged, OutOfMemory }!Files {
        var at: ?At = null;
        var gaps: std.ArrayList(u64) = .empty;
        for (told.lines) |*l| {
            if (told.taps.saysFilesMissing(l)) try gaps.append(arena, l.seq);
            if (!receipts.fromEngine(l) or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
            at = .{ .checkpoint = receipts.intField(l.object, "checkpoint") orelse return error.Damaged, .seq = l.seq };
        }
        var others: std.ArrayList(u64) = .empty;
        for (std.enums.values(tap.Which)) |w| switch (w) {
            .disk_tap => {},
            .boundary, .kernel_ring, .program_account => for (told.taps.of.getPtrConst(w).counts.items) |count| try others.append(arena, count.id),
        };
        return .{
            .at = at,
            .since = try told.kept(arena, &.{told.taps.open()}, null, if (at) |a| a.seq else 0, no_end),
            .gaps = gaps.items,
            .other_counts = others.items,
        };
    }

    /// Whether what the gap `l` says is missing may be a change of a file: not when it is of a source that
    /// reports none, by the source it names or by its count.
    pub fn mayHide(files: *const Files, l: *const Line) bool {
        if (tap.Which.of(l)) |w| return switch (w) {
            .disk_tap => true,
            .boundary, .kernel_ring, .program_account => false,
        };
        const count = objectOf(l.object.get("count") orelse return true) catch return true;
        return std.mem.indexOfScalar(u64, files.other_counts, receipts.intField(count, "id") orelse return true) == null;
    }
};

pub fn arrayOf(o: ObjectMap, key: []const u8) error{Damaged}![]const std.json.Value {
    return itemsOf(o.get(key) orelse return error.Damaged);
}

pub fn itemsOf(v: std.json.Value) error{Damaged}![]const std.json.Value {
    return switch (v) {
        .array => |a| a.items,
        .null, .bool, .integer, .float, .number_string, .string, .object => error.Damaged,
    };
}

pub fn objectOf(v: std.json.Value) error{Damaged}!ObjectMap {
    return switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => error.Damaged,
    };
}

/// The number `o` holds under `key`; null for none.
pub fn optInt(o: ObjectMap, key: []const u8) error{Damaged}!?u64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .bool, .integer, .float, .number_string, .string, .array, .object => try json.reqInt(u64, o, key),
    };
}
