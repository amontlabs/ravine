//! The decoders of model calls (`adapters-follow-formats`, `model-calls-in-the-record`,
//! `tools-the-provider-runs`): they turn the bytes of a request to a model host, and of its
//! reply, into facts and the program's account (`facts.zig`).
//!
//! Each format is read by a reading map (`rmap/`): the readable text an AI provider's extension
//! ships beside its manifest (`extensions/anthropic/messages.rvn`,
//! `extensions/openai/responses.rvn`, `extensions/openai/chat.rvn`,
//! `extensions/google/gemini.rvn`), embedded by the build and compiled once for the process
//! (`shipped`). Nothing here knows a provider: the maps say which keys are read, which facts they
//! give, and who runs each tool a request turns on.
//!
//! The format follows the path, since one host serves several: each map lists the endings of the
//! paths it reads, and the first map whose ending the path has reads the call. A body is one JSON
//! document, a stream of server-sent events with one document each, or WebSocket messages with
//! one document each.
//!
//! The two sides end differently:
//!
//! - a request that cannot be read cleanly fails closed: `Body.request` returns a typed error,
//!   and the boundary refuses to send what it could not read rather than pass bytes it did not
//!   inspect. A request also says how many tools it turns on that may run past the computer's
//!   boundary, for a limited or closed computer to refuse before it is sent;
//! - a reply is what the provider sent: a document of it that is not JSON is counted as not
//!   read, the next one is read, and the record says how many were not.
//!
//! Nothing here allocates, and nothing held grows with what is read: every buffer has a fixed
//! size, a string of any length passes in pieces, and a JSON document nests at most
//! `json.depth_max` deep. A UTF-16 half alone is read as U+FFFD and counted, never taken whole.

const std = @import("std");
pub const json = @import("json.zig");
pub const walk = @import("walk.zig");
pub const sse = @import("sse.zig");
pub const facts = @import("facts.zig");
pub const unescape = @import("unescape.zig");
/// Reading maps: what each format's decoding reads, written as readable tables and compiled when
/// they are loaded.
pub const rmap = @import("rmap/rmap.zig");
/// A sample call of each format, and what its map reads of it, for the tests.
pub const samples = @import("samples_test.zig");
/// The wire readers of bodies that are no JSON, which give what they read as JSON's events for a
/// reading map to follow: Git's pkt-lines, forms and JSON Web Tokens.
pub const git_pktline = @import("git_pktline.zig");
pub const form_urlencoded = @import("form_urlencoded.zig");
pub const jwt_claim = @import("jwt_claim.zig");

pub const Format = facts.Format;
pub const Side = facts.Side;
pub const Fact = facts.Fact;
pub const Account = facts.Account;
pub const Runner = facts.Runner;
pub const Count = facts.Count;

pub const Route = struct {
    format: Format,
    /// The model the path names, for the format that names it there.
    model: ?[]const u8 = null,
};

/// The format of a request, by its path without the query, and the model the path names. Null
/// when no map reads it, or when the maps could not be loaded.
///
/// A path that ends as a map's route does, whatever comes before it, is read by that map: a
/// gateway puts its own prefix in front (`/api/anthropic/v1/messages`). A path that only holds
/// one of them is read by none (`/v1/messages/batches`, `/v1/messages/count_tokens`,
/// `:batchGenerateContent`, `/v1beta/cachedContents`, `/v1/assistants`,
/// `/v1/threads/.../runs`): a call to a model host that routes to null is a call the decoders
/// cannot inspect, and the boundary refuses it in `limited` mode rather than send what it did
/// not read.
pub fn route(path: []const u8) ?Route {
    const set = shipped() orelse return null;
    for (rmap.providers.texts, &set.programs) |t, *p| {
        if (p.routes(path)) return .{ .format = t[0], .model = p.modelInPath(path) };
    }
    return null;
}

/// The shipped maps, compiled once for the process, the first time they are asked for.
var maps: rmap.providers.Set = undefined;
/// Where the shipped maps are: not compiled, being compiled, compiled, or refused.
var maps_state: std.atomic.Value(MapsState) = .init(.none);

const MapsState = enum(u8) { none, compiling, ready, refused };

