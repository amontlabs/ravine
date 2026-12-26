//! The reads of one host of a presenter, a page at a time, in turns: what a view shows beside the state, the
//! records, the lines of the disk, the matcher's opinions, and how far behind the recorder is. A page is
//! kept only by the connection, and so of the history, it was asked on.

const std = @import("std");
const engine = @import("engine");
const ask = @import("presenter_ask.zig");
const damage = @import("presenter_damage.zig");
const feeds = @import("feed.zig");
const opinion_log = @import("opinion_log.zig");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");
const receipts = @import("receipts");
const record_log = @import("record_log.zig");

const api = engine.api;
const write = presenter_engine.write;
const Code = presenter_engine.Code;
const Failure = presenter_host.Failure;
const Held = presenter_host.Held;
const Host = presenter_host.Host;
const Now = presenter.Now;
const RecordReading = presenter_host.RecordReading;

/// How often the record of a computer that runs is read on: of the one shown, and of the others.
const shown_poll_ms = 2_000;
const fleet_poll_ms = 4_000;
/// The most lines asked for in one page of a record: the engine's own bound on a page is some 60 KB.
const record_page = 1_024;

/// Each does one page at most of what it reads, and says whether there was any: they take turns.
pub const all = [_]*const fn (*Host, Now) Failure!bool{ readAsked, readRecord, readDisk, readOpinions, damage.checkRecord, readStatus, Host.buildHistory };

/// Carries out the read of `h.read`. Null when the connection is gone with it, which another replaces.
pub fn fetch(h: *Host, now: Now) Failure!?union(enum) { answer: presenter_engine.Answer, code: i32 } {
    const to = h.engine.?;
    const answer = to.vtable.read(to.ctx, h.read.?) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ProtocolViolation => return .{ .code = presenter_engine.codeOf(err) },
        error.HistoryChanged => {
            h.replace(.history_changed, now);
            return null;
        },
        error.EngineUnreachable, error.VersionUnsupported, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated => {
            h.replace(.reconnected, now);
            return null;
        },
    };
    const code = answer.as("refused") orelse return .{ .answer = answer };
    switch (code.*) {
        .session_evicted => {
            h.replace(.session_evicted, now);
            return null;
        },
        else => return .{ .code = @backingInt(code.*) },
    }
}

/// The reply of the kind `name` that `answer` is; null for any other, which goes.
pub fn reply(h: *Host, answer: presenter_engine.Answer, comptime name: []const u8) ?*@FieldType(api.ReadReply, name) {
    return answer.as(name) orelse {
        answer.free(h.p.gpa);
        return null;
    };
}

/// Reads on what a view shows beside the state and the records.
fn readAsked(h: *Host, now: Now) Failure!bool {
    const gpa = h.p.gpa;
    if (h.asking == null) {
        const kept = for (h.kept.items) |kept| {
            if (kept.is_wanted and (kept.is_stale or (if (kept.again_ms) |at| at <= now.ms else false))) break kept;
        } else return false;
        kept.is_stale = false;
        kept.again_ms = null;
        h.asking = .begin(gpa, kept);
    }
    const r = &h.asking.?;
    r.fill(h.read.?);
    const got = try h.fetch(now) orelse return true;
    const taken: ask.Reading.Taken = switch (got) {
        .answer => |answer| try r.take(gpa, answer),
        .code => |code| {
            settleAsked(h, &.{}, code);
            // Damage met by a read of the engine as a whole is in its own record.
            switch (code) {
                @backingInt(api.ErrorCode.log_damaged) => try h.noteDamage(r.kept.ask.computer() orelse 0, false, r.kept.ask.crossesForks()),
                // It is also what an engine that lost the value of a secret answers: the list says so.
                @backingInt(api.ErrorCode.not_allowed) => switch (r.kept.ask) {
                    .secrets => {},
                    .checkpoints, .hosts, .ssh_info, .record_head, .receipts, .receipt, .diff, .extensions, .extension, .panels, .panel => h.staleKept(.secrets, null),
                },
                else => {},
            }
            endAsking(h);
            return true;
        },
    };
    switch (taken) {
        .more => return true,
        .ended => {
            const value = try r.out.toOwnedSlice();
            if (r.waits) r.kept.again_ms = now.ms + r.kept.backoff.next() else r.kept.backoff = .{};
            settleAsked(h, value, 0);
        },
        .unknown => settleAsked(h, &.{}, @backingInt(Code.protocol_violation)),
    }
    endAsking(h);
    return true;
}

