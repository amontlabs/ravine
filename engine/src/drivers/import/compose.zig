//! One spelling for the names and the patterns an import compares. On a Mac an accented letter of
//! a file's name is kept as it was given: one character from most programs, a letter and its
//! accent from the Finder and others. The system takes the two for one name, and so does Git
//! there (`core.precomposeUnicode`), which composes each name before it holds it against a
//! pattern. The composing is done by the Mac's own iconv, from its `UTF-8-MAC`, as Git's
//! `precompose_utf8.c` does it: any other way to compose differs from Git's in a few characters,
//! and a file could go to a computer that Git ignores. Here the patterns are composed too, so that
//! both sides are spelled one way. Off a Mac the two are two names, and nothing is changed.

const std = @import("std");
const io = @import("io");

const sys = io.sys;

pub const Error = error{ Unavailable, OutOfMemory };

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
pub fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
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

/// The lines of `bytes`, each composed: one that is no UTF-8 changes none of the others. `bytes`
/// is freed, or given back when nothing is to change.
pub fn lines(gpa: std.mem.Allocator, bytes: []u8) Error![]u8 {
    if (!sys.is_darwin or isAscii(bytes)) return bytes;
    defer gpa.free(bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        // Git reads a line up to its first zero byte.
        try append(gpa, &out, std.mem.sliceTo(line, 0));
        if (it.peek() != null) try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn isAscii(text: []const u8) bool {
    for (text) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

test "the two spellings of an accent become one, and what is no text stays as it is" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { given: []const u8, want: []const u8 }{
        .{ .given = "donne\u{301}es/\ndonn\u{e9}es", .want = "donn\u{e9}es/\ndonn\u{e9}es" },
        .{ .given = "plain\n\nlines\n", .want = "plain\n\nlines\n" },
        .{ .given = "\xffe\u{301}\ne\u{301}\n", .want = "\xffe\u{301}\n\u{e9}\n" },
        // Hangul, and an accent on nothing.
        .{ .given = "\u{1112}\u{1161}\u{11ab}", .want = "\u{d55c}" },
        .{ .given = "\u{301}", .want = "\u{301}" },
        // What other composers rewrite and Git leaves: a letter Unicode excludes from composing,
        // the angstrom sign, and a byte-order mark.
        .{ .given = "\u{958}\u{958}", .want = "\u{958}\u{958}" },
        .{ .given = "\u{212b}e\u{301}", .want = "\u{212b}\u{e9}" },
        .{ .given = "\u{feff}!x\u{e9}\n\u{feff}\u{feff}e\u{301}", .want = "\u{feff}!x\u{e9}\n\u{feff}\u{feff}\u{e9}" },
    };
    for (cases) |case| {
        const got = try lines(gpa, try gpa.dupe(u8, case.given));
        defer gpa.free(got);
        try std.testing.expectEqualStrings(if (sys.is_darwin) case.want else case.given, got);
    }
}
