//! Removes secret values from a reply as it passes, without changing its length or its framing
//! (`secret-values`).
//!
//! A reply's bytes are of two kinds. Content is what the host sent as the body. Framing is what
//! HTTP adds around it, such as the size line of each chunk. A value can be cut by framing, so
//! the search runs over the content alone, and what it finds is replaced in place, in the bytes
//! as they came. Framing bytes pass as they are and stay where they were.
//!
//! The `Redactor` holds back the bytes a match could still cover: those at the end that could
//! start one, 11 at most when any 12 bytes in a row count, and the whole of a value being compared
//! when only whole values count. Everything before is handed on at once. Where a host ends what a
//! program acts on, a message or an event, a few such bytes go on too (`Redactor.letGo`): the
//! program would wait for the rest of it for as long as the host sends nothing more.
//!
//! The `Detector` is the same search over bytes that are not forwarded themselves: the decoded
//! copy of a compressed reply, or the body of a request, where placeholders are looked for.

const std = @import("std");
const forms = @import("forms.zig");
const match = @import("match.zig");
const unescape = @import("unescape.zig");
const scan = @import("scan.zig");

pub const Set = match.Set;

/// One removal, for the record. It names the secret and never holds a byte of its value.
pub const Removal = struct {
    secret: u32,
    kind: forms.Kind,
    /// Where in the content, and how many bytes.
    at: u64,
    len: u32,
};

pub const Removals = struct {
    list: [max]Removal = undefined,
    len: usize = 0,
    /// Removals past `max`, counted and not listed.
    more: u64 = 0,

    pub const max = 32;

    pub fn slice(r: *const Removals) []const Removal {
        return r.list[0..r.len];
    }

    pub fn count(r: *const Removals) u64 {
        return r.len + r.more;
    }

    /// Notes a removal found in a reader's view of the text: `len` bytes of the text at `at`. One
    /// that another reader's view gave already is the same removal.
    pub fn noteEscaped(r: *Removals, secret: u32, at: u64, len: u32) void {
        for (r.slice()) |x| {
            if (x.secret == secret and x.kind == .escaped and at >= x.at and at + len <= x.at + x.len) return;
        }
        r.note(secret, .escaped, at, len);
    }

    /// `merge`, without what lies in a removal of the same secret already here.
    pub fn mergeNew(r: *Removals, other: *const Removals) void {
        for (other.slice()) |x| {
            for (r.slice()) |y| {
                if (y.secret == x.secret and x.at >= y.at and x.at + x.len <= y.at + y.len) break;
            } else r.note(x.secret, x.kind, x.at, x.len);
        }
        r.more += other.more;
    }

    pub fn merge(r: *Removals, other: *const Removals) void {
        for (other.slice()) |x| r.note(x.secret, x.kind, x.at, x.len);
        r.more += other.more;
    }

    /// Notes that `len` bytes at `at` were found. Windows that touch or overlap are one removal.
    /// A value in base64 with no `+`, `/`, `-` or `_` in it reads the same in both alphabets:
    /// found as both, it is one removal.
    fn note(r: *Removals, secret: u32, kind: forms.Kind, at: u64, len: u32) void {
        if (r.len > 0) {
            const last = &r.list[r.len - 1];
            if (last.secret == secret and last.kind.isBase64() == kind.isBase64() and at >= last.at and at <= last.at + last.len) {
                last.len = @intCast(@max(last.at + last.len, at + len) - last.at);
                return;
            }
        }
        if (r.len == max) {
            r.more += 1;
            return;
        }
        r.list[r.len] = .{ .secret = secret, .kind = kind, .at = at, .len = len };
        r.len += 1;
    }
};

/// A run of held content bytes: where it starts in the content, and where it lies in the buffer.
/// One that is `apart` is not in the buffer (`Redactor.apart`): what is there from `off` on waits
/// for it.
const Extent = struct { at: u64, off: u32, len: u32, apart: bool = false };

/// What a search for `set` needs of a view of hex.
pub fn nearOf(set: *const Set) unescape.Near {
    return .{ .pairs = &set.table.pattern_bigrams, .span = set.holdMax() };
}

/// Forgets what `m` has under way: the bytes it is given next do not follow the last ones, and
/// no match crosses that place.
pub fn breakOff(m: *match.Matcher) void {
    m.tail_len = 0;
    m.trail_len = 0;
    if (match.isWhole(m.set.mode)) {
        for (m.verifiers) |*v| v.active = false;
    }
}

/// The first position of the stream that a match not yet whole may cover: what `m` was given
/// last could start one from there. `m.total` when it could not.
fn mayStartAt(m: *const match.Matcher) u64 {
    const set = m.set;
    var from = m.total;
    if (match.isWhole(set.mode)) {
        for (m.verifiers) |v| {
            if (v.active) from = @min(from, v.start);
        }
    }
    const tail = m.tail[0..m.tail_len];
    if (tail.len == 0 or !set.pending_bytes.isSet(tail[tail.len - 1])) return from;
    const w: usize = set.w;
    // The longest end of the tail that lies in a form with room for the rest of a window after it.
    // Every two bytes in a row of such an end stand so in a form, which few ends do.
    var longest: usize = 1;
    while (longest < tail.len and scan.hasPair(&set.table.pattern_bigrams, tail[tail.len - longest - 1], tail[tail.len - longest])) longest += 1;
    for (tail.len - longest..tail.len) |i| {
        const end = tail[i..];
        for (set.forms) |f| {
            const starts = if (match.isWhole(set.mode))
                std.mem.startsWith(u8, f.text, end)
            else
                std.mem.find(u8, f.text[0 .. f.text.len - (w - end.len)], end) != null;
            if (starts) return @min(from, m.total - end.len);
        }
    }
    return from;
}

/// How many characters that could be the start of a value go on with the message or the event they
/// end. Nearly every one ends with fewer. A program that is given 11 of a value guesses the next
/// one, and sees by what is replaced whether it did (`secret-values-v2`): it is never given so many.
pub const let_go_max = 5;

/// How many bytes at the end of what `m` was given a match not yet whole may cover.
fn waitingOf(m: *const match.Matcher) u64 {
    return m.total - mayStartAt(m);
}

