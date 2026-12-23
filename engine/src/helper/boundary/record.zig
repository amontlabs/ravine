//! Where the prototype writes what it saw: one JSON object per line, standing in for the record.
//!
//! Every line passes through a last search for the values of the computer's secrets before it is
//! written (`secret-never-written-down`). A line that would have held one is written with the
//! value replaced, so the file can be searched afterwards to check that none ever is.
//!
//! The file is moved to `boundary.log.1` once it is full (`file_max`), and a new one begun: who
//! reads it reads that one first.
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
    /// Not taken whole by the file since then: the disk was full.
    failed_lines: u64 = 0,
    failed_bytes: u64 = 0,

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

    /// The first of the two counts that is not nothing was said in the file.
    fn told(b: *Budget) void {
        if (b.out_lines > 0) {
            b.out_lines = 0;
            b.out_bytes = 0;
        } else {
            b.failed_lines = 0;
            b.failed_bytes = 0;
        }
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

/// How large the file grows. The lines that must be written before what they tell of happens are
/// held to no budget, so at this size the file is moved to its name and `older_suffix`, in place
/// of the one moved there before, and a new one is begun: there are never more than the two.
pub const file_max: u64 = 64 << 20;
pub const older_suffix = ".1";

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

/// The file a record writes, by its name: what moving it and beginning a new one needs.
const Named = struct {
    path: [std.posix.PATH_MAX:0]u8 = undefined,
    older: [std.posix.PATH_MAX:0]u8 = undefined,
    /// How many bytes the file holds, and the one moved before it.
    bytes: u64 = 0,
    older_bytes: u64 = 0,
    /// The file is under its older name already: its move was made, and no new one could be begun.
    moved: bool = false,
    /// After a move that failed, the size at which it is tried again.
    again_at: u64 = 0,
    /// Bytes of older files gone to make room, which no line has said yet.
    dropped: u64 = 0,

    fn of(path: [:0]const u8, fd: c.fd_t) error{NameTooLong}!Named {
        var n: Named = .{};
        _ = std.fmt.bufPrintSentinel(&n.path, "{s}", .{path}, 0) catch return error.NameTooLong;
        _ = std.fmt.bufPrintSentinel(&n.older, "{s}" ++ older_suffix, .{path}, 0) catch return error.NameTooLong;
        n.bytes = sizeOf(fd);
        const older = c.open(&n.older, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (older >= 0) {
            n.older_bytes = sizeOf(older);
            _ = c.close(older);
        }
        return n;
    }

    fn sizeOf(fd: c.fd_t) u64 {
        return @intCast(@max(0, c.lseek(fd, 0, c.SEEK.END)));
    }

    /// Moves the file to its older name and opens a new one in its place; null, and the file is as
    /// it was, when that cannot be done now.
    fn next(n: *Named) ?c.fd_t {
        if (!n.moved) {
            if (c.rename(&n.path, &n.older) == 0) {
                n.dropped += n.older_bytes;
                n.older_bytes = 0;
                n.moved = true;
            } else switch (c.errno(@as(c_int, -1))) {
                // Somebody removed the file: nothing is there to move.
                .NOENT => {},
                else => return null,
            }
        }
        const fd = c.open(&n.path, open_flags, @as(c.mode_t, 0o600));
        if (fd < 0) {
            // The file it goes on in has its own name again.
            if (n.moved and c.rename(&n.older, &n.path) == 0) n.moved = false;
            return null;
        }
        n.older_bytes = if (n.moved) n.bytes else n.older_bytes;
        n.moved = false;
        n.bytes = 0;
        n.again_at = 0;
        return fd;
    }
};

const open_flags: c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true };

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
    /// The file's name, which `open` keeps; null for one that is never moved, as a test's pipe.
    named: ?Named = null,
    /// The file ends inside a line, of which a full disk took a part.
    torn: bool = false,
    /// How large the file grows before it is moved and a new one begun.
    file_max: u64 = file_max,
    clock: *const fn () u64 = monotonicNs,

    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, computer: []const u8) !Record {
        const fd = c.open(path.ptr, open_flags, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        errdefer _ = c.close(fd);
        return .{ .fd = fd, .gpa = gpa, .computer = computer, .budget = .{}, .named = try .of(path, fd), .torn = endsInLine(path) };
    }

    /// Whether the file at `path` ends inside a line: the helper that wrote it ended on a full disk.
    fn endsInLine(path: [:0]const u8) bool {
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return false;
        defer _ = c.close(fd);
        var last: [1]u8 = undefined;
        return c.lseek(fd, -1, c.SEEK.END) >= 0 and c.read(fd, &last, 1) == 1 and last[0] != '\n';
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

    /// Says that a line is missing, for `why`: nobody read what it would have told.
    pub fn missed(r: *Record, comptime why: []const u8) void {
        _ = r.emit(wallMs(), .{ .gap = .{ .why = why, .bytes = 0 } }, false);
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
            r.makeRoom(ms, left.len + out.len);
            if (fits) r.writeLeft(left, b);
        }
        const whole = r.writeAll(out);
        if (!whole) if (r.budget) |*b| {
            b.failed_lines += 1;
            b.failed_bytes += out.len;
        };
        return whole and gap == null;
    }

    const left_max = 2 * 160;

    /// The lines that count what `b` left out and what the file did not take; empty when nothing is
    /// missing.
    fn leftLine(buf: *[left_max]u8, ms: i64, b: *const Budget) []const u8 {
        var n: usize = 0;
        for ([_]struct { []const u8, u64, u64 }{ .{ "over-budget", b.out_lines, b.out_bytes }, .{ "not-written", b.failed_lines, b.failed_bytes } }) |what| {
            const why, const lines, const bytes = what;
            if (lines == 0) continue;
            const said = std.fmt.bufPrint(buf[n..], "{{\"t\":{d},\"kind\":\"gap\",\"why\":\"{s}\",\"lines\":{d},\"bytes\":{d}}}\n", .{ ms, why, lines, bytes }) catch break;
            n += said.len;
        }
        return buf[0..n];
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
        r.makeRoom(wallMs(), left.len);
        r.writeLeft(left, b);
    }

    /// Writes the lines of `leftLine`. A count the file took is not said again when it has no room
    /// for the other.
    fn writeLeft(r: *Record, left: []const u8, b: *Budget) void {
        var rest = left;
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            if (!r.writeAll(rest[0 .. end + 1])) return;
            b.told();
            rest = rest[end + 1 ..];
        }
    }

    /// Begins a new file when the one in use has no room for `more` bytes: the lines written next
    /// all go in one of the two. When it cannot be moved now, it goes on, and is tried again once
    /// it has grown by a 64th of what it may hold. Called under the lock, as all that writes is.
    fn makeRoom(r: *Record, ms: i64, more: u64) void {
        const n = if (r.named) |*x| x else return;
        if (n.bytes == 0 or n.bytes + more <= r.file_max or n.bytes < n.again_at) return;
        const fd = n.next() orelse {
            n.again_at = n.bytes + r.file_max / 64;
            return;
        };
        _ = c.close(r.fd);
        r.fd = fd;
        r.torn = false;
        if (n.dropped == 0) return;
        // What a reader of the two files does not find there any more.
        var buf: [128]u8 = undefined;
        const said = std.fmt.bufPrint(&buf, "{{\"t\":{d},\"kind\":\"gap\",\"why\":\"older-file-dropped\",\"bytes\":{d}}}\n", .{ ms, n.dropped }) catch return;
        if (r.writeAll(said)) n.dropped = 0;
    }

    /// Writes `bytes`, whole lines, on a line of their own. Returns whether the file took them all.
    fn writeAll(r: *Record, bytes: []const u8) bool {
        if (r.torn) {
            if (r.writeSome("\n") != 1) return false;
            r.torn = false;
        }
        const done = r.writeSome(bytes);
        if (done > 0) r.torn = bytes[done - 1] != '\n';
        return done == bytes.len;
    }

    /// Writes `bytes`, and returns how many of them the file took.
    fn writeSome(r: *Record, bytes: []const u8) usize {
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = c.write(r.fd, bytes[done..].ptr, bytes.len - done);
            if (rc <= 0) break;
            done += @intCast(rc);
        }
        if (r.named) |*n| n.bytes += done;
        return done;
    }

    /// What a line holds of `text`, a text the computer or a host chose: at most its first `max`
    /// bytes, as `esc` writes them in `buf`. The search of the line knows a value only whole, so a
    /// text that is cut is searched before, whole, and the line shows no part of a value the cut
    /// goes through. Null with no memory to search it in: nothing of it may be shown.
    pub fn shown(r: *Record, buf: []u8, text: []const u8, max: usize) ?[]const u8 {
        if (text.len <= max and escLen(text) <= buf.len) return esc(buf, text);
        const whole = r.gpa.dupe(u8, text) catch return null;
        defer {
            std.crypto.secureZero(u8, whole);
            r.gpa.free(whole);
        }
        _ = r.scrubAll(whole, .{}) catch |err| switch (err) {
            error.OutOfMemory => return null,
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

/// A folder of its own for a test's `boundary.log`, and what is in it.
const TestDir = struct {
    dir_buf: [200]u8 = undefined,
    dir: [:0]const u8 = "",
    now_buf: [240]u8 = undefined,
    now: [:0]const u8 = "",
    older_buf: [240]u8 = undefined,
    older: [:0]const u8 = "",

    fn make(d: *TestDir) !void {
        const tmp = if (c.getenv("TMPDIR")) |t| std.mem.trimEnd(u8, std.mem.span(t), "/") else "/tmp";
        d.dir = try std.fmt.bufPrintSentinel(&d.dir_buf, "{s}/ravine-roll-{d}-{x}", .{ tmp, c.getpid(), @intFromPtr(d) }, 0);
        d.now = try std.fmt.bufPrintSentinel(&d.now_buf, "{s}/boundary.log", .{d.dir}, 0);
        d.older = try std.fmt.bufPrintSentinel(&d.older_buf, "{s}.1", .{d.now}, 0);
        if (c.mkdir(d.dir.ptr, 0o700) != 0) return error.MkdirFailed;
    }

    /// Removes both files and the folder: false when it held anything else.
    fn remove(d: *TestDir) bool {
        _ = c.unlink(d.now.ptr);
        _ = c.unlink(d.older.ptr);
        return c.rmdir(d.dir.ptr) == 0;
    }

    /// What the file at `path` holds; nothing when there is none.
    fn read(path: [:0]const u8) ![]u8 {
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return std.testing.allocator.alloc(u8, 0);
        defer _ = c.close(fd);
        const text = try std.testing.allocator.alloc(u8, @intCast(c.lseek(fd, 0, c.SEEK.END)));
        errdefer std.testing.allocator.free(text);
        _ = c.lseek(fd, 0, c.SEEK.SET);
        if (c.read(fd, text.ptr, text.len) != text.len) return error.ReadFailed;
        return text;
    }

    /// Reads both files, checks that every line in them is whole, and adds each `n` to `seen`.
    fn numbers(d: *TestDir, seen: []u8) !void {
        for ([_][:0]const u8{ d.older, d.now }) |path| {
            const text = try read(path);
            defer std.testing.allocator.free(text);
            try std.testing.expect(text.len == 0 or text[text.len - 1] == '\n');
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
                defer v.deinit();
                if (v.value.object.get("n")) |n| seen[@intCast(n.integer)] += 1;
            }
        }
    }
};

test "a full file is kept as the one before, a new one is begun, and there are never more than two" {
    var d: TestDir = .{};
    try d.make();
    var kept = true;
    {
        defer kept = d.remove();
        var r = try Record.open(std.testing.allocator, d.now, "00aa");
        defer _ = c.close(r.fd);
        r.file_max = 4096;
        // Calls that are allowed are written whatever the budget holds: it does not bound the file.
        for (0..500) |n| try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
        const now = try TestDir.read(d.now);
        defer std.testing.allocator.free(now);
        const older = try TestDir.read(d.older);
        defer std.testing.allocator.free(older);
        try std.testing.expect(now.len <= 4096 and older.len <= 4096 and older.len > 3900);
        // What is there is the last of what was written, with no line missing between the two.
        var seen: [500]u8 = @splat(0);
        try d.numbers(&seen);
        const first = std.mem.findScalar(u8, &seen, 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(first > 0 and std.mem.allEqual(u8, seen[first..], 1));
        // A new file says first what went for good to make room, and only when something did.
        const said = "\"kind\":\"gap\",\"why\":\"older-file-dropped\",\"bytes\":";
        for ([_][]const u8{ now, older }) |text| {
            const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse return error.TestUnexpectedResult];
            try std.testing.expect(std.mem.find(u8, line, said) != null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, said));
        }
    }
    try std.testing.expect(kept);
}

