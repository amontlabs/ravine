//! Counts (`sources-number-their-lines-v2`): how the recorder knows that lines are missing.
//!
//! A source outside the engine (the boundary, the disk tap, a probe...) numbers the lines it
//! writes from 1, and sends them in order on one channel. One run of its numbers is a count. The
//! recorder gives each count an id when it opens it, and writes a mark that names the source, its
//! version and the process that asked. Every line of the count carries the count's id and its
//! number, so a restart is never taken for a repeated line.
//!
//! The recorder acknowledges a number only once its line is durable, and a flush acknowledges
//! only what it added: a higher number, or the count's end. It answers a hello the same way: the
//! count's id and the last number it holds, from which the source sends again. A missing number
//! is a gap the recorder writes, with how many are missing. A count that ends any other way than
//! by its final number (another process opening a count, the source's process ending, a number
//! the recorder already holds or a frame that does not read) ends with a gap of unknown size
//! after the last number held, and the recorder reads nothing more from that source until it
//! says hello again. A source that sends nothing past its interval of awake time gets a silence,
//! which loses nothing by itself: the next line or the count's end settles it.
//!
//! `Counts` holds the recorder's side, for every source of one scope, and writes through a `Log`:
//! the scope itself in the engine (`ScopeLog`), or a model of it in the exhaustive test below.
//! It allocates nothing: a line's fields are read into a buffer made at its start.

const std = @import("std");
const io = @import("io");
const recorder = @import("recorder.zig");
const segment = @import("segment.zig");

const json = io.json;
const own_fields = @import("fields.zig");
const search = @import("search.zig");
const Source = recorder.Source;

/// A source that numbers its lines: anything but the engine's own events, which the ring numbers.
pub const Origin = union(enum) {
    outside_fact: Source.Outside,
    inside_report: Source.Inside,

    pub fn source(o: Origin) Source {
        return switch (o) {
            .outside_fact => |who| .{ .outside_fact = who },
            .inside_report => |who| .{ .inside_report = who },
        };
    }

    fn index(o: Origin) usize {
        return switch (o) {
            .outside_fact => |who| @backingInt(who),
            .inside_report => |who| outside_names.len + @as(usize, @backingInt(who)),
        };
    }

    fn ofIndex(i: usize) Origin {
        if (i < outside_names.len) return .{ .outside_fact = @fromBackingInt(@as(u8, @intCast(i))) };
        return .{ .inside_report = @fromBackingInt(@as(u8, @intCast(i - outside_names.len))) };
    }

    /// The origin a mark names, `{"outside":"boundary"}` or `{"inside":"probe"}`.
    fn parse(v: std.json.Value) ?Origin {
        const o = switch (v) {
            .object => |o| o,
            .null, .bool, .integer, .float, .number_string, .string, .array => return null,
        };
        if (o.count() != 1) return null;
        if (o.get("outside")) |name| return .{ .outside_fact = enumOf(Source.Outside, name) orelse return null };
        if (o.get("inside")) |name| return .{ .inside_report = enumOf(Source.Inside, name) orelse return null };
        return null;
    }

    fn write(o: Origin, jw: *json.Stringify) json.Error!void {
        try jw.beginObject();
        switch (o) {
            .outside_fact => |who| {
                try jw.objectField("outside");
                try jw.write(@tagName(who));
            },
            .inside_report => |who| {
                try jw.objectField("inside");
                try jw.write(@tagName(who));
            },
        }
        try jw.endObject();
    }
};

fn enumOf(comptime E: type, v: std.json.Value) ?E {
    const s = switch (v) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => return null,
    };
    return std.meta.stringToEnum(E, s);
}

const outside_names = std.meta.fieldNames(Source.Outside);
const inside_names = std.meta.fieldNames(Source.Inside);
/// Every source that numbers its lines: one place each in `Counts`.
pub const origins_max = outside_names.len + inside_names.len;

// ---------------------------------------------------------------------------------------------
// Frames: what a source sends
// ---------------------------------------------------------------------------------------------

/// What a source sends, little-endian, one frame at a time:
///
/// ```
/// hello      1  process u64  version u32  resume u64 (0: a new count)
/// line       2  count u64    n u64        kind_len u8  kind  fields (a JSON object)
/// heartbeat  3  count u64    last u64
/// end        4  count u64    last u64
/// ```
pub const Frame = union(enum) {
    /// Opens a count, or takes up the count `resume` the same process holds open.
    hello: struct { process: u64, version: u32, resume_count: ?u64 },
    line: struct { count: u64, n: u64, kind: []const u8, fields: []const u8 },
    /// The last number the source produced, sent when it has nothing new to say.
    heartbeat: struct { count: u64, last: u64 },
    /// The count's final number: it ends cleanly.
    end: struct { count: u64, last: u64 },
};

/// The longest frame a source may send: a line of it fits in a record line.
pub const frame_size_max = segment.line_size_max / 2;
/// The longest kind a line may name.
pub const kind_size_max = 64;
/// How deep a line's fields may nest.
pub const fields_depth_max = 8;
/// The most values the fields of one line hold, counted as they are read: what a frame may hold,
/// whatever memory there is.
pub const fields_values_max = 16384;

pub const DecodeError = error{Malformed};

/// Reads one frame. Anything but a whole frame of a known tag, with no byte left over, a kind of
/// lower-case letters, digits and `_`, and no number 0, is `Malformed`: a frame from a source is
/// hostile until it reads.
pub fn decode(bytes: []const u8) DecodeError!Frame {
    if (bytes.len == 0 or bytes.len > frame_size_max) return error.Malformed;
    const body = bytes[1..];
    switch (bytes[0]) {
        1 => {
            if (body.len != 20) return error.Malformed;
            const process = std.mem.readInt(u64, body[0..8], .little);
            const version = std.mem.readInt(u32, body[8..12], .little);
            const resume_count = std.mem.readInt(u64, body[12..20], .little);
            return .{ .hello = .{ .process = process, .version = version, .resume_count = if (resume_count == 0) null else resume_count } };
        },
        2 => {
            if (body.len < 17) return error.Malformed;
            const count = std.mem.readInt(u64, body[0..8], .little);
            const n = std.mem.readInt(u64, body[8..16], .little);
            const kind_len = body[16];
            if (body.len < 17 + @as(usize, kind_len)) return error.Malformed;
            const kind = body[17..][0..kind_len];
            if (count == 0 or n == 0 or !kindReads(kind)) return error.Malformed;
            return .{ .line = .{ .count = count, .n = n, .kind = kind, .fields = body[17 + @as(usize, kind_len) ..] } };
        },
        3, 4 => {
            if (body.len != 16) return error.Malformed;
            const count = std.mem.readInt(u64, body[0..8], .little);
            const last = std.mem.readInt(u64, body[8..16], .little);
            if (count == 0) return error.Malformed;
            if (bytes[0] == 3) return .{ .heartbeat = .{ .count = count, .last = last } };
            return .{ .end = .{ .count = count, .last = last } };
        },
        else => return error.Malformed,
    }
}

/// Writes `f` as `decode` reads it, into `buf`; the frame's bytes.
pub fn encode(buf: []u8, f: Frame) error{NoSpaceLeft}![]u8 {
    var w: std.Io.Writer = .fixed(buf);
    const put = struct {
        fn int(wr: *std.Io.Writer, comptime T: type, v: T) error{NoSpaceLeft}!void {
            wr.writeInt(T, v, .little) catch |err| switch (err) {
                error.WriteFailed => return error.NoSpaceLeft,
            };
        }
        fn bytes(wr: *std.Io.Writer, b: []const u8) error{NoSpaceLeft}!void {
            wr.writeAll(b) catch |err| switch (err) {
                error.WriteFailed => return error.NoSpaceLeft,
            };
        }
    };
    switch (f) {
        .hello => |h| {
            try put.int(&w, u8, 1);
            try put.int(&w, u64, h.process);
            try put.int(&w, u32, h.version);
            try put.int(&w, u64, h.resume_count orelse 0);
        },
        .line => |l| {
            try put.int(&w, u8, 2);
            try put.int(&w, u64, l.count);
            try put.int(&w, u64, l.n);
            try put.int(&w, u8, std.math.cast(u8, l.kind.len) orelse return error.NoSpaceLeft);
            try put.bytes(&w, l.kind);
            try put.bytes(&w, l.fields);
        },
        .heartbeat => |h| {
            try put.int(&w, u8, 3);
            try put.int(&w, u64, h.count);
            try put.int(&w, u64, h.last);
        },
        .end => |e| {
            try put.int(&w, u8, 4);
            try put.int(&w, u64, e.count);
            try put.int(&w, u64, e.last);
        },
    }
    return w.buffered();
}

/// The kinds the recorder writes itself, which no source's line may name.
const recorder_kinds = [_][]const u8{ "mark", "gap", "silence" };

fn kindReads(kind: []const u8) bool {
    if (kind.len == 0 or kind.len > kind_size_max) return false;
    if (!std.ascii.isLower(kind[0])) return false;
    for (kind) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    for (recorder_kinds) |k| if (std.mem.eql(u8, k, kind)) return false;
    return true;
}

/// The fields every line carries, and the count's, which no source's line may name.
const reserved_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind", "count" };

// ---------------------------------------------------------------------------------------------
// What the recorder writes, and answers
// ---------------------------------------------------------------------------------------------

/// Why a count ended with a gap of unknown size.
pub const Cause = enum {
    /// Another process, or a source that had written lines, asked for a new count.
    new_count,
    /// The source's process ended.
    source_died,
    /// A number the recorder already held.
    repeated_number,
    /// A frame that does not read, or a number going back.
    bad_frame,
};

/// One line the recorder writes for a count.
pub const Entry = union(enum) {
    /// The count opens: the mark names its source, the source's version and the process that
    /// asked.
    open: struct { count: u64, origin: Origin, process: u64, version: u32 },
    /// A line of the source, its number `n`, its fields read from the frame.
    line: struct { count: u64, n: u64, origin: Origin, kind: []const u8, fields: *const std.json.ObjectMap },
    /// Numbers `first` to `first + missing - 1` are missing: an exact gap.
    gap: struct { count: u64, first: u64, missing: u64 },
    /// The count ends after number `after` with a gap of unknown size.
    lost: struct { count: u64, after: u64, cause: Cause },
    /// Nothing came past the interval after number `after`; the count goes on.
    silence: struct { count: u64, after: u64 },
    /// The count ends cleanly at its final number.
    end: struct { count: u64, last: u64 },
};

/// What the recorder answers a source, once what it answers is durable.
pub const Reply = struct {
    origin: Origin,
    what: union(enum) {
        /// The count to write in, and the last number the recorder holds: the source sends
        /// from the next one. It names the process whose hello it answers: a process started
        /// after it never takes another's count.
        welcome: struct { count: u64, last_held: u64, process: u64 },
        /// Every number up to `last` is durable: the source may forget them.
        ack: struct { count: u64, last: u64 },
        /// The count ended at `last`, durable.
        ended: struct { count: u64, last: u64 },
        /// The count the source asked to take up is not open, and did not end by its word: it opens
        /// a new one.
        stale: struct { count: u64 },
    },
};

/// The most replies one flush makes: for each source, a stale count, a welcome or an ack, and
/// an end.
pub const replies_max = 3 * origins_max;
pub const Replies = std.ArrayList(Reply);

/// A count the recorder holds open.
pub const Open = struct {
    count: u64,
    process: u64,
    version: u32,
    /// The last number accounted for, by a line or an exact gap, written.
    held: u64 = 0,
    /// The last number acknowledged.
    acked: u64 = 0,
    /// The awake time of the source's last frame.
    quiet_since_ns: u64,
    /// A silence was written since the last frame.
    silent: bool = false,

    /// The source sent a frame: it is not silent.
    fn heard(o: *Open, now_ns: u64) void {
        o.quiet_since_ns = now_ns;
        o.silent = false;
    }
};

const Slot = struct {
    open: ?Open = null,
    /// After a frame that broke the protocol nothing is read until the next hello.
    deaf: bool = false,
    welcome_owed: bool = false,
    stale_owed: ?u64 = null,
    ended_owed: ?struct { count: u64, last: u64 } = null,
    /// The last count that ended by its source's own word, and the process whose it was: it can ask
    /// again for an answer that was lost. A count the recorder closed itself is none: the source may
    /// hold lines of it that nobody else has.
    last_end: ?struct { count: u64, process: u64, last: u64 } = null,
};

/// Where a log stands: how often it was made durable, and how often it went back to what was.
pub const Place = struct { flushes: u64 = 0, backs: u64 = 0 };

