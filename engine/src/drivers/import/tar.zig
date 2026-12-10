//! The archive an import streams into the computer: POSIX ustar, with a pax extended header
//! (`x`) before an entry whose path or link text does not fit ustar's fields or is not plain
//! ASCII, whose size is 8 GiB or more, or whose time ustar cannot hold. Owners are 0 and unnamed:
//! the computer extracts with `--no-same-owner`. Modes are permission bits only, no setuid,
//! setgid or sticky bit, and the owner can always read and write a file and enter a directory.
//! The archive ends with two zero blocks and is padded to a whole record of 10240 bytes, as tar
//! writes one.

const std = @import("std");

const Writer = std.Io.Writer;

pub const block = 512;
/// What tar reads and writes at once: 20 blocks.
pub const record = 20 * block;

pub const Kind = enum { file, directory, symlink };

pub const Entry = struct {
    /// The path in the archive, `item` or `item/...`, without a trailing slash.
    path: []const u8,
    kind: Kind,
    /// The mode on the Mac; only its permission bits are kept.
    mode: u32,
    /// Seconds since the epoch.
    mtime: i64,
    /// The bytes that follow a file's header; 0 for a directory and a link.
    size: u64 = 0,
    /// A link's text.
    link: []const u8 = "",
};

/// The largest value 11 octal digits hold: ustar's size and time fields.
const octal11_max: u64 = (1 << 33) - 1;

/// The permission bits written for `e`.
pub fn modeOf(e: Entry) u32 {
    const perm = e.mode & 0o777;
    return switch (e.kind) {
        .file => perm | 0o600,
        .directory => perm | 0o700,
        .symlink => 0o777,
    };
}

/// Whether `s` is printable ASCII, which every tar reads the same.
fn plainAscii(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch >= 0x7f) return false;
    }
    return true;
}

/// Where ustar's 155-byte prefix and 100-byte name split `name`, or null when it does not fit.
fn ustarSplit(name: []const u8) ?usize {
    if (name.len <= 100) return 0;
    // The prefix ends at a slash; the name after it is at most 100 bytes.
    var i: usize = @min(name.len - 1, 155);
    while (i > 0) : (i -= 1) {
        if (name[i] == '/' and name.len - i - 1 <= 100 and name.len - i - 1 > 0) return i;
    }
    return null;
}

/// Writes the header (and pax header) of `e`. A file's `size` bytes come next, then `pad`.
pub fn writeHeader(w: *Writer, e: Entry) Writer.Error!void {
    var name_buf: [4096 + 1]u8 = undefined;
    const dir = e.kind == .directory;
    const name = if (dir) blk: {
        if (e.path.len + 1 > name_buf.len) break :blk e.path;
        @memcpy(name_buf[0..e.path.len], e.path);
        name_buf[e.path.len] = '/';
        break :blk name_buf[0 .. e.path.len + 1];
    } else e.path;

    const split = ustarSplit(name);
    const name_pax = split == null or !plainAscii(name);
    const link_pax = e.link.len > 100 or !plainAscii(e.link);
    const size_pax = e.size > octal11_max;
    const time_pax = e.mtime < 0 or @as(u64, @intCast(e.mtime)) > octal11_max;
    if (name_pax or link_pax or size_pax or time_pax) {
        try writePax(w, name, name_pax, e.link, link_pax, e.size, size_pax, e.mtime, time_pax);
    }

    var h: [block]u8 = @splat(0);
    if (name_pax) {
        // A plain name readers that know no pax can still show: the path's ASCII bytes, cut.
        var n: usize = 0;
        for (name) |ch| {
            if (n == 100) break;
            h[n] = if (ch < 0x20 or ch >= 0x7f) '_' else ch;
            n += 1;
        }
    } else if (split.? == 0) {
        @memcpy(h[0..name.len], name);
    } else {
        const at = split.?;
        @memcpy(h[345..][0..at], name[0..at]);
        @memcpy(h[0 .. name.len - at - 1], name[at + 1 ..]);
    }
    octal(h[100..108], modeOf(e));
    octal(h[108..116], 0);
    octal(h[116..124], 0);
    octal(h[124..136], if (size_pax) 0 else e.size);
    octal(h[136..148], if (time_pax) 0 else @intCast(e.mtime));
    h[156] = switch (e.kind) {
        .file => '0',
        .directory => '5',
        .symlink => '2',
    };
    if (!link_pax) {
        @memcpy(h[157..][0..e.link.len], e.link);
    } else {
        // libarchive takes the pax `linkpath` only over a link field that is not empty: the
        // field holds the start of the text, as Python's tarfile writes it.
        for (e.link[0..@min(e.link.len, 100)], 0..) |ch, i| h[157 + i] = if (ch < 0x20 or ch >= 0x7f) '_' else ch;
    }
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    octal(h[329..337], 0);
    octal(h[337..345], 0);
    seal(&h);
    try w.writeAll(&h);
}

