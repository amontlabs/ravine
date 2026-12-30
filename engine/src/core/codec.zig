//! The engine's saved formats (`formats-carry-versions`): a saved state and a slot of the log.
//! Both start with their format's version, carry a SHA-256 checksum, and encode every field
//! explicitly through the protocol's codec, never as raw memory. A reader states the formats it
//! reads (`state_formats_read`, `slot_formats_read`) and refuses any other with a named error,
//! never as damage. The engine's working state may be rebuilt (`formats-carry-versions`); the
//! record never is.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const effects = @import("effects.zig");
const events = @import("events.zig");
const projection = @import("projection.zig");
const input = @import("input.zig");
const core = @import("core.zig");
const checked = @import("checked.zig");
const invariants = @import("invariants.zig");
const Planted = @import("planted.zig").Planted;

const Sha256 = std.crypto.hash.sha2.Sha256;
const State = state_mod.State;

/// The format of the saved state this build writes, and the ones it reads. Version 13: why a computer
/// is paused that nobody asked to pause. Version 12: the
/// listeners the computers report and the ports pre-granted on them, who granted each port, the
/// generation an open names, whether a close must hold, and where the search for a free port of
/// your Mac starts. Version 11: the
/// services granted to a computer and the grants and revokes of them under way, rules that name a
/// service or a field of a body, and the service a held call names. Version 10: an import under
/// way and a setup's copy-in, the start that follows it, the failures of an import, and the
/// `files_imported` events of the ring. Version 9: the
/// installed extensions and the panels, rules that name a tool or an extension, and the tool a
/// held request names. Version 8: the computers' rules and open asks, and a computer's asking on
/// unlisted hosts. Version 7: a computer carries the hosts whose traffic is read. Version 6 had
/// none.
///
/// A state is written in version 13 only while a computer has a cause (`formatOf`), and in version 12
/// otherwise, byte for byte as the build before wrote it: that build then opens the directory.
pub const state_format_version: u16 = 13;
pub const state_format_uncaused: u16 = 12;
/// Each format this build reads has a decoder of its own in `decodeState`, which names them all.
const StateFormat = enum(u16) { v11 = 11, v12 = 12, v13 = 13 };
pub const state_formats_read = formats: {
    const values = std.enums.values(StateFormat);
    var read: [values.len]u16 = undefined;
    for (values, &read) |value, *format| format.* = @backingInt(value);
    break :formats read;
};
/// The newest format of a slot of the log this build writes, and the ones it reads. An input that
/// needs nothing of version 9 is written in version 8.
/// Version 9: the observation of a computer its helper holds paused, a driver that says the
/// checkpoint of a drop cannot be taken, or that a computer holds all the checkpoints it can,
/// a held request no rule can name (`heldPastARule`), a change that names a host with `_`
/// (`namesUnderscore`), and any input that a rule the build before does
/// not have decided (`core.Outputs.by_new_rule`). A slot before it is played by the rules it was
/// written with (`rulesOf`).
/// Version 8 has the layout of version 7: a fork of an open computer starts limited, and in a slot
/// before it starts open, as its source.
/// Version 7: calls that open a forward or a preview and pre-grant or revoke ports, and the
/// observation of a computer's listeners. Version 6: calls that grant and revoke a service, rules
/// that name a service or a field of a body, and the service an observation of a held call names.
/// Version 5: `computers.import`, a setup's copy-in, the failures of an import and the summary a
/// driver's result carries.
/// Version 4: calls on extensions and panels, rules that name a tool or an extension, the rule
/// and tool an observation of a held request names, and the parts of an extension. Version 3:
/// calls on rules and asks, and the observations of held requests. Version 2: an observation
/// names the generation of the helper that saw it, a driver may say it gave up, and a computer's
/// exit is an observation. Version 1 had none of them.
pub const slot_format_version: u16 = 9;
pub const slot_format_plain: u16 = 8;
pub const slot_formats_read = [_]u16{ 6, 7, 8, 9 };

// ---------------------------------------------------------------------------------------------
// The saved state
// ---------------------------------------------------------------------------------------------

pub const state_magic = "RAVNSTAT".*;
pub const state_header_size = 128;
pub const state_size_max = state_header_size + api.maxEncodedSize(State);

pub const Saved = struct {
    history: ids.HistoryId,
    /// The number of this save, one more than the save before.
    save: u64,
    last_input: u64,
    last_event: u64,
    /// The state format version read from the header.
    format_version: u16 = state_format_version,
};

pub const StateError = error{ StateDamaged, VersionUnsupported };

// Offsets of the saved state's header.
const s_format = 8;
const s_checksum = 16;
const s_history = 48;
const s_save = 64;
const s_last_input = 72;
const s_last_event = 80;
const s_body_size = 88;

/// The format `state` is written in: the newest while a computer is paused for its disk, while the close
/// of a port makes room for a link (`ClosingPort.then`), while a pre-granted listener has no port
/// because a sign-in waits for it, or while any host in the state names `_`, which a build of an older
/// format refuses or takes for damage. Once no computer is paused so, a save leaves out of the ring's
/// past events why one was. The record has their lines by then, written before the input after them was
/// taken, and no client is given the events without what they said (`events.Ring.clients_from`).
pub fn formatOf(state: *const State) u16 {
    for (state.computers.constSlice()) |*c| if (c.pause_cause != null) return state_format_version;
    for (state.operations.constSlice()) |*op| if (linkAfter(op) != null) return state_format_version;
    for (state.listeners.constSlice()) |*l| if (leftToASignIn(state, l)) return state_format_version;
    if (stateNamesUnderscore(state)) return state_format_version;
    return state_format_uncaused;
}

/// Whether `state` holds any host with `_` that a build before slot format 9 refuses.
fn stateNamesUnderscore(state: *const State) bool {
    for (state.computers.constSlice()) |*c| {
        for (c.hosts.constSlice()) |*h| if (!input.olderTakesHost(h.slice())) return true;
        for (c.read_hosts.constSlice()) |*h| if (!input.olderTakesHost(h.slice())) return true;
    }
    for (state.rules.constSlice()) |*r| if (!input.olderTakesHost(r.rule.host.slice())) return true;
    for (state.secrets.constSlice()) |*s| {
        for (s.hosts.constSlice()) |*h| if (!input.olderTakesHost(h.slice())) return true;
    }
    for (state.extension_staging.constSlice()) |*st| {
        for (st.items.constSlice()) |*item| switch (item.*) {
            .host, .read_host => |*h| if (!input.olderTakesHost(h.slice())) return true,
            .rule => |*r| if (!input.olderTakesHost(r.host.slice())) return true,
        };
    }
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .allow_host, .revoke_host, .read_host, .unread_host => |*w| if (!input.olderTakesHost(w.change.host.slice())) return true,
        .change_rules => |*w| switch (w.change.edit) {
            .add => |*r| if (!input.olderTakesHost(r.host.slice())) return true,
            .remove, .ask_unlisted => {},
        },
        .setup, .fork, .control, .restore, .set_mode, .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => {},
    };
    return false;
}

/// Encodes `state` in the format it needs (`formatOf`).
pub fn encodeState(state: *const State, save: u64, buf: []u8) api.EncodeError![]u8 {
    if (formatOf(state) == state_format_uncaused) return encodeStateV12(state, save, buf);
    if (buf.len < state_header_size) return error.NoSpace;
    const body = try api.encodeToBuffer(State, state, buf[state_header_size..]);
    return writeStateHeader(state, save, state_format_version, buf, body.len);
}

fn writeStateHeader(state: *const State, save: u64, format: u16, buf: []u8, body_len: usize) []u8 {
    const header = buf[0..state_header_size];
    @memset(header, 0);
    header[0..8].* = state_magic;
    std.mem.writeInt(u16, header[s_format..][0..2], format, .little);
    std.mem.writeInt(u128, header[s_history..][0..16], ids.raw(state.history), .little);
    std.mem.writeInt(u64, header[s_save..][0..8], save, .little);
    std.mem.writeInt(u64, header[s_last_input..][0..8], state.last_input, .little);
    std.mem.writeInt(u64, header[s_last_event..][0..8], state.ring.last, .little);
    std.mem.writeInt(u64, header[s_body_size..][0..8], body_len, .little);
    header[s_checksum..][0..32].* = stateChecksum(header, buf[state_header_size..][0..body_len]);
    return buf[0 .. state_header_size + body_len];
}

fn stateChecksum(header: *const [state_header_size]u8, body: []const u8) [32]u8 {
    var zeroed = header.*;
    @memset(zeroed[s_checksum..][0..32], 0);
    var h: Sha256 = .init(.{});
    h.update(&zeroed);
    h.update(body);
    return h.finalResult();
}

/// The format the header of a saved state names, 0 of one too short to have a header.
pub fn savedFormat(bytes: []const u8) u16 {
    if (bytes.len < state_header_size) return 0;
    return std.mem.readInt(u16, bytes[s_format..][0..2], .little);
}

/// The format the header of a slot names.
pub fn slotFormat(header: *const [slot_header_size]u8) u16 {
    return std.mem.readInt(u16, header[l_format..][0..2], .little);
}

