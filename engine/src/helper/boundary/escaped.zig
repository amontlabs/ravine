//! What a reader of the text gets, searched as well as the bytes as they are (`secret-values`).
//!
//! A host that sends back what it was sent often writes it in another form: the URL it was sent,
//! percent-encoded, in a redirect (the swap itself percent-encodes a value in a query or a path);
//! a string in JSON with `/` written `\/` or `+` written `+`; an attribute in HTML with
//! `&#x2F;`; a long line of an event stream cut into several `data:` lines. Each writer picks
//! which bytes it escapes, so no list of forms covers them all. The program decodes them all the
//! same way. So the search also runs over a view of the text where each escape is replaced by the
//! byte it stands for:
//!
//! - `%XX` in either case;
//! - JSON's `\/`, `\\`, `\"`, `\'`, `\b`, `\f`, `\t`, `\uXXXX`, and `\xXX`;
//! - HTML's `&amp;`, `&quot;`, `&apos;`, `&lt;`, `&gt;`, `&#NN;` and `&#xHH;`;
//! - with `lines`: line breaks, as they are or as `\n` and `\r`, and the `data:` that starts an
//!   event stream's next line, are dropped.
//!
//! A program often reads twice: JSON in a URL's query (an OAuth `state`), a JSON document held in
//! a string of another, a percent-encoded URL in JSON or HTML. So a second view is searched too,
//! with `nest`: an escape whose byte starts another escape (`%`, `\`, `&`) is read again with the
//! bytes of the first view after it, and `%25XX`, a URL encoded twice, in one go. It is a second
//! view and not the only one: a value with
//! `\n` or `%2F` in it, written once, reads back whole in the first view only. HTML references
//! are read as the HTML standard reads them: any number of digits, `;` optional after a number,
//! and the standard's names for ASCII punctuation (`&sol;`, `&plus;`, `&equals;` and others).
//! An escape whose first byte is written as it is, before an escape, is read again too, in a third
//! view: `\&quot;` is JSON's `\"` in HTML. Zero bytes are dropped.
//!
//! Text in UTF-16 or UTF-32 is read in four more ways (`wide_options`), where it holds such
//! characters (`wide.zig`): each of these three views, an escape read across the zero bytes between
//! its characters, and the text as it stands, the zero bytes alone left out. The search of the bytes
//! as they are finds nothing in it, and a value with an escape's letters in it (`%2F`, `\\n`) is
//! whole in no view that reads escapes.
//!
//! `+` is not read as a space: base64 values hold `+`. A value with a space is searched with its
//! spaces written `+` as one more form (`forms.zig`).
//!
//! Each byte of the view knows the bytes of the text it came from, and whether it came from an
//! escape or follows a dropped line break. A match with no such byte is the value as it is, which
//! the search of the bytes as they are already handles.

const std = @import("std");
const match = @import("match.zig");
const redact = @import("redact.zig");
const forms = @import("forms.zig");

const unescape = @import("unescape.zig");
pub const Options = unescape.Options;
pub const Unescaper = unescape.Unescaper;

/// Which bytes of the last `ring_bits` of the view came from an escape. A form is at most
/// `forms.value_max` bytes of value written in base64, under 5,500 bytes.
const ring_bits = 8192;

/// The views of text in UTF-16 or UTF-32: one reader's, the text as it stands, and a second reader's
/// both ways.
pub const wide_options = [_]Options{ .{ .zeros = .inside }, .{ .zeros = .as_is }, .{ .zeros = .inside, .nest = true }, .{ .zeros = .inside, .nest = true, .left = true } };

