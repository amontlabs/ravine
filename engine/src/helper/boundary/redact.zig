//! Removes secret values from a reply as it passes, without changing its length or its framing
//! (`secret-values`).
//!
//! A reply's bytes are of two kinds. Content is what the host sent as the body. Framing is what
//! HTTP adds around it, such as the size line of each chunk. A value can be cut by framing, so
//! the search runs over the content alone, and what it finds is replaced in place, in the bytes
//! as they came. Framing bytes pass as they are and stay where they were.
//!
//! The `Redactor` holds back the bytes a match could still cover: the last 12 content bytes when
//! any 12 bytes in a row count, and the whole of a value being compared when only whole values
//! count. Everything before is handed on at once.
//!
//! How many bytes wait never depends on whether they look like the start of a value. A program
//! can have a host send back what it guesses, and would see by what waits how many characters of
//! its guess are right: it would read the value one character at a time (`secret-values-v2`).
//!
//! Where a host ends what a program acts on, a message or an event, what waits goes on after
//! `end_wait_ms` when nothing follows it (`Redactor.endMessage`): a program that answers before
//! its host says more would else wait for ever. Every piece of a compressed reply does (`guard.zig`).
//!
//! The `Detector` is the same search over bytes that are not forwarded themselves: the decoded
//! copy of a compressed reply, or the body of a request, where placeholders are looked for.

const std = @import("std");
const forms = @import("forms.zig");
const match = @import("match.zig");
const scan = @import("scan.zig");
const wide_options = @import("escaped.zig").wide_options;
const unescape = @import("unescape.zig");
const wide = @import("wide.zig");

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
    /// The last of those: what touches it is the same removal.
    past: ?Removal = null,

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
        for ([_][]const Removal{ r.slice(), if (r.past) |*p| p[0..1] else &.{} }) |list| for (list) |x| {
            if (x.secret == secret and x.kind.isEscaped() and at >= x.at and at + len <= x.at + x.len) return;
        };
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

    /// Notes that `len` bytes at `at` were found. Windows that touch or overlap are one removal,
    /// until they are longer than its `len` can say: the window past that starts another.
    /// A value in base64 with no `+`, `/`, `-` or `_` in it reads the same in both alphabets:
    /// found as both, it is one removal.
    fn note(r: *Removals, secret: u32, kind: forms.Kind, at: u64, len: u32) void {
        if (r.len > 0) {
            const last = if (r.past) |*p| p else &r.list[r.len - 1];
            if (last.secret == secret and last.kind.isBase64() == kind.isBase64() and at >= last.at and at <= last.at + last.len) {
                if (std.math.cast(u32, @max(last.at + last.len, at + len) - last.at)) |run| {
                    last.len = run;
                    return;
                }
            }
        }
        const new: Removal = .{ .secret = secret, .kind = kind, .at = at, .len = len };
        if (r.len == max) {
            r.more += 1;
            r.past = new;
            return;
        }
        r.list[r.len] = new;
        r.len += 1;
    }
};

/// A run of held content bytes: where it starts in the content, and where it lies in the buffer.
const Extent = struct {
    at: u64,
    off: u32,
    len: u32,
    /// Whether it is content the program gets in the buffer as it is, or decoded from the bytes
    /// there from `off` on (`Redactor.startCoded`), which then wait for all of it.
    form: Form = .plain,
    /// When it goes on, whatever comes: a message or an event ended with it.
    due: ?i64 = null,

    const Form = enum {
        plain,
        /// Not all of it came yet.
        coded_open,
        coded,

        fn isPlain(f: Form) bool {
            return switch (f) {
                .plain => true,
                .coded_open, .coded => false,
            };
        }

        fn isOpen(f: Form) bool {
            return switch (f) {
                .coded_open => true,
                .plain, .coded => false,
            };
        }
    };
};

/// How long the end of a message or of an event, and a piece of a compressed reply, wait for what
/// their host sends next. It is the same for every text, and is counted from when they came, so it
/// tells nothing of a value. A host that sends a real value and stops for longer in the middle of
/// it, where one of them ends, gives up to 11 characters of it, as a body that ends there does.
pub const end_wait_ms = 20;

