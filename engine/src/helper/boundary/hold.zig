//! Held requests, and your answers to their asks (`held-requests-and-asks`, `what-an-ask-holds`,
//! `asks-for-a-burst`, `hold-sentence`, `how-a-hold-ends`, `program-gives-up-first`,
//! `limited-ask-unlisted-hosts`). It is the helper's side of the protocol checked in
//! `research/2026-12-08-holds-and-unlisted-hosts-tla/`, whose names this file keeps.
//!
//! - **Only the held request waits.** Each connection runs on its own thread: a request a rule
//!   holds parks that thread here, and every other connection of the computer goes on.
//! - **A fingerprint names the exact request** (`ApprovalBindsExactBody`): its computer, host,
//!   method, path and the SHA-256 of its body as the program sent it; a connection Ravine does
//!   not read is named by its host and port alone. Your answer, a held request and a late yes
//!   match only by fingerprint. A client request id never joins copies with different bodies:
//!   it is not part of the fingerprint at all.
//! - **Every hold ends** (`EveryHoldEnds`): at Ravine's limit, when the program closes its
//!   connection, or when the computer is paused, stopped or dropped. The request is then refused
//!   as held and not answered, and its ask stays open in the engine.
//! - **An answer is applied under its version** (`AnswerVersionFence`): an answer names the rule
//!   version it was given under, and waits here until the helper holds that version.
//! - **A deny always wins** (`DenyAlwaysWins`): a request a yes releases is decided again by the
//!   rules in force, at release and once more before it is forwarded, and a deny then uses the
//!   yes up.
//! - **A yes is spent once** (`YesSpentOnce`): it is written as spent, durably, before the request
//!   it lets through is forwarded, and the engine is told once it is.
//! - **A yes is never lost** (`YesNeverLost`): an answer is written durably when it arrives; a
//!   request a yes released that ends without being forwarded gives the yes back, for the next
//!   exact copy, unless its host is now listed, when the rule lets that copy through anyway.
//!
//! The durable log, `answers.log` in the helper's own folder, is outside every checkpoint and
//! never copied into a fork: a fork's requests are not the requests you answered.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Key = [32]u8;

/// The longest host, method and path an ask shows.
pub const host_max = 253;
pub const method_max = 16;
pub const path_shown_max = 256;

/// What a held request is, exactly: its key is the digest of every part, and the rest is what
/// its ask shows.
pub const Fingerprint = struct {
    key: Key,
    host_buf: [host_max]u8 = undefined,
    host_len: u8 = 0,
    port: u16 = 0,
    method_buf: [method_max]u8 = undefined,
    method_len: u8 = 0,
    path_buf: [path_shown_max]u8 = undefined,
    path_len: u16 = 0,
    /// The path was longer than the ask shows.
    path_cut: bool = false,
    /// The SHA-256 of the body; all zero on a connection Ravine does not read.
    body: [32]u8 = @splat(0),
    /// Whether Ravine read the request: false for a connection named by host and port alone.
    read: bool = false,

    pub fn host(f: *const Fingerprint) []const u8 {
        return f.host_buf[0..f.host_len];
    }
    pub fn method(f: *const Fingerprint) []const u8 {
        return f.method_buf[0..f.method_len];
    }
    pub fn path(f: *const Fingerprint) []const u8 {
        return f.path_buf[0..f.path_len];
    }

    /// A request Ravine reads: the host, method, whole path and body hash make the key.
    pub fn ofRequest(host_name: []const u8, method_name: []const u8, full_path: []const u8, body_sha: [32]u8) Fingerprint {
        var b = Begun.of(host_name, method_name, full_path);
        return b.finish(body_sha);
    }

    /// A request's fingerprint begun from its head, finished once its body was read: the head's
    /// bytes are not kept that long.
    pub const Begun = struct {
        h: Sha256,
        f: Fingerprint,

        pub fn of(host_name: []const u8, method_name: []const u8, full_path: []const u8) Begun {
            var h = Sha256.init(.{});
            part(&h, "request");
            part(&h, host_name);
            part(&h, method_name);
            part(&h, full_path);
            var f: Fingerprint = .{ .key = @splat(0), .read = true };
            f.setHost(host_name);
            f.method_len = @intCast(@min(method_name.len, method_max));
            @memcpy(f.method_buf[0..f.method_len], method_name[0..f.method_len]);
            f.path_len = @intCast(@min(full_path.len, path_shown_max));
            @memcpy(f.path_buf[0..f.path_len], full_path[0..f.path_len]);
            f.path_cut = full_path.len > path_shown_max;
            return .{ .h = h, .f = f };
        }

        pub fn finish(b: *Begun, body_sha: [32]u8) Fingerprint {
            b.h.update(&body_sha);
            var f = b.f;
            f.key = b.h.finalResult();
            f.body = body_sha;
            return f;
        }
    };

    /// A connection Ravine does not read: its host and port make the key.
    pub fn ofConnection(host_name: []const u8, port_number: u16) Fingerprint {
        var h = Sha256.init(.{});
        part(&h, "connection");
        part(&h, host_name);
        var p: [2]u8 = undefined;
        std.mem.writeInt(u16, &p, port_number, .big);
        h.update(&p);
        var f: Fingerprint = .{ .key = h.finalResult(), .port = port_number };
        f.setHost(host_name);
        return f;
    }

    fn setHost(f: *Fingerprint, host_name: []const u8) void {
        f.host_len = @intCast(@min(host_name.len, host_max));
        for (host_name[0..f.host_len], f.host_buf[0..f.host_len]) |ch, *out| out.* = std.ascii.toLower(ch);
    }
};

