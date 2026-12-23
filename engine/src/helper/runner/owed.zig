//! What the helper says once, kept until the engine has it: a sign-in link the computer sent, a
//! request held for you, its yes spent and its end.
//!
//! Each item has a number, and is told with it to a monitor that says `taken` of it. The engine says
//! so only once the item is in its log, or will never be taken: until then the item is owed, and said
//! again each time an engine asks (`ask_again`) and at a slow beat, for one that was there and could
//! not take it: its queue was full, the computer's start was not done, a secret still waited for its
//! value. To hear one twice changes nothing for the engine. An engine that knows of no numbers never
//! says `taken`: what was written to it is not owed, or it would be said for ever.
//!
//! A held request is not kept in a list: it may go on, by your answer or by a rule, with no word of it.
//! What is said again is asked of the table of the requests held now, and `Held` keeps, for each, the
//! number it was told as and whether the engine has it. One told that the table holds no more went on,
//! and the engine is told so.
//!
//! `say` keeps an item and pushes it under one mutex: an engine that comes back between the two waits
//! for the mutex, and is told. Locks are taken in this order: the hold table's, the list's, the
//! server's.
//!
//! An `Item` has:
//! - `reply(*const Item) control.Reply`, the event that says it, without its number;
//! - `same(*const Item, *const Item) bool`, true of two that the engine takes for one;
//! - `late(*const Item, now_ns: u64) bool`, true once it is worth nothing to the engine;
//! - `forget(*Item) void`, run as the list lets go of it.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const boundary = @import("boundary");
const signin = @import("signin");
const serve = @import("serve.zig");

const sys = io.sys;
const control = daemon.control;

/// How long a sign-in link is kept: the engine shows one no longer than that.
pub const link_kept_ns: u64 = 10 * std.time.ns_per_min;
/// The links kept: as many as the engine shows of one computer.
pub const links_max = 8;
/// The ends kept: as many as one computer holds requests.
pub const ends_max = boundary.hold.parked_max;
/// The spent yeses kept: as many as an engine that comes back is told of.
pub const spents_max = boundary.hold.reraised_spent_max;
/// The held requests whose number is kept: more than are held at once, for one that went on by a
/// rule leaves its number here.
pub const held_max = 2 * boundary.hold.parked_max;
/// How long after an item was said it is said again to an engine that has not said `taken`.
pub const beat_ns: u64 = 5 * std.time.ns_per_s;

/// The number the next item said gets. The lists of one helper share it: `taken` names an item by
/// its number alone.
pub const Numbers = struct {
    next: std.atomic.Value(u64) = .init(1),

    fn take(n: *Numbers) u64 {
        return n.next.fetchAdd(1, .monotonic);
    }
};