/// Searches the view of text that arrives in pieces, and is never changed: a reply that streams.
pub const Detector = struct {
    un: Unescaper,
    det: redact.Detector,
    escapes: std.StaticBitSet(ring_bits) = .empty,
    /// Bytes of the view so far.
    pos: u64 = 0,
    batch: [1024]u8 = undefined,
    batch_len: usize = 0,
    /// A match that holds at least one byte from an escape: the value reached the program in
    /// another form than as it is.
    found_escaped: bool = false,
    found_any: bool = false,

    pub fn init(gpa: std.mem.Allocator, set: *const match.Set, opts: Options) error{OutOfMemory}!Detector {
        var all = opts;
        if (opts.hex) all.near = redact.nearOf(set);
        return .{ .un = .{ .opts = all }, .det = try redact.Detector.init(gpa, set) };
    }

    pub fn deinit(d: *Detector, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &d.batch);
        d.det.deinit(gpa);
    }

    pub fn reset(d: *Detector) void {
        const opts = d.un.opts;
        std.crypto.secureZero(u8, d.batch[0..d.batch_len]);
        std.crypto.secureZero(u8, &d.un.buf);
        d.un = .{ .opts = opts };
        d.det.reset();
        d.escapes = .empty;
        d.pos = 0;
        d.batch_len = 0;
        d.found_escaped = false;
        d.found_any = false;
    }

    /// Goes on, with its own options, from where `from` is: a view that read all before it as
    /// this one would have.
    pub fn follow(d: *Detector, from: *const Detector) void {
        const opts = d.un.opts;
        d.un = from.un;
        d.un.opts = opts;
        d.escapes = from.escapes;
        d.pos = from.pos;
        d.det.m.follow(&from.det.m);
        d.batch_len = 0;
    }

    /// Whether this view goes on as `other` does, which it was followed from or that from it.
    pub fn goesOnAs(d: *const Detector, other: *const Detector) bool {
        if (!d.un.goesOnAs(&other.un) or !d.det.m.goesOnAs(&other.det.m)) return false;
        return for (1..d.det.m.tail_len + 1) |back| {
            if (back > d.pos or back > other.pos) break true;
            if (d.escapes.isSet(@intCast((d.pos - back) % ring_bits)) != other.escapes.isSet(@intCast((other.pos - back) % ring_bits))) break false;
        } else true;
    }

    /// Starts again with the text at `at`: no match holds what was given before.
    pub fn startAt(d: *Detector, at: u64) void {
        d.un = .{ .opts = d.un.opts, .start = at };
        redact.breakOff(&d.det.m);
    }

    pub fn feed(d: *Detector, bytes: []const u8) void {
        d.un.feed(bytes, d);
        d.flush();
    }

    pub fn finish(d: *Detector) void {
        d.un.finish(d);
        d.flush();
    }

    /// Whether no match that is not known yet covers what the detector was given up to `at`, when
    /// the view was `view_at` bytes long.
    pub fn isPast(d: *const Detector, at: u64, view_at: u64) bool {
        if (d.un.pending() and d.un.start < at) return false;
        return d.det.m.holdFrom() >= view_at;
    }

    /// Whether anything was found in the view. A detector of hex passes over what no pair of digits
    /// is near, so it may leave out a value written as it is, which the search of the text finds.
    pub fn foundAny(d: *const Detector) bool {
        return d.found_any;
    }

    pub fn view(d: *Detector, b: u8, from: u64, to: u64, escaped: bool) void {
        _ = from;
        _ = to;
        d.escapes.setValue(@intCast((d.pos + d.batch_len) % ring_bits), escaped);
        d.batch[d.batch_len] = b;
        d.batch_len += 1;
        if (d.batch_len == d.batch.len) d.flush();
    }

    /// Bytes of the view that came from no escape, the first after a dropped byte or not.
    pub fn viewRun(d: *Detector, run: []const u8, from: u64, dropped: bool) void {
        _ = from;
        var rest = run;
        var first = dropped;
        while (rest.len > 0) {
            const n = @min(rest.len, d.batch.len - d.batch_len);
            const p: usize = @intCast((d.pos + d.batch_len) % ring_bits);
            if (p + n <= ring_bits) {
                d.escapes.setRangeValue(.{ .start = p, .end = p + n }, false);
            } else {
                d.escapes.setRangeValue(.{ .start = p, .end = ring_bits }, false);
                d.escapes.setRangeValue(.{ .start = 0, .end = p + n - ring_bits }, false);
            }
            if (first) d.escapes.set(p);
            first = false;
            @memcpy(d.batch[d.batch_len..][0..n], rest[0..n]);
            d.batch_len += n;
            rest = rest[n..];
            if (d.batch_len == d.batch.len) d.flush();
        }
    }

    /// The view goes on further in the text: no match holds what is left out.
    pub fn skipped(d: *Detector) void {
        d.flush();
        redact.breakOff(&d.det.m);
    }

    fn flush(d: *Detector) void {
        if (d.batch_len == 0) return;
        d.det.feed(d.batch[0..d.batch_len]);
        d.pos += d.batch_len;
        std.crypto.secureZero(u8, d.batch[0..d.batch_len]);
        d.batch_len = 0;
        if (d.det.found.count() > 0) d.found_any = true;
        if (d.det.found.more > 0) d.found_escaped = true;
        for (d.det.found.slice()) |r| {
            if (d.spanEscaped(r.at, r.len)) d.found_escaped = true;
        }
        // Checked: forgotten, so a reply that holds the value as it is many times is not taken
        // for one that holds more than the list can say.
        d.det.found = .{};
    }

    fn spanEscaped(d: *const Detector, at: u64, len: u32) bool {
        // Too far back to tell: counted as escaped, which cuts rather than lets go.
        if (d.pos - at > ring_bits) return true;
        var i: u64 = at;
        while (i < at + len) : (i += 1) {
            if (d.escapes.isSet(@intCast(i % ring_bits))) return true;
        }
        return false;
    }
};