test "a helper that starts goes on in the file it finds, and moves it once it is full" {
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var n: usize = 0;
    for (0..3) |_| {
        var r = try Record.open(std.testing.allocator, d.now, "00aa");
        defer _ = c.close(r.fd);
        r.file_max = 4096;
        for (0..25) |_| {
            try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
            n += 1;
        }
    }
    // 75 lines of some 60 bytes: past one file, and nothing is gone.
    var seen: [75]u8 = @splat(0);
    try d.numbers(&seen);
    try std.testing.expect(std.mem.allEqual(u8, &seen, 1));
    const older = try TestDir.read(d.older);
    defer std.testing.allocator.free(older);
    try std.testing.expect(older.len > 0);
    try std.testing.expect(std.mem.find(u8, older, "older-file-dropped") == null);
}

test "what a full file left out is counted in the file after it" {
    const Clock = struct {
        var ns: u64 = 5;
        fn now() u64 {
            return ns;
        }
    };
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var r = try Record.open(std.testing.allocator, d.now, "00aa");
    defer _ = c.close(r.fd);
    r.clock = Clock.now;
    r.file_max = 4096;
    r.budget = .{ .bytes = 0, .lines = 0, .bytes_ns = 5, .lines_ns = 5 };
    r.write("\"kind\":\"lookup\"", .{});
    r.write("\"kind\":\"lookup\"", .{});
    // Calls that are allowed fill the file, and the move leaves the count as it was.
    for (0..200) |n| {
        try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
        const older = try TestDir.read(d.older);
        defer std.testing.allocator.free(older);
        if (older.len > 0) break;
    } else return error.TestUnexpectedResult;
    Clock.ns += std.time.ns_per_s;
    r.write("\"kind\":\"connection\"", .{});
    const now = try TestDir.read(d.now);
    defer std.testing.allocator.free(now);
    try std.testing.expect(std.mem.find(u8, now, "\"why\":\"over-budget\",\"lines\":2,") != null);
    try std.testing.expect(std.mem.endsWith(u8, now, "\"kind\":\"connection\"}\n"));
}