/// Whether `text` ends with an empty line, which ends an event of a stream.
pub fn endsEventText(text: []const u8) bool {
    return std.mem.endsWith(u8, text, "\n\n") or std.mem.endsWith(u8, text, "\r\n\r\n") or std.mem.endsWith(u8, text, "\r\r");
}

pub const Redactor = struct {
    set: *const Set,
    m: match.Matcher,
    /// The same search over readers' views of the content (`escaped.zig`): one reader's, a
    /// second one's that reads an escape again inside the first's view (activated lazily once a
    /// nested-escape trigger appears), two hex views, and two that read text with zero bytes in
    /// it as it stands (activated at the first one). The last is of a second reader that reads an
    /// escape whose first byte is written as it is (activated once one may be).
    views: [view_count]View,
    /// Whether `views[1]` (nested escapes) has been activated; before activation it is identical
    /// to `views[0]` and skipped completely.
    nest_active: bool = false,
    /// Whether a zero byte came: before one, `views[4..6]` find nothing of their own.
    wide_active: bool = false,
    /// Whether an escape came whose first byte may be written as it is: before one, `views[6]` is
    /// the second reader's.
    left_active: bool = false,
    /// The last content bytes before the piece being searched, as they came: to tell whether a
    /// value's public prefix stood before a removal (`match.Set.publicBefore`).
    recent: [32]u8 = undefined,
    recent_len: usize = 0,
    /// The piece being searched, and where it starts in the content.
    piece: []const u8 = &.{},
    piece_at: u64 = 0,
    /// The bytes not handed on yet, framing and content, in the order they came.
    buf: []u8,
    len: usize = 0,
    extents: []Extent,
    n_ext: usize = 0,
    finished: bool = false,
    removals: Removals = .{},
    /// Content before this position went on though a match could still cover it (`letGo`).
    let_go: u64 = 0,
    /// A match covers content that waits and is not in `buf` (`apart`): it cannot be replaced.
    crossed: bool = false,
    /// A byte the matcher named was no longer held, and was not let go. `release` keeps every
    /// byte a match can reach, so this does not happen; if it did, the reply is cut.
    lost: bool = false,

    pub const Error = error{
        /// More is held back than the buffer takes: the reply's framing is made to hold content
        /// back without end. The reply is cut.
        HeldTooMuch,
    };

    const ViewByte = packed struct(u64) {
        from: u56,
        len: u7,
        escaped: bool,

        comptime {
            std.debug.assert(@sizeOf(ViewByte) == 8);
            std.debug.assert(unescape.Unescaper.text_per_byte <= std.math.maxInt(u7));
        }

        fn make(from: u64, to_pos: u64, escaped: bool) ViewByte {
            return .{
                .from = @intCast(from),
                .len = @intCast(to_pos - from),
                .escaped = escaped,
            };
        }

        fn to(b: ViewByte) u64 {
            return @as(u64, b.from) + b.len;
        }
    };

    /// The readers whose views are searched: one reader's, a second that reads an escape again
    /// inside the first's view, a reader of hex, and those of text in UTF-16 as it stands.
    const view_count = 7;
    const first_wide = 4;
    const view_options = [view_count]unescape.Options{ .{}, .{ .nest = true }, .{ .hex = true }, .{ .hex = true, .hex_odd = true }, .{ .zeros = .apart }, .{ .zeros = .as_is }, .{ .nest = true, .left = true } };

    fn isActive(r: *const Redactor, vi: usize) bool {
        return switch (vi) {
            0, 2, 3 => true,
            1 => r.nest_active,
            4, 5 => r.wide_active,
            else => r.left_active,
        };
    }

    /// One reader's view of the content and its search.
    const View = struct {
        const batch_len = 4096;

        un: unescape.Unescaper,
        vm: match.Matcher,
        /// For the last `map.len` bytes of the view: the content they came from.
        map: []ViewByte,
        total: u64 = 0,
        batch: [batch_len]u8 = undefined,
        len: usize = 0,

        fn init(set: *const Set, verifiers: []match.Verifier, map: []ViewByte, opts: unescape.Options) View {
            return .{ .un = .{ .opts = opts }, .vm = match.Matcher.init(set, verifiers), .map = map };
        }

        fn wipe(v: *View) void {
            std.crypto.secureZero(u8, &v.batch);
            std.crypto.secureZero(u8, &v.un.buf);
        }
    };

    /// What one view's unescaper gives, for that view.
    const ViewFeed = struct {
        r: *Redactor,
        v: *View,
        pub fn view(f: *ViewFeed, b: u8, from: u64, to_pos: u64, escaped: bool) void {
            const v = f.v;
            v.map[@intCast((v.total + v.len) & (v.map.len - 1))] = ViewByte.make(from, to_pos, escaped);
            v.batch[v.len] = b;
            v.len += 1;
            if (v.len == v.batch.len) f.r.flushView(v);
        }
        fn emitSlice(f: *ViewFeed, run: []const u8, from: u64, dropped: bool) void {
            const v = f.v;
            const m = v.map.len - 1;
            var k: usize = 0;
            while (k < run.len) {
                const n = @min(run.len - k, v.batch.len - v.len);
                const base_pos = v.total + v.len;
                for (0..n) |j| {
                    const at = from + k + j;
                    v.map[@intCast((base_pos + j) & m)] = ViewByte.make(at, at + 1, dropped and k + j == 0);
                }
                @memcpy(v.batch[v.len..][0..n], run[k..][0..n]);
                v.len += n;
                k += n;
                if (v.len == v.batch.len) f.r.flushView(v);
            }
        }
        pub fn viewRun(f: *ViewFeed, run: []const u8, from: u64, dropped: bool) void {
            // Any match completely inside `run[1..]` has zero escaped bytes and is ignored by
            // `ViewSink.mask` (handled directly by `r.m`). Feed only the leading and trailing
            // `holdMax` boundary margins when a plain run exceeds both margins.
            const margin = f.r.set.holdMax();
            if (run.len > 2 * margin + 1) {
                f.emitSlice(run[0..margin], from, dropped);
                f.skipped();
                const tail_off = run.len - (margin + 1);
                f.emitSlice(run[tail_off..], from + tail_off, false);
                return;
            }
            f.emitSlice(run, from, dropped);
        }
        /// The view goes on further in the content: no match holds what is left out.
        pub fn skipped(f: *ViewFeed) void {
            f.r.flushView(f.v);
            breakOff(&f.v.vm);
        }
    };

    /// Whether a second reader may read `pending ++ bytes` in another way than one does: the only
    /// case where `views[1]` (`nest = true`) can ever differ from `views[0]`.
    fn mayNest(pending: []const u8, bytes: []const u8) bool {
        if (pending.len > 0 and unescape.Unescaper.startsEscape(pending[0])) return true;
        return unescape.Unescaper.mayNest(bytes);
    }

    fn activateNest(r: *Redactor) void {
        r.followView(1, 0);
        r.nest_active = true;
    }

    /// Has view `to` go on from where view `from` is, which read all before it as `to` would have.
    fn followView(r: *Redactor, to: usize, from: usize) void {
        const v0 = &r.views[from];
        const v1 = &r.views[to];
        const opts = v1.un.opts;
        v1.un = v0.un;
        v1.un.opts = opts;
        v1.vm.follow(&v0.vm);
        v1.total = v0.total;
        v1.len = 0;
        const m = v0.map.len - 1;
        var pos = v0.vm.holdFrom();
        while (pos < v0.total) : (pos += 1) {
            const slot: usize = @intCast(pos & m);
            v1.map[slot] = v0.map[slot];
        }
    }

    /// Called before the piece that holds the first zero byte is searched.
    fn activateWide(r: *Redactor) void {
        r.followView(first_wide, 0);
        // What reads no escape read what the search of the bytes as they are did.
        const v = &r.views[first_wide + 1];
        v.un = .{ .opts = v.un.opts, .start = r.m.total };
        v.vm.follow(&r.m);
        v.total = r.m.total;
        v.len = 0;
        var pos = r.m.holdFrom();
        while (pos < v.total) : (pos += 1) v.map[@intCast(pos & (v.map.len - 1))] = ViewByte.make(pos, pos + 1, false);
        r.wide_active = true;
    }

    /// `feed_max` is the most bytes given between two calls of `consume`.
    pub fn init(gpa: std.mem.Allocator, set: *const Set, feed_max: usize) error{OutOfMemory}!Redactor {
        // What the view may hold back, in bytes of content: each byte of the view stands for at
        // most `text_per_byte`, and an escape may be under way.
        const hold = set.holdMax() * unescape.Unescaper.text_per_byte + unescape.Unescaper.buf_len;
        // Each held content byte may come with its own framing, at most `framing_per_byte`.
        const buf = try gpa.alloc(u8, feed_max + hold * (1 + framing_per_byte));
        errdefer gpa.free(buf);
        const extents = try gpa.alloc(Extent, hold + 2);
        errdefer gpa.free(extents);
        const n = set.forms.len;
        const verifiers = try gpa.alloc(match.Verifier, (1 + view_count) * n);
        errdefer gpa.free(verifiers);
        const map_len = std.math.ceilPowerOfTwoAssert(usize, set.holdMax() + View.batch_len + 64);
        const maps = try gpa.alloc(ViewByte, view_count * map_len);
        const near = nearOf(set);
        var views: [view_count]View = undefined;
        for (&views, view_options, 0..) |*v, opts, k| {
            v.* = View.init(set, verifiers[(1 + k) * n ..][0..n], maps[k * map_len ..][0..map_len], opts);
            if (opts.hex) v.un.opts.near = near;
        }
        return .{
            .set = set,
            .m = match.Matcher.init(set, verifiers[0..n]),
            .views = views,
            .buf = buf,
            .extents = extents,
        };
    }

    /// The most framing the redactor accepts between two content bytes it holds: a chunk's
    /// ending and the next chunk's size line.
    pub const framing_per_byte = 32;

    pub fn deinit(r: *Redactor, gpa: std.mem.Allocator) void {
        // What is still held may be a value, or part of one.
        std.crypto.secureZero(u8, r.buf);
        for (&r.views) |*v| v.wipe();
        gpa.free(r.buf);
        gpa.free(r.extents);
        gpa.free(r.m.verifiers.ptr[0 .. (1 + view_count) * r.set.forms.len]);
        gpa.free(r.views[0].map.ptr[0 .. view_count * r.views[0].map.len]);
        r.* = undefined;
    }

    /// Starts again for another reply on the same connection.
    pub fn reset(r: *Redactor) void {
        std.crypto.secureZero(u8, r.buf[0..r.len]);
        r.m = match.Matcher.init(r.set, r.m.verifiers);
        for (&r.views) |*v| {
            v.wipe();
            v.* = View.init(r.set, v.vm.verifiers, v.map, v.un.opts);
        }
        r.nest_active = false;
        r.wide_active = false;
        r.left_active = false;
        r.recent_len = 0;
        r.len = 0;
        r.n_ext = 0;
        r.finished = false;
        r.removals = .{};
        r.let_go = 0;
        r.crossed = false;
        r.lost = false;
    }

    /// Takes bytes of framing: they are forwarded as they are, after everything before them.
    pub fn framing(r: *Redactor, bytes: []const u8) Error!void {
        if (bytes.len > r.buf.len - r.len) return error.HeldTooMuch;
        @memcpy(r.buf[r.len..][0..bytes.len], bytes);
        r.len += bytes.len;
    }

    /// Takes bytes of content.
    pub fn content(r: *Redactor, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        if (bytes.len > r.buf.len - r.len) return error.HeldTooMuch;
        const off: u32 = @intCast(r.len);
        @memcpy(r.buf[r.len..][0..bytes.len], bytes);
        r.len += bytes.len;
        const at = r.m.total;
        const last: ?*const Extent = if (r.n_ext > 0) &r.extents[r.n_ext - 1] else null;
        if (if (last) |e| !e.apart and e.off + e.len == off else false) {
            r.extents[r.n_ext - 1].len += @intCast(bytes.len);
        } else {
            if (r.n_ext == r.extents.len) return error.HeldTooMuch;
            r.extents[r.n_ext] = .{ .at = at, .off = off, .len = @intCast(bytes.len) };
            r.n_ext += 1;
        }
        try r.search(bytes);
    }

    /// Takes content that reaches the program in another way, in the last `wire` bytes given to
    /// `framing` when it `waits`: they are then held as long as a match may cover the content.
    /// `crossed` says that one does. A match may start in it and end in what comes next.
    pub fn apart(r: *Redactor, bytes: []const u8, wire: usize, waits: bool) Error!void {
        if (bytes.len == 0) return;
        r.let_go = r.m.total + bytes.len;
        if (waits) {
            if (r.n_ext == r.extents.len) return error.HeldTooMuch;
            r.extents[r.n_ext] = .{ .at = r.m.total, .off = @intCast(r.len - wire), .len = @intCast(bytes.len), .apart = true };
            r.n_ext += 1;
        }
        try r.search(bytes);
    }

    /// Forgets every match under way, and lets go of all that is held: what comes next does not
    /// follow what came.
    pub fn restart(r: *Redactor) void {
        r.passOn();
        breakOff(&r.m);
        for (&r.views, 0..) |*v, vi| {
            if (!r.isActive(vi)) continue;
            var f: ViewFeed = .{ .r = r, .v = v };
            v.un.finish(&f);
            r.flushView(v);
            breakOff(&v.vm);
            v.un = .{ .opts = v.un.opts, .start = r.m.total };
        }
    }

    /// Whether content that is not in `buf` waits.
    pub fn holdsApart(r: *const Redactor) bool {
        return for (r.extents[0..r.n_ext]) |e| {
            if (e.apart) break true;
        } else false;
    }

    /// Searches the next bytes of content.
    fn search(r: *Redactor, bytes: []const u8) Error!void {
        const at = r.m.total;
        // The search reads the bytes as they came; the changes go to the copy in `buf`.
        r.piece = bytes;
        r.piece_at = at;
        if (!r.wide_active and std.mem.findScalar(u8, bytes, 0) != null) r.activateWide();
        r.m.feed(bytes, r);
        if (!r.nest_active and mayNest(r.views[0].un.buf[0..r.views[0].un.len], bytes)) {
            r.activateNest();
        }
        if (!r.left_active) {
            const second = &r.views[if (r.nest_active) 1 else 0];
            if (unescape.Unescaper.mayBeLeft(second.un.buf[0..second.un.len], bytes)) {
                r.followView(6, if (r.nest_active) 1 else 0);
                r.left_active = true;
            }
        }
        for (&r.views, 0..) |*v, vi| {
            if (!r.isActive(vi)) continue;
            var f: ViewFeed = .{ .r = r, .v = v };
            v.un.feed(bytes, &f);
            r.flushView(v);
        }
        r.release();
        if (r.lost) return error.HeldTooMuch;
        // What the next piece's search may look back at.
        const keep_old = @min(r.recent_len, r.recent.len -| bytes.len);
        std.mem.copyForwards(u8, r.recent[0..keep_old], r.recent[r.recent_len - keep_old .. r.recent_len]);
        const take = @min(bytes.len, r.recent.len - keep_old);
        @memcpy(r.recent[keep_old..][0..take], bytes[bytes.len - take ..]);
        r.recent_len = keep_old + take;
        r.piece = &.{};
    }

    /// The content byte at `q` as it came, when the current piece or the bytes before it hold it.
    pub fn byteAt(r: *const Redactor, q: u64) ?u8 {
        if (q >= r.piece_at) {
            const i = q - r.piece_at;
            return if (i < r.piece.len) r.piece[@intCast(i)] else null;
        }
        const back = r.piece_at - q;
        if (back > r.recent_len) return null;
        return r.recent[r.recent_len - @as(usize, @intCast(back))];
    }

    /// How many characters at the end of the content could be the start of a value, as the search
    /// that finds the most of them reads it.
    pub fn waiting(r: *const Redactor) u64 {
        var most = waitingOf(&r.m);
        for (&r.views, 0..) |*v, vi| {
            if (r.isActive(vi)) most = @max(most, waitingOf(&v.vm) + @intFromBool(v.un.pending()));
        }
        return most;
    }

    /// The host ended what a program acts on, a message or an event: what is held of it goes on
    /// now, unless more than `let_go_max` characters of it could be the start of a value. The
    /// search goes on over it all the same: a match that started in what went and ends in what
    /// comes next has the rest of it replaced.
    pub fn letGo(r: *Redactor) void {
        if (r.waiting() <= let_go_max) r.passOn();
    }

    /// Lets go of all that is held.
    pub fn passOn(r: *Redactor) void {
        r.let_go = r.m.total;
        r.n_ext = 0;
    }

    /// Whether the content so far ends with an event of a stream.
    pub fn endsEvent(r: *const Redactor) bool {
        return endsEventText(r.recent[0..r.recent_len]);
    }

    /// Nothing more comes: everything held is final.
    pub fn finish(r: *Redactor) void {
        for (&r.views, 0..) |*v, vi| {
            if (!r.isActive(vi)) continue;
            var f: ViewFeed = .{ .r = r, .v = v };
            v.un.finish(&f);
            r.flushView(v);
        }
        r.finished = true;
        r.n_ext = 0;
    }

    fn flushView(r: *Redactor, v: *View) void {
        if (v.len == 0) return;
        var sink: ViewSink = .{ .r = r, .v = v };
        const n = v.len;
        v.vm.feed(v.batch[0..n], &sink);
        v.total += n;
        v.len = 0;
        std.crypto.secureZero(u8, v.batch[0..n]);
    }

    /// The first content byte a view's search may still name.
    fn viewFloor(r: *const Redactor) u64 {
        var floor: u64 = std.math.maxInt(u64);
        for (&r.views, 0..) |*v, vi| {
            if (!r.isActive(vi)) continue;
            if (v.un.pending()) floor = @min(floor, v.un.start);
            const vh = mayStartAt(&v.vm);
            if (vh < v.total) floor = @min(floor, @as(u64, v.map[@intCast(vh & (v.map.len - 1))].from));
        }
        return floor;
    }

    /// The first content byte the search of the bytes as they are may still name: the base64
    /// character before a core holds bits of the value too, so it waits with what follows it.
    fn plainFloor(r: *const Redactor) u64 {
        const from = mayStartAt(&r.m);
        if (from == 0) return 0;
        const before = r.byteAt(from - 1) orelse return from - 1;
        for (r.set.forms) |*f| {
            if (f.lead_bits != 0 and forms.sextet(before, f.kind.isUrl()) != null) return from - 1;
        }
        return from;
    }

    /// Forgets the extents before the first position that can still change.
    fn release(r: *Redactor) void {
        const from = @min(r.plainFloor(), r.viewFloor());
        var drop: usize = 0;
        while (drop < r.n_ext) : (drop += 1) {
            const e = &r.extents[drop];
            if (e.at + e.len > from) {
                if (e.at < from) {
                    const cut: u32 = @intCast(from - e.at);
                    e.at += cut;
                    if (!e.apart) e.off += cut;
                    e.len -= cut;
                }
                break;
            }
        }
        if (drop > 0) {
            std.mem.copyForwards(Extent, r.extents[0 .. r.n_ext - drop], r.extents[drop..r.n_ext]);
            r.n_ext -= drop;
        }
    }

    /// The bytes that can be forwarded now. They stay valid until `consume`.
    pub fn ready(r: *const Redactor) []const u8 {
        if (r.finished or r.n_ext == 0) return r.buf[0..r.len];
        return r.buf[0..r.extents[0].off];
    }

    /// Says that the first `n` bytes of `ready` were forwarded.
    pub fn consume(r: *Redactor, n: usize) void {
        std.debug.assert(n <= r.ready().len);
        const held = r.len - n;
        std.mem.copyForwards(u8, r.buf[0..held], r.buf[n..r.len]);
        // What is still held may be part of a value: the copy it left behind is wiped. The rest
        // of what was vacated held bytes that were forwarded, and needs no wiping.
        std.crypto.secureZero(u8, r.buf[@max(held, n)..r.len]);
        r.len = held;
        for (r.extents[0..r.n_ext]) |*e| e.off -= @intCast(n);
    }

    /// A match names the content byte at `at`, which is not held.
    fn notHeld(r: *Redactor, at: u64) void {
        if (at >= r.let_go) r.lost = true;
    }

    /// Where the content byte at `at` lies in `buf`, when it is still held.
    fn locate(r: *Redactor, at: u64) ?*u8 {
        var i = r.n_ext;
        while (i > 0) {
            i -= 1;
            const e = r.extents[i];
            if (e.apart) {
                if (at >= e.at and at < e.at + e.len) r.crossed = true;
                continue;
            }
            if (at >= e.at and at < e.at + e.len) return &r.buf[e.off + @as(usize, @intCast(at - e.at))];
        }
        return null;
    }

    // What the matcher calls.

    pub fn mask(r: *Redactor, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &r.set.forms[form];
        for (0..len) |i| {
            const p = r.locate(at + i) orelse {
                r.notHeld(at + i);
                continue;
            };
            p.* = f.mask[offset + i];
        }
        const public = r.set.publicBefore(form, offset, at, r);
        r.removals.note(f.secret, f.kind, at - public, len + public);
    }

    pub fn lead(r: *Redactor, at: u64, form: u32) void {
        const p = r.locate(at) orelse return;
        if (forms.fixLead(&r.set.forms[form], p.*)) |c| p.* = c;
    }

    pub fn trail(r: *Redactor, at: u64, form: u32) void {
        const p = r.locate(at) orelse return;
        if (forms.fixTrail(&r.set.forms[form], p.*)) |c| p.* = c;
    }

    /// What the view's search calls. A match with no byte from an escape is the value as it is,
    /// which `m` replaces; one with such a byte is written `*` over the content it came from,
    /// line breaks left where they are.
    const ViewSink = struct {
        r: *Redactor,
        v: *View,

        pub fn mask(s: *ViewSink, at: u64, form: u32, offset: u32, len: u32) void {
            _ = offset;
            const r = s.r;
            const map = s.v.map;
            const m = map.len - 1;
            var any = false;
            var i = at;
            while (i < at + len) : (i += 1) {
                if (map[@intCast(i & m)].escaped) any = true;
            }
            if (!any) return;
            const from: u64 = map[@intCast(at & m)].from;
            const to: u64 = map[@intCast((at + len - 1) & m)].to();
            var c = from;
            while (c < to) : (c += 1) {
                const p = r.locate(c) orelse {
                    r.notHeld(c);
                    continue;
                };
                if (p.* != '\r' and p.* != '\n') p.* = '*';
            }
            r.removals.noteEscaped(r.set.forms[form].secret, from, @intCast(to - from));
        }
        pub fn lead(_: *ViewSink, _: u64, _: u32) void {}
        pub fn trail(_: *ViewSink, _: u64, _: u32) void {}
    };
};