/// Replaces, in `text`, every match of the view that holds a byte from an escape: the bytes of
/// the text it came from are written `*`, line breaks left where they are. The value as it is is
/// left to `redact.redactWhole`.
pub fn redactWhole(gpa: std.mem.Allocator, set: *const match.Set, text: []u8, removals: *redact.Removals, opts: Options) error{OutOfMemory}!void {
    var found: Found = .empty;
    defer found.deinit(gpa);
    _ = try searchWhole(gpa, set, text, removals, opts, &found);
    replace(text, found.items);
}

/// Where in the text matches were found.
const Found = std.ArrayList(struct { from: u32, len: u32 });

fn replace(text: []u8, found: []const std.meta.Elem(@FieldType(Found, "items"))) void {
    for (found) |f| {
        for (text[f.from..][0..f.len]) |*c| {
            if (c.* != '\r' and c.* != '\n') c.* = '*';
        }
    }
}

const stack_view_max = 8192;

/// Adds every such match of `text` to `found`. Returns whether a second reader may read `text` in
/// another way (`Options.nest`).
fn searchWhole(gpa: std.mem.Allocator, set: *const match.Set, text: []const u8, removals: *redact.Removals, opts: Options, found: *Found) error{OutOfMemory}!bool {
    if (text.len <= stack_view_max) return @call(.never_inline, searchWholeStack, .{ gpa, set, text, removals, opts, found });
    return searchWholeHeap(gpa, set, text, removals, opts, found);
}

fn searchWholeStack(gpa: std.mem.Allocator, set: *const match.Set, text: []const u8, removals: *redact.Removals, opts: Options, found: *Found) error{OutOfMemory}!bool {
    var bytes_buf: [stack_view_max]u8 = undefined;
    var from_buf: [stack_view_max]u16 = undefined;
    var meta_buf: [stack_view_max]u8 = undefined;
    return searchWholeWith(u16, gpa, set, text, removals, opts, found, bytes_buf[0..text.len], from_buf[0..text.len], meta_buf[0..text.len]);
}

fn searchWholeHeap(gpa: std.mem.Allocator, set: *const match.Set, text: []const u8, removals: *redact.Removals, opts: Options, found: *Found) error{OutOfMemory}!bool {
    const bytes_buf = try gpa.alloc(u8, text.len);
    defer gpa.free(bytes_buf);
    const from_buf = try gpa.alloc(u32, text.len);
    defer gpa.free(from_buf);
    const meta_buf = try gpa.alloc(u8, text.len);
    defer gpa.free(meta_buf);
    return searchWholeWith(u32, gpa, set, text, removals, opts, found, bytes_buf, from_buf, meta_buf);
}

fn searchWholeWith(
    comptime From: type,
    gpa: std.mem.Allocator,
    set: *const match.Set,
    text: []const u8,
    removals: *redact.Removals,
    opts: Options,
    found: *Found,
    bytes_buf: []u8,
    from_buf: []From,
    meta_buf: []u8,
) error{OutOfMemory}!bool {
    var v: BufView(From) = .{ .bytes = bytes_buf, .from = from_buf, .meta = meta_buf };
    defer std.crypto.secureZero(u8, bytes_buf[0..v.len]);
    var un: Unescaper = .{ .opts = opts };
    un.feed(text, &v);
    un.finish(&v);
    if (!v.any_escaped) return false;
    var stack_verifiers: [64]match.Verifier = undefined;
    const heap_verifiers = if (set.forms.len <= stack_verifiers.len) null else try gpa.alloc(match.Verifier, set.forms.len);
    defer if (heap_verifiers) |hv| gpa.free(hv);
    const verifiers = heap_verifiers orelse stack_verifiers[0..set.forms.len];
    var m = match.Matcher.init(set, verifiers);
    var sink: InPlace = .{ .set = set, .gpa = gpa };
    defer sink.deinit();
    m.feed(bytes_buf[0..v.len], &sink);
    if (sink.failed) return error.OutOfMemory;
    for (sink.slice()) |reg| {
        const start: usize = @intCast(reg.at);
        const end: usize = @intCast(reg.end);
        const any = for (meta_buf[start..end]) |mb| {
            if (mb & 0x80 != 0) break true;
        } else false;
        if (!any) continue;
        const from: u32 = from_buf[start];
        const to: u32 = @as(u32, from_buf[end - 1]) + (meta_buf[end - 1] & 0x7f);
        try found.append(gpa, .{ .from = from, .len = to - from });
        removals.noteEscaped(reg.secret, from, to - from);
    }
    return v.nested_trigger;
}