test "a file that cannot be moved, or followed by a new one, goes on, and is moved once it can" {
    const Way = enum { not_moved, no_new_file };
    for ([_]Way{ .not_moved, .no_new_file }) |way| {
        errdefer std.debug.print("way: {t}\n", .{way});
        var d: TestDir = .{};
        try d.make();
        defer _ = d.remove();
        var r = try Record.open(std.testing.allocator, d.now, "00aa");
        defer _ = c.close(r.fd);
        r.file_max = 4096;
        var before: c.rlimit = undefined;
        if (c.getrlimit(.NOFILE, &before) != 0) return error.LimitFailed;
        switch (way) {
            // A folder where the older file goes: no file is moved over it.
            .not_moved => if (c.mkdir(d.older.ptr, 0o700) != 0) return error.MkdirFailed,
            // No descriptor left for a new file.
            .no_new_file => {
                const next = c.dup(r.fd);
                if (next < 0) return error.DupFailed;
                _ = c.close(next);
                var none = before;
                none.cur = @intCast(next);
                if (c.setrlimit(.NOFILE, &none) != 0) return error.LimitFailed;
            },
        }
        {
            errdefer _ = c.setrlimit(.NOFILE, &before);
            for (0..200) |n| try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
        }
        if (c.setrlimit(.NOFILE, &before) != 0) return error.LimitFailed;
        // Every line is in the one file there is, under its own name.
        {
            const now = try TestDir.read(d.now);
            defer std.testing.allocator.free(now);
            try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, now, "\"kind\":\"service-call\""));
        }
        if (way == .not_moved and c.rmdir(d.older.ptr) != 0) return error.RmdirFailed;
        for (200..230) |n| try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
        var seen: [230]u8 = @splat(0);
        try d.numbers(&seen);
        try std.testing.expect(std.mem.allEqual(u8, &seen, 1));
        const now = try TestDir.read(d.now);
        defer std.testing.allocator.free(now);
        try std.testing.expect(now.len > 0 and now.len <= 4096);
    }
}

