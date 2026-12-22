//! The two ways Git may read a name on a Mac. An accented letter of a file's name is kept there as
//! it was given: one character from most programs, a letter and its accent from the Finder and
//! others. The system takes the two for one name. Git composes each name before it holds it
//! against a pattern when `core.precomposeUnicode` is true, reads it as it is written when it is
//! not, and never changes a pattern. Which of the two holds for a folder depends on who made the
//! repository and where, so the walk reads each name both ways (`Spelled`), and leaves behind what
//! either way says is ignored.
//!
//! The composing is done by the Mac's own iconv, from its `UTF-8-MAC`, as Git's
//! `precompose_utf8.c` does it: any other way to compose differs from Git's in a few characters,
//! and a file could go to a computer that Git ignores. Off a Mac Git composes nothing, and the two
//! ways are one.

const std = @import("std");
const io = @import("io");

const sys = io.sys;

pub const Error = error{ Unavailable, OutOfMemory };

pub const Spelling = enum { written, composed };

/// A path in the two ways Git may read it.
pub const Spelled = struct {
    written: []const u8,
    composed: []const u8,

    /// The top of a repository: no path at all.
    pub const top: Spelled = .{ .written = "", .composed = "" };

    pub fn of(s: Spelled, spelling: Spelling) []const u8 {
        return switch (spelling) {
            .written => s.written,
            .composed => s.composed,
        };
    }

    /// Whether both ways read the same.
    pub fn isOne(s: Spelled) bool {
        return std.mem.eql(u8, s.written, s.composed);
    }

    pub fn dupe(s: Spelled, gpa: std.mem.Allocator) error{OutOfMemory}!Spelled {
        const written = try gpa.dupe(u8, s.written);
        errdefer gpa.free(written);
        return .{ .written = written, .composed = try gpa.dupe(u8, s.composed) };
    }

    pub fn free(s: Spelled, gpa: std.mem.Allocator) void {
        gpa.free(s.written);
        gpa.free(s.composed);
    }
};

/// A path that grows and shrinks by one name at a time, in both ways.
pub const Path = struct {
    written: std.ArrayList(u8) = .empty,
    composed: std.ArrayList(u8) = .empty,

    /// How long the path is.
    pub const Length = struct { written: usize = 0, composed: usize = 0 };

    pub fn deinit(p: *Path, gpa: std.mem.Allocator) void {
        p.written.deinit(gpa);
        p.composed.deinit(gpa);
    }

    pub fn length(p: *const Path) Length {
        return .{ .written = p.written.items.len, .composed = p.composed.items.len };
    }

    pub fn shrinkTo(p: *Path, n: Length) void {
        p.written.shrinkRetainingCapacity(n.written);
        p.composed.shrinkRetainingCapacity(n.composed);
    }

    /// Adds `name`, after a slash when the path holds something.
    pub fn push(p: *Path, gpa: std.mem.Allocator, name: []const u8) Error!void {
        if (p.written.items.len > 0) {
            try p.written.append(gpa, '/');
            try p.composed.append(gpa, '/');
        }
        try p.written.appendSlice(gpa, name);
        try append(gpa, &p.composed, name);
    }

    /// Takes the last name off, with the slash before it.
    pub fn pop(p: *Path) void {
        for ([_]*std.ArrayList(u8){ &p.written, &p.composed }) |text| {
            text.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, text.items, '/') orelse 0);
        }
    }

    /// Adds the whole of `path`.
    pub fn pushPath(p: *Path, gpa: std.mem.Allocator, path: Spelled) error{OutOfMemory}!void {
        try p.written.appendSlice(gpa, path.written);
        try p.composed.appendSlice(gpa, path.composed);
    }

    /// The path below the folder that `n` is the length of.
    pub fn below(p: *const Path, n: Length) Spelled {
        return .{ .written = after(p.written.items, n.written), .composed = after(p.composed.items, n.composed) };
    }

    fn after(path: []const u8, n: usize) []const u8 {
        if (n == 0) return path;
        return if (path.len > n) path[n + 1 ..] else "";
    }

    /// The path of the folder that `n` is the length of.
    pub fn upTo(p: *const Path, n: Length) Spelled {
        return .{ .written = p.written.items[0..n.written], .composed = p.composed.items[0..n.composed] };
    }
};