fn BufView(comptime From: type) type {
    return struct {
        bytes: []u8,
        from: []From,
        meta: []u8, // bit 7 = escaped, bits 0..6 = to - from
        len: usize = 0,
        any_escaped: bool = false,
        nested_trigger: bool = false,

        pub fn view(v: *@This(), b: u8, from: u64, to: u64, escaped: bool) void {
            if (v.len >= v.bytes.len) return;
            v.bytes[v.len] = b;
            v.from[v.len] = @intCast(from);
            v.meta[v.len] = @as(u8, @intCast(to - from)) | (if (escaped) @as(u8, 0x80) else 0);
            if (escaped) {
                v.any_escaped = true;
                // It starts another escape, or may be part of one that starts before it.
                for (v.bytes[v.len -| 2 .. v.len + 1]) |x| {
                    if (Unescaper.startsEscape(x)) v.nested_trigger = true;
                }
            }
            v.len += 1;
        }

        pub fn viewRun(v: *@This(), run: []const u8, from: u64, dropped: bool) void {
            const n = @min(run.len, v.bytes.len - v.len);
            if (n == 0) return;
            @memcpy(v.bytes[v.len..][0..n], run[0..n]);
            const base: From = @intCast(from);
            for (0..n) |j| {
                v.from[v.len + j] = base + @as(From, @intCast(j));
                v.meta[v.len + j] = 1;
            }
            if (dropped) {
                v.meta[v.len] |= 0x80;
                v.any_escaped = true;
            }
            v.len += n;
        }
    };
}

const InPlace = struct {
    set: *const match.Set,
    gpa: std.mem.Allocator,
    stack: [32]Region = undefined,
    stack_len: usize = 0,
    overflow: std.ArrayList(Region) = .empty,
    use_overflow: bool = false,
    failed: bool = false,

    const Region = struct { secret: u32, at: u64, end: u64 };

    fn deinit(p: *InPlace) void {
        p.overflow.deinit(p.gpa);
    }

    fn slice(p: *const InPlace) []const Region {
        return if (p.use_overflow) p.overflow.items else p.stack[0..p.stack_len];
    }

    pub fn mask(p: *InPlace, at: u64, form: u32, offset: u32, len: u32) void {
        _ = offset;
        const secret = p.set.forms[form].secret;
        const end = at + len;
        const cur: []Region = if (p.use_overflow) p.overflow.items else p.stack[0..p.stack_len];
        if (cur.len > 0) {
            const last = &cur[cur.len - 1];
            if (last.secret == secret and at <= last.end and end >= last.at) {
                last.at = @min(last.at, at);
                last.end = @max(last.end, end);
                return;
            }
        }
        const reg: Region = .{ .secret = secret, .at = at, .end = end };
        if (!p.use_overflow) {
            if (p.stack_len < p.stack.len) {
                p.stack[p.stack_len] = reg;
                p.stack_len += 1;
                return;
            }
            p.overflow.appendSlice(p.gpa, p.stack[0..p.stack_len]) catch {
                p.failed = true;
                return;
            };
            p.use_overflow = true;
        }
        p.overflow.append(p.gpa, reg) catch {
            p.failed = true;
        };
    }
    pub fn lead(_: *InPlace, _: u64, _: u32) void {}
    pub fn trail(_: *InPlace, _: u64, _: u32) void {}
};

/// The searches of text held whole: each view only when the text holds something it reads in its
/// own way, and the bytes as they are.
pub fn redactAll(gpa: std.mem.Allocator, set: *const match.Set, text: []u8, removals: *redact.Removals, opts: Options) error{OutOfMemory}!void {
    if (text.len == 0) return;
    var w: Whole = .{ .gpa = gpa, .set = set, .text = text, .removals = removals };
    defer w.deinit();
    const has_esc = for (text) |ch| {
        switch (ch) {
            '%', '\\', '&', 0 => break true,
            '\r', '\n' => if (opts.lines) break true,
            else => {},
        }
    } else false;
    if (has_esc) {
        // Asked of the text before anything in it is replaced.
        const has_zero = std.mem.findScalar(u8, text, 0) != null;
        const has_left = Unescaper.mayBeLeft(text);
        const lines = opts.lines;
        if (try w.pass(.{ .lines = lines })) _ = try w.pass(.{ .lines = lines, .nest = true });
        if (has_left) _ = try w.pass(.{ .lines = lines, .nest = true, .left = true });
        if (has_zero) for (wide_options) |wide| {
            var reads = wide;
            reads.lines = lines;
            _ = try w.pass(reads);
        };
    }
    if (redact.nearOf(set).next(text, 0) < text.len) {
        _ = try w.pass(.{ .hex = true });
        _ = try w.pass(.{ .hex = true, .hex_odd = true });
    }
    try w.plain();
}

