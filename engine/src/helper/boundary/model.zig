//! The boundary's side of reading model calls (`adapters-follow-formats`,
//! `tools-the-provider-runs`, `foreign-credential-on-a-secret-host`).
//!
//! The format decoders live in `src/helper/decoders/`, not here: the boundary reaches them only
//! through `Decoders`, a table of functions the helper hands it. The boundary says which path a
//! request names, hands each side's decoded bytes to a `Reader`, and decides with what the
//! reader returns: in a limited computer, a request a decoder could not read is refused before
//! any byte of it is sent, and one that turns on a tool the provider runs goes on only when the
//! computer's tool rules allow every such tool (`rules.decideTools`).
//!
//! With no `Decoders` handed over, no request to a model host is read, and a limited computer
//! refuses every request to a model host whose format it cannot read: it cannot tell whether
//! such a request turns on a tool the provider runs.

const std = @import("std");
const rules = @import("rules.zig");

/// The side of a model call.
pub const Side = enum { request, reply };

/// How a body holds its JSON documents.
pub const Framing = enum {
    /// The body is one JSON document.
    json,
    /// The body is a stream of server-sent events, each with one JSON document.
    events,
    /// Each WebSocket message is one JSON document: the boundary ends each with `endDocument`.
    messages,
};

/// The format a decoder reads a path in. `format` is the decoders' own number for it; `name`
/// is what the record says.
pub const Route = struct {
    format: u8,
    name: []const u8,
    /// The model the path names, for the formats that name it there.
    model: ?[]const u8 = null,
};

/// Why a request could not be read: each is a reason to refuse sending it.
pub const Unreadable = error{Unreadable};

/// The most tools of one request kept for the tool rules; a request that turns on more past the
/// boundary is denied by no rule.
pub const tools_max = 32;
/// The longest tool kind kept: a longer one is kept as one that could not be read.
pub const tool_kind_max = rules.tool_kind_max;

/// A tool a request turns on that may run past the computer's boundary
/// (`tools-the-provider-runs`).
pub const DeclaredTool = struct {
    kind_buf: [tool_kind_max]u8 = undefined,
    kind_len: u8 = 0,
    /// Who runs it, as the decoder read it.
    runs: Runs,
    /// Its kind is empty, longer than is kept, or of a kind Ravine does not know: an allow
    /// never matches it.
    unclear: bool,

    pub const Runs = enum(u8) { provider, unknown };

    /// The tool a decoder declared with `runs` and `kind_text`, its kind kept when it fits.
    pub fn of(runs: Runs, kind_text: []const u8) DeclaredTool {
        var t: DeclaredTool = .{ .runs = runs, .unclear = false };
        const fits = kind_text.len <= tool_kind_max;
        if (fits) {
            @memcpy(t.kind_buf[0..kind_text.len], kind_text);
            t.kind_len = @intCast(kind_text.len);
        }
        t.unclear = switch (runs) {
            .unknown => true,
            .provider => !fits or kind_text.len == 0,
        };
        return t;
    }

    pub fn kind(t: *const DeclaredTool) []const u8 {
        return t.kind_buf[0..t.kind_len];
    }

    /// The tool as the rules read it.
    pub fn ruled(t: *const DeclaredTool) rules.Tool {
        return .{ .kind = t.kind(), .unclear = t.unclear };
    }
};

/// The tools of `tools` as the rules read them, in `out`.
pub fn ruledTools(tools: []const DeclaredTool, out: *[tools_max]rules.Tool) []const rules.Tool {
    for (tools, out[0..tools.len]) |*t, *o| o.* = t.ruled();
    return out[0..tools.len];
}

/// What was read of a request that was read cleanly.
pub const RequestRead = struct {
    documents: u64,
    /// UTF-16 halves found alone, each read as U+FFFD.
    lone_halves: u32,
    /// Whether the request turns on a tool that may run past the computer's boundary: a tool the
    /// provider runs, or one whose kind the decoder does not know.
    tools_past_boundary: bool,
    /// Those tools, in the order the request names them: the first `declared_tools_len`.
    declared_tools: [tools_max]DeclaredTool = undefined,
    declared_tools_len: u8 = 0,
    /// The request turns on more of them than are kept, or on some that were not kept: it is
    /// denied by no rule.
    declared_tools_overflow: bool = false,

    pub fn tools(r: *const RequestRead) []const DeclaredTool {
        return r.declared_tools[0..r.declared_tools_len];
    }

    /// Whether the tools kept do not account for every tool past the boundary: then the call is
    /// denied by no rule, whatever the tool rules say.
    pub fn toolsOverflow(r: *const RequestRead) bool {
        return r.declared_tools_overflow or (r.tools_past_boundary and r.declared_tools_len == 0);
    }
};

