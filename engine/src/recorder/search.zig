//! What must not be written down or handed out, a secret's value above all, taken out of a text in
//! the very form in which it is written.
//!
//! Every step that writes a text again can spell a value that was not there: escaping the byte
//! `fe` writes the letters `\xfe`, JSON writes a line's end `\n`, a placeholder ends in digits, a
//! cut or a note joins two texts. A program in a computer chooses its files' names, so it can
//! choose one that does. So a text is searched as it is, as the bytes it stands for when it is
//! written as an escaped name is (`named`), and as JSON writes it, again and again until none of
//! them holds anything (`Guard.clean`). An export is searched once more as its bytes leave
//! (`LastSearch`).
//!
//! Only a whole value is ever taken out. Nothing anyone reads says that a text begins, ends or
//! holds a part of one: a program that chooses names and sees the record would try one letter
//! after another, and read the value off the answers. So the start of a value that a helper's cut
//! left at the end of a name stays.

const std = @import("std");
const io = @import("io");
const api = @import("engine").api;
const named = @import("named.zig");

const json = io.json;
const printable = io.printable;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The longest form of a value: its 4,096 bytes, six each in JSON.
pub const form_max = 6 * @as(usize, api.SecretValue.capacity);

/// A value found in a text, whole, and what stands in its place.
pub const Found = struct { start: usize, end: usize, place: api.Placeholder };

/// How a text was made.
pub const How = struct {
    /// It is a name written escaped (`named`).
    escaped: bool = false,
};

