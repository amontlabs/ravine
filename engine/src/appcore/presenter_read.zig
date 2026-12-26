//! What a presenter answers a window that reads it: JSON written into the window's own buffer, of the rows
//! it shows and no more. Each answer is of one moment.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const receipts = @import("receipts");
const ask = @import("presenter_ask.zig");
const disk_browser = @import("disk_browser.zig");
const feed = @import("feed.zig");
const grain = @import("grain.zig");
const history = @import("history.zig");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");
const record_log = @import("record_log.zig");
const record_rows = @import("record_rows.zig");
const wire = @import("wire.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const json = io.json;
const Code = presenter_engine.Code;
const Entry = record_log.Entry;
const Host = presenter_host.Host;
const Held = presenter_host.Held;
const Presenter = presenter.Presenter;

const OfComputer = struct { host: u32 = 0, computer: api.ComputerId };
/// Computer 0 is the engine's own record.
const OfRecord = struct { host: u32 = 0, computer: u64 };
const OfHost = struct { host: u32 = 0 };

pub const Query = union(enum) {
    fleet,
    /// The whole state, as `ravine_engine_snapshot` gives it.
    projection: OfHost,
    actions: OfHost,
    /// The lines of a record, or of a receipt of it when `to` names one, newest first: `count` of them after
    /// the `first` ones.
    record_rows: struct { host: u32 = 0, computer: u64, from: u64 = 0, to: u64 = 0, first: u32 = 0, count: u32, filter: presenter.Filter = .{} },
    record_inspector: struct { host: u32 = 0, computer: u64, seq: u64, sub: u64 = 0 },
    /// What the lines held say of the computer's files since its disk was last at a checkpoint.
    since_checkpoint: OfRecord,
    /// When the last gaps of a record were (`grain.Grain.gap_times`).
    grain_gaps: OfRecord,
    history_rows: struct { host: u32 = 0, first: u32 = 0, count: u32, computers: []const u64 = &.{}, categories: []const history.Category = &.{}, search: []const u8 = "" },
    diff: struct { host: u32 = 0, computer: api.ComputerId, from: api.CheckpointId, to: api.CheckpointId },
    network: OfComputer,
    traffic: OfHost,
    aux: struct { host: u32 = 0, ask: ask.Ask },
    /// A job, whose result is handed out once: it is forgotten with the answer that holds it.
    job_result: struct { id: u64 },
};

const Error = error{ Damaged, OutOfMemory, UnknownComputer, UnknownReceipt };
const Failure = Error || json.Error;

pub fn answer(p: *Presenter, text: []const u8, out: []u8, len: *usize) Error!i32 {
    // A window asks as often as it draws: what it asks fits on the stack.
    var buf: [8 * 1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&buf, p.gpa);
    var memory: std.heap.ArenaAllocator = .init(first.allocator());
    defer memory.deinit();
    const arena = memory.allocator();
    const query = try wire.parse(Query, arena, text);

    p.mu.lock();
    defer p.mu.unlock();
    var fixed: std.Io.Writer = .fixed(out);
    if (write(p, arena, &fixed, query)) |code| {
        len.* = fixed.end;
        switch (query.*) {
            .job_result => |q| if (code == 0) forget(p, q.id),
            .fleet, .projection, .actions, .record_rows, .record_inspector, .since_checkpoint, .grain_gaps, .history_rows, .diff, .network, .traffic, .aux => {},
        }
        return code;
    } else |err| switch (err) {
        error.WriteFailed => {},
        error.Damaged, error.OutOfMemory, error.UnknownComputer, error.UnknownReceipt => |e| return e,
    }
    // What was written of it may hold a key.
    switch (query.*) {
        .job_result => std.crypto.secureZero(u8, out),
        .fleet, .projection, .actions, .record_rows, .record_inspector, .since_checkpoint, .grain_gaps, .history_rows, .diff, .network, .traffic, .aux => {},
    }
    var counting: std.Io.Writer.Discarding = .init(&.{});
    _ = write(p, arena, &counting.writer, query) catch |err| switch (err) {
        // It writes nowhere.
        error.WriteFailed => return error.OutOfMemory,
        error.Damaged, error.OutOfMemory, error.UnknownComputer, error.UnknownReceipt => |e| return e,
    };
    len.* = @intCast(counting.fullCount());
    return @backingInt(Code.buffer_too_small);
}

fn write(p: *Presenter, arena: std.mem.Allocator, w: *std.Io.Writer, query: *const Query) Failure!i32 {
    var jw: json.Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
    switch (query.*) {
        .fleet => try fleet(p, &jw),
        .projection => |q| {
            const shown = (try hostOf(p, q.host)).state() orelse return @backingInt(api.ErrorCode.engine_unreachable);
            try json.writeVersioned(&jw, engine.core.projection.Projection, shown);
        },
        .actions => |q| try actionsOf(p, &jw, try hostOf(p, q.host)),
        .record_rows => |*q| try recordRows(p, arena, &jw, q),
        .record_inspector => |q| try inspector(arena, &jw, try heldOf(p, q.host, q.computer), .{ .seq = q.seq, .sub = q.sub }),
        .since_checkpoint => |q| {
            const h = try hostOf(p, q.host);
            if (q.computer == 0) return error.UnknownComputer;
            try sinceCheckpoint(arena, &jw, h, try heldOf(p, q.host, q.computer));
        },
        .grain_gaps => |q| {
            const held = try heldOf(p, q.host, q.computer);
            try begin(&jw);
            try field(&jw, "gap_times", held.feed.grain.gap_times.items);
            try jw.endObject();
        },
        .history_rows => |*q| try historyRows(&jw, try hostOf(p, q.host), q),
        .diff => |q| try kept(&jw, try hostOf(p, q.host), &.{ .diff = .{ .computer = q.computer, .from = q.from, .to = q.to } }),
        .network => |q| try kept(&jw, try hostOf(p, q.host), &.{ .hosts = .{ .computer = q.computer } }),
        .traffic => |q| try kept(&jw, try hostOf(p, q.host), &.panels),
        .aux => |*q| try kept(&jw, try hostOf(p, q.host), &q.ask),
        .job_result => |q| for (p.jobs.items) |job| {
            if (job.id == q.id) break try jobResult(&jw, job);
        } else return error.Damaged,
    }
    return 0;
}

fn hostOf(p: *const Presenter, index: u32) error{Damaged}!*Host {
    return if (index < p.hosts.items.len) p.hosts.items[index] else error.Damaged;
}

fn heldOf(p: *const Presenter, host: u32, computer: u64) Error!*Held {
    return (try hostOf(p, host)).records.get(computer) orelse error.UnknownComputer;
}

fn begin(jw: *json.Stringify) json.Error!void {
    try jw.beginObject();
    try field(jw, "v", json.form_version);
}

fn field(jw: *json.Stringify, name: []const u8, value: anytype) json.Error!void {
    try jw.objectField(name);
    try jw.write(value);
}

fn textField(jw: *json.Stringify, name: []const u8, text: []const u8) json.Error!void {
    try jw.objectField(name);
    try json.writeString(jw, text, null);
}

/// A value that is JSON already.
fn rawField(jw: *json.Stringify, name: []const u8, text: []const u8) json.Error!void {
    try jw.objectField(name);
    try jw.beginWriteRaw();
    try jw.writer.writeAll(text);
    jw.endWriteRaw();
}

fn fleet(p: *const Presenter, jw: *json.Stringify) json.Error!void {
    try begin(jw);
    try jw.objectField("hosts");
    try jw.beginArray();
    for (p.hosts.items) |h| {
        try jw.beginObject();
        try field(jw, "index", h.index);
        if (h.config.name) |name| try textField(jw, "name", name);
        try field(jw, "is_followed", h.engine != null and !h.is_stopping);
        try field(jw, "phase", h.phase);
        try field(jw, "reason", h.reason);
        try field(jw, "code", h.code);
        if (h.status) |s| {
            try field(jw, "engine_version", s.version);
            try field(jw, "recorder_state", s.recorder_state);
            try field(jw, "recorder_lag", raw(s.event_seq) -| raw(s.recorder_acked_seq));
        }
        if (h.records.get(0)) |held| try check(jw, held);
        if (h.state()) |shown| {
            try jw.objectField("history");
            try json.writeHistory(jw, shown.history);
            try field(jw, "secrets", shown.secrets.len);
            try jw.objectField("computers");
            try jw.beginArray();
            for (shown.computers.constSlice()) |*c| try computerRow(jw, h, c);
            try jw.endArray();
            try jw.objectField("held_asks");
            try jw.beginArray();
            for (shown.ask_lines.constSlice()) |*ask_line| switch (ask_line.status) {
                .held => try json.write(jw, api.AskLineRow, ask_line),
                .answered, .not_answered => {},
            };
            try jw.endArray();
        }
        try jw.endObject();
    }
    try jw.endArray();
    if (p.image.len > 0) try rawField(jw, "image", p.image);
    try jw.endObject();
}

fn computerRow(jw: *json.Stringify, h: *const Host, c: *const api.ComputerRow) json.Error!void {
    const id = raw(c.id);
    var links: usize = 0;
    for (h.shown.?.links.constSlice()) |*link| links += @intFromBool(link.computer == c.id);
    var asks: usize = 0;
    for (h.shown.?.ask_lines.constSlice()) |*ask_line| {
        const is_held = switch (ask_line.status) {
            .held => true,
            .answered, .not_answered => false,
        };
        asks += @intFromBool(ask_line.computer == c.id and is_held);
    }
    try jw.beginObject();
    try field(jw, "id", id);
    try textField(jw, "name", c.name.slice());
    try field(jw, "state", c.state);
    try field(jw, "network_mode", c.network_mode);
    if (c.pause_cause) |cause| try field(jw, "pause_cause", cause);
    try field(jw, "waiting_links", links);
    try field(jw, "waiting_asks", asks);
    try field(jw, "ask_revision", c.ask_revision);
    if (h.records.get(id)) |held| {
        try field(jw, "refused", held.counts.of_kind[@backingInt(grain.Kind.denied)]);
        try field(jw, "has_gap", held.counts.has_gap);
        try field(jw, "record_code", held.code);
        try check(jw, held);
    }
    if (h.damagedAbove(id)) |above| try field(jw, "damaged_above", above);
    try jw.endObject();
}

/// What the last check of a record found, when it did not find it whole.
fn check(jw: *json.Stringify, held: *const Held) json.Error!void {
    if (held.feed.check) |*c| try field(jw, "check", c.*);
}

fn actionsOf(p: *const Presenter, jw: *json.Stringify, h: *const Host) json.Error!void {
    try begin(jw);
    try field(jw, "under_way", h.actions.under_way.items);
    try field(jw, "ended", h.actions.ended.items);
    try jw.objectField("sequences");
    try jw.beginArray();
    for (h.actions.sequences.items) |*s| try jw.write(.{ .id = s.id, .steps = s.steps, .at = s.at, .action = s.action, .state = s.state, .code = s.code });
    try jw.endArray();
    try jw.objectField("imports");
    try jw.beginArray();
    for (h.imports.items) |*i| {
        try jw.beginObject();
        try field(jw, "computer", i.computer);
        try field(jw, "op", i.op);
        try field(jw, "state", i.state);
        if (i.ended) |e| {
            try jw.objectField("event");
            try json.write(jw, api.FilesImported, e);
            try field(jw, "ignored_folder_copied", i.notes.ignored);
            try textField(jw, "why", i.notes.words);
        }
        try jw.endObject();
    }
    try jw.endArray();
    try field(jw, "failed", h.failed.items);
    try jw.objectField("jobs");
    try jw.beginArray();
    for (p.jobs.items) |job| if (job.host == null or job.host == h.index) {
        try jw.beginObject();
        try jobFields(jw, job);
        try jw.endObject();
    };
    try jw.endArray();
    try jw.endObject();
}

fn jobFields(jw: *json.Stringify, job: *const presenter.Job) json.Error!void {
    try field(jw, "id", job.id);
    if (job.host) |host| try field(jw, "host", host);
    try field(jw, "what", @tagName(job.what));
    try field(jw, "state", job.state);
    try field(jw, "code", job.code);
    if (job.progress) |*x| {
        try textField(jw, "progress", x.phase.slice());
        try field(jw, "sent", x.sent);
        try field(jw, "total", x.total);
    }
}

fn jobResult(jw: *json.Stringify, job: *const presenter.Job) json.Error!void {
    try begin(jw);
    try jobFields(jw, job);
    switch (job.state) {
        .ended => if (job.result.len > 0) try (if (job.is_text) textField(jw, "result", job.result) else rawField(jw, "result", job.result)),
        .queued, .under_way => {},
    }
    try jw.endObject();
}

/// Forgets the job `id`, when it ended.
fn forget(p: *Presenter, id: u64) void {
    for (p.jobs.items, 0..) |job, i| if (job.id == id) {
        switch (job.state) {
            .ended => {},
            .queued, .under_way => return,
        }
        _ = p.jobs.orderedRemove(i);
        job.destroy(p.gpa);
        p.bump(.jobs);
        return;
    };
}

fn kept(jw: *json.Stringify, h: *const Host, of: *const ask.Ask) json.Error!void {
    const found = for (h.kept.items) |x| {
        if (x.ask.eql(of)) break x;
    } else null;
    try begin(jw);
    try field(jw, "is_shown", found != null and found.?.is_wanted);
    if (found) |x| {
        try field(jw, "code", x.code);
        if (x.value.len > 0) try rawField(jw, "value", x.value);
    }
    try jw.endObject();
}

/// Whether a window that lists what `f` says lists `e`.
fn lists(f: *const presenter.Filter, e: *const Entry) bool {
    if (e.line) |*l| {
        if (l.row.moment != null) return false;
        if (f.kinds) |kinds| if (kinds >> @backingInt(l.row.query) & 1 == 0) return false;
        const is_report = switch (l.row.query) {
            .report => true,
            .model_call, .tool_call, .file_change, .host_reached, .gap, .control => false,
        };
        const matches_is = switch (f.is) {
            .all => true,
            .fact => !is_report,
            .report => is_report,
        };
        if (!matches_is) return false;
        if (f.since_ns) |since| if (l.row.time_ns < since) return false;
        if (f.until_ns) |until| if (l.row.time_ns >= until) return false;
    } else {
        const is_all = switch (f.is) {
            .all => true,
            .fact, .report => false,
        };
        if (f.kinds != null or !is_all) return false;
    }
    return f.search.len == 0 or std.ascii.findIgnoreCase(e.raw(), f.search) != null or json.holdsText(e.raw(), f.search);
}

const nothing_read: disk_browser.Browser = .{};

/// What was read of the disk for the list `q` asks for, of the lines within `bounds` when it is a receipt's:
/// nothing, when what was read is for another list, whose lines leave out some of this one's.
fn diskFor(f: *const feed.Feed, q: *const @FieldType(Query, "record_rows"), bounds: ?[2]u64) *const disk_browser.Browser {
    const scope = if (f.disk.scope) |*of| of else return &nothing_read;
    const asked = q.filter.browse(q.computer, bounds) orelse return &nothing_read;
    return if (std.meta.eql(scope.*, asked)) &f.disk else &nothing_read;
}

/// The rows of a window onto a list, as they are met: the lines before it, and one after it.
const Window = struct {
    arena: std.mem.Allocator,
    jw: *json.Stringify,
    first: usize,
    count: usize,
    met: usize = 0,

    /// Takes the next line. Whether it takes more.
    fn take(window: *Window, e: *const Entry, of: ?u64) Failure!bool {
        defer window.met += 1;
        if (window.met < window.first) return true;
        if (window.met >= window.first +| window.count) return false;
        try window.jw.beginObject();
        if (of) |id| try field(window.jw, "computer", id);
        try line(window.arena, window.jw, e);
        try window.jw.endObject();
        return true;
    }
};

/// A line: its row, or why it cannot be read and its start as it can be shown and read aloud.
fn line(arena: std.mem.Allocator, jw: *json.Stringify, e: *const Entry) Failure!void {
    try field(jw, "seq", e.at.seq);
    try field(jw, "sub", e.at.sub);
    if (e.line) |*l| try field(jw, "row", l.row) else if (try record_rows.unreadOf(arena, e.raw())) |none| {
        try field(jw, "unreadable", none.unreadable);
        if (none.v) |v| try field(jw, "v", v);
        try field(jw, "text", none.text);
        try field(jw, "text_more", none.text_more);
        try field(jw, "spoken", none.spoken);
        try field(jw, "spoken_more", none.spoken_more);
    }
    try textField(jw, "raw", e.raw());
}

fn lines(arena: std.mem.Allocator, jw: *json.Stringify, name: []const u8, entries: []const *const Entry) Failure!void {
    try jw.objectField(name);
    try jw.beginArray();
    for (entries) |e| {
        try jw.beginObject();
        try line(arena, jw, e);
        try jw.endObject();
    }
    try jw.endArray();
}

/// The checkpoint `computer` was forked at, by its row or by its record; null when neither says one.
fn forkedAt(h: *const Host, computer: u64) ?u64 {
    if (h.row(computer)) |c| if (c.parent_checkpoint) |id| return raw(id);
    const held = h.records.get(computer) orelse return null;
    return switch (held.feed.log.origin() orelse return null) {
        .fork => |f| f.checkpoint,
        .set_up => null,
    };
}

/// The name of `computer`, in the state or in its record for one gone before it was followed.
fn writeName(jw: *json.Stringify, h: *const Host, computer: u64) json.Error!void {
    if (h.names.get(computer)) |name| return json.writeString(jw, name, null);
    if (h.records.get(computer)) |held| {
        var events = std.mem.reverseIterator(held.feed.events.items);
        while (events.nextPtr()) |item| switch (item.event) {
            .computer_added => |*added| if (added.computer == computer) return json.writeString(jw, added.name, null),
            else => {},
        };
    }
    // As History calls one.
    try jw.print("\"computer #{d}\"", .{computer});
}

/// How the receipt whose lines are listed is cut from those held, or why it is not.
fn receiptWay(jw: *json.Stringify, h: *const Host, way: *const presenter.Way) json.Error!void {
    try field(jw, "receipt_status", std.meta.activeTag(way.*));
    switch (way.*) {
        .needs_record => |computer| try field(jw, "needs_computer", computer),
        .cut, .unknown, .not_on_the_way => {},
    }
    try jw.objectField("segments");
    try jw.beginArray();
    switch (way.*) {
        .cut => |cuts| for (cuts) |*cut| {
            const of = &cut.segment;
            try jw.beginObject();
            try field(jw, "computer", of.computer);
            try jw.objectField("name");
            try writeName(jw, h, of.computer);
            try field(jw, "after", of.after);
            try field(jw, "through", of.through);
            try field(jw, "is_cut", cut.log.isCut(of.after, of.through));
            try field(jw, "forked_at", forkedAt(h, of.computer));
            try jw.endObject();
        },
        .needs_record, .unknown, .not_on_the_way => {},
    }
    try jw.endArray();
}

fn sinceCheckpoint(arena: std.mem.Allocator, jw: *json.Stringify, h: *const Host, held: *const Held) Failure!void {
    const files = held.feed.log.files(arena, forkedAt(h, held.feed.computer)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // As of a receipt that lines which do not read are to say.
        error.Damaged => return error.UnknownReceipt,
    };
    try begin(jw);
    try field(jw, "checkpoint", files.checkpoint);
    try lines(arena, jw, "file_changes", files.changes);
    try lines(arena, jw, "file_gaps", files.gaps);
    try field(jw, "file_gap_count", files.gap_count);
    try field(jw, "unreadable_count", files.unreadable_count);
    try field(jw, "is_cut", files.is_cut);
    try field(jw, "other_counts", files.other_counts);
    try jw.endObject();
}

fn recordRows(p: *const Presenter, arena: std.mem.Allocator, jw: *json.Stringify, q: *const @FieldType(Query, "record_rows")) Failure!void {
    if (q.filter.search.len > api.RecordSearchText.capacity) return error.Damaged;
    const held = try heldOf(p, q.host, q.computer);
    const f = &held.feed;
    // A receipt ends at a checkpoint.
    if (q.to == 0 and q.from != 0) return error.UnknownReceipt;
    const way: ?presenter.Way = if (q.to == 0) null else p.wayOf(arena, &.{ .host = q.host, .computer = q.computer, .from = q.from, .to = q.to, .places_disk = true }) catch |err| switch (err) {
        error.OutOfMemory, error.UnknownComputer => |e| return e,
    };
    try begin(jw);
    try jw.objectField("rows");
    try jw.beginArray();
    var window: Window = .{ .arena = arena, .jw = jw, .first = q.first, .count = q.count };
    const disk = if (way == null) whole: {
        const disk = diskFor(f, q, null);
        var newest: disk_browser.Newest = .{ .log = f.log.entries.list.items, .extra = disk.extra.list.items };
        while (newest.next()) |e| {
            if (lists(&q.filter, e) and !try window.take(e, null)) break;
        }
        break :whole disk;
    } else receipt: {
        const cuts = switch (way.?) {
            .cut => |c| c,
            .needs_record, .unknown, .not_on_the_way => &.{},
        };
        const disk = if (record_log.boundsOf(cuts, q.computer)) |bounds| diskFor(f, q, bounds) else &nothing_read;
        var i = cuts.len;
        outer: while (i > 0) {
            i -= 1;
            const cut = &cuts[i];
            const extra = if (cut.segment.computer == q.computer) disk.extra.list.items else &.{};
            var newest: disk_browser.Newest = .{ .log = cut.log.entries.list.items, .extra = extra, .of = cut };
            while (newest.next()) |e| {
                if (lists(&q.filter, e) and !try window.take(e, cut.segment.computer)) break :outer;
            }
        }
        break :receipt disk;
    };
    try jw.endArray();
    try field(jw, "has_more", window.met > window.first +| window.count);
    try field(jw, "is_read", f.is_read);
    try field(jw, "code", held.code);
    try field(jw, "held", f.log.entries.list.items.len + disk.extra.list.items.len);
    try field(jw, "may_lack_lines", f.log.mayLackLines());
    try field(jw, "total_lines", held.total_lines);
    try field(jw, "total_reports", held.total_reports);
    try jw.objectField("disk");
    try jw.write(.{
        .is_reading = disk.pass != null,
        .has_older = disk.mayReadMore(),
        .reached_start = disk.reached_start,
        .searched_all = disk.searched_all,
        .is_full = disk.is_full,
        .is_unavailable = disk.is_unavailable,
    });
    if (way) |*of| try receiptWay(jw, try hostOf(p, q.host), of);
    try jw.endObject();
}

/// One line, and what the matcher says of it.
fn inspector(arena: std.mem.Allocator, jw: *json.Stringify, held: *const Held, at: record_log.Position) Failure!void {
    const f = &held.feed;
    const e = for ([_]*const record_log.Entries{ &f.log.entries, &f.disk.extra }) |entries| {
        const i = entries.from(at);
        if (i < entries.list.items.len) switch (entries.list.items[i].at.order(at)) {
            .eq => break &entries.list.items[i],
            .lt, .gt => {},
        };
    } else return error.UnknownReceipt;
    try begin(jw);
    try line(arena, jw, e);
    if (e.line != null) {
        const read = try receipts.parseLines(arena, e.raw());
        if (read.len == 1) if (f.opinions.about(&read[0])) |verdict| {
            try jw.objectField("opinion");
            try jw.write(verdict);
        };
    }
    try jw.endObject();
}

fn historyRows(jw: *json.Stringify, h: *const Host, q: *const @FieldType(Query, "history_rows")) json.Error!void {
    try begin(jw);
    try jw.objectField("rows");
    try jw.beginArray();
    var met: usize = 0;
    for (h.history.rows) |*row| {
        if (q.computers.len > 0) if (std.mem.indexOfScalar(u64, q.computers, row.computer orelse 0) == null) continue;
        if (q.categories.len > 0 and std.mem.indexOfScalar(history.Category, q.categories, row.category) == null) continue;
        if (q.search.len > 0 and std.ascii.findIgnoreCase(row.title, q.search) == null) continue;
        defer met += 1;
        if (met < q.first) continue;
        if (met >= q.first +| q.count) break;
        try jw.beginWriteRaw();
        try jw.writer.writeAll(row.text);
        jw.endWriteRaw();
    }
    try jw.endArray();
    try field(jw, "has_more", met > q.first +| q.count);
    try field(jw, "is_partial", h.history.is_partial);
    try rawField(jw, "computer_names", h.history.names);
    try jw.endObject();
}