pub fn Owed(comptime Item: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Kept = struct {
            item: Item,
            n: u64,
            /// When it was last said, to whoever was there.
            said_ns: u64,
        };

        numbers: *Numbers,
        mutex: sys.Mutex = .{},
        /// Oldest first.
        items: [capacity]Kept = undefined,
        len: usize = 0,

        /// Pushes `item` to the monitors of `server`, and keeps it unless one that knows of no
        /// numbers took it: in place of one that says the same, or of the oldest when the list is
        /// full.
        pub fn say(o: *Self, server: anytype, item: *const Item, now_ns: u64) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            o.dropSame(item);
            const n = o.numbers.take();
            if (settled(server.tellOnce(item.reply(), n))) return;
            if (o.len == capacity) o.drop(0);
            o.items[o.len] = .{ .item = item.*, .n = n, .said_ns = now_ns };
            o.len += 1;
        }

        /// Says again each item kept, oldest first, to an engine that asks.
        pub fn again(o: *Self, server: anytype, now_ns: u64) void {
            o.sayAgain(server, now_ns, 0);
        }

        /// Says again each item last said `beat` ago or longer. The helper's tick calls it.
        pub fn beatAt(o: *Self, server: anytype, now_ns: u64, beat: u64) void {
            o.sayAgain(server, now_ns, beat);
        }

        fn sayAgain(o: *Self, server: anytype, now_ns: u64, since_ns: u64) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            var i: usize = 0;
            while (i < o.len) {
                const k = &o.items[i];
                if (k.item.late(now_ns)) {
                    o.drop(i);
                    continue;
                }
                if (now_ns -| k.said_ns >= since_ns) {
                    k.said_ns = now_ns;
                    if (settled(server.tellOnce(k.item.reply(), k.n))) {
                        o.drop(i);
                        continue;
                    }
                }
                i += 1;
            }
        }

        /// The engine has item `n`, or will never take it.
        pub fn taken(o: *Self, n: u64) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            for (o.items[0..o.len], 0..) |*k, i| if (k.n == n) return o.drop(i);
        }

        /// Lets go of everything kept: nobody asks any more.
        pub fn end(o: *Self) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            while (o.len > 0) o.drop(o.len - 1);
        }

        /// The mutex is held.
        fn dropSame(o: *Self, item: *const Item) void {
            var i: usize = 0;
            while (i < o.len) {
                if (o.items[i].item.same(item)) o.drop(i) else i += 1;
            }
        }

        /// Takes the item at `at` out, the others in their order. The mutex is held.
        fn drop(o: *Self, at: usize) void {
            o.items[at].item.forget();
            std.mem.copyForwards(Kept, o.items[at .. o.len - 1], o.items[at + 1 .. o.len]);
            o.len -= 1;
            o.items[o.len].item.forget();
        }
    };
}

/// Whether what was told so is owed no more: only an engine that will not say `taken` of it was
/// there.
fn settled(told: serve.Server.Told) bool {
    return told.plain > 0 and told.numbered == 0;
}

/// A sign-in link a program of the computer asked your browser to open. It may hold the sign-in's
/// one-time values, so its bytes are wiped as it goes.
pub const Link = struct {
    bytes: [signin.url.link_len_max]u8 = undefined,
    len: usize,
    /// When the computer sent it, on the awake clock.
    at_ns: u64,

    /// Null when `url` is longer than any link the helper reads.
    pub fn init(url: []const u8, at_ns: u64) ?Link {
        if (url.len > signin.url.link_len_max) return null;
        var l: Link = .{ .len = url.len, .at_ns = at_ns };
        @memcpy(l.bytes[0..url.len], url);
        return l;
    }

    fn reply(l: *const Link) control.Reply {
        return .{ .link_requested = .{ .url = l.bytes[0..l.len] } };
    }

    fn same(l: *const Link, other: *const Link) bool {
        return std.mem.eql(u8, l.bytes[0..l.len], other.bytes[0..other.len]);
    }

    fn late(l: *const Link, now_ns: u64) bool {
        return now_ns -| l.at_ns >= link_kept_ns;
    }

    pub fn forget(l: *Link) void {
        std.crypto.secureZero(u8, &l.bytes);
        l.len = 0;
    }
};

/// A held request that ended without going on. It has no age: its line says that the request is
/// held until the engine hears otherwise.
pub const End = struct {
    fingerprint: [64]u8,
    how: boundary.hold.Ended,

    pub fn init(key: boundary.hold.Key, how: boundary.hold.Ended) End {
        return .{ .fingerprint = std.fmt.bytesToHex(key, .lower), .how = how };
    }

    fn reply(e: *const End) control.Reply {
        return .{ .hold_ended = .{ .fingerprint = &e.fingerprint, .how = @tagName(e.how) } };
    }

    fn same(e: *const End, other: *const End) bool {
        return e.how == other.how and std.mem.eql(u8, &e.fingerprint, &other.fingerprint);
    }

    fn late(_: *const End, _: u64) bool {
        return false;
    }

    fn forget(_: *End) void {}
};

