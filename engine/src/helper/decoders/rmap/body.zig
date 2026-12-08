//! Reads the body of one side of a call with a reading map, as `decoders.Body` reads it with a
//! hand-written decoder: the same framings, the same `[DONE]` held back, the same documents
//! counted and refused, and the same verdict on a request. Only the reader under it differs: the
//! evaluator of a compiled map (`vm.zig`).
//!
//! A map may also read a body that is no JSON, through one of the wire readers: Git's pkt-lines
//! (`../git_pktline.zig`), a form (`../form_urlencoded.zig`) or a JSON Web Token
//! (`../jwt_claim.zig`). Each reads the whole body as one document and gives it as the events of
//! JSON, which the map follows as it follows JSON; what breaks its grammar makes the body
//! unreadable, as JSON that does not parse does.

const std = @import("std");
const decoders = @import("../decoders.zig");
const json = @import("../json.zig");
const sse = @import("../sse.zig");
const facts = @import("../facts.zig");
const git_pktline = @import("../git_pktline.zig");
const form_urlencoded = @import("../form_urlencoded.zig");
const jwt_claim = @import("../jwt_claim.zig");
const program = @import("program.zig");
const vm = @import("vm.zig");

/// How a body comes: the decoders' three framings of JSON documents, and the wire readers.
pub const Framing = enum {
    json,
    events,
    messages,
    git_pktline,
    form_urlencoded,
    jwt_claim,

    pub fn of(f: decoders.Framing) Framing {
        return switch (f) {
            .json => .json,
            .events => .events,
            .messages => .messages,
        };
    }

    /// Whether a wire reader reads it, in place of JSON's tokenizer.
    pub fn wire(f: Framing) bool {
        return switch (f) {
            .json, .events, .messages => false,
            .git_pktline, .form_urlencoded, .jwt_claim => true,
        };
    }
};

/// Why a request could not be read: the decoders' reasons, and the wire readers'.
pub const Unreadable = decoders.Unreadable || error{
    /// The body broke its wire reader's grammar.
    Malformed,
    /// A part of the body was longer than its wire reader takes.
    TooLong,
};
pub const RequestRead = decoders.RequestRead;
pub const ReplyRead = decoders.ReplyRead;

const Failure = enum {
    not_json,
    too_deep,
    number_too_long,
    cut_short,
    malformed,
    too_long,

    fn of(err: json.Error) Failure {
        return switch (err) {
            error.Syntax => .not_json,
            error.TooDeep => .too_deep,
            error.NumberTooLong => .number_too_long,
        };
    }

    fn ofPktline(err: git_pktline.Error) Failure {
        return switch (err) {
            error.Malformed => .malformed,
            error.CutShort => .cut_short,
        };
    }

    fn ofForm(err: form_urlencoded.Error) Failure {
        return switch (err) {
            error.Malformed => .malformed,
        };
    }

    fn ofJwt(err: jwt_claim.Error) Failure {
        return switch (err) {
            error.Syntax => .not_json,
            error.TooDeep => .too_deep,
            error.NumberTooLong => .number_too_long,
            error.Malformed => .malformed,
            error.TooLong => .too_long,
        };
    }

    fn unreadable(f: Failure) Unreadable {
        return switch (f) {
            .not_json => error.NotJson,
            .too_deep => error.TooDeep,
            .number_too_long => error.NumberTooLong,
            .cut_short => error.CutShort,
            .malformed => error.Malformed,
            .too_long => error.TooLong,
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
    /// The map takes values as they are written (`on raw`), which only JSON's bytes give: a wire
    /// reader gives none, and the map would read nothing where it expects bytes.
    RawNotRead,
};

/// The wire reader under way, for a framing that has one.
const Wire = union(enum) {
    none,
    git_pktline: git_pktline.Reader,
    form_urlencoded: form_urlencoded.Reader,
    jwt_claim: jwt_claim.Reader,
};

pub fn Body(comptime Sink: type) type {
    return struct {
        reader: vm.Reader(Sink),
        side: facts.Side,
        framing: Framing,
        events: sse.Reader = .{},
        wire: Wire = .none,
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
            const f = prog.framings;
            const declared = switch (framing) {
                .json => f.json,
                .events => f.events,
                .messages => f.messages,
                .git_pktline => f.git_pktline,
                .form_urlencoded => f.form_urlencoded,
                .jwt_claim => f.jwt_claim,
            };
            if (!declared) return error.FramingNotDeclared;
            if (framing.wire() and prog.side(side).raw.n > 0) return error.RawNotRead;
            self.side = side;
            self.framing = framing;
            self.events = .{};
            self.wire = switch (framing) {
                .json, .events, .messages => .none,
                .git_pktline => .{ .git_pktline = .{} },
                .form_urlencoded => .{ .form_urlencoded = .{} },
                .jwt_claim => .{ .jwt_claim = .{} },
            };
            self.early_len = 0;
            self.reading = true;
            self.started = false;
            self.documents = 0;
            self.unread = 0;
            self.failure = null;
            self.reader.init(prog, side, sink);
        }

        pub fn loneHalves(self: *const Self) u32 {
            const inner: u32 = switch (self.wire) {
                .jwt_claim => |*r| r.loneHalves(),
                .none, .git_pktline, .form_urlencoded => 0,
            };
            return self.reader.loneHalves() +| inner;
        }

        pub fn plain(self: *Self, bytes: []const u8) void {
            switch (self.framing) {
                .json, .messages => self.document(bytes),
                .events => self.events.feed(bytes, self),
                .git_pktline, .form_urlencoded, .jwt_claim => self.wireFeed(bytes),
            }
        }

        fn wireFeed(self: *Self, bytes: []const u8) void {
            if (bytes.len == 0) return;
            self.started = true;
            if (!self.reading) return;
            const sink = &self.reader;
            const failed: ?Failure = switch (self.wire) {
                .none => null,
                .git_pktline => |*r| if (r.feed(bytes, sink)) |_| null else |err| Failure.ofPktline(err),
                .form_urlencoded => |*r| if (r.feed(bytes, sink)) |_| null else |err| Failure.ofForm(err),
                .jwt_claim => |*r| if (r.feed(bytes, sink)) |_| null else |err| Failure.ofJwt(err),
            };
            if (failed) |f| {
                self.reading = false;
                self.fail(f);
            }
        }

        /// The body a wire reader reads ended: it is one document, read whole or not. A form is
        /// one even when empty; pkt-lines and a token are none when no byte came.
        fn wireEnds(self: *Self) void {
            const sink = &self.reader;
            const always = switch (self.wire) {
                .form_urlencoded => true,
                .none, .git_pktline, .jwt_claim => false,
            };
            if (!self.started and !always) return;
            if (self.reading) {
                const failed: ?Failure = switch (self.wire) {
                    .none => null,
                    .git_pktline => |*r| if (r.finish()) |_| null else |err| Failure.ofPktline(err),
                    .form_urlencoded => |*r| if (r.finish(sink)) |_| null else |err| Failure.ofForm(err),
                    .jwt_claim => |*r| if (r.finish(sink)) |_| null else |err| Failure.ofJwt(err),
                };
                if (failed) |f| {
                    self.reading = false;
                    self.fail(f);
                }
            }
            self.documents += 1;
            if (!self.reading) self.unread += 1;
            self.reader.endEvents(self.reading);
            self.reading = true;
            self.started = false;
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
            // A wire reader's body is one document, ended by the body's end alone.
            if (self.framing.wire()) return;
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
                .git_pktline, .form_urlencoded, .jwt_claim => self.wireEnds(),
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