/// Searches bytes that are read and not forwarded themselves.
pub const Detector = struct {
    set: *const Set,
    m: match.Matcher,
    found: Removals = .{},

    pub fn init(gpa: std.mem.Allocator, set: *const Set) error{OutOfMemory}!Detector {
        const verifiers = try gpa.alloc(match.Verifier, set.forms.len);
        return .{ .set = set, .m = match.Matcher.init(set, verifiers) };
    }

    pub fn deinit(d: *Detector, gpa: std.mem.Allocator) void {
        gpa.free(d.m.verifiers);
        d.* = undefined;
    }

    pub fn reset(d: *Detector) void {
        d.m = match.Matcher.init(d.set, d.m.verifiers);
        d.found = .{};
    }

    pub fn feed(d: *Detector, bytes: []const u8) void {
        d.m.feed(bytes, d);
    }

    /// Whether what was read so far ends with what could be the start of a match.
    pub fn pending(d: *const Detector) bool {
        return d.m.pending();
    }

    /// How many bytes at its end could be.
    pub fn waiting(d: *const Detector) u64 {
        return waitingOf(&d.m);
    }

    pub fn mask(d: *Detector, at: u64, form: u32, offset: u32, len: u32) void {
        _ = offset;
        const f = &d.set.forms[form];
        d.found.note(f.secret, f.kind, at, len);
    }
    pub fn lead(_: *Detector, _: u64, _: u32) void {}
    pub fn trail(_: *Detector, _: u64, _: u32) void {}
};