/// The yes of a line that was spent, or used up by a deny.
pub const Spent = struct {
    key: boundary.hold.Key,
    fingerprint: [64]u8,
    line: u32,

    fn init(key: boundary.hold.Key, line: u32) Spent {
        return .{ .key = key, .fingerprint = std.fmt.bytesToHex(key, .lower), .line = line };
    }

    fn reply(s: *const Spent) control.Reply {
        return .{ .yes_spent = .{ .fingerprint = &s.fingerprint, .line = s.line } };
    }

    fn same(s: *const Spent, other: *const Spent) bool {
        return s.line == other.line and std.mem.eql(u8, &s.key, &other.key);
    }

    fn late(_: *const Spent, _: u64) bool {
        return false;
    }

    fn forget(_: *Spent) void {}
};

pub const Links = Owed(Link, links_max);
pub const Ends = Owed(End, ends_max);
pub const Spents = Owed(Spent, spents_max);

/// The number each held request was last told as.
const Held = struct {
    numbers: *Numbers,
    mutex: sys.Mutex = .{},
    told: [held_max]Told = undefined,
    len: usize = 0,

    const Told = struct {
        key: boundary.hold.Key,
        /// 0: it is to be told anew.
        n: u64,
        /// When it was last said, to whoever was there.
        said_ns: u64,
        /// The engine has it: it is not said again.
        taken: bool,
        /// It was held at the last look, or is held since.
        seen: bool = true,
    };

    fn of(h: *Held, key: boundary.hold.Key) ?*Told {
        for (h.told[0..h.len]) |*t| if (std.mem.eql(u8, &t.key, &key)) return t;
        return null;
    }

    /// A place for `key`: its own, a free one, or that of the one told longest ago. A request that
    /// loses its place is said again, once, as one the engine does not have.
    fn place(h: *Held, key: boundary.hold.Key) *Told {
        if (h.of(key)) |t| return t;
        if (h.len < held_max) {
            h.len += 1;
            return &h.told[h.len - 1];
        }
        var oldest = &h.told[0];
        for (&h.told) |*t| if (t.n < oldest.n) {
            oldest = t;
        };
        return oldest;
    }

    /// Tells the request `fp`: with a number of its own, or, said again after `since_ns`, with the one
    /// it has, unless the engine has it or it was said since.
    fn say(h: *Held, server: anytype, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16, now_ns: u64, since_ns: ?u64) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const n = number: {
            const since = since_ns orelse break :number h.numbers.take();
            const t = h.of(fp.key) orelse break :number h.numbers.take();
            t.seen = true;
            if (t.n == 0) break :number h.numbers.take();
            if (t.taken or now_ns -| t.said_ns < since) return;
            break :number t.n;
        };
        const fingerprint = std.fmt.bytesToHex(fp.key, .lower);
        const body = std.fmt.bytesToHex(fp.body, .lower);
        var shown: [boundary.hold.path_shown_max]u8 = undefined;
        const told = server.tellOnce(.{ .held = .{
            .fingerprint = &fingerprint,
            .host = fp.host(),
            .port = fp.port,
            .method = fp.method(),
            .path = fp.shownTarget(&shown),
            .body_sha256 = if (fp.read) &body else "",
            .rule_version = version,
            .copies = copies,
            .rule = fp.heldRule(),
            .tool = fp.heldTool(),
            .service = fp.service,
        } }, n);
        h.place(fp.key).* = .{ .key = fp.key, .n = n, .said_ns = now_ns, .taken = settled(told) };
    }

    fn taken(h: *Held, n: u64) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        for (h.told[0..h.len]) |*t| if (t.n == n) {
            t.taken = true;
        };
    }

    /// The request of `key` ended, and that is said.
    fn forget(h: *Held, key: boundary.hold.Key) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const t = h.of(key) orelse return;
        h.len -= 1;
        t.* = h.told[h.len];
    }

    /// The line of `key` closed, or will: held still, its request is told anew.
    fn anew(h: *Held, key: boundary.hold.Key) void {
        h.mutex.lock();
        defer h.mutex.unlock();
        const t = h.of(key) orelse return;
        t.n = 0;
        t.taken = false;
    }

    /// One of the requests told that was not held at the look that just ended, taken out; null once
    /// there is none left, and the next look begins.
    fn left(h: *Held) ?boundary.hold.Key {
        h.mutex.lock();
        defer h.mutex.unlock();
        for (h.told[0..h.len]) |*t| if (!t.seen) {
            const key = t.key;
            h.len -= 1;
            t.* = h.told[h.len];
            return key;
        };
        for (h.told[0..h.len]) |*t| t.seen = false;
        return null;
    }
};

