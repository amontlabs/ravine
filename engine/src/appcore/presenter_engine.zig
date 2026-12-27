//! How a presenter reaches one engine: a connection that follows its state and carries calls and reads, by
//! a table of functions. The client gives one for an engine on its socket or over ssh, and a test gives one
//! that answers as it is told. All but `cancel` are the host's worker's alone.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;

/// What the functions of the C interface return beside the engine's own codes (`api.ErrorCode`), which
/// keep their numbers.
pub const Code = enum(i32) {
    ok = 0,
    invalid_handle = 1001,
    handle_closed = 1002,
    invalid_argument = 1003,
    out_of_memory = 1004,
    not_initialized = 1005,
    already_initialized = 1006,
    left_open = 1007,
    protocol_violation = 1008,
    invalid_buffer = 1009,
    socket_path_too_long = 1010,
    /// The engine was rebuilt with another history than the one the handle opened on, or the one an action
    /// was asked in. The handle stays open and fails every call but a follow or a snapshot: the caller
    /// closes it with `ravine_client_close` and opens a new one, which works in the new history.
    history_changed = 1011,
    /// The answer is longer than the caller's buffer.
    buffer_too_small = 1012,
};

/// Why a connection fails, as the client names it (`client.Error`).
pub const Error = error{
    EngineUnreachable,
    VersionUnsupported,
    ProtocolViolation,
    /// The call was sent, and may or may not have been carried out.
    OutcomeUnknown,
    OutOfMemory,
    SocketPathTooLong,
    Unauthenticated,
    /// The engine has another history than the connection was made in: nothing was carried out.
    HistoryChanged,
};

pub fn codeOf(err: Error) i32 {
    return switch (err) {
        error.EngineUnreachable => @backingInt(api.ErrorCode.engine_unreachable),
        error.VersionUnsupported => @backingInt(api.ErrorCode.version_unsupported),
        error.Unauthenticated => @backingInt(api.ErrorCode.unauthenticated),
        error.OutcomeUnknown => @backingInt(api.ErrorCode.outcome_unknown),
        error.ProtocolViolation => @backingInt(Code.protocol_violation),
        error.OutOfMemory => @backingInt(Code.out_of_memory),
        error.SocketPathTooLong => @backingInt(Code.socket_path_too_long),
        error.HistoryChanged => @backingInt(Code.history_changed),
    };
}

/// The answer to a call, whose accepted form lasts until the next use of the connection.
pub const Called = union(enum) { accepted: *const api.Accepted, refused: api.ErrorCode };

/// The answer to a read: one reply, which lasts until the next use of the connection, or a text the caller
/// frees.
pub const Answer = union(enum) {
    reply: *api.ReadReply,
    text: []u8,

    /// The reply of the kind `name`; null for any other answer. A reply is never copied: it is most of a
    /// worker's stack.
    pub fn as(answer: Answer, comptime name: []const u8) ?*@FieldType(api.ReadReply, name) {
        const reply = switch (answer) {
            .reply => |reply| reply,
            .text => return null,
        };
        if (api.tagOf(api.ReadReply, reply) != @field(std.meta.Tag(api.ReadReply), name)) return null;
        return api.caseOf(api.ReadReply, name, reply);
    }

    pub fn free(answer: Answer, gpa: std.mem.Allocator) void {
        if (answer.as("ports_preview_key")) |key| std.crypto.secureZero(u8, std.mem.asBytes(key));
        switch (answer) {
            .text => |text| gpa.free(text),
            .reply => {},
        }
    }
};

/// Writes the read `group.action` of `payload` into `call`, in a frame of its own: a read is some of a
/// worker's stack too.
pub noinline fn write(
    call: *api.ReadCall,
    comptime group: std.meta.Tag(api.ReadCall),
    comptime action: std.meta.Tag(@FieldType(api.ReadCall, @tagName(group))),
    payload: *const api.ReadActionPayload(group, action),
) void {
    call.* = @unionInit(api.ReadCall, @tagName(group), undefined);
    const of = api.caseOf(api.ReadCall, @tagName(group), call);
    of.* = @unionInit(@TypeOf(of.*), @tagName(action), payload.*);
}

pub const Update = enum {
    /// Nothing new.
    none,
    /// `applied` holds the events between the state shown before and this one.
    events,
    /// The state was read again whole.
    resynced,
};

pub const Engine = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Makes a connection, and reads the whole state.
        connect: *const fn (ctx: *anyopaque) Error!void,
        /// Ends the connection. There may be none.
        disconnect: *const fn (ctx: *anyopaque) void,
        /// Ends any wait of another thread on the engine, and every one to come.
        cancel: *const fn (ctx: *anyopaque) void,
        /// Frees the engine, once nothing uses it.
        destroy: *const fn (ctx: *anyopaque) void,
        /// The history that calls and reads are held to.
        history: *const fn (ctx: *anyopaque) api.HistoryId,
        /// The version of the protocol the engine speaks.
        version: *const fn (ctx: *anyopaque) u16,
        /// The state followed.
        view: *const fn (ctx: *anyopaque) *const engine.core.projection.Projection,
        /// Takes the events that came, without waiting.
        poll: *const fn (ctx: *anyopaque) Error!Update,
        applied: *const fn (ctx: *anyopaque) []const api.EventRecord,
        /// What to wait on for more; null when there is nothing to.
        waitFd: *const fn (ctx: *anyopaque) ?io.sys.Fd,
        call: *const fn (ctx: *anyopaque, c: *const api.MutationCall) Error!Called,
        read: *const fn (ctx: *anyopaque, c: *const api.ReadCall) Error!Answer,
        /// Asks the engine's program to stop: null once it does, or why not.
        stop: *const fn (ctx: *anyopaque, force: bool, app_managed_only: bool) Error!?api.ErrorCode,
    };
};
