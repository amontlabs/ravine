//! Where the prototype writes what it saw: one JSON object per line, standing in for the record.
//!
//! Every line passes through a last search for the values of the computer's secrets before it is
//! written (`secret-never-written-down`). A line that would have held one is written with the
//! value replaced, so the file can be searched afterwards to check that none ever is.
//!
//! A line can also go to `on_line`, after that search: the helper sends it on to the record of
//! its computer, where the recorder searches it again for the values it knows.

const std = @import("std");
const redact = @import("redact.zig");
const escaped = @import("escaped.zig");
const c = std.c;

/// Takes each line the record writes, under its lock, its secrets' values already replaced. It
/// never waits: every connection's thread writes through the same lock, and a new policy takes it.
pub const LineHook = struct {
    ctx: *anyopaque,
    line_fn: *const fn (ctx: *anyopaque, line: []const u8) void,
    /// Called on the same thread once the lock is let go: for what a line leads to and may take
    /// time. Another thread's lines may come in between.
    after_fn: ?*const fn (ctx: *anyopaque) void = null,
};

/// Largest line `Record.write` will allocate on the heap when a formatted line outgrows its 8 KiB
/// stack buffer, aligned with `managed_record.line_max` (16 KiB). Past this, or on allocation
/// failure while formatting or scrubbing, a fixed-literal `gap` line is written (which
/// `managed_record.boundaryLine` turns into a recorder `gap` via `skip(1)`).
pub const max_line_bytes = 16 * 1024;

/// What one computer may make the Mac write in the file: so much at once, and so much a second after
/// that, as for its console (`helper_daemon.console`, whose figures these are). A line over either
/// is left out of the file, and the next one written comes after one that counts them. The record
/// of the computer gets every line all the same, and has bounds of its own.
pub const Budget = struct {
    pub const bytes_cap: u64 = 1 << 20;
    pub const bytes_per_s: u64 = 16 << 10;
    pub const lines_cap: u64 = 1000;
    pub const lines_per_s: u64 = 100;

    bytes: u64 = bytes_cap,
    lines: u64 = lines_cap,
    /// When each was last filled: a part of a token waits here for the next look.
    bytes_ns: ?u64 = null,
    lines_ns: ?u64 = null,
    /// Left out since the last line written.
    out_lines: u64 = 0,
    out_bytes: u64 = 0,

    fn refill(level: *u64, cap: u64, per_s: u64, last: *?u64, now: u64) void {
        const from = last.* orelse {
            last.* = now;
            return;
        };
        // A clock that went back gives nothing.
        if (now <= from) return;
        const more: u64 = @intCast(@min(std.math.mulWide(u64, now - from, per_s) / std.time.ns_per_s, cap));
        if (more == 0) return;
        level.* = @min(cap, level.* + more);
        last.* = if (level.* == cap) now else from + @as(u64, @intCast(@as(u128, more) * std.time.ns_per_s / per_s));
    }

    /// Whether a write of `lines` and `bytes` is within the budget now, which it then takes.
    fn take(b: *Budget, lines: u64, bytes: u64, now: u64) bool {
        refill(&b.bytes, bytes_cap, bytes_per_s, &b.bytes_ns, now);
        refill(&b.lines, lines_cap, lines_per_s, &b.lines_ns, now);
        if (lines > b.lines or bytes > b.bytes) return false;
        b.lines -= lines;
        b.bytes -= bytes;
        return true;
    }
};

