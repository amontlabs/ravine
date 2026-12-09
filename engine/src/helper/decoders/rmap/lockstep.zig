//! Reads one side of a call twice with reading maps, in lockstep, and says whether the two
//! readings differ by one byte: the same map in two ways of cutting the bytes, or two maps, such
//! as a shipped map and the same map changed on purpose. What the tests and the fuzz targets
//! compare readings with; nothing here ships in a reading of traffic.
//!
//! A reading is written as one log: every fact as `facts.asText` writes it, the input of a call
//! joined while its pieces come one after another, each end of a call, and every line of the
//! program's account. Two logs the same, byte for byte, are the same facts in the same order, the
//! same input of every call, and the same account, however the bytes were cut. Beside the log,
//! the verdict on a request (`RequestRead` or why it could not be read) and what was read of a
//! reply (`ReplyRead`) must be the same too.

const std = @import("std");
const decoders = @import("../decoders.zig");
const facts = @import("../facts.zig");
const body = @import("body.zig");
const program = @import("program.zig");

/// A reading's log.
pub const Log = struct {
    out: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    failed: bool = false,
    /// A fault planted on purpose: the fact of this number is dropped.
    drop: ?usize = null,
    told: usize = 0,
    /// The call whose input the last line holds, still open to the next piece of it.
    input: ?u32 = null,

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
        l.writeAccount(facts.accountText(&buf, a)) catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    /// Ends the line of a call's input, if one is open: the reading ended.
    pub fn close(l: *Log) void {
        l.closeInput() catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    fn closeInput(l: *Log) error{OutOfMemory}!void {
        if (l.input == null) return;
        l.input = null;
        try l.out.append(l.gpa, '\n');
    }

    fn line(l: *Log, text: []const u8) error{OutOfMemory}!void {
        try l.out.appendSlice(l.gpa, text);
        try l.out.append(l.gpa, '\n');
    }

    fn writeAccount(l: *Log, text: []const u8) error{OutOfMemory}!void {
        try l.closeInput();
        try l.out.appendSlice(l.gpa, "program.");
        try l.line(text);
    }

    fn writeFact(l: *Log, f: facts.Fact) error{OutOfMemory}!void {
        var buf: [2048]u8 = undefined;
        switch (f) {
            .tool_input => |v| {
                if (l.input != v.index) {
                    try l.closeInput();
                    try l.out.print(l.gpa, "tool_input {d}:", .{v.index});
                    l.input = v.index;
                }
                try l.out.appendSlice(l.gpa, v.bytes);
            },
            .tool_call_end => |i| {
                try l.closeInput();
                try l.out.print(l.gpa, "tool_call_end {d}\n", .{i});
            },
            else => {
                try l.closeInput();
                if (facts.asText(&buf, f)) |text| try l.line(text);
            },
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
    /// A map refused a framing or a side the other reads.
    MapRefused,
};

/// Where a planted fault goes, for the tests that show a difference is caught.
pub const Fault = struct {
    /// The reading drops the fact of this number.
    drop_fact: ?usize = null,
    /// The reading's reply says one document more was not read.
    reply_unread: bool = false,
    /// The reading's request says one tool more is of a kind Ravine does not know.
    request_unknown: bool = false,
};

/// One reading: the map that reads, how the bytes are cut for it, and a fault planted in it.
pub const Reading = struct {
    program: *const program.Program,
    cuts: Cuts = .whole,
    fault: Fault = .{},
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

const Mapped = body.Body(Log);

/// What one reading gave: its log, owned by the caller, and its verdicts.
pub const Outcome = struct {
    written: Log,
    reply: decoders.ReplyRead,
    request: body.Unreadable!decoders.RequestRead,

    pub fn deinit(o: *Outcome) void {
        o.written.deinit();
    }
};

/// Reads `input` once as `r` says. `framing` is the body's, or `.messages` for messages.
pub fn read(gpa: std.mem.Allocator, r: Reading, side: facts.Side, framing: decoders.Framing, input: Input) error{ OutOfMemory, MapRefused }!Outcome {
    var written: Log = .{ .gpa = gpa, .drop = r.fault.drop_fact };
    errdefer written.deinit();
    const b = try gpa.create(Mapped);
    defer gpa.destroy(b);
    b.init(r.program, side, .of(framing), &written) catch |err| switch (err) {
        error.SideNotRead, error.FramingNotDeclared, error.Unverified, error.RawNotRead => return error.MapRefused,
    };
    readInto(b, input, r.cuts);
    written.close();
    if (written.failed) return error.OutOfMemory;
    var reply = b.reply();
    if (r.fault.reply_unread) reply.unread += 1;
    var request = b.request();
    if (r.fault.request_unknown) {
        if (request) |*x| {
            x.tools.unknown += 1;
        } else |err| switch (err) {
            // A request the map refused has no tools to count one more of.
            error.NotJson, error.TooDeep, error.NumberTooLong, error.CutShort, error.NoDocument, error.Malformed, error.TooLong => {},
        }
    }
    return .{ .written = written, .reply = reply, .request = request };
}

/// Reads `input` with both readings and fails with how they differ.
pub fn run(gpa: std.mem.Allocator, a: Reading, b: Reading, side: facts.Side, framing: decoders.Framing, input: Input) (Differs || error{OutOfMemory})!void {
    var x = try read(gpa, a, side, framing, input);
    defer x.deinit();
    var y = try read(gpa, b, side, framing, input);
    defer y.deinit();
    try same(&x, &y);
}

fn same(x: *const Outcome, y: *const Outcome) Differs!void {
    if (!std.mem.eql(u8, x.written.out.items, y.written.out.items)) return error.LogDiffers;
    if (!sameReply(x.reply, y.reply)) return error.ReplyDiffers;
    if (x.request) |rx| {
        const ry = y.request catch return error.RequestDiffers;
        if (!sameRequest(rx, ry)) return error.RequestDiffers;
    } else |ex| {
        if (y.request) |_| return error.RequestDiffers else |ey| if (ex != ey) return error.RequestDiffers;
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

/// The same as `run`, and the two logs, for a test to show on a difference.
pub fn explain(gpa: std.mem.Allocator, a: Reading, b: Reading, side: facts.Side, framing: decoders.Framing, input: Input, out_a: *std.ArrayList(u8), out_b: *std.ArrayList(u8)) error{ OutOfMemory, MapRefused }!void {
    var x = try read(gpa, a, side, framing, input);
    defer x.deinit();
    var y = try read(gpa, b, side, framing, input);
    defer y.deinit();
    try out_a.appendSlice(gpa, x.written.out.items);
    try out_b.appendSlice(gpa, y.written.out.items);
}

/// How many facts a reading gives for `input`: a fault that drops one of them can be caught only
/// when there is one.
pub fn factsOf(gpa: std.mem.Allocator, r: Reading, side: facts.Side, framing: decoders.Framing, input: Input) error{ OutOfMemory, MapRefused }!usize {
    var x = try read(gpa, r, side, framing, input);
    defer x.deinit();
    return x.written.told;
}

/// A digest of everything a reading gave: its log, what was read of the reply and the verdict on
/// the request. Two readings with the same digest are the same, but for a collision of 64 bits.
pub fn digest(o: *const Outcome) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(o.written.out.items);
    var buf: [160]u8 = undefined;
    h.update(std.fmt.bufPrint(&buf, "|reply {d} {d} {d}", .{ o.reply.documents, o.reply.unread, o.reply.lone_halves }) catch "|reply ?");
    if (o.request) |r| {
        h.update(std.fmt.bufPrint(&buf, "|request {d} {d} {d} {d} {d}", .{ r.documents, r.lone_halves, r.tools.program, r.tools.provider, r.tools.unknown }) catch "|request ?");
    } else |err| {
        h.update("|refused ");
        h.update(@errorName(err));
    }
    return h.final();
}