/// Forgets what `m` has under way: the bytes it is given next do not follow the last ones, and
/// no match crosses that place.
pub fn breakOff(m: *match.Matcher) void {
    m.tail_len = 0;
    m.trail_len = 0;
    if (match.isWhole(m.set.mode)) {
        for (m.verifiers) |*v| v.active = false;
    }
}

/// Where the last event of a stream that ends in `text` does, which came right after `before`.
pub fn eventEnd(before: []const u8, text: []const u8) ?usize {
    var i = text.len;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] != '\n' and text[i - 1] != '\r') continue;
        // The byte `k` places before the end that is looked at.
        const back = struct {
            fn at(b: []const u8, t: []const u8, end: usize, k: usize) u8 {
                if (k <= end) return t[end - k];
                const over = k - end;
                return if (over <= b.len) b[b.len - over] else 0;
            }
        }.at;
        const last = text[i - 1];
        const prior = back(before, text, i, 2);
        if (last == prior) return i;
        if (last == '\n' and prior == '\r' and back(before, text, i, 3) == '\n') return i;
    }
    return null;
}

pub const Redactor = struct {
    set: *const Set,
    m: match.Matcher,
    /// The same search over readers' views of the content (`view_options`).
    views: [view_count]View,
    /// How many readers besides the first are given the content now (`unescape.Turns`), and of text in
    /// UTF-16, whether the others are.
    level: u8 = 0,
    wide_level: u8 = 0,
    /// Where the content holds text in UTF-16 or UTF-32: `views[first_wide..]` read it there alone.
    finder: wide.Finder,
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
    /// How many of them, at the start of `buf`, were forwarded and not moved out yet.
    sent: usize = 0,
    extents: []Extent,
    n_ext: usize = 0,
    finished: bool = false,
    removals: Removals = .{},
    /// Content before this position went on though a match could still cover it (`letGo`).
    let_go: u64 = 0,
    /// A match covers content that waits in a coding (`coded`): it cannot be replaced.
    in_coded: bool = false,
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
    /// inside the first's view, one that reads an escape whose first byte is written as it is too,
    /// two of hex, which start at either digit of a run, and those of text in UTF-16.
    const view_options = [_]unescape.Options{ .{}, .{ .nest = true }, .{ .nest = true, .left = true }, .{ .hex = true }, .{ .hex = true, .hex_odd = true } } ++ wide_options;
    const view_count = view_options.len;
    const first_hex = 3;
    const first_wide = view_count - wide_options.len;

    fn isActive(r: *const Redactor, vi: usize) bool {
        return switch (vi) {
            0...first_hex - 1 => vi <= r.level,
            first_hex...first_wide - 1 => true,
            first_wide => r.finder.isIn(),
            else => r.finder.isIn() and r.wide_level > 0,
        };
    }

    /// One reader's view of the content and its search.
    const View = struct {
        /// With what the search looks back at, no more than 1,024 bytes of the view are mapped.
        const batch_len = 1024 - map_spare - scan.window_max;
        const map_spare = 64;

        un: unescape.Unescaper,
        vm: match.Matcher,
        /// For the last `map.len` bytes of the view: the content they came from.
        map: []ViewByte,
        total: u64 = 0,
        /// How long the view was where the stretch it reads began: no match starts before it.
        begun: u64 = 0,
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
                // The view goes on further in the content: no match holds what is left out.
                f.r.flushView(f.v);
                breakOff(&f.v.vm);
                const tail_off = run.len - (margin + 1);
                f.emitSlice(run[tail_off..], from + tail_off, false);
                return;
            }
            f.emitSlice(run, from, dropped);
        }
    };

    /// The readers of the content that share it, for `unescape.Turns`.
    const Readers = struct {
        r: *Redactor,
        first: usize,
        n: usize,
        at: *u8,

        pub fn level(f: Readers) u8 {
            return f.at.*;
        }
        /// The last reader that is given the content.
        fn top(f: Readers, up_to: u8) usize {
            return f.first + if (f.n > 3 and up_to > 0) f.n - 1 else @as(usize, up_to);
        }
        pub fn held(f: Readers) []const u8 {
            const un = &f.r.views[f.top(f.at.*)].un;
            return un.buf[0..un.len];
        }
        pub fn raise(f: Readers, to: u8) void {
            const from = f.top(f.at.*);
            for (from + 1..f.top(to) + 1) |vi| f.r.followView(vi, from);
            f.at.* = to;
        }
        pub fn give(f: Readers, bytes: []const u8) void {
            for (f.r.views[f.first .. f.top(f.at.*) + 1]) |*v| f.r.giveView(v, bytes);
        }
        pub fn settle(f: Readers) void {
            if (f.n > 3) {
                for (f.first + 1..f.first + f.n) |vi| if (!f.r.goesOnAs(vi, f.first)) return;
                f.at.* = 0;
                return;
            }
            while (f.at.* > 0 and f.r.goesOnAs(f.first + f.at.*, f.first + f.at.* - 1)) f.at.* -= 1;
        }
    };

    fn giveView(r: *Redactor, v: *View, bytes: []const u8) void {
        var f: ViewFeed = .{ .r = r, .v = v };
        v.un.feed(bytes, &f);
        r.flushView(v);
    }

    /// Whether view `vi` finds nothing from here on that view `other` does not.
    fn goesOnAs(r: *const Redactor, vi: usize, other: usize) bool {
        const a = &r.views[vi];
        const b = &r.views[other];
        if (!a.un.goesOnAs(&b.un) or !a.vm.goesOnAs(&b.vm)) return false;
        const m = a.map.len - 1;
        return for (1..r.set.w + 1) |back| {
            if (back > a.total - a.begun or back > b.total - b.begun) break true;
            if (a.map[@intCast((a.total - back) & m)] != b.map[@intCast((b.total - back) & m)]) break false;
        } else true;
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
        v1.begun = v0.begun;
        v1.len = 0;
        const m = v0.map.len - 1;
        var pos = v0.vm.holdFrom();
        while (pos < v0.total) : (pos += 1) {
            const slot: usize = @intCast(pos & m);
            v1.map[slot] = v0.map[slot];
        }
    }

    /// What the finder calls.
    const WideFeed = struct {
        r: *Redactor,

        pub fn wideFrom(f: WideFeed, at: u64) void {
            for (f.r.views[first_wide..]) |*v| {
                breakOff(&v.vm);
                v.un = .{ .opts = v.un.opts, .start = at };
                v.begun = v.total;
            }
            f.r.wide_level = 0;
        }
        pub fn wideText(f: WideFeed, bytes: []const u8) void {
            unescape.Turns.wide.feed(Readers{ .r = f.r, .first = first_wide, .n = wide_options.len, .at = &f.r.wide_level }, bytes);
        }
        pub fn wideEnd(f: WideFeed) void {
            for (f.r.views[first_wide..], first_wide..) |*v, vi| {
                if (vi == first_wide or f.r.wide_level > 0) f.r.endView(v);
            }
        }
    };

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
        const map_len = std.math.ceilPowerOfTwoAssert(usize, set.holdMax() + View.batch_len + View.map_spare);
        const maps = try gpa.alloc(ViewByte, view_count * map_len);
        var views: [view_count]View = undefined;
        for (&views, view_options, 0..) |*v, opts, k| {
            v.* = View.init(set, verifiers[(1 + k) * n ..][0..n], maps[k * map_len ..][0..map_len], opts);
        }
        return .{
            .set = set,
            .m = match.Matcher.init(set, verifiers[0..n]),
            .views = views,
            .finder = .{ .min = set.w },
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
        r.finder.wipe();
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
        r.level = 0;
        r.wide_level = 0;
        r.finder.wipe();
        r.finder = .{ .min = r.finder.min };
        r.recent_len = 0;
        r.len = 0;
        r.sent = 0;
        r.n_ext = 0;
        r.finished = false;
        r.removals = .{};
        r.let_go = 0;
        r.in_coded = false;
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
        const joined = if (r.last()) |e| joins: {
            if (!e.form.isPlain() or e.due != null or e.off + e.len != off) break :joins false;
            e.len += @intCast(bytes.len);
            break :joins true;
        } else false;
        if (!joined) try r.addExtent(.{ .at = at, .off = off, .len = @intCast(bytes.len) });
        try r.search(bytes);
    }

    fn last(r: *Redactor) ?*Extent {
        return if (r.n_ext > 0) &r.extents[r.n_ext - 1] else null;
    }

    fn addExtent(r: *Redactor, e: Extent) Error!void {
        if (r.n_ext == r.extents.len) return error.HeldTooMuch;
        r.extents[r.n_ext] = e;
        r.n_ext += 1;
    }

    /// Content follows that the program decodes from the bytes given to `framing` from here to
    /// `endCoded`: they wait until all of it came, and then as long as a match may cover it.
    pub fn startCoded(r: *Redactor) Error!void {
        try r.addExtent(.{ .at = r.m.total, .off = @intCast(r.len), .len = 0, .form = .coded_open });
    }

    /// Takes what those bytes decode to. `in_coded` says that a match covers it: the bytes cannot
    /// be changed, and never go on.
    pub fn coded(r: *Redactor, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        const e = r.last() orelse return;
        e.len += @intCast(bytes.len);
        try r.search(bytes);
    }

    pub fn endCoded(r: *Redactor) void {
        const e = r.last() orelse return;
        e.form = .coded;
        // With no content left that could change, it waits only for what came before it.
        if (e.len == 0) r.n_ext -= 1 else r.release();
    }

    /// Makes room for `n` more bytes, in a buffer of `gpa`, which `init` was given.
    pub fn grow(r: *Redactor, gpa: std.mem.Allocator, n: usize) error{OutOfMemory}!void {
        const buf = try gpa.alloc(u8, n);
        @memcpy(buf[0..r.len], r.buf[0..r.len]);
        std.crypto.secureZero(u8, r.buf);
        gpa.free(r.buf);
        r.buf = buf;
    }

    /// Searches the next bytes of content.
    fn search(r: *Redactor, bytes: []const u8) Error!void {
        const at = r.m.total;
        // The search reads the bytes as they came; the changes go to the copy in `buf`.
        r.piece = bytes;
        r.piece_at = at;
        r.m.feed(bytes, r);
        unescape.Turns.side_by_side.feed(Readers{ .r = r, .first = 0, .n = first_hex, .at = &r.level }, bytes);
        for (r.views[first_hex..first_wide]) |*v| r.giveView(v, bytes);
        r.finder.feed(bytes, WideFeed{ .r = r });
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

    /// The host ended what a program acts on, a message or an event, with the content so far:
    /// what is held of it goes on at `at` at the latest (`letGo`).
    pub fn endMessage(r: *Redactor, at: i64) void {
        const e = r.last() orelse return;
        if (!e.form.isOpen() and e.due == null) e.due = at;
    }

    /// When `letGo` has something to let go of.
    pub fn due(r: *const Redactor) ?i64 {
        return for (r.extents[0..r.n_ext]) |e| {
            if (e.due) |at| break at;
        } else null;
    }

    /// Lets go of what waits to the end of the last message that is due at `now`. The search goes
    /// on over it all the same: a match that started in what went and ends in what comes next has
    /// the rest of it replaced.
    pub fn letGo(r: *Redactor, now: i64) void {
        var n = r.n_ext;
        while (n > 0) : (n -= 1) {
            const e = r.extents[n - 1];
            if (e.due) |at| if (at <= now) {
                r.let_go = e.at + e.len;
                return r.dropExtents(n);
            };
        }
    }

    /// Takes the next content of a stream of events, which came at `now`.
    pub fn events(r: *Redactor, bytes: []const u8, now: i64) Error!void {
        const end = eventEnd(r.recent[0..r.recent_len], bytes) orelse return r.content(bytes);
        try r.content(bytes[0..end]);
        r.endMessage(now + end_wait_ms);
        try r.content(bytes[end..]);
    }

    /// Nothing more comes: everything held is final. Of content in a coding that did not end,
    /// nothing goes on.
    pub fn finish(r: *Redactor) void {
        if (r.last()) |e| if (e.form.isOpen()) {
            std.crypto.secureZero(u8, r.buf[e.off..r.len]);
            r.len = e.off;
        };
        for (&r.views, 0..) |*v, vi| {
            if (r.isActive(vi)) r.endView(v);
        }
        r.finished = true;
        r.n_ext = 0;
    }

    /// The text `v` reads ended.
    fn endView(r: *Redactor, v: *View) void {
        var f: ViewFeed = .{ .r = r, .v = v };
        v.un.finish(&f);
        r.flushView(v);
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
            const vh = @max(v.vm.holdFrom(), v.begun);
            if (vh < v.total) floor = @min(floor, @as(u64, v.map[@intCast(vh & (v.map.len - 1))].from));
        }
        return floor;
    }

    /// Forgets the extents before the first position that can still change.
    fn release(r: *Redactor) void {
        const from = @min(r.m.holdFrom(), r.viewFloor());
        for (r.extents[0..r.n_ext], 0..) |*e, i| {
            const end = e.at + e.len;
            if (end <= from and !e.form.isOpen()) continue;
            if (e.at < from) {
                const n: u32 = @intCast(@min(from, end) - e.at);
                e.at += n;
                e.len -= n;
                if (e.form.isPlain()) e.off += n;
            }
            return r.dropExtents(i);
        }
        r.n_ext = 0;
    }

    fn dropExtents(r: *Redactor, n: usize) void {
        if (n == 0) return;
        std.mem.copyForwards(Extent, r.extents[0 .. r.n_ext - n], r.extents[n..r.n_ext]);
        r.n_ext -= n;
    }

    /// The bytes that can be forwarded now. They stay valid until `consume`.
    pub fn ready(r: *const Redactor) []const u8 {
        return r.buf[r.sent..if (r.finished or r.n_ext == 0) r.len else r.extents[0].off];
    }

    /// How many bytes wait, from the first one held on.
    pub fn waiting(r: *const Redactor) usize {
        return r.len - r.sent - r.ready().len;
    }

    /// Says that the first `n` bytes of `ready` were forwarded.
    pub fn consume(r: *Redactor, n: usize) void {
        const all = r.ready().len;
        std.debug.assert(n <= all);
        r.sent += n;
        // Moved once, when none is left that may go: what is held can be large.
        if (n < all) return;
        const gone = r.sent;
        const held = r.len - gone;
        std.mem.copyForwards(u8, r.buf[0..held], r.buf[gone..r.len]);
        // What is still held may be part of a value: the copy it left behind is wiped. The rest
        // of what was vacated held bytes that were forwarded, and needs no wiping.
        std.crypto.secureZero(u8, r.buf[@max(held, gone)..r.len]);
        r.len = held;
        r.sent = 0;
        for (r.extents[0..r.n_ext]) |*e| e.off -= @intCast(gone);
    }

    /// The held content byte at `at`, to be changed. Null when it was let go, or is in a coding.
    fn locate(r: *Redactor, at: u64) ?*u8 {
        var i = r.n_ext;
        while (i > 0) {
            i -= 1;
            const e = r.extents[i];
            if (at < e.at or at >= e.at + e.len) continue;
            if (e.form.isPlain()) return &r.buf[e.off + @as(usize, @intCast(at - e.at))];
            r.in_coded = true;
            return null;
        }
        if (at >= r.let_go) r.lost = true;
        return null;
    }

    /// `locate`, for the character beside a match, which may have gone on or be in a coding: it
    /// holds a few bits of a value at most.
    fn beside(r: *Redactor, at: u64) ?*u8 {
        const lost = r.lost;
        const in_coded = r.in_coded;
        defer {
            r.lost = lost;
            r.in_coded = in_coded;
        }
        return r.locate(at);
    }

    // What the matcher calls.

    pub fn mask(r: *Redactor, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &r.set.forms[form];
        for (0..len) |i| {
            const p = r.locate(at + i) orelse continue;
            p.* = f.mask[offset + i];
        }
        const public = r.set.publicBefore(form, offset, at, r);
        r.removals.note(f.secret, f.kind, at - public, len + public);
    }

    pub fn lead(r: *Redactor, at: u64, form: u32) void {
        const p = r.beside(at) orelse return;
        if (forms.fixLead(&r.set.forms[form], p.*)) |c| p.* = c;
    }

    pub fn trail(r: *Redactor, at: u64, form: u32) void {
        const p = r.beside(at) orelse return;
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
                const p = r.locate(c) orelse continue;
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

test "a value past the removals listed counts once, whatever its length" {
    const gpa = testing.allocator;
    const value = "Q7yb3kZRf0aN2uVx8Lp1Hc4eWm6Jt9Gs5Q0dE1rTmB4kWq9ZtXr2LsVd6HyNc8JpGf1uKe7aTo3EiQxRvYwPz5Ch0Dn8Fj2Mk7Sl4UgIo6";
    const mask: [value.len]u8 = @splat('*');
    var set = try Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    for ([_]usize{ Removals.max, Removals.max + 1, Removals.max + 5 }) |times| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..times) |i| try text.print(gpa, "{d}: {s} ;\n", .{ i, value });
        var removals: Removals = .{};
        try redactWhole(gpa, &set, text.items, &removals);
        try testing.expectEqual(@as(u64, times), removals.count());
        try testing.expect(std.mem.find(u8, text.items, value[0..12]) == null);
    }
}