/// What the engine is told of the requests held for you. The hold table calls `isHeld`, `spent` and
/// `ended` as each happens, and at each look `stillHeld` for each request held then and `looked` after
/// them, all with its lock held: what is said of one request is said in the order it happened.
pub const Asks = struct {
    held: Held,
    spents: Spents,
    ends: Ends,

    pub fn init(numbers: *Numbers) Asks {
        return .{ .held = .{ .numbers = numbers }, .spents = .{ .numbers = numbers }, .ends = .{ .numbers = numbers } };
    }

    /// A request is held, or one held already is to be asked about anew: `copies` of it wait.
    pub fn isHeld(a: *Asks, server: anytype, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16, now_ns: u64) void {
        heldAgain(&a.ends, fp.key);
        a.held.say(server, fp, version, copies, now_ns, null);
    }

    /// The request `fp` is held at this beat: said again unless the engine has it.
    pub fn stillHeld(a: *Asks, server: anytype, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16, now_ns: u64, beat: u64) void {
        a.held.say(server, fp, version, copies, now_ns, beat);
    }

    /// The look at the requests held now is over. One told that is held no more, and of whose end nothing
    /// was said, went on: a rule let it go, or your yes, whose line is answered. That a rule ended it is
    /// said, for a line still open: there is nothing left to ask about.
    pub fn looked(a: *Asks, server: anytype, now_ns: u64) void {
        while (a.held.left()) |key| a.ends.say(server, &.init(key, .rule), now_ns);
    }

    /// The yes of `line` was spent: the line closes, so a copy held still, which may have joined it,
    /// is told again.
    pub fn spent(a: *Asks, server: anytype, key: boundary.hold.Key, line: u32, now_ns: u64) void {
        a.held.anew(key);
        a.spents.say(server, &.init(key, line), now_ns);
    }

    pub fn ended(a: *Asks, server: anytype, key: boundary.hold.Key, how: boundary.hold.Ended, now_ns: u64) void {
        a.held.forget(key);
        a.ends.say(server, &.init(key, how), now_ns);
    }

    pub fn taken(a: *Asks, n: u64) void {
        a.held.taken(n);
        a.spents.taken(n);
        a.ends.taken(n);
    }

    /// An engine asks again: the ends it has not said it has. The table then tells again of the yeses
    /// spent last and of every request held now (`hold.Table.reraise`).
    pub fn again(a: *Asks, server: anytype, now_ns: u64) void {
        a.ends.again(server, now_ns);
    }

    /// The beat of the ends and of the yeses spent; the held requests' is `stillHeld`, and comes after
    /// it: a yes said spent again may close only now the line a copy joined since.
    pub fn beatAt(a: *Asks, server: anytype, now_ns: u64, beat: u64) void {
        a.ends.beatAt(server, now_ns, beat);
        a.spents.beatAt(server, now_ns, beat);
        a.spents.mutex.lock();
        defer a.spents.mutex.unlock();
        for (a.spents.items[0..a.spents.len]) |*k| if (k.said_ns == now_ns) a.held.anew(k.item.key);
    }
};

/// The request of `key` is held again: an end of it still owed is let go, since said from here on it
/// would close the line of the hold there is now.
fn heldAgain(ends: *Ends, key: boundary.hold.Key) void {
    const fingerprint = std.fmt.bytesToHex(key, .lower);
    ends.mutex.lock();
    defer ends.mutex.unlock();
    var i: usize = 0;
    while (i < ends.len) {
        if (std.mem.eql(u8, &ends.items[i].item.fingerprint, &fingerprint)) ends.drop(i) else i += 1;
    }
}