/// The recorder's side of the counts of one scope, writing through a `Log`: a type with
/// `write(*Log, Entry) Log.Error!void`, `flush(*Log) Log.Error!void` and
/// `place(*const Log) Place`.
///
/// A log that cannot be made durable takes back what it was given since it last was
/// (`recorder.Scope`): the counts go back with it (`follow`), and answer nothing they owed. The
/// caller then closes the links of the sources, which say hello and send again from there.
pub fn Counts(comptime Log: type) type {
    return struct {
        const Self = @This();
        pub const Error = Log.Error;

        log: *Log,
        next_count: u64 = 1,
        slots: [origins_max]Slot = @splat(.{}),
        /// The counts as they were when all they wrote was durable, and where the log stood when
        /// they last looked.
        kept: struct { slots: [origins_max]Slot = @splat(.{}), next_count: u64 = 1 } = .{},
        seen: Place = .{},
        /// The latest awake time given.
        now_ns: u64 = 0,
        /// A source that sends nothing for this much awake time gets a silence.
        silence_after_ns: u64,
        /// Frames for a count other than the one open, dropped: what an earlier connection left.
        stale_frames: u64 = 0,
        /// Frames that broke the protocol.
        violations: u64 = 0,
        /// Where a line's fields are read: made at the start, given back after each line.
        fields_fba: std.heap.FixedBufferAllocator,
        /// A fault planted for the exhaustive test, to show it catches it. Never set in the
        /// engine.
        planted: ?Planted = null,

        /// `fields_buf` holds a line's fields as read: a frame's size, many times over.
        pub fn init(log: *Log, fields_buf: []u8, silence_after_ns: u64) Self {
            return .{ .log = log, .seen = log.place(), .silence_after_ns = silence_after_ns, .fields_fba = .init(fields_buf) };
        }

        /// Notes that all the counts wrote is durable: what they go back to. `recover` ends with
        /// it.
        pub fn keep(self: *Self) void {
            self.kept = .{ .slots = self.slots, .next_count = self.next_count };
            self.seen = self.log.place();
        }

        /// Follows the log to where it stands, before anything else is done: another writer of the
        /// scope can have made the counts' lines durable, or had them taken back.
        fn follow(self: *Self, now_ns: ?u64) void {
            if (now_ns) |now| self.now_ns = @max(self.now_ns, now);
            const at = self.log.place();
            if (at.backs != self.seen.backs) {
                self.seen = at;
                if (self.planted) |p| switch (p) {
                    .counts_stay => return,
                    .answer_before_flush, .no_same_count, .silence_ends, .end_forgotten => {},
                };
                self.slots = self.kept.slots;
                self.next_count = self.kept.next_count;
                for (&self.slots) |*s| {
                    s.welcome_owed = false;
                    s.stale_owed = null;
                    s.ended_owed = null;
                    if (s.open) |*o| o.quiet_since_ns = self.now_ns;
                }
            } else if (at.flushes != self.seen.flushes) self.keep();
        }

        pub fn openOf(self: *const Self, origin: Origin) ?Open {
            return self.slots[origin.index()].open;
        }

        /// The last number written for each count open: what a checkpoint taken now names as
        /// the last line of each source before its moment.
        pub fn cutoffs(self: *const Self, out: *[origins_max]Cutoff) []Cutoff {
            var n: usize = 0;
            for (&self.slots) |*s| if (s.open) |o| {
                out[n] = .{ .count = o.count, .last = o.held };
                n += 1;
            };
            return out[0..n];
        }

        /// One frame from `origin` at awake time `now_ns`.
        pub fn frame(self: *Self, origin: Origin, bytes: []const u8, now_ns: u64) Error!void {
            self.follow(now_ns);
            const f = decode(bytes) catch |err| switch (err) {
                error.Malformed => return self.violate(origin, .bad_frame),
            };
            switch (f) {
                .hello => |h| try self.hello(origin, h.process, h.version, h.resume_count, now_ns),
                .line => |l| try self.line(origin, l.count, l.n, l.kind, l.fields, now_ns),
                .heartbeat => |h| try self.heartbeat(origin, h.count, h.last, now_ns),
                .end => |e| try self.end(origin, e.count, e.last, now_ns),
            }
        }

        pub fn hello(self: *Self, origin: Origin, process: u64, version: u32, resume_count: ?u64, now_ns: u64) Error!void {
            self.follow(now_ns);
            const slot = &self.slots[origin.index()];
            slot.deaf = false;
            if (resume_count) |c| {
                if (slot.open) |*o| if (o.count == c and o.process == process) {
                    // A reconnect: the source sends again from the last number held.
                    o.quiet_since_ns = now_ns;
                    slot.welcome_owed = true;
                    return;
                };
                if (slot.last_end) |e| if (e.count == c and e.process == process) {
                    const forgotten = if (self.planted) |p| switch (p) {
                        .end_forgotten => true,
                        .answer_before_flush, .no_same_count, .silence_ends, .counts_stay => false,
                    } else false;
                    if (!forgotten) {
                        slot.ended_owed = .{ .count = c, .last = e.last };
                        return;
                    }
                };
                slot.stale_owed = c;
                return;
            }
            if (slot.open) |*o| {
                // The same process asking again before its welcome came, while its count holds
                // nothing: the same count, and no gap, for nothing was lost.
                const same = if (self.planted) |p| switch (p) {
                    .no_same_count => false,
                    .answer_before_flush, .silence_ends, .counts_stay, .end_forgotten => true,
                } else true;
                if (same and o.process == process and o.held == 0) {
                    o.quiet_since_ns = now_ns;
                    slot.welcome_owed = true;
                    return;
                }
                try self.close(slot, .new_count);
            }
            const count = self.next_count;
            try self.log.write(.{ .open = .{ .count = count, .origin = origin, .process = process, .version = version } });
            self.next_count += 1;
            slot.open = .{ .count = count, .process = process, .version = version, .quiet_since_ns = now_ns };
            slot.welcome_owed = true;
        }

        pub fn line(self: *Self, origin: Origin, count: u64, n: u64, kind: []const u8, fields_text: []const u8, now_ns: u64) Error!void {
            self.follow(now_ns);
            const slot = &self.slots[origin.index()];
            const o = self.current(slot, count) orelse return;
            // A log that refuses lines now (`VaultGate`) refuses this one before anything is
            // written or counted: no gap for the numbers before it, and nothing acknowledged.
            if (comptime @hasDecl(Log, "shut")) if (self.log.shut()) return error.VaultIncomplete;
            if (n <= o.held) return self.violate(origin, .repeated_number);
            if (!kindReads(kind)) return self.violate(origin, .bad_frame);
            self.fields_fba.reset();
            const fields = readFields(self.fields_fba.allocator(), fields_text) orelse return self.violate(origin, .bad_frame);
            // A name the filter would change holds a secret's value: written changed, it could be
            // the same as another name, and the line would not read.
            if (comptime @hasDecl(Log, "namesPass")) if (!self.log.namesPass(&fields)) return self.violate(origin, .bad_frame);
            try self.fillTo(o, n - 1);
            self.log.write(.{ .line = .{ .count = count, .n = n, .origin = origin, .kind = kind, .fields = &fields } }) catch |err| {
                // A line the filter made longer than a line may be is a gap of one: the source
                // goes on, and the number is accounted for.
                if (comptime hasError(Log.Error, "LineTooLong")) switch (err) {
                    error.LineTooLong => {
                        try self.log.write(.{ .gap = .{ .count = count, .first = n, .missing = 1 } });
                        o.held = n;
                        o.heard(now_ns);
                        return;
                    },
                    else => return err,
                };
                return err;
            };
            o.held = n;
            o.heard(now_ns);
        }

        pub fn heartbeat(self: *Self, origin: Origin, count: u64, last: u64, now_ns: u64) Error!void {
            self.follow(now_ns);
            const slot = &self.slots[origin.index()];
            const o = self.current(slot, count) orelse return;
            // As a line: while lines are refused, no number is accounted for by a gap, so a line
            // refused is taken when it is sent again. The source is alive and the gate is what
            // refuses: it is not silent for it.
            if (comptime @hasDecl(Log, "shut")) if (self.log.shut()) {
                o.heard(now_ns);
                return error.VaultIncomplete;
            };
            if (last < o.held) return self.violate(origin, .bad_frame);
            try self.fillTo(o, last);
            o.heard(now_ns);
        }

        pub fn end(self: *Self, origin: Origin, count: u64, last: u64, now_ns: u64) Error!void {
            self.follow(now_ns);
            const slot = &self.slots[origin.index()];
            const o = self.current(slot, count) orelse return;
            // As a line: the end is refused with it, and sent again.
            if (comptime @hasDecl(Log, "shut")) if (self.log.shut()) return error.VaultIncomplete;
            if (last < o.held) return self.violate(origin, .bad_frame);
            try self.fillTo(o, last);
            try self.log.write(.{ .end = .{ .count = count, .last = last } });
            slot.ended_owed = .{ .count = count, .last = last };
            slot.last_end = .{ .count = count, .process = o.process, .last = last };
            slot.open = null;
            slot.welcome_owed = false;
        }

        /// The source's process ended: its count ends with a gap of unknown size.
        pub fn died(self: *Self, origin: Origin) Error!void {
            self.follow(null);
            const slot = &self.slots[origin.index()];
            if (slot.open == null) return;
            try self.close(slot, .source_died);
        }

        /// The awake time is `now_ns`: a count whose source sent nothing past the interval gets
        /// a silence, once until its next frame.
        pub fn tick(self: *Self, now_ns: u64) Error!void {
            self.follow(now_ns);
            for (&self.slots) |*s| if (s.open) |*o| {
                if (o.silent or now_ns -| o.quiet_since_ns < self.silence_after_ns) continue;
                try self.log.write(.{ .silence = .{ .count = o.count, .after = o.held } });
                o.silent = true;
                if (self.planted) |p| switch (p) {
                    .silence_ends => try self.close(s, .source_died),
                    .answer_before_flush, .no_same_count, .counts_stay, .end_forgotten => {},
                };
            };
        }

        /// Makes everything written durable, then answers what it made durable: welcomes owed,
        /// the counts ended, and each count's new last number, once. When it fails, nothing is
        /// answered, and the counts are where the log then stands.
        pub fn flush(self: *Self, out: *Replies) Error!void {
            self.follow(null);
            const skip = if (self.planted) |p| switch (p) {
                .answer_before_flush => true,
                .no_same_count, .silence_ends, .counts_stay, .end_forgotten => false,
            } else false;
            if (!skip) self.log.flush() catch |err| {
                self.follow(null);
                return err;
            };
            for (&self.slots, 0..) |*s, i| {
                const origin = Origin.ofIndex(i);
                if (s.stale_owed) |c| out.appendAssumeCapacity(.{ .origin = origin, .what = .{ .stale = .{ .count = c } } });
                s.stale_owed = null;
                if (s.ended_owed) |e| out.appendAssumeCapacity(.{ .origin = origin, .what = .{ .ended = .{ .count = e.count, .last = e.last } } });
                s.ended_owed = null;
                const o = if (s.open) |*o| o else continue;
                if (s.welcome_owed) {
                    out.appendAssumeCapacity(.{ .origin = origin, .what = .{ .welcome = .{ .count = o.count, .last_held = o.held, .process = o.process } } });
                    o.acked = o.held;
                    s.welcome_owed = false;
                } else if (o.held > o.acked) {
                    out.appendAssumeCapacity(.{ .origin = origin, .what = .{ .ack = .{ .count = o.count, .last = o.held } } });
                    o.acked = o.held;
                }
            }
            if (!skip) self.keep();
        }

        /// Takes up what the log held at a start: an entry at a time, in order. Every count
        /// opened and not ended is open again, at the last number it holds.
        pub fn recover(self: *Self, e: Recovered) void {
            takeUp(&self.slots, &self.next_count, e);
        }

        /// Every count open is quiet since `now_ns` and no earlier: after `recover`, for the log
        /// does not say when a source was last heard, and while no source can send.
        pub fn quietSince(self: *Self, now_ns: u64) void {
            self.now_ns = @max(self.now_ns, now_ns);
            for (&self.slots) |*s| if (s.open) |*o| {
                o.quiet_since_ns = now_ns;
            };
        }

        /// Nobody listened to the sources for the last `ns`: that time is no quiet of theirs.
        pub fn leaveOut(self: *Self, ns: u64) void {
            for (&self.slots) |*s| if (s.open) |*o| {
                o.quiet_since_ns +|= ns;
            };
        }

        /// The count open for `slot` when a frame names it; null when the frame is dropped, as
        /// from a source that broke the protocol, or for a count that is not open.
        fn current(self: *Self, slot: *Slot, count: u64) ?*Open {
            if (slot.deaf) return null;
            const o = if (slot.open) |*o| o else {
                self.stale_frames += 1;
                return null;
            };
            if (o.count != count) {
                self.stale_frames += 1;
                return null;
            }
            return o;
        }

        /// Accounts for every number after the last held up to `upto` with one exact gap.
        fn fillTo(self: *Self, o: *Open, upto: u64) Error!void {
            if (upto <= o.held) return;
            try self.log.write(.{ .gap = .{ .count = o.count, .first = o.held + 1, .missing = upto - o.held } });
            o.held = upto;
        }

        fn close(self: *Self, slot: *Slot, cause: Cause) Error!void {
            const o = slot.open.?;
            try self.log.write(.{ .lost = .{ .count = o.count, .after = o.held, .cause = cause } });
            slot.open = null;
            slot.welcome_owed = false;
        }

        /// A frame that broke the protocol: the count ends with a gap of unknown size, and the
        /// source is not read until its next hello.
        fn violate(self: *Self, origin: Origin, cause: Cause) Error!void {
            const slot = &self.slots[origin.index()];
            self.violations += 1;
            if (slot.deaf) return;
            slot.deaf = true;
            if (slot.open != null) try self.close(slot, cause);
        }
    };
}

/// Takes up in `slots` and `next_count` what the next entry of a log says (`Counts.recover`).
fn takeUp(slots: *[origins_max]Slot, next_count: *u64, e: Recovered) void {
    switch (e) {
        .open => |o| {
            const next = std.math.add(u64, o.count, 1) catch |err| switch (err) {
                error.Overflow => return,
            };
            slots[o.origin.index()].open = .{ .count = o.count, .process = o.process, .version = o.version, .quiet_since_ns = 0 };
            next_count.* = @max(next_count.*, next);
        },
        .held => |h| if (slotOfCount(slots, h.count)) |s| {
            s.open.?.held = @max(s.open.?.held, h.last);
            s.open.?.acked = s.open.?.held;
        },
        .ended => |x| if (slotOfCount(slots, x.count)) |s| {
            s.last_end = .{ .count = x.count, .process = s.open.?.process, .last = x.last };
            s.open = null;
        },
        .closed => |c| if (slotOfCount(slots, c)) |s| {
            s.open = null;
        },
    }
}

fn slotOfCount(slots: *[origins_max]Slot, count: u64) ?*Slot {
    for (slots) |*s| if (s.open) |o| if (o.count == count) return s;
    return null;
}