test "a run of touching matches too long for one removal goes on as another" {
    const most = std.math.maxInt(u32);
    var r: Removals = .{};
    r.note(0, .raw, 7, most - 1);
    r.note(0, .raw, 7 + most - 1, 40);
    r.note(0, .raw, 7 + most - 1 + 40, 40);
    try testing.expectEqualSlices(Removal, &.{
        .{ .secret = 0, .kind = .raw, .at = 7, .len = most - 1 },
        .{ .secret = 0, .kind = .raw, .at = 7 + most - 1, .len = 80 },
    }, r.slice());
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

test "data with zero bytes is read as text in UTF-16 only where it holds some" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask_: [value.len]u8 = @splat('*');
    var set = try Set.init(gpa, &.{.{ .value = value, .mask = &mask_ }}, .{});
    defer set.deinit(gpa);
    var r = try Redactor.init(gpa, &set, 16 * 1024);
    defer r.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(0xb17e5);
    const rnd = prng.random();
    const data = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(data);
    rnd.bytes(data);
    // Records with zero bytes between them, as an archive holds them.
    for (0..data.len / 2048) |i| {
        const record = data[i * 2048 ..][0..1024];
        @memset(record, 0);
        for ([_]usize{ 0, 100, 108, 116, 124, 257 }) |at| @memcpy(record[at..][0..7], "0000644");
    }
    var at: usize = 0;
    while (at < data.len) : (at += 16 * 1024) {
        try r.content(data[at..][0 .. 16 * 1024]);
        r.consume(r.ready().len);
    }
    for (r.views[Redactor.first_wide..]) |*v| try testing.expectEqual(@as(u64, 0), v.total);
    var text: [2 * value.len]u8 = @splat(0);
    for (value, 0..) |ch, i| text[2 * i] = ch;
    try r.content(&text);
    try testing.expect(r.removals.count() > 0);
}