/// Checksums of the saved state and of a slot, for tests that build a valid file of another
/// format.
pub fn resealState(bytes: []u8) void {
    const sum = stateChecksum(bytes[0..state_header_size], bytes[state_header_size..]);
    bytes[s_checksum..][0..32].* = sum;
}

/// Encodes `state` in saved state format 12, which does not say why a computer is, or was, paused.
pub fn encodeStateV12(state: *const State, save: u64, buf: []u8) api.EncodeError![]u8 {
    if (buf.len < state_header_size) return error.NoSpace;
    var w: api.BufferWriter = .{ .buf = buf[state_header_size..] };
    try encodeStateBodyV12(&w, state);
    return writeStateHeader(state, save, state_format_uncaused, buf, w.pos);
}

/// Whether a pre-grant covers the listener `l`, and a sign-in that waits for its port alone keeps it from
/// having one.
fn leftToASignIn(state: *const State, l: *const api.ListenerRow) bool {
    if (l.passed or !state_mod.signInWaits(state.links.constSlice(), l.computer, l.port)) return false;
    if (!state_mod.coveredBy(state.port_grants.constSlice(), l.computer, l.port)) return false;
    for (state.ports.constSlice()) |*p| if (p.computer == l.computer and p.guest_port == l.port) return false;
    return true;
}

/// The link the close `op` makes room for, when it is one that does.
fn linkAfter(op: *const state_mod.Operation) ?ids.LinkId {
    return switch (op.work) {
        .close_port => |*w| w.then,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => null,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .import_files => null,
    };
}

const closing_v12 = [_][]const u8{ "port", "computer", "port_finished", "helper_gen", "must", "retry" };

/// The operations as format 12 holds them: a close does not say which link it makes room for.
fn encodeOperationsV12(w: anytype, state: *const State) api.EncodeError!void {
    try api.encode(w, u16, &state.operations.len);
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .close_port => |*cp| {
            try api.encode(w, ids.OperationId, &op.id);
            try api.encode(w, ids.EffectId, &op.effect);
            const tag: u8 = @backingInt(std.meta.Tag(state_mod.Work).close_port);
            try api.encode(w, u8, &tag);
            try encodeFields(w, state_mod.ClosingPort, cp, &closing_v12);
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => try api.encode(w, state_mod.Operation, op),
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .import_files => try api.encode(w, state_mod.Operation, op),
    };
}

fn decodeOperationsV12(r: *api.Reader, out: *State) api.DecodeError!void {
    const len = try r.int(u16);
    if (len > limits.operations) return error.TooLong;
    out.operations.len = len;
    const Tag = std.meta.Tag(state_mod.Work);
    for (out.operations.items[0..len]) |*op| {
        try api.decodeInto(ids.OperationId, r, &op.id);
        try api.decodeInto(ids.EffectId, r, &op.effect);
        const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.InvalidTag;
        switch (tag) {
            .close_port => {
                op.work = .{ .close_port = undefined };
                const cp = api.caseOf(state_mod.Work, "close_port", &op.work);
                try decodeFields(r, state_mod.ClosingPort, cp, &closing_v12);
                cp.then = null;
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => try api.decodeUnionPayload(state_mod.Work, tag, r, &op.work),
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .import_files => try api.decodeUnionPayload(state_mod.Work, tag, r, &op.work),
        }
    }
}

fn encodeStateBodyV12(w: anytype, state: *const State) api.EncodeError!void {
    inline for (@typeInfo(State).@"struct".field_names, @typeInfo(State).@"struct".field_types) |name, F| {
        switch (comptime sinceV12(name)) {
            .computers => try api.encodeListUncaused(w, &state.computers),
            .operations => try encodeOperationsV12(w, state),
            .ring => try state.ring.encodeWireWith(w, api.encodeEventRecordV9),
            .same => try api.encode(w, F, &@field(state, name)),
        }
    }
}

/// The digest of what a start must bring back of `state`: all of it but why, in the ring's events, a
/// computer was paused, which a save made once none is leaves out (`formatOf`).
pub fn keptDigest(state: *const State) [32]u8 {
    var w: api.HashWriter = .{};
    encodeKept(&w, state) catch |err| switch (err) {
        // A HashWriter has no end, so it never runs out of space.
        error.NoSpace => {},
    };
    return w.final();
}

fn encodeKept(w: anytype, state: *const State) api.EncodeError!void {
    try encodeStateBodyV12(w, state);
    for (state.computers.constSlice()) |*c| try api.encode(w, ?api.PauseCause, &c.pause_cause);
    for (state.operations.constSlice()) |*op| {
        const link = linkAfter(op);
        try api.encode(w, ?ids.LinkId, &link);
    }
}

/// What format 13 changed of a state's field `name`: a computer's row, the close of a port, and the
/// events of the ring.
fn sinceV12(comptime name: []const u8) enum { computers, operations, ring, same } {
    if (std.mem.eql(u8, name, "computers")) return .computers;
    if (std.mem.eql(u8, name, "operations")) return .operations;
    if (std.mem.eql(u8, name, "ring")) return .ring;
    return .same;
}

fn decodeStateBodyV12(body: []const u8, out: *State) api.DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: api.Reader = .{ .bytes = body };
    inline for (@typeInfo(State).@"struct".field_names, @typeInfo(State).@"struct".field_types) |name, F| {
        switch (comptime sinceV12(name)) {
            .computers => try api.decodeListUncaused(&r, &out.computers),
            .operations => try decodeOperationsV12(&r, out),
            .ring => try out.ring.decodeWireWith(&r, api.decodeEventRecordV9),
            .same => try api.decodeInto(F, &r, &@field(out, name)),
        }
    }
    try r.finish();
}

/// Encodes `state` in saved state format 11 (prior to listeners and port pre-grants), for
/// migration tests and round-trip checks.
pub fn encodeStateV11(state: *const State, save: u64, buf: []u8) api.EncodeError![]u8 {
    if (buf.len < state_header_size) return error.NoSpace;
    var w: api.BufferWriter = .{ .buf = buf[state_header_size..] };
    try encodeStateBodyV11(&w, state);
    return writeStateHeader(state, save, 11, buf, w.pos);
}

const v11_head = [_][]const u8{ "history", "last_input", "awake_ns", "next", "next_ask_line" };
const v11_mid = [_][]const u8{ "secrets", "attachments", "links" };
const v11_tail = [_][]const u8{ "failed_checkpoints", "secret_digests", "computer_marks", "holders", "rules", "ask_lines", "ask_times", "ask_gather_ns", "extensions", "extension_staging" };
const v8_proj_head = [_][]const u8{ "history", "seq" };
const v8_proj_mid = [_][]const u8{ "secrets", "attachments", "links" };
const v8_proj_tail = [_][]const u8{ "operations", "rules", "ask_lines", "extensions" };

fn encodeFields(w: anytype, comptime T: type, value: *const T, comptime fields: []const []const u8) api.EncodeError!void {
    inline for (fields) |name| try api.encode(w, @FieldType(T, name), &@field(value, name));
}

fn decodeFields(r: *api.Reader, comptime T: type, out: *T, comptime fields: []const []const u8) api.DecodeError!void {
    inline for (fields) |name| try api.decodeInto(@FieldType(T, name), r, &@field(out, name));
}

fn encodeStateBodyV11(w: *api.BufferWriter, state: *const State) api.EncodeError!void {
    try encodeFields(w, State, state, &v11_head);
    try api.encode(w, @FieldType(State, "sessions"), &state.sessions);
    try api.encodeListUncaused(w, &state.computers);
    try encodeFields(w, State, state, &v11_mid);
    try api.encode(w, u16, &state.ports.len);
    for (state.ports.constSlice()) |*p| try api.encodePortRowV8(w, p);
    try api.encode(w, u16, &state.operations.len);
    for (state.operations.constSlice()) |*op| try encodeOperationV11(w, op);
    try encodeFields(w, State, state, &v11_tail);
    try state.ring.encodeWireWith(w, api.encodeEventRecordV8);
}

const open_port_v11 = [_][]const u8{ "port", "computer", "guest_port", "host_port", "kind" };
const binding_v11_tail = [_][]const u8{ "requested_awake_ns", "port_finished", "helper_gen", "retry", "maybe_bound" };
const opening_v11_tail = [_][]const u8{ "port_finished", "helper_gen" };
const closing_v11_head = [_][]const u8{ "port", "computer", "port_finished", "helper_gen" };

const WorkV11Kind = enum { bind_callback, open_port, close_port, common };

fn workV11Kind(tag: std.meta.Tag(state_mod.Work)) WorkV11Kind {
    return switch (tag) {
        .bind_callback => .bind_callback,
        .open_port => .open_port,
        .close_port => .close_port,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link, .read_host, .unread_host, .change_rules, .answer_ask, .apply_extension, .import_files, .grant_service, .revoke_service => .common,
    };
}