/// Text held whole, searched one view after the other. Each searches it as it came, since a part
/// that another replaced would hide the rest from it, and as the ones before left it, since what is
/// beside a part replaced may read in another way then.
const Whole = struct {
    gpa: std.mem.Allocator,
    set: *const match.Set,
    text: []u8,
    removals: *redact.Removals,
    /// The text as it came, once something in it was replaced.
    came: ?[]u8 = null,

    fn deinit(w: *Whole) void {
        const came = w.came orelse return;
        std.crypto.secureZero(u8, came);
        w.gpa.free(came);
    }

    /// Returns whether a second reader may read the text in another way (`Options.nest`).
    fn pass(w: *Whole, opts: Options) error{OutOfMemory}!bool {
        var found: Found = .empty;
        defer found.deinit(w.gpa);
        var nests = try searchWhole(w.gpa, w.set, w.text, w.removals, opts, &found);
        if (w.came) |came| {
            if (try searchWhole(w.gpa, w.set, came, w.removals, opts, &found)) nests = true;
        } else if (found.items.len > 0) w.came = try w.gpa.dupe(u8, w.text);
        replace(w.text, found.items);
        return nests;
    }

    fn plain(w: *Whole) error{OutOfMemory}!void {
        try redact.redactWhole(w.gpa, w.set, w.text, w.removals);
        const came = w.came orelse return;
        var removals: redact.Removals = .{};
        try redact.redactWholeFrom(w.gpa, w.set, came, w.text, &removals);
        w.removals.mergeNew(&removals);
    }
};

const testing = std.testing;

const b64_value = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";

fn removedIn(text: []const u8, mode: match.Mode, opts: Options) !struct { out: []u8, count: u64 } {
    const mask: [b64_value.len]u8 = @splat('*');
    var set = try match.Set.init(testing.allocator, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = mode });
    defer set.deinit(testing.allocator);
    const copy = try testing.allocator.dupe(u8, text);
    var removals: redact.Removals = .{};
    try redactAll(testing.allocator, &set, copy, &removals, opts);
    return .{ .out = copy, .count = removals.count() };
}

test "every encoding of the value a reader decodes is removed, in both modes" {
    const cases = [_][]const u8{
        // The swap's own percent-encoding, and others' choices of it.
        "Location: /v2?key=q7Yb%2F3kZ%2BRf0aN2u%2FVx8%2BLp1Hc4e%2FWm6%2BJt9Gs5Q0dE%3D",
        "Location: /v2?key=q7Yb%2f3kZ%2bRf0aN2u%2fVx8%2bLp1Hc4e%2fWm6%2bJt9Gs5Q0dE%3d",
        "next=q7Yb%252F3kZ%252BRf0aN2u%252FVx8%252BLp1Hc4e%252FWm6%252BJt9Gs5Q0dE%253D",
        "/q7Yb/3kZ%2BRf0aN2u/Vx8%2BLp1Hc4e/Wm6%2BJt9Gs5Q0dE%3D",
        // JSON writers.
        "{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}",
        "{\"k\":\"q7Yb/3kZ\\u002BRf0aN2u/Vx8\\u002BLp1Hc4e/Wm6\\u002BJt9Gs5Q0dE=\"}",
        "{\"k\":\"q7Yb\\u002f3kZ\\u002bRf0aN2u\\u002fVx8\\u002bLp1Hc4e\\u002fWm6\\u002bJt9Gs5Q0dE\\u003d\"}",
        "var k = 'q7Yb\\x2F3kZ\\x2BRf0aN2u\\x2FVx8\\x2BLp1Hc4e\\x2FWm6\\x2BJt9Gs5Q0dE\\x3D';",
        // HTML.
        "<a href=\"/x?k=q7Yb&#x2F;3kZ&#43;Rf0aN2u&#x2f;Vx8&#43;Lp1Hc4e&#47;Wm6&#43;Jt9Gs5Q0dE&#61;\">",
        // An event stream that cut the line.
        "data: {\"k\":\"q7Yb/3kZ+Rf0aN2u/V\ndata: x8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=\"}\n\n",
        "data: {\"k\":\"q7Yb/3kZ+Rf0aN2u/V\r\ndata:x8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=\"}\r\n\r\n",
    };
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        for (cases) |text| {
            const r = try removedIn(text, mode, .{});
            defer testing.allocator.free(r.out);
            try testing.expect(r.count > 0);
            // Nothing of the value is left for a reader: decoded again, no run of 12 remains.
            var dec: Collect = .{};
            defer dec.out.deinit(testing.allocator);
            var un: Unescaper = .{ .opts = .{} };
            un.feed(r.out, &dec);
            un.finish(&dec);
            for (0..b64_value.len - 11) |i| {
                try testing.expect(std.mem.find(u8, dec.out.items, b64_value[i..][0..12]) == null);
            }
        }
    }
}

test "JSON stays JSON: an escaped value is written `*` whole, escapes included" {
    const r = try removedIn("{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}", .runs, .{});
    defer testing.allocator.free(r.out);
    const parsed = try std.json.parseFromSlice(struct { k: []const u8 }, testing.allocator, r.out, .{});
    defer parsed.deinit();
    for (parsed.value.k) |c| try testing.expectEqual(@as(u8, '*'), c);
}