/// The counts of a scope as its first lines say them, taken up while a start reads and checks every
/// line of it: a source's first hello after it reads only the lines written since
/// (`ScopeLog.recover`).
pub const Standing = struct {
    slots: [origins_max]Slot = @splat(.{}),
    next_count: u64 = 1,
    /// The last line taken up.
    upto: u64 = 0,

    /// Takes up what `l` says, the line after `upto`. Returns whether it used `arena`.
    pub fn take(self: *Standing, arena: std.mem.Allocator, l: *const recorder.Line) recorder.QueryError!bool {
        std.debug.assert(l.at.seq == self.upto + 1);
        if (try saidOfCounts(arena, l)) |r| takeUp(&self.slots, &self.next_count, r);
        self.upto = l.at.seq;
        return readAgain(l);
    }
};

fn hasError(comptime E: type, comptime name: []const u8) bool {
    for (@typeInfo(E).error_set.error_names.?) |e| if (std.mem.eql(u8, e, name)) return true;
    return false;
}

/// The faults the exhaustive test plants, one at a time: each must fail it.
pub const Planted = enum {
    /// Answers without making durable first (`AckImpliesDurable`).
    answer_before_flush,
    /// A hello from the same process while its count holds nothing opens a new count, with a
    /// gap, rather than giving the same one back (`LinesDurableIfNoFault`).
    no_same_count,
    /// A silence ends the count (`SilenceSettles`).
    silence_ends,
    /// The counts stay where they are when a failed flush takes their lines back
    /// (`NoSilentLoss`).
    counts_stay,
    /// A source that asks for the count it ended is told that nobody knows it (`LinesOnce`).
    end_forgotten,
};

/// For each count open when a checkpoint is taken, the number of its last line before the
/// checkpoint's moment.
pub const Cutoff = struct { count: u64, last: u64 };

/// What a line read back from the log says about counts, for `Counts.recover`.
pub const Recovered = union(enum) {
    open: struct { count: u64, origin: Origin, process: u64, version: u32 },
    /// Numbers up to `last` of the count are accounted for.
    held: struct { count: u64, last: u64 },
    /// The count ended by its source's word, at `last`.
    ended: struct { count: u64, last: u64 },
    /// The recorder closed the count, with a gap of unknown size.
    closed: u64,
};

/// A line's fields, read from a frame in a single streaming pass: a JSON object of at most
/// `fields_depth_max` levels and `fields_values_max` values, with no duplicate keys, no field
/// every line carries, and no number that does not fit in 64 bits; null otherwise.
fn readFields(gpa: std.mem.Allocator, text: []const u8) ?std.json.ObjectMap {
    var depth_buf: [256]u8 = undefined;
    var depth_fba: std.heap.FixedBufferAllocator = .init(&depth_buf);
    var scanner: std.json.Scanner = .initCompleteInput(depth_fba.allocator(), text);
    defer scanner.deinit();
    var count: usize = 0;
    const first = scanner.nextAlloc(gpa, .alloc_if_needed) catch return null;
    switch (first) {
        .object_begin => {},
        else => return null,
    }
    count += 1;
    if (count > fields_values_max) return null;
    const obj = parseObject(gpa, &scanner, 0, &count) orelse return null;
    const end = scanner.next() catch return null;
    switch (end) {
        .end_of_document => return obj,
        else => return null,
    }
}

fn parseObject(gpa: std.mem.Allocator, scanner: *std.json.Scanner, depth: usize, count: *usize) ?std.json.ObjectMap {
    if (depth > fields_depth_max) return null;
    var map: std.json.ObjectMap = .empty;
    while (true) {
        const key_tok = scanner.nextAlloc(gpa, .alloc_if_needed) catch return null;
        const key = switch (key_tok) {
            .object_end => return map,
            .string, .allocated_string => |s| s,
            else => return null,
        };
        count.* += 1;
        if (count.* > fields_values_max) return null;
        if (depth == 0) {
            for (reserved_fields) |r| if (std.mem.eql(u8, key, r)) return null;
        }
        const val = parseValue(gpa, scanner, depth + 1, count) orelse return null;
        const gop = map.getOrPut(gpa, key) catch return null;
        if (gop.found_existing) return null;
        gop.value_ptr.* = val;
    }
}

fn parseValue(gpa: std.mem.Allocator, scanner: *std.json.Scanner, depth: usize, count: *usize) ?std.json.Value {
    if (depth > fields_depth_max) return null;
    const tok = scanner.nextAlloc(gpa, .alloc_if_needed) catch return null;
    count.* += 1;
    if (count.* > fields_values_max) return null;
    switch (tok) {
        .object_begin => return .{ .object = parseObject(gpa, scanner, depth, count) orelse return null },
        .array_begin => {
            var arr = std.json.Array.init(gpa);
            while (true) {
                const peek = scanner.peekNextTokenType() catch return null;
                switch (peek) {
                    .array_end => {
                        _ = scanner.next() catch return null;
                        return .{ .array = arr };
                    },
                    else => {
                        const item = parseValue(gpa, scanner, depth + 1, count) orelse return null;
                        arr.append(item) catch return null;
                    },
                }
            }
        },
        .true => return .{ .bool = true },
        .false => return .{ .bool = false },
        .null => return .null,
        .string, .allocated_string => |s| return .{ .string = s },
        .number, .allocated_number => |s| {
            if (std.json.isNumberFormattedLikeAnInteger(s)) {
                return if (std.fmt.parseInt(i64, s, 10)) |i|
                    .{ .integer = i }
                else |err| switch (err) {
                    error.Overflow, error.InvalidCharacter => if (bigUint(s) != null) .{ .number_string = s } else null,
                };
            }
            const f = std.fmt.parseFloat(f64, s) catch return null;
            if (!std.math.isFinite(f)) return null;
            return .{ .float = f };
        },
        else => return null,
    }
}

/// A whole number of 64 bits that JSON's reader gives as text: past what a signed one holds.
fn bigUint(s: []const u8) ?u64 {
    return std.fmt.parseInt(u64, s, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

// ---------------------------------------------------------------------------------------------
// The log of the engine: a scope of the record
// ---------------------------------------------------------------------------------------------

/// Whether a record whose flush failed refuses its sources' lines until the engine starts again.
/// Its own lines are written all the same: refused too, the next input for that computer would
/// stop the engine for every other one.
pub const refuse_after_back = false;

/// Writes the counts' entries as lines of a scope, a source's fields with what `guard` finds taken
/// out of them (`fields`).
pub const ScopeLog = struct {
    scope: *recorder.Scope,
    guard: ?search.Guard,
    /// While true, no line of a source is written (`VaultGate`): a secret's value is missing, so
    /// the filter does not know all it must take out. The line is refused, never acknowledged,
    /// and the source sends it again.
    gate: ?*const bool = null,
    /// `refuse_after_back`, which a test sets to hold either answer.
    refuses: bool = refuse_after_back,

    /// `VaultIncomplete`: the line was refused (`shut`).
    pub const Error = recorder.AppendError || error{ ClockFailed, VaultIncomplete };

    /// Whether lines are refused now: by `gate`, or for a scope that went back (`refuses`).
    pub fn shut(self: *const ScopeLog) bool {
        if (self.refuses and self.scope.backs > 0) return true;
        return if (self.gate) |g| g.* else false;
    }

    pub fn write(self: *ScopeLog, e: Entry) Error!void {
        switch (e) {
            .line => if (self.shut()) return error.VaultIncomplete,
            .open, .end, .gap, .lost, .silence => {},
        }
        // The clock as it reads, before the line above it or not: a line's place is its number.
        const time_ns = try self.scope.ops.wallNs();
        const recorder_source: Source = .{ .outside_fact = .recorder };
        const fields: EntryFields = .{ .entry = e, .guard = self.guard };
        switch (e) {
            .open, .end => try self.scope.append(time_ns, "mark", recorder_source, fields),
            .gap, .lost => try self.scope.append(time_ns, "gap", recorder_source, fields),
            .silence => try self.scope.append(time_ns, "silence", recorder_source, fields),
            .line => |l| try self.scope.append(time_ns, l.kind, l.origin.source(), fields),
        }
    }

    pub fn flush(self: *ScopeLog) Error!void {
        try self.scope.commit();
    }

    pub fn place(self: *const ScopeLog) Place {
        return .{ .flushes = self.scope.flushes, .backs = self.scope.backs };
    }

    /// Whether the guard leaves every name of `fields`, at any depth, as it is.
    pub fn namesPass(self: *const ScopeLog, fields: *const std.json.ObjectMap) bool {
        const g = &(self.guard orelse return true);
        return namesPassIn(g, .{ .object = fields.* });
    }

    /// Reads back what the scope's lines say about counts, for `Counts.recover`: those the scope did
    /// not take up as it was opened (`Standing`).
    pub fn recover(self: *ScopeLog, gpa: std.mem.Allocator, counts: anytype) recorder.QueryError!void {
        var from: u64 = 1;
        if (self.scope.standing) |*s| {
            counts.slots = s.slots;
            counts.next_count = s.next_count;
            from = s.upto + 1;
        }
        const Visit = struct {
            counts: @TypeOf(counts),
            arena: std.heap.ArenaAllocator,

            fn visit(v: *@This(), l: *const recorder.Line) recorder.QueryError!bool {
                _ = v.arena.reset(.retain_capacity);
                if (try saidOfCounts(v.arena.allocator(), l)) |r| v.counts.recover(r);
                return true;
            }
        };
        var visit: Visit = .{ .counts = counts, .arena = .init(gpa) };
        defer visit.arena.deinit();
        try self.scope.walk(gpa, from, .{}, &visit, Visit.visit);
        counts.keep();
    }
};

/// `recoveredOf`, without reading the line again when the chain already read all it says: a line
/// of any other kind than these three says only that its own number was held.
fn saidOfCounts(arena: std.mem.Allocator, l: *const recorder.Line) recorder.QueryError!?Recovered {
    if (readAgain(l)) return recoveredOf(arena, l.bytes);
    const c = l.counted orelse return null;
    return .{ .held = .{ .count = c.id, .last = c.n } };
}

/// Whether what `l` says of the counts takes reading it again.
fn readAgain(l: *const recorder.Line) bool {
    if (!l.read_whole) return true;
    for ([_][]const u8{ "mark", "gap", "silence" }) |kind| if (std.mem.eql(u8, l.kind_name, kind)) return true;
    return false;
}

/// What one stored line says about counts, or null when it says nothing.
fn recoveredOf(arena: std.mem.Allocator, bytes: []const u8) recorder.QueryError!?Recovered {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A line the chain checked always reads.
        else => return error.Damaged,
    };
    const o = switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return error.Damaged,
    };
    const count_v = o.get("count") orelse return null;
    const count_o = switch (count_v) {
        .object => |c| c,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    const id = uintOf(count_o.get("id")) orelse return null;
    const kind = switch (o.get("kind") orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => return null,
    };
    const mark: []const u8 = if (o.get("mark")) |m| switch (m) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => "",
    } else "";
    if (std.mem.eql(u8, kind, "mark") and std.mem.eql(u8, mark, "count_open")) {
        const origin = Origin.parse(count_o.get("source") orelse return null) orelse return null;
        const process = uintOf(o.get("process")) orelse return null;
        const version = std.math.cast(u32, uintOf(o.get("source_version")) orelse return null) orelse return null;
        return .{ .open = .{ .count = id, .origin = origin, .process = process, .version = version } };
    }
    if (std.mem.eql(u8, kind, "mark") and std.mem.eql(u8, mark, "count_end")) {
        const last = uintOf(count_o.get("n")) orelse return .{ .closed = id };
        return .{ .ended = .{ .count = id, .last = last } };
    }
    if (std.mem.eql(u8, kind, "gap")) {
        const missing = o.get("missing") orelse return null;
        switch (missing) {
            .null => return .{ .closed = id },
            .integer, .bool, .float, .number_string, .string, .array, .object => {},
        }
        const first = uintOf(o.get("first")) orelse return null;
        const m = uintOf(missing) orelse return null;
        if (m == 0) return null;
        const last = std.math.add(u64, first, m - 1) catch |err| switch (err) {
            error.Overflow => return null,
        };
        return .{ .held = .{ .count = id, .last = last } };
    }
    if (std.mem.eql(u8, kind, "silence")) return null;
    const n = uintOf(count_o.get("n")) orelse return null;
    return .{ .held = .{ .count = id, .last = n } };
}

/// A number of 64 bits a line holds: JSON's reader gives one past 2^63 as text.
fn uintOf(v: ?std.json.Value) ?u64 {
    return switch (v orelse return null) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| bigUint(s),
        .null, .bool, .float, .string, .array, .object => null,
    };
}

/// Writes every field of an anonymous struct literal into a JSON object already begun.
fn writeObjectFields(jw: *json.Stringify, fields: anytype) json.Error!void {
    const info = @typeInfo(@TypeOf(fields)).@"struct";
    inline for (info.field_names) |name| {
        try jw.objectField(name);
        try jw.write(@field(fields, name));
    }
}

/// The fields of an entry's line, after the ones every line carries.
const EntryFields = struct {
    entry: Entry,
    guard: ?search.Guard,

    pub fn writeFields(self: EntryFields, jw: *json.Stringify) json.Error!void {
        switch (self.entry) {
            .open => |o| {
                try writeObjectFields(jw, .{ .mark = "count_open" });
                try jw.objectField("count");
                try jw.beginObject();
                try writeObjectFields(jw, .{ .id = o.count });
                try jw.objectField("source");
                try o.origin.write(jw);
                try jw.endObject();
                try writeObjectFields(jw, .{ .process = o.process, .source_version = o.version });
            },
            .end => |e| {
                try writeObjectFields(jw, .{ .mark = "count_end" });
                try writeCount(jw, e.count, e.last);
            },
            .gap => |g| {
                try writeCount(jw, g.count, null);
                try writeObjectFields(jw, .{ .first = g.first, .missing = g.missing });
            },
            .lost => |l| {
                try writeCount(jw, l.count, null);
                try writeObjectFields(jw, .{ .after = l.after, .missing = null, .cause = @tagName(l.cause) });
            },
            .silence => |s| {
                try writeCount(jw, s.count, null);
                try writeObjectFields(jw, .{ .after = s.after });
            },
            .line => |l| {
                try writeCount(jw, l.count, l.n);
                var it = l.fields.iterator();
                while (it.next()) |kv| try own_fields.writeField(jw, l.fields, kv.key_ptr.*, kv.value_ptr.*, if (self.guard) |*g| g else null);
            },
        }
    }
};