fn encodeOperationV11(w: *api.BufferWriter, op: *const state_mod.Operation) api.EncodeError!void {
    try api.encode(w, ids.OperationId, &op.id);
    try api.encode(w, ids.EffectId, &op.effect);
    const Tag = std.meta.Tag(state_mod.Work);
    switch (workV11Kind(api.tagOf(state_mod.Work, &op.work))) {
        .bind_callback => {
            const raw_tag: u8 = @backingInt(Tag.bind_callback);
            try api.encode(w, u8, &raw_tag);
            const b = api.constCaseOf(state_mod.Work, "bind_callback", &op.work);
            try api.encode(w, effects.OpenLink, &b.link);
            try encodeFields(w, effects.OpenPort, &b.port, &open_port_v11);
            try encodeFields(w, state_mod.Binding, b, &binding_v11_tail);
        },
        .open_port => {
            const raw_tag: u8 = @backingInt(Tag.open_port);
            try api.encode(w, u8, &raw_tag);
            const p = api.constCaseOf(state_mod.Work, "open_port", &op.work);
            try encodeFields(w, effects.OpenPort, &p.port, &open_port_v11);
            try encodeFields(w, state_mod.OpeningPort, p, &opening_v11_tail);
        },
        .close_port => {
            const raw_tag: u8 = @backingInt(Tag.close_port);
            try api.encode(w, u8, &raw_tag);
            const cp = api.constCaseOf(state_mod.Work, "close_port", &op.work);
            try encodeFields(w, state_mod.ClosingPort, cp, &closing_v11_head);
            try api.encode(w, effects.Retry, &cp.retry);
        },
        .common => try api.encode(w, state_mod.Work, &op.work),
    }
}

fn decodeOpenPortV11(r: *api.Reader, out: *effects.OpenPort) api.DecodeError!void {
    try decodeFields(r, effects.OpenPort, out, &open_port_v11);
    if (!api.portKindIsV8(out.kind)) return error.InvalidTag;
    out.helper_gen = 0;
}

fn decodeOperationV11(r: *api.Reader, out: *state_mod.Operation) api.DecodeError!void {
    try api.decodeInto(ids.OperationId, r, &out.id);
    try api.decodeInto(ids.EffectId, r, &out.effect);
    const Tag = std.meta.Tag(state_mod.Work);
    const tag = std.enums.fromInt(Tag, try r.int(u8)) orelse return error.InvalidTag;
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(&out.work));
    switch (workV11Kind(tag)) {
        .bind_callback => {
            out.work = .{ .bind_callback = undefined };
            const b = api.caseOf(state_mod.Work, "bind_callback", &out.work);
            try api.decodeInto(effects.OpenLink, r, &b.link);
            try decodeOpenPortV11(r, &b.port);
            try decodeFields(r, state_mod.Binding, b, &binding_v11_tail);
            b.port.helper_gen = b.helper_gen;
        },
        .open_port => {
            out.work = .{ .open_port = undefined };
            const p = api.caseOf(state_mod.Work, "open_port", &out.work);
            try decodeOpenPortV11(r, &p.port);
            try decodeFields(r, state_mod.OpeningPort, p, &opening_v11_tail);
            p.port.helper_gen = p.helper_gen;
        },
        .close_port => {
            out.work = .{ .close_port = undefined };
            const cp = api.caseOf(state_mod.Work, "close_port", &out.work);
            try decodeFields(r, state_mod.ClosingPort, cp, &closing_v11_head);
            cp.must = false;
            cp.then = null;
            try api.decodeInto(effects.Retry, r, &cp.retry);
        },
        .common => try api.decodeUnionPayload(state_mod.Work, tag, r, &out.work),
    }
}

fn decodeStateBodyV11(body: []const u8, out: *State) api.DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: api.Reader = .{ .bytes = body };
    try decodeFields(&r, State, out, &v11_head);
    const sess_len = try r.int(u16);
    if (sess_len > limits.sessions) return error.TooLong;
    out.sessions.len = sess_len;
    for (out.sessions.items[0..sess_len]) |*s| {
        try api.decodeInto(state_mod.Session, &r, s);
        if (s.last) |*last| {
            if (!api.replyIsV8(&last.reply)) return error.InvalidTag;
        }
    }
    try api.decodeListUncaused(&r, &out.computers);
    try decodeFields(&r, State, out, &v11_mid);
    const ports_len = try r.int(u16);
    if (ports_len > limits.ports) return error.TooLong;
    out.ports.len = ports_len;
    for (out.ports.items[0..ports_len]) |*p| try api.decodePortRowV8(&r, p);
    const ops_len = try r.int(u16);
    if (ops_len > limits.operations) return error.TooLong;
    out.operations.len = ops_len;
    for (out.operations.items[0..ops_len]) |*op| try decodeOperationV11(&r, op);
    try decodeFields(&r, State, out, &v11_tail);
    // Version 12 fields absent in version 11 start empty.
    out.listeners.len = 0;
    out.port_grants.len = 0;
    out.realise_due = false;
    out.host_port_from = 0;
    try out.ring.decodeWireWith(&r, api.decodeEventRecordV8);
    try r.finish();
}

/// Encodes `proj` in protocol v9 `Projection` layout: a computer paused by its helper does not say
/// why.
pub fn encodeProjectionV9(proj: *const projection.Projection, buf: []u8) api.EncodeError![]u8 {
    var w: api.BufferWriter = .{ .buf = buf };
    inline for (@typeInfo(projection.Projection).@"struct".field_names, @typeInfo(projection.Projection).@"struct".field_types) |name, F| {
        if (comptime std.mem.eql(u8, name, "computers")) {
            try api.encodeListUncaused(&w, &proj.computers);
        } else try api.encode(&w, F, &@field(proj, name));
    }
    return w.written();
}

/// Decodes a protocol v9 `Projection`.
pub fn decodeProjectionV9(bytes: []const u8, out: *projection.Projection) api.DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: api.Reader = .{ .bytes = bytes };
    inline for (@typeInfo(projection.Projection).@"struct".field_names, @typeInfo(projection.Projection).@"struct".field_types) |name, F| {
        if (comptime std.mem.eql(u8, name, "computers")) {
            try api.decodeListUncaused(&r, &out.computers);
        } else try api.decodeInto(F, &r, &@field(out, name));
    }
    try r.finish();
}

/// Encodes `proj` in protocol v8 `Projection` layout (v8 `PortRow`, skipping `.preview` ports,
/// omitting `listeners` and `port_grants`).
pub fn encodeProjectionV8(proj: *const projection.Projection, buf: []u8) api.EncodeError![]u8 {
    var w: api.BufferWriter = .{ .buf = buf };
    try encodeFields(&w, projection.Projection, proj, &v8_proj_head);
    try api.encodeListUncaused(&w, &proj.computers);
    try encodeFields(&w, projection.Projection, proj, &v8_proj_mid);
    var port_count: u16 = 0;
    for (proj.ports.constSlice()) |*p| {
        if (api.portKindIsV8(p.kind)) port_count += 1;
    }
    try api.encode(&w, u16, &port_count);
    for (proj.ports.constSlice()) |*p| {
        if (api.portKindIsV8(p.kind)) try api.encodePortRowV8(&w, p);
    }
    try encodeFields(&w, projection.Projection, proj, &v8_proj_tail);
    return w.written();
}

/// Decodes a protocol v8 `Projection`, leaving `listeners` and `port_grants` empty.
pub fn decodeProjectionV8(bytes: []const u8, out: *projection.Projection) api.DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
    var r: api.Reader = .{ .bytes = bytes };
    try decodeFields(&r, projection.Projection, out, &v8_proj_head);
    try api.decodeListUncaused(&r, &out.computers);
    try decodeFields(&r, projection.Projection, out, &v8_proj_mid);
    const port_count = try r.int(u16);
    if (port_count > limits.ports) return error.TooLong;
    out.ports.len = port_count;
    for (out.ports.items[0..port_count]) |*p| try api.decodePortRowV8(&r, p);
    try decodeFields(&r, projection.Projection, out, &v8_proj_tail);
    out.listeners.len = 0;
    out.port_grants.len = 0;
    try r.finish();
}

/// Reads a saved state into `out`. The checksum is checked first, so damage is never read as
/// a newer format; a later format keeps the checksum where this one has it, over the same
/// bytes, so that this reader refuses it by name.
pub fn decodeState(bytes: []const u8, out: *State) StateError!Saved {
    if (bytes.len < state_header_size) return error.StateDamaged;
    const header = bytes[0..state_header_size];
    const body_size = std.mem.readInt(u64, header[s_body_size..][0..8], .little);
    if (body_size != bytes.len - state_header_size) return error.StateDamaged;
    const body = bytes[state_header_size..];
    const sum = stateChecksum(header, body);
    if (!std.mem.eql(u8, &sum, header[s_checksum..][0..32])) return error.StateDamaged;
    if (!std.mem.eql(u8, header[0..8], &state_magic)) return error.StateDamaged;
    const format = std.enums.fromInt(StateFormat, std.mem.readInt(u16, header[s_format..][0..2], .little)) orelse return error.VersionUnsupported;
    if (!allZero(header[s_format + 2 .. s_checksum]) or !allZero(header[s_body_size + 8 ..])) return error.StateDamaged;
    (switch (format) {
        .v11 => decodeStateBodyV11(body, out),
        .v12 => decodeStateBodyV12(body, out),
        .v13 => api.decodeAll(State, body, out),
    }) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.StateDamaged,
    };
    out.ring.setClientsFrom();
    const saved: Saved = .{
        .history = ids.make(ids.HistoryId, std.mem.readInt(u128, header[s_history..][0..16], .little)),
        .save = std.mem.readInt(u64, header[s_save..][0..8], .little),
        .last_input = std.mem.readInt(u64, header[s_last_input..][0..8], .little),
        .last_event = std.mem.readInt(u64, header[s_last_event..][0..8], .little),
        .format_version = @backingInt(format),
    };
    if (saved.history != out.history or saved.last_input != out.last_input or saved.last_event != out.ring.last) {
        return error.StateDamaged;
    }
    // Bytes that read as a state, and are not one the engine could have been in, are damage.
    if (!invariants.stateHolds(out)) return error.StateDamaged;
    return saved;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// A slot of the log
