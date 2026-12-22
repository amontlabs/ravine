//! What the helper says once, kept while no engine is there to take it, and said when one asks
//! again (`ask_again`): a sign-in link the computer sent, and a held request that ended. What a
//! monitor took is never said twice.
//!
//! `say` pushes an item and keeps it when nobody took it, under one mutex: an engine that comes
//! back between the two waits for the mutex, and is told. `again` pushes what is kept and lets go
//! of what was taken. Locks are taken in this order: the hold table's, the list's, the server's.
//!
//! An `Item` has:
//! - `reply(*const Item) control.Reply`, the event that says it;
//! - `same(*const Item, *const Item) bool`, true of two that the engine takes for one;
//! - `late(*const Item, now_ns: u64) bool`, true once it is worth nothing to the engine;
//! - `forget(*Item) void`, run as the list lets go of it.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const boundary = @import("boundary");
const signin = @import("signin");

const sys = io.sys;
const control = daemon.control;

/// How long a sign-in link is kept: the engine shows one no longer than that.
pub const link_kept_ns: u64 = 10 * std.time.ns_per_min;
/// The links kept: as many as the engine shows of one computer.
pub const links_max = 8;
/// The ends kept: as many as one computer holds requests.
pub const ends_max = 64;

pub fn Owed(comptime Item: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        mutex: sys.Mutex = .{},
        /// Oldest first.
        items: [capacity]Item = undefined,
        len: usize = 0,

        /// Pushes `item` to the monitors of `server`, and keeps it when none took it: in place of
        /// one that says the same, or of the oldest when the list is full.
        pub fn say(o: *Self, server: anytype, item: *const Item) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            var i: usize = 0;
            while (i < o.len) {
                if (o.items[i].same(item)) o.drop(i) else i += 1;
            }
            if (server.tell(item.reply()) > 0) return;
            if (o.len == capacity) o.drop(0);
            o.items[o.len] = item.*;
            o.len += 1;
        }

        /// Pushes each item kept, oldest first, and lets go of those a monitor took and of those
        /// late at `now_ns`.
        pub fn again(o: *Self, server: anytype, now_ns: u64) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            var i: usize = 0;
            while (i < o.len) {
                const it = &o.items[i];
                if (it.late(now_ns) or server.tell(it.reply()) > 0) o.drop(i) else i += 1;
            }
        }

        /// Lets go of everything kept: nobody asks any more.
        pub fn end(o: *Self) void {
            o.mutex.lock();
            defer o.mutex.unlock();
            while (o.len > 0) o.drop(o.len - 1);
        }

        /// Takes the item at `at` out, the others in their order. The mutex is held.
        fn drop(o: *Self, at: usize) void {
            o.items[at].forget();
            std.mem.copyForwards(Item, o.items[at .. o.len - 1], o.items[at + 1 .. o.len]);
            o.len -= 1;
            o.items[o.len].forget();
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

const testing = std.testing;

/// A server whose monitors come and go as the test says, and which keeps what they took.
const FakeServer = struct {
    monitors: usize = 0,
    took: usize = 0,
    /// The last byte of each line taken, in order.
    lasts: [16]u8 = undefined,
    /// The list an engine asks as it comes back, right after the next push that nobody takes.
    between: ?*Links = null,
    /// That engine was answered at once: nothing made it wait for the push to end.
    answered: bool = false,

    fn tell(s: *FakeServer, r: control.Reply) usize {
        if (s.monitors == 0) {
            const list = s.between orelse return 0;
            s.between = null;
            s.monitors = 1;
            if (list.mutex.tryLock()) {
                list.mutex.unlock();
                list.again(s, 0);
                s.answered = true;
            }
            return 0;
        }
        switch (r) {
            .link_requested => |l| s.lasts[s.took] = l.url[l.url.len - 1],
            .hold_ended => |e| s.lasts[s.took] = e.fingerprint[e.fingerprint.len - 1],
            else => s.lasts[s.took] = '?',
        }
        s.took += 1;
        return s.monitors;
    }

    fn all(s: *const FakeServer) []const u8 {
        return s.lasts[0..s.took];
    }
};

fn link(last: u8, at_ns: u64) Link {
    var l: Link = .{ .len = 27, .at_ns = at_ns };
    @memcpy(l.bytes[0..26], "https://example.com/login/");
    l.bytes[26] = last;
    return l;
}

test "what no monitor took is said once when one asks again, and what one took is not" {
    var s: FakeServer = .{};
    var o: Links = .{};
    o.say(&s, &link('a', 0));
    o.say(&s, &link('b', 0));
    // With still nobody there, asking again keeps both.
    o.again(&s, 1);
    try testing.expectEqual(@as(usize, 2), o.len);
    s.monitors = 1;
    o.again(&s, 2);
    o.again(&s, 3);
    try testing.expectEqualStrings("ab", s.all());
    o.say(&s, &link('c', 4));
    o.again(&s, 5);
    try testing.expectEqualStrings("abc", s.all());
}

test "a link said again while the first is kept is told once, and one taken takes the kept one with it" {
    var s: FakeServer = .{};
    var o: Links = .{};
    o.say(&s, &link('a', 0));
    o.say(&s, &link('b', 0));
    o.say(&s, &link('a', 7));
    try testing.expectEqual(@as(usize, 2), o.len);
    try testing.expectEqual(@as(u64, 7), o.items[1].at_ns);
    s.monitors = 1;
    o.say(&s, &link('b', 8));
    o.again(&s, 9);
    try testing.expectEqualStrings("ba", s.all());
}

test "an engine that comes back between the push and the keeping is told" {
    var s: FakeServer = .{};
    var o: Links = .{};
    s.between = &o;
    o.say(&s, &link('a', 0));
    try testing.expect(s.between == null);
    // It asks once. When it had to wait for the list, it is answered now.
    if (!s.answered) o.again(&s, 1);
    try testing.expectEqualStrings("a", s.all());
    try testing.expectEqual(@as(usize, 0), o.len);
}

test "a link kept for ten minutes is let go, unsaid and wiped" {
    var s: FakeServer = .{};
    var o: Links = .{};
    o.say(&s, &link('a', 5));
    o.say(&s, &link('b', 6));
    s.monitors = 1;
    o.again(&s, 5 + link_kept_ns);
    try testing.expectEqualStrings("b", s.all());
    for (o.items[0].bytes) |b| try testing.expectEqual(@as(u8, 0), b);
    for (o.items[1].bytes) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "a full list lets go of the oldest, and its end wipes what is left" {
    var s: FakeServer = .{};
    var o: Links = .{};
    for (0..links_max + 1) |i| o.say(&s, &link('a' + @as(u8, @intCast(i)), 0));
    try testing.expectEqual(@as(usize, links_max), o.len);
    try testing.expectEqual(@as(u8, 'b'), o.items[0].bytes[o.items[0].len - 1]);
    o.end();
    try testing.expectEqual(@as(usize, 0), o.len);
    for (&o.items) |*it| for (it.bytes) |b| try testing.expectEqual(@as(u8, 0), b);
    s.monitors = 1;
    o.again(&s, 1);
    try testing.expectEqual(@as(usize, 0), s.took);
}

test "the ends of one request are kept by how each ended, however long ago" {
    var s: FakeServer = .{};
    var o: Ends = .{};
    o.say(&s, &End.init(@splat(0x1a), .closed));
    o.say(&s, &End.init(@splat(0x1a), .closed));
    o.say(&s, &End.init(@splat(0x1b), .limit));
    o.say(&s, &End.init(@splat(0x1a), .rule));
    s.monitors = 1;
    o.again(&s, std.math.maxInt(u64));
    try testing.expectEqualStrings("aba", s.all());
}