fn namesPassIn(g: *const search.Guard, v: std.json.Value) bool {
    switch (v) {
        .array => |a| for (a.items) |item| if (!namesPassIn(g, item)) return false,
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |kv| {
                const changed = g.clean(kv.key_ptr.*, .{}) catch |err| switch (err) {
                    // Not known to pass: refused.
                    error.OutOfMemory => return false,
                };
                if (changed) |c| {
                    search.wipeFree(g.filter.gpa, c);
                    return false;
                }
                if (!namesPassIn(g, kv.value_ptr.*)) return false;
            }
        },
        .null, .bool, .integer, .float, .number_string, .string => {},
    }
    return true;
}

fn writeCount(jw: *json.Stringify, count: u64, n: ?u64) json.Error!void {
    try jw.objectField("count");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(count);
    if (n) |num| {
        try jw.objectField("n");
        try jw.write(num);
    }
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The log as the exhaustive test models it: entries in order, the first `durable` of them on
/// disk. A crash keeps the durable ones and any of those after them, in order, as a scope does.
const ModelLog = struct {
    entries: [entries_max]MEntry = undefined,
    len: usize = 0,
    durable: usize = 0,
    flushes: u64 = 0,
    backs: u64 = 0,
    /// The next flush fails, and takes back what was not durable.
    fails: bool = false,

    const entries_max = 48;
    /// `LogFull`: more entries than the bounds of the test allow, counts opened without end.
    pub const Error = error{ LogFull, FlushFailed };

    const MEntry = struct {
        tag: enum(u8) { open, line, gap, lost, silence, end },
        count: u64,
        /// open: the process; line: the number; gap: the first number; lost, silence: after;
        /// end: the last number.
        a: u64,
        /// gap: how many are missing; line: the process that sent it.
        b: u64 = 0,
        /// line: which of that process's lines it is, whatever its number in its count.
        id: u64 = 0,
    };

    pub fn write(self: *ModelLog, e: Entry) Error!void {
        if (self.len == entries_max) return error.LogFull;
        const m: MEntry = switch (e) {
            .open => |o| .{ .tag = .open, .count = o.count, .a = o.process },
            .line => |l| .{ .tag = .line, .count = l.count, .a = l.n, .b = @intCast(l.fields.get("p").?.integer), .id = @intCast(l.fields.get("l").?.integer) },
            .gap => |g| .{ .tag = .gap, .count = g.count, .a = g.first, .b = g.missing },
            .lost => |l| .{ .tag = .lost, .count = l.count, .a = l.after },
            .silence => |s| .{ .tag = .silence, .count = s.count, .a = s.after },
            .end => |x| .{ .tag = .end, .count = x.count, .a = x.last },
        };
        self.entries[self.len] = m;
        self.len += 1;
    }

    pub fn flush(self: *ModelLog) Error!void {
        if (self.fails) {
            self.fails = false;
            self.len = self.durable;
            self.backs += 1;
            return error.FlushFailed;
        }
        self.durable = self.len;
        self.flushes += 1;
    }

    pub fn place(self: *const ModelLog) Place {
        return .{ .flushes = self.flushes, .backs = self.backs };
    }

    /// The last number the durable log accounts for in `count`, and whether the count closed.
    fn accounted(self: *const ModelLog, count: u64, upto: usize) struct { held: u64, closed: bool, lost: bool } {
        var held: u64 = 0;
        var closed = false;
        var lost = false;
        for (self.entries[0..upto]) |e| {
            if (e.count != count) continue;
            switch (e.tag) {
                .line => held = e.a,
                .gap => held = e.a + e.b - 1,
                .lost => {
                    closed = true;
                    lost = true;
                },
                .end => closed = true,
                .open, .silence => {},
            }
        }
        return .{ .held = held, .closed = closed, .lost = lost };
    }
};

const MC = Counts(ModelLog);
const test_origin: Origin = .{ .outside_fact = .boundary };

/// A frame on the link to the recorder.
const MFrame = struct {
    tag: enum(u8) { hello, line, heartbeat, end },
    process: u64 = 0,
    resume_count: u64 = 0,
    count: u64 = 0,
    n: u64 = 0,
    /// Which of the process's lines it is.
    id: u64 = 0,
};

fn Link(comptime T: type) type {
    return struct {
        items: [cap]T = undefined,
        len: usize = 0,
        const cap = 8;

        fn push(l: *@This(), v: T) void {
            if (l.len == cap) return;
            l.items[l.len] = v;
            l.len += 1;
        }
        fn pop(l: *@This()) T {
            const v = l.items[0];
            std.mem.copyForwards(T, l.items[0 .. l.len - 1], l.items[1..l.len]);
            l.len -= 1;
            return v;
        }
        fn remove(l: *@This(), i: usize) void {
            std.mem.copyForwards(T, l.items[i .. l.len - 1], l.items[i + 1 .. l.len]);
            l.len -= 1;
        }
        fn hash(l: *const @This(), h: *std.hash.Wyhash) void {
            std.hash.autoHash(h, l.len);
            for (l.items[0..l.len]) |v| std.hash.autoHash(h, v);
        }
    };
}

const MReply = struct {
    tag: enum(u8) { welcome, ack, ended, stale },
    count: u64,
    last: u64,
    process: u64 = 0,
};

/// The source, as `RavineRecordCounts` models it.
const Src = struct {
    alive: bool = true,
    connected: bool = true,
    process: u64 = 1,
    /// The count the recorder gave, 0 before.
    count: u64 = 0,
    /// A hello was sent on this connection.
    said_hello: bool = false,
    /// A hello was sent, its welcome not taken.
    waiting: bool = false,
    produced: u64 = 0,
    /// The lines let go of before this count, whose lines are numbered from 1 again.
    before: u64 = 0,
    /// Numbers a flood dropped, a bit each.
    flooded: u8 = 0,
    sent: u64 = 0,
    acked: u64 = 0,
    ended: bool = false,
    /// An end of the count was sent, on this link or one before.
    end_sent: bool = false,
    done: bool = false,
    heartbeats: u8 = 0,
};

const lines_per_count = 2;
/// More actions than any path of the bounds takes.
const path_max = 320;

const World = struct {
    log: ModelLog = .{},
    counts: MC,
    to_rec: Link(MFrame) = .{},
    to_src: Link(MReply) = .{},
    src: Src = .{},
    now: u64 = 0,
    faults: u8 = 0,
    crashes: u8 = 0,
    breaks: u8 = 0,
    ticks: u8 = 0,
    /// Flushes that failed.
    fails: u8 = 0,
    /// Every process that ever opened a count, by count id: what `RestartNeverConfuses` checks.
    opener: [8]u64 = @splat(0),

    fn fix(w: *World, fields: []u8) void {
        w.counts.log = &w.log;
        w.counts.fields_fba.buffer = fields;
    }

    fn copyActive(dst: *World, src: *const World, fields: []u8) void {
        dst.log.len = src.log.len;
        dst.log.durable = src.log.durable;
        dst.log.flushes = src.log.flushes;
        dst.log.backs = src.log.backs;
        dst.log.fails = src.log.fails;
        @memcpy(dst.log.entries[0..src.log.len], src.log.entries[0..src.log.len]);
        dst.counts = src.counts;
        dst.counts.log = &dst.log;
        dst.counts.fields_fba.buffer = fields;
        dst.to_rec.len = src.to_rec.len;
        @memcpy(dst.to_rec.items[0..src.to_rec.len], src.to_rec.items[0..src.to_rec.len]);
        dst.to_src.len = src.to_src.len;
        @memcpy(dst.to_src.items[0..src.to_src.len], src.to_src.items[0..src.to_src.len]);
        dst.src = src.src;
        dst.now = src.now;
        dst.faults = src.faults;
        dst.crashes = src.crashes;
        dst.breaks = src.breaks;
        dst.ticks = src.ticks;
        dst.fails = src.fails;
        dst.opener = src.opener;
    }

    fn hash(w: *const World) u64 {
        var h: std.hash.Wyhash = .init(0);
        std.hash.autoHash(&h, w.log.len);
        std.hash.autoHash(&h, w.log.durable);
        for (w.log.entries[0..w.log.len]) |e| std.hash.autoHash(&h, e);
        std.hash.autoHash(&h, w.counts.next_count);
        std.hash.autoHash(&h, w.counts.slots[test_origin.index()]);
        std.hash.autoHash(&h, w.counts.kept.next_count);
        std.hash.autoHash(&h, w.counts.kept.slots[test_origin.index()]);
        w.to_rec.hash(&h);
        w.to_src.hash(&h);
        std.hash.autoHash(&h, w.src);
        std.hash.autoHash(&h, w.now);
        std.hash.autoHash(&h, [_]u8{ w.faults, w.crashes, w.breaks, w.ticks, w.fails });
        return h.final();
    }

    /// The safety properties of `RavineRecordCounts`, on the log as it stands.
    fn check(w: *const World, before: ?*const World) !void {
        const log = &w.log;
        // LogAppendOnly: what was durable stays, as it was.
        if (before) |b| {
            try testing.expect(log.len >= b.log.durable);
            for (b.log.entries[0..b.log.durable], log.entries[0..b.log.durable]) |x, y| try testing.expectEqual(x, y);
        }
        // NoDuplicateSeq, NoSilentLoss, RestartNeverConfuses, SilenceSettles: each count opens
        // once, its numbers run from 1 with no hole and no repeat, each line from the process
        // that opened it, and nothing follows its end.
        var held: [8]u64 = @splat(0);
        // Each count: never opened, open, or closed.
        var opened: [8]bool = @splat(false);
        var closed: [8]bool = @splat(false);
        var last_id: u64 = 0;
        for (log.entries[0..log.len]) |e| {
            const c: usize = @intCast(e.count);
            try testing.expect(c < 8);
            switch (e.tag) {
                .open => {
                    try testing.expect(e.count > last_id);
                    last_id = e.count;
                    try testing.expect(!opened[c]);
                    opened[c] = true;
                    try testing.expectEqual(w.opener[c], e.a);
                },
                .line => {
                    try testing.expect(opened[c] and !closed[c]);
                    try testing.expectEqual(held[c] + 1, e.a);
                    try testing.expectEqual(w.opener[c], e.b);
                    held[c] = e.a;
                },
                .gap => {
                    try testing.expect(opened[c] and !closed[c]);
                    try testing.expectEqual(held[c] + 1, e.a);
                    try testing.expect(e.b > 0);
                    held[c] = e.a + e.b - 1;
                },
                .silence => {
                    try testing.expect(opened[c] and !closed[c]);
                    try testing.expectEqual(held[c], e.a);
                },
                .lost => {
                    try testing.expect(opened[c] and !closed[c]);
                    try testing.expectEqual(held[c], e.a);
                    closed[c] = true;
                },
                .end => {
                    try testing.expect(opened[c] and !closed[c]);
                    try testing.expectEqual(held[c], e.a);
                    closed[c] = true;
                },
            }
        }
        // LinesOnce: no line of a source is there twice, whatever count it is in, unless the link
        // lost, repeated or swapped a frame: the recorder then ends the count at what it holds,
        // and cannot tell the source of its lines.
        if (w.faults == 0) for (log.entries[0..log.len], 0..) |e, i| {
            // Only a line has a number of its own among its process's.
            if (e.id == 0) continue;
            for (log.entries[0..i]) |o| try testing.expect(o.b != e.b or o.id != e.id);
        };
        // A number the source let go of is in the durable log for good: a line, or a gap that
        // shows it missing.
        if (w.src.count != 0) try testing.expect(log.accounted(w.src.count, log.durable).held >= w.src.acked);
    }
};

const Explorer = struct {
    visited: std.AutoHashMapUnmanaged(u64, void) = .empty,
    states: u64 = 0,
    depth_max: usize = 0,
    fields: [4096]u8 = undefined,
    /// The actions taken to reach the state explored, printed when a property fails there.
    path: [path_max]u8 = undefined,
    /// Whether a failure is printed: not for a planted fault, which must fail.
    quiet: bool = false,

    fn explore(x: *Explorer, gpa: std.mem.Allocator, w: *const World, depth: usize) !void {
        const gop = try x.visited.getOrPut(gpa, w.hash());
        if (gop.found_existing) return;
        x.states += 1;
        x.depth_max = @max(x.depth_max, depth);
        x.liveness(w) catch |err| return x.failed(err, depth, "liveness");
        var next: World = undefined;
        var i: usize = 0;
        while (true) : (i += 1) {
            const taken = (x.step(w, i, &next) catch |err| {
                x.path[depth] = @intCast(i);
                return x.failed(err, depth + 1, "step");
            }) orelse break;
            if (!taken) continue;
            x.path[depth] = @intCast(i);
            next.check(w) catch |err| return x.failed(err, depth + 1, "safety");
            try x.explore(gpa, &next, depth + 1);
        }
    }

    fn failed(x: *const Explorer, err: anyerror, depth: usize, what: []const u8) anyerror {
        if (x.quiet) return err;
        std.debug.print("{s} fails after the actions {any}\n", .{ what, x.path[0..depth] });
        return err;
    }

    /// Action `i` from `w` into `next`: null past the last action, false when it is not
    /// enabled.
    fn step(x: *Explorer, w: *const World, i: usize, next: *World) !?bool {
        const ws = &w.src;
        const w_fault_free = w.faults == 0;
        switch (i) {
            0 => if (w.to_rec.len == 0) return false,
            1 => {},
            2 => if (w.to_src.len == 0) return false,
            3 => if (!ws.alive or !ws.connected or ws.said_hello or ws.done) return false,
            4 => if (!ws.alive or ws.count == 0 or ws.before + ws.produced >= lines_per_count or ws.ended) return false,
            5 => if (!ws.alive or !ws.connected or !ws.said_hello or ws.waiting or ws.count == 0 or ws.sent >= ws.produced) return false,
            6 => if (!ws.alive or !ws.connected or !ws.said_hello or ws.waiting or ws.count == 0 or ws.sent != ws.produced or ws.heartbeats >= 1 or ws.ended) return false,
            7 => if (!ws.alive or !ws.connected or !ws.said_hello or ws.waiting or ws.count == 0 or ws.before + ws.produced != lines_per_count or ws.sent != ws.produced or ws.ended) return false,
            8 => if (w.ticks >= 1) return false,
            9, 10 => if (!w_fault_free or w.to_rec.len == 0) return false,
            11 => if (!w_fault_free or w.to_rec.len < 2) return false,
            12, 13 => if (!w_fault_free or w.to_src.len == 0) return false,
            14 => if (!w_fault_free or !ws.alive or ws.count == 0 or ws.before + ws.produced >= lines_per_count or ws.ended) return false,
            15 => if (!w_fault_free or !ws.alive) return false,
            16 => if (ws.alive) return false,
            17 => {
                const o = w.counts.openOf(test_origin) orelse return false;
                if (ws.alive and o.process == ws.process) return false;
            },
            18, 19, 23, 24, 25, 26 => {
                if (w.crashes >= 1) return false;
                const keep = switch (i) {
                    18 => w.log.durable,
                    19 => w.log.len,
                    else => w.log.durable + (i - 22),
                };
                if (i == 19 and keep == w.log.durable) return false;
                if (i >= 23 and keep >= w.log.len) return false;
            },
            20 => if (w.breaks >= 1) return false,
            21 => if (!ws.alive or ws.connected) return false,
            22 => {
                const waits = ws.waiting or (ws.ended and !ws.done);
                if (!ws.alive or !ws.connected or !waits or w.to_src.len > 0 or w.to_rec.len > 0) return false;
            },
            27 => if (w.fails >= 1 or w.log.len == w.log.durable) return false,
            else => return null,
        }
        next.copyActive(w, &x.fields);
        const n = next;
        const s = &n.src;
        switch (i) {
            // The recorder takes the first frame on its link.
            0 => try x.deliver(n, n.to_rec.pop()),
            // A flush, and the answers it makes.
            1 => {
                var buf: [replies_max]Reply = undefined;
                var replies: Replies = .initBuffer(&buf);
                try n.counts.flush(&replies);
                if (replies.items.len == 0 and n.log.durable == w.log.durable) return false;
                for (replies.items) |r| {
                    // AckImpliesDurable: every number answered is in the durable log.
                    const m: MReply = switch (r.what) {
                        .welcome => |v| .{ .tag = .welcome, .count = v.count, .last = v.last_held, .process = v.process },
                        .ack => |v| .{ .tag = .ack, .count = v.count, .last = v.last },
                        .ended => |v| .{ .tag = .ended, .count = v.count, .last = v.last },
                        .stale => |v| .{ .tag = .stale, .count = v.count, .last = 0 },
                    };
                    switch (m.tag) {
                        .welcome, .ack, .ended => try testing.expect(n.log.accounted(m.count, n.log.durable).held >= m.last),
                        .stale => {},
                    }
                    switch (m.tag) {
                        .ended => try testing.expect(n.log.accounted(m.count, n.log.durable).closed),
                        .welcome, .ack, .stale => {},
                    }
                    if (n.src.connected) n.to_src.push(m);
                }
            },
            // The source takes the first answer on its link.
            2 => {
                const r = n.to_src.pop();
                if (!s.alive) return true;
                srcTake(s, r);
            },
            // The source says hello: a new count, or the one it holds, after a break.
            3 => {
                n.to_rec.push(.{ .tag = .hello, .process = s.process, .resume_count = s.count });
                s.said_hello = true;
                s.waiting = true;
            },
            // The source produces its next line, kept until acknowledged.
            4 => s.produced += 1,
            // The source sends its next line.
            5 => {
                s.sent += 1;
                if (s.flooded & (@as(u8, 1) << @intCast(s.sent)) != 0) return true;
                n.to_rec.push(.{ .tag = .line, .count = s.count, .n = s.sent, .process = s.process, .id = s.before + s.sent });
            },
            // The source, with nothing new, sends its last number.
            6 => {
                s.heartbeats += 1;
                n.to_rec.push(.{ .tag = .heartbeat, .count = s.count, .n = s.produced });
            },
            // The source ends its count with its final number.
            7 => {
                s.ended = true;
                s.end_sent = true;
                n.to_rec.push(.{ .tag = .end, .count = s.count, .n = s.produced });
            },
            // Awake time passes with nothing sent: a silence.
            8 => {
                n.ticks += 1;
                n.now += 10;
                try n.counts.tick(n.now);
            },
            // Faults, one in all: a frame lost, repeated or swapped, either way; a flood; the
            // source's process ending.
            9 => {
                n.faults += 1;
                n.to_rec.remove(0);
            },
            10 => {
                n.faults += 1;
                n.to_rec.push(n.to_rec.items[0]);
            },
            11 => {
                n.faults += 1;
                std.mem.swap(MFrame, &n.to_rec.items[0], &n.to_rec.items[1]);
            },
            12 => {
                n.faults += 1;
                n.to_src.remove(0);
            },
            13 => {
                n.faults += 1;
                n.to_src.push(n.to_src.items[0]);
            },
            14 => {
                n.faults += 1;
                s.produced += 1;
                s.flooded |= @as(u8, 1) << @intCast(s.produced);
            },
            15 => {
                n.faults += 1;
                s.alive = false;
                n.to_src.len = 0;
            },
            // The source's process, dead, is started again: a new process.
            16 => s.* = .{ .process = s.process + 1 },
            // The recorder notices that the process of an open count ended.
            17 => try n.counts.died(test_origin),
            // The recorder crashes, keeping what was durable and then none, all, or each strict
            // part of what followed: a crash between the writes of one action (a count lost and
            // the next opened, a gap and the line after it, a gap and the end) among them. It
            // starts again from its log.
            18, 19, 23, 24, 25, 26 => {
                const keep = switch (i) {
                    18 => n.log.durable,
                    19 => n.log.len,
                    else => n.log.durable + (i - 22),
                };
                n.crashes += 1;
                n.log.len = keep;
                n.log.durable = keep;
                const planted = n.counts.planted;
                n.counts = MC.init(&n.log, &x.fields, 10);
                n.counts.planted = planted;
                for (n.log.entries[0..n.log.len]) |e| n.counts.recover(recoveredOfModel(e));
                n.counts.keep();
                breakLink(n);
            },
            // The connection breaks.
            20 => {
                n.breaks += 1;
                breakLink(n);
            },
            // The source, after a break, connects again.
            21 => s.connected = true,
            // The source's wait for a welcome, or for its end to be acknowledged, ends: it says
            // hello again.
            22 => {
                s.waiting = true;
                n.to_rec.push(.{ .tag = .hello, .process = s.process, .resume_count = s.count });
            },
            // A flush fails, and takes back what was not durable: nothing is answered, and the
            // source's link is closed, as `record_server` does.
            27 => {
                n.fails += 1;
                n.log.fails = true;
                var buf: [replies_max]Reply = undefined;
                var replies: Replies = .initBuffer(&buf);
                try testing.expectError(error.FlushFailed, n.counts.flush(&replies));
                try testing.expectEqual(0, replies.items.len);
                breakLink(n);
            },
            else => unreachable,
        }
        return true;
    }

    fn deliver(x: *Explorer, n: *World, f: MFrame) !void {
        _ = x;
        switch (f.tag) {
            .hello => {
                const before = n.counts.next_count;
                try n.counts.hello(test_origin, f.process, 1, if (f.resume_count == 0) null else f.resume_count, n.now);
                if (n.counts.next_count != before) {
                    // Out of count ids: counts opened without end, past the test's bounds.
                    if (before >= n.opener.len) return error.TestUnexpectedResult;
                    n.opener[@intCast(before)] = f.process;
                }
            },
            .line => {
                var buf: [48]u8 = undefined;
                const text = try std.fmt.bufPrint(&buf, "{{\"p\":{d},\"l\":{d}}}", .{ f.process, f.id });
                try n.counts.line(test_origin, f.count, f.n, "tool_call", text, n.now);
            },
            .heartbeat => try n.counts.heartbeat(test_origin, f.count, f.n, n.now),
            .end => try n.counts.end(test_origin, f.count, f.n, n.now),
        }
    }

    /// With no fault from here on, every path ends with every number produced in the log, every
    /// silence settled and every count of a dead process closed (L1, L2, L3); and with no fault
    /// since the start, with no gap at all and every line acknowledged
    /// (`LinesDurableIfNoFault`).
    fn liveness(x: *Explorer, w: *const World) !void {
        var worlds: [2]World = undefined;
        var cur: usize = 0;
        worlds[0].copyActive(w, &x.fields);
        worlds[0].faults = 1;
        worlds[0].breaks = 1;
        worlds[0].crashes = 1;
        worlds[0].ticks = 1;
        worlds[0].fails = 1;
        var rounds: usize = 0;
        while (rounds < 64) : (rounds += 1) {
            var moved = false;
            // A fair order: the recorder, then the source, then the recorder's notices.
            for ([_]usize{ 0, 1, 2, 21, 3, 22, 4, 5, 7, 16, 17 }) |a| {
                const n = &worlds[cur];
                const next = &worlds[cur ^ 1];
                if ((try x.step(n, a, next)) orelse false) {
                    next.check(n) catch |err| {
                        std.debug.print("safety fails in the drain at action {d}\n", .{a});
                        return err;
                    };
                    cur ^= 1;
                    moved = true;
                }
            }
            if (!moved) break;
        }
        const n = &worlds[cur];
        try x.checkWant(rounds < 64, "the drain ends");
        const s = &n.src;
        // L1: the source's count ended, every number of it in the log: a line, an exact gap, or
        // the gap of unknown size an unclean end leaves.
        try x.checkWant(s.done, "the source is done");
        const acc = n.log.accounted(s.count, n.log.durable);
        try x.checkWant(acc.closed, "its count closed");
        try x.checkWant(acc.lost or s.before + acc.held == lines_per_count, "every number accounted");
        // L3: no count of a process that ended is left open, and L2: no line of a count is
        // left after its last silence unsettled. A count left open is an empty one of the
        // running process, which a repeated hello opened: its next hello takes it up.
        if (n.counts.openOf(test_origin)) |o| {
            try x.checkWant(o.held == 0 and s.alive and o.process == s.process, "no count open but an empty one of the running process");
        }
        if (w.faults == 0) {
            // LinesDurableIfNoFault: only lines and marks, no gap; every line acknowledged.
            for (n.log.entries[0..n.log.len]) |e| switch (e.tag) {
                .gap, .lost => {
                    // A recorder crash or a break that lost no line never makes a gap.
                    return error.TestUnexpectedResult;
                },
                .open, .line, .silence, .end => {},
            };
        }
    }

    fn checkWant(x: *const Explorer, ok: bool, what: []const u8) !void {
        if (ok) return;
        if (!x.quiet) std.debug.print("not so: {s}\n", .{what});
        return error.TestUnexpectedResult;
    }
};

fn want(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("not so: {s}\n", .{what});
    return error.TestUnexpectedResult;
}

fn breakLink(n: *World) void {
    n.to_rec.len = 0;
    n.to_src.len = 0;
    n.src.connected = false;
    n.src.said_hello = false;
    n.src.waiting = false;
}

fn srcTake(s: *Src, r: MReply) void {
    switch (r.tag) {
        .welcome => {
            if (!s.waiting or r.process != s.process) return;
            s.waiting = false;
            if (s.count != r.count) {
                // A new count: what was produced before belonged to none.
                s.* = .{ .process = s.process, .count = r.count, .connected = s.connected, .said_hello = true, .heartbeats = s.heartbeats };
                return;
            }
            // Sends again from the next number the recorder does not hold, and its end after
            // them.
            s.sent = r.last;
            s.ended = false;
            s.acked = @max(s.acked, r.last);
        },
        .ack => if (s.count == r.count) {
            s.acked = @max(s.acked, r.last);
        },
        .ended => if (s.count == r.count) {
            // Every line of it is kept: the source has nothing more to ask.
            s.done = true;
            s.waiting = false;
        },
        .stale => if (s.count == r.count) {
            // As the helper does (`managed_record`): with no line kept, an end sent is enough; the
            // lines kept, those not acknowledged, go in a new count, numbered from 1.
            if (s.end_sent and s.acked == s.produced) {
                s.done = true;
                s.waiting = false;
            } else s.* = .{
                .process = s.process,
                .connected = s.connected,
                .heartbeats = s.heartbeats,
                .before = s.before + s.acked,
                .produced = s.produced - s.acked,
                .flooded = std.math.shr(u8, s.flooded, s.acked) & 0xfe,
            };
        },
    }
}

fn recoveredOfModel(e: ModelLog.MEntry) Recovered {
    return switch (e.tag) {
        .open => .{ .open = .{ .count = e.count, .origin = test_origin, .process = e.a, .version = 1 } },
        .line => .{ .held = .{ .count = e.count, .last = e.a } },
        .gap => .{ .held = .{ .count = e.count, .last = e.a + e.b - 1 } },
        .silence => .{ .held = .{ .count = e.count, .last = e.a } },
        .end => .{ .ended = .{ .count = e.count, .last = e.a } },
        .lost => .{ .closed = e.count },
    };
}

test "RavineRecordCounts, bounded and exhaustive: every path of a source and the recorder over a lossy link, with faults, crashes and a break, keeps every property at every step" {
    const shard_count = 64;
    const Shard = struct {
        mutex: sys.Mutex = .{},
        map: std.AutoHashMapUnmanaged(u64, void) = .empty,

        fn claim(self: *@This(), alloc: std.mem.Allocator, h: u64) !bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            const gop = try self.map.getOrPut(alloc, h);
            return !gop.found_existing;
        }
    };
    const Seed = struct {
        w: World,
        depth: usize,
        path: [path_max]u8 = undefined,
    };

    var shards: [shard_count]Shard = @splat(.{});
    defer for (&shards) |*sh| sh.map.deinit(testing.allocator);

    const seed_x = try testing.allocator.create(Explorer);
    defer testing.allocator.destroy(seed_x);
    seed_x.* = .{};

    var root: World = .{ .counts = undefined };
    root.counts = MC.init(&root.log, &seed_x.fields, 10);
    root.fix(&seed_x.fields);

    var queue: std.ArrayList(Seed) = .empty;
    defer queue.deinit(testing.allocator);
    _ = try shards[root.hash() & (shard_count - 1)].claim(testing.allocator, root.hash());
    seed_x.states += 1;
    seed_x.liveness(&root) catch |err| return seed_x.failed(err, 0, "liveness");
    try queue.append(testing.allocator, .{ .w = root, .depth = 0 });

    var q_head: usize = 0;
    var next_w: World = undefined;
    while (q_head < queue.items.len and queue.items.len - q_head < 256) {
        const cur = queue.items[q_head];
        q_head += 1;
        @memcpy(seed_x.path[0..cur.depth], cur.path[0..cur.depth]);
        var cur_w = cur.w;
        cur_w.fix(&seed_x.fields);
        var i: usize = 0;
        while (true) : (i += 1) {
            const taken = (seed_x.step(&cur_w, i, &next_w) catch |err| {
                seed_x.path[cur.depth] = @intCast(i);
                return seed_x.failed(err, cur.depth + 1, "step");
            }) orelse break;
            if (!taken) continue;
            seed_x.path[cur.depth] = @intCast(i);
            next_w.check(&cur_w) catch |err| return seed_x.failed(err, cur.depth + 1, "safety");
            const h = next_w.hash();
            if (!try shards[h & (shard_count - 1)].claim(testing.allocator, h)) continue;
            seed_x.states += 1;
            seed_x.depth_max = @max(seed_x.depth_max, cur.depth + 1);
            next_w.fix(&seed_x.fields);
            seed_x.liveness(&next_w) catch |err| return seed_x.failed(err, cur.depth + 1, "liveness");
            var next_seed: Seed = .{ .w = next_w, .depth = cur.depth + 1 };
            @memcpy(next_seed.path[0 .. cur.depth + 1], seed_x.path[0 .. cur.depth + 1]);
            try queue.append(testing.allocator, next_seed);
        }
    }

    const remaining = queue.items[q_head..];
    var total_states = seed_x.states;
    var depth_max = seed_x.depth_max;

    if (remaining.len > 0) {
        const workers_max = 16;
        const cpus = std.Thread.getCpuCount() catch 4;
        const n_workers = @min(workers_max, @min(remaining.len, @max(cpus, @as(usize, 1))));
        var next_seed: std.atomic.Value(usize) = .init(0);
        var abort: std.atomic.Value(bool) = .init(false);

        const Worker = struct {
            ex: Explorer = .{},
            frames: []World = &.{},
            shards: *[shard_count]Shard,
            seeds: []const Seed,
            next_seed: *std.atomic.Value(usize),
            abort: *std.atomic.Value(bool),
            err: ?anyerror = null,

            fn dfs(self: *@This(), state: *const World, depth: usize) anyerror!void {
                if (self.abort.load(.monotonic)) return;
                self.ex.depth_max = @max(self.ex.depth_max, depth);
                self.ex.liveness(state) catch |err| return self.ex.failed(err, depth, "liveness");
                if (depth + 1 >= self.frames.len) return error.TestUnexpectedResult;
                const next = &self.frames[depth + 1];
                var i: usize = 0;
                while (true) : (i += 1) {
                    const taken = (self.ex.step(state, i, next) catch |err| {
                        self.ex.path[depth] = @intCast(i);
                        return self.ex.failed(err, depth + 1, "step");
                    }) orelse break;
                    if (!taken) continue;
                    self.ex.path[depth] = @intCast(i);
                    next.check(state) catch |err| return self.ex.failed(err, depth + 1, "safety");
                    const h = next.hash();
                    if (!try self.shards[h & (shard_count - 1)].claim(testing.allocator, h)) continue;
                    self.ex.states += 1;
                    try self.dfs(next, depth + 1);
                }
            }

            fn run(self: *@This()) void {
                while (!self.abort.load(.monotonic)) {
                    const idx = self.next_seed.fetchAdd(1, .monotonic);
                    if (idx >= self.seeds.len) return;
                    const s = &self.seeds[idx];
                    @memcpy(self.ex.path[0..s.depth], s.path[0..s.depth]);
                    self.frames[s.depth].copyActive(&s.w, &self.ex.fields);
                    self.dfs(&self.frames[s.depth], s.depth) catch |err| {
                        self.abort.store(true, .release);
                        self.err = err;
                        return;
                    };
                }
            }
        };

        const workers = try testing.allocator.alloc(Worker, n_workers);
        defer testing.allocator.free(workers);
        for (workers) |*w| {
            w.* = .{
                .frames = &.{},
                .shards = &shards,
                .seeds = remaining,
                .next_seed = &next_seed,
                .abort = &abort,
            };
        }
        defer for (workers) |*w| {
            if (w.frames.len > 0) testing.allocator.free(w.frames);
        };
        for (workers) |*w| {
            w.frames = try testing.allocator.alloc(World, path_max);
        }

        var threads: [workers_max]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (0..spawned) |i| threads[i].join();
        for (0..n_workers) |i| {
            threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
            spawned += 1;
        }
        for (0..spawned) |i| threads[i].join();
        spawned = 0;

        for (workers) |*w| {
            if (w.err) |err| return err;
            total_states += w.ex.states;
            depth_max = @max(depth_max, w.ex.depth_max);
        }
    }

    // The bounds reach far enough to matter: states and depth in the range of the TLA+ trial's.
    try testing.expect(total_states > 10_000);
    try testing.expect(depth_max > 20);
}