/// Lets no file of this process grow past a size while it is held, as a full disk does: a write
/// takes the bytes there is room for, and the next one none.
const FullDisk = struct {
    before: c.rlimit = undefined,
    action: c.Sigaction = undefined,

    fn at(f: *FullDisk, bytes: u64) !void {
        // The signal that says so ends a process that does not ignore it.
        const ignored: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
        if (c.sigaction(.XFSZ, &ignored, &f.action) != 0) return error.SignalFailed;
        if (c.getrlimit(.FSIZE, &f.before) != 0) return error.LimitFailed;
        var small = f.before;
        small.cur = @intCast(bytes);
        if (c.setrlimit(.FSIZE, &small) != 0) return error.LimitFailed;
    }

    fn end(f: *FullDisk) void {
        _ = c.setrlimit(.FSIZE, &f.before);
        _ = c.sigaction(.XFSZ, &f.action, null);
    }
};

test "a line the disk took a part of does not take the next one with it, in this helper or the one after" {
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var r = try Record.open(std.testing.allocator, d.now, "00aa");
    var full: FullDisk = .{};
    for (0..2) |n| {
        const bytes: u64 = @intCast(c.lseek(r.fd, 0, c.SEEK.END));
        {
            try full.at(bytes + 20);
            defer full.end();
            try std.testing.expect(!r.put("\"kind\":\"service-call\",\"n\":9", .{}));
        }
        try std.testing.expectEqual(@as(i64, @intCast(bytes + 20)), c.lseek(r.fd, 0, c.SEEK.END));
        // The second time, the helper ends before it writes again.
        if (n == 1) {
            _ = c.close(r.fd);
            r = try Record.open(std.testing.allocator, d.now, "00aa");
        }
        try std.testing.expect(r.put("\"kind\":\"service-call\",\"n\":{d}", .{n}));
    }
    defer _ = c.close(r.fd);
    const text = try TestDir.read(d.now);
    defer std.testing.allocator.free(text);
    // What was said to be written is a line of its own.
    for ([_][]const u8{ "\"n\":0}", "\"n\":1}" }) |mark| {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        const line = while (lines.next()) |l| {
            if (std.mem.endsWith(u8, l, mark)) break l;
        } else return error.TestUnexpectedResult;
        const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        v.deinit();
    }
}

