//! What a window shows of an engine beside its state and its records: each a read of the engine, asked page
//! by page so that a call goes in between, and kept as the JSON the C interface gives of the same read.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const presenter_engine = @import("presenter_engine.zig");

const api = engine.api;
const json = io.json;

pub const OfComputer = struct { computer: api.ComputerId };

/// One read, by what it is of.
pub const Ask = union(enum) {
    checkpoints: OfComputer,
    /// The hosts a computer may reach, reached and was refused.
    hosts: OfComputer,
    ssh_info: OfComputer,
    record_head: OfComputer,
    receipts: struct { computer: api.ComputerId, since_ns: ?i64 = null, until_ns: ?i64 = null },
    /// From a checkpoint, null for the one before, to another.
    receipt: struct { computer: api.ComputerId, from: ?api.CheckpointId = null, to: api.CheckpointId },
    diff: api.ReceiptBetween,
    secrets,
    extensions,
    /// An extension, and what installing it on a computer changes there when one is named.
    extension: api.ExtensionInspect,
    /// The panels of the Traffic screen.
    panels,
    panel: api.PanelShow,

    pub const Tag = std.meta.Tag(Ask);

    pub fn eql(a: *const Ask, b: *const Ask) bool {
        return std.meta.eql(a.*, b.*);
    }

    /// The computer it is of; null for the engine as a whole.
    pub fn computer(ask: *const Ask) ?u64 {
        const id: ?api.ComputerId = switch (ask.*) {
            .checkpoints, .hosts, .ssh_info, .record_head => |x| x.computer,
            .receipts => |x| x.computer,
            .receipt => |x| x.computer,
            .diff => |x| x.computer,
            .extension => |*x| x.computer,
            .panel => |*x| x.computer,
            .secrets, .extensions, .panels => null,
        };
        return if (id) |c| @backingInt(c) else null;
    }

    /// Whether damage it meets may be in the record of a computer its own was forked from.
    pub fn crossesForks(ask: *const Ask) bool {
        return switch (ask.*) {
            .diff, .receipt => true,
            .checkpoints, .hosts, .ssh_info, .record_head, .receipts, .secrets, .extensions, .extension, .panels, .panel => false,
        };
    }

    /// Writes into `call` the read of its rows after `after`, or of its first.
    fn fill(ask: *const Ask, call: *api.ReadCall, after: ?u64) void {
        const put = presenter_engine.write;
        switch (ask.*) {
            .checkpoints => |x| put(call, .checkpoints, .list, &.{ .computer = x.computer, .after = idOf(api.CheckpointId, after) }),
            .hosts => |x| put(call, .network, .list_hosts, &.{ .computer = x.computer }),
            .ssh_info => |x| put(call, .computers, .ssh_info, &.{ .computer = x.computer }),
            .record_head => |x| put(call, .record, .head, &.{ .computer = x.computer }),
            .receipts => |x| put(call, .receipts, .list, &.{ .computer = x.computer, .since_ns = x.since_ns, .until_ns = x.until_ns, .after = idOf(api.ReceiptId, after) }),
            .receipt => |x| if (x.from) |from| {
                put(call, .receipts, .get, &.{ .between = .{ .computer = x.computer, .from = from, .to = x.to } });
            } else {
                // A receipt has the number of the checkpoint it ends at.
                put(call, .receipts, .get, &.{ .by_id = @fromBackingInt(@backingInt(x.to)) });
            },
            .diff => |x| put(call, .checkpoints, .diff, &.{ .computer = x.computer, .from = x.from, .to = x.to, .after = if (after) |n| @intCast(n) else null }),
            .secrets => put(call, .secrets, .list, &.{ .after = idOf(api.SecretId, after) }),
            .extensions => put(call, .extensions, .list, &{}),
            .extension => |*x| put(call, .extensions, .inspect, x),
            .panels => put(call, .panels, .list, &.{ .where = .traffic }),
            .panel => |*x| put(call, .panels, .show, x),
        }
    }

    fn idOf(comptime Id: type, n: ?u64) ?Id {
        return if (n) |id| @fromBackingInt(id) else null;
    }
};

/// What a read answered last, as a window reads it.
pub const Kept = struct {
    ask: Ask,
    /// A view shows it.
    is_wanted: bool = true,
    /// It is to be read again.
    is_stale: bool = true,
    /// When it is read again as what it lacks was on its way, and how long the next wait is.
    again_ms: ?i64 = null,
    backoff: @import("opinion_log.zig").Backoff = .{},
    /// The answer, as JSON; empty before the first.
    value: []u8 = &.{},
    /// Why the last read gave none: a code of the engine or of `Code`.
    code: i32 = 0,

    pub fn destroy(kept: *Kept, gpa: std.mem.Allocator) void {
        gpa.free(kept.value);
        gpa.destroy(kept);
    }
};