test "RavineRecordCounts: the exhaustive test catches each fault planted in the recorder" {
    const cases = std.enums.values(Planted);
    const workers_max = 16;
    const cpus = std.Thread.getCpuCount() catch 4;
    const n_workers = @min(workers_max, @min(cases.len, @max(cpus, @as(usize, 1))));
    var next_idx: std.atomic.Value(usize) = .init(0);

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        uncaught: ?Planted = null,
        err: ?anyerror = null,

        fn run(self: *@This(), all: []const Planted, next: *std.atomic.Value(usize)) void {
            const gpa = self.dbg.allocator();
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= all.len) return;
                const planted = all[idx];
                const x = gpa.create(Explorer) catch |err| {
                    self.err = err;
                    return;
                };
                defer gpa.destroy(x);
                x.* = .{ .quiet = true };
                defer x.visited.deinit(gpa);
                var w: World = .{ .counts = undefined };
                w.counts = MC.init(&w.log, &x.fields, 10);
                w.counts.planted = planted;
                w.fix(&x.fields);
                const run_err = if (x.explore(gpa, &w, 0)) |_| {
                    self.uncaught = planted;
                    return;
                } else |err| err;
                switch (run_err) {
                    // A log that fills is the bounds of the test, never a fault caught.
                    error.TestUnexpectedResult, error.TestExpectedEqual => {},
                    else => {
                        self.err = run_err;
                        return;
                    },
                }
            }
        }
    };

    var workers: [workers_max]Worker = @splat(.{});
    var threads: [workers_max]std.Thread = undefined;
    var spawned: usize = 0;
    var deinited = false;
    defer {
        for (0..spawned) |i| threads[i].join();
        if (!deinited) {
            for (0..n_workers) |i| _ = workers[i].dbg.deinit();
        }
    }
    for (0..n_workers) |i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{ &workers[i], cases, &next_idx });
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;

    deinited = true;
    var leaked = false;
    for (0..n_workers) |i| {
        if (workers[i].dbg.deinit() == .leak) leaked = true;
    }
    if (leaked) return error.MemoryLeak;
    for (workers[0..n_workers]) |w| {
        if (w.uncaught) |planted| {
            std.debug.print("the planted fault {t} was not caught\n", .{planted});
            return error.TestUnexpectedResult;
        }
        if (w.err) |err| return err;
    }
}