test "the search of a reply keeps no more than a few times what it holds back, however many readers it has" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask_: [value.len]u8 = @splat('*');
    var set = try Set.init(gpa, &.{.{ .value = value, .mask = &mask_ }}, .{});
    defer set.deinit(gpa);
    var r = try Redactor.init(gpa, &set, 64 * 1024);
    defer r.deinit(gpa);
    // Each connection to a host that gets a secret has one.
    const views = @sizeOf(@TypeOf(r.views)) + r.views.len * std.mem.sliceAsBytes(r.views[0].map).len;
    try testing.expect(views <= 128 * 1024);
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

/// Writes `*` in `out`, a copy of `text`, over every match of a value of `set` whose mask is `*`
/// throughout: as it is, and read from hex from either digit of each run. Found byte by byte, with
/// none of the code that searches a reply. Returns whether there was any.
pub fn markHexMatches(set: *const Set, text: []const u8, out: []u8) !bool {
    const Read = struct { byte: u8, from: usize, to: usize };
    var view: std.ArrayList(Read) = .empty;
    defer view.deinit(testing.allocator);
    var any = false;
    for ([_]?usize{ null, 0, 1 }) |odd| {
        view.clearRetainingCapacity();
        var i: usize = 0;
        while (i < text.len) {
            var end = i;
            while (odd != null and end < text.len and std.ascii.isHex(text[end])) end += 1;
            // The run's digits, two to a byte from its first or its second one.
            if (end > i and odd == 1) {
                try view.append(testing.allocator, .{ .byte = text[i], .from = i, .to = i + 1 });
                i += 1;
            }
            while (i + 1 < end) : (i += 2) {
                try view.append(testing.allocator, .{ .byte = try std.fmt.parseInt(u8, text[i..][0..2], 16), .from = i, .to = i + 2 });
            }
            if (i < text.len and i >= end -| 1) {
                try view.append(testing.allocator, .{ .byte = text[i], .from = i, .to = i + 1 });
                i += 1;
            }
        }
        const value = set.forms[0].text;
        const n = if (match.isWhole(set.mode)) value.len else set.w;
        for (0..view.items.len -| (n - 1)) |at| {
            const here = view.items[at..][0..n];
            for (0..value.len - n + 1) |from| {
                const same = for (here, value[from..][0..n]) |r, ch| {
                    if (r.byte != ch) break false;
                } else true;
                if (!same) continue;
                @memset(out[here[0].from..here[n - 1].to], '*');
                any = true;
            }
        }
    }
    return any;
}