/// Replaces every match in `text` in place, as one piece: a reply's headers, read whole.
pub fn redactWhole(gpa: std.mem.Allocator, set: *const Set, text: []u8, removals: *Removals) error{OutOfMemory}!void {
    if (text.len == 0) return;
    var stack_verifiers: [64]match.Verifier = undefined;
    const heap_verifiers = if (set.forms.len <= stack_verifiers.len) null else try gpa.alloc(match.Verifier, set.forms.len);
    defer if (heap_verifiers) |hv| gpa.free(hv);
    const verifiers = heap_verifiers orelse stack_verifiers[0..set.forms.len];
    if (text.len <= 8192) return @call(.never_inline, redactWholeStack, .{ set, verifiers, text, removals });
    const original = try gpa.dupe(u8, text);
    defer {
        std.crypto.secureZero(u8, original);
        gpa.free(original);
    }
    redactWholeCopy(set, verifiers, original, text, removals);
}

/// Replaces in `text` every match of `original`, which is `text` before parts of it were replaced.
pub fn redactWholeFrom(gpa: std.mem.Allocator, set: *const Set, original: []const u8, text: []u8, removals: *Removals) error{OutOfMemory}!void {
    std.debug.assert(original.len == text.len);
    const verifiers = try gpa.alloc(match.Verifier, set.forms.len);
    defer gpa.free(verifiers);
    redactWholeCopy(set, verifiers, original, text, removals);
}

