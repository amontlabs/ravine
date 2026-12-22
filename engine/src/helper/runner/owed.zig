//! What the helper says once, kept until the engine has it: a sign-in link the computer sent, and a
//! held request that ended.
//!
//! Each item has a number, and is told with it to a monitor that says `taken` of it. The engine says
//! so only once the item is in its log, or will never be taken: until then the item is owed, and said
//! again each time an engine asks (`ask_again`) and at a slow beat, for one that was there and could
//! not take it: its queue was full, the computer's start was not done, a secret still waited for its
//! value. To hear one twice changes nothing for the engine. An engine that knows of no numbers never
//! says `taken`: what was written to it is not owed, or it would be said for ever.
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
pub const ends_max = 64;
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

        /// Whether an item told so is owed no more: only an engine that will not say `taken` of it
        /// was there.
        fn settled(told: serve.Server.Told) bool {
            return told.plain > 0 and told.numbered == 0;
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

pub const Links = Owed(Link, links_max);
pub const Ends = Owed(End, ends_max);

/// The request of `key` is held again: an end of it still owed is let go, since said from here on it
/// would close the line of the hold there is now.
pub fn heldAgain(ends: *Ends, key: boundary.hold.Key) void {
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