// ---------------------------------------------------------------------------------------------

pub const slot_header_size = 88;

pub const Slot = struct {
    /// The input's number, one more than the one before.
    input: u64,
    /// The save this input follows.
    save: u64,
    history: ids.HistoryId,
    wall_ns: i64,
    awake_ns: u64,
    /// The log slot format version read from the header.
    format_version: u16 = slot_format_version,
};

pub const SlotError = error{
    /// The checksum fails: a write cut short, or a slot never written.
    Torn,
    /// The checksum holds and the slot is wrong: its reserved bytes or its input.
    LogDamaged,
    /// The checksum holds and the format is one this reader does not read.
    VersionUnsupported,
};

// Offsets of a slot's header.
const l_format = 32;
const l_size = 36;
const l_input = 40;
const l_save = 48;
const l_history = 56;
const l_wall = 72;
const l_awake = 80;

comptime {
    if (slot_header_size + api.maxEncodedSize(input.Body) > limits.log_slot_size) {
        @compileError("an input can be larger than one slot of the log");
    }
}

/// Encodes the slot of `body`, which `by_new_rule` says a new rule decided (`core.Outputs`).
pub fn encodeSlot(slot: Slot, body: *const input.Body, by_new_rule: bool, out: *[limits.log_slot_size]u8) api.EncodeError![]u8 {
    return encodeSlotVersion(slot, body, out, slotFormatOf(body, by_new_rule));
}

/// The format of the slot `body` is written in.
pub fn slotFormatOf(body: *const input.Body, by_new_rule: bool) u16 {
    return if (olderReads(body) and !by_new_rule) slot_format_plain else slot_format_version;
}

/// Whether the build before reads `body` from a log.
fn olderReads(body: *const input.Body) bool {
    return slotBodyIsV7(body) and !heldPastARule(body) and !namesUnderscore(body);
}

/// Whether `body` asks for a change that names a host the build before refuses, one with `_`.
fn namesUnderscore(body: *const input.Body) bool {
    const host = switch (body.*) {
        .register, .clock, .driver, .observation => return false,
        .extension_part => |*p| switch (p.item) {
            .host, .read_host => |*h| h,
            .rule => |*r| &r.host,
        },
        .request => |*req| switch (req.call) {
            .network_allow_host, .network_revoke_host, .network_read_host, .network_unread_host => |*a| &a.host,
            .network_add_rule => |*a| &a.rule.host,
            .secrets_add => |*a| {
                for (a.allowed_hosts.constSlice()) |*h| if (!input.olderTakesHost(h.slice())) return true;
                return false;
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .computers_import, .network_set_mode, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .network_grant_service, .network_revoke_service, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close, .ports_grant, .ports_revoke, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove => return false,
        },
    };
    return !input.olderTakesHost(host.slice());
}

/// Whether `body` is a held request whose host, method or path the build before takes for one no rule
/// can name: it refuses a log that holds one. This build reads it in every format, since builds that had no
/// version 9 wrote it in theirs.
fn heldPastARule(body: *const input.Body) bool {
    return switch (body.*) {
        .register, .request, .clock, .extension_part, .driver => false,
        .observation => |*obs| switch (obs.*) {
            .held => |*h| (h.service == 0 and (!input.validHost(h.host.slice()) or !input.olderTakesHost(h.host.slice()))) or
                !input.validMethod(h.method.slice(), true) or !input.validRuleText(h.path.slice()),
            .link_requested, .port_finished, .computer_exited, .computer_paused, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => false,
        },
    };
}

/// Encodes a log slot in format 6 (prior to port pre-grants, preview ports, and listener
/// observations), for migration tests.
pub fn encodeSlotV6(slot: Slot, body: *const input.Body, out: *[limits.log_slot_size]u8) api.EncodeError![]u8 {
    return encodeSlotVersion(slot, body, out, 6);
}

fn encodeSlotVersion(slot: Slot, body: *const input.Body, out: *[limits.log_slot_size]u8, format: u16) api.EncodeError![]u8 {
    const encoded = try api.encodeToBuffer(input.Body, body, out[slot_header_size..]);
    const size = slot_header_size + encoded.len;
    @memset(out[0..slot_header_size], 0);
    std.mem.writeInt(u16, out[l_format..][0..2], format, .little);
    const size32 = checked.narrow(u32, size) catch |err| switch (err) {
        error.Overflow => return error.NoSpace,
    };
    std.mem.writeInt(u32, out[l_size..][0..4], size32, .little);
    std.mem.writeInt(u64, out[l_input..][0..8], slot.input, .little);
    std.mem.writeInt(u64, out[l_save..][0..8], slot.save, .little);
    std.mem.writeInt(u128, out[l_history..][0..16], ids.raw(slot.history), .little);
    std.mem.writeInt(i64, out[l_wall..][0..8], slot.wall_ns, .little);
    std.mem.writeInt(u64, out[l_awake..][0..8], slot.awake_ns, .little);
    var h: Sha256 = .init(.{});
    h.update(out[32..size]);
    out[0..32].* = h.finalResult();
    return out[0..size];
}

fn slotBodyIsV7(body: *const input.Body) bool {
    return switch (body.*) {
        .register, .request, .clock, .extension_part => true,
        .driver => |*d| switch (d.outcome) {
            .ok, .gave_up => true,
            .failed => |f| switch (f) {
                .cannot_save, .checkpoints_full => false,
                .failed, .disk_too_small, .unknown_checkpoint, .port_busy => true,
                .source_unreadable, .destination_exists, .import_too_large, .source_changed, .guest_disk_full, .nothing_to_import => true,
            },
        },
        .observation => |*obs| switch (obs.*) {
            .computer_paused => false,
            .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening, .listeners_seen => true,
        },
    };
}

fn slotBodyIsV6(body: *const input.Body) bool {
    return switch (body.*) {
        .driver => slotBodyIsV7(body),
        .register, .clock, .extension_part => true,
        .request => |*req| switch (req.call) {
            .ports_grant, .ports_revoke => false,
            .ports_open => |*o| api.portKindIsV8(o.kind),
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_close, .network_read_host, .network_unread_host, .network_add_rule, .network_remove_rule, .network_ask_unlisted, .network_answer_ask, .network_dismiss_ask, .extensions_install, .extensions_disable, .extensions_enable, .extensions_remove, .computers_import, .network_grant_service, .network_revoke_service => true,
        },
        .observation => |*obs| switch (obs.*) {
            .listeners_seen, .computer_paused => false,
            .link_requested, .port_finished, .computer_exited, .held, .yes_spent, .hold_ended, .helper_listening => true,
        },
    };
}

pub fn resealSlot(bytes: []u8) void {
    var h: Sha256 = .init(.{});
    h.update(bytes[32..]);
    bytes[0..32].* = h.finalResult();
}

/// Reads the header of a slot of the log, once its checksum holds.
pub fn decodeSlotHeader(bytes: []const u8) SlotError!Slot {
    if (bytes.len < slot_header_size) return error.Torn;
    const size = std.mem.readInt(u32, bytes[l_size..][0..4], .little);
    if (size < slot_header_size or size > bytes.len) return error.Torn;
    var h: Sha256 = .init(.{});
    h.update(bytes[32..size]);
    if (!std.mem.eql(u8, &h.finalResult(), bytes[0..32])) return error.Torn;
    const format = std.mem.readInt(u16, bytes[l_format..][0..2], .little);
    if (std.mem.indexOfScalar(u16, &slot_formats_read, format) == null) return error.VersionUnsupported;
    if (!allZero(bytes[l_format + 2 .. l_size])) return error.LogDamaged;
    return .{
        .input = std.mem.readInt(u64, bytes[l_input..][0..8], .little),
        .save = std.mem.readInt(u64, bytes[l_save..][0..8], .little),
        .history = ids.make(ids.HistoryId, std.mem.readInt(u128, bytes[l_history..][0..16], .little)),
        .wall_ns = std.mem.readInt(i64, bytes[l_wall..][0..8], .little),
        .awake_ns = std.mem.readInt(u64, bytes[l_awake..][0..8], .little),
        .format_version = format,
    };
}

/// Reads the body of a slot whose header was already verified by `decodeSlotHeader`.
fn decodeSlotBody(bytes: []const u8, slot: Slot, body: *input.Body) SlotError!void {
    const size = std.mem.readInt(u32, bytes[l_size..][0..4], .little);
    api.decodeAll(input.Body, bytes[slot_header_size..size], body) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.LogDamaged,
    };
    if (slot.format_version == 6 and !slotBodyIsV6(body)) return error.LogDamaged;
    // What is new in version 9 is read in version 8 too: a build that had no version 9 wrote it so.
    if (slot.format_version == 7 and !slotBodyIsV7(body)) return error.LogDamaged;
}