fn wallMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn monotonicNs() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const Record = struct {
    fd: c.fd_t,
    gpa: std.mem.Allocator,
    computer: []const u8,
    /// The values of every secret this helper holds: those of the policy in force, and those of
    /// each older policy a connection still holds.
    values: ?*const redact.Set = null,
    values_older: []const *const redact.Set = &.{},
    mutex: c.pthread_mutex_t = .{},
    lines: u64 = 0,
    /// Lines in which the last search found a value.
    scrubbed: u64 = 0,
    /// Lines replaced by a `gap` notice because they exceeded `max_line_bytes` or hit OOM while
    /// formatting or scrubbing.
    gaps: u64 = 0,
    /// Where each line goes besides the file, once searched.
    on_line: ?LineHook = null,
    /// What the file may take; null: everything, as in tests that read it back.
    budget: ?Budget = null,
    clock: *const fn () u64 = monotonicNs,

    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, computer: []const u8) !Record {
        const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = fd, .gpa = gpa, .computer = computer, .budget = .{} };
    }

    /// Writes one line: `fields` is the inside of a JSON object, after the time and the computer.
    /// The file takes it within its budget.
    pub fn write(r: *Record, comptime fmt: []const u8, args: anytype) void {
        _ = r.line(false, fmt, args);
    }

    /// `write`, saying whether the line was written as it was given: false when a `gap` line
    /// stands in its place, or the file did not take it whole. What must be in the record before
    /// it happens is refused on false, and is written whatever the budget holds.
    pub fn put(r: *Record, comptime fmt: []const u8, args: anytype) bool {
        return r.line(true, fmt, args);
    }

    fn line(r: *Record, must: bool, comptime fmt: []const u8, args: anytype) bool {
        const ms = wallMs();
        var buf: [8192]u8 = undefined;
        var heap: ?[]u8 = null;
        const made = r.format(&buf, &heap, "{{\"t\":{d},\"computer\":\"{s}\"," ++ fmt ++ "}}\n", .{ ms, r.computer } ++ args);
        defer if (heap) |h| {
            std.crypto.secureZero(u8, h);
            r.gpa.free(h);
        };
        // A line that did not fit filled `buf` first.
        const used = switch (made) {
            .text => |text| if (heap == null) text.len else buf.len,
            .gap => buf.len,
        };
        defer std.crypto.secureZero(u8, buf[0..used]);
        return r.emit(ms, made, must);
    }

    /// A line as it was formatted, or why it was not.
    const Line = union(enum) { text: []u8, gap: Gap };
    const Gap = struct { why: []const u8, bytes: usize };

    /// Formats a line in `buf`, or, when it does not fit, in memory of its own, which `heap` then
    /// holds.
    fn format(r: *Record, buf: []u8, heap: *?[]u8, comptime fmt: []const u8, args: anytype) Line {
        if (std.fmt.bufPrint(buf, fmt, args)) |text| return .{ .text = text } else |err| switch (err) {
            error.NoSpaceLeft => {},
        }
        const bytes = std.fmt.count(fmt, args);
        if (bytes > max_line_bytes) return .{ .gap = .{ .why = "too-large", .bytes = bytes } };
        // One allocation of the line's size: no block it outgrew is freed unwiped.
        const block = r.gpa.alloc(u8, bytes) catch return .{ .gap = .{ .why = "oom", .bytes = bytes } };
        heap.* = block;
        const text = std.fmt.bufPrint(block, fmt, args) catch return .{ .gap = .{ .why = "too-large", .bytes = bytes } };
        return .{ .text = text };
    }

    /// Searches `made` and writes it, or a `gap` line in its place. Returns what `put` does.
    fn emit(r: *Record, ms: i64, made: Line, must: bool) bool {
        const whole = r.emitLocked(ms, made, must);
        if (r.on_line) |hook| if (hook.after_fn) |after| after(hook.ctx);
        return whole;
    }

    fn emitLocked(r: *Record, ms: i64, made: Line, must: bool) bool {
        // Under the lock: the sets are changed, and the older one freed, only under it.
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        const gap: ?Gap = switch (made) {
            .text => |text| if (r.scrubAllLocked(text, .{})) |found| none: {
                if (found) r.scrubbed += 1;
                break :none null;
            } else |err| switch (err) {
                error.OutOfMemory => .{ .why = "oom", .bytes = text.len },
            },
            .gap => |g| g,
        };
        var gap_buf: [128]u8 = undefined;
        // A `gap` line holds nothing of the line it stands for, and takes no memory. The recorder
        // counts it as one line missed (`managed_record.boundaryLine`).
        const out: []const u8 = if (gap) |g| blk: {
            r.gaps += 1;
            break :blk std.fmt.bufPrint(&gap_buf, "{{\"t\":{d},\"kind\":\"gap\",\"why\":\"{s}\",\"bytes\":{d}}}\n", .{ ms, g.why, g.bytes }) catch return false;
        } else made.text;
        r.lines += 1;
        if (r.on_line) |hook| hook.line_fn(hook.ctx, out);
        if (r.fd < 0) return gap == null;
        if (r.budget) |*b| {
            // What was left out is said by a line of its own, charged like any other: it goes out
            // with the next line that fits, or neither does.
            var left_buf: [left_max]u8 = undefined;
            const left = leftLine(&left_buf, ms, b);
            const fits = b.take(@as(u64, 1) + @intFromBool(left.len > 0), left.len + out.len, r.clock());
            if (!fits and !must) {
                b.out_lines += 1;
                b.out_bytes += out.len;
                return gap == null;
            }
            if (fits and left.len > 0 and r.writeAll(left)) {
                b.out_lines = 0;
                b.out_bytes = 0;
            }
        }
        return r.writeAll(out) and gap == null;
    }

    const left_max = 160;

    /// The line that counts what `b` left out; empty when it left out nothing.
    fn leftLine(buf: *[left_max]u8, ms: i64, b: *const Budget) []const u8 {
        if (b.out_lines == 0) return "";
        return std.fmt.bufPrint(buf, "{{\"t\":{d},\"kind\":\"gap\",\"why\":\"over-budget\",\"lines\":{d},\"bytes\":{d}}}\n", .{ ms, b.out_lines, b.out_bytes }) catch "";
    }

    /// Says what was left out since the last line, when no line may come after it: once the budget
    /// has room for it, or, at the `end` of the file's writing, whatever it holds.
    pub fn tellLeftOut(r: *Record, end: bool) void {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        const b = if (r.budget) |*x| x else return;
        if (r.fd < 0) return;
        var buf: [left_max]u8 = undefined;
        const left = leftLine(&buf, wallMs(), b);
        if (left.len == 0) return;
        if (!b.take(1, left.len, r.clock()) and !end) return;
        if (!r.writeAll(left)) return;
        b.out_lines = 0;
        b.out_bytes = 0;
    }

    fn writeAll(r: *Record, bytes: []const u8) bool {
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = c.write(r.fd, bytes[done..].ptr, bytes.len - done);
            if (rc <= 0) return false;
            done += @intCast(rc);
        }
        return true;
    }

    /// What a line holds of `text`, a text the computer or a host chose: at most its first `max`
    /// bytes, as `esc` writes them in `buf`. The search of the line knows a value only whole, so a
    /// text that is cut is searched before, whole, and the line shows no part of a value the cut
    /// goes through. With no memory to search it in, nothing of it is shown.
    pub fn shown(r: *Record, buf: []u8, text: []const u8, max: usize) []const u8 {
        if (text.len <= max and escLen(text) <= buf.len) return esc(buf, text);
        const whole = r.gpa.dupe(u8, text) catch return "";
        defer {
            std.crypto.secureZero(u8, whole);
            r.gpa.free(whole);
        }
        _ = r.scrubAll(whole, .{}) catch |err| switch (err) {
            error.OutOfMemory => return "",
        };
        return esc(buf, whole[0..wholeUtf8(whole[0..@min(max, whole.len)])]);
    }

    /// Replaces in `text` every value of the live policy and any lingering older policies, under
    /// `r.mutex` so sets cannot be freed concurrently and newly attached secrets are also scrubbed.
    pub fn scrubAll(r: *Record, text: []u8, opts: escaped.Options) error{OutOfMemory}!bool {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        return r.scrubAllLocked(text, opts);
    }

    fn scrubAllLocked(r: *Record, text: []u8, opts: escaped.Options) error{OutOfMemory}!bool {
        var found = false;
        if (r.values) |set| {
            if (try r.scrub(set, text, opts)) found = true;
        }
        for (r.values_older) |set| {
            if (try r.scrub(set, text, opts)) found = true;
        }
        return found;
    }

    /// Replaces in `text` every value of `set`, as it is and as a reader of the record decodes
    /// it: `esc` writes a `"` or a `\\` in a value in two bytes, which no run of the value as it
    /// is matches. Returns whether it found one.
    fn scrub(r: *Record, set: *const redact.Set, text: []u8, opts: escaped.Options) error{OutOfMemory}!bool {
        var removals: redact.Removals = .{};
        try escaped.redactAll(r.gpa, set, text, &removals, opts);
        return removals.count() > 0;
    }

    /// Changes the sets of values every line is searched for. Once it returns, no line is
    /// searched with the sets it replaced, nor reads `older` it replaced, and they may be freed.
    pub fn setValues(r: *Record, values: ?*const redact.Set, older: []const *const redact.Set) void {
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        r.values = values;
        r.values_older = older;
    }
};