const testing = std.testing;

/// A server whose monitors come and go as the test says, and which keeps what they were told.
const FakeServer = struct {
    /// Those that know of no numbers, and those that say `taken`.
    plain: usize = 0,
    numbered: usize = 0,
    told_len: usize = 0,
    /// The last byte of each line written, in order, and its number.
    lasts: [32]u8 = undefined,
    numbers: [32]u64 = undefined,
    /// The list an engine asks as it comes back, right after the next push that nobody takes.
    between: ?*Links = null,
    /// That engine was answered at once: nothing made it wait for the push to end.
    answered: bool = false,

    fn tellOnce(s: *FakeServer, r: control.Reply, n: u64) serve.Server.Told {
        if (s.plain + s.numbered == 0) {
            const list = s.between orelse return .{};
            s.between = null;
            s.numbered = 1;
            if (list.mutex.tryLock()) {
                list.mutex.unlock();
                list.again(s, 0);
                s.answered = true;
            }
            return .{};
        }
        s.lasts[s.told_len] = switch (r) {
            .link_requested => |l| l.url[l.url.len - 1],
            .hold_ended => |e| e.fingerprint[e.fingerprint.len - 1],
            .held => |h| h.host[0],
            .yes_spent => |y| '0' + @as(u8, @intCast(y.line)),
            else => '?',
        };
        s.numbers[s.told_len] = n;
        s.told_len += 1;
        return .{ .plain = s.plain, .numbered = s.numbered };
    }

    /// What was written since the last call.
    fn told(s: *FakeServer) []const u8 {
        defer s.told_len = 0;
        return s.lasts[0..s.told_len];
    }
};

fn link(last: u8, at_ns: u64) Link {
    var l: Link = .{ .len = 27, .at_ns = at_ns };
    @memcpy(l.bytes[0..26], "https://example.com/login/");
    l.bytes[26] = last;
    return l;
}

test "an item is said each time an engine asks until the engine says it has it" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    o.say(&s, &link('a', 0), 0);
    o.say(&s, &link('b', 0), 0);
    // With nobody there, asking again keeps both.
    o.again(&s, 1);
    try testing.expectEqual(@as(usize, 2), o.len);
    s.numbered = 1;
    o.again(&s, 2);
    // What an engine read and lost, as it died, is said to the next.
    o.again(&s, 3);
    try testing.expectEqualStrings("abab", s.told());
    try testing.expectEqual(s.numbers[0], s.numbers[2]);
    try testing.expect(s.numbers[0] != s.numbers[1]);
    o.taken(s.numbers[0]);
    // A number it never gave, and one taken before, take nothing.
    o.taken(77);
    o.taken(s.numbers[0]);
    o.again(&s, 4);
    try testing.expectEqualStrings("b", s.told());
    // One said while an engine is there is owed too.
    o.say(&s, &link('c', 5), 5);
    o.again(&s, 6);
    try testing.expectEqualStrings("cbc", s.told());
}

test "an engine that is there and has not said it has an item is told again at each beat" {
    var s: FakeServer = .{ .numbered = 1 };
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    o.say(&s, &link('a', 0), 0);
    o.say(&s, &link('b', 60), 60);
    try testing.expectEqualStrings("ab", s.told());
    o.beatAt(&s, 99, 100);
    try testing.expectEqualStrings("", s.told());
    o.beatAt(&s, 100, 100);
    try testing.expectEqualStrings("a", s.told());
    o.beatAt(&s, 199, 100);
    try testing.expectEqualStrings("b", s.told());
    o.taken(s.numbers[0]);
    o.beatAt(&s, 1000, 100);
    try testing.expectEqualStrings("a", s.told());
}

test "an engine that knows of no numbers is told once, unless one that does is there too" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    o.say(&s, &link('a', 0), 0);
    s.plain = 1;
    o.again(&s, 1);
    o.say(&s, &link('b', 2), 2);
    o.again(&s, 3);
    o.beatAt(&s, std.time.ns_per_min, 1);
    try testing.expectEqualStrings("ab", s.told());
    try testing.expectEqual(@as(usize, 0), o.len);
    s.numbered = 1;
    o.say(&s, &link('c', 4), 4);
    try testing.expectEqual(@as(usize, 1), o.len);
}