test "the lines a full disk did not take are counted once it does" {
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var r = try Record.open(std.testing.allocator, d.now, "00aa");
    defer _ = c.close(r.fd);
    r.write("\"kind\":\"lookup\",\"n\":0", .{});
    {
        var full: FullDisk = .{};
        try full.at(@intCast(c.lseek(r.fd, 0, c.SEEK.END)));
        defer full.end();
        for (1..4) |n| r.write("\"kind\":\"lookup\",\"n\":{d}", .{n});
    }
    r.write("\"kind\":\"lookup\",\"n\":4", .{});
    r.write("\"kind\":\"lookup\",\"n\":5", .{});
    const text = try TestDir.read(d.now);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "\"kind\":\"lookup\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"kind\":\"gap\",\"why\":\"not-written\",\"lines\":3,"));
}

test "a count the file took is not said again when the disk was full for the other" {
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var r = try Record.open(std.testing.allocator, d.now, "00aa");
    defer _ = c.close(r.fd);
    r.budget.?.out_lines = 2;
    r.budget.?.out_bytes = 80;
    r.budget.?.failed_lines = 3;
    r.budget.?.failed_bytes = 120;
    {
        // Room for the first count, and a part of the second.
        var full: FullDisk = .{};
        try full.at(@as(u64, @intCast(c.lseek(r.fd, 0, c.SEEK.END))) + 100);
        defer full.end();
        r.write("\"kind\":\"lookup\",\"n\":0", .{});
    }
    r.write("\"kind\":\"lookup\",\"n\":1", .{});
    const text = try TestDir.read(d.now);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"why\":\"over-budget\",\"lines\":2,"));
    // The line itself was not taken either.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"why\":\"not-written\",\"lines\":4,"));
}

