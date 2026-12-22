//! One spelling for the names and the patterns an import compares. On a Mac an accented letter of
//! a file's name is kept as it was given: one character from most programs, a letter and its
//! accent from the Finder and others. The system takes the two for one name, and so does Git
//! there (`core.precomposeUnicode`), which composes each name before it holds it against a
//! pattern. Here the patterns are composed too, so that both sides are spelled one way. Off a Mac
//! the two are two names, and nothing is changed.

const std = @import("std");
const io = @import("io");

const sys = io.sys;
const macos = io.macos;

pub const Error = error{ Unavailable, OutOfMemory };

const form_c: macos.CFIndex = 2;

/// Adds `text` to `out`, composed. Text that is no UTF-8 is added as it is.
pub fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    if (!sys.is_darwin or isAscii(text) or !std.unicode.utf8ValidateSlice(text)) return out.appendSlice(gpa, text);
    const f = try macos.frameworks();
    // The two calls that only this file makes, found in the library `frameworks` opened.
    var cf = f.cf;
    const copyMutable = cf.lookup(*const fn (macos.CFTypeRef, macos.CFIndex, macos.CFTypeRef) callconv(.c) macos.CFTypeRef, "CFStringCreateMutableCopy") orelse return error.Unavailable;
    const normalize = cf.lookup(*const fn (macos.CFTypeRef, macos.CFIndex) callconv(.c) void, "CFStringNormalize") orelse return error.Unavailable;
    const given = try f.string(text);
    defer f.CFRelease(given);
    const composed = copyMutable(null, 0, given) orelse return error.OutOfMemory;
    defer f.CFRelease(composed);
    normalize(composed, form_c);
    // Composing makes text shorter but for a few characters, which it makes three times as long
    // at most.
    const room = std.math.mul(usize, text.len, 3) catch return error.OutOfMemory;
    try out.ensureUnusedCapacity(gpa, room + 1);
    const into = out.unusedCapacitySlice();
    if (f.CFStringGetCString(composed, into.ptr, @intCast(room + 1), macos.kCFStringEncodingUTF8) == 0) return error.Unavailable;
    out.items.len += std.mem.indexOfScalar(u8, into, 0) orelse return error.Unavailable;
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
        // Hangul, a letter whose composed form is spelled in two, and an accent on nothing.
        .{ .given = "\u{1112}\u{1161}\u{11ab}", .want = "\u{d55c}" },
        .{ .given = "\u{958}\u{958}", .want = "\u{915}\u{93c}\u{915}\u{93c}" },
        .{ .given = "\u{301}", .want = "\u{301}" },
    };
    for (cases) |case| {
        const got = try lines(gpa, try gpa.dupe(u8, case.given));
        defer gpa.free(got);
        try std.testing.expectEqualStrings(if (sys.is_darwin) case.want else case.given, got);
    }
}