/// Keeps `value`, or why there is none; the answer before stays beside a failure.
fn settleAsked(h: *Host, value: []u8, code: i32) void {
    const kept = h.asking.?.kept;
    h.p.mu.lock();
    defer h.p.mu.unlock();
    kept.code = code;
    if (code == 0) {
        h.p.gpa.free(kept.value);
        kept.value = value;
    }
    h.p.bump(.aux);
}

fn endAsking(h: *Host) void {
    h.asking.?.deinit();
    h.asking = null;
}

/// How often the record of `computer` is read on by itself: null for never. With the lock held.
pub fn pollEvery(h: *const Host, computer: u64) ?i64 {
    const c = h.row(computer) orelse return null;
    const view = &h.p.view;
    const is_stopped = switch (c.state) {
        .stopped => true,
        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
    };
    const is_running = switch (c.state) {
        .running => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
    };
    if (view.host == h.index and view.computer == computer and view.scope == null and !is_stopped) return shown_poll_ms;
    return if (view.poll_fleet and is_running) fleet_poll_ms else null;
}

/// The record to read on next: of the computer shown, then of any.
fn nextRecord(h: *Host, now: Now) ?u64 {
    h.p.mu.lock();
    defer h.p.mu.unlock();
    const shown = if (h.p.view.host == h.index) h.p.view.computer else null;
    var next: ?u64 = null;
    for (h.records.keys(), h.records.values()) |computer, held| {
        const every = h.pollEvery(computer);
        if (!held.is_stale and (every == null or now.ms < held.poll_ms)) continue;
        if (next == null or computer == shown) next = computer;
    }
    const computer = next orelse return null;
    const held = h.records.get(computer).?;
    held.is_stale = false;
    held.poll_ms = now.ms + (h.pollEvery(computer) orelse 0);
    return computer;
}

/// Reads a page of a record.
fn readRecord(h: *Host, now: Now) Failure!bool {
    const gpa = h.p.gpa;
    if (h.reading == null) {
        const computer = nextRecord(h, now) orelse return false;
        const f = &h.records.get(computer).?.feed;
        h.reading = .{ .computer = computer, .r = .after(f, now.ns), .after = f.log.last_seq, .checks_last = f.log.last_seq != null and h.records.get(computer).?.epoch != h.epoch, .epoch = h.epoch };
    }
    const x = &h.reading.?;
    const held = h.records.get(x.computer).?;
    if (x.epoch != h.epoch) {
        x.checks_last = x.after != null;
        x.epoch = h.epoch;
    }
    const last: ?[]const u8 = if (x.checks_last) lastRead(&held.feed, &x.r, x.after.?) else null;
    if (x.checks_last and last == null) startOver(gpa, x, now);
    const from = if (last != null) (if (x.after.? > 1) x.after.? - 1 else null) else x.after;
    write(h.read.?, .record, .query, &.{ .computer = if (x.computer == 0) null else @fromBackingInt(x.computer), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = record_page, .after_seq = from });
    const got = try h.fetch(now) orelse return true;
    const page = switch (got) {
        .code => |code| {
            try recordFailed(h, x.computer, code);
            return true;
        },
        .answer => |answer| h.reply(answer, "record_query"),
    } orelse {
        try recordFailed(h, x.computer, @backingInt(Code.protocol_violation));
        return true;
    };
    var lines = page.lines.slice();
    if (last) |line| {
        const end = if (std.mem.indexOfScalar(u8, lines, '\n')) |at| at else lines.len;
        if (!std.mem.eql(u8, lines[0..end], line)) {
            startOver(gpa, x, now);
            return true;
        }
        x.checks_last = false;
        lines = lines[@min(end + 1, lines.len)..];
    }
    try x.r.take(gpa, lines);
    if (page.next_seq) |next| {
        // The line looked at again may be the only one that fits in a page. Otherwise an empty
        // continuation page makes no progress and would spin forever, starving `buildHistory`.
        const no_line = last == null and (std.mem.count(u8, lines, "\n") == 0 or std.mem.trim(u8, lines, "\n").len == 0);
        if (next <= from orelse 0 or no_line) {
            try recordFailed(h, x.computer, @backingInt(Code.protocol_violation));
            return true;
        }
        x.after = next;
        return true;
    }
    try settleRecord(h, held, x, now);
    return true;
}