test "a link said again while the first is kept takes its place" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    o.say(&s, &link('a', 0), 0);
    o.say(&s, &link('b', 0), 0);
    o.say(&s, &link('a', 7), 7);
    try testing.expectEqual(@as(usize, 2), o.len);
    try testing.expectEqual(@as(u64, 7), o.items[1].item.at_ns);
    s.numbered = 1;
    o.say(&s, &link('b', 8), 8);
    o.again(&s, 9);
    try testing.expectEqualStrings("bab", s.told());
}

test "an engine that comes back between the push and the keeping is told" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    s.between = &o;
    o.say(&s, &link('a', 0), 0);
    try testing.expect(s.between == null);
    // It asks once. When it had to wait for the list, it is answered now.
    if (!s.answered) o.again(&s, 1);
    try testing.expectEqualStrings("a", s.told());
}

test "a link kept for ten minutes is let go, unsaid and wiped" {
    var s: FakeServer = .{ .numbered = 1 };
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    o.say(&s, &link('a', 5), 5);
    o.say(&s, &link('b', 6), 6);
    _ = s.told();
    o.beatAt(&s, 5 + link_kept_ns, beat_ns);
    try testing.expectEqualStrings("b", s.told());
    for (o.items[1].item.bytes) |b| try testing.expectEqual(@as(u8, 0), b);
    try testing.expectEqual(@as(usize, 1), o.len);
}

test "a full list lets go of the oldest, and its end wipes what is left" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Links = .{ .numbers = &numbers };
    for (0..links_max + 1) |i| o.say(&s, &link('a' + @as(u8, @intCast(i)), 0), 0);
    try testing.expectEqual(@as(usize, links_max), o.len);
    try testing.expectEqual(@as(u8, 'b'), o.items[0].item.bytes[o.items[0].item.len - 1]);
    o.end();
    try testing.expectEqual(@as(usize, 0), o.len);
    for (&o.items) |*k| for (k.item.bytes) |b| try testing.expectEqual(@as(u8, 0), b);
    s.numbered = 1;
    o.again(&s, 1);
    try testing.expectEqualStrings("", s.told());
}

test "the ends of one request are kept by how each ended, however long ago, until it is held again" {
    var s: FakeServer = .{};
    var numbers: Numbers = .{};
    var o: Ends = .{ .numbers = &numbers };
    o.say(&s, &End.init(@splat(0x1a), .closed), 0);
    o.say(&s, &End.init(@splat(0x1a), .closed), 0);
    o.say(&s, &End.init(@splat(0x1b), .limit), 0);
    o.say(&s, &End.init(@splat(0x1a), .rule), 0);
    s.numbered = 1;
    o.again(&s, std.math.maxInt(u64));
    try testing.expectEqualStrings("aba", s.told());
    // Said after the request is held again, an end would close the line of that hold.
    heldAgain(&o, @splat(0x1a));
    o.again(&s, std.math.maxInt(u64));
    try testing.expectEqualStrings("b", s.told());
}