test "lines several threads write at once are each in one file, whole, over a move" {
    var d: TestDir = .{};
    try d.make();
    defer _ = d.remove();
    var r = try Record.open(std.testing.allocator, d.now, "00aa");
    defer _ = c.close(r.fd);
    // Room for all of them in two files, and not in one.
    r.file_max = 64 * 1024;
    const each = 400;
    const Writer = struct {
        fn run(record: *Record, from: usize, failed: *std.atomic.Value(u32)) void {
            for (from..from + each) |n| {
                if (!record.put("\"kind\":\"service-call\",\"n\":{d}", .{n})) _ = failed.fetchAdd(1, .monotonic);
            }
        }
    };
    var failed: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |*t| t.join();
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Writer.run, .{ &r, i * each, &failed });
        started += 1;
    }
    for (&threads) |*t| t.join();
    started = 0;
    try std.testing.expectEqual(@as(u32, 0), failed.load(.monotonic));
    var seen: [4 * each]u8 = @splat(0);
    try d.numbers(&seen);
    try std.testing.expect(std.mem.allEqual(u8, &seen, 1));
    const older = try TestDir.read(d.older);
    defer std.testing.allocator.free(older);
    try std.testing.expect(older.len > 0 and older.len <= r.file_max);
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

/// `text` as the inside of a JSON string, in `buf`, each control byte and each byte that is no
/// part of a character written `?`: a host or a program may send any. What does not fit is cut,
/// never inside a character.
pub fn esc(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const wide = wideAt(text[at..]);
        const piece: []const u8 = if (wide > 0) text[at..][0..wide] else switch (text[at]) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...0x1f, 0x7f...0xff => "?",
            else => text[at..][0..1],
        };
        if (piece.len > buf.len - n) break;
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
        at += @max(wide, 1);
    }
    return buf[0..n];
}

/// How many bytes the character `text` begins with takes; 0 for one of a single byte, and for a
/// byte that begins none.
fn wideAt(text: []const u8) usize {
    if (text[0] < 0x80) return 0;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (len > text.len or !std.unicode.utf8ValidateSlice(text[0..len])) return 0;
    return len;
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

test "a string of any bytes is the inside of a JSON string" {
    var buf: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "a\xffb", "a?b" },
        // The first byte of a character, and what follows is no part of one.
        .{ "\xc3(", "?(" },
        .{ "\xe2\x82", "??" },
        .{ "\xed\xa0\x80", "???" },
        .{ "\u{e9}\x80\u{1f600}", "\u{e9}?\u{1f600}" },
    }) |case| try std.testing.expectEqualStrings(case[1], esc(&buf, case[0]));
    var prng = std.Random.DefaultPrng.init(7);
    for (0..2000) |_| {
        var text: [24]u8 = undefined;
        prng.random().bytes(&text);
        const cut = prng.random().uintLessThan(usize, 65);
        var line: [80]u8 = undefined;
        const whole = try std.fmt.bufPrint(&line, "\"{s}\"", .{esc(buf[0..cut], &text)});
        const v = try std.json.parseFromSlice([]const u8, std.testing.allocator, whole, .{});
        v.deinit();
    }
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
            const got = r.shown(&buf, text[0 .. before + value.len + 30], max).?;
            const want = @min(max, before);
            try std.testing.expectEqualStrings(text[0..@min(want, 40)], got[0..@min(want, 40)]);
            // What follows is the value's place, and nothing of the value.
            try std.testing.expect(std.mem.findNone(u8, got[@min(want, got.len)..], "Xa*") == null);
        }
    }
    // One that fits whole is left to the search of its line.
    try std.testing.expectEqualStrings("cut\\\"secret\\\\73", r.shown(&buf, value, 40).?);
    // Never cut inside a character, and nothing shown with no memory to search it in.
    try std.testing.expectEqualStrings("ab", r.shown(&buf, "ab\u{e9}c", 3).?);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    r.gpa = failing.allocator();
    try std.testing.expectEqual(null, r.shown(&buf, "ab" ++ value, 4));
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