test "a reply full of hex digits loses each match a reader of hex gets, in any pieces, and no other byte" {
    try eachHexText(struct {
        fn check(set: *const Set, text: []const u8, rnd: std.Random) !void {
            const want = try testing.allocator.dupe(u8, text);
            defer testing.allocator.free(want);
            _ = try markHexMatches(set, text, want);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            var r = try Redactor.init(testing.allocator, set, 4096);
            defer r.deinit(testing.allocator);
            const most = ([_]usize{ 7, 300, 2500 })[rnd.uintLessThan(usize, 3)];
            var at: usize = 0;
            while (at < text.len) {
                const n = @min(text.len - at, 1 + rnd.uintLessThan(usize, most));
                try r.content(text[at..][0..n]);
                try out.appendSlice(testing.allocator, r.ready());
                r.consume(r.ready().len);
                at += n;
            }
            r.finish();
            try out.appendSlice(testing.allocator, r.ready());
            r.consume(r.ready().len);
            try testing.expectEqualStrings(want, out.items);
        }
    }.check);
}

/// The ways a host may write back what a program guessed.
const Writing = enum { as_is, hex, hex_upper, base64, percent, percent_twice, unicode, utf16, utf16_percent };

fn writeAs(gpa: std.mem.Allocator, how: Writing, part: []const u8, out: *std.ArrayList(u8)) !void {
    for (part) |ch| switch (how) {
        .as_is => try out.append(gpa, ch),
        .hex => try out.print(gpa, "{x:0>2}", .{ch}),
        .hex_upper => try out.print(gpa, "{X:0>2}", .{ch}),
        .percent => try out.print(gpa, "%{X:0>2}", .{ch}),
        .percent_twice => try out.print(gpa, "%25{X:0>2}", .{ch}),
        .unicode => try out.print(gpa, "\\u{x:0>4}", .{ch}),
        .utf16 => try out.appendSlice(gpa, &.{ ch, 0 }),
        .utf16_percent => {
            var enc: [3]u8 = undefined;
            for (try std.fmt.bufPrint(&enc, "%{X:0>2}", .{ch})) |e| try out.appendSlice(gpa, &.{ e, 0 });
        },
        .base64 => {},
    };
    switch (how) {
        .base64 => {
            var enc: [64]u8 = undefined;
            try out.appendSlice(gpa, std.base64.standard_no_pad.Encoder.encode(&enc, part));
        },
        else => {},
    }
}