/// The hold table of a helper, and what the engine hears of it.
const Holding = struct {
    s: FakeServer = .{},
    numbers: Numbers = .{},
    asks: Asks = undefined,
    table: boundary.hold.Table = undefined,
    action: boundary.hold.Action = .hold,
    now: u64 = 0,

    fn init(h: *Holding) !void {
        h.asks = .init(&h.numbers);
        try h.table.initInPlace(testing.allocator, .{ .ctx = h, .held = held, .spent = spent, .decide = decide, .ended = ended }, 1, null);
    }

    fn deinit(h: *Holding) void {
        h.table.endAll();
        h.table.deinit();
    }

    fn of(ctx: *anyopaque) *Holding {
        return @ptrCast(@alignCast(ctx));
    }

    fn held(ctx: *anyopaque, fp: *const boundary.hold.Fingerprint, copies: u16) void {
        of(ctx).asks.isHeld(&of(ctx).s, fp, 1, copies, of(ctx).now);
    }

    fn spent(ctx: *anyopaque, key: boundary.hold.Key, line: u32) void {
        of(ctx).asks.spent(&of(ctx).s, key, line, of(ctx).now);
    }

    fn ended(ctx: *anyopaque, fp: *const boundary.hold.Fingerprint, why: boundary.hold.Ended) void {
        of(ctx).asks.ended(&of(ctx).s, fp.key, why, of(ctx).now);
    }

    fn decide(ctx: *anyopaque, _: *const boundary.hold.Fingerprint) ?boundary.hold.Action {
        return of(ctx).action;
    }

    fn still(h: *Holding, fp: *const boundary.hold.Fingerprint, version: u64, copies: u16) void {
        h.asks.stillHeld(&h.s, fp, version, copies, h.now, 100);
    }

    /// A beat, 100 after the last.
    fn beat(h: *Holding) void {
        h.now += 100;
        h.asks.beatAt(&h.s, h.now, 100);
        h.table.eachParked(h, still, looked);
    }

    fn looked(h: *Holding) void {
        h.asks.looked(&h.s, h.now);
    }

    fn park(h: *Holding, w: *boundary.hold.Waiter) !void {
        switch (try h.table.admit(w, .hold)) {
            .parked => {},
            .go, .refuse => return error.TestUnexpectedResult,
        }
    }
};

test "a request held is said at each beat, by one number, until the engine has it, and that it is over once a rule let it go" {
    var h: Holding = .{ .s = .{ .numbered = 1 } };
    try h.init();
    defer h.deinit();
    var w: [3]boundary.hold.Waiter = .{
        .{ .fp = .ofConnection("a.example.com", 443) },
        .{ .fp = .ofConnection("b.example.com", 443) },
        .{ .fp = .ofConnection("a.example.com", 443) },
    };
    try h.park(&w[0]);
    h.beat();
    h.beat();
    try testing.expectEqualStrings("aaa", h.s.told());
    try testing.expectEqual(h.s.numbers[0], h.s.numbers[2]);
    const first = h.s.numbers[0];
    h.asks.taken(first);
    h.beat();
    try testing.expectEqualStrings("", h.s.told());
    // A copy of it is told, by a number of its own: `taken` of the first says nothing of it.
    try h.park(&w[2]);
    h.asks.taken(first);
    try h.park(&w[1]);
    h.beat();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, h.s.told(), "a"));
    // A rule lets all of them go, with no word of it, and the engine never had them.
    h.action = .allow;
    h.table.applyVersion(2);
    for (&w) |*x| switch (x.outcome.?) {
        .go => {},
        .refuse => return error.TestUnexpectedResult,
    };
    // The table said nothing of it: a look finds each of the two gone, and says so until it is taken.
    const keys: [2]End = .{ .init(w[0].fp.key, .rule), .init(w[1].fp.key, .rule) };
    for (0..3) |_| {
        h.beat();
        const told = h.s.told();
        try testing.expectEqual(@as(usize, 2), told.len);
        for (&keys) |*k| try testing.expect(std.mem.indexOfScalar(u8, told, k.fingerprint[63]) != null);
    }
    h.asks.taken(h.s.numbers[0]);
    h.asks.taken(h.s.numbers[1]);
    h.beat();
    try testing.expectEqualStrings("", h.s.told());
}

