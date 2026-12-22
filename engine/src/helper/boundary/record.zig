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

    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, computer: []const u8) !Record {
        const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = fd, .gpa = gpa, .computer = computer };
    }

    /// Writes one line: `fields` is the inside of a JSON object, after the time and the computer.
    pub fn write(r: *Record, comptime fmt: []const u8, args: anytype) void {
        _ = r.put(fmt, args);
    }

    /// `write`, saying whether the line was written as it was given: false when a `gap` line
    /// stands in its place, or the file did not take it whole. What must be in the record before
    /// it happens is refused on false.
    pub fn put(r: *Record, comptime fmt: []const u8, args: anytype) bool {
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
        const ms = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
        var buf: [8192]u8 = undefined;
        var heap: ?[]u8 = null;
        const line = r.format(&buf, &heap, "{{\"t\":{d},\"computer\":\"{s}\"," ++ fmt ++ "}}\n", .{ ms, r.computer } ++ args);
        defer if (heap) |h| {
            std.crypto.secureZero(u8, h);
            r.gpa.free(h);
        };
        // A line that did not fit filled `buf` first.
        const used = switch (line) {
            .text => |text| if (heap == null) text.len else buf.len,
            .gap => buf.len,
        };
        defer std.crypto.secureZero(u8, buf[0..used]);
        return r.emit(ms, line);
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

    /// Searches `line` and writes it, or a `gap` line in its place. Returns what `put` does.
    fn emit(r: *Record, ms: i64, line: Line) bool {
        const whole = r.emitLocked(ms, line);
        if (r.on_line) |hook| if (hook.after_fn) |after| after(hook.ctx);
        return whole;
    }

    fn emitLocked(r: *Record, ms: i64, line: Line) bool {
        // Under the lock: the sets are changed, and the older one freed, only under it.
        _ = c.pthread_mutex_lock(&r.mutex);
        defer _ = c.pthread_mutex_unlock(&r.mutex);
        const gap: ?Gap = switch (line) {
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
        } else line.text;
        r.lines += 1;
        if (r.on_line) |hook| hook.line_fn(hook.ctx, out);
        if (r.fd < 0) return gap == null;
        var done: usize = 0;
        while (done < out.len) {
            const rc = c.write(r.fd, out[done..].ptr, out.len - done);
            if (rc <= 0) return false;
            done += @intCast(rc);
        }
        return gap == null;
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