fn redactWholeStack(set: *const Set, verifiers: []match.Verifier, text: []u8, removals: *Removals) void {
    var stack_orig: [8192]u8 = undefined;
    const original = stack_orig[0..text.len];
    @memcpy(original, text);
    defer std.crypto.secureZero(u8, original);
    redactWholeCopy(set, verifiers, original, text, removals);
}

fn redactWholeCopy(set: *const Set, verifiers: []match.Verifier, original: []const u8, text: []u8, removals: *Removals) void {
    var m = match.Matcher.init(set, verifiers);
    var sink: InPlace = .{ .set = set, .text = text, .removals = removals };
    m.feed(original, &sink);
}

const InPlace = struct {
    set: *const Set,
    text: []u8,
    removals: *Removals,

    pub fn mask(p: *InPlace, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &p.set.forms[form];
        @memcpy(p.text[@intCast(at)..][0..len], f.mask[offset..][0..len]);
        const public = p.set.publicBefore(form, offset, at, p);
        p.removals.note(f.secret, f.kind, at - public, len + public);
    }
    pub fn byteAt(p: *const InPlace, q: u64) ?u8 {
        return if (q < p.text.len) p.text[@intCast(q)] else null;
    }
    pub fn lead(p: *InPlace, at: u64, form: u32) void {
        if (forms.fixLead(&p.set.forms[form], p.text[@intCast(at)])) |c| p.text[@intCast(at)] = c;
    }
    pub fn trail(p: *InPlace, at: u64, form: u32) void {
        if (forms.fixTrail(&p.set.forms[form], p.text[@intCast(at)])) |c| p.text[@intCast(at)] = c;
    }
};