const SimSys = io.sim_sys.SimSys;
const sys = io.sys;

/// A source's session with the recorder on a real scope, on a simulated machine: a hello, then
/// lines `1..lines` with one missing, a heartbeat and the end, every frame through `decode`.
const ScopeRun = struct {
    const lines = 6;
    const missing = 4;

    /// The count written in, the last number of it acknowledged durable, and whether its end
    /// was.
    count: u64 = 0,
    acked: u64 = 0,
    ended: bool = false,
    fields: [8192]u8 = undefined,

    fn run(r: *ScopeRun, ops: *const sys.Sys) !void {
        var scope = try recorder.Scope.openWithSys(testing.allocator, ops, "/rec/c1", 1);
        defer scope.close();
        var log: ScopeLog = .{ .scope = &scope, .guard = null };
        var c = Counts(ScopeLog).init(&log, &r.fields, 1000);
        try log.recover(testing.allocator, &c);
        var buf: [replies_max]Reply = undefined;
        var replies: Replies = .initBuffer(&buf);
        var frame_buf: [256]u8 = undefined;
        const origin: Origin = .{ .inside_report = .probe };
        // A source that started before keeps its count: it takes it up.
        const resume_count: ?u64 = if (c.openOf(origin)) |o| o.count else null;
        try c.frame(origin, try encode(&frame_buf, .{ .hello = .{ .process = 7, .version = 3, .resume_count = resume_count } }), 0);
        try c.flush(&replies);
        const welcome = replies.items[0].what.welcome;
        if (welcome.count != r.count) r.* = .{ .count = welcome.count };
        var n = welcome.last_held + 1;
        while (n <= lines) : (n += 1) {
            if (n == missing) continue;
            var fbuf: [64]u8 = undefined;
            const fields = try std.fmt.bufPrint(&fbuf, "{{\"text\":\"line {d}\",\"size\":{d}}}", .{ n, n * 10 });
            try c.frame(origin, try encode(&frame_buf, .{ .line = .{ .count = welcome.count, .n = n, .kind = "tool_call", .fields = fields } }), n);
            if (n % 2 == 0) try r.take(&c, &replies);
        }
        try c.frame(origin, try encode(&frame_buf, .{ .heartbeat = .{ .count = welcome.count, .last = lines } }), lines + 1);
        try c.frame(origin, try encode(&frame_buf, .{ .end = .{ .count = welcome.count, .last = lines } }), lines + 2);
        try r.take(&c, &replies);
    }

    fn take(r: *ScopeRun, c: *Counts(ScopeLog), replies: *Replies) !void {
        replies.clearRetainingCapacity();
        try c.flush(replies);
        for (replies.items) |rep| switch (rep.what) {
            .ack => |a| r.acked = @max(r.acked, a.last),
            .ended => |e| {
                r.acked = @max(r.acked, e.last);
                r.ended = true;
            },
            .welcome, .stale => {},
        };
    }

    /// The scope holds every number acknowledged, each once: a line or the gap of the one
    /// missing; and the end once acknowledged.
    fn check(r: *const ScopeRun, ops: *const sys.Sys) !void {
        // A start: it makes the scope when a failure came before it was made, and cuts what a
        // stop left after its head.
        {
            var scope = try recorder.Scope.openWithSys(testing.allocator, ops, "/rec/c1", 1);
            defer scope.close();
            try expectCountsOfEveryLine(&scope, scope.standing.?);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        _ = try recorder.queryWithSys(testing.allocator, ops, "/rec/c1", 1, .{}, &out);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        // Each number, by count.
        var seen: [4][lines + 1]u8 = @splat(@splat(0));
        var ends: [4]usize = @splat(0);
        var it = std.mem.splitScalar(u8, out.items, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            const rec = (try recoveredOf(arena.allocator(), l)) orelse continue;
            switch (rec) {
                .held => |h| {
                    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), l, .{});
                    const in = &seen[@intCast(h.count)];
                    if (v.object.get("first")) |first| {
                        var k: u64 = @intCast(first.integer);
                        while (k <= h.last) : (k += 1) in[@intCast(k)] += 1;
                    } else {
                        in[@intCast(h.last)] += 1;
                        // A source's line is the report it is: its source, inside.
                        try testing.expectEqualStrings("report", v.object.get("is").?.string);
                    }
                },
                .ended => |e| ends[@intCast(e.count)] += 1,
                .closed => |c| ends[@intCast(c)] += 1,
                .open => {},
            }
        }
        for (seen, 0..) |in, count| for (in[1..], 1..) |times, k| {
            try want(times <= 1, "a number once at most");
            if (count == r.count and k <= r.acked) try want(times == 1, "a number acknowledged once");
        };
        for (ends) |e| try want(e <= 1, "a count ends once at most");
        if (r.ended) try want(ends[@intCast(r.count)] == 1, "an end acknowledged is there");
    }
};