pub const Guard = struct {
    /// Takes the values out of a text searched as it is.
    filter: json.Filter,
    /// Whether a text, searched as it is, holds a value. It makes no copy of it.
    holds_fn: *const fn (ctx: *const anyopaque, text: []const u8) bool,
    /// The value in a text that starts first, from a place on: the longest of those that start
    /// there. It reads no further than it must, and makes no copy.
    first_fn: *const fn (ctx: *const anyopaque, text: []const u8, from: usize) ?Found,
    /// Whether there is nothing to look for now.
    empty_fn: ?*const fn (ctx: *const anyopaque) bool = null,
    /// The key the digests of names are written with (`digestOf`). Without one none is written.
    name_key: ?*const [32]u8 = null,

    /// `text` with every value taken out of it, in each form it is searched in; null when it holds
    /// none. In memory of `filter.gpa`, which the caller wipes and frees.
    pub fn clean(g: *const Guard, text: []const u8, how: How) error{OutOfMemory}!?[]u8 {
        if (g.empty_fn) |empty| if (empty(g.filter.ctx)) return null;
        var now: ?[]u8 = null;
        errdefer if (now) |t| wipeFree(g.filter.gpa, t);
        var round: usize = 0;
        // A placeholder can end where a value begins, or hold one. Past a few rounds, or once they made
        // the text many times longer, what is found is taken out with nothing in its place: the text
        // gets shorter each time, so this ends.
        const longest = text.len *| 8 +| 4096;
        while (try g.once(now orelse text, how, round >= rounds_max or (now orelse text).len > longest)) |left| : (round += 1) {
            if (now) |t| wipeFree(g.filter.gpa, t);
            now = left;
        }
        return now;
    }

    /// One form of `text` in which something is found, with it taken out; null when none has any.
    fn once(g: *const Guard, text: []const u8, how: How, drop: bool) error{OutOfMemory}!?[]u8 {
        const gpa = g.filter.gpa;
        var escapes = false;
        if (std.mem.indexOfScalar(u8, text, '\\') != null) {
            var bytes: std.ArrayList(u8) = .empty;
            defer wipeList(gpa, &bytes);
            if (try named.unescape(gpa, &bytes, text)) {
                escapes = true;
                const left = if (drop) try g.without(bytes.items, .byte, true) else try g.filter.filter_fn(g.filter.ctx, gpa, bytes.items);
                if (left) |l| {
                    defer wipeFree(gpa, l);
                    var out: std.ArrayList(u8) = .empty;
                    errdefer wipeList(gpa, &out);
                    try named.escape(gpa, &out, l);
                    return try out.toOwnedSlice(gpa);
                }
            }
        }
        const unit: Unit = if (escapes) .escape else .character;
        // An escaped name stays one: what is found in its text goes with the whole escapes it is in.
        const plain = if (drop or (escapes and how.escaped)) try g.without(text, unit, drop) else try g.filter.filter_fn(g.filter.ctx, gpa, text);
        if (plain) |left| return left;
        return g.withoutInJson(text, unit, drop);
    }

    /// Whether `text`, searched as it is and in no other form, holds a value.
    pub fn finds(g: *const Guard, text: []const u8) bool {
        return g.holds_fn(g.filter.ctx, text);
    }

    const Span = struct { start: usize, end: usize };

    fn first(g: *const Guard, text: []const u8, from: usize) ?Found {
        return g.first_fn(g.filter.ctx, text, from);
    }

    /// `text` without the values in it, each taken out with the whole units it is in, and with
    /// `drop` with nothing in its place; null when it holds none.
    fn without(g: *const Guard, text: []const u8, unit: Unit, drop: bool) error{OutOfMemory}!?[]u8 {
        const gpa = g.filter.gpa;
        var out: std.ArrayList(u8) = .empty;
        errdefer wipeList(gpa, &out);
        var kept: usize = 0;
        var at: usize = 0;
        while (g.first(text, at)) |found| {
            while (at + unit.len(text, at) <= found.start) at += unit.len(text, at);
            try out.appendSlice(gpa, text[kept..at]);
            while (at < found.end) at += unit.len(text, at);
            kept = at;
            if (!drop) try out.appendSlice(gpa, found.place.slice());
        }
        if (kept == 0) return null;
        try out.appendSlice(gpa, text[kept..]);
        return try out.toOwnedSlice(gpa);
    }

    /// `text` without the values that are in it as a JSON string holds it.
    fn withoutInJson(g: *const Guard, text: []const u8, unit: Unit, drop: bool) error{OutOfMemory}!?[]u8 {
        if (isOwnJson(text)) return null;
        const gpa = g.filter.gpa;
        var quoted: Writer.Allocating = .init(gpa);
        defer {
            std.crypto.secureZero(u8, quoted.written());
            quoted.deinit();
        }
        json.writeStringLiteral(&quoted.writer, text) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        const written = quoted.written()[1 .. quoted.written().len - 1];
        var out: std.ArrayList(u8) = .empty;
        errdefer wipeList(gpa, &out);
        var kept: usize = 0;
        var at: usize = 0;
        var written_at: usize = 0;
        while (g.first(written, written_at)) |found| {
            while (true) {
                const len = unit.len(text, at);
                const written_len = jsonLen(text[at..][0..len]);
                if (written_at + written_len > found.start) break;
                at += len;
                written_at += written_len;
            }
            try out.appendSlice(gpa, text[kept..at]);
            while (written_at < found.end) {
                const len = unit.len(text, at);
                written_at += jsonLen(text[at..][0..len]);
                at += len;
            }
            kept = at;
            if (!drop) try out.appendSlice(gpa, found.place.slice());
        }
        if (kept == 0) return null;
        try out.appendSlice(gpa, text[kept..]);
        return try out.toOwnedSlice(gpa);
    }

    /// The digest of a name as it is written: `given`, the one its helper made of the whole name,
    /// under the key of this data directory. The plain one would let whoever reads a record or an
    /// export try values against it. A name has one digest under one key, so two names stay two;
    /// where the key was lost with `engine/` and made again, a name of before is another name. A
    /// cut name with no digest, of a helper that gives none or a recorder that had no key, is known
    /// by its text and its length (`named.keyOf`), and is never one with a name that has a digest.
    pub fn digestOf(g: *const Guard, given: []const u8) ?[16]u8 {
        const key = g.name_key orelse return null;
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, given, key);
        return std.fmt.bytesToHex(mac[0..8].*, .lower);
    }
};

const rounds_max = 4;

/// What is taken out whole when a part of it is.
pub const Unit = enum {
    byte,
    /// A character of UTF-8.
    character,
    /// An escape of a name, `\\` or `\xNN`, or a character.
    escape,
    /// An escape of a JSON string, or a character.
    json,

    /// How long the one at `at` in `text` is.
    pub fn len(unit: Unit, text: []const u8, at: usize) usize {
        const b = text[at];
        const n: usize = switch (unit) {
            .byte => 1,
            .character => characterLen(b),
            .escape => if (b != '\\') characterLen(b) else if (at + 1 < text.len and text[at + 1] == 'x') 4 else 2,
            .json => if (b != '\\') characterLen(b) else if (at + 1 < text.len and text[at + 1] == 'u') 6 else 2,
        };
        return @min(n, text.len - at);
    }

    fn characterLen(b: u8) usize {
        return std.unicode.utf8ByteSequenceLength(b) catch |err| switch (err) {
            error.Utf8InvalidStartByte => 1,
        };
    }
};