test "a computer that makes lines without end fills no file, and what it left out is counted in one line" {
    const Clock = struct {
        var ns: u64 = 5;
        fn now() u64 {
            return ns;
        }
    };
    const Seen = struct {
        count: usize = 0,
        fn take(ctx: *anyopaque, _: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.count += 1;
        }
    };
    var path_buf: [256]u8 = undefined;
    const tmp = if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp";
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/ravine-budget-{d}.log", .{ tmp, c.getpid() }, 0);
    defer _ = c.unlink(path.ptr);
    var r = try Record.open(std.testing.allocator, path, "00aa");
    defer _ = c.close(r.fd);
    r.clock = Clock.now;
    var seen: Seen = .{};
    r.on_line = .{ .ctx = &seen, .line_fn = Seen.take };
    const name: [250]u8 = @splat('a');
    for (0..20_000) |_| r.write("\"kind\":\"lookup\",\"name\":\"{s}\"", .{&name});
    const flooded = c.lseek(r.fd, 0, c.SEEK.END);
    try std.testing.expect(flooded <= Budget.bytes_cap);
    // The computer's record is offered every one: it has bounds of its own.
    try std.testing.expectEqual(@as(usize, 20_000), seen.count);
    // What must be there before it happens is, budget or none.
    try std.testing.expect(r.put("\"kind\":\"service-call\",\"id\":7", .{}));
    Clock.ns += 10 * std.time.ns_per_s;
    r.write("\"kind\":\"connection\",\"id\":8", .{});
    const len: usize = @intCast(c.lseek(r.fd, 0, c.SEEK.END));
    const text = try std.testing.allocator.alloc(u8, len);
    defer std.testing.allocator.free(text);
    const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY });
    defer _ = c.close(fd);
    try std.testing.expectEqual(@as(isize, @intCast(len)), c.read(fd, text.ptr, len));
    const lookups = std.mem.count(u8, text, "\"kind\":\"lookup\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"why\":\"over-budget\""));
    var want: [64]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.bufPrint(&want, "\"why\":\"over-budget\",\"lines\":{d},", .{20_000 - lookups})) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"service-call\",\"id\":7}") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\"kind\":\"connection\",\"id\":8}\n"));
}