/// What each search of `text` for `set` does: of a reply that streams, of a compressed one, and of
/// text held whole.
fn workOf(set: *const Set, text: []const u8) ![3]scan.Work {
    const gpa = testing.allocator;
    var did: [3]scan.Work = undefined;
    scan.work = .{};
    var r = try Redactor.init(gpa, set, 4096);
    defer r.deinit(gpa);
    try r.content(text);
    r.finish();
    did[0] = scan.work;
    scan.work = .{};
    var d = try @import("guard.zig").SecretDetectors.init(gpa, set);
    defer d.deinit(gpa);
    d.feedPlain(text);
    d.finish();
    did[1] = scan.work;
    scan.work = .{};
    const copy = try gpa.dupe(u8, text);
    defer gpa.free(copy);
    var removals: Removals = .{};
    try @import("escaped.zig").redactAll(gpa, set, copy, &removals, .{});
    did[2] = scan.work;
    return did;
}

test "the search of a reply does the same work whether what a program guessed stands in a value or not" {
    // A program has a host send back what it guesses, times the reply, and would read the value out
    // of the time one pair of characters after the other. So one text is searched for the value it
    // holds a part of and for another value, and each search must do the same, window for window.
    const gpa = testing.allocator;
    const values = [_][]const u8{ "Kq7mXw2RzLp9TnYs4HjGv6UcBd8NfWe3ZtMx5QyA", "gT5hVb1JrDk0WcEu3PxCn9SaMo4QiFy7RzKe2LwB" };
    const mask_: [40]u8 = @splat('*');
    var sets: [2]Set = undefined;
    for (&sets, values) |*set, v| set.* = try Set.init(gpa, &.{.{ .value = v, .mask = &mask_ }}, .{});
    defer for (&sets) |*set| set.deinit(gpa);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (std.enums.values(Writing)) |how| for ([_]usize{ 2, 3, 8, 11 }) |known| for ([_]usize{ 0, 4, 29 }) |from| {
        // Eight characters in base64 are 11 of a form at most, as 11 of the value are.
        const n = if (how == .base64) @min(known, 8) else known;
        text.clearRetainingCapacity();
        while (text.items.len < 2000) {
            try writeAs(gpa, how, values[0][from..][0..n], &text);
            try writeAs(gpa, if (how == .utf16 or how == .utf16_percent) .utf16 else .as_is, "  ", &text);
        }
        errdefer std.debug.print("{d} characters from {d} on, {t}\n", .{ n, from, how });
        const right = try workOf(&sets[0], text.items);
        const wrong = try workOf(&sets[1], text.items);
        for (right, wrong) |a, b| {
            try testing.expect(a.windows >= text.items.len - 11);
            try testing.expectEqual(b, a);
            try testing.expectEqual(@as(u64, 0), a.compared);
        }
    };
    // A whole match is told apart: the program sees it replaced.
    for ([_]Writing{ .as_is, .hex, .percent, .unicode, .utf16 }) |how| {
        text.clearRetainingCapacity();
        try writeAs(gpa, how, values[0][0..12], &text);
        for (try workOf(&sets[0], text.items)) |did| try testing.expect(did.compared > 0);
    }
}

test "no pair of characters written in hex through a reply is told from another by the work of its search" {
    const gpa = testing.allocator;
    const value = "Kq7mXw2RzLp9TnYs4HjGv6UcBd8NfWe3ZtMx5QyA";
    const mask_: [value.len]u8 = @splat('*');
    var set = try Set.init(gpa, &.{.{ .value = value, .mask = &mask_ }}, .{});
    defer set.deinit(gpa);
    var r = try Redactor.init(gpa, &set, 4096);
    defer r.deinit(gpa);
    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var text: [600]u8 = @splat(' ');
    var first: ?scan.Work = null;
    for (letters) |x| for (letters) |y| {
        for (0..text.len / 12) |i| _ = try std.fmt.bufPrint(text[12 * i ..], "{x:0>2}{x:0>2}", .{ x, y });
        r.reset();
        scan.work = .{};
        try r.content(&text);
        r.finish();
        r.consume(r.ready().len);
        errdefer std.debug.print("{c}{c}\n", .{ x, y });
        try testing.expectEqual(first orelse scan.work, scan.work);
        first = scan.work;
    };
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
            try @import("escaped.zig").redactAll(gpa, &set, held.items, &removals, .{});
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