test "text with no escape is left to the plain search, and a head keeps its lines" {
    const r = try removedIn("X-A: q7Yb/3kZ+Rf0aN2u/Vx8+L\r\nX-B: p1Hc4e/Wm6+Jt9Gs5Q0dE=\r\n", .whole, .{ .lines = false });
    defer testing.allocator.free(r.out);
    // Split over two header lines, the whole value is no longer one string a reader gets.
    try testing.expectEqual(@as(u64, 0), r.count);
    const clean = try removedIn("{\"k\":\"nothing\\/to\\u0020see %41%42\"}", .whole, .{});
    defer testing.allocator.free(clean.out);
    try testing.expectEqual(@as(u64, 0), clean.count);
}

test "the streaming view finds an escaped value in pieces of any size, and holds all of it" {
    const mask: [b64_value.len]u8 = @splat('*');
    var set = try match.Set.init(testing.allocator, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(testing.allocator);
    const text = "{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}";
    var prng = std.Random.DefaultPrng.init(5);
    for (0..200) |_| {
        var d = try Detector.init(testing.allocator, &set, .{});
        defer d.deinit(testing.allocator);
        var at: usize = 0;
        while (at < text.len) {
            const n = @min(text.len - at, 1 + prng.random().uintLessThan(usize, 9));
            d.feed(text[at..][0..n]);
            at += n;
            // What stands before the value is past once enough of it came, and it never is.
            if (at > 7 and at < 60 and !d.found_escaped) try testing.expect(!d.isPast(7, 7));
        }
        d.finish();
        try testing.expect(d.found_escaped);
    }
    // The value as it is: found, and not counted as escaped.
    var d = try Detector.init(testing.allocator, &set, .{});
    defer d.deinit(testing.allocator);
    d.feed("{\"k\":\"" ++ b64_value ++ "\"}");
    d.finish();
    try testing.expect(d.foundAny() and !d.found_escaped);
}

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,
    pub fn view(c: *Collect, b: u8, _: u64, _: u64, _: bool) void {
        c.out.append(testing.allocator, b) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};

test "the hex detectors find what they find when every byte is read" {
    // The hex views leave out a value written as it is, which `foundAny` says of each alone. The
    // guard asks all its detectors at once, and the others search that value: its answer is the
    // same after every piece.
    const SecretDetectors = @import("guard.zig").SecretDetectors;
    try redact.eachHexText(struct {
        fn check(set: *const match.Set, text: []const u8, rnd: std.Random) !void {
            var near = try SecretDetectors.init(testing.allocator, set);
            defer near.deinit(testing.allocator);
            var all = try SecretDetectors.init(testing.allocator, set);
            defer all.deinit(testing.allocator);
            all.hex.un.opts.near = null;
            all.hex_odd.un.opts.near = null;
            // Where the last pieces ended, in each.
            var places: [4][2]SecretDetectors.Place = @splat(.{ all.place(), near.place() });
            var at: usize = 0;
            while (at < text.len) {
                const n = @min(text.len - at, 1 + rnd.uintLessThan(usize, 2500));
                near.feedPlain(text[at..][0..n]);
                all.feedPlain(text[at..][0..n]);
                at += n;
                try same(&all, &near);
                // What waits is the same, whether the text is near a pair of the value or not.
                for (&places, 0..) |*p, k| {
                    if (k > 0) try testing.expectEqual(all.isPast(&p[0]), near.isPast(&p[1]));
                }
                std.mem.copyBackwards([2]SecretDetectors.Place, places[1..], places[0..3]);
                places[0] = .{ all.place(), near.place() };
            }
            near.finish();
            all.finish();
            try same(&all, &near);
        }

        fn same(all: *const SecretDetectors, near: *const SecretDetectors) !void {
            for ([_]*const Detector{ &all.hex, &all.hex_odd }, [_]*const Detector{ &near.hex, &near.hex_odd }) |a, n| {
                try testing.expectEqual(a.found_escaped, n.found_escaped);
            }
            try testing.expectEqual(all.found(), near.found());
        }
    }.check);
}

test "text held whole is left out of the hex views only when they find nothing in it" {
    try redact.eachHexText(struct {
        fn check(set: *const match.Set, text: []const u8, rnd: std.Random) !void {
            const at = rnd.uintLessThan(usize, text.len);
            const some = text[at..][0..@min(text.len - at, 1 + rnd.uintLessThan(usize, 600))];
            if (redact.nearOf(set).next(some, 0) < some.len) return;
            const copy = try testing.allocator.dupe(u8, some);
            defer testing.allocator.free(copy);
            var removals: redact.Removals = .{};
            try redactWhole(testing.allocator, set, copy, &removals, .{ .hex = true });
            try redactWhole(testing.allocator, set, copy, &removals, .{ .hex = true, .hex_odd = true });
            try testing.expectEqualStrings(some, copy);
        }
    }.check);
}

/// Has `text` searched each way a reply is: held whole, as it streams in pieces of `piece` bytes,
/// and by the detector of a compressed one. Returns what a reader gets of the first.
fn searchedEveryWay(set: *const match.Set, text: []const u8, piece: usize) ![]u8 {
    const gpa = testing.allocator;
    const whole = try gpa.dupe(u8, text);
    errdefer gpa.free(whole);
    var removals: redact.Removals = .{};
    try redactAll(gpa, set, whole, &removals, .{});
    try testing.expect(removals.count() > 0);

    var r = try redact.Redactor.init(gpa, set, 4096);
    defer r.deinit(gpa);
    var streamed: std.ArrayList(u8) = .empty;
    defer streamed.deinit(gpa);
    var all = try @import("guard.zig").SecretDetectors.init(gpa, set);
    defer all.deinit(gpa);
    var at: usize = 0;
    while (at < text.len) : (at += piece) {
        const bytes = text[at..@min(text.len, at + piece)];
        try r.content(bytes);
        try streamed.appendSlice(gpa, r.ready());
        r.consume(r.ready().len);
        all.feedPlain(bytes);
    }
    r.finish();
    try streamed.appendSlice(gpa, r.ready());
    r.consume(r.ready().len);
    all.finish();
    try testing.expect(all.found());
    try testing.expectEqualStrings(whole, streamed.items);
    return whole;
}

/// `text` in UTF-16 or UTF-32: each byte at `at` of `width` bytes, the others zero.
fn widened(gpa: std.mem.Allocator, text: []const u8, width: usize, at: usize) ![]u8 {
    const wide = try gpa.alloc(u8, width * text.len);
    @memset(wide, 0);
    for (text, 0..) |ch, i| wide[width * i + at] = ch;
    return wide;
}

test "a value written with escapes in UTF-16 or UTF-32 text is removed, as in UTF-8" {
    const value = "aB3xdE6/gH9yjK2/mN5zpQ8/sT1wvW4/yZ7u";
    const texts = [_][]const u8{
        "{\"k\":\"aB3xdE6\\/gH9yjK2\\/mN5zpQ8\\/sT1wvW4\\/yZ7u\"}",
        "k=aB3xdE6%2FgH9yjK2%2FmN5zpQ8%2FsT1wvW4%2FyZ7u ",
        "<a b=\"aB3xdE6&#x2F;gH9yjK2&#47;mN5zpQ8&sol;sT1wvW4/yZ7u\">",
        "{\"k\":\"aB3xdE6\\u002FgH9yjK2\\u002fmN5zpQ8/sT1wvW4\\/yZ7u\"}",
    };
    const mask: [value.len]u8 = @splat('*');
    for ([_]match.Mode{ .whole, .runs }) |mode| {
        var set = try match.Set.init(testing.allocator, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        for (texts) |text| for ([_]struct { width: usize, at: usize }{ .{ .width = 1, .at = 0 }, .{ .width = 2, .at = 0 }, .{ .width = 2, .at = 1 }, .{ .width = 4, .at = 0 } }) |form| {
            const wide = try widened(testing.allocator, text, form.width, form.at);
            defer testing.allocator.free(wide);
            for ([_]usize{ 1, 7, 4096 }) |piece| {
                const got = try searchedEveryWay(&set, wide, piece);
                defer testing.allocator.free(got);
                // What comes before the value and after it is as it was; nothing of it is left.
                const start = form.width * std.mem.find(u8, text, "aB3x").?;
                const end = form.width * (std.mem.find(u8, text, "yZ7u").? + 4);
                try testing.expectEqualStrings(wide[0..start], got[0..start]);
                try testing.expectEqualStrings(wide[end..], got[end..]);
                for (got[start + form.at .. end - (form.width - 1 - form.at)]) |ch| try testing.expectEqual(@as(u8, '*'), ch);
            }
        };
    }
}

test "a value that holds the letters of an escape is removed from UTF-16 text as it stands, as from UTF-8" {
    const gpa = testing.allocator;
    const values = [_][]const u8{
        "Zq7pb%2Fkf0aN2uVx8Lp1",
        "pa\\tss-Wm6Hc4eLp1Vx8",
        "user:p%40ss@db.internal.example",
        "ab%2Fcd%2Fef%2Fgh%2Fij%2Fkl%2Fmn",
        "-----BEGIN KEY-----\\nMIIEvQ\\nIBADAN\\nBgkqhk\\nG9w0BA\\n-----END KEY-----",
        "Tom&amp;Jerry&lt;3&#47;4ever&more",
        // Line breaks as they are, which a reader of escapes leaves out.
        "-----BEGIN KEY-----\nMIIEvQ\nIBADAN\n-----END KEY-----",
    };
    for (values) |value| for ([_]match.Mode{ .runs, .whole }) |mode| {
        const mask: [96]u8 = @splat('*');
        var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = mask[0..value.len] }}, .{ .mode = mode });
        defer set.deinit(gpa);
        const text = try std.fmt.allocPrint(gpa, "{{\"echo\":\"{s}\"}}", .{value});
        defer gpa.free(text);
        for ([_]struct { width: usize, at: usize }{ .{ .width = 2, .at = 0 }, .{ .width = 2, .at = 1 }, .{ .width = 4, .at = 0 } }) |form| {
            const wide = try widened(gpa, text, form.width, form.at);
            defer gpa.free(wide);
            for ([_]usize{ 1, 7, 4096 }) |piece| {
                const got = searchedEveryWay(&set, wide, piece) catch |err| {
                    std.debug.print("{s} {t}\n", .{ value, mode });
                    return err;
                };
                defer gpa.free(got);
                for (text, 0..) |ch, i| {
                    const in = i >= 9 and i < 9 + value.len;
                    const want = if (in and ch != '\n') '*' else ch;
                    try testing.expectEqual(want, got[form.width * i + form.at]);
                }
            }
        }
    };
}