const testing = std.testing;

/// Sends `wire` through a redactor in pieces. `is_content[i]` says whether byte `i` is content.
/// Returns what came out, and checks that nothing is forwarded while a match could cover it.
fn through(set: *const Set, wire: []const u8, is_content: []const bool, rnd: std.Random, max_piece: usize, out: *std.ArrayList(u8), removals: ?*Removals) !void {
    var r = try Redactor.init(testing.allocator, set, 64);
    defer r.deinit(testing.allocator);
    out.clearRetainingCapacity();
    var at: usize = 0;
    while (at < wire.len) {
        // A piece of bytes of one kind.
        var n: usize = 1;
        const limit = @min(wire.len - at, 1 + rnd.uintLessThan(usize, @min(max_piece, 64)));
        while (n < limit and is_content[at + n] == is_content[at]) n += 1;
        if (is_content[at]) try r.content(wire[at..][0..n]) else try r.framing(wire[at..][0..n]);
        at += n;
        if (rnd.boolean()) {
            const ready = r.ready();
            const take = if (ready.len == 0) 0 else rnd.uintAtMost(usize, ready.len);
            try out.appendSlice(testing.allocator, ready[0..take]);
            r.consume(take);
        }
    }
    r.finish();
    try out.appendSlice(testing.allocator, r.ready());
    r.consume(r.ready().len);
    if (removals) |dst| dst.* = r.removals;
}