/// The record is another one: it is read from its first line, and takes the place of the lines held.
fn startOver(gpa: std.mem.Allocator, x: *RecordReading, now: Now) void {
    x.r.deinit(gpa);
    x.r = .ofAll(now.ns);
    x.after = null;
    x.checks_last = false;
}

/// The line numbered `seq`, the last one taken, as stored; null when it is not held.
fn lastRead(f: *const feeds.Feed, r: *const feeds.Reading, seq: u64) ?[]const u8 {
    for ([_]*const record_log.RecordLog{ &r.log, &f.log }) |log| {
        const i = log.entries.from(.{ .seq = seq });
        const items = log.entries.list.items;
        if (i < items.len and items[i].at.seq == seq and items[i].at.sub == 0) return items[i].raw();
    }
    return null;
}

/// Takes in the record read to its end.
fn settleRecord(h: *Host, held: *Held, x: *RecordReading, now: Now) Failure!void {
    const gpa = h.p.gpa;
    const computer = x.computer;
    {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        const version = held.feed.log_version;
        const lacked = held.feed.log.mayLackLines();
        const is_first = !held.feed.is_read;
        if (x.r.events.items.len > 0 or x.r.is_whole or is_first) h.is_history_stale = true;
        try held.feed.settle(gpa, &x.r);
        held.epoch = x.epoch;
        held.code = 0;
        if (lacked != held.feed.log.mayLackLines()) h.is_history_stale = true;
        if (version != held.feed.log_version or is_first) {
            held.opinions_stale = true;
            h.countLive(held, now);
            // A panel is a fold of the record, its end is another, and a receipt's lines are where it says.
            h.staleKept(.panel, computer);
            h.staleKept(.record_head, computer);
            if (h.p.view.scope != null) h.view_seen = 0;
        }
        // The disk holds the lines the log let go of.
        if (held.feed.log.leftOut()) |out| held.feed.disk.lacks(out.last +| 1);
    }
    x.r.deinit(gpa);
    h.reading = null;
    if (held.probe.awaits_origin) {
        held.probe.awaits_origin = false;
        try h.walkAbove(computer);
    }
}

fn recordFailed(h: *Host, computer: u64, code: i32) Failure!void {
    h.reading.?.r.deinit(h.p.gpa);
    h.reading = null;
    const held = h.records.get(computer).?;
    {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        held.code = code;
        held.probe.awaits_origin = false;
        h.is_history_stale = true;
        h.p.bump(.record);
    }
    switch (code) {
        @backingInt(api.ErrorCode.log_damaged) => try h.noteDamage(computer, true, false),
        else => {},
    }
}

/// Reads the lines a record's log does not hold, as far as the view asks, and how many there are.
fn readDisk(h: *Host, now: Now) Failure!bool {
    const gpa = h.p.gpa;
    const computer = shownComputer(h) orelse return false;
    const held = h.records.get(computer) orelse return false;
    const f = &held.feed;
    {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        // Those asked for while others are read come after them.
        if (h.older_lines > 0 and f.disk.pass == null) {
            f.disk.readOlder(h.older_lines);
            h.older_lines = 0;
        }
    }
    const query = f.disk.ask();
    const is_counted = f.log.leftOut() == null or held.counted_at == f.log.last_seq;
    if (query == null and is_counted) return false;
    const to = h.engine.?;
    if (to.vtable.version(to.ctx) < 10) {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        f.disk.fail(true);
        held.counted_at = f.log.last_seq;
        return true;
    }
    var counting = (presenter.Filter{}).browse(computer, null).?;
    counting.limit = 0;
    write(h.read.?, .record, .browse, if (query) |*of| of else &counting);
    const got = try h.fetch(now) orelse return true;
    const code: i32 = switch (got) {
        .code => |code| code,
        .answer => |answer| code: {
            const page = h.reply(answer, "record_browse") orelse break :code @backingInt(Code.protocol_violation);
            h.p.mu.lock();
            defer h.p.mu.unlock();
            held.total_lines = page.total_lines;
            held.total_reports = page.report_count;
            held.counted_at = f.log.last_seq;
            if (query != null) try f.disk.take(gpa, page.lines.slice(), page.next_before_seq);
            h.p.bump(.record);
            break :code 0;
        },
    };
    if (code == 0) return true;
    {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        held.counted_at = f.log.last_seq;
        const is_unsupported = switch (code) {
            @backingInt(api.ErrorCode.not_supported_in_mvp) => true,
            else => false,
        };
        f.disk.fail(is_unsupported);
        h.p.bump(.record);
    }
    switch (code) {
        @backingInt(api.ErrorCode.log_damaged) => try h.noteDamage(computer, true, false),
        else => {},
    }
    return true;
}