/// Writes the zero bytes that end the data of a file of `size` bytes on a block.
pub fn pad(w: *Writer, size: u64) Writer.Error!void {
    const rest: usize = @intCast(size % block);
    if (rest == 0) return;
    const zeros: [block]u8 = @splat(0);
    try w.writeAll(zeros[0 .. block - rest]);
}

/// Writes the end of the archive: two zero blocks, then zeros to a whole record, given the
/// `written` bytes before it.
pub fn finish(w: *Writer, written: u64) Writer.Error!void {
    const zeros: [block]u8 = @splat(0);
    try w.writeAll(&zeros);
    try w.writeAll(&zeros);
    var at = written + 2 * block;
    while (at % record != 0) : (at += block) try w.writeAll(&zeros);
}

/// How many bytes `writeHeader` writes for `e`.
pub fn headerSize(e: Entry) u64 {
    var counter: Writer.Discarding = .init(&.{});
    writeHeader(&counter.writer, e) catch |err| switch (err) {
        // A discarding writer takes everything.
        error.WriteFailed => {},
    };
    return counter.fullCount();
}

/// The bytes of a pax record `"<len> <key>=<value>\n"`, its own length included.
fn recordLen(key: []const u8, value: []const u8) usize {
    const body = 1 + key.len + 1 + value.len + 1;
    var digits: usize = 1;
    while (true) {
        const total = body + digits;
        var d: usize = 1;
        var v = total;
        while (v >= 10) : (v /= 10) d += 1;
        if (d == digits) return total;
        digits = d;
    }
}

fn putRecord(w: *Writer, key: []const u8, value: []const u8) Writer.Error!void {
    try w.print("{d} {s}=", .{ recordLen(key, value), key });
    try w.writeAll(value);
    try w.writeByte('\n');
}

fn writePax(w: *Writer, name: []const u8, name_pax: bool, link: []const u8, link_pax: bool, size: u64, size_pax: bool, mtime: i64, time_pax: bool) Writer.Error!void {
    var num_buf: [24]u8 = undefined;
    const binary = (name_pax and !std.unicode.utf8ValidateSlice(name)) or (link_pax and !std.unicode.utf8ValidateSlice(link));
    var len: usize = 0;
    if (binary) len += recordLen("hdrcharset", "BINARY");
    if (name_pax) len += recordLen("path", name);
    if (link_pax) len += recordLen("linkpath", link);
    // 24 bytes hold any 64-bit number in decimal, its sign included.
    const size_text = std.fmt.bufPrint(&num_buf, "{d}", .{size}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.WriteFailed,
    };
    if (size_pax) len += recordLen("size", size_text);
    var time_buf: [24]u8 = undefined;
    const time_text = std.fmt.bufPrint(&time_buf, "{d}", .{mtime}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.WriteFailed,
    };
    if (time_pax) len += recordLen("mtime", time_text);

    var h: [block]u8 = @splat(0);
    const pax_name = "././@PaxHeader";
    @memcpy(h[0..pax_name.len], pax_name);
    octal(h[100..108], 0o644);
    octal(h[108..116], 0);
    octal(h[116..124], 0);
    octal(h[124..136], len);
    octal(h[136..148], 0);
    h[156] = 'x';
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    seal(&h);
    try w.writeAll(&h);
    if (binary) try putRecord(w, "hdrcharset", "BINARY");
    if (name_pax) try putRecord(w, "path", name);
    if (link_pax) try putRecord(w, "linkpath", link);
    if (size_pax) try putRecord(w, "size", size_text);
    if (time_pax) try putRecord(w, "mtime", time_text);
    try pad(w, len);
}

/// Writes `v` in octal, zero-padded, ended by a zero byte, over the whole of `field`.
fn octal(field: []u8, v: u64) void {
    const digits = field.len - 1;
    var x = v;
    var i = digits;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + @as(u8, @intCast(x & 7));
        x >>= 3;
    }
    field[digits] = 0;
}

/// Fills the checksum: the sum of the header's bytes with the field read as spaces.
fn seal(h: *[block]u8) void {
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |b| sum += b;
    octal(h[148..155], sum);
    h[155] = ' ';
}

const testing = std.testing;
const fixture = @import("fixture_test.zig");

test "ustar fields: split names, octal fields and the checksum" {
    try testing.expectEqual(@as(?usize, 0), ustarSplit("item/a"));
    const long = "item/" ++ fixture.rep("d", 120) ++ "/" ++ fixture.rep("f", 50);
    const at = ustarSplit(long).?;
    try testing.expectEqual(@as(u8, '/'), long[at]);
    try testing.expect(long.len - at - 1 <= 100);
    try testing.expectEqual(@as(?usize, null), ustarSplit("item/" ++ fixture.rep("x", 200)));
    var f: [8]u8 = undefined;
    octal(&f, 0o755);
    try testing.expectEqualStrings("0000755\x00", &f);
    try testing.expectEqual(@as(usize, 20), recordLen("path", "abcdefghijk"));
    try testing.expectEqual(@as(usize, 99), recordLen("path", fixture.rep("x", 90)));
}