/// The Mac's iconv, the library Git calls there, opened at run time: a build off a Mac needs none.
const Iconv = struct {
    lib: std.DynLib,
    iconv_open: *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) usize,
    iconv: *const fn (usize, *[*]const u8, *usize, *[*]u8, *usize) callconv(.c) usize,
    iconv_close: *const fn (usize) callconv(.c) c_int,

    fn open() error{Unavailable}!Iconv {
        var i: Iconv = undefined;
        i.lib = std.DynLib.open("/usr/lib/libiconv.2.dylib") catch |err| switch (err) {
            else => return error.Unavailable,
        };
        errdefer i.lib.close();
        inline for (.{ "iconv_open", "iconv", "iconv_close" }) |name| {
            @field(i, name) = i.lib.lookup(@FieldType(Iconv, name), name) orelse return error.Unavailable;
        }
        return i;
    }
};

/// Opened once, under a lock, and kept.
var opened: ?Iconv = null;
var opened_lock: sys.Mutex = .{};

fn library() error{Unavailable}!*const Iconv {
    opened_lock.lock();
    defer opened_lock.unlock();
    if (opened == null) opened = try Iconv.open();
    return &opened.?;
}

/// Adds `text` to `out`, composed. Text that does not convert whole, as one that is no UTF-8, is
/// added as it is.
fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    if (!sys.is_darwin or isAscii(text)) return out.appendSlice(gpa, text);
    const i = try library();
    const failed = std.math.maxInt(usize);
    const conversion = i.iconv_open("UTF-8", "UTF-8-MAC");
    if (conversion == failed) return error.Unavailable;
    defer _ = i.iconv_close(conversion);
    // A letter composed takes no more room than the letter and its accents.
    try out.ensureUnusedCapacity(gpa, text.len);
    const into = out.unusedCapacitySlice();
    var from = text.ptr;
    var from_left = text.len;
    var to = into.ptr;
    var to_left = into.len;
    if (i.iconv(conversion, &from, &from_left, &to, &to_left) == failed or from_left != 0) return out.appendSliceAssumeCapacity(text);
    out.items.len += into.len - to_left;
}

fn isAscii(text: []const u8) bool {
    for (text) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

test "a name is composed as Git composes it, and what Git leaves stays as it is" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { given: []const u8, want: []const u8 }{
        .{ .given = "donne\u{301}es", .want = "donn\u{e9}es" },
        .{ .given = "donn\u{e9}es", .want = "donn\u{e9}es" },
        .{ .given = "plain", .want = "plain" },
        .{ .given = "\xffe\u{301}", .want = "\xffe\u{301}" },
        // Hangul, and an accent on nothing.
        .{ .given = "\u{1112}\u{1161}\u{11ab}", .want = "\u{d55c}" },
        .{ .given = "\u{301}", .want = "\u{301}" },
        // What other composers rewrite and Git leaves: a letter Unicode excludes from composing,
        // the angstrom sign, and a byte-order mark.
        .{ .given = "\u{958}\u{958}", .want = "\u{958}\u{958}" },
        .{ .given = "\u{212b}e\u{301}", .want = "\u{212b}\u{e9}" },
        .{ .given = "\u{feff}!x\u{e9}", .want = "\u{feff}!x\u{e9}" },
        .{ .given = "\u{feff}\u{feff}e\u{301}", .want = "\u{feff}\u{feff}\u{e9}" },
    };
    for (cases) |case| {
        var path: Path = .{};
        defer path.deinit(gpa);
        try path.push(gpa, "a");
        const folder = path.length();
        try path.push(gpa, case.given);
        const got = path.below(folder);
        try std.testing.expectEqualStrings(case.given, got.written);
        try std.testing.expectEqualStrings(if (sys.is_darwin) case.want else case.given, got.composed);
        try std.testing.expectEqualStrings("a", path.upTo(folder).composed);
        path.shrinkTo(folder);
        try std.testing.expectEqualStrings("a", path.below(.{}).written);
    }
}