/// The four shipped maps, compiled, or null when one of them does not compile. Each is compiled
/// once for the process, by the first caller, while any other waits; a map that does not compile
/// stays refused, and nothing is read with it. The build embeds the maps and their tests compile
/// them, so a map Ravine ships compiles.
pub fn shipped() ?*const rmap.providers.Set {
    while (true) {
        switch (maps_state.load(.acquire)) {
            .ready => return &maps,
            .refused => return null,
            .compiling => std.atomic.spinLoopHint(),
            .none => if (maps_state.cmpxchgStrong(.none, .compiling, .acquire, .acquire) == null) {
                var which: usize = 0;
                var diag: rmap.compiler.Diag = .{};
                maps.load(&which, &diag) catch |err| switch (err) {
                    error.Syntax, error.BadString, error.UnknownName, error.Duplicate, error.WrongKind, error.TooManyKeys, error.PoolFull, error.ProgramTooLarge, error.MissingFailClosed, error.FailOpenDefault, error.NestedTooDeep, error.Cycle, error.Unused, error.UncoveredSlot, error.TooMuchWork, error.NothingRead, error.WrongPlace, error.BackwardJump, error.OutOfBounds, error.WrongRegister, error.OtherSide, error.WrongEvent, error.Alias, error.BadCondition, error.TableCycle, error.FailOpen, error.TooManySteps, error.MatchTooLong, error.PoolTooLarge, error.IndexMayBeAbsent, error.BadKey, error.SidesOverlap => {
                        maps_state.store(.refused, .release);
                        return null;
                    },
                };
                maps_state.store(.ready, .release);
                return &maps;
            },
        }
    }
}

pub const Framing = enum {
    /// The body is one JSON document.
    json,
    /// The body is a stream of events, each with one JSON document.
    events,
    /// Each message of a WebSocket is one JSON document: the caller ends each with `endDocument`.
    messages,
};

/// Why a request could not be read. Each is a reason to refuse sending it.
pub const Unreadable = error{
    /// A document was not JSON.
    NotJson,
    /// A document nested deeper than `json.depth_max`.
    TooDeep,
    /// A document held a number longer than `json.number_max` bytes.
    NumberTooLong,
    /// The body ended inside a document.
    CutShort,
    /// The body held no document.
    NoDocument,
    /// A body that is no JSON broke its wire reader's grammar (`rmap/body.zig`).
    Malformed,
    /// A part of a body that is no JSON was longer than its wire reader takes.
    TooLong,
};

/// What was read of a request that was read cleanly.
pub const RequestRead = struct {
    documents: u64,
    /// UTF-16 halves found alone, each read as U+FFFD: a request no reader takes as it is
    /// written, which the record notes.
    lone_halves: u32,
    /// The tools the request turns on, by who runs them.
    tools: Count,

    /// Whether the request turns on a tool that may run past the computer's boundary.
    pub fn toolsPastBoundary(r: RequestRead) bool {
        return r.tools.pastBoundary();
    }
};

/// What was read of a reply. A reply is never refused for what could not be read of it.
pub const ReplyRead = struct {
    documents: u64,
    /// Documents that were not JSON, were nested or long past the tokenizer's limits, or were cut.
    unread: u64,
    lone_halves: u32,
};

/// Reads the body of one side of a model call, decoded, as it arrives, with the shipped map of
/// its format. `Sink` has `fact(facts.Fact)` and `account(facts.Account)`.
pub fn Body(comptime Sink: type) type {
    return struct {
        map: rmap.Body(Sink),

        const Self = @This();

        pub const InitError = error{
            /// A shipped map did not compile: nothing is read, and a request is not sent.
            MapsRefused,
        } || rmap.body.InitError;

        /// Sets the reader up in place: it holds pointers to itself and must not move after.
        pub fn init(self: *Self, format: Format, side: Side, framing: Framing, sink: *Sink) InitError!void {
            const set = shipped() orelse return error.MapsRefused;
            try self.map.init(set.of(format), side, .of(framing), sink);
        }

        /// UTF-16 halves found alone in what was read, each read as U+FFFD.
        pub fn loneHalves(self: *const Self) u32 {
            return self.map.loneHalves();
        }

        /// Takes the next bytes of the body, decoded.
        pub fn plain(self: *Self, bytes: []const u8) void {
            self.map.plain(bytes);
        }

        /// The document under way ended: each message of a WebSocket ends one.
        pub fn endDocument(self: *Self) void {
            self.map.endDocument();
        }

        /// The body ended.
        pub fn finish(self: *Self) void {
            self.map.finish();
        }

        /// What was read of a request, once `finish` was called, or why it could not be read.
        /// A request that could not be read is not sent (`model-calls-in-the-record`).
        pub fn request(self: *const Self) Unreadable!RequestRead {
            return self.map.request();
        }

        /// What was read of a reply, once `finish` was called.
        pub fn reply(self: *const Self) ReplyRead {
            return self.map.reply();
        }
    };
}

test {
    _ = json;
    _ = walk;
    _ = sse;
    _ = facts;
    _ = unescape;
    _ = rmap;
    _ = samples;
    _ = git_pktline;
    _ = form_urlencoded;
    _ = jwt_claim;
    _ = @import("shown.zig");
    _ = @import("trace.zig");
    _ = @import("decoders_test.zig");
    _ = @import("fuzz_test.zig");
}