test "a value cut by chunk framing is replaced, and the framing stays where it was" {
    const value = "sk-ant-" ++ "api03-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP";
    const mask_ = comptime blk: {
        var m: [value.len]u8 = @splat('#');
        @memcpy(m[0..13], value[0..13]);
        break :blk m;
    };
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(21);
    const rnd = prng.random();
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);

        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(testing.allocator);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(testing.allocator);
        var kinds: std.ArrayList(bool) = .empty;
        defer kinds.deinit(testing.allocator);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);

        const body = "{\"token\":\"" ++ value ++ "\",\"n\":1}";
        const clean = "{\"token\":\"" ++ mask_ ++ "\",\"n\":1}";
        for (0..300) |_| {
            wire.clearRetainingCapacity();
            want.clearRetainingCapacity();
            kinds.clearRetainingCapacity();
            // The body in chunks of 1 to 9 bytes, each with its size line and its ending.
            var at: usize = 0;
            while (at < body.len) {
                const n = @min(body.len - at, 1 + rnd.uintLessThan(usize, 9));
                var line: [8]u8 = undefined;
                const head = std.fmt.bufPrint(&line, "{x}\r\n", .{n}) catch unreachable;
                try wire.appendSlice(testing.allocator, head);
                try want.appendSlice(testing.allocator, head);
                try kinds.appendNTimes(testing.allocator, false, head.len);
                try wire.appendSlice(testing.allocator, body[at..][0..n]);
                try want.appendSlice(testing.allocator, clean[at..][0..n]);
                try kinds.appendNTimes(testing.allocator, true, n);
                try wire.appendSlice(testing.allocator, "\r\n");
                try want.appendSlice(testing.allocator, "\r\n");
                try kinds.appendNTimes(testing.allocator, false, 2);
                at += n;
            }
            try wire.appendSlice(testing.allocator, "0\r\n\r\n");
            try want.appendSlice(testing.allocator, "0\r\n\r\n");
            try kinds.appendNTimes(testing.allocator, false, 5);

            var removals: Removals = .{};
            try through(&set, wire.items, kinds.items, rnd, 40, &out, &removals);
            try testing.expectEqualStrings(want.items, out.items);
            try testing.expectEqual(@as(u64, 1), removals.count());
            try testing.expectEqual(@as(u64, 10), removals.list[0].at);
            try testing.expectEqual(@as(u32, value.len), removals.list[0].len);
        }
    }
}

test "a reply with no value in it comes out byte for byte" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask_: [value.len]u8 = @splat('x');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(22);
    const rnd = prng.random();
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var wire: [3000]u8 = undefined;
        var kinds: [3000]bool = undefined;
        for (0..200) |_| {
            // Bytes from the value's own alphabet, so partial matches start all the time.
            for (&wire) |*b| b.* = value[rnd.uintLessThan(usize, value.len)];
            for (&kinds) |*k| k.* = rnd.uintLessThan(u8, 8) != 0;
            var removals: Removals = .{};
            try through(&set, &wire, &kinds, rnd, 64, &out, &removals);
            try testing.expectEqualSlices(u8, &wire, out.items);
            try testing.expectEqual(@as(u64, 0), removals.count());
        }
    }
}

test "nothing of a value is forwarded before the whole of it was seen" {
    const value = "0123456789abcdefghijklmnopqrstuvwxyz";
    const mask_: [value.len]u8 = @splat('-');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var r = try Redactor.init(testing.allocator, &set, 64);
        defer r.deinit(testing.allocator);
        try r.content("head ");
        // The value one byte at a time: at no moment do the bytes ready to go hold 12 of its
        // bytes in a row, or in `whole` any of it.
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(testing.allocator);
        for (value) |b| {
            try r.content(&.{b});
            try seen.appendSlice(testing.allocator, r.ready());
            r.consume(r.ready().len);
            var i: usize = 0;
            while (i + 12 <= value.len) : (i += 1) {
                try testing.expect(std.mem.find(u8, seen.items, value[i..][0..12]) == null);
            }
        }
        try r.content(" tail");
        r.finish();
        try seen.appendSlice(testing.allocator, r.ready());
        try testing.expectEqualStrings("head " ++ mask_ ++ " tail", seen.items);
    }
}

test "headers read whole: a value in a header is replaced in place" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask_: [value.len]u8 = @splat('x');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .runs });
    defer set.deinit(testing.allocator);
    var head = ("HTTP/1.1 200 OK\r\nx-echo-token: " ++ value ++ "\r\ncontent-length: 2\r\n\r\n").*;
    var removals: Removals = .{};
    try redactWhole(testing.allocator, &set, &head, &removals);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nx-echo-token: " ++ mask_ ++ "\r\ncontent-length: 2\r\n\r\n", &head);
    try testing.expectEqual(@as(u64, 1), removals.count());
}

test "framing made to hold content back without end is refused" {
    const value = "0123456789abcdefghijklmnopqrstuvwxyz";
    const mask_: [value.len]u8 = @splat('-');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .whole });
    defer set.deinit(testing.allocator);
    var r = try Redactor.init(testing.allocator, &set, 16);
    defer r.deinit(testing.allocator);
    // The start of the value keeps everything after it held; framing then piles up.
    try r.content(value[0..20]);
    var failed = false;
    for (0..10_000) |_| {
        r.framing("1;padding-padding-padding-padding\r\n") catch {
            failed = true;
            break;
        };
    }
    try testing.expect(failed);
}