/// What was read of a reply. A reply is never refused for what could not be read of it.
pub const ReplyRead = struct {
    documents: u64,
    unread: u64,
    lone_halves: u32,
};

/// The longest line a reader hands its sink. A reader writes a short notice in place of a line
/// that would be longer, and the record holds every line whole.
pub const line_max = 2048;

/// Where a reader writes the facts it reads: one line of text each, at most `line_max` bytes of
/// valid UTF-8, written to the record.
pub const Sink = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, side: Side, text: []const u8) void,
};

/// One side of one model call, read as its decoded bytes arrive.
pub const Reader = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        plain: *const fn (ptr: *anyopaque, bytes: []const u8) void,
        endDocument: *const fn (ptr: *anyopaque) void,
        finishRequest: *const fn (ptr: *anyopaque) Unreadable!RequestRead,
        finishReply: *const fn (ptr: *anyopaque) ReplyRead,
        /// Frees the reader. It is not used after.
        release: *const fn (ptr: *anyopaque) void,
    };

    pub fn plain(r: Reader, bytes: []const u8) void {
        r.vtable.plain(r.ptr, bytes);
    }
    pub fn endDocument(r: Reader) void {
        r.vtable.endDocument(r.ptr);
    }
    pub fn finishRequest(r: Reader) Unreadable!RequestRead {
        return r.vtable.finishRequest(r.ptr);
    }
    pub fn finishReply(r: Reader) ReplyRead {
        return r.vtable.finishReply(r.ptr);
    }
    pub fn release(r: Reader) void {
        r.vtable.release(r.ptr);
    }
};

/// What the helper hands the boundary of its decoders.
pub const Decoders = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The format of a request, by its path without the query. Null when no decoder reads it.
        route: *const fn (ptr: *anyopaque, path: []const u8) ?Route,
        /// A reader of one side of a call. Null when none could be made: the boundary then
        /// treats the side as unread.
        open: *const fn (ptr: *anyopaque, route: Route, side: Side, framing: Framing, sink: Sink) ?Reader,
        /// The account a credential the program sent belongs to, when the decoders can read
        /// one from it, such as the account of a subscription sign-in's token: rotating tokens
        /// of one account give the same answer. Null when no account can be read.
        accountOf: *const fn (ptr: *anyopaque, host: []const u8, credential: []const u8) ?[]const u8,
        /// Whether `host` is a provider's model host, whose requests the boundary reads as model
        /// calls once the host is allowed and marked read. It never makes a host reachable or
        /// read: the policy's lists alone do.
        isModelHost: *const fn (ptr: *anyopaque, host: []const u8) bool,
    };

    pub fn route(d: Decoders, path: []const u8) ?Route {
        return d.vtable.route(d.ptr, path);
    }
    pub fn open(d: Decoders, r: Route, side: Side, framing: Framing, sink: Sink) ?Reader {
        return d.vtable.open(d.ptr, r, side, framing, sink);
    }
    pub fn accountOf(d: Decoders, host: []const u8, credential: []const u8) ?[]const u8 {
        return d.vtable.accountOf(d.ptr, host, credential);
    }
    pub fn isModelHost(d: Decoders, host: []const u8) bool {
        return d.vtable.isModelHost(d.ptr, host);
    }
};

/// A reader that may be absent: what the relay holds for each side.
pub const MaybeReader = struct {
    reader: ?Reader = null,
    /// Documents the relay could not hand the reader whole, which it did not read: said with
    /// what the reader itself could not read.
    not_given: u64 = 0,

    pub fn plain(m: *MaybeReader, bytes: []const u8) void {
        if (m.reader) |r| r.plain(bytes);
    }
    pub fn endDocument(m: *MaybeReader) void {
        if (m.reader) |r| r.endDocument();
    }
    /// Frees the reader, if any. Safe to call twice.
    pub fn release(m: *MaybeReader) void {
        if (m.reader) |r| r.release();
        m.reader = null;
        m.not_given = 0;
    }
};
