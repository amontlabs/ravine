//! Reads the body of one side of a call with a reading map, as `decoders.Body` reads it with a
//! hand-written decoder: the same framings, the same `[DONE]` held back, the same documents
//! counted and refused, and the same verdict on a request. Only the reader under it differs: the
//! evaluator of a compiled map (`vm.zig`).

const std = @import("std");
const decoders = @import("../decoders.zig");
const json = @import("../json.zig");
const sse = @import("../sse.zig");
const facts = @import("../facts.zig");
const program = @import("program.zig");
const vm = @import("vm.zig");

pub const Framing = decoders.Framing;
pub const Unreadable = decoders.Unreadable;
pub const RequestRead = decoders.RequestRead;
pub const ReplyRead = decoders.ReplyRead;

const Failure = enum {
    not_json,
    too_deep,
    number_too_long,
    cut_short,

    fn of(err: json.Error) Failure {
        return switch (err) {
            error.Syntax => .not_json,
            error.TooDeep => .too_deep,
            error.NumberTooLong => .number_too_long,
        };
    }

    fn unreadable(f: Failure) Unreadable {
        return switch (f) {
            .not_json => error.NotJson,
            .too_deep => error.TooDeep,
            .number_too_long => error.NumberTooLong,
            .cut_short => error.CutShort,
        };
    }
};

pub const InitError = error{
    /// The map does not read this side.
    SideNotRead,
    /// The map does not declare this framing.
    FramingNotDeclared,
    /// The program is not one `program.verify` accepts: it is never followed.
    Unverified,
};

pub fn Body(comptime Sink: type) type {
    return struct {
        reader: vm.Reader(Sink),
        side: facts.Side,
        framing: Framing,
        events: sse.Reader = .{},
        early: [6]u8 = undefined,
        early_len: u8 = 0,
        reading: bool = true,
        started: bool = false,
        documents: u64 = 0,
        unread: u64 = 0,
        failure: ?Failure = null,

        const Self = @This();

        /// Sets the reader up in place: it holds pointers to itself and must not move after.
        pub fn init(self: *Self, prog: *const program.Program, side: facts.Side, framing: Framing, sink: *Sink) InitError!void {
            program.verify(prog) catch |err| switch (err) {
                error.BackwardJump, error.OutOfBounds, error.WrongRegister, error.OtherSide, error.WrongEvent, error.Alias, error.BadCondition, error.TableCycle, error.FailOpen, error.TooManySteps, error.MatchTooLong, error.PoolTooLarge, error.IndexMayBeAbsent, error.BadKey, error.SidesOverlap => return error.Unverified,
            };
            if (!prog.side(side).present) return error.SideNotRead;
            const declared = switch (framing) {
                .json => prog.framings.json,
                .events => prog.framings.events,
                .messages => prog.framings.messages,
            };
            if (!declared) return error.FramingNotDeclared;
            self.side = side;
            self.framing = framing;
            self.events = .{};
            self.early_len = 0;
            self.reading = true;
            self.started = false;
            self.documents = 0;
            self.unread = 0;
            self.failure = null;
            self.reader.init(prog, side, sink);
        }

        pub fn loneHalves(self: *const Self) u32 {
            return self.reader.loneHalves();
        }

        pub fn plain(self: *Self, bytes: []const u8) void {
            switch (self.framing) {
                .json, .messages => self.document(bytes),
                .events => self.events.feed(bytes, self),
            }
        }

        pub fn data(self: *Self, bytes: []const u8) void {
            var rest = bytes;
            if (self.early_len < self.early.len and !self.started) {
                const n = @min(rest.len, self.early.len - self.early_len);
                @memcpy(self.early[self.early_len..][0..n], rest[0..n]);
                self.early_len += @intCast(n);
                rest = rest[n..];
                if (rest.len == 0) return;
            }
            self.flushEarly();
            self.document(rest);
        }

        fn flushEarly(self: *Self) void {
            if (self.early_len == 0) return;
            const n = self.early_len;
            self.early_len = 0;
            self.document(self.early[0..n]);
        }

        pub fn dispatch(self: *Self) void {
            if (!self.started and std.mem.eql(u8, self.early[0..self.early_len], "[DONE]")) {
                self.early_len = 0;
                return;
            }
            self.flushEarly();
            self.endDocument();
        }

        fn fail(self: *Self, f: Failure) void {
            if (self.failure == null) self.failure = f;
        }

        fn document(self: *Self, bytes: []const u8) void {
            if (bytes.len == 0) return;
            self.started = true;
            if (!self.reading) return;
            self.reader.feed(bytes) catch |err| {
                self.reading = false;
                self.fail(Failure.of(err));
            };
        }

        pub fn endDocument(self: *Self) void {
            if (!self.started) return;
            self.documents += 1;
            if (self.reader.end()) |_| {
                if (!self.reading) self.unread += 1;
            } else |err| {
                self.unread += 1;
                self.fail(if (self.reading) switch (err) {
                    error.Syntax => .cut_short,
                    error.TooDeep, error.NumberTooLong => Failure.of(err),
                } else Failure.of(err));
            }
            self.reading = true;
            self.started = false;
        }

        pub fn finish(self: *Self) void {
            switch (self.framing) {
                .json => self.endDocument(),
                .events => {
                    if (self.started or self.early_len > 0) {
                        self.early_len = 0;
                        self.started = true;
                        self.reading = false;
                        self.fail(.cut_short);
                        self.endDocument();
                    }
                },
                .messages => {
                    if (self.started) {
                        self.reading = false;
                        self.fail(.cut_short);
                        self.endDocument();
                    }
                },
            }
            self.reader.finish();
        }

        pub fn request(self: *const Self) Unreadable!RequestRead {
            if (self.failure) |f| return f.unreadable();
            if (self.unread > 0) return error.NotJson;
            if (self.documents == 0) return error.NoDocument;
            return switch (self.side) {
                .request => .{ .documents = self.documents, .lone_halves = self.loneHalves(), .tools = self.reader.st.declared },
                .reply => error.NoDocument,
            };
        }

        pub fn reply(self: *const Self) ReplyRead {
            return .{ .documents = self.documents, .unread = self.unread, .lone_halves = self.loneHalves() };
        }
    };
}