test "a value written in two nestings is removed with a zero byte right beside it" {
    const gpa = testing.allocator;
    const value = "dVzeQOq8Cc45vUJE/%25";
    const mask: [value.len]u8 = @splat('*');
    var written: std.ArrayList(u8) = .empty;
    defer written.deinit(gpa);
    for (value) |ch| try written.print(gpa, "\\u{{{x}}}", .{ch});
    for ([_]match.Mode{ .whole, .runs }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        for ([_][2][]const u8{ .{ "HOME=/root\x00C:\\", "0\x00LANG=C\x00" }, .{ "\x00", "\x00" }, .{ "k\x00\x00\x00", "0\x00\x00" } }) |beside| {
            const text = try std.mem.concat(gpa, u8, &.{ beside[0], written.items, beside[1] });
            defer gpa.free(text);
            for ([_]usize{ 1, 7, 4096 }) |piece| {
                const got = try searchedEveryWay(&set, text, piece);
                defer gpa.free(got);
                for (got[beside[0].len..][0..written.items.len]) |ch| try testing.expectEqual(@as(u8, '*'), ch);
            }
        }
    }
}

test "a backslash that only stands before a value takes no letter of it" {
    const gpa = testing.allocator;
    const value = "tW2FR/Qx=9kLp1/aZ";
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(gpa);
    // The value in a URL, each character of which another URL writes escaped, after `C:\\`.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "C:\\");
    for ("tW2FR%2FQx=9kLp1%2FaZ") |ch| try text.print(gpa, "%{X:0>2}", .{ch});
    for ([_]usize{ 1, 7, 4096 }) |piece| {
        const got = try searchedEveryWay(&set, text.items, piece);
        defer gpa.free(got);
        try testing.expectEqualStrings("C:\\", got[0..3]);
        for (got[3..]) |ch| try testing.expectEqual(@as(u8, '*'), ch);
    }
}