/// Whether the build before version 9 does not read `slot`, which holds `body`: for its format, or for
/// what is new in version 9 written in version 8. It reads no format from 9 on, so the 9 is written
/// out: a slot of version 9 is one it does not read whatever this build's newest format is.
fn needsNewest(slot: Slot, body: *const input.Body) bool {
    return slot.format_version >= 9 or !olderReads(body);
}

/// Reads a slot of the log; its input goes into `body`.
pub fn decodeSlot(bytes: []const u8, body: *input.Body) SlotError!Slot {
    const slot = try decodeSlotHeader(bytes);
    try decodeSlotBody(bytes, slot, body);
    return slot;
}

// ---------------------------------------------------------------------------------------------
// Replay
// ---------------------------------------------------------------------------------------------

pub const ReplayError = error{ StateDamaged, LogDamaged, VersionUnsupported, CountersExhausted };

pub const Replayed = struct {
    saved: Saved,
    /// The slots applied after the saved state, from the first slot of the log.
    applied: usize,
    /// Whether the log ended at a slot whose checksum fails, dropped as the last write.
    dropped_torn_tail: bool,
    /// Whether an older state or slot format was decoded during replay and migrated in memory: one
    /// this build writes no more.
    migrated: bool = false,
    /// Whether a slot of the log, one left from an older save among them, holds what the build before
    /// does not read (`needsNewest`).
    newest_slots: bool = false,
};