test "what was left out is counted though no line comes after it: by a tick with room, or as the file ends" {
    const Clock = struct {
        var ns: u64 = 5;
        fn now() u64 {
            return ns;
        }
    };
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe(&pipe) != 0) return error.PipeFailed;
    defer _ = c.close(pipe[0]);
    var r: Record = .{ .fd = pipe[1], .gpa = std.testing.allocator, .computer = "00aa", .budget = .{}, .clock = Clock.now };
    defer _ = c.close(r.fd);
    const none: Budget = .{ .bytes = 0, .lines = 0, .bytes_ns = 5, .lines_ns = 5 };
    var got: [512]u8 = undefined;
    for ([_]bool{ false, true }) |end| {
        r.budget = none;
        for (0..3) |_| r.write("\"kind\":\"lookup\"", .{});
        const b = &r.budget.?;
        // Full: a tick says nothing yet, and the end does all the same.
        r.tellLeftOut(false);
        try std.testing.expectEqual(@as(u64, 3), b.out_lines);
        if (!end) Clock.ns += std.time.ns_per_s;
        r.tellLeftOut(end);
        try std.testing.expectEqual(@as(u64, 0), b.out_lines);
        const n: usize = @intCast(c.read(pipe[0], &got, got.len));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got[0..n], "\n"));
        try std.testing.expect(std.mem.indexOf(u8, got[0..n], "\"why\":\"over-budget\",\"lines\":3,") != null);
        // Said once.
        r.tellLeftOut(true);
        try std.testing.expectEqual(@as(u64, 0), r.budget.?.out_lines);
        Clock.ns = 5;
    }
}