test "a value whose escape was itself half written as another reader's is removed" {
    const cases = [_]struct { value: []const u8, text: []const u8 }{
        // JSON in an HTML attribute: `\"`, whose quote HTML writes as a reference.
        .{ .value = "correct-horse\"battery-staple-9", .text = "<div p=\"{&quot;w&quot;:&quot;correct-horse\\&quot;battery-staple-9&quot;}\">" },
        .{ .value = "correct-horse\"battery-staple-9", .text = "<div p='{\"w\":\"correct-horse\\&#34;battery-staple-9\"}'>" },
        // JSON in a URL that kept its backslash.
        .{ .value = "correct-horse\"battery-staple-9", .text = "/s?w=correct-horse\\%22battery-staple-9" },
        // A percent sign as it is, and its digits written by JSON.
        .{ .value = "correct-horse/battery-staple-9", .text = "{\"w\":\"correct-horse%\\u0032Fbattery-staple-9\"}" },
        .{ .value = "correct-horse/battery-staple-9", .text = "{\"w\":\"correct-horse%2\\u0046battery-staple-9\"}" },
    };
    for (cases) |case| {
        const mask: [30]u8 = @splat('*');
        var set = try match.Set.init(testing.allocator, &.{.{ .value = case.value, .mask = mask[0..case.value.len] }}, .{ .mode = .whole });
        defer set.deinit(testing.allocator);
        for ([_]usize{ 1, 5, 4096 }) |piece| {
            const got = searchedEveryWay(&set, case.text, piece) catch |err| {
                std.debug.print("{s}\n", .{case.text});
                return err;
            };
            defer testing.allocator.free(got);
            try testing.expect(std.mem.find(u8, got, "horse") == null and std.mem.find(u8, got, "battery") == null);
        }
    }
}