/// Rebuilds the state from a saved state and the slots of the log, in the order of the log.
///
/// The log is a ring of slots written at full size: after a save, writing starts again at the
/// first slot, over the slots of the saves before. So the slots of this save come first, in
/// order, and replay stops at the first slot that is not one of them: a slot whose checksum
/// fails (a write cut short, dropped since nothing it produced left the engine) or a slot of an
/// older save. Past that point, any slot of this save means a hole in the log: `LogDamaged`.
/// A slot of this save with the wrong number, or a body that does not read, is `LogDamaged`;
/// a slot of a format this reader does not read is `VersionUnsupported`.
pub fn replay(comptime p: Planted, out: *State, saved_bytes: []const u8, slots: []const []const u8) ReplayError!Replayed {
    const saved = try decodeState(saved_bytes, out);
    var result: Replayed = .{
        .saved = saved,
        .applied = 0,
        .dropped_torn_tail = false,
        .migrated = saved.format_version < state_format_uncaused,
    };
    var body: input.Body = undefined;
    var outputs: core.Outputs = undefined;
    var stop: usize = slots.len;
    const skip_at: ?usize = switch (p) {
        .replay_drops_last_slot => lastOfSave(slots, out.history, saved.save),
        .none, .realise_uncovered, .repeat_runs_again, .content_differs_ignored, .ring_skips_seq_check, .history_not_checked => null,
    };
    for (slots, 0..) |bytes, i| {
        const slot = decodeSlotHeader(bytes) catch |err| switch (err) {
            // The checksum covers the format too, so a write cut short reads as torn, even when
            // what was cut is the format: it is dropped as the last write, if nothing of this
            // save follows. A slot whose checksum holds and whose format is unknown is refused
            // by name.
            error.Torn => {
                result.dropped_torn_tail = true;
                stop = i;
                break;
            },
            error.LogDamaged => return error.LogDamaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (slot.history != out.history or slot.save != saved.save) {
            stop = i;
            break;
        }
        // The first slots of the log follow this save, in order.
        const next = checked.add(u64, out.last_input, 1) catch |err| switch (err) {
            error.Overflow => return error.LogDamaged,
        };
        if (slot.input != next) return error.LogDamaged;
        decodeSlotBody(bytes, slot, &body) catch |err| switch (err) {
            error.Torn, error.LogDamaged => return error.LogDamaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (slot.format_version < slot_format_plain) result.migrated = true;
        if (needsNewest(slot, &body)) result.newest_slots = true;
        if (skip_at) |at| {
            if (at == i) break;
        }
        const in = input.fromLog(&body) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return error.LogDamaged,
        };
        const rules = rulesOf(slot.format_version);
        switch (body) {
            .clock => |c| {
                var asked: AskedAgain = .{};
                askedAgain(out, saved.save, c.awake_ns, slots[i + 1 ..], &asked);
                for (asked.constSlice()) |op| setPortFinished(out, op, false);
                try core.applyLogged(rules, out, &in, &outputs);
                for (asked.constSlice()) |op| setPortFinished(out, op, true);
            },
            .register, .request, .driver, .observation, .extension_part => try core.applyLogged(rules, out, &in, &outputs),
        }
        // A slot holds only an input that changed the state. A report may have changed no more than
        // its own number for the build that wrote it, and nothing for this one; any other input
        // that changes nothing now is not the input that was written.
        if (!outputs.changed) {
            if (!reportsOnWhatIsGivenOut(out, &body)) return error.LogDamaged;
            out.last_input = slot.input;
        }
        if (out.last_input != slot.input) return error.LogDamaged;
        result.applied += 1;
    }
    for (slots[stop..]) |later| {
        if (try checkLeftOver(later, out.history, saved.save)) result.newest_slots = true;
    }
    if (!invariants.stateHolds(out)) return error.StateDamaged;
    return result;
}

/// Whether `body` is a driver's answer or what it saw unasked, of an operation, an effect, a
/// computer, a helper, a port and a line `state` has given out. What one tells the core that it
/// holds already is for each build to say; one of a number not given out yet was told to another
/// state than this one, so the log and the state have parted.
fn reportsOnWhatIsGivenOut(state: *const State, body: *const input.Body) bool {
    switch (body.*) {
        .driver => |*r| return ids.raw(r.op) < state.next.operation and ids.raw(r.effect) < state.next.effect,
        .observation => |*o| switch (o.*) {
            .port_finished => |ref| return ids.raw(ref.port) < state.next.port,
            .yes_spent => |*y| return y.line < state.next_ask_line and helperGivenOut(state, y.computer, y.helper_gen),
            .link_requested => |*l| return helperGivenOut(state, l.computer, l.helper_gen),
            .computer_exited => |*e| return helperGivenOut(state, e.computer, e.helper_gen),
            .held => |*h| return helperGivenOut(state, h.computer, h.helper_gen),
            .hold_ended => |*e| return helperGivenOut(state, e.computer, e.helper_gen),
            .helper_listening => |*l| return helperGivenOut(state, l.computer, l.helper_gen),
            .listeners_seen => |*l| return helperGivenOut(state, l.computer, l.helper_gen),
            .computer_paused => |*p| return helperGivenOut(state, p.computer, p.helper_gen),
        },
        .register, .request, .clock, .extension_part => return false,
    }
}

/// Whether `state` has given out `computer`, and `gen` to a helper of it. A computer dropped
/// since keeps no generations.
fn helperGivenOut(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    if (ids.raw(computer) >= state.next.computer) return false;
    const at = state_mod.indexOf(&state.computer_marks, computer) orelse return true;
    return gen <= state.computer_marks.items[at].last_helper_gen;
}

const AskedAgain = api.List(ids.OperationId, limits.operations);

/// The binds and closes of `state` whose wait passed at the awake time `now`, their port finished,
/// when the engine which wrote the log asked them again at that clock; none when it ended them.
/// Builds up to 0.1.0-preview.1 asked them all again, and they replay so, so what follows is
/// numbered as it was. This build ends them there, one a tick (`limits.waits_ended_per_tick`).
///
/// `later`, the slots after the clock's, tells the two apart: the engine asked them again when it
/// holds an answer to the effect of every one. This build leaves one without: the first the clock
/// reached is over, so no answer to it is logged. The others can have one, for an engine that
/// starts hands out every effect under way, those that wait too. When the clock reached none, for
/// its effects were spent, both builds leave them waiting.
///
/// An older engine that stopped before one of the answers reads as this one: the clock then ends
/// what that engine had asked again.
fn askedAgain(state: *const State, save: u64, now: u64, later: []const []const u8, asked: *AskedAgain) void {
    for (state.operations.constSlice()) |*op| {
        if (op.waitingUntil()) |wait| {
            if (wait > now) continue;
        } else {
            // Its effect is out with its driver, or it is asked once.
            continue;
        }
        const finished = switch (op.work) {
            .bind_callback => |*w| w.port_finished,
            .close_port => |*w| w.port_finished,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => false,
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .import_files => false,
        };
        if (!finished) continue;
        if (!answeredIn(later, state.history, save, op.id, op.effect)) {
            asked.len = 0;
            return;
        }
        asked.appendAssumeCapacity(op.id);
    }
}

/// Whether a slot of `slots` holds a driver's answer to `effect` of `op`. A slot that does not
/// read ends the log, and so does one of another save or history: what follows the log is what the
/// saves before left there, which may hold an answer to the same effect.
fn answeredIn(slots: []const []const u8, history: ids.HistoryId, save: u64, op: ids.OperationId, effect: ids.EffectId) bool {
    var body: input.Body = undefined;
    for (slots) |bytes| {
        const slot = decodeSlot(bytes, &body) catch |err| switch (err) {
            error.Torn, error.LogDamaged, error.VersionUnsupported => return false,
        };
        if (slot.history != history or slot.save != save) return false;
        switch (body) {
            .driver => |*r| if (r.op == op and r.effect == effect) return true,
            .register, .request, .observation, .clock, .extension_part => {},
        }
    }
    return false;
}

/// Sets whether the port of the bind or the close `op` finished, while it is under way.
fn setPortFinished(state: *State, op: ids.OperationId, finished: bool) void {
    if (state_mod.indexOf(&state.operations, op)) |at| switch (state.operations.items[at].work) {
        .bind_callback => |*w| w.port_finished = finished,
        .close_port => |*w| w.port_finished = finished,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .read_host, .unread_host, .change_rules, .answer_ask, .attach_secret, .apply_extension, .grant_service, .revoke_service => {},
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .import_files => {},
    } else {
        // The clock ended it for another reason: its link gone, or its helper.
    }
}

/// The rules of the engine that wrote a slot of `format`. The slots after it rest on what that engine
/// made of it: the operations and the effects a driver answers are numbered after it, and a call was
/// taken or refused by it. Formats 6 and 7 are read as the log of an engine whose fork of an open
/// computer is open. The rules that came with version 9 hold from it on, so the 9 is written out: a slot
/// of version 9 keeps them whatever this build's newest format is.
fn rulesOf(format: u16) core.Rules {
    return .{
        .forks = if (format < 8) .as_source else .never_open,
        .since_v9 = format >= 9,
    };
}

/// A slot past where replay stopped is either torn or of an older save, and reads whole: a slot
/// of this save would be one after a hole, and a slot of a newer save means the saved state is
/// older than its log. Returns whether the build before does not read it (`needsNewest`).
fn checkLeftOver(bytes: []const u8, history: ids.HistoryId, save: u64) ReplayError!bool {
    var body: input.Body = undefined;
    const slot = decodeSlot(bytes, &body) catch |err| switch (err) {
        error.Torn => return false,
        error.LogDamaged => return error.LogDamaged,
        error.VersionUnsupported => return error.VersionUnsupported,
    };
    if (slot.history == history and slot.save >= save) return error.LogDamaged;
    return needsNewest(slot, &body);
}

/// The fault `replay_drops_last_slot`: the position of the last slot of this save.
fn lastOfSave(slots: []const []const u8, history: ids.HistoryId, save: u64) ?usize {
    var last: ?usize = null;
    for (slots, 0..) |bytes, i| {
        const slot = decodeSlotHeader(bytes) catch |err| switch (err) {
            error.Torn, error.LogDamaged, error.VersionUnsupported => return last,
        };
        if (slot.history != history or slot.save != save) return last;
        last = i;
    }
    return last;
}

const testing = std.testing;

test "v11 state with ports, port operations, and port_opening events migrates cleanly to v12 and satisfies invariants" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);

    st.init(ids.make(ids.HistoryId, 0x11223344));
    st.last_input = 5;
    st.next.computer = 2;
    st.next.port = 4;
    st.next.operation = 3;
    st.next.effect = 3;

    const comp = ids.make(ids.ComputerId, 1);
    try st.computers.append(.{
        .id = comp,
        .name = try api.ComputerName.init("dev"),
        .state = .running,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
        .read_hosts = .{},
        .helper_gen = 2,
        .policy_epoch = 1,
        .acked_epoch = 1,
    });
    var mark = state_mod.ComputerMark.init(comp);
    mark.last_helper_gen = 2;
    try st.computer_marks.append(mark);

    const open_p = ids.make(ids.PortId, 1);
    const opening_p = ids.make(ids.PortId, 2);
    const closing_p = ids.make(ids.PortId, 3);
    const port1: api.PortRow = .{
        .id = open_p,
        .computer = comp,
        .guest_port = 3000,
        .host_port = limits.host_port_first,
        .kind = .forward,
        .state = .open,
        .expires_awake_ns = 0,
        .granted_by = .you,
    };
    const port2: api.PortRow = .{
        .id = opening_p,
        .computer = comp,
        .guest_port = 8080,
        .host_port = limits.host_port_first + 1,
        .kind = .forward,
        .state = .opening,
        .expires_awake_ns = 0,
        .granted_by = .you,
    };
    const port3: api.PortRow = .{
        .id = closing_p,
        .computer = comp,
        .guest_port = 9090,
        .host_port = limits.host_port_first + 2,
        .kind = .forward,
        .state = .closing,
        .expires_awake_ns = 0,
        .granted_by = .you,
    };
    try st.ports.append(port1);
    try st.ports.append(port2);
    try st.ports.append(port3);

    try st.operations.append(.{
        .id = ids.make(ids.OperationId, 1),
        .effect = ids.make(ids.EffectId, 1),
        .work = .{ .open_port = .{
            .port = .{
                .port = opening_p,
                .computer = comp,
                .guest_port = 8080,
                .host_port = limits.host_port_first + 1,
                .kind = .forward,
                .helper_gen = 2,
            },
            .port_finished = false,
            .helper_gen = 2,
        } },
    });
    try st.operations.append(.{
        .id = ids.make(ids.OperationId, 2),
        .effect = ids.make(ids.EffectId, 2),
        .work = .{ .close_port = .{
            .port = closing_p,
            .computer = comp,
            .port_finished = false,
            .helper_gen = 2,
            .must = false,
            .retry = .{},
        } },
    });

    const ev: api.Event = .{ .port_opening = port1 };
    _ = try st.ring.append(&ev);
    st.ring.markEnd();
    try st.check();

    const v11 = try encodeStateV11(st, 3, buf);
    try testing.expectEqual(@as(u16, 11), std.mem.readInt(u16, v11[s_format..][0..2], .little));
    const saved = try decodeState(v11, back);
    try testing.expectEqual(@as(u16, 11), saved.format_version);
    try testing.expectEqual(@as(u64, 3), saved.save);
    try testing.expectEqual(@as(u16, 3), back.ports.len);
    try testing.expectEqual(api.PortGrantedBy.you, back.ports.items[0].granted_by);
    try testing.expectEqual(@as(u32, 2), back.operations.items[0].work.open_port.port.helper_gen);
    try testing.expect(!back.operations.items[1].work.close_port.must);
    try testing.expectEqual(@as(u16, 0), back.listeners.len);
    try testing.expectEqual(@as(u16, 0), back.port_grants.len);
    try testing.expect(!back.realise_due);
    try testing.expectEqual(@as(u16, 0), back.host_port_from);
    try back.check();

    // v8 Projection round-trip preserves computers and v8 ports while omitting listeners/grants.
    const proj = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj);
    const proj_back = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj_back);
    proj.fill(back);
    const pbytes = try encodeProjectionV8(proj, buf);
    try decodeProjectionV8(pbytes, proj_back);
    try testing.expectEqual(proj.history, proj_back.history);
    try testing.expectEqual(proj.seq, proj_back.seq);
    try testing.expectEqual(@as(u16, 1), proj_back.computers.len);
    try testing.expectEqual(@as(u16, 3), proj_back.ports.len);
    try testing.expectEqual(@as(u16, 0), proj_back.listeners.len);
    try testing.expectEqual(@as(u16, 0), proj_back.port_grants.len);
    try proj_back.check();

    // v6 log slot rejects v7-only calls (ports_grant) and observations (listeners_seen).
    var slot_buf: [limits.log_slot_size]u8 = undefined;
    var decoded_body: input.Body = undefined;
    const v7_obs: input.Body = .{ .observation = .{ .listeners_seen = .{ .computer = comp, .helper_gen = 2, .listeners = .{} } } };
    const bad_v6 = try encodeSlotV6(.{ .input = 6, .save = 3, .history = st.history, .wall_ns = 1, .awake_ns = 1 }, &v7_obs, &slot_buf);
    try testing.expectError(error.LogDamaged, decodeSlot(bad_v6, &decoded_body));
}