fn part(h: *Sha256, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    h.update(&len);
    h.update(bytes);
}

/// The SHA-256 of a body.
pub fn bodyHash(body: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(body, &out, .{});
    return out;
}

/// Your four answers to an ask line (`limited-ask-unlisted-hosts`).
pub const Answer = enum(u8) {
    /// This exact request passes once; nothing else changes.
    once = 1,
    /// The host joins the computer's list, at a new rule version.
    add = 2,
    /// This attempt is refused; nothing else changes.
    deny = 3,
    /// A deny rule for the host, at a new rule version.
    always = 4,

    pub fn parse(text: []const u8) ?Answer {
        if (std.mem.eql(u8, text, "allow-once")) return .once;
        if (std.mem.eql(u8, text, "allow-and-add")) return .add;
        if (std.mem.eql(u8, text, "deny")) return .deny;
        if (std.mem.eql(u8, text, "always-deny")) return .always;
        return null;
    }

    pub fn name(a: Answer) []const u8 {
        return switch (a) {
            .once => "allow-once",
            .add => "allow-and-add",
            .deny => "deny",
            .always => "always-deny",
        };
    }

    pub fn yes(a: Answer) bool {
        return switch (a) {
            .once, .add => true,
            .deny, .always => false,
        };
    }
};

/// One answer, as the engine sends it: the line it answers, by fingerprint and the line's
/// generation, and the rule version it was given under.
pub const Given = struct {
    key: Key,
    /// The engine's number of the ask line for this fingerprint: a line answered and done opens a
    /// new generation for the next copy.
    gen: u32,
    answer: Answer,
    version: u64,
};

/// A yes a request carries until it is forwarded or given back.
pub const Yes = struct { key: Key, gen: u32, version: u64 };

/// Why a hold ended without the request going on.
pub const Ended = enum {
    /// Ravine's limit passed.
    limit,
    /// The program closed its connection, or cancelled the request.
    closed,
    /// The computer is paused, stopped or dropped, or the helper ends.
    stopped,
    /// A deny rule in force matched it.
    rule,
    /// You answered Deny or Always deny.
    you,
    /// Another copy of the same request was let through by the yes: a yes lets pass only its
    /// newest copy.
    other_copy,
};

/// What becomes of a request when it reaches the boundary.
pub const Admitted = union(enum) {
    /// Goes on, with the late yes it matched, if any.
    go: ?Yes,
    /// Refused at once.
    refuse: Ended,
    /// Parked: the caller waits on it with `wait`.
    parked,
};

/// What becomes of a parked request once its hold ended.
pub const Outcome = union(enum) {
    /// Goes on. A yes it carries is spent before it is forwarded, or given back.
    go: ?Yes,
    /// Refused, and why.
    refuse: Ended,
};