/// `text` as the inside of a JSON string, in `buf`. What does not fit is cut, never inside a
/// UTF-8 sequence: a character whose bytes do not all fit is left out whole.
pub fn esc(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |ch| {
        const piece: []const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...0x1f, 0x7f => "?",
            else => &.{ch},
        };
        if (piece.len > buf.len - n) return buf[0..wholeUtf8(buf[0..n])];
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return buf[0..n];
}

/// How many bytes `esc` writes `text` in.
fn escLen(text: []const u8) usize {
    var n: usize = text.len;
    for (text) |ch| switch (ch) {
        '"', '\\', '\n', '\r', '\t' => n += 1,
        else => {},
    };
    return n;
}

/// The length of `bytes` without a UTF-8 sequence its end cuts short.
fn wholeUtf8(bytes: []const u8) usize {
    // A sequence is at most four bytes: its lead is among the last four.
    var back: usize = 0;
    while (back < 4 and back < bytes.len) : (back += 1) {
        const at = bytes.len - 1 - back;
        const b = bytes[at];
        if (b & 0xc0 == 0x80) continue;
        const want = std.unicode.utf8ByteSequenceLength(b) catch return bytes.len;
        return if (at + want > bytes.len) at else bytes.len;
    }
    return bytes.len;
}

test "what a line leads to runs once the record's lock is let go" {
    const After = struct {
        record: ?*Record = null,
        in_line: bool = true,
        calls: u32 = 0,
        calls_free: u32 = 0,

        fn lockFree(r: *Record) bool {
            if (c.pthread_mutex_trylock(&r.mutex) != .SUCCESS) return false;
            _ = c.pthread_mutex_unlock(&r.mutex);
            return true;
        }

        fn line(ctx: *anyopaque, _: []const u8) void {
            const a: *@This() = @ptrCast(@alignCast(ctx));
            a.in_line = lockFree(a.record orelse return);
        }

        fn done(ctx: *anyopaque) void {
            const a: *@This() = @ptrCast(@alignCast(ctx));
            a.calls += 1;
            a.calls_free += @intFromBool(lockFree(a.record orelse return));
        }
    };
    var a: After = .{};
    var r: Record = .{ .fd = -1, .gpa = std.testing.allocator, .computer = "c" };
    a.record = &r;
    r.on_line = .{ .ctx = &a, .line_fn = After.line, .after_fn = After.done };
    r.write("\"kind\":\"x\"", .{});
    try std.testing.expect(!a.in_line);
    try std.testing.expectEqual(@as(u32, 1), a.calls);
    try std.testing.expectEqual(@as(u32, 1), a.calls_free);
}

test "a string's quotes, backslashes and line breaks are escaped" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\nd?", esc(&buf, "a\"b\\c\nd\x01"));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", esc(&small, "abcdef"));
}

test "a string cut to its buffer is never cut inside a character" {
    var five: [5]u8 = undefined;
    // "é" is two bytes, "😀" four: the cut leaves out what does not fit whole.
    try std.testing.expectEqualStrings("abcé", esc(&five, "abcéé"));
    try std.testing.expectEqualStrings("a", esc(five[0..4], "a😀b"));
    try std.testing.expectEqualStrings("a😀", esc(&five, "a😀b"));
    var seven: [7]u8 = undefined;
    try std.testing.expectEqualStrings("ab😀", esc(&seven, "ab😀😀"));
    for (0..12) |n| {
        var buf: [12]u8 = undefined;
        const out = esc(buf[0..n], "é😀\\a€");
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    }
}

