//! Reads one side of a call twice, in lockstep: with the hand-written decoder (`decoders.Body`)
//! and with the reading map of its format (`body.zig`), fed the same bytes cut the same way, and
//! says whether the two readings differ by one byte. What the tests and the fuzz targets compare
//! the maps with; nothing here ships in a reading of traffic.
//!
//! A reading is written as one log: every fact as `facts.asText` writes it, each piece of a call's
//! input and each end of a call as they come, and every line of the program's account. Two logs
//! the same, byte for byte, are the same facts in the same order, the same input of every call,
//! and the same account. Beside the log, the verdict on a request (`RequestRead` or why it could
//! not be read) and what was read of a reply (`ReplyRead`) must be the same too.

const std = @import("std");
const decoders = @import("../decoders.zig");
const facts = @import("../facts.zig");
const body = @import("body.zig");
const providers = @import("providers.zig");

/// A reading's log.
pub const Log = struct {
    out: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    failed: bool = false,
    /// A fault planted on purpose: the fact of this number is dropped.
    drop: ?usize = null,
    told: usize = 0,

    pub fn deinit(l: *Log) void {
        l.out.deinit(l.gpa);
    }

    pub fn fact(l: *Log, f: facts.Fact) void {
        l.told += 1;
        if (l.drop) |d| {
            if (d + 1 == l.told) return;
        }
        l.writeFact(f) catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    pub fn account(l: *Log, a: facts.Account) void {
        var buf: [2048]u8 = undefined;
        l.out.appendSlice(l.gpa, "program.") catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
        l.line(facts.accountText(&buf, a)) catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    fn line(l: *Log, text: []const u8) error{OutOfMemory}!void {
        try l.out.appendSlice(l.gpa, text);
        try l.out.append(l.gpa, '\n');
    }

    fn writeFact(l: *Log, f: facts.Fact) error{OutOfMemory}!void {
        var buf: [2048]u8 = undefined;
        switch (f) {
            .tool_input => |v| {
                try l.out.print(l.gpa, "tool_input {d} {d}:", .{ v.index, v.bytes.len });
                try l.line(v.bytes);
            },
            .tool_call_end => |i| try l.out.print(l.gpa, "tool_call_end {d}\n", .{i}),
            else => if (facts.asText(&buf, f)) |text| try l.line(text),
        }
    }
};

/// What is read: a body in the framing given, or WebSocket messages, each ended by the caller but
/// a last one whose end never came.
pub const Input = union(enum) {
    body: []const u8,
    messages: struct { docs: []const []const u8, unended: ?[]const u8 = null },
};

/// How the bytes are cut: whole, in pieces of one size, or in pieces of random sizes.
pub const Cuts = union(enum) {
    whole,
    size: usize,
    random: u64,
};

pub const Differs = error{
    /// The facts, the input of a call or the account differ.
    LogDiffers,
    /// What was read of a reply differs.
    ReplyDiffers,
    /// The verdict on a request differs.
    RequestDiffers,
    /// The map refused a framing or a side the decoder reads.
    MapRefused,
};

/// Where a planted fault goes, for the tests that show a difference is caught.
pub const Fault = struct {
    /// The map's reading drops the fact of this number.
    drop_fact: ?usize = null,
    /// The map's reply says one document more was not read.
    reply_unread: bool = false,
    /// The map's request says one tool more is of a kind Ravine does not know.
    request_unknown: bool = false,
};

const Cutter = struct {
    cuts: Cuts,
    prng: std.Random.DefaultPrng,

    fn init(cuts: Cuts) Cutter {
        return .{ .cuts = cuts, .prng = std.Random.DefaultPrng.init(switch (cuts) {
            .random => |seed| seed,
            .whole, .size => 0,
        }) };
    }

    fn next(c: *Cutter, left: usize) usize {
        return switch (c.cuts) {
            .whole => left,
            .size => |n| @min(left, @max(n, 1)),
            .random => blk: {
                const r = c.prng.random();
                if (r.uintLessThan(u8, 16) == 0) break :blk left;
                break :blk @min(left, 1 + r.uintLessThan(usize, 11));
            },
        };
    }
};

fn feed(b: anytype, bytes: []const u8, cutter: *Cutter) void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = cutter.next(bytes.len - at);
        b.plain(bytes[at..][0..n]);
        at += n;
    }
}

fn readInto(b: anytype, input: Input, cuts: Cuts) void {
    var cutter = Cutter.init(cuts);
    switch (input) {
        .body => |bytes| feed(b, bytes, &cutter),
        .messages => |m| {
            for (m.docs) |doc| {
                feed(b, doc, &cutter);
                b.endDocument();
            }
            if (m.unended) |doc| feed(b, doc, &cutter);
        },
    }
    b.finish();
}

const Oracle = decoders.Body(Log);
const Mapped = body.Body(Log);