test "archives round-trip through the system tar: long paths, non-ASCII names, long link text, empty files and folders" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const gpa = testing.allocator;

    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    const long_dir = "item/" ++ fixture.rep("d", 120);
    const long_path = long_dir ++ "/" ++ fixture.rep("f", 90);
    const very_long = "item/" ++ fixture.rep(fixture.rep("seg", 30) ++ "/", 4) ++ "end";
    const link_text = "../" ++ fixture.rep("l", 150);
    const accented = "item/caf\xc3\xa9 \xe2\x98\x95.txt";
    const files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "item/a.txt", .data = "hello\n" },
        .{ .path = "item/empty", .data = "" },
        .{ .path = long_path, .data = "long\n" },
        .{ .path = accented, .data = "caf\xc3\xa9" },
        .{ .path = "item/exact", .data = fixture.rep("x", 512) },
    };
    try writeHeader(w, .{ .path = "item", .kind = .directory, .mode = 0o755, .mtime = 1_700_000_000 });
    try writeHeader(w, .{ .path = "item/emptydir", .kind = .directory, .mode = 0o500, .mtime = 1_700_000_000 });
    try writeHeader(w, .{ .path = long_dir, .kind = .directory, .mode = 0o755, .mtime = 1_700_000_000 });
    const deep_dirs = [_][]const u8{
        "item/" ++ fixture.rep("seg", 30),
        "item/" ++ fixture.rep(fixture.rep("seg", 30) ++ "/", 1) ++ fixture.rep("seg", 30),
        "item/" ++ fixture.rep(fixture.rep("seg", 30) ++ "/", 2) ++ fixture.rep("seg", 30),
        "item/" ++ fixture.rep(fixture.rep("seg", 30) ++ "/", 3) ++ fixture.rep("seg", 30),
    };
    for (deep_dirs) |d| try writeHeader(w, .{ .path = d, .kind = .directory, .mode = 0o755, .mtime = 1_700_000_000 });
    for (files) |f| {
        try writeHeader(w, .{ .path = f.path, .kind = .file, .mode = 0o4755, .mtime = 1_600_000_000, .size = f.data.len });
        try w.writeAll(f.data);
        try pad(w, f.data.len);
    }
    try writeHeader(w, .{ .path = very_long, .kind = .file, .mode = 0o644, .mtime = 1_600_000_000, .size = 3 });
    try w.writeAll("dee");
    try pad(w, 3);
    try writeHeader(w, .{ .path = "item/link", .kind = .symlink, .mode = 0o777, .mtime = 1_600_000_000, .link = link_text });
    try writeHeader(w, .{ .path = "item/short-link", .kind = .symlink, .mode = 0o777, .mtime = 1_600_000_000, .link = "a.txt" });
    try finish(w, out.written().len);
    try testing.expectEqual(@as(usize, 0), out.written().len % record);

    const archive = try tmp.writeFile("a.tar", out.written());
    const into = try tmp.mkdir("out");
    try fixture.expectRun(&.{ "tar", "-x", "-f", archive, "-C", into });

    for (files) |f| {
        const got = try tmp.readFile(gpa, "out", f.path);
        defer gpa.free(got);
        try testing.expectEqualStrings(f.data, got);
    }
    const deep = try tmp.readFile(gpa, "out", very_long);
    defer gpa.free(deep);
    try testing.expectEqualStrings("dee", deep);
    var lb: [512]u8 = undefined;
    try testing.expectEqualStrings(link_text, try tmp.readLink(&lb, "out", "item/link"));
    try testing.expectEqualStrings("a.txt", try tmp.readLink(&lb, "out", "item/short-link"));
    // The setuid bit is gone; the empty folder is there, and its owner can enter it.
    const a = try tmp.lstat("out", "item/a.txt");
    try testing.expectEqual(@as(u32, 0o755), a.mode & 0o7777);
    try testing.expectEqual(@as(i128, 1_600_000_000), @divFloor(a.mtime_ns, std.time.ns_per_s));
    const empty_dir = try tmp.lstat("out", "item/emptydir");
    try testing.expectEqual(@as(u32, 0o700), empty_dir.mode & 0o777);
}

test "a header is as long as headerSize says, pax included" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const entries = [_]Entry{
        .{ .path = "item", .kind = .directory, .mode = 0o755, .mtime = 1 },
        .{ .path = "item/" ++ fixture.rep("x", 300), .kind = .file, .mode = 0o644, .mtime = 1, .size = 9 << 30 },
        .{ .path = "item/l", .kind = .symlink, .mode = 0o777, .mtime = -5, .link = "\xff\xfe" },
    };
    for (entries) |e| {
        const before = out.written().len;
        try writeHeader(&out.writer, e);
        try testing.expectEqual(@as(u64, out.written().len - before), headerSize(e));
        try testing.expectEqual(@as(usize, 0), out.written().len % block);
    }
}