test "a text cut to fit a line shows no part of a value the cut goes through, wherever it does" {
    const value = "cut\"secret\\73";
    var set = try redact.Set.init(std.testing.allocator, &.{.{ .value = value, .mask = "XXXXXXXXXXXXX" }}, .{ .mode = .runs });
    defer set.deinit(std.testing.allocator);
    var r: Record = .{ .fd = -1, .gpa = std.testing.allocator, .computer = "00aa" };
    r.setValues(&set, &.{});
    var buf: [40]u8 = undefined;
    for (0..48) |before| {
        var text: [100]u8 = @splat('a');
        @memcpy(text[before..][0..value.len], value);
        for ([_]usize{ 40, 24, 5 }) |max| {
            const got = r.shown(&buf, text[0 .. before + value.len + 30], max);
            const want = @min(max, before);
            try std.testing.expectEqualStrings(text[0..@min(want, 40)], got[0..@min(want, 40)]);
            // What follows is the value's place, and nothing of the value.
            try std.testing.expect(std.mem.findNone(u8, got[@min(want, got.len)..], "Xa*") == null);
        }
    }
    // One that fits whole is left to the search of its line.
    try std.testing.expectEqualStrings("cut\\\"secret\\\\73", r.shown(&buf, value, 40));
    // Never cut inside a character, and nothing shown with no memory to search it in.
    try std.testing.expectEqualStrings("ab", r.shown(&buf, "ab\u{e9}c", 3));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    r.gpa = failing.allocator();
    try std.testing.expectEqualStrings("", r.shown(&buf, "ab" ++ value, 4));
}

test "a line reaches its hook only once the values of secrets are taken out" {
    const Seen = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
        fn take(ctx: *anyopaque, line: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(s.buf[0..line.len], line);
            s.len = line.len;
        }
    };
    var set = try redact.Set.init(std.testing.allocator, &.{.{ .value = "hook-secret-41", .mask = "XXXXXXXXXXXXXX" }}, .{ .mode = .runs });
    defer set.deinit(std.testing.allocator);
    var r: Record = .{ .fd = -1, .gpa = std.testing.allocator, .computer = "00aa" };
    r.setValues(&set, &.{});
    var seen: Seen = .{};
    r.on_line = .{ .ctx = &seen, .line_fn = Seen.take };
    r.write("\"kind\":\"first-seen-host\",\"host\":\"{s}\"", .{"hook-secret-41.example"});
    const line = seen.buf[0..seen.len];
    try std.testing.expect(std.mem.indexOf(u8, line, "first-seen-host") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "hook-secret-41") == null);
    try std.testing.expectEqual(@as(u64, 1), r.scrubbed);
}