test "a state of format 12 is read, and a computer it holds paused does not say why" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    const c = &st.computers.items[2];
    c.state = .paused;
    c.pause_cause = .disk_full;
    _ = try st.ring.append(&.{ .computer_state = .{ .computer = c.id, .state = .paused, .pause_cause = .disk_full } });
    st.ring.markEnd();
    try st.check();

    try testing.expectEqual(@as(u16, 13), (try decodeState(try encodeState(st, 3, buf), back)).format_version);
    try testing.expectEqual(api.PauseCause.disk_full, back.computers.items[2].pause_cause.?);

    const v12 = try encodeStateV12(st, 3, buf);
    const saved = try decodeState(v12, back);
    try testing.expectEqual(@as(u16, 12), saved.format_version);
    try testing.expectEqual(api.ComputerState.paused, back.computers.items[2].state);
    try testing.expectEqual(null, back.computers.items[2].pause_cause);
    try testing.expectEqual(st.listeners.len, back.listeners.len);
    try testing.expectEqual(st.operations.len, back.operations.len);
    try back.check();

    const proj = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj);
    const proj_back = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj_back);
    proj.fill(st);
    inline for (.{ encodeProjectionV9, encodeProjectionV8 }, .{ decodeProjectionV9, decodeProjectionV8 }) |encodeOlder, decodeOlder| {
        try decodeOlder(try encodeOlder(proj, buf), proj_back);
        try testing.expectEqual(api.ComputerState.paused, proj_back.computers.items[2].state);
        try testing.expectEqual(null, proj_back.computers.items[2].pause_cause);
        try proj_back.check();
    }
}

test "a close that makes room for a link is saved with it, and format 12 holds the close alone" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    const p = &st.ports.items[0];
    p.state = .closing;
    try st.operations.append(.{
        .id = ids.make(ids.OperationId, st.next.operation),
        .effect = ids.make(ids.EffectId, st.next.effect),
        .work = .{ .close_port = .{ .port = p.id, .computer = p.computer, .port_finished = false, .helper_gen = 1, .must = true } },
    });
    st.next.operation += 1;
    st.next.effect += 1;
    const close = api.caseOf(state_mod.Work, "close_port", &st.operations.items[st.operations.len - 1].work);
    try testing.expectEqual(state_format_uncaused, formatOf(st));
    const kept = keptDigest(st);
    close.then = st.links.items[0].id;
    try st.check();
    try testing.expect(!std.mem.eql(u8, &kept, &keptDigest(st)));

    try testing.expectEqual(state_format_version, (try decodeState(try encodeState(st, 3, buf), back)).format_version);
    try testing.expectEqualSlices(u8, &api.digest(State, st), &api.digest(State, back));

    try testing.expectEqual(state_format_uncaused, (try decodeState(try encodeStateV12(st, 3, buf), back)).format_version);
    close.then = null;
    try testing.expectEqualSlices(u8, &api.digest(State, st), &api.digest(State, back));
}

/// The sum of what the build before why a computer is paused (4a713b6c1) writes for the state and the
/// inputs of the test below, which was run in it.
const uncaused_sum = "cedc9ffc9795eb684785ee853d33ee29e0c8395288bdd1b4b88cb2a1f4f007c6";

test "a state and a slot that say nothing of why a computer is paused are what the build before wrote, byte for byte" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    st.computers.items[2].state = .paused;
    _ = try st.ring.append(&.{ .computer_state = .{ .computer = st.computers.items[2].id, .state = .paused } });
    st.ring.markEnd();
    try st.check();
    var h: Sha256 = .init(.{});
    h.update(try encodeState(st, 3, buf));
    var slot_buf: [limits.log_slot_size]u8 = undefined;
    const slot: Slot = .{ .input = 9, .save = 3, .history = st.history, .wall_ns = 5, .awake_ns = 6 };
    const id = st.computers.items[2].id;
    const bodies = [_]input.Body{
        .{ .clock = .{ .awake_ns = 77 } },
        .{ .driver = .{ .effect = @fromBackingInt(4), .op = @fromBackingInt(2), .outcome = .ok, .summary = null } },
        .{ .observation = .{ .computer_exited = .{ .computer = id, .helper_gen = 1 } } },
        .{ .observation = .{ .listeners_seen = .{ .computer = id, .helper_gen = 1, .listeners = .{} } } },
    };
    for (&bodies) |*body| h.update(try encodeSlot(slot, body, false, &slot_buf));
    var sum: [32]u8 = undefined;
    h.final(&sum);
    try testing.expectEqualStrings(uncaused_sum, &std.fmt.bytesToHex(sum, .lower));
}

test "a slot of an older format is read, and never with an observation that format does not have" {
    var buf: [limits.log_slot_size]u8 = undefined;
    var body: input.Body = undefined;
    const slot: Slot = .{ .input = 6, .save = 3, .history = ids.make(ids.HistoryId, 7), .wall_ns = 1, .awake_ns = 1 };
    const computer = ids.make(ids.ComputerId, 1);
    const listeners: input.Body = .{ .observation = .{ .listeners_seen = .{ .computer = computer, .helper_gen = 2, .listeners = .{} } } };
    const paused: input.Body = .{ .observation = .{ .computer_paused = .{ .computer = computer, .helper_gen = 2, .cause = .disk_full } } };
    try testing.expectEqual(@as(u16, 7), (try decodeSlot(try encodeSlotVersion(slot, &listeners, &buf, 7), &body)).format_version);
    try testing.expectError(error.LogDamaged, decodeSlot(try encodeSlotVersion(slot, &paused, &buf, 7), &body));
    try testing.expectError(error.LogDamaged, decodeSlot(try encodeSlotVersion(slot, &paused, &buf, 6), &body));
    try testing.expectEqual(@as(u16, 8), (try decodeSlot(try encodeSlot(slot, &listeners, false, &buf), &body)).format_version);
    try testing.expect(!needsNewest(try decodeSlot(try encodeSlot(slot, &listeners, false, &buf), &body), &body));
    try testing.expect(needsNewest(try decodeSlot(try encodeSlotVersion(slot, &paused, &buf, 8), &body), &body));
    try testing.expect(needsNewest(try decodeSlot(try encodeSlot(slot, &paused, false, &buf), &body), &body));
    try testing.expectEqual(slot_format_version, (try decodeSlot(try encodeSlot(slot, &paused, false, &buf), &body)).format_version);
    try testing.expectEqual(input.ComputerPaused{ .computer = computer, .helper_gen = 2, .cause = .disk_full }, body.observation.computer_paused);
    // A held request no rule can name, as a build that had no version 9 wrote it.
    const held: input.Body = .{ .observation = .{ .held = .{ .computer = computer, .helper_gen = 2, .fingerprint = @splat(1), .host = try api.Host.init("my_app.example.com"), .port = 443, .method = .{}, .path = .{}, .body_sha256 = null, .rule_version = 1 } } };
    for ([_]u16{ 7, 8 }) |format| try testing.expect(needsNewest(try decodeSlot(try encodeSlotVersion(slot, &held, &buf, format), &body), &body));
}

test "a driver's word that a drop goes on without its checkpoint, or that a computer holds all it can, is in the newest format alone" {
    var buf: [limits.log_slot_size]u8 = undefined;
    var body: input.Body = undefined;
    const slot: Slot = .{ .input = 6, .save = 3, .history = ids.make(ids.HistoryId, 7), .wall_ns = 1, .awake_ns = 1 };
    for (std.enums.values(effects.DriverFailure)) |failure| {
        const said: input.Body = .{ .driver = .{ .effect = @fromBackingInt(4), .op = @fromBackingInt(2), .outcome = .{ .failed = failure } } };
        const newest = failure == .cannot_save or failure == .checkpoints_full;
        try testing.expectEqual(if (newest) slot_format_version else slot_format_plain, (try decodeSlot(try encodeSlot(slot, &said, false, &buf), &body)).format_version);
        for ([_]u16{ 6, 7 }) |format| {
            const read = decodeSlot(try encodeSlotVersion(slot, &said, &buf, format), &body);
            if (newest) try testing.expectError(error.LogDamaged, read) else _ = try read;
        }
    }
}