fn shownComputer(h: *Host) ?u64 {
    h.p.mu.lock();
    defer h.p.mu.unlock();
    return if (h.p.view.host == h.index) h.p.view.computer else null;
}

/// The record whose lines' opinions are read, and read again once `opinions_ms` passed: the computer shown's,
/// once it is read. The matcher looks at the lines of computers, so the engine's own has none. With the lock
/// held.
pub fn opinionsHeld(h: *const Host) ?*Held {
    if (h.p.view.host != h.index) return null;
    const computer = h.p.view.computer orelse return null;
    if (computer == 0) return null;
    const held = h.records.get(computer) orelse return null;
    return if (held.feed.is_read) held else null;
}

/// Reads the matcher's opinions of the lines of the computer shown.
fn readOpinions(h: *Host, now: Now) Failure!bool {
    const gpa = h.p.gpa;
    if (h.opinions == null) {
        const held = held: {
            h.p.mu.lock();
            defer h.p.mu.unlock();
            break :held h.opinionsHeld() orelse return false;
        };
        const is_due = held.opinions_stale or (if (held.opinions_ms) |at| at <= now.ms else false);
        if (!is_due) return false;
        held.opinions_stale = false;
        held.opinions_ms = null;
        h.opinions = .{ .computer = held.feed.computer, .r = try .begin(gpa, &held.feed.opinions, .{}) };
    }
    const x = &h.opinions.?;
    const held = h.records.get(x.computer).?;
    const next = x.r.ask() orelse {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        if (try held.feed.opinions.settle(gpa, &x.r)) h.p.bump(.record);
        // The matcher decides on a line after the record holds it.
        if (waitsForOpinion(h, held)) held.opinions_ms = now.ms + held.backoff.next() else held.backoff = .{};
        x.r.deinit(gpa);
        h.opinions = null;
        return true;
    };
    write(h.read.?, .record, .opinions, &.{ .computer = @fromBackingInt(x.computer), .limit = next.limit, .after_line = next.after_line });
    const got = try h.fetch(now) orelse return true;
    switch (got) {
        .answer => |answer| if (h.reply(answer, "record_opinions")) |page| {
            if (x.r.take(gpa, page.lines.slice())) |_| return true else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ProtocolViolation => {},
            }
        },
        .code => {},
    }
    // There are none, or none that read: the record says all it said without them.
    x.r.deinit(gpa);
    h.opinions = null;
    return true;
}

/// Whether the line a view looks at may get an opinion it has not. With the lock held.
fn waitsForOpinion(h: *Host, held: *const Held) bool {
    const seq = h.p.view.selected orelse return false;
    const log = &held.feed.log;
    const i = log.entries.from(.{ .seq = seq });
    if (i == log.entries.list.items.len or log.entries.list.items[i].at.seq != seq) return false;
    var memory: std.heap.ArenaAllocator = .init(h.p.gpa);
    defer memory.deinit();
    const lines = receipts.parseLines(memory.allocator(), log.entries.list.items[i].raw()) catch return false;
    return lines.len == 1 and opinion_log.mayBeAbout(&lines[0]) and held.feed.opinions.about(&lines[0]) == null;
}

/// Reads how far behind the recorder is, which no event says.
fn readStatus(h: *Host, now: Now) Failure!bool {
    if (now.ms < h.status_ms) return false;
    h.status_ms = now.ms + fleet_poll_ms;
    write(h.read.?, .engine, .status, &{});
    const status = switch (try h.fetch(now) orelse return true) {
        .code => |code| {
            switch (code) {
                @backingInt(api.ErrorCode.log_damaged) => try h.noteDamage(0, false, false),
                else => {},
            }
            return true;
        },
        .answer => |answer| h.reply(answer, "engine_status") orelse return true,
    };
    h.p.mu.lock();
    defer h.p.mu.unlock();
    const before = h.status;
    h.status = status.*;
    if (before == null or before.?.recorder_state != h.status.?.recorder_state or before.?.recorder_acked_seq != h.status.?.recorder_acked_seq) h.p.bump(.fleet);
    return true;
}