test "a line longer than the stack buffer is never dropped silently, and is still scrubbed" {
    const Seen = struct {
        buf: [16384]u8 = undefined,
        len: usize = 0,
        count: usize = 0,
        fn take(ctx: *anyopaque, line: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(line.len, s.buf.len);
            @memcpy(s.buf[0..n], line[0..n]);
            s.len = n;
            s.count += 1;
        }
    };
    // Inspect every freed block to ensure no secret bytes are ever freed unwiped on the heap path.
    const InspectAlloc = struct {
        backing: std.mem.Allocator,
        secret: []const u8,
        leaked_frees: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.indexOf(u8, memory, self.secret) != null) self.leaked_frees += 1;
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    const secret = "oversize-secret-99";
    var set = try redact.Set.init(std.testing.allocator, &.{.{ .value = secret, .mask = "XXXXXXXXXXXXXXXXXX" }}, .{ .mode = .runs });
    defer set.deinit(std.testing.allocator);
    var inspect: InspectAlloc = .{ .backing = std.testing.allocator, .secret = secret };
    var r: Record = .{ .fd = -1, .gpa = inspect.allocator(), .computer = "00aa" };
    r.setValues(&set, &.{});
    var seen: Seen = .{};
    r.on_line = .{ .ctx = &seen, .line_fn = Seen.take };
    var big: [9000]u8 = @splat('a');
    @memcpy(big[100..][0..secret.len], secret);
    r.write("\"kind\":\"model\",\"fact\":\"{s}\"", .{&big});
    try std.testing.expectEqual(@as(u64, 1), r.lines);
    try std.testing.expectEqual(@as(u64, 0), r.gaps);
    try std.testing.expectEqual(@as(u64, 1), r.scrubbed);
    try std.testing.expectEqual(@as(usize, 0), inspect.leaked_frees);
    try std.testing.expectEqual(@as(usize, 1), seen.count);
    const line = seen.buf[0..seen.len];
    try std.testing.expect(line.len > 9000 and line[line.len - 1] == '\n');
    try std.testing.expect(std.mem.indexOf(u8, line, secret) == null);

    // Past max_line_bytes (16 KiB): emits a fixed-literal `gap` notice instead of dropping.
    const huge = try std.testing.allocator.alloc(u8, max_line_bytes + 1024);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'b');
    @memcpy(huge[1000..][0..secret.len], secret);
    r.write("\"kind\":\"model\",\"fact\":\"{s}\"", .{huge});
    try std.testing.expectEqual(@as(u64, 2), r.lines);
    try std.testing.expectEqual(@as(u64, 1), r.gaps);
    try std.testing.expectEqual(@as(usize, 2), seen.count);
    const marker = seen.buf[0..seen.len];
    try std.testing.expect(std.mem.indexOf(u8, marker, "\"kind\":\"gap\",\"why\":\"too-large\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, marker, secret) == null);

    // Under total allocator exhaustion WITH secrets configured: <=8 KiB lines scrub zero-alloc
    // without dropping, while >8 KiB formatting OOM or >8 KiB scrub OOM emits a `gap` notice and
    // leaks zero secret bytes.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var r_oom: Record = .{ .fd = -1, .gpa = failing.allocator(), .computer = "00aa" };
    r_oom.setValues(&set, &.{});
    var seen_oom: Seen = .{};
    r_oom.on_line = .{ .ctx = &seen_oom, .line_fn = Seen.take };
    r_oom.write("\"kind\":\"model\",\"fact\":\"{s}\"", .{&big});
    try std.testing.expectEqual(@as(u64, 1), r_oom.gaps);
    const oom_line = seen_oom.buf[0..seen_oom.len];
    try std.testing.expect(std.mem.indexOf(u8, oom_line, "\"kind\":\"gap\",\"why\":\"oom\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, oom_line, secret) == null);

    // <=8 KiB line succeeds zero-alloc and scrubs the secret even when heap allocation fails.
    r_oom.write("\"kind\":\"model\",\"fact\":\"short-{s}\"", .{secret});
    try std.testing.expectEqual(@as(u64, 2), r_oom.lines);
    try std.testing.expectEqual(@as(u64, 1), r_oom.gaps);
    try std.testing.expectEqual(@as(u64, 1), r_oom.scrubbed);
    try std.testing.expectEqual(@as(usize, 2), seen_oom.count);
    const short_line = seen_oom.buf[0..seen_oom.len];
    try std.testing.expect(std.mem.indexOf(u8, short_line, "short-") != null);
    try std.testing.expect(std.mem.indexOf(u8, short_line, secret) == null);

    // >8 KiB scrub OOM (formatting allocation succeeds, scrub allocation fails): emits `gap`.
    var failing_scrub = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var r_scrub_oom: Record = .{ .fd = -1, .gpa = failing_scrub.allocator(), .computer = "00aa" };
    r_scrub_oom.setValues(&set, &.{});
    var seen_scrub_oom: Seen = .{};
    r_scrub_oom.on_line = .{ .ctx = &seen_scrub_oom, .line_fn = Seen.take };
    r_scrub_oom.write("\"kind\":\"model\",\"fact\":\"{s}\"", .{&big});
    try std.testing.expectEqual(@as(u64, 1), r_scrub_oom.lines);
    try std.testing.expectEqual(@as(u64, 1), r_scrub_oom.gaps);
    const scrub_oom_line = seen_scrub_oom.buf[0..seen_scrub_oom.len];
    try std.testing.expect(std.mem.indexOf(u8, scrub_oom_line, "\"kind\":\"gap\",\"why\":\"oom\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, scrub_oom_line, secret) == null);
}