test "counts on a scope: a failure or a crash at any call loses no number acknowledged, and the count is taken up again after it" {
    const total = blk: {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        const ops = sim.ops();
        var r: ScopeRun = .{};
        try r.run(&ops);
        const calls = sim.calls;
        try testing.expect(r.ended);
        try r.check(&ops);
        try sim.expectNoLeaks();
        break :blk calls;
    };
    for (1..total + 1) |k| for (std.enums.values(io.sim_sys.Effect)) |effect| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = k });
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        sim.fault = .{ .at = k, .effect = effect };
        const ops = sim.ops();
        var r: ScopeRun = .{};
        if (r.run(&ops)) |_| {} else |err| switch (err) {
            error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
            else => {
                std.debug.print("call {d} {t}: the run failed with {t}\n", .{ k, effect, err });
                return err;
            },
        }
        try testing.expect(sim.struck);
        sim.restart();
        r.check(&ops) catch |err| {
            std.debug.print("call {d} {t}: acknowledged {d}, the scope does not hold it once: {t}\n", .{ k, effect, r.acked, err });
            return err;
        };
        // The source takes its count up again and ends it: every number is in the scope once.
        r.run(&ops) catch |err| {
            std.debug.print("call {d} {t}: the run after the start failed with {t}\n", .{ k, effect, err });
            return err;
        };
        try testing.expect(r.ended);
        try r.check(&ops);
        try sim.expectNoLeaks();
    };
}

test "counts on a scope: hostile frames never write a number twice, and every line written reads" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    var log: ScopeLog = .{ .scope = &scope, .guard = null };
    var fields: [16384]u8 = undefined;
    var c = Counts(ScopeLog).init(&log, &fields, 5);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rand = prng.random();
    var frame_buf: [512]u8 = undefined;
    var replies_buf: [replies_max]Reply = undefined;
    for (0..4000) |i| {
        const origin = Origin.ofIndex(rand.uintLessThan(usize, origins_max));
        var bytes: []u8 = undefined;
        switch (rand.uintLessThan(u8, 4)) {
            // Bytes at random.
            0 => {
                bytes = frame_buf[0..rand.uintAtMost(usize, 64)];
                rand.bytes(bytes);
            },
            // A frame that reads, with numbers near the ones open: repeated, skipped, stale.
            1, 2 => {
                const count = if (c.openOf(origin)) |o| o.count + rand.uintAtMost(u64, 1) else rand.uintAtMost(u64, 3) + 1;
                const held = if (c.openOf(origin)) |o| o.held else 0;
                const n = (held + rand.uintAtMost(u64, 3)) -| 1;
                const kinds = [_][]const u8{ "tool_call", "gap", "mark", "Tool", "x" };
                const texts = [_][]const u8{ "{}", "{\"text\":\"a\"}", "{\"seq\":1}", "[1]", "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"f\":{\"g\":{\"h\":{\"i\":{}}}}}}}}}}", "{\"n\":1e999}", "{\"a\":1,\"a\":2}", "{\"x\":\"\\u0000\"}" };
                const f: Frame = switch (rand.uintLessThan(u8, 5)) {
                    0 => .{ .hello = .{ .process = rand.uintAtMost(u64, 3), .version = 1, .resume_count = if (rand.boolean()) count else null } },
                    1, 2 => .{ .line = .{ .count = count, .n = n + 1, .kind = kinds[rand.uintLessThan(usize, kinds.len)], .fields = texts[rand.uintLessThan(usize, texts.len)] } },
                    3 => .{ .heartbeat = .{ .count = count, .last = n } },
                    else => .{ .end = .{ .count = count, .last = n + 1 } },
                };
                bytes = encode(&frame_buf, f) catch continue;
            },
            // A frame that reads, cut short or grown by a byte.
            else => {
                const f: Frame = .{ .heartbeat = .{ .count = 1, .last = 1 } };
                const whole = try encode(&frame_buf, f);
                bytes = if (rand.boolean()) whole[0 .. whole.len - 1] else frame_buf[0 .. whole.len + 1];
            },
        }
        try c.frame(origin, bytes, i);
        if (rand.uintLessThan(u8, 8) == 0) try c.died(origin);
        if (rand.uintLessThan(u8, 16) == 0) try c.tick(i + 10);
        var replies: Replies = .initBuffer(&replies_buf);
        try c.flush(&replies);
    }
    try testing.expect(c.violations > 0);
    // Every line reads, and no count holds a number twice or out of order.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var held: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer held.deinit(testing.allocator);
    var lines: usize = 0;
    var read_once: usize = 0;
    var it = std.mem.splitScalar(u8, out.items, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        lines += 1;
        // The same said of a line whether the chain read it or it is read again here.
        const head = try recorder.segment.parseLineHead(arena.allocator(), l);
        const whole = try recoveredOf(arena.allocator(), l);
        try testing.expectEqualDeep(whole, try saidOfCounts(arena.allocator(), &.{
            .at = undefined,
            .time_ns = 0,
            .kind = undefined,
            .read_whole = head.read_whole,
            .counted = head.counted,
            .kind_name = head.kind,
            .bytes = l,
        }));
        if (head.read_whole and head.counted != null) read_once += 1;
        switch (whole orelse continue) {
            .open => |o| try held.put(testing.allocator, o.count, 0),
            .held => |h| {
                const before = held.get(h.count).?;
                try testing.expect(h.last > before);
                try held.put(testing.allocator, h.count, h.last);
            },
            .ended, .closed => {},
        }
    }
    try testing.expect(lines > 100);
    try testing.expect(read_once > 0);
    try testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
}

test "counts on a scope: a source's text passes through the filter, and a name that holds a secret's value is refused" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    const words: search.Words = .{ .words = &.{.{ "hunter2", "ravine-secret-1" }} };
    var log: ScopeLog = .{ .scope = &scope, .guard = words.guard(testing.allocator) };
    var fields: [4096]u8 = undefined;
    var c = Counts(ScopeLog).init(&log, &fields, 5);
    const origin: Origin = .{ .outside_fact = .boundary };
    try c.hello(origin, 1, 1, null, 0);
    try c.line(origin, 1, 1, "host_reached", "{\"host\":\"hunter2.example\",\"list\":[\"x hunter2\",{\"k\":\"hunter2\"}],\"bytes\":3}", 1);
    try testing.expectEqual(@as(u64, 0), c.violations);
    try c.line(origin, 1, 2, "host_reached", "{\"hunter2\":1}", 2);
    try testing.expectEqual(@as(u64, 1), c.violations);
    var buf: [replies_max]Reply = undefined;
    var replies: Replies = .initBuffer(&buf);
    try c.flush(&replies);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"host\":\"ravine-secret-1.example\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"bytes\":3") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\"") != null);
}

test "counts on a scope: a secret's value is taken out of a name held as its bytes, or escaped, and the line says the name is escaped" {
    // A value of letters, and one with a byte that is no character and a backslash.
    const words: search.Words = .{ .words = &.{ .{ "hunter2", "PLACE" }, .{ "k\xfe\\y", "PLACE" } } };
    var b: Bench = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    try b.open(words.guard(testing.allocator));
    defer b.close();
    const origin: Origin = .{ .outside_fact = .disk_tap };
    try b.c.hello(origin, 1, 1, null, 0);
    // What a source sends, and what the record holds of it.
    const lines = [_]struct { []const u8, []const u8 }{
        // `/hunter2\xff`, then with a backslash of its own.
        .{ "{\"path\":[47,104,117,110,116,101,114,50,255],\"size\":3}", "\"path\":\"/PLACE\\\\xff\",\"path_escaped\":true,\"size\":3}" },
        .{ "{\"path\":[92,104,117,110,116,101,114,50,255]}", "\"path\":\"\\\\\\\\PLACE\\\\xff\",\"path_escaped\":true}" },
        // One argument of several.
        .{ "{\"argv\":[\"rm\",[104,117,110,116,101,114,50,255],[97,255]]}", "\"argv\":[\"rm\",\"PLACE\\\\xff\",[97,255]],\"argv_escaped\":true}" },
        .{ "{\"o\":{\"path\":[104,117,110,116,101,114,50]}}", "\"o\":{\"path\":\"PLACE\",\"path_escaped\":true}}" },
        // Escaped by the helper: the value is there as it is, or only as the bytes it stands for.
        .{ "{\"path\":\"/hunter2\\\\xff\",\"path_escaped\":true}", "\"path\":\"/PLACE\\\\xff\",\"path_escaped\":true}" },
        // The other names of a file that has several.
        .{ "{\"also\":[{\"path\":\"/a\"},{\"path\":\"/hunter2\\\\xff\",\"path_escaped\":true}]}", "\"also\":[{\"path\":\"/a\"},{\"path\":\"/PLACE\\\\xff\",\"path_escaped\":true}]}" },
        .{ "{\"path\":\"/k\\\\xfe\\\\\\\\y\",\"path_escaped\":true}", "\"path\":\"/PLACE\",\"path_escaped\":true}" },
        .{ "{\"path\":\"/hunter2k\\\\xfe\\\\\\\\y\",\"path_escaped\":true}", "\"path\":\"/PLACEPLACE\",\"path_escaped\":true}" },
        // No value in it, and numbers that are no text.
        .{ "{\"path\":[47,97,255],\"ports\":[22,8080],\"none\":[]}", "\"path\":[47,97,255],\"ports\":[22,8080],\"none\":[]}" },
        .{ "{\"n\":[104,117,110,116,101,114,50,256]}", "\"n\":[104,117,110,116,101,114,50,256]}" },
    };
    for (lines, 1..) |line, n| try b.c.line(origin, 1, n, "file_change", line[0], 1);
    try testing.expectEqual(@as(u64, 0), b.c.violations);
    try b.scope.commit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
    var it = std.mem.tokenizeScalar(u8, out.items, '\n');
    // The line the count begins with.
    _ = it.next();
    for (lines) |line| {
        const got = it.next().?;
        testing.expect(std.mem.endsWith(u8, got, line[1])) catch |err| {
            std.debug.print("sent {s}\ngot {s}\n", .{ line[0], got });
            return err;
        };
    }
}

test "counts on a scope: a digest of a name is written under the recorder's key alone, so names stay apart and no guess of a value can be tried" {
    const words: search.Words = .{ .words = &.{.{ "hunter2", "PLACE" }} };
    const plain = struct {
        fn of(name: []const u8) [16]u8 {
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(name, &h, .{});
            return std.fmt.bytesToHex(h[0..8].*, .lower);
        }
    }.of;
    // A command whose last argument is not UTF-8, as its helper writes it: the digest is of all of
    // it, and every byte but the value is in the line.
    const argv = "curl\x00-u\x00admin:hunter2\x00caf\xe9";
    const given = plain(argv);
    const other = plain("/long/other");
    const keys = [_]?[32]u8{ @splat(1), @splat(1), @splat(2), null };
    var written: [keys.len][]const u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (&keys, &written) |*key, *digest| {
        var b: Bench = .{ .sim = .init(testing.allocator, .{}) };
        defer b.sim.deinit();
        b.sim.mkdirDurable("/rec");
        var guard = words.guard(testing.allocator);
        if (key.*) |*k| guard.name_key = k;
        try b.open(guard);
        defer b.close();
        const origin: Origin = .{ .outside_fact = .disk_tap };
        try b.c.hello(origin, 1, 1, null, 0);
        try b.c.line(origin, 1, 1, "process", try std.fmt.allocPrint(arena, "{{\"argv\":[\"curl\",\"-u\",\"admin:hunter2\",\"caf\\\\xe9\"],\"argv_escaped\":true,\"argv_digest\":\"{s}\"}}", .{&given}), 1);
        // No value in this one: its digest is keyed all the same.
        try b.c.line(origin, 1, 2, "file", try std.fmt.allocPrint(arena, "{{\"o\":{{\"path\":\"/long\",\"path_cut\":true,\"path_bytes\":11,\"path_digest\":\"{s}\"}},\"old_path_digest\":\"{s}\",\"name_digest\":7}}", .{ &other, &given }), 1);
        try b.scope.commit();
        var out: std.ArrayList(u8) = .empty;
        _ = try recorder.queryWithSys(arena, &b.ops, "/rec/c1", 1, .{}, &out);
        for ([_][]const u8{ "hunter2", &given, &other }) |not| try testing.expect(std.mem.indexOf(u8, out.items, not) == null);
        var it = std.mem.tokenizeScalar(u8, out.items, '\n');
        _ = it.next();
        const one = (try std.json.parseFromSliceLeaky(std.json.Value, arena, it.next().?, .{})).object;
        try testing.expectEqualStrings("admin:PLACE", one.get("argv").?.array.items[2].string);
        const two = (try std.json.parseFromSliceLeaky(std.json.Value, arena, it.next().?, .{})).object;
        try testing.expect(two.get("name_digest").? == .null);
        if (key.* == null) {
            try testing.expect(one.get("argv_digest").? == .null);
            digest.* = "";
            continue;
        }
        digest.* = one.get("argv_digest").?.string;
        try testing.expectEqual(@as(usize, 16), digest.len);
        // One name has one digest, in whichever field; another has another.
        try testing.expectEqualStrings(digest.*, two.get("old_path_digest").?.string);
        try testing.expect(!std.mem.eql(u8, digest.*, two.get("o").?.object.get("path_digest").?.string));
    }
    // The same key gives it again, another does not.
    try testing.expectEqualStrings(written[0], written[1]);
    try testing.expect(!std.mem.eql(u8, written[0], written[2]));
}

/// `got` holds the counts a reading of every line of `scope` gives.
fn expectCountsOfEveryLine(scope: *recorder.Scope, got: anytype) !void {
    const standing = scope.standing;
    scope.standing = null;
    defer scope.standing = standing;
    var log: ScopeLog = .{ .scope = scope, .guard = null };
    var fields: [0]u8 = undefined;
    var whole = Counts(ScopeLog).init(&log, &fields, 5);
    try log.recover(testing.allocator, &whole);
    if (@hasField(@TypeOf(got), "kept")) try testing.expectEqualDeep(whole.kept, got.kept);
    for (&whole.slots, got.slots) |*w, g| try testing.expectEqualDeep(w.*, g);
    try testing.expectEqual(whole.next_count, got.next_count);
}