/// One read under way, a page at a time.
pub const Reading = struct {
    kept: *Kept,
    out: std.Io.Writer.Allocating,
    step: enum { gaps, rows } = .rows,
    after: ?u64 = null,
    has_rows: bool = false,
    /// Lines about files are on their way to the record: the answer is another once they came.
    waits: bool = false,

    pub fn begin(gpa: std.mem.Allocator, kept: *Kept) Reading {
        return .{
            .kept = kept,
            .out = .init(gpa),
            .step = switch (kept.ask) {
                .diff => .gaps,
                .checkpoints, .hosts, .ssh_info, .record_head, .receipts, .receipt, .secrets, .extensions, .extension, .panels, .panel => .rows,
            },
        };
    }

    pub fn deinit(r: *Reading) void {
        r.out.deinit();
    }

    pub fn fill(r: *const Reading, call: *api.ReadCall) void {
        r.kept.ask.fill(call, switch (r.step) {
            .gaps => api.diff_gaps,
            .rows => r.after,
        });
    }

    pub const Taken = enum { more, ended, unknown };

    /// Takes the answer to the read `fill` wrote. `unknown`: it is none to that read, or its pages come
    /// to more than `api.answer_size_max`.
    pub fn take(r: *Reading, gpa: std.mem.Allocator, answer: presenter_engine.Answer) error{OutOfMemory}!Taken {
        defer answer.free(gpa);
        return r.takeAnswer(answer) catch return error.OutOfMemory;
    }

    fn takeAnswer(r: *Reading, answer: presenter_engine.Answer) json.Error!Taken {
        switch (r.step) {
            .gaps => return r.takeGaps(answer),
            .rows => {},
        }
        switch (r.kept.ask) {
            .checkpoints => return r.rows(answer, "checkpoints_list"),
            .receipts => return r.rows(answer, "receipts_list"),
            .secrets => return r.rows(answer, "secrets_list"),
            .diff => return r.rows(answer, "checkpoints_diff"),
            .hosts => return r.whole(answer, "network_list_hosts"),
            .ssh_info => return r.whole(answer, "computers_ssh_info"),
            .record_head => return r.whole(answer, "record_head"),
            .receipt => {
                if (answer.as("receipts_get")) |receipt| for (receipt.facts.constSlice()) |*fact| r.noteFact(fact);
                return r.whole(answer, "receipts_get");
            },
            .extensions, .extension, .panels, .panel => {
                const text = switch (answer) {
                    .text => |t| t,
                    .reply => return .unknown,
                };
                try r.out.writer.writeAll(text);
                return .ended;
            },
        }
    }

    /// What the record is missing of a diff comes before its rows.
    fn takeGaps(r: *Reading, answer: presenter_engine.Answer) json.Error!Taken {
        const w = &r.out.writer;
        r.step = .rows;
        try w.print("{{\"v\":{d},", .{json.form_version});
        if (answer.as("receipts_get")) |gaps| {
            try w.writeAll("\"gaps\":[");
            for (gaps.facts.constSlice(), 0..) |*fact, i| {
                if (i > 0) try w.writeByte(',');
                r.noteFact(fact);
                try r.write(api.Fact, fact);
            }
            try w.print("],\"omitted_gaps\":{d},", .{gaps.omitted_facts});
            // An engine from before it was asked answers with rows, and cannot say.
        } else if (answer.as("checkpoints_diff") == null) return .unknown;
        try w.writeAll("\"rows\":[");
        return .more;
    }

    fn whole(r: *Reading, answer: presenter_engine.Answer, comptime name: []const u8) json.Error!Taken {
        const of = answer.as(name) orelse return .unknown;
        var jw: json.Stringify = .{ .writer = &r.out.writer };
        try json.writeVersioned(&jw, @TypeOf(of.*), of);
        return .ended;
    }

    fn rows(r: *Reading, answer: presenter_engine.Answer, comptime name: []const u8) json.Error!Taken {
        const page = answer.as(name) orelse return .unknown;
        if (r.out.written().len == 0) try r.out.writer.print("{{\"v\":{d},\"rows\":[", .{json.form_version});
        for (page.rows.constSlice()) |*row| {
            if (r.has_rows) try r.out.writer.writeByte(',');
            r.has_rows = true;
            try r.write(@TypeOf(row.*), row);
        }
        if (page.next == null) try r.out.writer.writeAll("]}");
        if (r.out.written().len > api.answer_size_max) return .unknown;
        const next = page.next orelse return .ended;
        const position: u64 = switch (@typeInfo(@TypeOf(next))) {
            .@"enum" => @backingInt(next),
            else => next,
        };
        // A page that does not move past the one before would be asked for again for ever.
        if (r.after) |before| if (position <= before) return .unknown;
        r.after = position;
        return .more;
    }

    fn write(r: *Reading, comptime T: type, v: *const T) json.Error!void {
        var jw: json.Stringify = .{ .writer = &r.out.writer };
        return json.write(&jw, T, v);
    }

    fn noteFact(r: *Reading, fact: *const api.Fact) void {
        switch (fact.kind) {
            .gap => if (std.mem.indexOf(u8, fact.text.slice(), "\"cause\":\"not_yet_recorded\"") != null) {
                r.waits = true;
            },
            .model_call, .tool_call, .file_change, .host_reached => {},
        }
    }
};