test "a copy held on a line whose yes was spent is said again, and so is the spent yes, until the engine has them" {
    var h: Holding = .{ .s = .{ .numbered = 1 } };
    try h.init();
    defer h.deinit();
    var w: [2]boundary.hold.Waiter = .{ .{ .fp = .ofConnection("a.example.com", 443) }, .{ .fp = .ofConnection("a.example.com", 443) } };
    try h.park(&w[0]);
    h.asks.taken(h.s.numbers[0]);
    const yes: boundary.hold.Given = .{ .key = w[0].fp.key, .gen = 1, .answer = .once, .version = 1 };
    try testing.expectEqual(boundary.hold.Table.Applied.applied, try h.table.answer(yes));
    try testing.expect(try h.table.spend(w[0].outcome.?.go.?));
    try testing.expectEqualStrings("a1", h.s.told());
    // The engine's queue was full: it did not hear that the yes was spent, and the copy joins a line
    // that is answered. It has the copy.
    try h.park(&w[1]);
    h.asks.taken(h.s.numbers[0]);
    try testing.expectEqualStrings("a", h.s.told());
    // Said again, the spent yes closes that line: the copy is told again after it, each time.
    for (0..2) |_| {
        h.beat();
        try testing.expectEqualStrings("1a", h.s.told());
        h.asks.taken(h.s.numbers[1]);
    }
    // It sends the answer again, and hears that it was spent: the line closes, the copy waits.
    try testing.expectEqual(boundary.hold.Table.Applied.spent, try h.table.answer(yes));
    try testing.expectEqualStrings("1", h.s.told());
    h.beat();
    try testing.expectEqualStrings("1a", h.s.told());
    h.asks.taken(h.s.numbers[0]);
    h.asks.taken(h.s.numbers[1]);
    h.beat();
    try testing.expectEqualStrings("", h.s.told());
}

test "a copy a rule lets go as the yes before it is said spent again is said to be over" {
    var h: Holding = .{ .s = .{ .numbered = 1 } };
    try h.init();
    defer h.deinit();
    var w: [2]boundary.hold.Waiter = .{ .{ .fp = .ofConnection("a.example.com", 443) }, .{ .fp = .ofConnection("a.example.com", 443) } };
    try h.park(&w[0]);
    try testing.expectEqual(boundary.hold.Table.Applied.applied, try h.table.answer(.{ .key = w[0].fp.key, .gen = 1, .answer = .once, .version = 1 }));
    try testing.expect(try h.table.spend(w[0].outcome.?.go.?));
    // The copy has a line of its own when a rule lets it go: the engine has it, and not yet the yes.
    try h.park(&w[1]);
    try testing.expectEqualStrings("a1a", h.s.told());
    h.asks.taken(h.s.numbers[2]);
    h.action = .allow;
    h.table.applyVersion(2);
    const over: End = .init(w[1].fp.key, .rule);
    h.beat();
    h.beat();
    try testing.expect(std.mem.indexOfScalar(u8, h.s.told(), over.fingerprint[63]) != null);
}

test "an engine that knows of no numbers is told once of a request held, and one that comes after it again" {
    var h: Holding = .{ .s = .{ .plain = 1 } };
    try h.init();
    defer h.deinit();
    var w: boundary.hold.Waiter = .{ .fp = .ofConnection("a.example.com", 443) };
    try h.park(&w);
    h.beat();
    h.beat();
    try testing.expectEqualStrings("a", h.s.told());
    h.s.plain = 0;
    h.s.numbered = 1;
    h.table.reraise();
    h.beat();
    try testing.expectEqualStrings("aa", h.s.told());
}

test "a held request that lost its number's place is said again, by another" {
    var h: Holding = .{ .s = .{ .numbered = 1 } };
    try h.init();
    defer h.deinit();
    var w: boundary.hold.Waiter = .{ .fp = .ofConnection("a.example.com", 443) };
    try h.park(&w);
    const n = h.s.numbers[0];
    h.asks.taken(n);
    _ = h.s.told();
    // More requests than there are places come and go on by a rule.
    for (0..held_max) |i| {
        var host: [32]u8 = undefined;
        const fp: boundary.hold.Fingerprint = .ofConnection(try std.fmt.bufPrint(&host, "x{d}.example.com", .{i}), 443);
        h.asks.isHeld(&h.s, &fp, 1, 1, h.now);
        _ = h.s.told();
    }
    h.beat();
    try testing.expectEqualStrings("a", h.s.told());
    try testing.expect(h.s.numbers[0] > n);
}