/// Whether JSON writes `text` as it is.
fn isOwnJson(text: []const u8) bool {
    return printable.asciiSafeSpan(text, .{ .escape_json_quotes = true }) == text.len;
}

/// The bytes a JSON string writes for `unit`, a character or an escape of a name.
fn jsonLen(unit: []const u8) usize {
    // At most six characters, of two units of six bytes each, and the quotes.
    var buf: [80]u8 = undefined;
    var w: Writer = .fixed(&buf);
    json.writeStringLiteral(&w, unit) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };
    return w.end - 2;
}

pub fn wipeFree(gpa: Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

fn wipeList(gpa: Allocator, list: *std.ArrayList(u8)) void {
    std.crypto.secureZero(u8, list.items);
    list.deinit(gpa);
}

/// `text`, or a copy in `arena` with every value taken out (`Guard.clean`).
pub fn cleaned(arena: Allocator, guard: ?*const Guard, text: []const u8, how: How) error{OutOfMemory}![]const u8 {
    const g = guard orelse return text;
    const left = try g.clean(text, how) orelse return text;
    defer wipeFree(g.filter.gpa, left);
    return arena.dupe(u8, left);
}

/// Whether `text` holds what `holds` finds, in any form it is searched in: as it is, as the bytes
/// it stands for when it is written as an escaped name is, and as JSON writes it.
pub fn textHolds(text: []const u8, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    if (holds(ctx, text)) return true;
    if (isOwnJson(text)) return false;
    var written: JsonBytes = .{ .text = .{ .bytes = text } };
    if (partsHold(&written, ctx, holds)) return true;
    if (std.mem.indexOfScalar(u8, text, '\\') == null or !named.isEscaped(text)) return false;
    var bytes: named.Unescape = .{ .text = text };
    return partsHold(&bytes, ctx, holds);
}

/// The bytes of a text as a JSON string holds it, one at a time.
const JsonBytes = struct {
    text: printable.Iterator,
    buf: [80]u8 = undefined,
    at: usize = 0,
    len: usize = 0,

    fn next(it: *JsonBytes) error{NotEscaped}!?u8 {
        if (it.at == it.len) {
            const from = it.text.at;
            if (it.text.next() == null) return null;
            var w: Writer = .fixed(&it.buf);
            json.writeStringLiteral(&w, it.text.bytes[from..it.text.at]) catch |err| switch (err) {
                error.WriteFailed => unreachable, // one character
            };
            it.at = 1;
            it.len = w.end - 1;
        }
        defer it.at += 1;
        return it.buf[it.at];
    }
};

/// Whether the bytes `source` gives hold what `holds` finds, looked for in parts that overlap by
/// half, which is longer than any form of a value.
pub fn partsHold(source: anytype, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    var buf: [64 << 10]u8 = undefined;
    comptime std.debug.assert(buf.len / 2 >= form_max);
    var used: usize = 0;
    defer std.crypto.secureZero(u8, buf[0..used]);
    var len: usize = 0;
    while (true) {
        const b = source.next() catch |err| switch (err) {
            // The text was read whole before.
            error.NotEscaped => null,
        } orelse return holds(ctx, buf[0..len]);
        buf[len] = b;
        len += 1;
        used = @max(used, len);
        if (len < buf.len) continue;
        if (holds(ctx, &buf)) return true;
        len = buf.len / 2;
        @memcpy(buf[0..len], buf[len..]);
    }
}

/// A writer that searches what is written to it once more as it goes to `out`, whatever put it
/// together, and holds a part of it, never all. A value is taken out where it is in a text from
/// outside the engine, which whoever writes one marks (`outside`): one that is all in the words of
/// the engine is left, as a value such as `open` is in many of them. What is taken out goes with
/// the whole escapes of JSON it is in, so JSON stays JSON.
pub const LastSearch = struct {
    interface: Writer = .{ .vtable = &vtable, .buffer = &.{} },
    out: *Writer,
    guard: *const Guard,
    held: std.ArrayList(u8) = .empty,
    /// The texts from outside in `held`, in order.
    texts: std.ArrayList(Guard.Span) = .empty,
    /// How many bytes were written before those `held`.
    before: usize = 0,
    /// Set when a write failed for want of memory.
    out_of_memory: bool = false,

    const vtable: Writer.VTable = .{ .drain = drain };
    const settle_at = 4 * form_max;

    pub fn deinit(s: *LastSearch) void {
        const gpa = s.guard.filter.gpa;
        wipeList(gpa, &s.held);
        s.texts.deinit(gpa);
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const s: *LastSearch = @alignCast(@fieldParentPtr("interface", w));
        const before = s.held.items.len;
        s.take(data, splat) catch |err| switch (err) {
            error.OutOfMemory => {
                s.out_of_memory = true;
                return error.WriteFailed;
            },
        };
        return s.held.items.len - before;
    }

    fn take(s: *LastSearch, data: []const []const u8, splat: usize) error{OutOfMemory}!void {
        const gpa = s.guard.filter.gpa;
        for (data[0 .. data.len - 1]) |bytes| try s.held.appendSlice(gpa, bytes);
        for (0..splat) |_| try s.held.appendSlice(gpa, data[data.len - 1]);
    }

    /// Searches what is held and writes what no value can still begin in: with `all`, everything.
    fn settle(s: *LastSearch, all: bool) (Writer.Error || error{OutOfMemory})!void {
        // One that ends in the last escape held is found whole the next time.
        const searched = if (all) s.held.items.len else s.held.items.len -| 8;
        var left = searched;
        var round: usize = 0;
        while (try s.takeOut(&left, round >= rounds_max)) round += 1;
        const done = if (all) left else s.between(left -| form_max);
        try s.out.writeAll(s.held.items[0..done]);
        const rest = s.held.items.len - done;
        std.mem.copyForwards(u8, s.held.items[0..rest], s.held.items[done..]);
        std.crypto.secureZero(u8, s.held.items[rest..]);
        s.held.shrinkRetainingCapacity(rest);
        s.before += done;
        var kept: usize = 0;
        for (s.texts.items) |t| {
            if (t.end <= done) continue;
            s.texts.items[kept] = .{ .start = t.start -| done, .end = t.end - done };
            kept += 1;
        }
        s.texts.shrinkRetainingCapacity(kept);
    }

    /// The last place up to `place` that is in no escape of a text: what is held from there on is
    /// read again by its escapes, from the first.
    fn between(s: *const LastSearch, place: usize) usize {
        for (s.texts.items) |t| {
            if (t.end <= place) continue;
            if (t.start >= place) break;
            const text = s.held.items[0..t.end];
            var at = t.start;
            while (at + Unit.json.len(text, at) <= place) at += Unit.json.len(text, at);
            return at;
        }
        return place;
    }

    const Cut = struct { start: usize, end: usize, place: api.Placeholder };

    /// Takes the values out of the texts in the first `left.*` bytes held; false when there is
    /// none.
    fn takeOut(s: *LastSearch, left: *usize, drop: bool) error{OutOfMemory}!bool {
        const g = s.guard;
        const gpa = g.filter.gpa;
        const held = s.held.items;
        var cuts: std.ArrayList(Cut) = .empty;
        defer cuts.deinit(gpa);
        var from: usize = 0;
        // The text looked at, and the whole escape of it reached.
        var i: usize = 0;
        var at: usize = 0;
        while (g.first(held[0..left.*], from)) |found| {
            // One that is all in the words of the engine is passed over; another may start in it
            // and reach a text.
            from = found.start + 1;
            var placed = drop;
            while (i < s.texts.items.len and s.texts.items[i].start < found.end) {
                const t = s.texts.items[i];
                at = @max(at, t.start);
                const text = held[0..t.end];
                while (at < t.end and at + Unit.json.len(text, at) <= found.start) at += Unit.json.len(text, at);
                const start = at;
                while (at < t.end and at < found.end) at += Unit.json.len(text, at);
                if (at > start) {
                    try cuts.append(gpa, .{ .start = start, .end = at, .place = if (placed) .{} else found.place });
                    placed = true;
                    from = @max(from, found.end, at);
                }
                if (at < t.end) break;
                i += 1;
            }
        }
        if (cuts.items.len == 0) return false;
        var out: std.ArrayList(u8) = .empty;
        defer wipeList(gpa, &out);
        var kept: usize = 0;
        for (cuts.items) |c| {
            try out.appendSlice(gpa, held[kept..c.start]);
            try out.appendSlice(gpa, c.place.slice());
            kept = c.end;
        }
        try out.appendSlice(gpa, held[kept..]);
        left.* = @max(left.*, cuts.items[cuts.items.len - 1].end);
        var moved: Moved = .{ .cuts = cuts.items };
        for (s.texts.items) |*t| {
            t.start = moved.of(t.start);
            t.end = moved.of(t.end);
        }
        left.* = moved.of(left.*);
        std.mem.swap(std.ArrayList(u8), &s.held, &out);
        return true;
    }

    /// Where a place is once the cuts that end at or before it are made. Places are asked for in
    /// order.
    const Moved = struct {
        cuts: []const Cut,
        gone: usize = 0,
        come: usize = 0,

        fn of(m: *Moved, place: usize) usize {
            while (m.cuts.len > 0 and m.cuts[0].end <= place) : (m.cuts = m.cuts[1..]) {
                m.gone += m.cuts[0].end - m.cuts[0].start;
                m.come += m.cuts[0].place.slice().len;
            }
            return place - m.gone + m.come;
        }
    };

    /// Writes all that is held.
    pub fn finish(s: *LastSearch) (Writer.Error || error{OutOfMemory})!void {
        try s.settle(true);
    }

    fn of(w: *Writer) ?*LastSearch {
        if (w.vtable != &vtable) return null;
        return @alignCast(@fieldParentPtr("interface", w));
    }
};

/// Whether what is written to `w` is searched as it leaves: a text from outside is then marked.
pub fn searchesLast(w: *Writer) bool {
    return LastSearch.of(w) != null;
}

/// The place `w` writes at, when it searches what it writes, for the text that comes next: what
/// came before is searched and written once there is much of it.
pub fn placeIn(w: *Writer) Writer.Error!usize {
    const s = LastSearch.of(w) orelse return 0;
    if (s.held.items.len >= LastSearch.settle_at) s.settle(false) catch |err| switch (err) {
        error.OutOfMemory => {
            s.out_of_memory = true;
            return error.WriteFailed;
        },
        error.WriteFailed => |e| return e,
    };
    return s.before + s.held.items.len;
}

/// The place `w` writes at, with nothing written to its own writer for it.
pub fn placeAt(w: *Writer) usize {
    const s = LastSearch.of(w) orelse return 0;
    return s.before + s.held.items.len;
}

/// Says that what was written to `w` from place `from` to place `to` is a text from outside the
/// engine. `from` is a place `placeIn` gave since the last text said.
pub fn outside(w: *Writer, from: usize, to: usize) Writer.Error!void {
    const s = LastSearch.of(w) orelse return;
    if (from >= to) return;
    std.debug.assert(from >= s.before);
    std.debug.assert(to <= s.before + s.held.items.len);
    s.texts.append(s.guard.filter.gpa, .{ .start = from - s.before, .end = to - s.before }) catch |err| switch (err) {
        error.OutOfMemory => {
            s.out_of_memory = true;
            return error.WriteFailed;
        },
    };
}

/// A guard for the tests: the texts it takes out, each with what it puts in its place.
pub const Words = struct {
    words: []const struct { []const u8, []const u8 },

    pub fn guard(w: *const Words, gpa: Allocator) Guard {
        return .{ .filter = .{ .ctx = w, .filter_fn = without, .gpa = gpa }, .holds_fn = holds, .first_fn = first };
    }

    fn holds(ctx: *const anyopaque, text: []const u8) bool {
        return first(ctx, text, 0) != null;
    }

    fn first(ctx: *const anyopaque, text: []const u8, from: usize) ?Found {
        const w: *const Words = @ptrCast(@alignCast(ctx));
        var best: ?Found = null;
        for (w.words) |word| {
            const at = std.mem.indexOfPos(u8, text, from, word[0]) orelse continue;
            if (best) |b| if (b.start <= at) continue;
            best = .{
                .start = at,
                .end = at + word[0].len,
                .place = api.Placeholder.init(word[1]) catch |err| switch (err) {
                    error.TooLong => unreachable, // the test's own
                },
            };
        }
        return best;
    }

    fn without(ctx: *const anyopaque, gpa: Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var at: usize = 0;
        while (first(ctx, text, at)) |found| {
            try out.appendSlice(gpa, text[at..found.start]);
            try out.appendSlice(gpa, found.place.slice());
            at = found.end;
        }
        if (at == 0) return null;
        try out.appendSlice(gpa, text[at..]);
        return try out.toOwnedSlice(gpa);
    }
};