/// Reads `input` with both and fails with how they differ. `framing` is the body's, or
/// `.messages` for messages.
pub fn run(gpa: std.mem.Allocator, set: *const providers.Set, format: facts.Format, side: facts.Side, framing: decoders.Framing, input: Input, cuts: Cuts, fault: Fault) (Differs || error{OutOfMemory})!void {
    var a_log: Log = .{ .gpa = gpa };
    defer a_log.deinit();
    var b_log: Log = .{ .gpa = gpa, .drop = fault.drop_fact };
    defer b_log.deinit();
    const a = try gpa.create(Oracle);
    defer gpa.destroy(a);
    const b = try gpa.create(Mapped);
    defer gpa.destroy(b);
    a.init(format, side, framing, &a_log);
    b.init(set.of(format), side, .of(framing), &b_log) catch |err| switch (err) {
        error.SideNotRead, error.FramingNotDeclared, error.Unverified, error.RawNotRead => return error.MapRefused,
    };
    readInto(a, input, cuts);
    readInto(b, input, cuts);
    if (a_log.failed or b_log.failed) return error.OutOfMemory;
    if (!std.mem.eql(u8, a_log.out.items, b_log.out.items)) return error.LogDiffers;
    var b_reply = b.reply();
    if (fault.reply_unread) b_reply.unread += 1;
    if (!sameReply(a.reply(), b_reply)) return error.ReplyDiffers;
    const ra = a.request();
    var rb = b.request();
    if (fault.request_unknown) {
        if (rb) |*read| {
            read.tools.unknown += 1;
        } else |err| switch (err) {
            // A request the map refused has no tools to count one more of.
            error.NotJson, error.TooDeep, error.NumberTooLong, error.CutShort, error.NoDocument, error.Malformed, error.TooLong => {},
        }
    }
    if (ra) |x| {
        const y = rb catch return error.RequestDiffers;
        if (!sameRequest(x, y)) return error.RequestDiffers;
    } else |ex| {
        if (rb) |_| return error.RequestDiffers else |ey| if (ex != ey) return error.RequestDiffers;
    }
}

fn sameReply(x: decoders.ReplyRead, y: decoders.ReplyRead) bool {
    return x.documents == y.documents and x.unread == y.unread and x.lone_halves == y.lone_halves;
}

fn sameRequest(x: decoders.RequestRead, y: decoders.RequestRead) bool {
    return x.documents == y.documents and x.lone_halves == y.lone_halves and x.tools.program == y.tools.program and
        x.tools.provider == y.tools.provider and x.tools.unknown == y.tools.unknown and
        x.toolsPastBoundary() == y.toolsPastBoundary();
}

/// Every way of cutting the bytes the lockstep tests use: whole, in pieces of 1, 3 and 7 bytes,
/// and in random pieces.
pub fn allCuts(seed: u64) [5]Cuts {
    return .{ .whole, .{ .size = 1 }, .{ .size = 3 }, .{ .size = 7 }, .{ .random = seed } };
}

/// The same as `run`, and on a difference the two logs, for a test to show.
pub fn explain(gpa: std.mem.Allocator, set: *const providers.Set, format: facts.Format, side: facts.Side, framing: decoders.Framing, input: Input, cuts: Cuts, out_a: *std.ArrayList(u8), out_b: *std.ArrayList(u8)) error{ OutOfMemory, MapRefused }!void {
    var a_log: Log = .{ .gpa = gpa };
    defer a_log.deinit();
    var b_log: Log = .{ .gpa = gpa };
    defer b_log.deinit();
    const a = try gpa.create(Oracle);
    defer gpa.destroy(a);
    const b = try gpa.create(Mapped);
    defer gpa.destroy(b);
    a.init(format, side, framing, &a_log);
    b.init(set.of(format), side, .of(framing), &b_log) catch |err| switch (err) {
        error.SideNotRead, error.FramingNotDeclared, error.Unverified, error.RawNotRead => return error.MapRefused,
    };
    readInto(a, input, cuts);
    readInto(b, input, cuts);
    try out_a.appendSlice(gpa, a_log.out.items);
    try out_b.appendSlice(gpa, b_log.out.items);
}

/// How many facts the hand-written decoder gives for `input`: a fault that drops one of them can
/// be caught only when there is one.
pub fn factsOf(gpa: std.mem.Allocator, format: facts.Format, side: facts.Side, framing: decoders.Framing, input: Input, cuts: Cuts) error{OutOfMemory}!usize {
    var reading: Log = .{ .gpa = gpa };
    defer reading.deinit();
    const a = try gpa.create(Oracle);
    defer gpa.destroy(a);
    a.init(format, side, framing, &reading);
    readInto(a, input, cuts);
    if (reading.failed) return error.OutOfMemory;
    return reading.told;
}