/// A request parked on its thread.
pub const Waiter = struct {
    fp: Fingerprint,
    /// Set once the hold ends; read by the parked thread.
    outcome: ?Outcome = null,
    /// When it was parked, in monotonic milliseconds: the newest copy is the one a yes releases.
    since_ms: i64 = 0,
    next: ?*Waiter = null,
    linked: bool = false,
};

/// What the table tells the engine, and asks of the rules in force. Every function is called
/// with the table's lock held: none may call back into the table.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// A request is held: it opens or joins a line of the computer's open ask.
    held: *const fn (ctx: *anyopaque, fp: *const Fingerprint) void,
    /// A yes was spent, or used up by a deny: the engine marks its line done.
    spent: *const fn (ctx: *anyopaque, key: Key, gen: u32) void,
    /// The action the rules in force give a request with this fingerprint now, or null when no
    /// rule matches.
    decide: *const fn (ctx: *anyopaque, fp: *const Fingerprint) ?Action,
    /// Whether the host is listed by the rules in force: a yes given back is then spent, since the
    /// rule lets the next copy through anyway.
    listed: *const fn (ctx: *anyopaque, host: []const u8) bool,
    /// A held request ended without going on: its line stays open, and shows how it ended.
    ended: ?*const fn (ctx: *anyopaque, fp: *const Fingerprint, why: Ended) void = null,
};

pub const Action = enum { allow, hold, deny };

/// The most late yeses, pending answers and spent yeses one helper keeps.
pub const late_max = 256;
pub const pending_max = 256;
pub const spent_max = 4096;

/// The log's file name in the helper's folder.
pub const log_name = "answers.log";
/// Past this size the log is written again with only what is live.
const log_compact_bytes = 256 * 1024;

const Late = struct { key: Key, gen: u32, version: u64 };
const Spent = struct { key: Key, gen: u32 };

pub const Error = error{ Full, LogFailed };