test "a scope opened again has taken up what its lines say of its counts, and a hello reads only the lines since" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(0xc0);
    const rand = prng.random();
    var fields: [16384]u8 = undefined;
    var replies_buf: [replies_max]Reply = undefined;
    var ended: usize = 0;
    var open: usize = 0;
    for (0..60) |_| {
        var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(scope.next_seq - 1, scope.standing.?.upto);
        var log: ScopeLog = .{ .scope = &scope, .guard = null };
        var c = Counts(ScopeLog).init(&log, &fields, 5);
        const calls = sim.calls;
        try log.recover(testing.allocator, &c);
        try testing.expectEqual(calls, sim.calls);
        for (0..2) |again| {
            try expectCountsOfEveryLine(&scope, c);
            for (&c.slots) |*s| {
                if (s.open != null) open += 1;
                if (s.last_end != null) ended += 1;
            }
            if (again == 1) break;
            for (0..40) |i| {
                const origin = Origin.ofIndex(rand.uintLessThan(usize, origins_max));
                const at: struct { count: u64, held: u64 } = if (c.openOf(origin)) |o| .{ .count = o.count, .held = o.held } else .{ .count = 1, .held = 0 };
                switch (rand.uintLessThan(u8, 10)) {
                    0, 1 => try c.hello(origin, rand.uintAtMost(u64, 2), 1, if (rand.boolean()) at.count else null, i),
                    2 => try c.end(origin, at.count, at.held + rand.uintAtMost(u64, 2), i),
                    3 => try c.heartbeat(origin, at.count, at.held + rand.uintAtMost(u64, 2), i),
                    4 => try c.died(origin),
                    5 => try c.line(origin, at.count, at.held + 1, "tool_call", "{\"text\":\"a\\nb\"}", i),
                    else => try c.line(origin, at.count, at.held + 1 + rand.uintAtMost(u64, 1), "tool_call", "{\"size\":4}", i),
                }
            }
            var replies: Replies = .initBuffer(&replies_buf);
            try c.flush(&replies);
            // Another taker of the counts, after lines the scope did not read as it was opened.
            c = Counts(ScopeLog).init(&log, &fields, 5);
            try log.recover(testing.allocator, &c);
        }
    }
    try testing.expect(open > 50);
    try testing.expect(ended > 20);
}

test "a line that names a field twice does not keep its scope from opening, and a hello is refused for it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    const Fields = struct {
        names: []const []const u8,

        pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
            for (f.names) |name| {
                try jw.objectField(name);
                try jw.write(1);
            }
        }
    };
    {
        var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
        defer scope.close();
        for ([_][]const []const u8{ &.{"x"}, &.{ "x", "x" }, &.{"x"}, &.{"x"} }) |names| {
            try scope.append(1, "tool_call", .{ .outside_fact = .boundary }, Fields{ .names = names });
        }
        try scope.commit();
    }
    var scope = try recorder.Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(@as(u64, 5), scope.next_seq);
    try testing.expectEqual(null, scope.standing);
    var log: ScopeLog = .{ .scope = &scope, .guard = null };
    var fields: [0]u8 = undefined;
    var c = Counts(ScopeLog).init(&log, &fields, 5);
    try testing.expectError(error.Damaged, log.recover(testing.allocator, &c));
}

/// A scope of the simulated machine at `/rec/c1`, with its counts, the guard `guard` on every
/// string a source sends.
const Bench = struct {
    sim: SimSys,
    ops: sys.Sys = undefined,
    scope: recorder.Scope = undefined,
    log: ScopeLog = undefined,
    fields: [8 * frame_size_max]u8 = undefined,
    c: Counts(ScopeLog) = undefined,

    fn open(b: *Bench, guard: ?search.Guard) !void {
        b.ops = b.sim.ops();
        b.scope = try recorder.Scope.openWithSys(testing.allocator, &b.ops, "/rec/c1", 1);
        b.log = .{ .scope = &b.scope, .guard = guard };
        b.c = Counts(ScopeLog).init(&b.log, &b.fields, 1000);
        try b.log.recover(testing.allocator, &b.c);
    }

    fn close(b: *Bench) void {
        b.scope.close();
    }

    fn flush(b: *Bench) ![]const Reply {
        const S = struct {
            var buf: [replies_max]Reply = undefined;
        };
        var replies: Replies = .initBuffer(&S.buf);
        try b.c.flush(&replies);
        return replies.items;
    }

    /// Every stored line, each read as JSON with no field twice.
    fn expectLinesRead(b: *Bench) !usize {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
        var it = std.mem.splitScalar(u8, out.items, '\n');
        var n: usize = 0;
        while (it.next()) |l| {
            if (l.len == 0) continue;
            const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, l, .{ .duplicate_field_behavior = .@"error" });
            v.deinit();
            n += 1;
        }
        try testing.expectEqual(recorder.Outcome.intact, (try b.scope.verify()).outcome);
        return n;
    }
};

test "counts on a scope: numbers past 2^63 are taken up again after a start, so a count is never opened twice" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    try b.open(null);
    const origin: Origin = .{ .outside_fact = .boundary };
    const process: u64 = 0x8000_0000_0000_0007;
    const last: u64 = (1 << 63) + 5;
    try b.c.hello(origin, process, 1, null, 0);
    try b.c.line(origin, 1, 1, "host_reached", "{\"host\":\"a.example\"}", 1);
    try b.c.heartbeat(origin, 1, last, 2);
    _ = try b.flush();
    b.close();
    // A start: the count is open again, at its last number, for the same process.
    try b.open(null);
    defer b.close();
    const o = b.c.openOf(origin) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1), o.count);
    try testing.expectEqual(process, o.process);
    try testing.expectEqual(last, o.held);
    try testing.expectEqual(@as(u64, 2), b.c.next_count);
    // The source takes it up: welcomed at its last number, and a number in the gap is no line.
    try b.c.hello(origin, process, 1, 1, 3);
    const replies = try b.flush();
    try testing.expectEqual(last, replies[0].what.welcome.last_held);
    try b.c.line(origin, 1, 7, "host_reached", "{}", 4);
    try testing.expectEqual(@as(u64, 1), b.c.violations);
}

test "counts on a scope: a field whose name holds a secret's value is refused, and the record stays readable" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    const words: search.Words = .{ .words = &.{.{ "hunter2", "ravine-secret-1" }} };
    try b.open(words.guard(testing.allocator));
    defer b.close();
    const origin: Origin = .{ .outside_fact = .boundary };
    try b.c.hello(origin, 1, 1, null, 0);
    // Once filtered, the two names would be the same.
    try b.c.line(origin, 1, 1, "tool_call", "{\"Bearer hunter2\":1,\"Bearer ravine-secret-1\":2}", 1);
    try b.c.line(origin, 1, 2, "tool_call", "{\"a\":{\"x hunter2\":1}}", 1);
    _ = try b.flush();
    try testing.expectEqual(@as(u64, 1), b.c.violations);
    try testing.expect(try b.expectLinesRead() >= 1);
}

test "counts on a scope: a number past 2^63 is a number, too many values are refused, and a line the filter grows past a line's size is a gap of one" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    const words: search.Words = .{ .words = &.{.{ "ab", "ravine-secret-9" }} };
    try b.open(words.guard(testing.allocator));
    defer b.close();
    const origin: Origin = .{ .inside_report = .probe };
    try b.c.hello(origin, 1, 1, null, 0);
    _ = try b.flush();
    try b.c.line(origin, 1, 1, "tool_call", "{\"inode\":18446744073709551615,\"list\":[9223372036854775808]}", 1);
    try testing.expectEqual(@as(u64, 0), b.c.violations);
    // A string that the filter makes longer than a line may be.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"t\":\"");
    for (0..(frame_size_max - 64) / 2) |_| try text.appendSlice(testing.allocator, "ab");
    try text.appendSlice(testing.allocator, "\"}");
    try b.c.line(origin, 1, 2, "tool_call", text.items, 2);
    try b.c.line(origin, 1, 3, "tool_call", "{\"t\":\"after\"}", 3);
    const replies = try b.flush();
    try testing.expectEqual(@as(u64, 3), replies[replies.len - 1].what.ack.last);
    try testing.expectEqual(@as(u64, 0), b.c.violations);
    // Values past the bound: refused as a frame, whatever memory there is.
    text.clearRetainingCapacity();
    try text.appendSlice(testing.allocator, "{\"v\":[");
    for (0..fields_values_max) |i| try text.appendSlice(testing.allocator, if (i == 0) "0" else ",0");
    try text.appendSlice(testing.allocator, "]}");
    try b.c.line(origin, 1, 4, "tool_call", text.items, 4);
    try testing.expectEqual(@as(u64, 1), b.c.violations);
    _ = try b.flush();
    const lines = try b.expectLinesRead();
    try testing.expect(lines >= 4);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"inode\":18446744073709551615") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"first\":2,\"missing\":1") != null);
}

test "counts on a scope: lines sent while the vault gate is shut write no gap and are not acknowledged, and are taken when sent again" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    try b.open(null);
    defer b.close();
    var shut = true;
    b.log.gate = &shut;
    const origin: Origin = .{ .outside_fact = .boundary };
    try b.c.hello(origin, 1, 1, null, 0);
    _ = try b.flush();
    // Lines 1 and 2, sent one after the other while the gate is shut.
    try testing.expectError(error.VaultIncomplete, b.c.line(origin, 1, 1, "host_reached", "{}", 1));
    try testing.expectError(error.VaultIncomplete, b.c.line(origin, 1, 2, "host_reached", "{}", 2));
    try testing.expectEqual(@as(u64, 0), b.c.openOf(origin).?.held);
    for (try b.flush()) |r| switch (r.what) {
        .ack => return error.TestUnexpectedResult,
        .welcome, .ended, .stale => {},
    };
    // The gate opens: the source sends both again, and both are taken.
    shut = false;
    try b.c.line(origin, 1, 1, "host_reached", "{}", 3);
    try b.c.line(origin, 1, 2, "host_reached", "{}", 4);
    const replies = try b.flush();
    try testing.expectEqual(@as(u64, 2), replies[replies.len - 1].what.ack.last);
    try testing.expectEqual(@as(u64, 0), b.c.violations);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"kind\":\"gap\"") == null);
}

test "counts on a scope: a heartbeat or an end while the vault gate is shut writes no gap, and the line refused is taken when sent again" {
    for ([_]enum { heartbeat, end }{ .heartbeat, .end }) |which| {
        const b = try testing.allocator.create(Bench);
        defer testing.allocator.destroy(b);
        b.* = .{ .sim = .init(testing.allocator, .{}) };
        defer b.sim.deinit();
        b.sim.mkdirDurable("/rec");
        try b.open(null);
        defer b.close();
        var shut = true;
        b.log.gate = &shut;
        const origin: Origin = .{ .outside_fact = .boundary };
        try b.c.hello(origin, 1, 1, null, 0);
        _ = try b.flush();
        try testing.expectError(error.VaultIncomplete, b.c.line(origin, 1, 1, "host_reached", "{}", 1));
        switch (which) {
            .heartbeat => try testing.expectError(error.VaultIncomplete, b.c.heartbeat(origin, 1, 1, 2)),
            .end => try testing.expectError(error.VaultIncomplete, b.c.end(origin, 1, 1, 2)),
        }
        try testing.expectEqual(@as(u64, 0), b.c.openOf(origin).?.held);
        for (try b.flush()) |r| switch (r.what) {
            .ack, .ended => return error.TestUnexpectedResult,
            .welcome, .stale => {},
        };
        shut = false;
        try b.c.line(origin, 1, 1, "host_reached", "{}", 3);
        try b.c.end(origin, 1, 1, 4);
        _ = try b.flush();
        try testing.expectEqual(@as(u64, 0), b.c.violations);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
        try testing.expect(std.mem.indexOf(u8, out.items, "\"kind\":\"gap\"") == null);
    }
}

test "counts on a scope: a heartbeat the vault gate refuses is still a sign of life, so no silence follows while it is shut" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    try b.open(null);
    defer b.close();
    var shut = false;
    b.log.gate = &shut;
    const origin: Origin = .{ .outside_fact = .boundary };
    try b.c.hello(origin, 1, 1, null, 0);
    _ = try b.flush();
    // The source heartbeats every 400 ns while the gate is shut; the interval is 1000.
    shut = true;
    for ([_]u64{ 400, 800, 1200, 1600 }) |now| {
        try testing.expectError(error.VaultIncomplete, b.c.heartbeat(origin, 1, 0, now));
        try b.c.tick(now);
    }
    shut = false;
    try b.c.tick(1700);
    try testing.expect(!b.c.openOf(origin).?.silent);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try recorder.queryWithSys(testing.allocator, &b.ops, "/rec/c1", 1, .{}, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"kind\":\"silence\"") == null);
    // A source that really goes quiet still gets its silence.
    try b.c.tick(2700);
    try testing.expect(b.c.openOf(origin).?.silent);
    // A silence already written is over once the source heartbeats, even through the gate.
    shut = true;
    try testing.expectError(error.VaultIncomplete, b.c.heartbeat(origin, 1, 0, 2800));
    try testing.expect(!b.c.openOf(origin).?.silent);
}

test "counts on a scope: after the clock is set back each line has the time it was written at" {
    const b = try testing.allocator.create(Bench);
    defer testing.allocator.destroy(b);
    b.* = .{ .sim = .init(testing.allocator, .{}) };
    defer b.sim.deinit();
    b.sim.mkdirDurable("/rec");
    try b.open(null);
    defer b.close();
    const origin: Origin = .{ .outside_fact = .boundary };
    const right: i64 = 1_798_000_000 * std.time.ns_per_s;
    // An hour ahead, then put right.
    b.sim.wall_ns = right + 3600 * std.time.ns_per_s;
    try b.c.hello(origin, 7, 1, null, 0);
    for (1..4) |n| {
        errdefer std.debug.print("line {d}\n", .{n});
        b.sim.wall_ns = right + @as(i64, @intCast(n)) * std.time.ns_per_s;
        try b.c.line(origin, 1, n, "host_reached", "{\"host\":\"a.example\"}", 1);
        _ = try b.flush();
        try testing.expectEqual(@as(?i64, b.sim.wall_ns), b.scope.last_time_ns);
    }
}