/// Calls `check(set, text, rnd)` with texts full of hex digits, some of them a value or a part of
/// one with some of its bytes in hex, in both modes.
pub fn eachHexText(check: anytype) !void {
    const value = "sk-ant-api03-R3alV4lue-9fKq27LmZx0pQwErTyUiOpAsDf";
    const mask_: [value.len]u8 = @splat('*');
    var prng = std.Random.DefaultPrng.init(0x4e6561);
    const rnd = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for ([_]match.Mode{ .runs, .whole }) |mode| {
        var set = try Set.init(testing.allocator, &.{.{ .value = value, .mask = &mask_ }}, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        for (0..400) |_| {
            text.clearRetainingCapacity();
            while (text.items.len < 6000) switch (rnd.uintLessThan(u8, 6)) {
                0 => try text.appendNTimes(testing.allocator, 'z', rnd.uintLessThan(usize, 900)),
                1 => try text.appendSlice(testing.allocator, " the added face of 1234, "),
                2 => for (0..rnd.uintLessThan(usize, 12)) |_| try text.append(testing.allocator, "0123456789abcdefABCDEF"[rnd.uintLessThan(usize, 22)]),
                3 => for (0..rnd.uintLessThan(usize, 300)) |_| try text.append(testing.allocator, "0123456789abcdef"[rnd.uintLessThan(usize, 16)]),
                else => {
                    const whole = rnd.boolean();
                    const from = if (whole) 0 else rnd.uintLessThan(usize, value.len);
                    const to = if (whole) value.len else from + rnd.uintAtMost(usize, value.len - from);
                    const in_hex = rnd.uintLessThan(u8, 5);
                    for (value[from..to]) |b| {
                        if (rnd.uintLessThan(u8, 4) < in_hex) {
                            try text.print(testing.allocator, "{x:0>2}", .{b});
                        } else try text.append(testing.allocator, b);
                    }
                },
            };
            try check(&set, text.items, rnd);
        }
    }
}

test "the hex views remove what they remove when every byte is read" {
    try eachHexText(struct {
        fn check(set: *const Set, text: []const u8, rnd: std.Random) !void {
            var outs: [2]std.ArrayList(u8) = @splat(.empty);
            defer for (&outs) |*o| o.deinit(testing.allocator);
            var near = try Redactor.init(testing.allocator, set, 4096);
            defer near.deinit(testing.allocator);
            var all = try Redactor.init(testing.allocator, set, 4096);
            defer all.deinit(testing.allocator);
            for (&all.views) |*v| v.un.opts.near = null;
            var at: usize = 0;
            while (at < text.len) {
                const n = @min(text.len - at, 1 + rnd.uintLessThan(usize, 2500));
                for ([_]*Redactor{ &near, &all }, &outs) |r, *out| {
                    try r.content(text[at..][0..n]);
                    try out.appendSlice(testing.allocator, r.ready());
                    r.consume(r.ready().len);
                }
                at += n;
                // What is held back is the same too: no byte goes on sooner or later.
                try testing.expectEqualStrings(outs[1].items, outs[0].items);
            }
            for ([_]*Redactor{ &near, &all }, &outs) |r, *out| {
                r.finish();
                try out.appendSlice(testing.allocator, r.ready());
                r.consume(r.ready().len);
            }
            try testing.expectEqualStrings(outs[1].items, outs[0].items);
            try testing.expectEqualDeep(all.removals.slice(), near.removals.slice());
            try testing.expectEqual(all.removals.more, near.removals.more);
        }
    }.check);
}

test "text that comes in pieces is changed as the same text in one piece, whatever a value is written in" {
    const gpa = testing.allocator;
    const value = "Zq7/b+3kRf0 aN2u=Vx8&Lp1\\Hc4e%Wm6";
    const mask_: [value.len]u8 = @splat('*');
    var prng = std.Random.DefaultPrng.init(0x9ece5);
    const rnd = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var held: std.ArrayList(u8) = .empty;
    defer held.deinit(gpa);
    const escaped = @import("escaped.zig");
    for ([_]match.Mode{ .runs, .whole }) |mode| {
        var set = try Set.init(gpa, &.{.{ .value = value, .mask = &mask_ }}, .{ .mode = mode });
        defer set.deinit(gpa);
        var whole = try Redactor.init(gpa, &set, 8192);
        defer whole.deinit(gpa);
        var pieces = try Redactor.init(gpa, &set, 8192);
        defer pieces.deinit(gpa);
        for (0..1500) |_| {
            text.clearRetainingCapacity();
            while (text.items.len < 700) {
                const full = rnd.uintLessThan(u8, 3) != 0;
                const from = if (full) 0 else rnd.uintLessThan(usize, value.len);
                const to = if (full) value.len else from + rnd.uintAtMost(usize, value.len - from);
                const part = value[from..to];
                switch (rnd.uintLessThan(u8, 8)) {
                    0 => for (0..rnd.uintLessThan(usize, 20)) |_| try text.append(gpa, value[rnd.uintLessThan(usize, value.len)]),
                    1 => try text.appendSlice(gpa, "\r\n\r\ndata: "),
                    2 => try text.appendSlice(gpa, part),
                    3 => for (part) |b| if (rnd.boolean()) try text.print(gpa, "%{X:0>2}", .{b}) else try text.append(gpa, b),
                    4 => for (part) |b| if (rnd.boolean()) try text.print(gpa, "\\u{x:0>4}", .{b}) else try text.append(gpa, b),
                    5 => for (part) |b| try text.print(gpa, "{x:0>2}", .{b}),
                    6 => for (part) |b| if (b == '%' or b == '\\' or b == '&') try text.print(gpa, "\\u0025{X:0>2}", .{b}) else try text.append(gpa, b),
                    else => {
                        var plain: [80]u8 = undefined;
                        const before = rnd.uintLessThan(usize, 5);
                        rnd.bytes(plain[0..before]);
                        @memcpy(plain[before..][0..part.len], part);
                        var enc: [120]u8 = undefined;
                        try text.appendSlice(gpa, std.base64.standard.Encoder.encode(&enc, plain[0 .. before + part.len]));
                    },
                }
            }
            whole.reset();
            try whole.content(text.items);
            whole.finish();
            // Text held whole is searched one way after the other: this search misses nothing of
            // what those find.
            held.clearRetainingCapacity();
            try held.appendSlice(gpa, text.items);
            var removals: Removals = .{};
            try escaped.redactAll(gpa, &set, held.items, &removals, .{});
            for (text.items, whole.ready(), held.items, 0..) |was, a, b, at| {
                if (b == was or a != was or std.mem.findScalar(u8, "Kioq*", was) != null) continue;
                // It writes over the `data: ` between two parts of a value too, which holds none.
                const word = "data: ";
                const from = at -| (word.len - 1);
                try testing.expect(std.mem.find(u8, text.items[from..@min(at + word.len, text.items.len)], word) != null);
            }
            pieces.reset();
            out.clearRetainingCapacity();
            var at: usize = 0;
            while (at < text.items.len) {
                const n = @min(text.items.len - at, 1 + rnd.uintLessThan(usize, 40));
                try pieces.content(text.items[at..][0..n]);
                at += n;
                try out.appendSlice(gpa, pieces.ready());
                pieces.consume(pieces.ready().len);
            }
            pieces.finish();
            try out.appendSlice(gpa, pieces.ready());
            pieces.consume(pieces.ready().len);
            // The same bytes are replaced. By which of the masks may differ, where two searches
            // find the same bytes: the last to finish writes over the other.
            try testing.expectEqual(whole.ready().len, out.items.len);
            for (text.items, whole.ready(), out.items) |was, a, b| {
                if ((a == was) == (b == was)) continue;
                // The mask in base64, which may be the byte that was there.
                try testing.expect(std.mem.findScalar(u8, "Kioq*", was) != null);
            }
            whole.consume(whole.ready().len);
        }
    }
}