pub const Table = struct {
    mutex: c.pthread_mutex_t = .{},
    changed: c.pthread_cond_t = .{},
    hooks: Hooks,
    /// The rule version in force.
    version: u64,
    head: ?*Waiter = null,
    late: std.ArrayList(Late) = .empty,
    pending: std.ArrayList(Given) = .empty,
    spent: std.ArrayList(Spent) = .empty,
    gpa: std.mem.Allocator,
    /// The durable log, or -1 when the table keeps nothing on disk (a test that says so).
    log_fd: c.fd_t = -1,
    log_dir: ?[:0]const u8 = null,
    log_bytes: usize = 0,

    /// A table at rule version `version`, with what `dir/answers.log` holds read back. `dir`
    /// null keeps nothing on disk.
    pub fn init(gpa: std.mem.Allocator, hooks: Hooks, version: u64, dir: ?[:0]const u8) Error!Table {
        var t: Table = .{ .gpa = gpa, .hooks = hooks, .version = version, .log_dir = dir };
        errdefer t.deinit();
        if (dir) |d| try t.load(d);
        // Answers read back that the version in force already covers are applied now: nothing
        // is parked yet, so a yes becomes a late yes and an Allow & add is spent. No other
        // thread holds the table yet, so its lock is not taken (and never copied while held).
        try t.applyReady();
        return t;
    }

    fn applyReady(t: *Table) Error!void {
        var i: usize = 0;
        while (i < t.pending.items.len) {
            const g = t.pending.items[i];
            if (g.version > t.version) {
                i += 1;
                continue;
            }
            _ = t.pending.orderedRemove(i);
            try t.applyLocked(g);
        }
    }

    pub fn deinit(t: *Table) void {
        t.late.deinit(t.gpa);
        t.pending.deinit(t.gpa);
        t.spent.deinit(t.gpa);
        if (t.log_fd >= 0) _ = c.close(t.log_fd);
        t.log_fd = -1;
    }

    fn lock(t: *Table) void {
        _ = c.pthread_mutex_lock(&t.mutex);
    }
    fn unlock(t: *Table) void {
        _ = c.pthread_mutex_unlock(&t.mutex);
    }

    // --- the durable log

    fn load(t: *Table, dir: [:0]const u8) Error!void {
        var path_buf: [1024]u8 = undefined;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, log_name }, 0) catch return error.LogFailed;
        const fd = c.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LogFailed;
        t.log_fd = fd;
        var answers: std.ArrayList(Given) = .empty;
        defer answers.deinit(t.gpa);
        var lates: std.ArrayList(Late) = .empty;
        defer lates.deinit(t.gpa);
        var buf: [64 * 1024]u8 = undefined;
        var carry: usize = 0;
        _ = c.lseek(fd, 0, c.SEEK.SET);
        while (true) {
            const n = c.read(fd, buf[carry..].ptr, buf.len - carry);
            if (n < 0) return error.LogFailed;
            const have = carry + @as(usize, @intCast(n));
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, buf[0..have], start, '\n')) |nl| {
                t.replay(buf[start..nl], &answers, &lates) catch return error.LogFailed;
                start = nl + 1;
            }
            // A last line with no newline is one a crash cut: it never counted.
            std.mem.copyForwards(u8, buf[0 .. have - start], buf[start..have]);
            carry = have - start;
            t.log_bytes += @intCast(n);
            if (n == 0) break;
            if (carry == buf.len) return error.LogFailed;
        }
        // What is live: late yeses not spent, and answers neither spent nor turned into a late
        // yes, which are applied again (a request they released ended with the helper).
        for (lates.items) |l| if (!t.isSpent(l.key, l.gen)) {
            t.late.append(t.gpa, l) catch return error.Full;
        };
        for (answers.items) |a| {
            if (t.isSpent(a.key, a.gen) or t.findLate(a.key, a.gen) != null) continue;
            t.pending.append(t.gpa, a) catch return error.Full;
        }
        // A log that could not be written again is read whole next time: only its size grows.
        if (t.log_bytes > log_compact_bytes) t.compact() catch |err| switch (err) {
            error.LogFailed, error.Full => {},
        };
    }

    fn replay(t: *Table, line: []const u8, answers: *std.ArrayList(Given), lates: *std.ArrayList(Late)) !void {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = it.next() orelse return;
        var key: Key = undefined;
        _ = std.fmt.hexToBytes(&key, it.next() orelse return error.Bad) catch return error.Bad;
        const gen = try std.fmt.parseInt(u32, it.next() orelse return error.Bad, 10);
        if (std.mem.eql(u8, kind, "S")) {
            try t.markSpent(key, gen);
        } else if (std.mem.eql(u8, kind, "A")) {
            const given = Answer.parse(it.next() orelse return error.Bad) orelse return error.Bad;
            const version = try std.fmt.parseInt(u64, it.next() orelse return error.Bad, 10);
            try answers.append(t.gpa, .{ .key = key, .gen = gen, .answer = given, .version = version });
        } else if (std.mem.eql(u8, kind, "L")) {
            const version = try std.fmt.parseInt(u64, it.next() orelse return error.Bad, 10);
            try lates.append(t.gpa, .{ .key = key, .gen = gen, .version = version });
        } else return error.Bad;
    }

    /// Appends one line to the log and makes it durable before returning.
    fn append(t: *Table, comptime fmt: []const u8, args: anytype) Error!void {
        if (t.log_fd < 0) return;
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return error.LogFailed;
        var off: usize = 0;
        while (off < line.len) {
            const n = c.write(t.log_fd, line[off..].ptr, line.len - off);
            if (n <= 0) return error.LogFailed;
            off += @intCast(n);
        }
        if (!flush(t.log_fd)) return error.LogFailed;
        t.log_bytes += line.len;
    }

    fn compact(t: *Table) Error!void {
        const dir = t.log_dir orelse return;
        var tmp_buf: [1024]u8 = undefined;
        var path_buf: [1024]u8 = undefined;
        const tmp = std.mem.printSentinel(&tmp_buf, "{s}/{s}.new", .{ dir, log_name }, 0) catch return error.LogFailed;
        const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir, log_name }, 0) catch return error.LogFailed;
        const fd = c.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.LogFailed;
        const old = t.log_fd;
        t.log_fd = fd;
        t.log_bytes = 0;
        var ok = true;
        for (t.spent.items) |s| t.append("S {x} {d}", .{ s.key, s.gen }) catch {
            ok = false;
        };
        for (t.late.items) |l| t.append("L {x} {d} {d}", .{ l.key, l.gen, l.version }) catch {
            ok = false;
        };
        for (t.pending.items) |a| t.append("A {x} {d} {s} {d}", .{ a.key, a.gen, a.answer.name(), a.version }) catch {
            ok = false;
        };
        if (!ok or c.rename(tmp.ptr, path.ptr) != 0) {
            _ = c.close(fd);
            t.log_fd = old;
            return error.LogFailed;
        }
        _ = c.close(old);
    }

    // --- the sets

    fn isSpent(t: *const Table, key: Key, gen: u32) bool {
        for (t.spent.items) |s| if (s.gen == gen and std.mem.eql(u8, &s.key, &key)) return true;
        return false;
    }

    fn markSpent(t: *Table, key: Key, gen: u32) error{OutOfMemory}!void {
        if (t.isSpent(key, gen)) return;
        // The oldest spent yeses go first: the engine stops sending an answer once told it is
        // spent, so only a very old one could come again.
        if (t.spent.items.len == spent_max) _ = t.spent.orderedRemove(0);
        try t.spent.append(t.gpa, .{ .key = key, .gen = gen });
    }

    pub fn findLate(t: *const Table, key: Key, gen: u32) ?usize {
        for (t.late.items, 0..) |l, i| if (l.gen == gen and std.mem.eql(u8, &l.key, &key)) return i;
        return null;
    }

    fn lateFor(t: *const Table, key: Key) ?usize {
        for (t.late.items, 0..) |l, i| if (std.mem.eql(u8, &l.key, &key)) return i;
        return null;
    }

    /// Writes `key`, `gen` as spent, durably, then tells the engine. Called before the request it
    /// let through is forwarded.
    fn spendLocked(t: *Table, key: Key, gen: u32) Error!void {
        if (t.isSpent(key, gen)) return;
        try t.append("S {x} {d}", .{ key, gen });
        t.markSpent(key, gen) catch return error.Full;
        t.hooks.spent(t.hooks.ctx, key, gen);
    }

    // --- a request reaches the boundary

    /// What becomes of a request the rules gave `action` (null: no rule matched). A held request
    /// is parked on `w`, which the caller then waits on with `wait`.
    pub fn admit(t: *Table, w: *Waiter, action: ?Action) Error!Admitted {
        t.lock();
        defer t.unlock();
        const late = t.lateFor(w.fp.key);
        if (action) |a| switch (a) {
            .allow => return .{ .go = null },
            .deny => {
                // A late yes a denied request matches is used up (`hold-sentence`).
                if (late) |i| {
                    const l = t.late.items[i];
                    try t.spendLocked(l.key, l.gen);
                    _ = t.late.orderedRemove(i);
                }
                return .{ .refuse = .rule };
            },
            .hold => {},
        };
        // A late yes lets this exact copy pass, once.
        if (late) |i| {
            const l = t.late.orderedRemove(i);
            return .{ .go = .{ .key = l.key, .gen = l.gen, .version = l.version } };
        }
        if (action == null) return .{ .refuse = .rule };
        w.outcome = null;
        w.since_ms = monotonicMs();
        w.next = t.head;
        w.linked = true;
        t.head = w;
        t.hooks.held(t.hooks.ctx, &w.fp);
        return .parked;
    }

    /// Whether `w` is parked: `admit` parked it, and it has not ended.
    pub fn parked(t: *Table, w: *const Waiter) bool {
        t.lock();
        defer t.unlock();
        return w.linked;
    }

    fn unlink(t: *Table, w: *Waiter) void {
        if (!w.linked) return;
        var link = &t.head;
        while (link.*) |cur| {
            if (cur == w) {
                link.* = cur.next;
                break;
            }
            link = &cur.next;
        }
        w.linked = false;
        w.next = null;
    }

    fn end(t: *Table, w: *Waiter, o: Outcome) void {
        t.unlink(w);
        w.outcome = o;
        switch (o) {
            .refuse => |why| if (t.hooks.ended) |f| f(t.hooks.ctx, &w.fp, why),
            .go => {},
        }
        _ = c.pthread_cond_broadcast(&t.changed);
    }

    /// Waits on a parked request until its hold ends: an answer or a rule releases or refuses it,
    /// Ravine's limit `deadline_ms` (monotonic) passes, or `gone` says the program left. `gone`
    /// is asked about every `slice_ms`, with the table's lock let go.
    pub fn wait(t: *Table, w: *Waiter, deadline_ms: i64, gone_ctx: anytype, comptime gone: fn (@TypeOf(gone_ctx)) bool, slice_ms: i64) Outcome {
        while (true) {
            t.lock();
            if (w.outcome) |o| {
                t.unlock();
                return o;
            }
            const now = monotonicMs();
            if (now >= deadline_ms) {
                t.end(w, .{ .refuse = .limit });
                t.unlock();
                return .{ .refuse = .limit };
            }
            timedWait(&t.changed, &t.mutex, @min(deadline_ms - now, slice_ms));
            const o = w.outcome;
            t.unlock();
            if (o) |out| return out;
            if (gone(gone_ctx)) {
                t.lock();
                defer t.unlock();
                // An answer that came meanwhile wins: what it released goes nowhere now, and a
                // yes it carries is given back by the caller.
                if (w.outcome) |out| return out;
                t.end(w, .{ .refuse = .closed });
                return .{ .refuse = .closed };
            }
        }
    }

    /// Ends every parked request: the computer is paused, stopped or dropped.
    pub fn endAll(t: *Table) void {
        t.lock();
        defer t.unlock();
        while (t.head) |w| t.end(w, .{ .refuse = .stopped });
    }

    /// Raises again the ask of every request still parked: the engine's connection came back.
    pub fn reraise(t: *Table) void {
        t.lock();
        defer t.unlock();
        var it = t.head;
        while (it) |w| : (it = w.next) t.hooks.held(t.hooks.ctx, &w.fp);
    }

    // --- after a request was released

    /// Spends the yes a request carries, durably, before it is forwarded. Called once the rules
    /// in force were asked again and still let it through (`DenyAlwaysWins`).
    pub fn spend(t: *Table, y: Yes) Error!void {
        t.lock();
        defer t.unlock();
        try t.spendLocked(y.key, y.gen);
    }

    /// A request a yes released ended without being forwarded: the program left, Ravine's limit
    /// on the wait for its address passed, or the lookup failed. The yes goes back for the next
    /// exact copy, unless the host is listed now and the rule lets that copy through: then it is
    /// spent (`YesNeverLost`).
    pub fn giveBack(t: *Table, y: Yes, host: []const u8) Error!void {
        t.lock();
        defer t.unlock();
        if (t.hooks.listed(t.hooks.ctx, host)) return t.spendLocked(y.key, y.gen);
        if (t.isSpent(y.key, y.gen) or t.findLate(y.key, y.gen) != null) return;
        if (t.late.items.len == late_max) return error.Full;
        try t.append("L {x} {d} {d}", .{ y.key, y.gen, y.version });
        t.late.append(t.gpa, .{ .key = y.key, .gen = y.gen, .version = y.version }) catch return error.Full;
    }

    // --- your answers, and the rules

    /// What `answer` did with an answer.
    pub const Applied = enum {
        /// Already spent: the engine is told so again.
        spent,
        /// Written down; it waits until the helper holds its rule version.
        waiting,
        /// Applied.
        applied,
    };

    /// Takes one answer from the engine. It is written durably before anything is done with it,
    /// so that a helper that crashes applies it again when it starts.
    pub fn answer(t: *Table, g: Given) Error!Applied {
        t.lock();
        defer t.unlock();
        if (t.isSpent(g.key, g.gen)) {
            t.hooks.spent(t.hooks.ctx, g.key, g.gen);
            return .spent;
        }
        if (t.findLate(g.key, g.gen) != null) return .applied;
        for (t.pending.items) |p| if (p.gen == g.gen and std.mem.eql(u8, &p.key, &g.key)) return .waiting;
        if (t.pending.items.len == pending_max) return error.Full;
        try t.append("A {x} {d} {s} {d}", .{ g.key, g.gen, g.answer.name(), g.version });
        if (g.version > t.version) {
            t.pending.append(t.gpa, g) catch return error.Full;
            return .waiting;
        }
        try t.applyLocked(g);
        return .applied;
    }

    fn applyLocked(t: *Table, g: Given) Error!void {
        // The requests this line holds: every parked copy with its fingerprint. The newest is
        // the one a yes lets through.
        var newest: ?*Waiter = null;
        var it = t.head;
        while (it) |w| : (it = w.next) {
            if (!std.mem.eql(u8, &w.fp.key, &g.key)) continue;
            const older = if (newest) |n| w.since_ms < n.since_ms else false;
            if (!older) newest = w;
        }
        switch (g.answer) {
            .deny, .always => {
                t.endKey(g.key, .{ .refuse = .you }, null);
                try t.spendLocked(g.key, g.gen);
            },
            .once, .add => {
                const w = newest orelse {
                    // The hold ended already. Allow once waits for the next exact copy; Allow &
                    // add listed the host, so a retry passes by the rule and the yes is spent.
                    switch (g.answer) {
                        .add => return t.spendLocked(g.key, g.gen),
                        .once, .deny, .always => {},
                    }
                    if (t.late.items.len == late_max) return error.Full;
                    try t.append("L {x} {d} {d}", .{ g.key, g.gen, g.version });
                    t.late.append(t.gpa, .{ .key = g.key, .gen = g.gen, .version = g.version }) catch return error.Full;
                    return;
                };
                // Decided again at release: a deny in force uses the yes up.
                const now = t.hooks.decide(t.hooks.ctx, &w.fp) orelse .hold;
                switch (now) {
                    .deny => {
                        t.endKey(g.key, .{ .refuse = .rule }, null);
                        return t.spendLocked(g.key, g.gen);
                    },
                    .allow, .hold => {},
                }
                // The newest copy goes on with the yes; the others parked with it end.
                t.endKey(g.key, .{ .refuse = .other_copy }, w);
                t.end(w, .{ .go = .{ .key = g.key, .gen = g.gen, .version = g.version } });
            },
        }
    }

    /// Ends every parked request with fingerprint `key` but `except`.
    fn endKey(t: *Table, key: Key, o: Outcome, except: ?*Waiter) void {
        var it = t.head;
        while (it) |w| {
            const next = w.next;
            if (w != except and std.mem.eql(u8, &w.fp.key, &key)) t.end(w, o);
            it = next;
        }
    }

    /// The helper now holds rule version `version`: every parked request is decided again, so a
    /// new deny refuses it and a new allow lets it go, and every answer that waited for this
    /// version is applied.
    pub fn applyVersion(t: *Table, version: u64) Error!void {
        t.lock();
        defer t.unlock();
        if (version <= t.version) return;
        t.version = version;
        var it = t.head;
        while (it) |w| {
            const next = w.next;
            switch (t.hooks.decide(t.hooks.ctx, &w.fp) orelse .deny) {
                .deny => t.end(w, .{ .refuse = .rule }),
                .allow => t.end(w, .{ .go = null }),
                .hold => {},
            }
            it = next;
        }
        try t.applyReady();
    }

    /// How many requests are parked, late yeses kept and answers waiting.
    pub fn counts(t: *Table) struct { parked: usize, late: usize, pending: usize, spent: usize } {
        t.lock();
        defer t.unlock();
        var n: usize = 0;
        var it = t.head;
        while (it) |w| : (it = w.next) n += 1;
        return .{ .parked = n, .late = t.late.items.len, .pending = t.pending.items.len, .spent = t.spent.items.len };
    }

    /// Whether `key`, `gen` is spent.
    pub fn spentYes(t: *Table, key: Key, gen: u32) bool {
        t.lock();
        defer t.unlock();
        return t.isSpent(key, gen);
    }
};

/// Makes what was written to `fd` durable: `F_FULLFSYNC` on macOS, whose plain `fsync` leaves
/// data in the drive's cache.
fn flush(fd: c.fd_t) bool {
    if (builtin.os.tag.isDarwin()) {
        if (c.fcntl(fd, c.F.FULLFSYNC) != -1) return true;
    }
    return c.fsync(fd) == 0;
}

pub fn monotonicMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn timedWait(cond: *c.pthread_cond_t, mutex: *c.pthread_mutex_t, ms: i64) void {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
    var nsec = @as(i64, ts.nsec) + @max(ms, 1) * 1_000_000;
    var sec = @as(i64, ts.sec);
    sec += @divTrunc(nsec, 1_000_000_000);
    nsec = @mod(nsec, 1_000_000_000);
    ts.sec = @intCast(sec);
    ts.nsec = @intCast(nsec);
    _ = c.pthread_cond_timedwait(cond, mutex, &ts);
}

test {
    _ = @import("test/hold_test.zig");
}