test "v11 state and v8 projection with legacy 49152 forward host_port migrate and pass invariants" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);

    st.init(ids.make(ids.HistoryId, 0x55667788));
    st.last_input = 3;
    st.next.computer = 2;
    st.next.port = 2;
    st.next.operation = 1;
    st.next.effect = 1;

    const comp = ids.make(ids.ComputerId, 1);
    try st.computers.append(.{
        .id = comp,
        .name = try api.ComputerName.init("legacy"),
        .state = .running,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
        .read_hosts = .{},
        .helper_gen = 1,
        .policy_epoch = 1,
        .acked_epoch = 1,
    });
    var mark = state_mod.ComputerMark.init(comp);
    mark.last_helper_gen = 1;
    try st.computer_marks.append(mark);

    // Genuine v11 forward port allocated from legacy ephemeral range [49152, 49152 + limits.ports).
    try testing.expectEqual(@as(u16, 49152), limits.legacy_host_port_first);
    const legacy_port: api.PortRow = .{
        .id = ids.make(ids.PortId, 1),
        .computer = comp,
        .guest_port = 8080,
        .host_port = limits.legacy_host_port_first,
        .kind = .forward,
        .state = .open,
        .expires_awake_ns = 0,
        .granted_by = .you,
    };
    try st.ports.append(legacy_port);

    const ev: api.Event = .{ .port_opening = legacy_port };
    _ = try st.ring.append(&ev);
    st.ring.markEnd();

    // Encoding a v11 saved state with host_port = 49152, guest_port = 8080 must decode cleanly
    // instead of failing checkPorts with error.HostPortOutOfRange -> error.StateDamaged.
    const v11 = try encodeStateV11(st, 2, buf);
    const saved = try decodeState(v11, back);
    try testing.expectEqual(@as(u16, 11), saved.format_version);
    try testing.expectEqual(@as(u16, 1), back.ports.len);
    try testing.expectEqual(@as(u16, 49152), back.ports.items[0].host_port);
    try testing.expectEqual(@as(u16, 8080), back.ports.items[0].guest_port);
    try back.check();

    // A v8 projection carrying the legacy forward port must also satisfy projectionHolds.
    const proj = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj);
    const proj_back = try testing.allocator.create(projection.Projection);
    defer testing.allocator.destroy(proj_back);
    proj.fill(back);
    const pbytes = try encodeProjectionV8(proj, buf);
    try decodeProjectionV8(pbytes, proj_back);
    try testing.expectEqual(@as(u16, 49152), proj_back.ports.items[0].host_port);
    try testing.expect(invariants.projectionHolds(proj_back));

    // Boundary checks: past the legacy range and non-forward kinds in legacy range are still refused.
    back.ports.items[0].host_port = 49152 + limits.ports;
    try testing.expectError(error.HostPortOutOfRange, invariants.checkState(back));
    back.ports.items[0].host_port = 49152;
    back.ports.items[0].guest_port = 0;
    back.ports.items[0].kind = .preview;
    try testing.expectError(error.HostPortOutOfRange, invariants.checkState(back));
}

test "a saved state naming a host with an underscore is written in the newest format" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    st.init(ids.make(ids.HistoryId, 77));
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    try testing.expectEqual(state_format_uncaused, formatOf(st));

    const host = try api.Host.init("my_app.example.com");
    try st.rules.append(.{
        .computer = ids.make(ids.ComputerId, 1),
        .rule = .{
            .id = try api.RuleId.init("r1"),
            .action = .allow,
            .host = host,
            .method = .{},
            .path = .{},
            .reason = .{},
        },
    });
    try testing.expectEqual(state_format_version, formatOf(st));
    const bytes = try encodeState(st, 1, buf);
    try testing.expectEqual(state_format_version, std.mem.readInt(u16, bytes[s_format..][0..2], .little));
    st.rules.len = 0;
    try testing.expectEqual(state_format_uncaused, formatOf(st));

    var hosts: api.SecretHosts = .{};
    try hosts.append(host);
    try st.secrets.append(.{ .id = ids.make(ids.SecretId, 1), .name = try api.SecretName.init("s"), .hosts = hosts });
    try testing.expectEqual(state_format_version, formatOf(st));
}

/// An input that version 9 decides otherwise than the versions before: a rule decided the request the
/// ask line of `invariants.fixture` holds. Since version 9 that closes the line; before, it stays held.
/// Every format from 6 on has the input itself.
const ruled_hold: input.Body = .{ .observation = .{ .hold_ended = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .fingerprint = @splat(7), .how = .rule } } };

/// The slot after the state of `invariants.fixture`, saved as number 3.
fn slotAfterFixture(state: *const State) Slot {
    return .{ .input = state.last_input + 1, .save = 3, .history = state.history, .wall_ns = 1, .awake_ns = 1 };
}

test "a slot of formats 6 to 9 is played by the rules of its own version" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    try testing.expectEqual(.held, st.ask_lines.items[0].status);
    const saved = try encodeState(st, 3, buf);
    var slot_buf: [limits.log_slot_size]u8 = undefined;
    const cases = [_]struct { format: u16, rules: core.Rules, lines: u16, migrated: bool }{
        .{ .format = 6, .rules = .{ .forks = .as_source, .since_v9 = false }, .lines = 1, .migrated = true },
        .{ .format = 7, .rules = .{ .forks = .as_source, .since_v9 = false }, .lines = 1, .migrated = true },
        .{ .format = 8, .rules = .{ .forks = .never_open, .since_v9 = false }, .lines = 1, .migrated = false },
        .{ .format = 9, .rules = .{ .forks = .never_open, .since_v9 = true }, .lines = 0, .migrated = false },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("a slot of format {d}\n", .{case.format});
        const r = try replay(.none, back, saved, &.{try encodeSlotVersion(slotAfterFixture(st), &ruled_hold, &slot_buf, case.format)});
        try testing.expectEqual(@as(usize, 1), r.applied);
        try testing.expectEqual(case.migrated, r.migrated);
        try testing.expectEqual(case.lines, back.ask_lines.len);
        if (case.lines == 1) try testing.expectEqual(.held, back.ask_lines.items[0].status);
        try testing.expectEqual(case.rules, rulesOf(case.format));
    }
}

test "a slot of format 9 is played as it was decided, also by a build whose newest slot format is 10" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    var outputs: core.Outputs = undefined;
    var slot_buf: [limits.log_slot_size]u8 = undefined;
    invariants.fixture(st);
    const saved = try encodeState(st, 3, buf);
    const slot = try encodeSlotVersion(slotAfterFixture(st), &ruled_hold, &slot_buf, 9);
    const in = try input.fromLog(&ruled_hold);

    try core.applyLogged(.{ .forks = .never_open, .since_v9 = true }, st, &in, &outputs);
    try testing.expect(outputs.by_new_rule);
    const decided = api.digest(State, st);
    _ = try replay(.none, back, saved, &.{slot});
    try testing.expectEqualSlices(u8, &decided, &api.digest(State, back));

    // Were the rules of version 9 those of the newest format alone, such a build would make another
    // state of the slot: the comparison above tells the two apart.
    const later_newest = 10;
    invariants.fixture(st);
    try core.applyLogged(.{ .forks = .never_open, .since_v9 = 9 >= later_newest }, st, &in, &outputs);
    try testing.expect(!std.mem.eql(u8, &decided, &api.digest(State, st)));
}

test "a log that holds a slot of format 9 is one the build before does not read, whatever the slot says" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    const saved = try encodeState(st, 3, buf);
    // The input is one the build before reads: only the format of the slot tells.
    try testing.expect(olderReads(&ruled_hold));
    var now_buf: [limits.log_slot_size]u8 = undefined;
    var left_buf: [limits.log_slot_size]u8 = undefined;
    var left = slotAfterFixture(st);
    left.save = 2;
    for ([_]u16{ 6, 7, 8, 9 }) |format| {
        errdefer std.debug.print("a slot of format {d}\n", .{format});
        const alone = try replay(.none, back, saved, &.{try encodeSlotVersion(slotAfterFixture(st), &ruled_hold, &now_buf, format)});
        try testing.expectEqual(format == 9, alone.newest_slots);
        // The same of a slot left there by the save before.
        const plain = try encodeSlotVersion(slotAfterFixture(st), &ruled_hold, &now_buf, 8);
        const over = try replay(.none, back, saved, &.{ plain, try encodeSlotVersion(left, &ruled_hold, &left_buf, format) });
        try testing.expectEqual(@as(usize, 1), over.applied);
        try testing.expectEqual(format == 9, over.newest_slots);
    }
}

test "a state of formats 11 to 13 is read in its own layout, and a slot of format 9 is played on each" {
    const st = try testing.allocator.create(State);
    defer testing.allocator.destroy(st);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const buf = try testing.allocator.alloc(u8, state_size_max);
    defer testing.allocator.free(buf);
    invariants.fixture(st);
    // What each layout holds more than the one before: the cause of a pause, in 13 alone, and the
    // listeners, in 12 and 13.
    st.computers.items[2].state = .paused;
    st.computers.items[2].pause_cause = .disk_full;
    try st.check();
    var slot_buf: [limits.log_slot_size]u8 = undefined;
    const slot = try encodeSlotVersion(slotAfterFixture(st), &ruled_hold, &slot_buf, 9);
    for ([_]u16{ 11, 12, 13 }) |format| {
        errdefer std.debug.print("a state of format {d}\n", .{format});
        const saved = switch (format) {
            11 => try encodeStateV11(st, 3, buf),
            12 => try encodeStateV12(st, 3, buf),
            else => writeStateHeader(st, 3, 13, buf, (try api.encodeToBuffer(State, st, buf[state_header_size..])).len),
        };
        const read = try decodeState(saved, back);
        try testing.expectEqual(format, read.format_version);
        try testing.expectEqual(@as(u64, 3), read.save);
        try testing.expectEqual(if (format == 13) api.PauseCause.disk_full else null, back.computers.items[2].pause_cause);
        try testing.expectEqual(if (format == 11) 0 else st.listeners.len, back.listeners.len);
        if (format == 13) try testing.expectEqualSlices(u8, &api.digest(State, st), &api.digest(State, back));
        try back.check();

        const r = try replay(.none, back, saved, &.{slot});
        try testing.expectEqual(@as(usize, 1), r.applied);
        try testing.expectEqual(format == 11, r.migrated);
        try testing.expect(r.newest_slots);
        try testing.expectEqual(@as(usize, 0), back.ask_lines.len);
    }
}
