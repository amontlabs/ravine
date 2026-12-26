//! The C interface (`engine-client`), called through its exported symbols as the app calls them,
//! under `std.testing.allocator`, which fails a test that leaks a byte:
//!
//! - the header's numbers and layouts are the library's;
//! - every handle is checked on every call, and every buffer is freed once;
//! - two clients follow a live engine in lockstep, through a resync;
//! - a call sent again after the engine stopped mid-call is carried out once;
//! - a receipt exports the same way from the C interface as the engine renders it;
//! - `ravine_secrets_add` wipes the caller's copy of the value, and leaves no 8 bytes of it in a
//!   row on the caller's stack;
//! - a call sent again after a drop never ends in a refusal it may not deserve, and a number that
//!   left is never used for another call;
//! - a follow given a time below -1 is an invalid argument, and a close ends a call that waits for
//!   an engine that is gone at once;
//! - a handle is pinned to the history it opened on: after a rebuild its calls and reads fail
//!   with `RAVINE_HISTORY_CHANGED`, or `RAVINE_OUTCOME_UNKNOWN` for a call written before it, while a
//!   follow resyncs into the new history;
//! - a call queued behind a close returns `RAVINE_HANDLE_CLOSED` without reaching the engine, and
//!   a call whose request the engine reads, or whose reply it writes, after its handle was
//!   closed returns `RAVINE_OUTCOME_UNKNOWN`, never an acceptance;
//! - a call an engine took whole has an unknown outcome whatever the engine then at its socket
//!   says, a snapshot never waits behind a follow that connects again, and a call woken by
//!   `ravine_client_deinit` returns a status whose message is still there to read;
//! - `ravine_extension_manifest_read` answers every shipped manifest and every refusal as the
//!   engine reads them, with no library started, and frees every byte when memory runs out.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const recorder = @import("recorder");
const ravine = @import("ravine_client");
const client_mod = @import("client");
const h = @import("ravine_client_h");
const support = @import("support");
const ravine_bin = @import("ravine_bin");

const api = engine.api;
const sys = io.sys;
const testing = std.testing;
const gpa = testing.allocator;
const expectHolds = support.expectHolds;
const expectLacks = support.expectLacks;
/// The form's version, `"v"`, as JSON writes it.
const form_v = std.fmt.comptimePrint("{d}", .{io.json.form_version});

fn str(s: []const u8) ravine.RavineStr {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn waitCallEntered(handle: ravine.RavineClient, settle_ms: u32) !void {
    var backoff: support.Backoff = .{};
    const t0 = sys.tryAwakeNs() catch 0;
    while (ravine.callsIn(handle) == 0) {
        if ((sys.tryAwakeNs() catch 0) -| t0 >= 5 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
    if (settle_ms > 0) sys.sleepMs(settle_ms);
}

const no_str: ravine.RavineStr = .{ .ptr = null, .len = 0 };

/// Fails unless `st` is RAVINE_OK; frees its message either way.
fn expectOk(st: ravine.RavineStatus) !void {
    var s = st;
    defer _ = ravine.ravine_buf_free(&s.message);
    if (s.code != 0) {
        const msg = if (s.message.ptr) |p| p[0..s.message.len] else "";
        std.debug.print("status {d}: {s}\n", .{ s.code, msg });
        return error.TestUnexpectedResult;
    }
}

fn expectCode(code: i32, st: ravine.RavineStatus) !void {
    var s = st;
    defer _ = ravine.ravine_buf_free(&s.message);
    try testing.expectEqual(code, s.code);
}

fn bufText(b: *const ravine.RavineBuf) []const u8 {
    return if (b.ptr) |p| p[0..b.len] else "";
}

fn begin() !void {
    ravine.useAllocator(gpa);
    try expectOk(ravine.ravine_client_init());
}

fn end() !void {
    try expectOk(ravine.ravine_client_deinit());
    ravine.useAllocator(null);
}

/// Stops the library at the end of a test, failing loudly if a handle or a buffer was left open.
fn endChecked() void {
    const st = ravine.ravine_client_deinit();
    ravine.useAllocator(null);
    if (st.code != 0) std.debug.panic("ravine_client_deinit: {d}: a handle or a buffer was left open", .{st.code});
}

fn upper(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: [s.len]u8 = undefined;
        for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
        const final = out;
        return &final;
    }
}

test "the header's numbers and layouts are the library's" {
    inline for (@typeInfo(api.ErrorCode).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.ErrorCode, name))), @as(i64, @field(h, "RAVINE_" ++ upper(name))));
    }
    inline for (@typeInfo(ravine.Code).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(ravine.Code, name))), @as(i64, @field(h, "RAVINE_" ++ upper(name))));
    }
    inline for (.{ .{ ravine.RavineStr, h.RavineStr }, .{ ravine.RavineBuf, h.RavineBuf }, .{ ravine.RavineStatus, h.RavineStatus }, .{ ravine.RavineAccepted, h.RavineAccepted }, .{ ravine.RavineOptI64, h.RavineOptI64 }, .{ ravine.RavineOptU32, h.RavineOptU32 }, .{ ravine.RavineOptU64, h.RavineOptU64 }, .{ ravine.RavineFollow, h.RavineFollow }, .{ ravine.RavineImportSpec, h.RavineImportSpec } }) |pair| {
        try testing.expectEqual(@sizeOf(pair[1]), @sizeOf(pair[0]));
        inline for (@typeInfo(pair[0]).@"struct".field_names) |f| {
            try testing.expectEqual(@offsetOf(pair[1], f), @offsetOf(pair[0], f));
        }
    }
    try testing.expectEqual(@as(i64, @backingInt(api.NetworkMode.closed)), @as(i64, h.RAVINE_NETWORK_CLOSED));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.forward)), @as(i64, h.RAVINE_PORT_FORWARD));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.preview)), @as(i64, h.RAVINE_PORT_PREVIEW));
    try testing.expectEqual(@as(i64, @backingInt(api.ExportFormat.bundle)), @as(i64, h.RAVINE_EXPORT_BUNDLE));
    try testing.expectEqual(@as(i64, ravine.follow_resync), @as(i64, h.RAVINE_FOLLOW_RESYNC));
    try testing.expectEqual(@as(i64, api.version), @as(i64, h.RAVINE_PROTOCOL_VERSION));
}

test "W4A: every word and bit the header names has the protocol's number" {
    inline for (@typeInfo(api.NetworkMode).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.NetworkMode, name))), @as(i64, @field(h, "RAVINE_NETWORK_" ++ upper(name))));
    }
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.oneshot_callback)), @as(i64, h.RAVINE_PORT_ONESHOT_CALLBACK));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.forward)), @as(i64, h.RAVINE_PORT_FORWARD));
    try testing.expectEqual(@as(i64, @backingInt(api.PortKind.preview)), @as(i64, h.RAVINE_PORT_PREVIEW));
    inline for (@typeInfo(api.RuleAction).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.RuleAction, name))), @as(i64, @field(h, "RAVINE_RULE_" ++ upper(name))));
    }
    inline for (@typeInfo(api.AskAction).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.AskAction, name))), @as(i64, @field(h, "RAVINE_ASK_" ++ upper(name))));
    }
    inline for (@typeInfo(std.meta.Tag(api.ToolMatch)).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(std.meta.Tag(api.ToolMatch), name))), @as(i64, @field(h, "RAVINE_TOOL_" ++ upper(name))));
    }
    inline for (@typeInfo(api.ExportFormat).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.ExportFormat, name))), @as(i64, @field(h, "RAVINE_EXPORT_" ++ upper(name))));
    }
    inline for (@typeInfo(api.RecordIs).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.RecordIs, name))), @as(i64, @field(h, "RAVINE_RECORD_" ++ upper(name))));
    }
    inline for (@typeInfo(api.PanelWhere).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(api.PanelWhere, name))), @as(i64, @field(h, "RAVINE_PANEL_" ++ upper(name))));
    }
    inline for (@typeInfo(ravine.appcore.validate.TextKind).@"enum".field_names) |name| {
        try testing.expectEqual(@as(i64, @backingInt(@field(ravine.appcore.validate.TextKind, name))), @as(i64, @field(h, "RAVINE_TEXT_" ++ upper(name))));
    }
    // Every screen is not one of them.
    inline for (@typeInfo(api.PanelWhere).@"enum".field_names) |name| try testing.expect(@backingInt(@field(api.PanelWhere, name)) != h.RAVINE_PANEL_ALL);
    inline for (@typeInfo(api.RecordKind).@"enum".field_names) |name| {
        try testing.expectEqual(@as(u64, 1) << @backingInt(@field(api.RecordKind, name)), @as(u64, @field(h, "RAVINE_RECORD_KIND_" ++ upper(name))));
    }
    try testing.expectEqual(@as(i64, ravine.follow_none), @as(i64, h.RAVINE_FOLLOW_NONE));
    try testing.expectEqual(@as(i64, ravine.follow_events), @as(i64, h.RAVINE_FOLLOW_EVENTS));
    // Every word has its number in the header, and no number two words.
    try testing.expectEqual(3, @typeInfo(api.NetworkMode).@"enum".field_names.len);
    try testing.expectEqual(3, @typeInfo(api.PortKind).@"enum".field_names.len);
    try testing.expectEqual(7, @typeInfo(api.RecordKind).@"enum".field_names.len);
}

const c1_name_too_long: [api.ComputerName.capacity + 1]u8 = @splat('n');
const c1_secret_name_too_long: [api.SecretName.capacity + 1]u8 = @splat('s');
const c1_host_too_long: [api.Host.capacity + 1]u8 = @splat('h');
const c1_env_too_long: [api.EnvVar.capacity + 1]u8 = @splat('E');
const c1_label_too_long: [api.Label.capacity + 1]u8 = @splat('l');
const c1_service_name_too_long: [api.ServiceName.capacity + 1]u8 = @splat('s');

test "W4A-C1: a mutating call refused before it reaches the engine leaves its out cleared" {
    try begin();
    defer endChecked();
    // Each refusal the library makes itself, from what the call was given, on a handle that
    // does not even exist: what `out` held before is left as it was.
    const Case = struct { what: []const u8, call: *const fn (out: *ravine.RavineAccepted) ravine.RavineStatus };
    const cases = [_]Case{
        .{ .what = "setup, a name too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_computers_setup(1, str(&c1_name_too_long), @backingInt(api.NetworkMode.open), out);
            }
        }.f },
        .{ .what = "setup, no such network mode", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_computers_setup(1, str("main"), 9, out);
            }
        }.f },
        .{ .what = "set_mode, no such network mode", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_set_mode(1, 1, 0, out);
            }
        }.f },
        .{ .what = "allow_host, a host too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_allow_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "revoke_host, a host too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_revoke_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "read_host, a host too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_read_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "unread_host, a host too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_unread_host(1, 1, str(&c1_host_too_long), out);
            }
        }.f },
        .{ .what = "secrets_add, a name too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                var v = "value".*;
                const one_host = [_]ravine.RavineStr{str("api.example.com")};
                return ravine.ravine_secrets_add(1, str(&c1_secret_name_too_long), &one_host, one_host.len, &v, v.len, out);
            }
        }.f },
        .{ .what = "secrets_add, more hosts than a secret holds", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                var v = "value".*;
                const too_many_hosts: [api.secret_hosts_max + 1]ravine.RavineStr = @splat(str("api.example.com"));
                return ravine.ravine_secrets_add(1, str("token"), &too_many_hosts, too_many_hosts.len, &v, v.len, out);
            }
        }.f },
        .{ .what = "secrets_add, a value too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                const one_host = [_]ravine.RavineStr{str("api.example.com")};
                var value_too_long: [api.SecretValue.capacity + 1]u8 = @splat('v');
                return ravine.ravine_secrets_add(1, str("token"), &one_host, one_host.len, &value_too_long, value_too_long.len, out);
            }
        }.f },
        .{ .what = "secrets_attach, an env var too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_secrets_attach(1, 1, 1, str(&c1_env_too_long), out);
            }
        }.f },
        .{ .what = "checkpoints_create, a label too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_checkpoints_create(1, 1, str(&c1_label_too_long), out);
            }
        }.f },
        .{ .what = "checkpoints_fork, a name too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_checkpoints_fork(1, 1, 1, str(&c1_name_too_long), out);
            }
        }.f },
        .{ .what = "grant_service, a label too long", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_network_grant_service(1, 1, 11434, str(&c1_service_name_too_long), out);
            }
        }.f },
        .{ .what = "add_service_rule, no such field comparison", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                const values = [_]ravine.RavineStr{str("llama3")};
                return ravine.ravine_network_add_service_rule(1, 1, str("r"), h.RAVINE_RULE_ALLOW, 11434, str(""), str(""), str("model"), 9, &values, values.len, str(""), out);
            }
        }.f },
        .{ .what = "add_service_rule, more values than a field match holds", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                const values: [api.field_values_max + 1]ravine.RavineStr = @splat(str("llama3"));
                return ravine.ravine_network_add_service_rule(1, 1, str("r"), h.RAVINE_RULE_ALLOW, 11434, str(""), str(""), str("model"), h.RAVINE_FIELD_EQUALS, &values, values.len, str(""), out);
            }
        }.f },
        .{ .what = "add_service_rule, values with no key", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                const values = [_]ravine.RavineStr{str("llama3")};
                return ravine.ravine_network_add_service_rule(1, 1, str("r"), h.RAVINE_RULE_ALLOW, 11434, str(""), str(""), str(""), h.RAVINE_FIELD_EQUALS, &values, values.len, str(""), out);
            }
        }.f },
        .{ .what = "ports_open, no such kind", .call = struct {
            fn f(out: *ravine.RavineAccepted) ravine.RavineStatus {
                return ravine.ravine_ports_open(1, 1, 8080, 7, out);
            }
        }.f },
    };
    var failures: usize = 0;
    for (cases) |case| {
        // What a caller's `out` holds from before: a stack slot, or the answer to its last call.
        var out: ravine.RavineAccepted = undefined;
        @memset(std.mem.asBytes(&out), 0xaa);
        var st = case.call(&out);
        defer _ = ravine.ravine_buf_free(&st.message);
        try testing.expect(st.code != 0);
        // A failed call fills no field, and hands out no buffer, as `mutate` leaves every call
        // the engine refuses.
        if (!std.meta.eql(out, std.mem.zeroes(ravine.RavineAccepted))) {
            std.debug.print("{s}: status {d}, out left as it was (op {x}, details_json.ptr {?*})\n", .{ case.what, st.code, out.op, out.details_json.ptr });
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "every handle is checked on every call, and every buffer is freed once" {
    const not_init: i32 = @backingInt(ravine.Code.not_initialized);
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_engine_status(1, null));
    var stray: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectCode(not_init, ravine.ravine_engine_status(1, &stray));
    try begin();
    try expectCode(@backingInt(ravine.Code.already_initialized), ravine.ravine_client_init());

    var tmp = try support.TmpDir.make("c-handles");
    defer tmp.remove();
    var handle: ravine.RavineClient = 0;
    // No engine runs there yet.
    try expectCode(@backingInt(api.ErrorCode.engine_unreachable), ravine.ravine_client_open(str(tmp.path()), &handle));
    try testing.expectEqual(@as(u64, 0), handle);

    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    try expectOk(ravine.ravine_client_open(str(tmp.path()), &handle));
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_engine_status(handle, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), std.fmt.comptimePrint("\"version\":{d}", .{api.version})) != null);

    // A copy of a buffer freed already is refused, and so is the same struct freed twice.
    const copy = out;
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expect(out.ptr == null);
    try expectOk(ravine.ravine_buf_free(&out));
    var copy2 = copy;
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&copy2));
    var bogus_bytes: [4]u8 = .{ 1, 2, 3, 4 };
    var bogus: ravine.RavineBuf = .{ .ptr = &bogus_bytes, .len = 4 };
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&bogus));
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_buf_free(null));

    // Handles the library never issued, and one it closed.
    var acc: ravine.RavineAccepted = undefined;
    try expectCode(@backingInt(ravine.Code.invalid_handle), ravine.ravine_computers_start(0, 1, &acc));
    try expectCode(@backingInt(ravine.Code.invalid_handle), ravine.ravine_computers_start(handle + 100, 1, &acc));
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_computers_start(handle, 1, null));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_computers_start(handle, 1, &acc));
    try expectOk(ravine.ravine_client_close(handle));
    try expectCode(@backingInt(ravine.Code.handle_closed), ravine.ravine_computers_start(handle, 1, &acc));
    try expectCode(@backingInt(ravine.Code.handle_closed), ravine.ravine_client_close(handle));

    // A stop with a handle and a buffer still open frees them and says so.
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &handle));
    try expectOk(ravine.ravine_computers_list(handle, &out));
    try testing.expectEqual(@as(usize, 1), ravine.liveBuffers());
    try expectCode(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit());
    try expectCode(not_init, ravine.ravine_client_close(handle));
    ravine.useAllocator(null);
    stopped = true;
    try r.stop(gpa);
}

/// Follows until the client's state is at event `seq` of `history`.
fn followTo(handle: ravine.RavineClient, history: u128, seq: u64) !ravine.RavineFollow {
    var f: ravine.RavineFollow = undefined;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        try expectOk(ravine.ravine_engine_follow(handle, 50, &f));
        try expectOk(ravine.ravine_buf_free(&f.events_json));
        const same_history = f.history_hi == @as(u64, @intCast(history >> 64)) and f.history_lo == @as(u64, @truncate(history));
        if (same_history and f.seq > seq) {
            std.debug.print("a client is at {d}, past the engine's {d}\n", .{ f.seq, seq });
            return error.TestUnexpectedResult;
        }
        if (same_history and f.seq == seq) return f;
        if (tries > 400) return error.Timeout;
    }
}

fn snapshotOf(handle: ravine.RavineClient) ![]u8 {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_engine_snapshot(handle, &out));
    defer _ = ravine.ravine_buf_free(&out);
    return gpa.dupe(u8, bufText(&out));
}

/// Waits for the engine to be idle, then for both clients to reach its last event, and holds
/// their states against each other.
fn expectLockstep(a: ravine.RavineClient, b: ravine.RavineClient, e: *loop.Engine, data: []const u8) !void {
    try support.waitIdle(data);
    const last = e.state().ring.last;
    const history: u128 = @backingInt(e.state().history);
    const fa = try followTo(a, history, last);
    const fb = try followTo(b, history, last);
    try testing.expectEqual(fa.seq, fb.seq);
    try testing.expectEqual(fa.history_lo, fb.history_lo);
    const sa = try snapshotOf(a);
    defer gpa.free(sa);
    const sb = try snapshotOf(b);
    defer gpa.free(sb);
    try testing.expectEqualStrings(sa, sb);
}

test "two clients follow a live engine in lockstep, through a resync" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-lockstep");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var running = true;
    errdefer if (running) r.stop(gpa) catch {};

    var a: ravine.RavineClient = 0;
    var b: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &b));
    defer _ = ravine.ravine_client_close(b);
    var f: ravine.RavineFollow = undefined;
    try expectOk(ravine.ravine_engine_follow(b, 0, &f));
    try testing.expectEqual(ravine.follow_resync, f.kind);
    try expectOk(ravine.ravine_buf_free(&f.events_json));

    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try testing.expect(main != 0);
    try expectLockstep(a, b, r.engine, tmp.path());
    try expectOk(ravine.ravine_network_allow_host(b, main, str("pypi.org"), &acc));
    try expectOk(ravine.ravine_network_allow_host(a, main, str("api.github.com"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_host), ravine.ravine_network_allow_host(a, main, str("127.0.0.1"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_computers_setup(b, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try expectLockstep(a, b, r.engine, tmp.path());

    // B's events carry the change A made, numbered.
    try expectOk(ravine.ravine_network_set_mode(a, main, h.RAVINE_NETWORK_CLOSED, &acc));
    var tries: u32 = 0;
    var saw_mode = false;
    while (!saw_mode and tries < 200) : (tries += 1) {
        try expectOk(ravine.ravine_engine_follow(b, 50, &f));
        if (std.mem.indexOf(u8, bufText(&f.events_json), "\"kind\":\"network_mode\"") != null) saw_mode = true;
        try expectOk(ravine.ravine_buf_free(&f.events_json));
    }
    if (!saw_mode) std.debug.print("no network_mode event\n", .{});
    try testing.expect(saw_mode);
    try expectLockstep(a, b, r.engine, tmp.path());
    const snap = try snapshotOf(b);
    defer gpa.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"network_mode\":\"closed\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"pypi.org\"") != null);

    // The engine is rebuilt from nothing: a new history. Both clients start again from its
    // whole state, and never apply an event of the old history to it.
    running = false;
    try r.stop(gpa);
    support.removeTree(gpa, tmp.path());
    try sys.mkdirPrivate(tmp.path());
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    running = true;
    var resynced = false;
    tries = 0;
    while (!resynced and tries < 200) : (tries += 1) {
        try expectOk(ravine.ravine_engine_follow(b, 50, &f));
        if (f.kind == ravine.follow_resync) resynced = true;
        try expectOk(ravine.ravine_buf_free(&f.events_json));
    }
    if (!resynced) std.debug.print("no resync\n", .{});
    try testing.expect(resynced);
    const history: u128 = @backingInt(r.engine.state().history);
    try testing.expectEqual(@as(u64, @truncate(history)), f.history_lo);
    // A is pinned to the old history. Its next call cannot be written on the old connection,
    // finds the engine rebuilt, and fails with RAVINE_HISTORY_CHANGED; so does every call after
    // it. A handle opened again works in the new history.
    try expectCode(@backingInt(ravine.Code.history_changed), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try expectCode(@backingInt(ravine.Code.history_changed), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try expectOk(ravine.ravine_client_close(a));
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try expectLockstep(a, b, r.engine, tmp.path());
    running = false;
    try r.stop(gpa);
}

/// Rebuilds the engine `r` runs from nothing: it starts again in a new history.
fn rebuild(r: **support.Running, mock: *drivers.MockDriver, data: [:0]const u8) !void {
    try r.*.stop(gpa);
    support.removeTree(gpa, data);
    try sys.mkdirPrivate(data);
    r.* = try support.Running.start(gpa, .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
}

/// Follows until a follow says `RESYNC` in `history`.
fn followResyncInto(handle: ravine.RavineClient, history: u128) !void {
    var f: ravine.RavineFollow = undefined;
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        try expectOk(ravine.ravine_engine_follow(handle, 50, &f));
        try expectOk(ravine.ravine_buf_free(&f.events_json));
        const in_history = f.history_hi == @as(u64, @intCast(history >> 64)) and f.history_lo == @as(u64, @truncate(history));
        if (f.kind == ravine.follow_resync and in_history) return;
    }
    std.debug.print("no resync into the new history\n", .{});
    return error.TestUnexpectedResult;
}

/// A handle that mutated, one that only read and one that follows, through a rebuild: the first
/// two never reach the new history, the third resyncs into it.
fn pinnedThroughRebuild() !void {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-pinned");
    defer tmp.remove();
    // On the heap, so the stack a thread runs this on is the library's, not the mock's.
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var running = true;
    errdefer if (running) r.stop(gpa) catch {};
    const history_changed: i32 = @backingInt(ravine.Code.history_changed);
    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };

    var mutator: ravine.RavineClient = 0;
    var reader: ravine.RavineClient = 0;
    var follower: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &mutator));
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &reader));
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &follower));
    var acc: ravine.RavineAccepted = undefined;
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_computers_setup(mutator, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_computers_list(reader, &out));
    try expectOk(ravine.ravine_buf_free(&out));
    const old_history: u128 = @backingInt(r.engine.state().history);
    _ = try followTo(follower, old_history, r.engine.state().ring.last);

    try rebuild(&r, mock, tmp.path());
    const new_history: u128 = @backingInt(r.engine.state().history);
    try testing.expect(new_history != old_history);

    // The mutation cannot be written on the old connection, and finds the engine rebuilt. It and
    // every call and read after it fail, even the second mutation, whose computer id 1 and
    // session id 1 name rows of the new history.
    try expectCode(history_changed, ravine.ravine_computers_setup(mutator, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try expectCode(history_changed, ravine.ravine_computers_start(mutator, 1, &acc));
    try expectCode(history_changed, ravine.ravine_engine_status(mutator, &out));
    // A read first: it fails, and so do the mutations after it.
    try expectCode(history_changed, ravine.ravine_engine_status(reader, &out));
    try expectCode(history_changed, ravine.ravine_computers_list(reader, &out));
    try expectCode(history_changed, ravine.ravine_secrets_list(reader, &out));
    try expectCode(history_changed, ravine.ravine_record_query(reader, 0, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try expectCode(history_changed, ravine.ravine_receipts_export(reader, 1, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(history_changed, ravine.ravine_computers_setup(reader, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try testing.expectEqual(@as(usize, 0), ravine.liveBuffers());
    // The follow is not pinned: it says the engine was rebuilt, with the new history.
    try followResyncInto(follower, new_history);

    // Nothing of the two pinned handles reached the new history: no session, no computer.
    try testing.expectEqual(@as(usize, 0), r.engine.state().sessions.len);
    try testing.expectEqual(@as(usize, 0), r.engine.state().computers.len);

    // Closed and opened again, a handle works in the new history.
    try expectOk(ravine.ravine_client_close(mutator));
    try expectOk(ravine.ravine_client_close(reader));
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &mutator));
    try expectOk(ravine.ravine_computers_setup(mutator, str("main"), h.RAVINE_NETWORK_OPEN, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try expectOk(ravine.ravine_client_close(mutator));
    try expectOk(ravine.ravine_client_close(follower));
    running = false;
    try r.stop(gpa);
}

test "a handle is pinned to the history it opened on, and a follow resyncs into the new one" {
    try pinnedThroughRebuild();
}

fn pinnedOnThread(failed: *?anyerror) void {
    pinnedThroughRebuild() catch |err| {
        failed.* = err;
    };
}

test "a rebuild seen by a handle fits the stack an app's thread has" {
    for ([_]usize{ app_thread_stack, app_thread_stack / 2 }) |stack_size| {
        var failed: ?anyerror = null;
        const thread = try spawnWithStack(stack_size, pinnedOnThread, .{&failed});
        thread.join();
        if (failed) |err| {
            std.debug.print("on a stack of {d} bytes\n", .{stack_size});
            return err;
        }
    }
}

test "a call written before the engine was rebuilt has an unknown outcome, and the next fails with RAVINE_HISTORY_CHANGED" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-mid-rebuild");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine stops right after it flushes the setup, the second input after the register,
    // before its reply leaves.
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .crash_after_flushes = 2, .ops = &support.no_flush_sys });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var pending: Pending = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, Pending.run, .{&pending});
    try r.waitCrash(gpa);
    // The engine comes back rebuilt from nothing while the call waits to send it again.
    support.removeTree(gpa, tmp.path());
    try sys.mkdirPrivate(tmp.path());
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    t.join();
    // Carried out in the old history, or not: unknown. The next call fails at once.
    try expectCode(@backingInt(api.ErrorCode.outcome_unknown), pending.status);
    var acc: ravine.RavineAccepted = undefined;
    try expectCode(@backingInt(ravine.Code.history_changed), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    // Neither reached the new history.
    try testing.expectEqual(@as(usize, 0), r.engine.state().sessions.len);
    try testing.expectEqual(@as(usize, 0), r.engine.state().computers.len);
    stopped = true;
    try r.stop(gpa);
}

const Queued = struct {
    handle: ravine.RavineClient,
    status: ravine.RavineStatus = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn setup(self: *Queued) void {
        var acc: ravine.RavineAccepted = undefined;
        self.status = ravine.ravine_computers_setup(self.handle, str("main"), h.RAVINE_NETWORK_LIMITED, &acc);
        self.finish();
    }

    fn start(self: *Queued) void {
        var acc: ravine.RavineAccepted = undefined;
        self.status = ravine.ravine_computers_start(self.handle, 1, &acc);
        self.finish();
    }

    fn finish(self: *Queued) void {
        self.done.store(true, .release);
    }

    /// Whether the call returned within `ms`.
    fn returnedWithin(self: *Queued, ms: u32) bool {
        var waited: u32 = 0;
        while (!self.done.load(.acquire)) : (waited += 5) {
            if (waited >= ms) return false;
            sys.sleepMs(5);
        }
        return true;
    }
};

test "a call queued behind a close returns RAVINE_HANDLE_CLOSED without reaching the engine" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-queued");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    // In the engine's place, a socket that takes connections and never answers.
    try r.stop(gpa);
    var sock_buf: sys.PathBuf = undefined;
    const listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&sock_buf, tmp.path()));
    defer sys.close(listen_fd);
    var first: Queued = .{ .handle = a };
    const t1 = try std.Thread.spawn(.{}, Queued.setup, .{&first});
    // Once it connected there, the first call waits for a welcome, holding the handle's lock.
    try testing.expect(try io.socket.pollReadable(listen_fd, 5000));
    const conn = (try io.socket.acceptNext(listen_fd)) orelse return error.TestUnexpectedResult;
    defer sys.close(conn);
    // The second takes the handle, then waits behind the first.
    var second: Queued = .{ .handle = a };
    const t2 = try std.Thread.spawn(.{}, Queued.start, .{&second});
    var tries: u32 = 0;
    while (ravine.callsIn(a) < 2) : (tries += 1) {
        if (tries > 5000) return error.Timeout;
        sys.sleepMs(1);
    }
    try testing.expect(!first.done.load(.acquire));
    try expectOk(ravine.ravine_client_close(a));
    // The first gives up at once, though its retries had seconds left.
    const prompt = first.returnedWithin(1000);
    t1.join();
    t2.join();
    if (!prompt) std.debug.print("the first call went on retrying after the close\n", .{});
    try testing.expect(prompt);
    try testing.expect(first.status.code != 0);
    try expectOk(ravine.ravine_buf_free(&first.status.message));
    // The second never reached the client: closed, not unreachable, and nothing connected for it.
    try expectCode(@backingInt(ravine.Code.handle_closed), second.status);
    try testing.expect(!try io.socket.pollReadable(listen_fd, 0));
}

/// An engine at the socket that welcomes and registers, then holds the call it is sent until
/// the test lets it go: it reads the request only then, or reads it at once and replies only
/// then. Its reply accepts the call.
const HeldCallEngine = struct {
    listen_fd: sys.Fd,
    buf: *io.socket.FrameBuf,
    reply: *api.ReplyBody,
    /// Whether the request is read only once the engine is let go.
    read_late: bool,
    thread: std.Thread = undefined,
    /// The request is on the engine's side of the socket, read or not.
    holding: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    /// The engine read the request whole and wrote its acceptance.
    replied: std.atomic.Value(bool) = .init(false),

    fn serve(self: *HeldCallEngine) void {
        self.run() catch |err| std.debug.print("the held engine: {t}\n", .{err});
    }

    fn expectKind(self: *HeldCallEngine, fd: sys.Fd, kind: api.Kind) !api.Header {
        var count: u64 = 0;
        return switch (io.socket.readFrame(fd, self.buf, &count)) {
            .message => |m| if (m.header.kind == kind) m.header else error.UnexpectedKind,
            .closed, .bad, .refuse => error.Closed,
        };
    }

    fn waitReleased(self: *HeldCallEngine) !void {
        var waited: u32 = 0;
        while (!self.released.load(.acquire)) : (waited += 1) {
            if (waited > 5000) return error.Timeout;
            sys.sleepMs(1);
        }
    }

    fn run(self: *HeldCallEngine) !void {
        if (!try io.socket.pollReadable(self.listen_fd, 5000)) return error.Timeout;
        const fd = (try io.socket.acceptNext(self.listen_fd)) orelse return error.Timeout;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        _ = try self.expectKind(fd, .hello);
        const w: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(0xc105e), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        try io.socket.sendMessage(fd, self.buf, .welcome, 0, 0, &io.socket.no_nonce, &w);
        _ = try self.expectKind(fd, .register);
        const r: api.Registered = .{ .session = @fromBackingInt(1) };
        try io.socket.sendMessage(fd, self.buf, .registered, 1, 0, &io.socket.no_nonce, &r);
        if (!try io.socket.pollReadable(fd, 5000)) return error.Timeout;
        var request: api.Header = undefined;
        if (self.read_late) {
            self.holding.store(true, .release);
            try self.waitReleased();
            request = try self.expectKind(fd, .request);
        } else {
            request = try self.expectKind(fd, .request);
            self.holding.store(true, .release);
            try self.waitReleased();
        }
        self.reply.* = .{ .call = .{ .accepted = .{ .op = @fromBackingInt(7) } } };
        // The client's side is shut: the write may fail, or land where nothing reads it.
        io.socket.sendMessage(fd, self.buf, .reply, request.session, request.number, &io.socket.no_nonce, self.reply) catch {};
        self.replied.store(true, .release);
    }
};

/// A call written whole, held by the engine, then its handle closed and the engine let go.
fn heldCallClosed(read_late: bool) !void {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-held-close");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: HeldCallEngine = .{
        .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())),
        .buf = try gpa.create(io.socket.FrameBuf),
        .reply = try gpa.create(api.ReplyBody),
        .read_late = read_late,
    };
    defer {
        sys.close(engine_at.listen_fd);
        gpa.destroy(engine_at.buf);
        gpa.destroy(engine_at.reply);
    }
    engine_at.thread = try std.Thread.spawn(.{}, HeldCallEngine.serve, .{&engine_at});
    var joined = false;
    defer if (!joined) {
        engine_at.released.store(true, .release);
        engine_at.thread.join();
    };
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    var call: Queued = .{ .handle = a };
    var caller: ?std.Thread = null;
    var spawned = false;
    var closed = false;
    var status_freed = false;
    // Every way out closes the handle, which wakes the call, lets the engine go, joins both
    // threads and frees the call's status, before anything they point to goes.
    defer {
        if (!closed) _ = ravine.ravine_client_close(a);
        if (!joined) {
            engine_at.released.store(true, .release);
            engine_at.thread.join();
            joined = true;
        }
        if (caller) |th| th.join();
        if (spawned and !status_freed) _ = ravine.ravine_buf_free(&call.status.message);
    }
    caller = try std.Thread.spawn(.{}, Queued.start, .{&call});
    spawned = true;
    var tries: u32 = 0;
    while (!engine_at.holding.load(.acquire)) : (tries += 1) {
        if (tries > 5000) return error.Timeout;
        sys.sleepMs(1);
    }
    try testing.expect(!call.done.load(.acquire));
    try expectOk(ravine.ravine_client_close(a));
    closed = true;
    engine_at.released.store(true, .release);
    engine_at.thread.join();
    joined = true;
    caller.?.join();
    caller = null;
    try testing.expect(engine_at.replied.load(.acquire));
    if (call.status.code != @backingInt(api.ErrorCode.outcome_unknown)) {
        std.debug.print("a call closed while the engine held it ended with {d} ({s}), not RAVINE_OUTCOME_UNKNOWN\n", .{ call.status.code, bufText(&call.status.message) });
        return error.TestUnexpectedResult;
    }
    status_freed = true;
    try expectOk(ravine.ravine_buf_free(&call.status.message));
    try testing.expectEqual(@as(usize, 0), ravine.liveBuffers());
    // The closed handle connected nowhere again.
    try testing.expect(!try io.socket.pollReadable(engine_at.listen_fd, 0));
}

test "a call whose request the engine reads after its handle was closed returns RAVINE_OUTCOME_UNKNOWN, never an acceptance" {
    try heldCallClosed(true);
}

test "a call whose acceptance the engine writes after its handle was closed returns RAVINE_OUTCOME_UNKNOWN, never an acceptance" {
    try heldCallClosed(false);
}

const Pending = struct {
    handle: ravine.RavineClient,
    status: ravine.RavineStatus = undefined,
    accepted: ravine.RavineAccepted = undefined,

    fn run(self: *Pending) void {
        self.status = ravine.ravine_computers_setup(self.handle, str("main"), h.RAVINE_NETWORK_LIMITED, &self.accepted);
    }
};

test "a call sent again after the engine stopped mid-call is carried out once" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-retry");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine stops right after it flushes the setup, the second input after the register,
    // before its reply leaves.
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .crash_after_flushes = 2, .ops = &support.no_flush_sys });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);

    var pending: Pending = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, Pending.run, .{&pending});
    try r.waitCrash(gpa);
    r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    t.join();
    try expectOk(pending.status);
    try testing.expectEqual(@as(u64, 1), pending.accepted.computer);
    try support.waitIdle(tmp.path());

    // One computer, set up once.
    const st = r.engine.state();
    try testing.expectEqual(@as(u16, 1), st.computers.len);
    try testing.expectEqual(api.ComputerState.stopped, st.computers.items[0].state);
    try testing.expectEqual(@as(u64, 2), st.next.computer);
    var acc: ravine.RavineAccepted = undefined;
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    stopped = true;
    try r.stop(gpa);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Fails if a directory a bundle was made in is left beside `dir`'s entries.
fn expectNothingStaged(dir: [:0]const u8) !void {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |n| try testing.expect(!std.mem.startsWith(u8, n, ".ravine-export-"));
}

test "a receipt exports from the C interface as the engine renders it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-receipt");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);

    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_checkpoints_create(a, main, str("before"), &acc));
    const first = acc.checkpoint;
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_network_allow_host(a, main, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_checkpoints_create(a, main, no_str, &acc));
    const second = acc.checkpoint;
    try support.waitIdle(tmp.path());

    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_checkpoints_list(a, main, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"label\":\"before\"") != null);
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_receipts_list(a, main, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"to\":2") != null);
    try expectOk(ravine.ravine_buf_free(&out));

    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    const md = try gpa.dupe(u8, bufText(&out));
    defer gpa.free(md);
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    try testing.expect(std.mem.indexOf(u8, md, "host_allowed") != null);
    try testing.expect(std.mem.indexOf(u8, md, "## Reports (unverified)") != null);
    // The same receipt exports to the same bytes.
    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    try testing.expectEqualStrings(md, bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_JSONL, true, true, no_str, &out));
    try testing.expect(std.mem.startsWith(u8, bufText(&out), "{\"v\":3,\"kind\":\"receipt\",\"receipt\":2,"));
    try expectOk(ravine.ravine_buf_free(&out));

    // The engine writes exports outside its own data.
    var out_dir = try support.TmpDir.make("c-receipt-out");
    defer out_dir.remove();
    var inside_buf: sys.PathBuf = undefined;
    try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(try tmp.sub(&inside_buf, "export")), &out));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_MARKDOWN, false, false, str("relative/receipt.md"), &out));
    // A directory that holds the data is refused: a bundle put there would move the data.
    const parent = std.fs.path.dirname(tmp.path()).?;
    try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(parent), &out));
    // On a volume that ignores case, the data directory written in other case is still it.
    const base = std.fs.path.basename(tmp.path());
    var upper_name: [96]u8 = undefined;
    const up = std.ascii.upperString(upper_name[0..base.len], base);
    var upper_dir_buf: sys.PathBuf = undefined;
    const upper_dir = try sys.pathZ(&upper_dir_buf, "{s}/{s}", .{ parent, up });
    const ignores_case = if (sys.stat(upper_dir)) |_| true else |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => false,
    };
    if (ignores_case) {
        var upper_buf: sys.PathBuf = undefined;
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(try sys.pathZ(&upper_buf, "{s}/export", .{upper_dir})), &out));
    }
    var dest_buf: sys.PathBuf = undefined;
    const dest = try out_dir.sub(&dest_buf, "export");
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, no_str, &out));
    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(dest), &out));
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"kind\":\"written\"") != null);
    try expectOk(ravine.ravine_buf_free(&out));
    // A second export of the bundle takes the place of the first in one step.
    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, true, str(dest), &out));
    try expectOk(ravine.ravine_buf_free(&out));
    var gone_buf: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&gone_buf, "{s}/record.jsonl", .{dest})));
    var diffs_buf: sys.PathBuf = undefined;
    const diffs = try sys.readFileAlloc(gpa, try sys.pathZ(&diffs_buf, "{s}/diffs.json", .{dest}), 1 << 20);
    defer gpa.free(diffs);
    try testing.expect(std.mem.startsWith(u8, diffs, "{\"v\":3,\"diffs\":["));
    try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(dest), &out));
    try expectOk(ravine.ravine_buf_free(&out));
    var file_buf: sys.PathBuf = undefined;
    const md_file = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/receipt.md", .{dest}), 1 << 20);
    defer gpa.free(md_file);
    try testing.expectEqualStrings(md, md_file);
    for ([_][]const u8{ "record.jsonl", "diffs.json" }) |name| {
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/{s}", .{ dest, name }));
    }

    // A bundle takes the place of an empty directory or of an earlier bundle, never of a
    // directory that holds anything else: the swap would hide it and remove its files named as a
    // bundle's. Exported by receipt or between two checkpoints, the directory stays as it was.
    const Kept = enum { file, directory, link };
    const kept = [_]struct { name: []const u8, kind: Kept }{
        .{ .name = "notes.txt", .kind = .file },
        .{ .name = "sub", .kind = .directory },
        .{ .name = "diffs.json", .kind = .directory },
        .{ .name = "receipt.md", .kind = .link },
    };
    for (kept, 0..) |k, i| {
        var name_buf: [32]u8 = undefined;
        var held_buf: sys.PathBuf = undefined;
        const held = try out_dir.sub(&held_buf, try std.fmt.bufPrint(&name_buf, "held-{d}", .{i}));
        try sys.mkdirExclusive(held);
        // A file of the user's beside what is kept, named as a bundle's.
        try sys.writeFileAtomic(held, "record.jsonl", "mine\n");
        var entry_buf: sys.PathBuf = undefined;
        const entry = try sys.pathZ(&entry_buf, "{s}/{s}", .{ held, k.name });
        switch (k.kind) {
            .file => try sys.writeFileAtomic(held, k.name, "mine\n"),
            .directory => try sys.mkdirExclusive(entry),
            .link => try testing.expectEqual(@as(c_int, 0), std.c.symlink("record.jsonl", entry.ptr)),
        }
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(held), &out));
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export_between(a, main, first, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(held), &out));
        const names = try sys.listDir(gpa, held);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 2), names.len);
        const mine = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/record.jsonl", .{held}), 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
        if (k.kind == .file) {
            const notes = try sys.readFileAlloc(gpa, entry, 1 << 10);
            defer gpa.free(notes);
            try testing.expectEqualStrings("mine\n", notes);
        }
        const info = try sys.stat(entry);
        try testing.expectEqual(@as(sys.Info.Kind, switch (k.kind) {
            .file => .file,
            .directory => .directory,
            .link => .symlink,
        }), info.kind);
    }
    try expectNothingStaged(out_dir.path());
    // A directory that holds files named as a bundle's but no receipt.md, one that cannot be
    // read, and one whose receipt.md is not a regular file are not earlier bundles.
    {
        var only_buf: sys.PathBuf = undefined;
        const only = try out_dir.sub(&only_buf, "only-record");
        try sys.mkdirExclusive(only);
        try sys.writeFileAtomic(only, "record.jsonl", "mine\n");
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, true, true, str(only), &out));
        const mine = try sys.readFileAlloc(gpa, try sys.pathZ(&file_buf, "{s}/record.jsonl", .{only}), 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
        const names = try sys.listDir(gpa, only);
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 1), names.len);
    }
    // Root reads every directory, whatever its mode.
    if (sys.geteuid() != 0) {
        var shut_buf: sys.PathBuf = undefined;
        const shut = try out_dir.sub(&shut_buf, "unreadable");
        try sys.mkdirExclusive(shut);
        try sys.chmod(shut, 0);
        defer sys.chmod(shut, 0o700) catch |err| switch (err) {
            error.WriteFailed => @panic("the test directory cannot be given back its mode"),
        };
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(shut), &out));
    }
    {
        var fifo_dir_buf: sys.PathBuf = undefined;
        const fifo_dir = try out_dir.sub(&fifo_dir_buf, "fifo");
        try sys.mkdirExclusive(fifo_dir);
        var fifo_buf: sys.PathBuf = undefined;
        const fifo = try sys.pathZ(&fifo_buf, "{s}/receipt.md", .{fifo_dir});
        try testing.expectEqual(@as(c_int, 0), mkfifo(fifo.ptr, 0o600));
        try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(fifo_dir), &out));
        try testing.expectEqual(sys.Info.Kind.other, (try sys.stat(fifo)).kind);
    }
    try expectNothingStaged(out_dir.path());
    // An empty directory takes a bundle, by receipt and between two checkpoints.
    for (0..2) |i| {
        var name_buf: [32]u8 = undefined;
        var empty_buf: sys.PathBuf = undefined;
        const empty = try out_dir.sub(&empty_buf, try std.fmt.bufPrint(&name_buf, "empty-{d}", .{i}));
        try sys.mkdirExclusive(empty);
        if (i == 0) {
            try expectOk(ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(empty), &out));
        } else {
            try expectOk(ravine.ravine_receipts_export_between(a, main, first, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(empty), &out));
        }
        try expectOk(ravine.ravine_buf_free(&out));
        _ = try sys.stat(try sys.pathZ(&file_buf, "{s}/receipt.md", .{empty}));
    }
    try expectNothingStaged(out_dir.path());
    // A file or a link at the path is never written over by a bundle.
    try sys.writeFileAtomic(out_dir.path(), "plain", "mine\n");
    var plain_buf: sys.PathBuf = undefined;
    const plain = try out_dir.sub(&plain_buf, "plain");
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(plain), &out));
    {
        const mine = try sys.readFileAlloc(gpa, plain, 1 << 10);
        defer gpa.free(mine);
        try testing.expectEqualStrings("mine\n", mine);
    }
    var link_buf: sys.PathBuf = undefined;
    const link = try out_dir.sub(&link_buf, "link");
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(dest.ptr, link.ptr));
    try expectCode(@backingInt(api.ErrorCode.not_allowed), ravine.ravine_receipts_export(a, second, h.RAVINE_EXPORT_BUNDLE, false, false, str(link), &out));
    try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(link)).kind);
    // The bundle the link points to keeps every file of its last export.
    for ([_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" }) |name| {
        try testing.expectEqual(sys.Info.Kind.file, (try sys.stat(try sys.pathZ(&file_buf, "{s}/{s}", .{ dest, name }))).kind);
    }
    try expectNothingStaged(out_dir.path());
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), ravine.ravine_receipts_export(a, 99, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    stopped = true;
    try r.stop(gpa);
}

test "a panel shows a computer's record from the C interface as the engine folds it, the bytes the client reads" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-panels");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // A computer, then the boundary's lines of its model calls, written while the engine is away.
    const history = blk: {
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        var a: ravine.RavineClient = 0;
        try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
        var acc: ravine.RavineAccepted = undefined;
        try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
        try testing.expectEqual(@as(u64, 1), acc.computer);
        try support.waitIdle(tmp.path());
        try expectOk(ravine.ravine_client_close(a));
        const history: u128 = @backingInt(r.engine.state().history);
        stopped = true;
        try r.stop(gpa);
        break :blk history;
    };
    try support.writeModelCalls(gpa, tmp.path(), history, 1);
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    defer _ = ravine.ravine_buf_free(&out);

    try expectOk(ravine.ravine_panels_show(a, 1, str("anthropic"), str("anthropic-traffic"), &out));
    const shown = try gpa.dupe(u8, bufText(&out));
    defer gpa.free(shown);
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expect(std.mem.startsWith(u8, shown, "{\"id\":\"anthropic-traffic\",\"title\":\"Anthropic calls\",\"where\":\"traffic\",\"rows\":\"calls\","));
    try testing.expect(std.mem.indexOf(u8, shown, "\"skipped\":0,\"counted\":2,\"calls_split\":0,") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "{\"id\":\"output\",\"label\":\"Output tokens\",\"value\":360}") != null);
    try testing.expect(std.mem.indexOf(u8, shown, support.model_calls_models_rows) != null);
    // The client the command links reads the same bytes, and the panel named by its file too.
    {
        const rc = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
        defer rc.close();
        const got = try rc.read(&.{ .panels = .{ .show = .{ .computer = @fromBackingInt(1), .extension = try api.ExtensionId.init("anthropic"), .panel = try api.PanelId.init("anthropic-traffic") } } });
        defer got.deinit(gpa);
        switch (got) {
            .bytes => |b| try testing.expectEqualStrings(shown, b),
            .reply => return error.TestUnexpectedResult,
        }
    }
    try expectOk(ravine.ravine_panels_show(a, 1, str("anthropic"), str("traffic.json"), &out));
    try testing.expectEqualStrings(shown, bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    // The list: every panel, those of one screen, none of a screen with none.
    try expectOk(ravine.ravine_panels_list(a, h.RAVINE_PANEL_ALL, &out));
    const all = try gpa.dupe(u8, bufText(&out));
    defer gpa.free(all);
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expect(std.mem.startsWith(u8, all, "{\"panels\":[{\"extension\":\"anthropic\",\"panel\":\"anthropic-traffic\",\"title\":\"Anthropic calls\",\"where\":\"traffic\",\"refused\":null},"));
    try expectOk(ravine.ravine_panels_list(a, h.RAVINE_PANEL_TRAFFIC, &out));
    try testing.expectEqualStrings(all, bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_panels_list(a, h.RAVINE_PANEL_OVERVIEW, &out));
    try testing.expectEqualStrings("{\"panels\":[]}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    // Refusals, each with nothing handed out.
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_panels_show(a, 99, str("anthropic"), str("anthropic-traffic"), &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_panel), ravine.ravine_panels_show(a, 1, str("nobody"), str("anthropic-traffic"), &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_panel), ravine.ravine_panels_show(a, 1, str("anthropic"), str("nothing"), &out));
    const long: [api.PanelId.capacity + 1]u8 = @splat('p');
    try expectCode(@backingInt(api.ErrorCode.unknown_panel), ravine.ravine_panels_show(a, 1, str("anthropic"), str(&long), &out));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_panels_list(a, 9, &out));
    try testing.expect(out.ptr == null);
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_panels_list(a, 0, null));
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_panels_show(a, 1, str("anthropic"), str("anthropic-traffic"), null));
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_panels_show(a, 1, .{ .ptr = null, .len = 3 }, str("anthropic-traffic"), &out));
    try expectCode(@backingInt(ravine.Code.invalid_handle), ravine.ravine_panels_list(a + 100, 0, &out));

    stopped = true;
    try r.stop(gpa);
}

test "ravine_secrets_add wipes the caller's copy of the value" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-secret");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);

    var value = "ghp_0123456789abcdef".*;
    const hosts = [_]ravine.RavineStr{str("api.github.com")};
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_secrets_add(a, str("github"), &hosts, hosts.len, &value, value.len, &acc));
    try testing.expect(acc.secret != 0);
    try testing.expect(std.mem.indexOf(u8, bufText(&acc.details_json), "\"name\":\"github\"") != null);
    try expectOk(ravine.ravine_buf_free(&acc.details_json));
    for (value) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // A refused add wipes it too.
    var again = "ghp_other".*;
    try expectCode(@backingInt(api.ErrorCode.duplicate_secret_name), ravine.ravine_secrets_add(a, str("github"), &hosts, hosts.len, &again, again.len, &acc));
    for (again) |byte| try testing.expectEqual(@as(u8, 0), byte);

    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_secrets_list(a, &out));
    defer _ = ravine.ravine_buf_free(&out);
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "\"github\"") != null);
    try testing.expect(std.mem.indexOf(u8, bufText(&out), "ghp_") == null);
    stopped = true;
    try r.stop(gpa);
}

fn seqOf(snapshot: []const u8) !u64 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, snapshot, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, api.version), parsed.value.object.get("v").?.integer);
    return @intCast(parsed.value.object.get("seq").?.integer);
}

/// How far below a thread's first frame its stack is searched: well within the 512 KiB it is
/// started with.
const scanned_stack = 384 * 1024;

const SecretScan = struct {
    data: []const u8,
    name: []const u8,
    host: []const u8 = "api.github.com",
    /// The status the call ends with: 0 when it is carried out, else the refusal it gets before
    /// it is sent.
    code: i32 = 0,
    /// Leaves part of the value on the stack after the call, as a call that forgot to wipe it
    /// would: the search must find it.
    plant: Plant,
    /// Where the stack holds 8 bytes of the value in a row: a whole copy, or a piece of one.
    pieces: usize = 0,
    failed: ?anyerror = null,
};

const scanned_value = "tok_SCAN_7781_value";

/// What a scan leaves of the value on the stack: nothing, a whole copy, or only 8 bytes of it
/// in a row, as a register spilled with part of the value would.
const Plant = enum { none, whole, piece };

/// Leaves a copy of `value` in a frame that returns without wiping it.
noinline fn leaveCopy(value: []const u8) void {
    var local: [64]u8 = undefined;
    @memcpy(local[0..value.len], value);
    std.mem.doNotOptimizeAway(&local);
}

fn addThenScanThread(s: *SecretScan) void {
    var first: u8 = 0;
    addThenScan(s, @intFromPtr(&first)) catch |err| {
        s.failed = err;
    };
}

/// The fewest bytes of the value in a row the search counts as a piece of it.
const piece_len = 8;

/// Adds a secret, then counts the places on the stack below this frame that hold 8 bytes of its
/// value in a row, before any other call writes over them: a register spilled with part of the
/// value counts as much as a whole copy. A copy the call's own later frames wrote over is not
/// seen.
fn addThenScan(s: *SecretScan, top: usize) !void {
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(s.data), &a));
    defer _ = ravine.ravine_client_close(a);
    var value = scanned_value.*;
    const hosts = [_]ravine.RavineStr{str(s.host)};
    var acc: ravine.RavineAccepted = undefined;
    const st = lib("ravine_secrets_add")(a, str(s.name), &hosts, hosts.len, &value, value.len, &acc);
    switch (s.plant) {
        .none => {},
        .whole => leaveCopy(scanned_value),
        .piece => leaveCopy(scanned_value[5..][0..piece_len]),
    }
    var here: u8 = 0;
    const low = top - scanned_stack;
    const stack: [*]const volatile u8 = @ptrFromInt(low);
    var i: usize = 0;
    while (i + piece_len <= @intFromPtr(&here) - low) : (i += 1) {
        const found = for (0..scanned_value.len - piece_len + 1) |at| {
            var j: usize = 0;
            while (j < piece_len and stack[i + j] == scanned_value[at + j]) j += 1;
            if (j == piece_len) break true;
        } else false;
        if (found) s.pieces += 1;
    }
    if (s.code != 0) return expectCode(s.code, st);
    try expectOk(st);
    try expectOk(ravine.ravine_buf_free(&acc.details_json));
}

test "ravine_secrets_add leaves no 8 bytes of the value in a row on the caller's stack" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-secret-stack");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cases = [_]SecretScan{
        .{ .data = tmp.path(), .name = "scanned", .plant = .none },
        .{ .data = tmp.path(), .name = "planted", .plant = .whole },
        .{ .data = tmp.path(), .name = "piece", .plant = .piece },
        // Refused before it is sent, after the call was encoded and validated: a host the
        // engine does not take. A plant is found there too.
        .{ .data = tmp.path(), .name = "local", .host = "localhost", .code = @backingInt(api.ErrorCode.invalid_host), .plant = .none },
        .{ .data = tmp.path(), .name = "local-planted", .host = "localhost", .code = @backingInt(api.ErrorCode.invalid_host), .plant = .whole },
    };
    for (cases) |case| {
        var s = case;
        const thread = try spawnWithStack(app_thread_stack, addThenScanThread, .{&s});
        thread.join();
        if (s.failed) |err| return err;
        // A whole copy planted holds a piece of the value at each of its first bytes, and a
        // piece planted alone is found as well.
        const planted = switch (s.plant) {
            .none => false,
            .whole, .piece => true,
        };
        if ((s.pieces != 0) != planted) {
            std.debug.print("{s}: {d} places on the stack hold {d} bytes of the value in a row, with {t} planted\n", .{ s.name, s.pieces, piece_len, s.plant });
            return error.TestUnexpectedResult;
        }
    }
    stopped = true;
    try r.stop(gpa);
}

const RefuseScan = struct {
    client: *client_mod.Client,
    call: *const api.MutationCall,
    plant: Plant,
    code: ?api.ErrorCode = null,
    pieces: usize = 0,
};

fn refuseThenScanThread(s: *RefuseScan) void {
    var first: u8 = 0;
    refuseThenScan(s, @intFromPtr(&first));
}

/// Asks the client whether it refuses `s.call` before sending it, then counts the places on the
/// stack below this frame that hold 8 bytes of the value in a row. The call is on the heap: a
/// copy found on the stack is one checking it left there.
fn refuseThenScan(s: *RefuseScan, top: usize) void {
    s.code = s.client.refusedBeforeSending(s.call);
    switch (s.plant) {
        .none => {},
        .whole => leaveCopy(scanned_value),
        .piece => leaveCopy(scanned_value[5..][0..piece_len]),
    }
    var here: u8 = 0;
    const low = top - scanned_stack;
    const stack: [*]const volatile u8 = @ptrFromInt(low);
    var i: usize = 0;
    while (i + piece_len <= @intFromPtr(&here) - low) : (i += 1) {
        const found = for (0..scanned_value.len - piece_len + 1) |at| {
            var j: usize = 0;
            while (j < piece_len and stack[i + j] == scanned_value[at + j]) j += 1;
            if (j == piece_len) break true;
        } else false;
        if (found) s.pieces += 1;
    }
}

test "a secrets.add refused before it is sent leaves no 8 bytes of the value in a row on the stack" {
    var tmp = try support.TmpDir.make("c-secret-refused-stack");
    defer tmp.remove();
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .role = .app });
    defer cl.close();
    // On the heap, so that the only copies on the stack are those checking it made.
    const c = try gpa.create(api.MutationCall);
    defer gpa.destroy(c);
    for ([_]struct { name: []const u8, host: []const u8, code: api.ErrorCode }{
        // The name holds the value: refused before the call is encoded.
        .{ .name = "named_" ++ scanned_value, .host = "api.github.com", .code = .invalid_input },
        // A host the engine does not take: refused once the call is encoded and validated.
        .{ .name = "local", .host = "localhost", .code = .invalid_host },
    }) |case| for ([_]Plant{ .none, .whole }) |plant| {
        c.* = .{ .secrets = .{ .add = .{ .name = try .init(case.name), .allowed_hosts = .{}, .value = try .init(scanned_value) } } };
        defer std.crypto.secureZero(u8, std.mem.asBytes(c));
        try api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", c)).allowed_hosts.append(try .init(case.host));
        var s: RefuseScan = .{ .client = cl, .call = c, .plant = plant };
        const thread = try spawnWithStack(app_thread_stack, refuseThenScanThread, .{&s});
        thread.join();
        try testing.expectEqual(@as(?api.ErrorCode, case.code), s.code);
        if ((s.pieces != 0) != (plant != .none)) {
            std.debug.print("{s}: {d} places on the stack hold {d} bytes of the value in a row, with {t} planted\n", .{ case.name, s.pieces, piece_len, plant });
            return error.TestUnexpectedResult;
        }
    };
    stopped = true;
    try r.stop(gpa);
}

test "a follow after a snapshot hands out the next event, never one past it" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-baseline");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var b: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &b));
    defer _ = ravine.ravine_client_close(b);

    var round: usize = 0;
    while (round < 5) : (round += 1) {
        // The round before left an operation on the computer, its setup or a host being
        // allowed: until it ends, the engine refuses the next call on that computer.
        try support.waitIdle(tmp.path());
        const snap = try snapshotOf(a);
        defer gpa.free(snap);
        const n = try seqOf(snap);
        // Another client changes the state after the snapshot.
        var acc: ravine.RavineAccepted = undefined;
        if (round == 0) {
            try expectOk(ravine.ravine_computers_setup(b, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
        } else {
            // A host not yet allowed, so that the call changes the state.
            const hosts = [_][]const u8{ "", "pypi.org", "crates.io", "dns.google", "registry.npmjs.org" };
            try expectOk(ravine.ravine_network_allow_host(b, 1, str(hosts[round]), &acc));
        }
        var f: ravine.RavineFollow = undefined;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            try expectOk(ravine.ravine_engine_follow(a, 100, &f));
            defer _ = ravine.ravine_buf_free(&f.events_json);
            if (f.kind == ravine.follow_resync) break;
            if (f.kind == ravine.follow_events) {
                // The first event handed out is the one right after the snapshot.
                const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&f.events_json), .{});
                defer parsed.deinit();
                try testing.expectEqual(@as(i64, api.version), parsed.value.object.get("v").?.integer);
                const first = parsed.value.object.get("events").?.array.items[0].object.get("seq").?.integer;
                try testing.expectEqual(@as(i64, @intCast(n + 1)), first);
                break;
            }
            if (tries > 100) {
                std.debug.print("round {d}: kind {d} seq {d} after snapshot at {d}\n", .{ round, f.kind, f.seq, n });
                return error.Timeout;
            }
        }
    }
    stopped = true;
    try r.stop(gpa);
}

/// A computer's opinions as an engine hands them out, three lines a page, whose file the helper cuts
/// and writes again once a page was read: what its append could not write whole is taken off.
const CutOpinions = struct {
    const before = [_][]const u8{ "{\"n\":1}", "{\"n\":2}", "{\"n\":3}", "{\"n\":4}" };
    const after = [_][]const u8{ "{\"n\":1}", "{\"n\":2}", "{\"new\":3}", "{\"new\":4}", "{\"new\":5}", "{\"new\":6}", "{\"new\":7}" };
    var asks: std.atomic.Value(usize) = .init(0);
    /// The file is another one each time it is asked for.
    var restless: bool = false;
    /// Said for the line the next page starts after, in place of the last one handed out.
    var says_next: ?u64 = null;

    fn answer(call: *const api.ReadCall, out: *api.ReplyBody) bool {
        const q = switch (call.*) {
            .record => |r| switch (r) {
                .opinions => |q| q,
                else => return false,
            },
            else => return false,
        };
        const n = asks.fetchAdd(1, .monotonic);
        const file: []const []const u8 = if (n == 0 or (restless and n % 2 == 0)) &before else &after;
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const from: usize = @intCast(q.after_line orelse 0);
        const upto = @min(file.len, from + @min(3, q.limit orelse 3));
        for (file[from..upto]) |l| w.print("{s}\n", .{l}) catch return false;
        out.* = .{ .read = .{ .record_opinions = .{ .lines = api.RecordText.init(w.buffered()) catch return false, .next_seq = if (upto < file.len) says_next orelse upto else null } } };
        return true;
    }
};

test "opinions whose file is cut and written again between two pages are read again, never half of each" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-cut-opinions");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    defer fake.stop();
    fake.answer_read = CutOpinions.answer;
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    const whole = "{\"n\":1}\n{\"n\":2}\n{\"new\":3}\n{\"new\":4}\n{\"new\":5}\n{\"new\":6}\n{\"new\":7}\n";
    for ([_]struct { limit: ?u32, want: []const u8 }{
        .{ .limit = null, .want = whole },
        .{ .limit = 5, .want = whole[0..std.mem.find(u8, whole, "{\"new\":6}").?] },
        .{ .limit = 3, .want = "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n" },
    }) |case| {
        CutOpinions.asks.store(0, .monotonic);
        var out: ravine.RavineBuf = undefined;
        try expectOk(ravine.ravine_record_opinions(a, 1, .{ .present = case.limit != null, .value = case.limit orelse 0 }, .{ .present = false, .value = 0 }, &out));
        defer _ = ravine.ravine_buf_free(&out);
        try testing.expectEqualStrings(case.want, bufText(&out));
    }
    // One that is never the same is read as far as it was, and no further.
    CutOpinions.restless = true;
    defer CutOpinions.restless = false;
    CutOpinions.asks.store(0, .monotonic);
    var out: ravine.RavineBuf = undefined;
    try expectOk(ravine.ravine_record_opinions(a, 1, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    defer _ = ravine.ravine_buf_free(&out);
    try testing.expectEqualStrings("{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n", bufText(&out));
    try testing.expect(CutOpinions.asks.load(.monotonic) <= 16);
    // An engine whose pages do not move on is not followed.
    CutOpinions.restless = false;
    defer CutOpinions.says_next = null;
    for ([_]u64{ 0, 2 }) |next| {
        CutOpinions.says_next = next;
        CutOpinions.asks.store(1, .monotonic);
        var none: ravine.RavineBuf = undefined;
        try expectCode(h.RAVINE_PROTOCOL_VIOLATION, ravine.ravine_record_opinions(a, 1, .{ .present = false, .value = 0 }, .{ .present = true, .value = 2 }, &none));
    }
}

test "a follow says which of the imports it tells copied a folder that Git ignores" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-ignored");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_computers_start(a, 1, &acc));
    try support.waitIdle(tmp.path());

    // What the driver leaves of an import, for whichever operation it turns out to be.
    const imports = "/computers/c-0000000000000001/imports";
    for ([_][]const u8{ "/computers", "/computers/c-0000000000000001", imports }) |sub| {
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}{s}", .{ tmp.path(), sub }));
    }
    const Case = struct { kind: []const u8, failed: bool = false, says: bool, text: []const u8 = "Git ignores this folder. It was copied because you chose it.\n", words: ?[]const u8 = null };
    const cases = [_]Case{
        // A name of bytes that are no text, as a disk can hold one, is shown and spoils no answer.
        .{ .kind = "why", .says = false, .text = "/Users/me/caf\xc3\xa9/\xff could not be opened.", .words = "/Users/me/caf\u{e9}/\\xff could not be opened." },
        .{ .kind = "why", .failed = true, .says = false, .text = "/Users/me/a says what Git ignores here, and it cannot be read.", .words = "/Users/me/a says what Git ignores here, and it cannot be read." },
        .{ .kind = "ignored", .says = true },
        // Nothing was copied.
        .{ .kind = "ignored", .failed = true, .says = false },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        for (0..16) |op| {
            var dir_buf: sys.PathBuf = undefined;
            var name_buf: [32]u8 = undefined;
            try sys.writeFileAtomic(try sys.pathZ(&dir_buf, "{s}{s}", .{ tmp.path(), imports }), try std.fmt.bufPrint(&name_buf, "{x:0>16}.{s}", .{ op, case.kind }), case.text);
        }
        defer for (0..16) |op| {
            var path_buf: sys.PathBuf = undefined;
            sys.unlink(sys.pathZ(&path_buf, "{s}{s}/{x:0>16}.{s}", .{ tmp.path(), imports, op, case.kind }) catch unreachable) catch {};
        };
        mock.import_answer = if (case.failed) .{ .failed = .destination_exists } else null;
        gpa.free(try snapshotOf(a));
        const spec: ravine.RavineImportSpec = .{ .source = str("/Users/me/app/build"), .dest = str("build"), .include_ignored = false, .include_env = false, .https_remotes = false };
        try expectOk(ravine.ravine_computers_import(a, 1, &spec, &acc));
        try support.waitIdle(tmp.path());
        const told = for (0..100) |_| {
            var f: ravine.RavineFollow = undefined;
            try expectOk(ravine.ravine_engine_follow(a, 100, &f));
            defer _ = ravine.ravine_buf_free(&f.events_json);
            try testing.expect(f.kind != ravine.follow_resync);
            if (f.kind != ravine.follow_events or std.mem.indexOf(u8, bufText(&f.events_json), "\"files_imported\"") == null) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&f.events_json), .{});
            defer parsed.deinit();
            if (case.words) |words| {
                const notes = (parsed.value.object.get("import_notes") orelse return error.TestUnexpectedResult).array.items;
                try testing.expectEqual(@as(usize, 1), notes.len);
                try testing.expectEqual(@as(i64, @intCast(acc.op)), notes[0].object.get("op").?.integer);
                try testing.expectEqualStrings(words, notes[0].object.get("words").?.string);
            } else try testing.expect(parsed.value.object.get("import_notes") == null);
            const copied = parsed.value.object.get("ignored_folders_copied") orelse break false;
            try testing.expectEqual(@as(usize, 1), copied.array.items.len);
            try testing.expectEqual(@as(i64, @intCast(acc.op)), copied.array.items[0].integer);
            break true;
        } else return error.Timeout;
        try testing.expectEqual(case.says, told);
    }
    stopped = true;
    try r.stop(gpa);
}

const BlockedFollow = struct {
    handle: ravine.RavineClient,
    status: ravine.RavineStatus = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BlockedFollow) void {
        var f: ravine.RavineFollow = undefined;
        self.status = ravine.ravine_engine_follow(self.handle, -1, &f);
        _ = ravine.ravine_buf_free(&f.events_json);
        self.done.store(true, .release);
    }
};

test "a close or a stop wakes a call waiting on another thread" {
    try begin();
    var tmp = try support.TmpDir.make("c-wake");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    const snap = try snapshotOf(a);
    gpa.free(snap);

    // A follow that would wait for ever, woken by a close.
    var blocked: BlockedFollow = .{ .handle = a };
    const t = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked});
    var t_joined = false;
    errdefer if (!t_joined) {
        _ = ravine.ravine_client_close(a);
        t.join();
        _ = ravine.ravine_buf_free(&blocked.status.message);
        _ = ravine.ravine_client_deinit();
        ravine.useAllocator(null);
    };
    try waitCallEntered(a, 40);
    if (blocked.done.load(.acquire)) std.debug.print("follow returned at once: {d}\n", .{blocked.status.code});
    try testing.expect(!blocked.done.load(.acquire));
    try expectOk(ravine.ravine_client_close(a));
    t.join();
    t_joined = true;
    try testing.expect(blocked.status.code != 0);
    _ = ravine.ravine_buf_free(&blocked.status.message);
    try expectCode(@backingInt(ravine.Code.handle_closed), ravine.ravine_client_close(a));

    // The same with the whole library stopped under it: the stop waits for the call.
    var c: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &c));
    try testing.expect(c > a);
    const snap2 = try snapshotOf(c);
    gpa.free(snap2);
    var blocked2: BlockedFollow = .{ .handle = c };
    const t2 = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked2});
    var t2_joined = false;
    errdefer if (!t2_joined) {
        _ = ravine.ravine_client_deinit();
        t2.join();
        _ = ravine.ravine_buf_free(&blocked2.status.message);
        ravine.useAllocator(null);
    };
    try waitCallEntered(c, 40);
    try expectCode(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit());
    t2.join();
    t2_joined = true;
    try testing.expect(blocked2.done.load(.acquire));
    ravine.useAllocator(null);

    // A handle is never issued twice, across a stop and a start.
    try begin();
    var d: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &d));
    try testing.expect(d > c);
    try expectCode(@backingInt(ravine.Code.handle_closed), ravine.ravine_client_close(c));
    try expectOk(ravine.ravine_client_close(d));
    try end();
    stopped = true;
    try r.stop(gpa);
}

test "the record's kinds and limits, and the details of a secret" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-record");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try support.waitIdle(tmp.path());

    var value = "tok_details".*;
    const hosts = [_]ravine.RavineStr{str("api.github.com")};
    try expectOk(ravine.ravine_secrets_add(a, str("gh"), &hosts, hosts.len, &value, value.len, &acc));
    try expectOk(ravine.ravine_buf_free(&acc.details_json));
    const secret = acc.secret;
    try expectOk(ravine.ravine_secrets_attach(a, secret, 1, str("GH_TOKEN"), &acc));
    try testing.expect(std.mem.indexOf(u8, bufText(&acc.details_json), "ravine-secret-") != null);
    try expectOk(ravine.ravine_buf_free(&acc.details_json));
    try support.waitIdle(tmp.path());

    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_record_query(a, 1, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_record_query(a, 1, none, none, .{ .present = true, .value = h.RAVINE_RECORD_KIND_CONTROL }, h.RAVINE_RECORD_FACT, .{ .present = true, .value = 2 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bufText(&out), "\n"));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_record_query(a, 1, none, none, .{ .present = true, .value = h.RAVINE_RECORD_KIND_REPORT }, h.RAVINE_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(ravine.ravine_buf_free(&out));
    // `ravine_record_browse`: limit 0 returns exact totals with no lines; paging and search work over the C API.
    var next_before: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    var total_lines: u64 = 0;
    var report_count: u64 = 0;
    try expectOk(ravine.ravine_record_browse(a, 1, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, no_str, &out, &next_before, &total_lines, &report_count));
    try testing.expectEqual(@as(usize, 0), out.len);
    try testing.expect(!next_before.present);
    try testing.expect(total_lines >= 2);
    try testing.expectEqual(@as(u64, 0), report_count);
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_record_browse(a, 1, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_FACT, .{ .present = true, .value = 1 }, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, str("GH_TOKEN"), &out, &next_before, &total_lines, &report_count));
    try expectHolds(bufText(&out), "GH_TOKEN");
    try expectOk(ravine.ravine_buf_free(&out));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_ports_list(a, 99, &out));
    // The handle is checked before anything else, even for a query of no line.
    try expectCode(@backingInt(ravine.Code.invalid_handle), ravine.ravine_record_query(a + 100, 1, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    stopped = true;
    try r.stop(gpa);
}

test "a query of no line still names an unknown computer" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-limit0");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    defer _ = ravine.ravine_buf_free(&out);
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_record_query(a, 99, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
    stopped = true;
    try r.stop(gpa);
}

/// The engine's wall clock in the test below, which the test sets back as macOS can.
var stepped_wall_ns: std.atomic.Value(i64) = .init(0);

fn steppedWallNs(_: *anyopaque) sys.ClockError!i64 {
    return stepped_wall_ns.load(.acquire);
}

/// The seq and the time of one line a record query handed out.
const SeqTime = struct { seq: u64, time_ns: i64 };

/// The seq and the time of each line of `lines`, in order.
fn seqTimes(lines: []const u8) ![]SeqTime {
    var all: std.ArrayList(SeqTime) = .empty;
    errdefer all.deinit(gpa);
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(struct { seq: u64, time: []const u8 }, gpa, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const time_ns = io.json.parseRfc3339(parsed.value.time) orelse return error.TestUnexpectedResult;
        try all.append(gpa, .{ .seq = parsed.value.seq, .time_ns = time_ns });
    }
    return all.toOwnedSlice(gpa);
}

/// The lines of `lines` after the one whose seq is `after`, as they are.
fn linesAfter(lines: []const u8, after: u64) ![]const u8 {
    var at: usize = 0;
    while (at < lines.len) {
        const stop = std.mem.indexOfScalarPos(u8, lines, at, '\n') orelse return error.TestUnexpectedResult;
        const one = try seqTimes(lines[at .. stop + 1]);
        defer gpa.free(one);
        if (one[0].seq > after) return lines[at..];
        at = stop + 1;
    }
    return lines[lines.len..];
}

test "a record query after a line hands out the lines past it, whatever the wall clock did" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-after-seq");
    defer tmp.remove();
    const t0: i64 = 1_800_000_000_000_000_000;
    stepped_wall_ns.store(t0, .release);
    var vtable = support.no_flush_sys.vtable.*;
    vtable.wallNs = steppedWallNs;
    const ops: sys.Sys = .{ .ctx = support.no_flush_sys.ctx, .vtable = &vtable };
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &ops });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    var a_open = true;
    defer if (a_open) {
        _ = ravine.ravine_client_close(a);
    };
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try support.waitIdle(tmp.path());

    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };
    const all_kinds: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    const no_limit: ravine.RavineOptU32 = .{ .present = false, .value = 0 };
    const from_start: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    defer _ = ravine.ravine_buf_free(&out);

    const held = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(held);
    const held_lines = try seqTimes(held);
    defer gpa.free(held_lines);
    try testing.expect(held_lines.len > 0);
    const last_held = held_lines[held_lines.len - 1];

    // The wall clock steps back an hour; the lines written next are older than the last one held.
    stepped_wall_ns.store(t0 - 3_600 * std.time.ns_per_s, .release);
    try expectOk(ravine.ravine_network_allow_host(a, 1, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_network_revoke_host(a, 1, str("pypi.org"), &acc));
    try support.waitIdle(tmp.path());

    const whole = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(whole);
    const whole_lines = try seqTimes(whole);
    defer gpa.free(whole_lines);
    try testing.expect(whole_lines.len > held_lines.len);
    const head = whole_lines[whole_lines.len - 1].seq;

    // From the last line's time, the new lines are not there: their times are before it.
    {
        const since = try takeText(ravine.ravine_record_query(a, 1, .{ .present = true, .value = last_held.time_ns }, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, &out), &out);
        defer gpa.free(since);
        const since_lines = try seqTimes(since);
        defer gpa.free(since_lines);
        for (since_lines) |l| try testing.expect(l.seq <= last_held.seq);
    }
    // After the last line's seq, they all are, in order, though older than the line before them.
    {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(try linesAfter(whole, last_held.seq), after);
        const after_lines = try seqTimes(after);
        defer gpa.free(after_lines);
        try testing.expectEqual(whole_lines.len - held_lines.len, after_lines.len);
        for (after_lines, 1..) |l, i| {
            try testing.expectEqual(last_held.seq + i, l.seq);
            try testing.expect(l.time_ns < last_held.time_ns);
        }
    }
    // After 0 is the whole record.
    {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = 0 }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(whole, after);
    }
    // After the head, or past it, is no line, and no failure.
    inline for (.{ 0, 1, 1000 }) |past| {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = head + past }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings("", after);
    }
    // With a limit, the first lines past it.
    {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 1 }, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        const after_lines = try seqTimes(after);
        defer gpa.free(after_lines);
        try testing.expectEqual(@as(usize, 1), after_lines.len);
        try testing.expectEqual(last_held.seq + 1, after_lines[0].seq);
    }
    // With limit 0 and after_seq: no line, and no failure.
    {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = true, .value = last_held.seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings("", after);
    }
    // With a time too: only the lines that pass both filters.
    {
        try testing.expect(held_lines.len >= 2);
        const after = try takeText(ravine.ravine_record_query(a, 1, .{ .present = true, .value = t0 }, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = held_lines[0].seq }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(try linesAfter(held, held_lines[0].seq), after);
    }

    // A record of several pages, read from a line in the middle, with and without a limit.
    {
        const history = @backingInt(r.engine.state().history);
        try expectOk(ravine.ravine_client_close(a));
        a_open = false;
        stopped = true;
        try r.stop(gpa);

        {
            var rec_buf: sys.PathBuf = undefined;
            const rec_dir = try sys.pathZ(&rec_buf, "{s}/record/h{x:0>32}/c1", .{ tmp.path(), history });
            var scope = try recorder.Scope.openWithSys(gpa, &ops, rec_dir, 1);
            defer scope.close();
            const FillerFields = struct {
                pub fn writeFields(_: @This(), jw: *io.json.Stringify) io.json.Error!void {
                    try jw.objectField("host");
                    try jw.write("pypi.org");
                }
            };
            for (0..2_000) |_| {
                try scope.append(t0, "host_allowed", .{ .outside_fact = .boundary }, FillerFields{});
            }
            try scope.commit();
        }

        r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &ops });
        stopped = false;
        try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
        a_open = true;
    }
    const long = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, &out), &out);
    defer gpa.free(long);
    try testing.expect(long.len > 3 * @as(usize, api.RecordText.capacity));
    const long_lines = try seqTimes(long);
    defer gpa.free(long_lines);
    const middle = long_lines[long_lines.len / 3].seq;
    const rest = try linesAfter(long, middle);
    try testing.expect(rest.len > api.RecordText.capacity);
    // Page by page: the pages, put together, are the same lines, and there is more than one.
    {
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(ravine.ravine_record_query_pages(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
        try testing.expect(pages.count > 1);
        try testing.expect(pages.each_ends_a_line);
        try testing.expectEqualStrings(long, pages.text.items);
    }
    {
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(ravine.ravine_record_query_pages(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = middle }, Pages.on, &pages));
        try testing.expectEqualStrings(rest, pages.text.items);
    }
    {
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, .{ .present = true, .value = middle }, &out), &out);
        defer gpa.free(after);
        try testing.expectEqualStrings(rest, after);
    }
    {
        const rest_lines = std.mem.count(u8, rest, "\n");
        const limit: u32 = @intCast(rest_lines - 1);
        const after = try takeText(ravine.ravine_record_query(a, 1, none, none, all_kinds, h.RAVINE_RECORD_ALL, .{ .present = true, .value = limit }, .{ .present = true, .value = middle }, &out), &out);
        defer gpa.free(after);
        const last_start = std.mem.lastIndexOfScalar(u8, rest[0 .. rest.len - 1], '\n').? + 1;
        try testing.expectEqualStrings(rest[0..last_start], after);
    }
    stopped = true;
    try r.stop(gpa);
}

test "a snapshot after an input that failed is the last whole state, and the next follow starts again" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-half");
    defer tmp.remove();
    const broken = [_]api.EventRecord{
        .{ .seq = @fromBackingInt(1), .ends_input = false, .event = .{ .secret_added = .{ .secret = @fromBackingInt(1), .name = try api.SecretName.init("s") } } },
        .{ .seq = @fromBackingInt(2), .ends_input = true, .event = .{ .secret_host = .{ .secret = @fromBackingInt(9), .host = try api.Host.init("pypi.org") } } },
    };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{ &broken, &.{} });
    defer fake.stop();
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);

    const whole = try snapshotOf(a);
    defer gpa.free(whole);
    try testing.expectEqual(@as(u64, 0), try seqOf(whole));
    // The input that cannot be applied arrives: the follow fails, by name.
    var f: ravine.RavineFollow = undefined;
    var st = ravine.ravine_engine_follow(a, 2000, &f);
    _ = ravine.ravine_buf_free(&f.events_json);
    try testing.expectEqual(@as(i32, @backingInt(ravine.Code.protocol_violation)), st.code);
    _ = ravine.ravine_buf_free(&st.message);

    const after = try snapshotOf(a);
    defer gpa.free(after);
    if (!std.mem.eql(u8, whole, after)) std.debug.print("the snapshot after the input that failed is at event {d}: {s}\n", .{ try seqOf(after), after });
    try testing.expectEqualStrings(whole, after);
    // The caller holds a state the client can no longer follow from: the next follow says so.
    try expectOk(ravine.ravine_engine_follow(a, 2000, &f));
    _ = ravine.ravine_buf_free(&f.events_json);
    try testing.expectEqual(ravine.follow_resync, f.kind);
}

test "the C interface is the app's: its calls and its follows say so" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-role");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{&.{}});
    defer fake.stop();
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var f: ravine.RavineFollow = undefined;
    try expectOk(ravine.ravine_engine_follow(a, 2000, &f));
    _ = ravine.ravine_buf_free(&f.events_json);
    var roles_buf: [16]api.ClientRole = undefined;
    const roles = fake.rolesSeen(&roles_buf);
    // One hello for the calls, one for the follower.
    try testing.expect(roles.len >= 2);
    for (roles) |role| try testing.expectEqual(api.ClientRole.app, role);
}

test "AUDIT-C: a follow that waits less than -1 ms is an invalid argument, and the process lives" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-timeout");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{&.{}});
    defer fake.stop();
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var f: ravine.RavineFollow = undefined;
    // The first follow makes the follower; the waits come after it.
    try expectOk(ravine.ravine_engine_follow(a, 0, &f));
    try expectOk(ravine.ravine_buf_free(&f.events_json));
    for ([_]i32{ -2, -1000, std.math.minInt(i32) }) |timeout_ms| {
        try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_engine_follow(a, timeout_ms, &f));
        try testing.expectEqual(ravine.follow_none, f.kind);
        try testing.expect(f.events_json.ptr == null);
    }
    // The handle still follows.
    try expectOk(ravine.ravine_engine_follow(a, 0, &f));
    try expectOk(ravine.ravine_buf_free(&f.events_json));
}

test "AUDIT-M: a call sent again after a drop and answered session_evicted or number_too_low has an unknown outcome" {
    for ([_]api.ErrorCode{ .session_evicted, .number_too_low }) |code| {
        try begin();
        defer endChecked();
        var tmp = try support.TmpDir.make("c-retry-refused");
        defer tmp.remove();
        const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
        defer fake.stop();
        // The first send is carried out, and the connection drops before its reply. When it is
        // sent again the engine no longer knows the session, or took a later number since: it
        // cannot give the first reply.
        fake.answerRequests(&.{ .close, .{ .reply = .{ .refused = code } } });
        var a: ravine.RavineClient = 0;
        try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
        defer _ = ravine.ravine_client_close(a);
        var acc: ravine.RavineAccepted = undefined;
        try expectCode(@backingInt(api.ErrorCode.outcome_unknown), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
        // The number is never used for another call: the next goes in a session of its own.
        try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), ravine.ravine_computers_setup(a, str("other"), h.RAVINE_NETWORK_LIMITED, &acc));
        var seen_buf: [16][2]u64 = undefined;
        const seen = fake.requestsSeen(&seen_buf);
        try testing.expectEqual(@as(usize, 3), seen.len);
        try testing.expectEqualSlices(u64, &.{ 1, 1 }, &seen[1]);
        try testing.expectEqualSlices(u64, &.{ 2, 1 }, &seen[2]);
    }
}

test "AUDIT-N: a call whose reply does not read leaves its number to no other call" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-garbled");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    defer fake.stop();
    // The engine took the call, and its reply does not read: the call may have been carried out.
    fake.answerRequests(&.{.garbage});
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var acc: ravine.RavineAccepted = undefined;
    try expectCode(@backingInt(ravine.Code.protocol_violation), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), ravine.ravine_network_allow_host(a, 1, str("pypi.org"), &acc));
    var seen_buf: [16][2]u64 = undefined;
    const seen = fake.requestsSeen(&seen_buf);
    try testing.expectEqual(@as(usize, 2), seen.len);
    try testing.expectEqualSlices(u64, &.{ 1, 1 }, &seen[0]);
    // Not number 1 of session 1 again, which the engine would refuse as content_differs.
    try testing.expectEqualSlices(u64, &.{ 2, 1 }, &seen[1]);
}

test "AUDIT-N: a call that runs out of memory once it was sent leaves the next call its own number" {
    var tmp = try support.TmpDir.make("eng-oom-after-send");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const cl = try client_mod.Client.open(failing.allocator(), tmp.path(), .{});
    defer cl.close();
    // Every allocation from here fails: none may come between the call leaving and its reply.
    failing.fail_index = failing.alloc_index;
    const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
    _ = cl.call(&setup) catch |err| switch (err) {
        error.OutOfMemory => {},
        else => return err,
    };
    failing.fail_index = std.math.maxInt(usize);
    try support.waitIdle(tmp.path());
    // The engine carried the setup out: an unrelated call is carried out too, never refused
    // as a repeat of it.
    const allow: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    const reply = try cl.call(&allow);
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("the next call was refused: {t}\n", .{code});
            return error.TestUnexpectedResult;
        },
    }
    stopped = true;
    try r.stop(gpa);
}

test "a call after an unknown outcome opens its session on a new connection when the engine closed the one it had" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-unknown-idle");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    defer fake.stop();
    // The first send is carried out and the connection drops before its reply. Sent again, the
    // call finds its session evicted: its outcome is unknown, and its connection stays open.
    fake.answerRequests(&.{ .close, .{ .reply = .{ .refused = .session_evicted } } });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var acc: ravine.RavineAccepted = undefined;
    try expectCode(@backingInt(api.ErrorCode.outcome_unknown), ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    // The engine closes that connection, idle since.
    fake.closeConnections();
    // Every call after it is answered: the first opens a session of its own on a new connection.
    for (0..3) |_| try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), ravine.ravine_computers_setup(a, str("other"), h.RAVINE_NETWORK_LIMITED, &acc));
    var seen_buf: [16][2]u64 = undefined;
    const seen = fake.requestsSeen(&seen_buf);
    try testing.expectEqual(@as(usize, 5), seen.len);
    for ([_][2]u64{ .{ 1, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 2, 2 }, .{ 2, 3 } }, seen) |want, got| try testing.expectEqualSlices(u64, &want, &got);
}

fn closedIdle(e: *const loop.Engine) bool {
    return e.stats.load(.closed_idle) >= 1;
}

test "a call whose session was evicted and whose connection was closed while idle is carried out in a new session" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-evicted-idle");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .idle_timeout_ms = 300, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    // As many clients as the engine keeps sessions, each opening one: the handle's session, used
    // longest ago, is evicted.
    for (0..engine.core.limits.sessions) |_| {
        const other = try client_mod.Client.open(gpa, tmp.path(), .{});
        other.close();
    }
    // The engine closes the handle's connection, idle too long.
    try support.waitFor(10_000, r.engine, closedIdle);
    // The call fails to leave on that connection, leaves on a new one, finds its session
    // evicted, and is carried out in a session of its own.
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    try testing.expectEqual(@as(u64, 1), acc.computer);
    try support.waitIdle(tmp.path());
    try testing.expectEqual(@as(u16, 1), r.engine.state().computers.len);
    stopped = true;
    try r.stop(gpa);
}

/// A read on a handle whose engine is gone, which the client tries again and again.
const RetryingRead = struct {
    handle: ravine.RavineClient,
    status: ravine.RavineStatus = undefined,

    fn run(self: *RetryingRead) void {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        self.status = ravine.ravine_engine_status(self.handle, &out);
        _ = ravine.ravine_buf_free(&out);
    }
};

test "AUDIT-D: a close and a stop of the library end a call that waits for an engine that is gone, at once" {
    try begin();
    var tmp = try support.TmpDir.make("c-gone");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    var b: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &b));
    try r.stop(gpa);

    // The engine is gone: each read connects again, and again, for retries × retry_delay_ms.
    var on_a: RetryingRead = .{ .handle = a };
    const ta = try std.Thread.spawn(.{}, RetryingRead.run, .{&on_a});
    var ta_joined = false;
    errdefer if (!ta_joined) {
        _ = ravine.ravine_client_close(a);
        ta.join();
        _ = ravine.ravine_buf_free(&on_a.status.message);
        _ = ravine.ravine_client_deinit();
        ravine.useAllocator(null);
    };
    try waitCallEntered(a, 50);
    var t0 = try sys.tryAwakeNs();
    try expectOk(ravine.ravine_client_close(a));
    ta.join();
    ta_joined = true;
    const close_ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expect(on_a.status.code != 0);
    _ = ravine.ravine_buf_free(&on_a.status.message);

    var on_b: RetryingRead = .{ .handle = b };
    const tb = try std.Thread.spawn(.{}, RetryingRead.run, .{&on_b});
    var tb_joined = false;
    errdefer if (!tb_joined) {
        _ = ravine.ravine_client_deinit();
        tb.join();
        _ = ravine.ravine_buf_free(&on_b.status.message);
        ravine.useAllocator(null);
    };
    try waitCallEntered(b, 50);
    t0 = try sys.tryAwakeNs();
    try expectCode(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit());
    const deinit_ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    tb.join();
    tb_joined = true;
    ravine.useAllocator(null);
    try testing.expect(on_b.status.code != 0);
    if (close_ms >= 1000 or deinit_ms >= 1000) {
        std.debug.print("a close took {d} ms to end its call, a stop {d} ms\n", .{ close_ms, deinit_ms });
        return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------------------------------------
// Calls across an engine replaced, a follow that connects again, and a library that stops
// ---------------------------------------------------------------------------------------------

/// An engine that takes one call whole and goes away before it answers, and a newer engine at its
/// socket that speaks no version of the client's: an engine updated while a call was under way.
const ReplacedEngine = struct {
    listen_fd: sys.Fd,
    buf: *io.socket.FrameBuf,
    thread: std.Thread = undefined,
    /// Whether the first engine read the call whole.
    took_call: std.atomic.Value(bool) = .init(false),

    fn serve(self: *ReplacedEngine) void {
        self.first() catch |err| std.debug.print("the first engine: {t}\n", .{err});
        self.newer() catch |err| std.debug.print("the newer engine: {t}\n", .{err});
    }

    fn next(self: *ReplacedEngine) !sys.Fd {
        if (!try io.socket.pollReadable(self.listen_fd, 5000)) return error.Timeout;
        const fd = (try io.socket.acceptNext(self.listen_fd)) orelse return error.Timeout;
        io.socket.setTimeouts(fd, 5000);
        return fd;
    }

    fn expectKind(self: *ReplacedEngine, fd: sys.Fd, kind: api.Kind) !void {
        var count: u64 = 0;
        switch (io.socket.readFrame(fd, self.buf, &count)) {
            .message => |m| if (m.header.kind != kind) return error.UnexpectedKind,
            .closed, .bad, .refuse => return error.Closed,
        }
    }

    /// Welcomes, registers, and reads the call whole, then closes without a reply.
    fn first(self: *ReplacedEngine) !void {
        const fd = try self.next();
        defer sys.close(fd);
        try self.expectKind(fd, .hello);
        const w: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(0xfa4e), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        try io.socket.sendMessage(fd, self.buf, .welcome, 0, 0, &io.socket.no_nonce, &w);
        try self.expectKind(fd, .register);
        const r: api.Registered = .{ .session = @fromBackingInt(1) };
        try io.socket.sendMessage(fd, self.buf, .registered, 1, 0, &io.socket.no_nonce, &r);
        try self.expectKind(fd, .request);
        self.took_call.store(true, .release);
    }

    /// Refuses the hello of the connection that comes next, as an engine of another version.
    fn newer(self: *ReplacedEngine) !void {
        const fd = try self.next();
        defer sys.close(fd);
        try self.expectKind(fd, .hello);
        const e: api.ErrorMsg = .{ .code = .version_unsupported };
        try io.socket.sendMessage(fd, self.buf, .error_msg, 0, 0, &io.socket.no_nonce, &e);
    }
};

test "W2B-2: a call an engine took whole before a newer one replaced it has an unknown outcome, whatever the newer one says" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-replaced");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: ReplacedEngine = .{
        .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())),
        .buf = try gpa.create(io.socket.FrameBuf),
    };
    defer {
        sys.close(engine_at.listen_fd);
        gpa.destroy(engine_at.buf);
    }
    engine_at.thread = try std.Thread.spawn(.{}, ReplacedEngine.serve, .{&engine_at});
    defer engine_at.thread.join();
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var acc: ravine.RavineAccepted = undefined;
    var st = ravine.ravine_computers_start(a, 1, &acc);
    defer _ = ravine.ravine_buf_free(&st.message);
    try testing.expect(engine_at.took_call.load(.acquire));
    // The engine that went away read the call whole: it may have carried it out. What the
    // engine now at the socket speaks says nothing of that.
    if (st.code != @backingInt(api.ErrorCode.outcome_unknown)) {
        std.debug.print("a call the engine took whole ended with {d} ({s}), not RAVINE_OUTCOME_UNKNOWN\n", .{ st.code, bufText(&st.message) });
        return error.TestUnexpectedResult;
    }
}

/// A snapshot on a thread of its own, as the app's interface asks for one while another thread
/// follows.
const SnapshotCall = struct {
    handle: ravine.RavineClient,
    status: ravine.RavineStatus = undefined,
    out: ravine.RavineBuf = .{ .ptr = null, .len = 0 },
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SnapshotCall) void {
        self.status = ravine.ravine_engine_snapshot(self.handle, &self.out);
        self.done.store(true, .release);
    }
};

test "W2B-3: a snapshot never waits behind a follow that connects again to an engine that does not answer" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-wedged");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    var fake_stopped = false;
    defer if (!fake_stopped) fake.stop();
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    var a_open = true;
    defer if (a_open) {
        _ = ravine.ravine_client_close(a);
    };
    // The follower is made, and the caller holds its state.
    const first = try snapshotOf(a);
    defer gpa.free(first);

    // The engine goes away, and its socket is taken by one that takes connections and never
    // answers them: an engine stopped in a debugger, or held up in a long write.
    fake.stop();
    fake_stopped = true;
    var pbuf: sys.PathBuf = undefined;
    const wedged = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path()));
    defer sys.close(wedged);
    // A follow sees its connection closed; the next connects again, and waits for a welcome.
    var f: ravine.RavineFollow = undefined;
    try expectOk(ravine.ravine_engine_follow(a, 0, &f));
    _ = ravine.ravine_buf_free(&f.events_json);
    var reconnecting: BlockedFollow = .{ .handle = a };
    const tf = try std.Thread.spawn(.{}, BlockedFollow.run, .{&reconnecting});
    var tf_joined = false;
    errdefer if (!tf_joined) {
        if (a_open) {
            _ = ravine.ravine_client_close(a);
            a_open = false;
        }
        tf.join();
        _ = ravine.ravine_buf_free(&reconnecting.status.message);
    };
    if (!try io.socket.pollReadable(wedged, 5000)) return error.Timeout;
    const peer_fd = (try io.socket.acceptNext(wedged)) orelse return error.Timeout;
    defer sys.close(peer_fd);
    try waitCallEntered(a, 20);

    // The state the caller holds is there to hand out: a snapshot needs no engine.
    var snap: SnapshotCall = .{ .handle = a };
    const ts = try std.Thread.spawn(.{}, SnapshotCall.run, .{&snap});
    var ts_joined = false;
    errdefer if (!ts_joined) {
        if (a_open) {
            _ = ravine.ravine_client_close(a);
            a_open = false;
        }
        ts.join();
        _ = ravine.ravine_buf_free(&snap.status.message);
        _ = ravine.ravine_buf_free(&snap.out);
    };
    var backoff: support.Backoff = .{};
    const wait_t0 = sys.tryAwakeNs() catch 0;
    while (!snap.done.load(.acquire) and (sys.tryAwakeNs() catch 0) -| wait_t0 < std.time.ns_per_s) backoff.wait();
    const waited = ((sys.tryAwakeNs() catch 0) -| wait_t0) / std.time.ns_per_ms;
    const held = !snap.done.load(.acquire);
    // A close wakes the follow, and with it anything waiting behind it.
    try expectOk(ravine.ravine_client_close(a));
    a_open = false;
    tf.join();
    tf_joined = true;
    ts.join();
    ts_joined = true;
    _ = ravine.ravine_buf_free(&reconnecting.status.message);
    _ = ravine.ravine_buf_free(&snap.status.message);
    _ = ravine.ravine_buf_free(&snap.out);
    if (held) {
        std.debug.print("a snapshot still waited after {d} ms, behind a follow that connects again\n", .{waited});
        return error.TestUnexpectedResult;
    }
}

test "W2B-5: a call woken by ravine_client_deinit returns a status whose message is still there to read" {
    try begin();
    var tmp = try support.TmpDir.make("c-stop-message");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var c: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &c));
    const snap = try snapshotOf(c);
    gpa.free(snap);
    var blocked: BlockedFollow = .{ .handle = c };
    const t = try std.Thread.spawn(.{}, BlockedFollow.run, .{&blocked});
    var t_joined = false;
    errdefer if (!t_joined) {
        _ = ravine.ravine_client_deinit();
        t.join();
        _ = ravine.ravine_buf_free(&blocked.status.message);
        ravine.useAllocator(null);
    };
    try waitCallEntered(c, 40);
    try expectCode(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit());
    t.join();
    t_joined = true;
    ravine.useAllocator(null);
    stopped = true;
    try r.stop(gpa);
    // The woken call returned after the stop: its status is its caller's, who reads its message
    // as the header says. A message the stop already freed would be memory no longer the
    // caller's, which the test's allocator fills with 0xaa.
    try testing.expect(blocked.status.code != 0);
    const message = bufText(&blocked.status.message);
    for (message) |ch| {
        if (!(std.ascii.isLower(ch) or ch == '_')) {
            std.debug.print("the message of a call woken by the stop reads {x}: memory the stop freed\n", .{message});
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Every exported function
// ---------------------------------------------------------------------------------------------

/// Every function the library exports, as the header declares them.
const exported = [_][]const u8{
    "ravine_client_init",                  "ravine_client_deinit",           "ravine_buf_free",                 "ravine_client_open",
    "ravine_client_close",                 "ravine_engine_status",           "ravine_engine_snapshot",          "ravine_engine_follow",
    "ravine_engine_stop",                  "ravine_computers_setup",         "ravine_computers_list",           "ravine_computers_get",
    "ravine_computers_start",              "ravine_computers_stop",          "ravine_computers_pause",          "ravine_computers_resume",
    "ravine_computers_drop",               "ravine_computers_ssh_info",      "ravine_network_set_mode",         "ravine_network_allow_host",
    "ravine_network_revoke_host",          "ravine_network_read_host",       "ravine_network_unread_host",      "ravine_network_list_hosts",
    "ravine_secrets_add",                  "ravine_secrets_list",            "ravine_secrets_attach",           "ravine_secrets_detach",
    "ravine_secrets_delete",               "ravine_checkpoints_create",      "ravine_checkpoints_list",         "ravine_checkpoints_restore",
    "ravine_checkpoints_fork",             "ravine_checkpoints_diff",        "ravine_links_list_pending",       "ravine_links_approve",
    "ravine_links_deny",                   "ravine_ports_list",              "ravine_ports_open",               "ravine_ports_close",
    "ravine_record_query",                 "ravine_record_query_pages",      "ravine_record_browse",            "ravine_record_head",
    "ravine_record_verify",                "ravine_record_opinions",         "ravine_receipts_list",            "ravine_receipts_get",
    "ravine_receipts_get_between",         "ravine_receipts_export",         "ravine_receipts_export_between",  "ravine_extension_manifest_read",
    "ravine_network_add_rule",             "ravine_extension_files_check",   "ravine_extension_refusal_about",  "ravine_network_remove_rule",
    "ravine_network_ask_unlisted",         "ravine_network_list_rules",      "ravine_network_list_asks",        "ravine_network_answer_ask",
    "ravine_network_dismiss_ask",          "ravine_network_add_tool_rule",   "ravine_extensions_list",          "ravine_extensions_inspect",
    "ravine_extensions_import",            "ravine_extensions_install",      "ravine_extensions_enable",        "ravine_extensions_disable",
    "ravine_extensions_remove",            "ravine_panels_list",             "ravine_panels_show",              "ravine_computers_import",
    "ravine_computers_setup_with_copy_in", "ravine_network_grant_service",   "ravine_network_revoke_service",   "ravine_network_add_service_rule",
    "ravine_ports_grant",                  "ravine_ports_revoke",            "ravine_client_open_ssh",          "ravine_client_open_ssh_at",
    "ravine_client_protocol_version",      "ravine_version_info",            "ravine_ssh_include_state",        "ravine_ssh_include_install",
    "ravine_ssh_include_uninstall",        "ravine_cli_link_state",          "ravine_cli_link_install",         "ravine_cli_link_remove",
    "ravine_host_sync_ssh",                "ravine_host_drop_ssh",           "ravine_host_platform",            "ravine_server_check",
    "ravine_server_install",               "ravine_server_uninstall",        "ravine_record_disk_gap_is_loss",  "ravine_ports_preview_key",
    "ravine_hosts_read",                   "ravine_hosts_change",            "ravine_recipes_list",             "ravine_text_check",
    "ravine_attach_check",                 "ravine_export_path",             "ravine_preview_check",            "ravine_hosts_infer_name",
    "ravine_record_read",                  "ravine_line_places",             "ravine_receipt_cut",              "ravine_launcher_resolve",
    "ravine_launcher_spawn",               "ravine_launcher_lock_free",      "ravine_base_image_status",        "ravine_presenter_open",
    "ravine_presenter_close",              "ravine_presenter_grain_project", "ravine_presenter_stratum_counts", "ravine_presenter_receipt_aperture",
    "ravine_presenter_feed_meta",          "ravine_presenter_wake_fd",       "ravine_presenter_poll_versions",  "ravine_presenter_show",
    "ravine_presenter_act",                "ravine_presenter_read",
};

test {
    _ = @import("presenter_c_test.zig");
}

fn isExported(comptime name: []const u8) bool {
    for (exported) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

test "the library exports the functions the header declares, and no other" {
    comptime {
        @setEvalBranchQuota(100_000);
        var count: usize = 0;
        for (@typeInfo(ravine).@"struct".decl_names) |name| {
            if (!std.mem.startsWith(u8, name, "ravine_")) continue;
            count += 1;
            if (!isExported(name)) @compileError("an exported function no test calls: " ++ name);
            if (!@hasDecl(h, name)) @compileError("an exported function the header does not declare: " ++ name);
        }
        if (count != exported.len) @compileError("the tests name a function the library does not export");
        for (@typeInfo(h).@"struct".decl_names) |name| {
            if (std.mem.startsWith(u8, name, "ravine_") and !isExported(name)) @compileError("the header declares a function the library does not export: " ++ name);
        }
    }
    try testing.expectEqual(@as(usize, 122), exported.len);
}

/// Whether the library's type `Z` and the header's type `C` are the same to C: integers of one
/// size and sign, pointers to the same type with the same `const`, and structs of the same
/// fields at the same offsets.
fn sameToC(comptime Z: type, comptime C: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(Z)) {
        .int => |zi| switch (@typeInfo(C)) {
            .int => |ci| zi.bits == ci.bits and zi.signedness == ci.signedness,
            else => false,
        },
        .bool => C == bool,
        .void => C == void,
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => sameToC(o.child, C),
            else => false,
        },
        .pointer => |zp| switch (@typeInfo(C)) {
            .pointer => |cp| zp.attrs.@"const" == cp.attrs.@"const" and (zp.child == anyopaque and cp.child == anyopaque or sameToC(zp.child, cp.child)),
            .optional => |co| sameToC(Z, co.child),
            else => false,
        },
        .@"struct" => |zs| switch (@typeInfo(C)) {
            .@"struct" => |cs| blk: {
                if (zs.layout != .@"extern" or cs.layout != .@"extern" or @sizeOf(Z) != @sizeOf(C)) break :blk false;
                if (zs.field_names.len != cs.field_names.len) break :blk false;
                for (zs.field_names, zs.field_types, cs.field_names, cs.field_types) |zn, zt, cn, ct| {
                    if (!std.mem.eql(u8, zn, cn) or @offsetOf(Z, zn) != @offsetOf(C, cn) or !sameToC(zt, ct)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .float => Z == C,
        .array => |za| switch (@typeInfo(C)) {
            .array => |ca| za.len == ca.len and sameToC(za.child, ca.child),
            else => false,
        },
        // A callback the caller passes, such as `RavineRecordPageFn`.
        .@"fn" => |zf| switch (@typeInfo(C)) {
            .@"fn" => |cf| blk: {
                if (zf.param_types.len != cf.param_types.len or zf.attrs.varargs or cf.attrs.varargs) break :blk false;
                if (!std.meta.eql(zf.attrs.@"callconv", cf.attrs.@"callconv")) break :blk false;
                for (zf.param_types, cf.param_types) |zt, ct| {
                    if (!sameToC(zt.?, ct.?)) break :blk false;
                }
                break :blk sameToC(zf.return_type.?, cf.return_type.?);
            },
            else => false,
        },
        else => false,
    };
}

test "every function the library exports has the type the header declares" {
    comptime {
        @setEvalBranchQuota(1_000_000);
        for (exported) |name| {
            const z = @typeInfo(@TypeOf(@field(ravine, name))).@"fn";
            const c = @typeInfo(@TypeOf(@field(h, name))).@"fn";
            if (z.param_types.len != c.param_types.len) @compileError(name ++ " takes another number of arguments than the header says");
            if (z.attrs.varargs or c.attrs.varargs) @compileError(name ++ " takes a variable number of arguments");
            if (!std.meta.eql(z.attrs.@"callconv", c.attrs.@"callconv")) @compileError(name ++ " is not called as the header says");
            for (z.param_types, c.param_types, 0..) |zt, ct, i| {
                if (!sameToC(zt.?, ct.?)) @compileError(std.fmt.comptimePrint("{s}: argument {d} is {s} in the library and {s} in the header", .{ name, i, @typeName(zt.?), @typeName(ct.?) }));
            }
            if (!sameToC(z.return_type.?, c.return_type.?)) @compileError(name ++ " returns another type than the header says");
        }
    }
    // The comparison itself tells types apart.
    try testing.expect(comptime sameToC(ravine.RavineStatus, h.RavineStatus));
    try testing.expect(comptime !sameToC(ravine.RavineOptU32, h.RavineOptU64));
    try testing.expect(comptime !sameToC(i32, u32));
    try testing.expect(comptime !sameToC(*ravine.RavineBuf, [*c]const h.RavineBuf));
    try testing.expect(comptime !sameToC(ravine.RavineOptI64, h.RavineOptU64));
    try testing.expect(comptime sameToC(ravine.RavineRecordPageFn, h.RavineRecordPageFn));
    try testing.expect(comptime sameToC(ravine.RavineProgressCb, h.RavineProgressCb));
    try testing.expect(comptime !sameToC(*const fn ([*c]const u8, u32, ?*anyopaque) callconv(.c) void, h.RavineRecordPageFn));
}

/// Which exported functions the test below called.
var called: [exported.len]bool = @splat(false);

/// The exported function `name`, noted as called.
fn lib(comptime name: []const u8) *const @TypeOf(@field(ravine, name)) {
    const index = comptime for (exported, 0..) |known, i| {
        if (std.mem.eql(u8, known, name)) break i;
    } else @compileError("not an exported function: " ++ name);
    called[index] = true;
    // Read back through a volatile pointer, so each call goes to the exported function as the
    // app's do, never inlined into the test, whose stack it then runs on.
    var entry: *const @TypeOf(@field(ravine, name)) = &@field(ravine, name);
    const through: *volatile *const @TypeOf(@field(ravine, name)) = &entry;
    return through.*;
}

/// Frees `out` through the library and fails unless the call that filled it was RAVINE_OK.
/// What `ravine_record_query_pages` handed out: every page's lines, put together.
const Pages = struct {
    text: std.ArrayList(u8) = .empty,
    count: usize = 0,
    each_ends_a_line: bool = true,

    fn on(lines: [*c]const u8, len: usize, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Pages = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        if (len == 0 or lines[len - 1] != '\n') self.each_ends_a_line = false;
        self.text.appendSlice(gpa, lines[0..len]) catch @panic("out of memory in a test");
    }

    fn deinit(self: *Pages) void {
        self.text.deinit(gpa);
    }
};

test "ravine_record_query_pages refuses no callback, and a refused query hands out no page" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-pages");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };
    const all_kinds: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    const no_limit: ravine.RavineOptU32 = .{ .present = false, .value = 0 };
    const from_start: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    var pages: Pages = .{};
    defer pages.deinit();
    try expectCode(@backingInt(ravine.Code.invalid_argument), ravine.ravine_record_query_pages(a, 0, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, null, &pages));
    try expectCode(@backingInt(api.ErrorCode.unknown_computer), ravine.ravine_record_query_pages(a, 99, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try expectCode(@backingInt(ravine.Code.invalid_handle), ravine.ravine_record_query_pages(a + 100, 0, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), ravine.ravine_record_query_pages(a, 0, none, none, all_kinds, 99, no_limit, from_start, Pages.on, &pages));
    try testing.expectEqual(@as(usize, 0), pages.count);
    // The engine's own record, read whole: one page, a line per event.
    try expectOk(ravine.ravine_record_query_pages(a, 0, none, none, all_kinds, h.RAVINE_RECORD_ALL, no_limit, from_start, Pages.on, &pages));
    try testing.expect(pages.count >= 1 and pages.each_ends_a_line);
    // A limit of 0 is no line, and no page is handed out.
    const before = pages.count;
    try expectOk(ravine.ravine_record_query_pages(a, 0, none, none, all_kinds, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, from_start, Pages.on, &pages));
    try testing.expectEqual(before, pages.count);
    stopped = true;
    try r.stop(gpa);
}

fn takeText(st: ravine.RavineStatus, out: *ravine.RavineBuf) ![]u8 {
    try expectOk(st);
    defer _ = lib("ravine_buf_free")(out);
    return gpa.dupe(u8, bufText(out));
}

/// Waits until the engine lists `count` pending links.
fn pendingLinks(a: ravine.RavineClient, count: usize) ![]u8 {
    var backoff: support.Backoff = .{};
    const t0 = sys.tryAwakeNs() catch 0;
    while (true) {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        const text = try takeText(lib("ravine_links_list_pending")(a, &out), &out);
        if (std.mem.count(u8, text, "\"requested_awake_ns\"") == count) return text;
        gpa.free(text);
        if ((sys.tryAwakeNs() catch 0) -| t0 >= 2 * std.time.ns_per_s) return error.Timeout;
        backoff.wait();
    }
}

fn idOf(text: []const u8, row: usize) !u64 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    return @intCast(parsed.value.object.get("rows").?.array.items[row].object.get("id").?.integer);
}

test "every exported function is called, and answers as the engine does" {
    try everyFunction();
}

/// The stack of a thread Swift or GCD starts on macOS, from which the app calls the library.
const app_thread_stack = 512 * 1024;

/// Starts `f` on a thread whose code has `usable` bytes of stack. glibc carves a thread's static
/// thread-local storage out of the stack it is given, and among it is the 256 KiB signal stack of
/// Zig's standard library (`std.options.signal_stack_size`); macOS keeps thread-local storage
/// apart from the stack.
fn spawnWithStack(usable: usize, comptime f: anytype, args: anytype) !std.Thread {
    const tls: usize = if (builtin.os.tag == .linux) @intCast(std.options.signal_stack_size orelse 0) else 0;
    return std.Thread.spawn(.{ .stack_size = usable + tls }, f, args);
}

fn everyFunctionOnThread(failed: *?anyerror) void {
    everyFunction() catch |err| {
        failed.* = err;
    };
}

test "every exported function runs on a thread with the stack an app's thread has" {
    // Half of it too, so a call that grows towards the bound is seen before it reaches it.
    for ([_]usize{ app_thread_stack, app_thread_stack / 2 }) |stack_size| {
        var failed: ?anyerror = null;
        const thread = try spawnWithStack(stack_size, everyFunctionOnThread, .{&failed});
        thread.join();
        if (failed) |err| {
            std.debug.print("on a stack of {d} bytes\n", .{stack_size});
            return err;
        }
    }
}

/// Calls every exported function against a live engine, and holds each answer to the engine's.
fn everyFunction() !void {
    // Each run shows on its own that it called every function.
    called = @splat(false);
    ravine.useAllocator(gpa);
    try expectOk(lib("ravine_client_init")());
    var stopped = false;
    defer if (!stopped) endChecked();
    var tmp = try support.TmpDir.make("c-all");
    defer tmp.remove();
    // On the heap, so the stack a thread runs this on is the library's, not the mock's.
    const mock = try gpa.create(drivers.MockDriver);
    defer gpa.destroy(mock);
    mock.* = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var engine_stopped = false;
    errdefer if (!engine_stopped) r.stop(gpa) catch {};
    var a: ravine.RavineClient = 0;
    try expectOk(lib("ravine_client_open")(str(tmp.path()), &a));
    var open = true;
    defer if (open) {
        _ = ravine.ravine_client_close(a);
    };
    const data = tmp.path();
    const unknown_computer: i32 = @backingInt(api.ErrorCode.unknown_computer);
    const none: ravine.RavineOptI64 = .{ .present = false, .value = 0 };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var acc: ravine.RavineAccepted = undefined;

    // engine
    {
        const status = try takeText(lib("ravine_engine_status")(a, &out), &out);
        defer gpa.free(status);
        try expectHolds(status, "\"v\":" ++ form_v ++ ",\"version\":" ++ form_v ++ ",");
        try expectHolds(status, "\"computers_count\":0");
        // App-managed-only stop is refused on this unmanaged engine, proving the call works
        // on both the main stack and a 512 KiB app thread stack without stopping the test engine.
        try expectCode(@backingInt(api.ErrorCode.not_allowed), lib("ravine_engine_stop")(a, false, true));
    }

    // The same engine through `ravine engine relay`, run by a stand-in for ssh that runs the
    // command's words on this machine: the handle answers as the one on the socket does.
    try everyFunctionSsh(a, data);

    // computers
    try expectOk(lib("ravine_computers_setup")(a, str("main"), h.RAVINE_NETWORK_LIMITED, &acc));
    const main = acc.computer;
    try testing.expect(main != 0 and acc.op != 0);
    try testing.expectEqual(@as(u64, 0), acc.secret | acc.checkpoint | acc.link | acc.port);
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_computers_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"name\":\"main\",\"state\":\"stopped\"");
        try expectHolds(list, "\"parent_computer\":null,\"parent_checkpoint\":null");
    }
    try expectCode(@backingInt(api.ErrorCode.invalid_state), lib("ravine_computers_pause")(a, main, &acc));
    const steps = .{
        .{ .name = "start", .state = "running" },
        .{ .name = "pause", .state = "paused" },
        .{ .name = "resume", .state = "running" },
        .{ .name = "stop", .state = "stopped" },
    };
    inline for (steps) |step| {
        try expectOk(lib("ravine_computers_" ++ step.name)(a, main, &acc));
        try testing.expect(acc.op != 0);
        try support.waitIdle(data);
        const got = try takeText(lib("ravine_computers_get")(a, main, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"id\":1,\"name\":\"main\"");
        try expectHolds(got, "\"state\":\"" ++ step.state ++ "\"");
    }
    try expectCode(unknown_computer, lib("ravine_computers_get")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), lib("ravine_computers_ssh_info")(a, main, &out));
    try expectCode(unknown_computer, lib("ravine_computers_ssh_info")(a, 99, &out));

    // network
    try expectOk(lib("ravine_network_set_mode")(a, main, h.RAVINE_NETWORK_CLOSED, &acc));
    try support.waitIdle(data);
    try expectOk(lib("ravine_network_allow_host")(a, main, str("pypi.org"), &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    // A host already allowed: accepted, and nothing is started.
    try expectOk(lib("ravine_network_allow_host")(a, main, str("pypi.org"), &acc));
    try testing.expectEqual(@as(u64, 0), acc.op);
    {
        const hosts = try takeText(lib("ravine_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(hosts);
        try expectHolds(hosts, "\"allowed\":[\"pypi.org\"]");
    }
    try expectOk(lib("ravine_network_revoke_host")(a, main, str("pypi.org"), &acc));
    try support.waitIdle(data);
    {
        const hosts = try takeText(lib("ravine_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(hosts);
        try expectHolds(hosts, "\"allowed\":[]");
        const got = try takeText(lib("ravine_computers_get")(a, main, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"network_mode\":\"closed\"");
    }
    try expectCode(unknown_computer, lib("ravine_network_list_hosts")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.invalid_host), lib("ravine_network_revoke_host")(a, main, str("localhost"), &acc));

    // rules and asks
    try expectOk(lib("ravine_network_add_rule")(a, main, str("no-ads"), h.RAVINE_RULE_DENY, str("ads.example"), str(""), str(""), str("no ads"), &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    {
        const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
        defer gpa.free(rules);
        try expectHolds(rules, "\"ask_unlisted\":false");
        try expectHolds(rules, "\"id\":\"no-ads\"");
        try expectHolds(rules, "\"action\":\"deny\"");
    }
    // `ask-` names the rules answers add.
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_rule")(a, main, str("ask-1"), h.RAVINE_RULE_ALLOW, str("pypi.org"), str(""), str(""), str(""), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_rule")(a, main, str("x"), 9, str("pypi.org"), str(""), str(""), str(""), &acc));
    try expectOk(lib("ravine_network_remove_rule")(a, main, str("no-ads"), &acc));
    try support.waitIdle(data);
    // A tool rule, which names the tools of a model call it matches.
    try expectOk(lib("ravine_network_add_tool_rule")(a, main, str("hold-fetch"), h.RAVINE_RULE_HOLD, str("api.anthropic.com"), h.RAVINE_TOOL_VERSIONED_PREFIX, str("web_fetch_"), str("Fetch pages?"), &acc));
    try support.waitIdle(data);
    {
        const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
        defer gpa.free(rules);
        try expectHolds(rules, "\"id\":\"hold-fetch\"");
        try expectHolds(rules, "web_fetch_");
    }
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_tool_rule")(a, main, str("t"), h.RAVINE_RULE_DENY, str("api.anthropic.com"), h.RAVINE_TOOL_ANY, str("x"), str(""), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_tool_rule")(a, main, str("t"), h.RAVINE_RULE_DENY, str("api.anthropic.com"), h.RAVINE_TOOL_NONE, str(""), str(""), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_tool_rule")(a, main, str("t"), h.RAVINE_RULE_DENY, str("api.anthropic.com"), h.RAVINE_TOOL_EQUALS, str(""), str(""), &acc));
    try expectOk(lib("ravine_network_remove_rule")(a, main, str("hold-fetch"), &acc));
    try support.waitIdle(data);
    try expectOk(lib("ravine_network_ask_unlisted")(a, main, true, &acc));
    try support.waitIdle(data);
    {
        const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
        defer gpa.free(rules);
        try expectHolds(rules, "\"ask_unlisted\":true,\"rows\":[]");
        const asks = try takeText(lib("ravine_network_list_asks")(a, 0, &out), &out);
        defer gpa.free(asks);
        try expectHolds(asks, "\"revision\":0,\"rows\":[]");
    }
    try expectCode(unknown_computer, lib("ravine_network_list_rules")(a, 99, &out));
    // No line has this fingerprint: the ask changed since it was read.
    try expectCode(@backingInt(api.ErrorCode.expired), lib("ravine_network_answer_ask")(a, main, str("0000000000000000000000000000000000000000000000000000000000000000"), 1, h.RAVINE_ASK_ALLOW_ONCE, 0, &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_answer_ask")(a, main, str("zz"), 1, h.RAVINE_ASK_ALLOW_ONCE, 0, &acc));
    // No line to set aside, and a fingerprint that is not one.
    try expectCode(@backingInt(api.ErrorCode.expired), lib("ravine_network_dismiss_ask")(a, main, str("0000000000000000000000000000000000000000000000000000000000000000"), 1, &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_dismiss_ask")(a, main, str("zz"), 1, &acc));

    // secrets
    var value = "tok_0123456789".*;
    const secret_hosts = [_]ravine.RavineStr{str("api.github.com")};
    try expectOk(lib("ravine_secrets_add")(a, str("github"), &secret_hosts, secret_hosts.len, &value, value.len, &acc));
    const secret = acc.secret;
    try testing.expect(secret != 0 and acc.op == 0);
    try expectHolds(bufText(&acc.details_json), "\"name\":\"github\",\"allowed_hosts\":[\"api.github.com\"]");
    try expectOk(lib("ravine_buf_free")(&acc.details_json));
    try expectOk(lib("ravine_secrets_attach")(a, secret, main, str("GITHUB_TOKEN"), &acc));
    try testing.expect(acc.op != 0 and acc.secret == secret and acc.computer == main);
    try expectHolds(bufText(&acc.details_json), "\"placeholder\":\"ravine-secret-0000000000000001\"");
    try expectOk(lib("ravine_buf_free")(&acc.details_json));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"name\":\"github\"");
        try expectHolds(list, "\"attached_computers\":[1]");
        try expectLacks(list, "tok_");
    }
    try expectOk(lib("ravine_secrets_detach")(a, secret, main, &acc));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try expectHolds(list, "\"attached_computers\":[]");
    }
    // Nothing is attached any more: a second detach has nothing to take away.
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_secrets_detach")(a, secret, main, &acc));
    try expectOk(lib("ravine_secrets_delete")(a, secret, &acc));
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_secrets_list")(a, &out), &out);
        defer gpa.free(list);
        try testing.expectEqualStrings("{\"v\":" ++ form_v ++ ",\"rows\":[]}", list);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_secret), lib("ravine_secrets_delete")(a, secret, &acc));

    // checkpoints
    try expectOk(lib("ravine_checkpoints_create")(a, main, str("first"), &acc));
    const cp1 = acc.checkpoint;
    try testing.expect(cp1 != 0 and acc.op != 0);
    try support.waitIdle(data);
    try expectOk(lib("ravine_checkpoints_create")(a, main, no_str, &acc));
    const cp2 = acc.checkpoint;
    try support.waitIdle(data);
    try expectOk(lib("ravine_checkpoints_restore")(a, main, cp1, &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("ravine_checkpoints_restore")(a, main, 99, &acc));
    try expectOk(lib("ravine_checkpoints_create")(a, main, no_str, &acc));
    const cp3 = acc.checkpoint;
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_checkpoints_list")(a, main, &out), &out);
        defer gpa.free(list);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, list, .{});
        defer parsed.deinit();
        const rows = parsed.value.object.get("rows").?.array.items;
        // The restore saved where it was first: that save descends from the second.
        try testing.expectEqual(@as(usize, 4), rows.len);
        try testing.expectEqualStrings("first", rows[0].object.get("label").?.string);
        try testing.expect(rows[0].object.get("parent").? == .null);
        try testing.expectEqual(@as(i64, @intCast(cp1)), rows[1].object.get("parent").?.integer);
        try testing.expectEqual(@as(i64, @intCast(cp2)), rows[2].object.get("parent").?.integer);
        // Taken after going back to the first: it descends from the first, not the second.
        try testing.expectEqual(@as(i64, @intCast(cp3)), rows[3].object.get("id").?.integer);
        try testing.expectEqual(@as(i64, @intCast(cp1)), rows[3].object.get("parent").?.integer);
    }
    try expectOk(lib("ravine_checkpoints_fork")(a, main, cp2, str("fork"), &acc));
    const fork = acc.computer;
    try testing.expect(fork != 0 and fork != main and acc.op != 0);
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_checkpoints_fork")(a, main, cp2, str("fork"), &acc));
    try expectCode(@backingInt(api.ErrorCode.not_supported_in_mvp), lib("ravine_checkpoints_diff")(a, main, cp1, cp2, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("ravine_checkpoints_diff")(a, main, cp1, 99, &out));
    try expectCode(unknown_computer, lib("ravine_checkpoints_diff")(a, 99, cp1, cp2, &out));
    {
        const got = try takeText(lib("ravine_computers_get")(a, fork, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"name\":\"fork\",\"state\":\"stopped\",\"network_mode\":\"closed\"");
        var needle_buf: [64]u8 = undefined;
        try expectHolds(got, try std.fmt.bufPrint(&needle_buf, "\"parent_computer\":{d},\"parent_checkpoint\":{d}", .{ main, cp2 }));
    }
    // A fork of the fork, whose receipts run back through the fork once it is dropped.
    try expectOk(lib("ravine_checkpoints_create")(a, fork, no_str, &acc));
    const cp4 = acc.checkpoint;
    try support.waitIdle(data);
    try expectOk(lib("ravine_checkpoints_fork")(a, fork, cp4, str("grand"), &acc));
    const grand = acc.computer;
    try support.waitIdle(data);
    try expectOk(lib("ravine_checkpoints_create")(a, grand, no_str, &acc));
    const cp5 = acc.checkpoint;
    try support.waitIdle(data);

    // links: only a computer that runs and is not closed asks.
    try expectOk(lib("ravine_network_set_mode")(a, main, h.RAVINE_NETWORK_LIMITED, &acc));
    try expectOk(lib("ravine_computers_start")(a, main, &acc));
    try support.waitIdle(data);
    for ([_][]const u8{ "https://example.com/auth", "https://example.com/auth", "https://example.com/auth?redirect_uri=http://localhost:50946/cb" }) |url| {
        try mock.observe(.{ .link_requested = .{ .computer = @fromBackingInt(main), .helper_gen = 2, .url = try api.Url.init(url) } });
    }
    const links = try pendingLinks(a, 3);
    defer gpa.free(links);
    try expectHolds(links, "\"url\":\"https://example.com/auth\"");
    const link1 = try idOf(links, 0);
    const link2 = try idOf(links, 1);
    const link3 = try idOf(links, 2);
    try expectOk(lib("ravine_links_approve")(a, link1, &acc));
    try testing.expect(acc.link == link1 and acc.op != 0 and acc.port == 0);
    try expectOk(lib("ravine_links_deny")(a, link2, &acc));
    try testing.expect(acc.link == link2 and acc.op == 0);
    // A link with a callback: the port of its `redirect_uri`, on your Mac as in the computer.
    try expectOk(lib("ravine_links_approve")(a, link3, &acc));
    try testing.expect(acc.link == link3 and acc.port != 0);
    try testing.expectEqual(@as(u16, 50946), acc.host_port);
    const callback_port = acc.port;
    try support.waitIdle(data);
    gpa.free(try pendingLinks(a, 0));
    try expectCode(@backingInt(api.ErrorCode.unknown_link), lib("ravine_links_approve")(a, link1, &acc));
    try expectCode(@backingInt(api.ErrorCode.unknown_link), lib("ravine_links_deny")(a, link2, &acc));

    // ports: a one-shot callback port opens only with its link (already opened as `callback_port`
    // above).
    try expectCode(@backingInt(api.ErrorCode.not_allowed), lib("ravine_ports_open")(a, main, 8080, h.RAVINE_PORT_ONESHOT_CALLBACK, &acc));
    {
        const of_main = try takeText(lib("ravine_ports_list")(a, main, &out), &out);
        defer gpa.free(of_main);
        try expectHolds(of_main, "\"guest_port\":50946,\"host_port\":50946,\"kind\":\"oneshot_callback\",\"state\":\"open\"");
        try expectHolds(of_main, "\"granted_by\":\"link\"");
        const of_fork = try takeText(lib("ravine_ports_list")(a, fork, &out), &out);
        defer gpa.free(of_fork);
        try testing.expectEqualStrings("{\"v\":" ++ form_v ++ ",\"rows\":[],\"listeners\":[],\"grants\":[]}", of_fork);
        const of_all = try takeText(lib("ravine_ports_list")(a, 0, &out), &out);
        defer gpa.free(of_all);
        try testing.expectEqualStrings(of_main, of_all);
    }
    try expectOk(lib("ravine_ports_close")(a, callback_port, &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    {
        const of_all = try takeText(lib("ravine_ports_list")(a, 0, &out), &out);
        defer gpa.free(of_all);
        try testing.expectEqualStrings("{\"v\":" ++ form_v ++ ",\"rows\":[],\"listeners\":[],\"grants\":[]}", of_all);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_port), lib("ravine_ports_close")(a, callback_port, &acc));

    // A forward and the preview, each at the lowest port of your Mac the engine gives; the same
    // port of the computer twice is refused.
    try expectOk(lib("ravine_ports_open")(a, main, 8081, h.RAVINE_PORT_FORWARD, &acc));
    try testing.expectEqual(@as(u16, 20000), acc.host_port);
    const forward_port = acc.port;
    try expectOk(lib("ravine_ports_open")(a, main, 0, h.RAVINE_PORT_PREVIEW, &acc));
    try testing.expectEqual(@as(u16, 20001), acc.host_port);
    const preview_port = acc.port;
    try support.waitIdle(data);
    try expectCode(@backingInt(api.ErrorCode.port_busy), lib("ravine_ports_open")(a, main, 8081, h.RAVINE_PORT_FORWARD, &acc));
    {
        const of_main = try takeText(lib("ravine_ports_list")(a, main, &out), &out);
        defer gpa.free(of_main);
        try expectHolds(of_main, "\"kind\":\"forward\",\"state\":\"open\"");
        try expectHolds(of_main, "\"kind\":\"preview\",\"state\":\"open\"");
        // The list names no key: it is the answer to a read of its own, for a preview alone.
        try testing.expect(std.mem.indexOf(u8, of_main, &drivers.MockDriver.preview_key) == null);
        const key = try takeText(lib("ravine_ports_preview_key")(a, preview_port, &out), &out);
        defer gpa.free(key);
        try testing.expectEqualStrings("{\"v\":" ++ form_v ++ ",\"kind\":\"key\",\"data\":\"" ++ drivers.MockDriver.preview_key ++ "\"}", key);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_port), lib("ravine_ports_preview_key")(a, forward_port, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_port), lib("ravine_ports_preview_key")(a, 99, &out));
    try expectCode(@backingInt(ravine.Code.invalid_argument), lib("ravine_ports_preview_key")(a, preview_port, null));
    // Pre-grants: kept as given, one overlapping refused, revoked only as granted.
    try expectOk(lib("ravine_ports_grant")(a, main, 3000, 3001));
    try expectCode(@backingInt(api.ErrorCode.port_grant_overlaps), lib("ravine_ports_grant")(a, main, 3001, 3005));
    // Ports below 1024 are root's: no pre-grant or revoke names them.
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_ports_grant")(a, main, 80, 80));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_ports_revoke")(a, main, 1023, 3001));
    {
        const of_main = try takeText(lib("ravine_ports_list")(a, main, &out), &out);
        defer gpa.free(of_main);
        try expectHolds(of_main, "\"grants\":[{\"computer\":");
    }
    try expectOk(lib("ravine_ports_revoke")(a, main, 3000, 3001));
    try expectCode(@backingInt(api.ErrorCode.unknown_port_grant), lib("ravine_ports_revoke")(a, main, 3000, 3001));
    try expectOk(lib("ravine_ports_close")(a, forward_port, &acc));
    try expectOk(lib("ravine_ports_close")(a, preview_port, &acc));
    try support.waitIdle(data);

    // A computer is dropped once nothing is under way on it, whatever it was made from.
    try expectOk(lib("ravine_computers_drop")(a, fork, &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    {
        const list = try takeText(lib("ravine_computers_list")(a, &out), &out);
        defer gpa.free(list);
        try expectLacks(list, "\"name\":\"fork\"");
        try expectHolds(list, "\"name\":\"main\"");
    }
    try expectCode(unknown_computer, lib("ravine_computers_drop")(a, fork, &acc));

    // record
    {
        const lines = try takeText(lib("ravine_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 5 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(lines);
        try testing.expectEqual(@as(usize, 5), std.mem.count(u8, lines, "\n"));
        // Record lines keep the version of the record, whatever the protocol's.
        try testing.expect(std.mem.startsWith(u8, lines, "{\"v\":1,\"seq\":1,"));
        try expectHolds(lines, "\"kind\":\"computer_added\"");
        const checkpoints = try takeText(lib("ravine_record_query")(a, main, none, none, .{ .present = true, .value = h.RAVINE_RECORD_KIND_CONTROL }, h.RAVINE_RECORD_FACT, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(checkpoints);
        // A checkpoint's line names the checkpoint its computer was at before.
        try expectHolds(checkpoints, "\"kind\":\"computer_checkpoint\"");
        try expectHolds(checkpoints, "\"checkpoint\":4,\"parent\":1,\"taken\":true");
        // A query of no line, or of an unknown computer, is the engine's to answer.
        const no_line = try takeText(lib("ravine_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(no_line);
        try testing.expectEqualStrings("", no_line);
        try expectCode(unknown_computer, lib("ravine_record_query")(a, 99, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 0 }, .{ .present = false, .value = 0 }, &out));
        try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_record_query")(a, main, none, none, .{ .present = false, .value = 0 }, 99, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));
        // Page by page, the same lines.
        var pages: Pages = .{};
        defer pages.deinit();
        try expectOk(lib("ravine_record_query_pages")(a, main, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = true, .value = 5 }, .{ .present = false, .value = 0 }, Pages.on, &pages));
        try testing.expectEqualStrings(lines, pages.text.items);
        // Newest-first disk browse and substring search, plus exact totals.
        var next_before: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
        var total_lines: u64 = 0;
        var report_count: u64 = 0;
        const browsed = try takeText(lib("ravine_record_browse")(a, main, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_FACT, .{ .present = true, .value = 3 }, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, str("computer_checkpoint"), &out, &next_before, &total_lines, &report_count), &out);
        defer gpa.free(browsed);
        try expectHolds(browsed, "\"kind\":\"computer_checkpoint\"");
        try testing.expect(total_lines >= 5);
        try testing.expectEqual(@as(u64, 0), report_count);
    }
    {
        const head = try takeText(lib("ravine_record_head")(a, main, &out), &out);
        defer gpa.free(head);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, head, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("seq").?.integer > 10);
        try testing.expectEqual(@as(usize, 64), parsed.value.object.get("hash").?.string.len);
        try testing.expect(parsed.value.object.get("time_ns").?.integer > 0);
        const verified = try takeText(lib("ravine_record_verify")(a, main, &out), &out);
        defer gpa.free(verified);
        try expectHolds(verified, "\"ok\":true,\"checked_lines\":");
        try expectHolds(verified, "\"first_bad_seq\":null");
    }
    try expectCode(unknown_computer, lib("ravine_record_head")(a, 99, &out));
    try expectCode(unknown_computer, lib("ravine_record_verify")(a, 99, &out));
    // record_opinions: empty when no opinions.jsonl exists yet, unknown_computer for 99, and reads
    // fact + report opinions written to computers/c-<hex16>/opinions.jsonl apart from the record.
    try everyFunctionOpinions(a, main, data);
    // Computer 0: the engine's own record, which holds the events of every computer.
    {
        const lines = try takeText(lib("ravine_record_query")(a, 0, none, none, .{ .present = false, .value = 0 }, h.RAVINE_RECORD_ALL, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
        defer gpa.free(lines);
        try expectHolds(lines, "\"computer\":\"engine\"");
        try expectHolds(lines, "\"kind\":\"computer_dropped\"");
        try expectLacks(lines, "\"computer\":\"c1\"");
        const head = try takeText(lib("ravine_record_head")(a, 0, &out), &out);
        defer gpa.free(head);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, head, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("seq").?.integer >= @as(i64, @intCast(std.mem.count(u8, lines, "\n"))));
        const verified = try takeText(lib("ravine_record_verify")(a, 0, &out), &out);
        defer gpa.free(verified);
        try expectHolds(verified, "\"ok\":true,\"checked_lines\":");
    }

    // receipts: each is named by the checkpoint that ends it, the restore's save among them.
    {
        const list = try takeText(lib("ravine_receipts_list")(a, main, none, none, &out), &out);
        defer gpa.free(list);
        try testing.expectEqual(@as(usize, 4), std.mem.count(u8, list, "\"title\""));
        try expectHolds(list, "\"title\":\"Until checkpoint 1, first\"");
        const got = try takeText(lib("ravine_receipts_get")(a, cp2, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"summary\":{\"id\":2,\"computer\":1,\"from\":1,\"to\":2,");
        try expectLacks(got, "unverified");
        // Every fact fits: none is left out, and none is made up to say so.
        try expectHolds(got, "],\"omitted_facts\":0}");
        try expectLacks(got, "more facts");
        const between = try takeText(lib("ravine_receipts_get_between")(a, main, cp1, cp3, &out), &out);
        defer gpa.free(between);
        try expectHolds(between, "\"from\":1,\"to\":4,");
        const md = try takeText(lib("ravine_receipts_export")(a, cp2, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out), &out);
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
        // Written to a file by the engine, the answer names where.
        try everyFunctionReceiptExportFile(a, cp2, md);
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), lib("ravine_receipts_get")(a, 99, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("ravine_receipts_get_between")(a, main, 98, 99, &out));
    try expectCode(unknown_computer, lib("ravine_receipts_get_between")(a, 99, cp1, cp2, &out));
    try expectCode(unknown_computer, lib("ravine_receipts_list")(a, 99, none, none, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_receipt), lib("ravine_receipts_export")(a, 99, h.RAVINE_EXPORT_JSONL, true, false, no_str, &out));
    // From a checkpoint of `main` to one of `grand`, through `fork`, dropped since.
    {
        const across = try takeText(lib("ravine_receipts_get_between")(a, grand, cp1, cp5, &out), &out);
        defer gpa.free(across);
        var needle_buf: [64]u8 = undefined;
        try expectHolds(across, try std.fmt.bufPrint(&needle_buf, "\"computer\":{d},\"from\":{d},\"to\":{d},", .{ grand, cp1, cp5 }));
        const md = try takeText(lib("ravine_receipts_export_between")(a, grand, cp1, cp5, h.RAVINE_EXPORT_MARKDOWN, true, false, no_str, &out), &out);
        defer gpa.free(md);
        var title_buf: [32]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, md, try std.fmt.bufPrint(&title_buf, "# Receipt {d}\n", .{cp5})));
        try expectHolds(md, "- From checkpoint 1, ");
        // Its record holds lines of the three computers, oldest first.
        const at_main = std.mem.indexOf(u8, md, "\"computer\":\"c1\"").?;
        const at_fork = std.mem.indexOf(u8, md, "\"computer\":\"c2\"").?;
        const at_grand = std.mem.indexOf(u8, md, "\"computer\":\"c3\"").?;
        try testing.expect(at_main < at_fork and at_fork < at_grand);
        const one = try takeText(lib("ravine_receipts_export_between")(a, main, cp1, cp3, h.RAVINE_EXPORT_JSONL, false, false, no_str, &out), &out);
        defer gpa.free(one);
        var head_buf: [64]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, one, try std.fmt.bufPrint(&head_buf, "{{\"v\":3,\"kind\":\"receipt\",\"receipt\":{d},", .{cp3})));
    }
    // Taken of `main` after the fork, which the fork never had.
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("ravine_receipts_get_between")(a, grand, cp3, cp5, &out));
    try expectCode(@backingInt(api.ErrorCode.unknown_checkpoint), lib("ravine_receipts_export_between")(a, grand, cp3, cp5, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(unknown_computer, lib("ravine_receipts_export_between")(a, 99, cp1, cp5, h.RAVINE_EXPORT_MARKDOWN, false, false, no_str, &out));
    try expectCode(@backingInt(ravine.Code.invalid_argument), lib("ravine_receipts_export_between")(a, grand, cp1, cp5, h.RAVINE_EXPORT_BUNDLE, false, false, no_str, &out));

    // The whole state, then the next change as events after it.
    const snap = try takeText(lib("ravine_engine_snapshot")(a, &out), &out);
    defer gpa.free(snap);
    const at = try seqOf(snap);
    try testing.expectEqual(r.engine.state().ring.last, at);
    try expectHolds(snap, "\"computers\":[{\"id\":1,\"name\":\"main\"");
    try expectHolds(snap, "\"operations\":[]");
    try expectOk(lib("ravine_network_allow_host")(a, main, str("crates.io"), &acc));
    try support.waitIdle(data);
    var follow: ravine.RavineFollow = undefined;
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(gpa);
    var tries: u32 = 0;
    while (std.mem.indexOf(u8, events.items, "\"kind\":\"host_allowed\"") == null) : (tries += 1) {
        if (tries > 200) return error.Timeout;
        try expectOk(lib("ravine_engine_follow")(a, 50, &follow));
        defer _ = lib("ravine_buf_free")(&follow.events_json);
        // The caller holds the snapshot: it is handed events, never told to start again.
        try testing.expect(follow.kind != ravine.follow_resync);
        try events.appendSlice(gpa, bufText(&follow.events_json));
    }
    var first_buf: [32]u8 = undefined;
    try expectHolds(events.items, try std.fmt.bufPrint(&first_buf, "{{\"seq\":{d},", .{at + 1}));
    try expectHolds(events.items, "\"host\":\"crates.io\"");

    // Reading a host is its own setting: the row and the host lists carry it, and turning it on
    // and off each puts out its event.
    try expectOk(lib("ravine_network_read_host")(a, main, str("crates.io"), &acc));
    try support.waitIdle(data);
    events.clearRetainingCapacity();
    tries = 0;
    while (std.mem.indexOf(u8, events.items, "\"kind\":\"host_read\"") == null) : (tries += 1) {
        if (tries > 200) return error.Timeout;
        try expectOk(lib("ravine_engine_follow")(a, 50, &follow));
        defer _ = lib("ravine_buf_free")(&follow.events_json);
        try events.appendSlice(gpa, bufText(&follow.events_json));
    }
    {
        const lists = try takeText(lib("ravine_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(lists);
        try expectHolds(lists, "\"read\":[\"crates.io\"]");
        const whole = try takeText(lib("ravine_engine_snapshot")(a, &out), &out);
        defer gpa.free(whole);
        try expectHolds(whole, "\"hosts\":[\"crates.io\"],\"read_hosts\":[\"crates.io\"]");
    }
    try expectOk(lib("ravine_network_unread_host")(a, main, str("crates.io"), &acc));
    try support.waitIdle(data);
    events.clearRetainingCapacity();
    tries = 0;
    while (std.mem.indexOf(u8, events.items, "\"kind\":\"host_unread\"") == null) : (tries += 1) {
        if (tries > 200) return error.Timeout;
        try expectOk(lib("ravine_engine_follow")(a, 50, &follow));
        defer _ = lib("ravine_buf_free")(&follow.events_json);
        try events.appendSlice(gpa, bufText(&follow.events_json));
    }
    {
        const lists = try takeText(lib("ravine_network_list_hosts")(a, main, &out), &out);
        defer gpa.free(lists);
        try expectHolds(lists, "\"read\":[]");
    }

    // services: a channel to one port of the Mac, which a rule on the service then decides
    try expectOk(lib("ravine_network_grant_service")(a, main, 11434, str("ollama"), &acc));
    try testing.expect(acc.op != 0);
    try support.waitIdle(data);
    {
        events.clearRetainingCapacity();
        tries = 0;
        while (std.mem.indexOf(u8, events.items, "\"kind\":\"service_granted\"") == null) : (tries += 1) {
            if (tries > 200) return error.Timeout;
            try expectOk(lib("ravine_engine_follow")(a, 50, &follow));
            defer _ = lib("ravine_buf_free")(&follow.events_json);
            try events.appendSlice(gpa, bufText(&follow.events_json));
        }
        const got = try takeText(lib("ravine_engine_snapshot")(a, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"services\":[{\"port\":11434,\"name\":\"ollama\"");
    }
    // The same port again, a port below 1024 and a label that is none are refused by their names.
    try expectCode(@backingInt(api.ErrorCode.service_granted), lib("ravine_network_grant_service")(a, main, 11434, str("other"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_port), lib("ravine_network_grant_service")(a, main, 80, str("web"), &acc));
    try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_grant_service")(a, main, 11435, str("Not A Label"), &acc));
    try expectCode(unknown_computer, lib("ravine_network_grant_service")(a, 99, 11434, str("ollama"), &acc));
    {
        const values = [_]ravine.RavineStr{ str("llama3:"), str("qwen3:") };
        try expectOk(lib("ravine_network_add_service_rule")(a, main, str("local-chat"), h.RAVINE_RULE_ALLOW, 11434, str("POST"), str("/api/chat"), str("model"), h.RAVINE_FIELD_PREFIX, &values, values.len, str(""), &acc));
        try support.waitIdle(data);
        // A rule that names the port alone, with no field match.
        try expectOk(lib("ravine_network_add_service_rule")(a, main, str("hold-all"), h.RAVINE_RULE_HOLD, 11434, str(""), str(""), str(""), 0, null, 0, str("Ask first"), &acc));
        try support.waitIdle(data);
        const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
        defer gpa.free(rules);
        try expectHolds(rules, "\"id\":\"local-chat\"");
        try expectHolds(rules, "\"service\":11434");
        try expectHolds(rules, "\"key\":\"model\",\"op\":\"prefix\"");
        try expectHolds(rules, "\"qwen3:\"");
        // A service rule names a port from 1024.
        try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_network_add_service_rule")(a, main, str("low"), h.RAVINE_RULE_DENY, 80, str(""), str(""), str(""), 0, null, 0, str(""), &acc));
        // Port 0 names no service, so the rule has no host either: the host is what is refused.
        try expectCode(@backingInt(api.ErrorCode.invalid_host), lib("ravine_network_add_service_rule")(a, main, str("nothing"), h.RAVINE_RULE_DENY, 0, str(""), str(""), str(""), 0, null, 0, str(""), &acc));
    }
    try expectOk(lib("ravine_network_remove_rule")(a, main, str("local-chat"), &acc));
    try support.waitIdle(data);
    try expectOk(lib("ravine_network_remove_rule")(a, main, str("hold-all"), &acc));
    try support.waitIdle(data);
    try expectOk(lib("ravine_network_revoke_service")(a, main, 11434, &acc));
    try support.waitIdle(data);
    {
        events.clearRetainingCapacity();
        tries = 0;
        while (std.mem.indexOf(u8, events.items, "\"kind\":\"service_revoked\"") == null) : (tries += 1) {
            if (tries > 200) return error.Timeout;
            try expectOk(lib("ravine_engine_follow")(a, 50, &follow));
            defer _ = lib("ravine_buf_free")(&follow.events_json);
            try events.appendSlice(gpa, bufText(&follow.events_json));
        }
        const got = try takeText(lib("ravine_engine_snapshot")(a, &out), &out);
        defer gpa.free(got);
        try expectHolds(got, "\"services\":[]");
    }
    try expectCode(@backingInt(api.ErrorCode.unknown_service), lib("ravine_network_revoke_service")(a, main, 11434, &acc));
    try expectCode(unknown_computer, lib("ravine_network_revoke_service")(a, 99, 11434, &acc));

    // extensions: imported, refused, inspected, installed, disabled, enabled and removed.
    {
        const imported = try takeText(lib("ravine_extensions_import")(a, str(test_manifest), &out), &out);
        defer gpa.free(imported);
        try expectHolds(imported, "\"id\":\"acme\"");
        try expectCode(@backingInt(api.ErrorCode.already_imported), lib("ravine_extensions_import")(a, str(test_manifest), &out));
        {
            // A refused manifest says why and where.
            var st = lib("ravine_extensions_import")(a, str(bad_host_manifest), &out);
            defer _ = lib("ravine_buf_free")(&st.message);
            try testing.expectEqual(@as(i32, @backingInt(api.ErrorCode.manifest_refused)), st.code);
            try expectHolds(bufText(&st.message), "\"error\":\"badHost\",\"field\":\"presets.hosts[0]\"");
        }
        try expectCode(@backingInt(api.ErrorCode.shipped_with_ravine), lib("ravine_extensions_remove")(a, str("anthropic"), &acc));
        try expectCode(@backingInt(api.ErrorCode.unknown_extension), lib("ravine_extensions_remove")(a, str("nobody"), &acc));
        const listed = try takeText(lib("ravine_extensions_list")(a, &out), &out);
        defer gpa.free(listed);
        try expectHolds(listed, "\"id\":\"acme\",\"origin\":\"imported\"");
        try expectHolds(listed, "\"id\":\"anthropic\",\"origin\":\"shipped\"");
        const inspected = try takeText(lib("ravine_extensions_inspect")(a, str("acme"), main, &out), &out);
        defer gpa.free(inspected);
        try expectHolds(inspected, "\"hosts_to_allow\":[\"api.acme.dev\"]");
        try expectHolds(inspected, "\"grants_text\":\"Acme API (acme): data only, makes no computer\\n");
        const digest_at = std.mem.indexOf(u8, inspected, "\"digest\":\"") orelse return error.TestUnexpectedResult;
        const digest = inspected[digest_at + "\"digest\":\"".len ..][0..64];
        try expectCode(@backingInt(api.ErrorCode.changed_since_shown), lib("ravine_extensions_install")(a, main, str("acme"), str("0000000000000000000000000000000000000000000000000000000000000000"), &acc));
        try expectOk(lib("ravine_extensions_install")(a, main, str("acme"), str(digest), &acc));
        try testing.expect(acc.op != 0);
        try support.waitIdle(data);
        try expectCode(@backingInt(api.ErrorCode.extension_installed), lib("ravine_extensions_install")(a, main, str("acme"), str(digest), &acc));
        {
            const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
            defer gpa.free(rules);
            try expectHolds(rules, "hold-acme-delete");
        }
        try expectCode(@backingInt(api.ErrorCode.extension_enabled), lib("ravine_extensions_remove")(a, str("acme"), &acc));
        try expectOk(lib("ravine_extensions_disable")(a, main, str("acme"), &acc));
        try support.waitIdle(data);
        {
            const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
            defer gpa.free(rules);
            try testing.expect(std.mem.indexOf(u8, rules, "acme") == null);
            // Its hosts stay.
            const hosts = try takeText(lib("ravine_network_list_hosts")(a, main, &out), &out);
            defer gpa.free(hosts);
            try expectHolds(hosts, "api.acme.dev");
        }
        try expectOk(lib("ravine_extensions_enable")(a, main, str("acme"), str(digest), &acc));
        try support.waitIdle(data);
        {
            const rules = try takeText(lib("ravine_network_list_rules")(a, main, &out), &out);
            defer gpa.free(rules);
            try expectHolds(rules, "allow-acme-search");
        }
        try expectOk(lib("ravine_extensions_disable")(a, main, str("acme"), &acc));
        try support.waitIdle(data);
        try expectOk(lib("ravine_extensions_remove")(a, str("acme"), &acc));
        const after = try takeText(lib("ravine_extensions_list")(a, &out), &out);
        defer gpa.free(after);
        try testing.expect(std.mem.indexOf(u8, after, "\"acme\"") == null);
    }
    // The panels the engine serves, and one over `main`'s record, which holds no model call.
    {
        const listed = try takeText(lib("ravine_panels_list")(a, h.RAVINE_PANEL_TRAFFIC, &out), &out);
        defer gpa.free(listed);
        try expectHolds(listed, "{\"extension\":\"anthropic\",\"panel\":\"anthropic-traffic\",");
        const shown = try takeText(lib("ravine_panels_show")(a, main, str("anthropic"), str("anthropic-traffic"), &out), &out);
        defer gpa.free(shown);
        try expectHolds(shown, "\"skipped\":0,\"counted\":0,\"calls_split\":0,");
        try expectCode(@backingInt(api.ErrorCode.unknown_panel), lib("ravine_panels_show")(a, main, str("anthropic"), str("nothing"), &out));
    }

    // Files imported from your Mac: a computer set up with a copy-in is set up, started and
    // copied into, and a second import into it once it runs.
    {
        const spec: ravine.RavineImportSpec = .{ .source = str("/Users/me/app"), .dest = str("app"), .include_ignored = false, .include_env = false, .https_remotes = true };
        try expectOk(lib("ravine_computers_setup_with_copy_in")(a, str("copied"), h.RAVINE_NETWORK_LIMITED, &spec, &acc));
        const copied = acc.computer;
        try testing.expect(copied != 0 and acc.op != 0);
        try support.waitIdle(data);
        {
            const got = try takeText(lib("ravine_computers_get")(a, copied, &out), &out);
            defer gpa.free(got);
            try expectHolds(got, "\"name\":\"copied\",\"state\":\"running\"");
        }
        const again: ravine.RavineImportSpec = .{ .source = str("/Users/me/notes.md"), .dest = str("docs/notes.md"), .include_ignored = true, .include_env = false, .https_remotes = false };
        try expectOk(lib("ravine_computers_import")(a, copied, &again, &acc));
        try testing.expect(acc.op != 0);
        try testing.expectEqual(@as(u64, 0), acc.computer | acc.secret | acc.checkpoint);
        try support.waitIdle(data);
        try expectCode(unknown_computer, lib("ravine_computers_import")(a, 99, &again, &acc));
        // A destination that leaves the home, a relative source, and no spec at all.
        const outside: ravine.RavineImportSpec = .{ .source = str("/Users/me/app"), .dest = str("../etc"), .include_ignored = false, .include_env = false, .https_remotes = false };
        try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_computers_import")(a, copied, &outside, &acc));
        const relative: ravine.RavineImportSpec = .{ .source = str("app"), .dest = str("app2"), .include_ignored = false, .include_env = false, .https_remotes = false };
        try expectCode(@backingInt(api.ErrorCode.invalid_input), lib("ravine_computers_import")(a, copied, &relative, &acc));
        try expectCode(@backingInt(ravine.Code.invalid_argument), lib("ravine_computers_import")(a, copied, null, &acc));
        try expectCode(@backingInt(ravine.Code.invalid_argument), lib("ravine_computers_setup_with_copy_in")(a, str("other"), h.RAVINE_NETWORK_LIMITED, null, &acc));
    }

    {
        // Reaches no engine: answered as the engine reads the manifest, whatever runs.
        const shipped = ravine.extensions.registry.shipped[0].bytes;
        var manifest_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(lib("ravine_extension_manifest_read")(str(shipped), &manifest_out));
        try expectOk(lib("ravine_extension_files_check")(str(""), str(shipped)));
        var about: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(lib("ravine_extension_refusal_about")(str("acme.json"), str(bad_host_manifest), str("badHost"), str("presets.hosts[0]"), &about));
        try expectHolds(bufText(&about), "acme.json, line 2 (badHost at presets.hosts[0]): ");
        try expectOk(lib("ravine_buf_free")(&about));
        defer _ = lib("ravine_buf_free")(&manifest_out);
        try checkManifestAnswer(shipped, bufText(&manifest_out));
        // Nor does what a line of the disk's gaps is.
        var is_loss = false;
        for ([_][]const u8{ "written_back", "journal", "a reason of a later build" }, [_]bool{ false, true, true }) |reason, want| {
            try expectOk(lib("ravine_record_disk_gap_is_loss")(str(reason), &is_loss));
            try testing.expectEqual(want, is_loss);
        }
    }
    try everyFunctionLooseAndServer(a, data);

    try expectOk(lib("ravine_client_close")(a));
    open = false;
    try expectCode(@backingInt(ravine.Code.handle_closed), lib("ravine_engine_status")(a, &out));
    stopped = true;
    try expectOk(lib("ravine_client_deinit")());
    ravine.useAllocator(null);

    for (exported, called) |name, was_called| {
        if (!was_called) {
            std.debug.print("never called: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    engine_stopped = true;
    try r.stop(gpa);
}

/// Out-of-line helpers so `everyFunction()`'s own test-harness stack frame does not pin path
/// buffers on the 256 KiB thread stack during engine calls.
noinline fn everyFunctionSsh(a: ravine.RavineClient, data: [:0]const u8) !void {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var ssh_dir = try support.TmpDir.make("c-ssh");
    defer ssh_dir.remove();
    var ssh_buf: sys.PathBuf = undefined;
    var body: [sys.path_max + 64]u8 = undefined;
    const fake = try io.remote.writeFakeSsh(ssh_dir.path(), "ssh", try std.fmt.bufPrint(&body, "[ \"$RAVINE_TARGET\" = down ] && exit 255\nshift\nexec '{s}' \"$@\"", .{ravine_bin.path}), &ssh_buf);
    ravine.useSsh(fake);
    defer ravine.useSsh(null);
    var over_ssh: ravine.RavineClient = 0;
    try expectOk(lib("ravine_client_open_ssh")(str("me@devbox"), str(data), &over_ssh));
    const through = try takeText(ravine.ravine_engine_status(over_ssh, &out), &out);
    defer gpa.free(through);
    const direct = try takeText(ravine.ravine_engine_status(a, &out), &out);
    defer gpa.free(direct);
    try testing.expectEqualStrings(direct, through);
    try expectOk(ravine.ravine_client_close(over_ssh));
    try expectOk(lib("ravine_client_open_ssh_at")(str("me@devbox"), str(data), str("/home/u/.local/bin/ravine"), &over_ssh));
    try expectOk(ravine.ravine_client_close(over_ssh));
    try expectCode(h.RAVINE_INVALID_ARGUMENT, ravine.ravine_client_open_ssh_at(str("devbox"), str(""), str("/a;id"), &over_ssh));
    // A host that does not answer is the engine not reached, and hands out no handle.
    var none_open: ravine.RavineClient = 7;
    try expectCode(@backingInt(api.ErrorCode.engine_unreachable), ravine.ravine_client_open_ssh(str("down"), str(""), &none_open));
    try testing.expectEqual(@as(ravine.RavineClient, 0), none_open);
    // A target or a directory ssh or a shell would read as more than a word runs nothing.
    for ([_][2][]const u8{
        .{ "-oProxyCommand=evil", "" },
        .{ "", "" },
        .{ "host name", "" },
        .{ "devbox", "relative" },
        .{ "devbox", "/srv/ravine; id" },
    }) |bad| {
        try expectCode(h.RAVINE_INVALID_ARGUMENT, ravine.ravine_client_open_ssh(str(bad[0]), str(bad[1]), &none_open));
        try testing.expectEqual(@as(ravine.RavineClient, 0), none_open);
    }
    try expectCode(h.RAVINE_INVALID_ARGUMENT, ravine.ravine_client_open_ssh(str("devbox"), str(""), null));
}

noinline fn everyFunctionOpinions(a: ravine.RavineClient, main: u64, data: [:0]const u8) !void {
    const unknown_computer: i32 = @backingInt(api.ErrorCode.unknown_computer);
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    const empty_ops = try takeText(lib("ravine_record_opinions")(a, main, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
    defer gpa.free(empty_ops);
    try testing.expectEqualStrings("", empty_ops);
    try expectCode(unknown_computer, lib("ravine_record_opinions")(a, 99, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out));

    var comp_root_buf: sys.PathBuf = undefined;
    const comp_root = try sys.pathZ(&comp_root_buf, "{s}/computers", .{data});
    sys.mkdirPrivate(comp_root) catch {};
    var comp_dir_buf: sys.PathBuf = undefined;
    const comp_dir = try sys.pathZ(&comp_dir_buf, "{s}/computers/c-{x:0>16}", .{ data, main });
    sys.mkdirPrivate(comp_dir) catch {};
    var op_buf: sys.PathBuf = undefined;
    const op_path = try sys.pathZ(&op_buf, "{s}/opinions.jsonl", .{comp_dir});
    const sample_ops =
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"fact_index\":0,\"fact_line\":1,\"opinion\":{\"matched\":1}}\n" ++
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"target\":\"report\",\"report_index\":0,\"report_count\":1,\"report_n\":1,\"opinion\":\"matched\"}\n" ++
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":1,\"target\":\"report\",\"report_index\":1,\"report_count\":1,\"report_n\":2,\"opinion\":\"mismatch\"}\n";
    const op_fd = try sys.open(op_path, .write_create);
    defer sys.close(op_fd);
    try sys.writeAll(op_fd, sample_ops);

    const all_ops = try takeText(lib("ravine_record_opinions")(a, main, .{ .present = false, .value = 0 }, .{ .present = false, .value = 0 }, &out), &out);
    defer gpa.free(all_ops);
    try testing.expectEqualStrings(sample_ops, all_ops);
    const page2 = try takeText(lib("ravine_record_opinions")(a, main, .{ .present = true, .value = 1 }, .{ .present = true, .value = 2 }, &out), &out);
    defer gpa.free(page2);
    try expectHolds(page2, "\"opinion\":\"mismatch\"");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page2, "\n"));
}

noinline fn everyFunctionReceiptExportFile(a: ravine.RavineClient, cp2: u64, md: []const u8) !void {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var export_dir = try support.TmpDir.make("c-all-export");
    defer export_dir.remove();
    var dest_buf: sys.PathBuf = undefined;
    const dest = try export_dir.sub(&dest_buf, "receipt.md");
    const written = try takeText(lib("ravine_receipts_export")(a, cp2, h.RAVINE_EXPORT_MARKDOWN, false, false, str(dest), &out), &out);
    defer gpa.free(written);
    try expectHolds(written, "\"kind\":\"written\",\"data\":\"");
    try expectHolds(written, dest);
    const file = try sys.readFileAlloc(gpa, dest, 1 << 20);
    defer gpa.free(file);
    try testing.expectEqualStrings(md, file);
}

noinline fn everyFunctionLooseAndServer(a: ravine.RavineClient, data: [:0]const u8) !void {
    try testing.expectEqual(@as(u16, api.version), lib("ravine_client_protocol_version")(a));
    var ver_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_version_info")(&ver_out));
    defer _ = lib("ravine_buf_free")(&ver_out);
    try expectHolds(bufText(&ver_out), "\"protocol\":10");

    var cfg_buf: sys.PathBuf = undefined;
    const missing_cfg = try sys.pathZ(&cfg_buf, "{s}/no-ssh-config", .{data});
    var inc_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_ssh_include_state")(str(data), str(missing_cfg), &inc_out));
    defer _ = lib("ravine_buf_free")(&inc_out);
    try expectHolds(bufText(&inc_out), "\"local\":\"absent\",\"remote\":\"absent\",\"error\":null");

    var path_a: sys.PathBuf = undefined;
    const tmp_ssh_cfg = try sys.pathZ(&path_a, "{s}/tmp-ssh-config", .{data});
    var inc_inst_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_ssh_include_install")(str(data), str(tmp_ssh_cfg), &inc_inst_out));
    defer _ = lib("ravine_buf_free")(&inc_inst_out);
    try expectHolds(bufText(&inc_inst_out), "\"state\":\"first\"");
    var inc_un_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_ssh_include_uninstall")(str(data), str(tmp_ssh_cfg), &inc_un_out));
    defer _ = lib("ravine_buf_free")(&inc_un_out);
    try expectHolds(bufText(&inc_un_out), "\"state\":\"absent\"");

    var path_b: sys.PathBuf = undefined;
    var path_c: sys.PathBuf = undefined;
    const cli_home = try sys.pathZ(&path_a, "{s}/cli-home", .{data});
    try sys.mkdirPrivate(cli_home);
    const cli_bin = try sys.pathZ(&path_b, "{s}/cli-bin", .{data});
    try sys.mkdirPrivate(cli_bin);
    try sys.writeFileAtomic(data, "fake-ravine", "#!/bin/sh\necho ok\n");
    const fake_app = try sys.pathZ(&path_c, "{s}/fake-ravine", .{data});
    var cli_st_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_cli_link_state")(str(fake_app), str(cli_bin), str(cli_home), false, &cli_st_out));
    defer _ = lib("ravine_buf_free")(&cli_st_out);
    try expectHolds(bufText(&cli_st_out), "\"status\":\"absent\"");
    var cli_in_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_cli_link_install")(str(fake_app), str(cli_bin), str(cli_home), false, &cli_in_out));
    defer _ = lib("ravine_buf_free")(&cli_in_out);
    try expectHolds(bufText(&cli_in_out), "\"status\":\"linked\"");
    var cli_rm_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_cli_link_remove")(str(fake_app), str(cli_bin), str(cli_home), false, &cli_rm_out));
    defer _ = lib("ravine_buf_free")(&cli_rm_out);
    try expectHolds(bufText(&cli_rm_out), "\"status\":\"absent\"");

    var sync_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_host_sync_ssh")(str(data), str("devbox"), str("/usr/local/bin/ravine"), str(missing_cfg), &sync_out));
    defer _ = lib("ravine_buf_free")(&sync_out);
    try expectHolds(bufText(&sync_out), "\"ok\":false");
    try expectHolds(bufText(&sync_out), "\"error\":\"unknown_host\"");
    var drop_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_host_drop_ssh")(str(data), str("devbox"), str("/usr/local/bin/ravine"), str(missing_cfg), &drop_out));
    defer _ = lib("ravine_buf_free")(&drop_out);
    try expectHolds(bufText(&drop_out), "\"ok\":true");
    var hosts_change_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_hosts_change")(str(data), str("{\"change\":\"remove\",\"host\":{\"name\":\"devbox\",\"ssh_target\":\"\"}}"), &hosts_change_out));
    defer _ = lib("ravine_buf_free")(&hosts_change_out);
    try expectHolds(bufText(&hosts_change_out), "\"error\":\"unknown\"");
    var hosts_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_hosts_read")(str(data), &hosts_out));
    defer _ = lib("ravine_buf_free")(&hosts_out);
    try expectHolds(bufText(&hosts_out), "\"whole\":true,\"hosts\":[]");
    var name_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_hosts_infer_name")(str("me@dev.example.com"), &name_out));
    defer _ = lib("ravine_buf_free")(&name_out);
    try testing.expectEqualStrings("dev-box", bufText(&name_out));
    var recipes_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_recipes_list")(str(data), &recipes_out));
    defer _ = lib("ravine_buf_free")(&recipes_out);
    try expectHolds(bufText(&recipes_out), "\"recipes\":[],\"earlier_ravine\":[]");
    try expectOk(lib("ravine_text_check")(h.RAVINE_TEXT_ENV_VAR, str("STRIPE_KEY")));
    try expectOk(lib("ravine_attach_check")(0, 0, 0));
    var export_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_export_path")(str("/r.md"), &export_out));
    defer _ = lib("ravine_buf_free")(&export_out);
    try testing.expectEqualStrings("/r.md", bufText(&export_out));
    var preview_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_preview_check")(str(preview_request), &preview_out));
    defer _ = lib("ravine_buf_free")(&preview_out);
    try expectHolds(bufText(&preview_out), "\"main_frame\":true");
    var read_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_record_read")(str(checkpoint_line), .{ .present = false, .value = 0 }, &read_out));
    defer _ = lib("ravine_buf_free")(&read_out);
    try expectHolds(bufText(&read_out), "\"tells\":true");
    var places_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_line_places")(str("{\"lines\":[" ++ checkpoint_line ++ "],\"places\":[]}"), &places_out));
    defer _ = lib("ravine_buf_free")(&places_out);
    try expectHolds(bufText(&places_out), "\"at\":{\"checkpoint\":3,\"seq\":5}");
    var cut_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_receipt_cut")(str(cut_request), &cut_out));
    defer _ = lib("ravine_buf_free")(&cut_out);
    try expectHolds(bufText(&cut_out), "\"outcome\":\"cut\"");
    var launch_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_launcher_resolve")(str(launch_config), &launch_out));
    defer _ = lib("ravine_buf_free")(&launch_out);
    try expectHolds(bufText(&launch_out), "\"executable\":\"/bin/sh\"");
    var pid: i32 = 0;
    try expectOk(lib("ravine_launcher_spawn")(str("{\"executable\":\"/usr/bin/true\",\"arguments\":[]}"), no_str, str("{}"), &pid));
    try testing.expectEqual(io.proc.Ended{ .exited = 0 }, io.proc.wait(pid));
    var free = false;
    try expectOk(lib("ravine_launcher_lock_free")(str("/nonexistent/ravine/data"), &free));
    try testing.expect(free);
    var image_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try presentedOver(lib);
    try expectOk(lib("ravine_base_image_status")(str(data), .{ .present = false, .value = 0 }, &image_out));
    defer _ = lib("ravine_buf_free")(&image_out);
    try testing.expectEqualStrings("{\"v\":10,\"status\":null}", bufText(&image_out));
    var plat_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_host_platform")(str("me@devbox"), str("/usr/bin/false"), &plat_out));
    defer _ = lib("ravine_buf_free")(&plat_out);
    try expectHolds(bufText(&plat_out), "\"ok\":false");

    var chk_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_server_check")(str("me@devbox"), no_str, no_str, str("/usr/bin/false"), &chk_out));
    defer _ = lib("ravine_buf_free")(&chk_out);
    try expectHolds(bufText(&chk_out), "\"outcome\":\"unreachable\"");
    const inst_bundle = try makeServerFakeBundle(data, &path_a);
    var inst_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_server_install")(str("me@devbox"), no_str, str("0.2.0"), str(inst_bundle), str("/usr/bin/false"), null, null, &inst_out));
    defer _ = lib("ravine_buf_free")(&inst_out);
    try expectHolds(bufText(&inst_out), "\"outcome\":\"failed\"");
    var uninst_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(lib("ravine_server_uninstall")(str("me@devbox"), no_str, str("/usr/bin/false"), &uninst_out));
    defer _ = lib("ravine_buf_free")(&uninst_out);
    try expectHolds(bufText(&uninst_out), "\"outcome\":\"failed\"");
}

/// An extension of someone else's: a host it allows and reads, a rule that holds the deletes it
/// runs, and one that allows the rest of its tools.
const test_manifest =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme API",
    \\ "presets":{"hosts":["api.acme.dev"],"read":["api.acme.dev"],"secrets":[]},
    \\ "rules":[
    \\  {"id":"hold-acme-delete","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"versioned_prefix":"delete_"}},"action":"hold","ask":"Allow a delete call?"},
    \\  {"id":"allow-acme-search","when":{"host":"api.acme.dev","fact":"tool_declared"},"action":"allow"}],
    \\ "decoders":[],"panels":[],"tools":[]}
;

/// The same, with a host that is no public name.
const bad_host_manifest =
    \\{"v":1,"kind":"declarative","id":"acme-bad","name":"Acme API",
    \\ "presets":{"hosts":["localhost"],"read":[],"secrets":[]},
    \\ "rules":[],"decoders":[],"panels":[],"tools":[]}
;

/// A snapshot or a follow on its own thread: the first call of a handle, which makes its
/// follower.
const Connecting = struct {
    handle: ravine.RavineClient,
    follow: bool,
    status: ravine.RavineStatus = undefined,
    returned_ns: u64 = 0,

    fn run(self: *Connecting) void {
        if (self.follow) {
            var f: ravine.RavineFollow = undefined;
            self.status = ravine.ravine_engine_follow(self.handle, -1, &f);
            _ = ravine.ravine_buf_free(&f.events_json);
        } else {
            var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
            self.status = ravine.ravine_engine_snapshot(self.handle, &out);
            _ = ravine.ravine_buf_free(&out);
        }
        self.returned_ns = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => std.math.maxInt(u64),
        };
    }
};

/// Takes the next connection on `listen_fd` and waits for its hello, which is never answered.
fn helloFrom(listen_fd: sys.Fd) !sys.Fd {
    try testing.expect(try io.socket.pollReadable(listen_fd, 5000));
    const conn = (try io.socket.acceptNext(listen_fd)) orelse return error.TestUnexpectedResult;
    errdefer sys.close(conn);
    try testing.expect(try io.socket.pollReadable(conn, 5000));
    return conn;
}

test "W3-2: a close wakes a snapshot, and a stop a follow, whose follower is still connecting" {
    try begin();
    var tmp = try support.TmpDir.make("c-connecting");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    var b: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &b));
    // In the engine's place, a socket that takes connections and never answers.
    try r.stop(gpa);
    var sock_buf: sys.PathBuf = undefined;
    const listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&sock_buf, tmp.path()));
    defer sys.close(listen_fd);

    // The handle's first snapshot makes its follower: it connects, says hello, and waits for a
    // welcome. A close on another thread wakes it.
    var snap: Connecting = .{ .handle = a, .follow = false };
    const t1 = try std.Thread.spawn(.{}, Connecting.run, .{&snap});
    const conn1 = try helloFrom(listen_fd);
    defer sys.close(conn1);
    const closed_at = try sys.tryAwakeNs();
    try expectOk(ravine.ravine_client_close(a));
    t1.join();
    const close_ms = (snap.returned_ns -| closed_at) / std.time.ns_per_ms;
    try expectCode(@backingInt(ravine.Code.handle_closed), snap.status);

    // The handle's first follow makes its follower too. A stop of the whole library wakes it,
    // and waits for it to return.
    var fol: Connecting = .{ .handle = b, .follow = true };
    const t2 = try std.Thread.spawn(.{}, Connecting.run, .{&fol});
    const conn2 = try helloFrom(listen_fd);
    defer sys.close(conn2);
    const stopped_at = try sys.tryAwakeNs();
    try expectCode(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit());
    const stop_ms = ((try sys.tryAwakeNs()) -| stopped_at) / std.time.ns_per_ms;
    t2.join();
    ravine.useAllocator(null);
    try testing.expect(fol.status.code != 0);

    if (close_ms >= 1000 or stop_ms >= 1000) {
        std.debug.print("W3-2: the snapshot returned {d} ms after the close, the stop took {d} ms\n", .{ close_ms, stop_ms });
        return error.TestUnexpectedResult;
    }
}

test "B18b: secrets.add details_json uses name per mvp-api-v3" {
    try begin();
    var tmp = try support.TmpDir.make("c-b18b-name");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    const hosts = [_]ravine.RavineStr{str("api.github.com")};
    var val = "ghp_valid_secret_value_123456".*;
    var acc: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_secrets_add(a, str("github"), &hosts, hosts.len, &val, val.len, &acc));
    defer _ = ravine.ravine_buf_free(&acc.details_json);
    const details = try gpa.dupe(u8, bufText(&acc.details_json));
    defer gpa.free(details);
    try expectOk(ravine.ravine_buf_free(&acc.details_json));
    try expectOk(ravine.ravine_client_close(a));
    try end();
    try expectHolds(details, "\"name\":\"github\"");
    try expectLacks(details, "\"secret_name\"");
}

test "a refused extension import with no memory for its reason answers out_of_memory" {
    var failing: testing.FailingAllocator = .init(gpa, .{});
    ravine.useAllocator(failing.allocator());
    defer ravine.useAllocator(null);
    try expectOk(ravine.ravine_client_init());
    defer endChecked();
    var tmp = try support.TmpDir.make("c-import-oom");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    defer r.stop(gpa) catch |err| std.debug.panic("engine stop: {t}", .{err});
    var a: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &a));
    defer _ = ravine.ravine_client_close(a);
    var out: ravine.RavineBuf = undefined;
    // With memory, the refusal; then every allocation once the call has its connection fails.
    try expectCode(@backingInt(api.ErrorCode.manifest_refused), ravine.ravine_extensions_import(a, str(bad_host_manifest), &out));
    failing.fail_index = failing.alloc_index;
    const st = ravine.ravine_extensions_import(a, str(bad_host_manifest), &out);
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(failing.has_induced_failure);
    try expectCode(@backingInt(ravine.Code.out_of_memory), st);
}

test "ravine_engine_stop enforces idle, managed-by-app, history pinning, and closed handle" {
    try begin();
    var tmp = try support.TmpDir.make("c-engine-stop");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000, .managed_by_app = true, .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    var handle: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &handle));
    var out: ravine.RavineAccepted = undefined;
    try expectOk(ravine.ravine_computers_setup(handle, str("main"), @backingInt(api.NetworkMode.closed), &out));
    const cid = out.computer;
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_computers_start(handle, cid, &out));
    try support.waitIdle(tmp.path());

    // Non-force refuses while a computer is running.
    try expectCode(@backingInt(api.ErrorCode.computer_running), ravine.ravine_engine_stop(handle, false, true));

    // Stop the computer, then idle app-managed stop succeeds.
    try expectOk(ravine.ravine_computers_stop(handle, cid, &out));
    try support.waitIdle(tmp.path());
    try expectOk(ravine.ravine_engine_stop(handle, false, true));
    stopped = true;
    try r.stop(gpa);

    // Closed handle refuses with RAVINE_HANDLE_CLOSED.
    try expectOk(ravine.ravine_client_close(handle));
    try expectCode(@backingInt(ravine.Code.handle_closed), ravine.ravine_engine_stop(handle, false, false));
    try end();
}

// ---------------------------------------------------------------------------------------------
// Extension manifests, read with no library started
// ---------------------------------------------------------------------------------------------

const extension_manifest = ravine.extensions.manifest;
const invalid_input: i32 = @intCast(@backingInt(api.ErrorCode.invalid_input));

/// Set while a planted test feeds a checker a fault it must catch: the checker then says nothing
/// of what it caught.
var planting = false;

/// Prints why a checker failed, unless a fault was planted for it to catch.
fn note(comptime fmt: []const u8, args: anytype) void {
    if (!planting) std.debug.print(fmt, args);
}

fn expectCount(what: []const u8, want: usize, got: usize) !void {
    if (want != got) {
        note("the answer's {s} has {d} parts, not {d}\n", .{ what, got, want });
        return error.TestUnexpectedResult;
    }
}

/// What `ravine_extension_manifest_read` answered: its status's code, and the text of its out
/// on success or of its message otherwise, copied. Both buffers are freed through the library,
/// which must take each back.
const ManifestReply = struct {
    code: i32,
    text: []u8,

    fn deinit(self: ManifestReply) void {
        gpa.free(self.text);
    }
};

fn readManifest(bytes: []const u8) !ManifestReply {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var st = ravine.ravine_extension_manifest_read(str(bytes), &out);
    if (st.code != 0 and out.ptr != null) return error.TestUnexpectedResult;
    const text = try gpa.dupe(u8, if (st.code == 0) bufText(&out) else bufText(&st.message));
    errdefer gpa.free(text);
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_buf_free(&st.message));
    return .{ .code = st.code, .text = text };
}

/// Whether two JSON values are the same, their objects' keys in any order.
fn sameJson(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .integer => |x| b == .integer and b.integer == x,
        .float => |x| b == .float and b.float == x,
        .number_string => |x| b == .number_string and std.mem.eql(u8, x, b.number_string),
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| b == .array and x.items.len == b.array.items.len and for (x.items, b.array.items) |i, j| {
            if (!sameJson(i, j)) break false;
        } else true,
        .object => |x| b == .object and x.count() == b.object.count() and for (x.keys(), x.values()) |k, v| {
            const w = b.object.get(k) orelse break false;
            if (!sameJson(v, w)) break false;
        } else true,
    };
}

/// An empty JSON list, which allocates nothing.
fn emptyList() std.json.Value {
    return .{ .array = .init(gpa) };
}

/// `key` of `o` as the answer writes it: what the manifest wrote, or what reading left out gave.
fn orElse(o: std.json.ObjectMap, key: []const u8, absent: std.json.Value) std.json.Value {
    return o.get(key) orelse absent;
}

fn expectSame(what: []const u8, want: std.json.Value, got: ?std.json.Value) !void {
    const g = got orelse {
        note("the answer has no {s}\n", .{what});
        return error.TestUnexpectedResult;
    };
    if (!sameJson(want, g)) {
        note("the answer's {s} is not the manifest's\n", .{what});
        return error.TestUnexpectedResult;
    }
}

/// Holds the answer for the manifest `source` to the manifest itself, read on its own here: the
/// fields in their order, the SHA-256 of `source`, and each part as `source` writes it, with a
/// part it leaves out as `null` or an empty list.
fn checkManifestAnswer(source: []const u8, answer: []const u8) !void {
    const src = try std.json.parseFromSlice(std.json.Value, gpa, source, .{});
    defer src.deinit();
    const got = try std.json.parseFromSlice(std.json.Value, gpa, answer, .{});
    defer got.deinit();
    const s = src.value.object;
    if (got.value != .object) return error.TestUnexpectedResult;
    const a = got.value.object;
    const order = [_][]const u8{ "v", "kind", "id", "name", "about", "digest", "presets", "rules", "decoders", "panels", "tools" };
    try expectCount("fields", order.len, a.count());
    for (order, a.keys()) |want, key| {
        if (!std.mem.eql(u8, want, key)) {
            note("the answer has {s} where {s} is\n", .{ key, want });
            return error.TestUnexpectedResult;
        }
    }
    try expectSame("v", .{ .integer = 1 }, a.get("v"));
    try expectSame("kind", .{ .string = "declarative" }, a.get("kind"));
    try expectSame("id", s.get("id").?, a.get("id"));
    try expectSame("name", s.get("name").?, a.get("name"));
    try expectSame("about", orElse(s, "about", .null), a.get("about"));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    try expectSame("digest", .{ .string = &std.fmt.bytesToHex(digest, .lower) }, a.get("digest"));

    const no_presets: std.json.ObjectMap = .empty;
    const sp = if (s.get("presets")) |p| p.object else no_presets;
    const ap = (a.get("presets") orelse return error.TestUnexpectedResult).object;
    try expectCount("presets", 4, ap.count());
    try expectSame("presets.hosts", orElse(sp, "hosts", emptyList()), ap.get("hosts"));
    try expectSame("presets.read", orElse(sp, "read", emptyList()), ap.get("read"));
    // Each service as the manifest writes it: its id, its name and its port.
    const s_services = orElse(sp, "services", emptyList()).array.items;
    const a_services = (ap.get("services") orelse return error.TestUnexpectedResult).array.items;
    try expectCount("services", s_services.len, a_services.len);
    for (s_services, a_services) |sv, av| {
        try expectCount("service", 3, av.object.count());
        for ([_][]const u8{ "id", "name", "port" }) |k| try expectSame(k, sv.object.get(k).?, av.object.get(k));
    }
    const s_secrets = orElse(sp, "secrets", emptyList()).array.items;
    const a_secrets = (ap.get("secrets") orelse return error.TestUnexpectedResult).array.items;
    try expectCount("secrets", s_secrets.len, a_secrets.len);
    for (s_secrets, a_secrets) |st, at| {
        const so = st.object;
        const ao = at.object;
        try expectCount("secret", 5, ao.count());
        for ([_][]const u8{ "template", "env_var", "hosts", "places" }) |k| try expectSame(k, so.get(k).?, ao.get(k));
        try expectSame("known_prefix", orElse(so, "known_prefix", .null), ao.get("known_prefix"));
    }

    const s_rules = orElse(s, "rules", emptyList()).array.items;
    const a_rules = (a.get("rules") orelse return error.TestUnexpectedResult).array.items;
    try expectCount("rules", s_rules.len, a_rules.len);
    for (s_rules, a_rules) |sr, ar| {
        const so = sr.object;
        const ao = ar.object;
        try expectCount("rule", 4, ao.count());
        try expectSame("rule id", so.get("id").?, ao.get("id"));
        try expectSame("rule action", so.get("action").?, ao.get("action"));
        try expectSame("rule ask", orElse(so, "ask", .null), ao.get("ask"));
        const sw = so.get("when").?.object;
        const aw = (ao.get("when") orelse return error.TestUnexpectedResult).object;
        if (sw.get("service") != null) {
            // A rule on a service is answered by its port and what narrows it, `null` for what it
            // leaves out, and no host.
            try expectCount("rule's when", 4, aw.count());
            try expectSame("rule service", sw.get("service").?, aw.get("service"));
            try expectSame("rule method", orElse(sw, "method", .null), aw.get("method"));
            try expectSame("rule path", orElse(sw, "path", .null), aw.get("path"));
            if (sw.get("field")) |sf| {
                const af = (aw.get("field") orelse return error.TestUnexpectedResult).object;
                try expectCount("rule's field", 3, af.count());
                try expectSame("field key", sf.object.get("key").?, af.get("key"));
                const ops = [_][]const u8{ "equals", "prefix", "suffix" };
                const op = for (ops) |o| {
                    if (sf.object.get(o) != null) break o;
                } else return error.TestUnexpectedResult;
                try expectSame("field op", .{ .string = op }, af.get("op"));
                try expectSame("field values", sf.object.get(op).?, af.get("values"));
            } else try expectSame("rule field", .null, aw.get("field"));
            continue;
        }
        try expectCount("rule's when", 3, aw.count());
        try expectSame("rule host", sw.get("host").?, aw.get("host"));
        try expectSame("rule fact", sw.get("fact").?, aw.get("fact"));
        try expectSame("rule kind", orElse(sw, "kind", .null), aw.get("kind"));
    }

    try expectSame("decoders", orElse(s, "decoders", emptyList()), a.get("decoders"));
    const s_panels = orElse(s, "panels", emptyList()).array.items;
    const a_panels = (a.get("panels") orelse return error.TestUnexpectedResult).array.items;
    try expectCount("panels", s_panels.len, a_panels.len);
    for (s_panels, a_panels) |sp_, ap_| switch (sp_) {
        .string => try expectSame("panel file", sp_, ap_),
        .object => |so| {
            // A panel written in the manifest is answered by its name and its title alone.
            try expectCount("panel", 2, ap_.object.count());
            try expectSame("panel id", so.get("id").?, ap_.object.get("id"));
            try expectSame("panel title", so.get("title").?, ap_.object.get("title"));
        },
        .null, .bool, .integer, .float, .number_string, .array => return error.TestUnexpectedResult,
    };
    try expectSame("tools", emptyList(), a.get("tools"));
}

/// Holds the answer for `bytes` to a refusal whose message is exactly `want`.
fn checkRefusal(bytes: []const u8, want: []const u8) !void {
    const reply = try readManifest(bytes);
    defer reply.deinit();
    if (reply.code != invalid_input or !std.mem.eql(u8, reply.text, want)) {
        note("answered {d} {s}, not {d} {s}\n", .{ reply.code, reply.text, invalid_input, want });
        return error.TestUnexpectedResult;
    }
}

const acme =
    \\{"v":1,"kind":"declarative","id":"acme","name":"Acme API",
    \\ "presets":{"hosts":["api.acme.dev","cdn.acme.dev"],"read":["api.acme.dev"],
    \\  "secrets":[{"template":"acme-key","env_var":"ACME_API_KEY","hosts":["api.acme.dev"],"places":["header:x-acme-key"]}]},
    \\ "rules":[
    \\  {"id":"hold-acme-delete","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"versioned_prefix":"delete_"}},"action":"hold","ask":"Allow a delete call?"},
    \\  {"id":"deny-acme-admin","when":{"host":"api.acme.dev","fact":"tool_declared","kind":{"equals":"admin"}},"action":"deny"},
    \\  {"id":"allow-acme-reads","when":{"host":"api.acme.dev","fact":"model_call"},"action":"allow"}],
    \\ "decoders":["acme.rvn"],
    \\ "panels":["acme-calls.json",{"id":"acme-summary","title":"Acme calls","where":"traffic"}],
    \\ "tools":[]}
;

/// `acme` with `from` written as `to`, once.
fn acmeWith(from: []const u8, to: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, acme, from) orelse return error.TestUnexpectedResult;
    return std.mem.concat(gpa, u8, &.{ acme[0..at], to, acme[at + from.len ..] });
}

/// Each refusal, with the exact message the app reads.
const refusals = [_]struct { from: []const u8, to: []const u8, message: []const u8 }{
    .{ .from = "\"tools\":[]}", .to = "\"tools\":[]", .message = "{\"error\":\"notJson\",\"field\":\"\"}" },
    .{ .from = "{\"v\":1,", .to = "{\"v\":1,\"v\":1,", .message = "{\"error\":\"duplicateKey\",\"field\":\"v\"}" },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"tools\":{\"a\":1,\"a\":2}", .message = "{\"error\":\"duplicateKey\",\"field\":\"tools.a\"}" },
    .{ .from = "\"where\":\"traffic\"", .to = "\"where\":{\"a.b[0]\\\\ c\":1,\"a.b[0]\\\\ c\":2}", .message = "{\"error\":\"duplicateKey\",\"field\":\"panels[1].where.a\\\\x2eb\\\\x5b0\\\\x5d\\\\x5c\\\\x20c\"}" },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"exec\":\"sh\"", .message = "{\"error\":\"unknownField\",\"field\":\"exec\"}" },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[],\"\\u00e9\":1", .message = "{\"error\":\"unknownField\",\"field\":\"\\\\xc3\\\\xa9\"}" },
    .{ .from = "{\"id\":\"acme-summary\",", .to = "{", .message = "{\"error\":\"missingField\",\"field\":\"panels[1].id\"}" },
    .{ .from = "\"action\":\"deny\"", .to = "\"action\":null", .message = "{\"error\":\"wrongType\",\"field\":\"rules[1].action\"}" },
    .{ .from = "\"v\":1", .to = "\"v\":2", .message = "{\"error\":\"badVersion\",\"field\":\"v\"}" },
    .{ .from = "\"v\":1", .to = "\"v\":1.0", .message = "{\"error\":\"badVersion\",\"field\":\"v\"}" },
    .{ .from = "\"kind\":\"declarative\"", .to = "\"kind\":\"computer\"", .message = "{\"error\":\"unsupportedKind\",\"field\":\"kind\"}" },
    .{ .from = "{\"id\":\"acme-summary\"", .to = "{\"id\":\"../x\"", .message = "{\"error\":\"badId\",\"field\":\"panels[1].id\"}" },
    .{ .from = "\"name\":\"Acme API\"", .to = "\"name\":\"Acme\\u2066API\"", .message = "{\"error\":\"badText\",\"field\":\"name\"}" },
    .{ .from = "\"cdn.acme.dev\"", .to = "\"printer.local\"", .message = "{\"error\":\"badHost\",\"field\":\"presets.hosts[1]\"}" },
    .{ .from = "\"read\":[\"api.acme.dev\"]", .to = "\"read\":[\"evil.acme.io\"]", .message = "{\"error\":\"hostNotListed\",\"field\":\"presets.read[0]\"}" },
    .{ .from = "\"read\":[\"api.acme.dev\"]", .to = "\"read\":[\"api.acme.dev\"],\"services\":[{\"id\":\"ollama\",\"name\":\"Ollama\",\"port\":80}]", .message = "{\"error\":\"badPort\",\"field\":\"presets.services[0].port\"}" },
    .{ .from = "\"rules\":[", .to = "\"rules\":[{\"id\":\"s\",\"when\":{\"service\":11434},\"action\":\"allow\"},", .message = "{\"error\":\"serviceNotListed\",\"field\":\"rules[0].when.service\"}" },
    .{ .from = "\"ACME_API_KEY\"", .to = "\"LD_PRELOAD\"", .message = "{\"error\":\"badEnvVar\",\"field\":\"presets.secrets[0].env_var\"}" },
    .{ .from = "\"header:x-acme-key\"", .to = "\"body\"", .message = "{\"error\":\"badPlace\",\"field\":\"presets.secrets[0].places[0]\"}" },
    .{ .from = "\"places\":[\"header:x-acme-key\"]", .to = "\"places\":[\"header:x-acme-key\"],\"known_prefix\":\"ac me\"", .message = "{\"error\":\"badPrefix\",\"field\":\"presets.secrets[0].known_prefix\"}" },
    .{ .from = "\"action\":\"deny\"", .to = "\"action\":\"pause\"", .message = "{\"error\":\"badAction\",\"field\":\"rules[1].action\"}" },
    .{ .from = ",\"ask\":\"Allow a delete call?\"", .to = "", .message = "{\"error\":\"badAsk\",\"field\":\"rules[0].ask\"}" },
    .{ .from = "{\"equals\":\"admin\"}", .to = "{\"equals\":\"ad min\"}", .message = "{\"error\":\"badRule\",\"field\":\"rules[1].when.kind.equals\"}" },
    .{ .from = "\"acme.rvn\"", .to = "\"../acme.rvn\"", .message = "{\"error\":\"badPath\",\"field\":\"decoders[0]\"}" },
    .{ .from = "\"panels\":[", .to = "\"panels\":[7,", .message = "{\"error\":\"badPanel\",\"field\":\"panels[0]\"}" },
    .{ .from = "\"tools\":[]", .to = "\"tools\":[\"read-record\"]", .message = "{\"error\":\"unknownTool\",\"field\":\"tools[0]\"}" },
    .{ .from = "\"where\":\"traffic\"", .to = "\"where\":[[[[[[[1e9999]]]]]]]", .message = "{\"error\":\"tooMany\",\"field\":\"panels[1]\"}" },
    .{ .from = "[\"acme.rvn\"]", .to = "[\"acme.rvn\",\"acme.rvn\"]", .message = "{\"error\":\"duplicateEntry\",\"field\":\"decoders[1]\"}" },
};

const too_large_message = "{\"error\":\"tooLarge\",\"field\":\"\"}";

test "ravine_extension_manifest_read answers every shipped manifest with no library started" {
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
    for (ravine.extensions.registry.shipped) |s| {
        const reply = try readManifest(s.bytes);
        defer reply.deinit();
        try testing.expectEqual(@as(i32, 0), reply.code);
        try checkManifestAnswer(s.bytes, reply.text);
    }
    const reply = try readManifest(acme);
    defer reply.deinit();
    try testing.expectEqual(@as(i32, 0), reply.code);
    try checkManifestAnswer(acme, reply.text);
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "a map beside a manifest is refused with its file, its line and why, with no library started" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const path = try std.fmt.allocPrint(gpa, "{s}/ext.json", .{buf[0..n]});
    defer gpa.free(path);
    const manifest_text = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"ext\",\"name\":\"Ext\",\"decoders\":[\"a.rvn\"]}";
    try expectOk(ravine.ravine_extension_files_check(str(path), str(manifest_text)));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.rvn", .data = "reading t\nroute ends \"/t\"\nframing json,\nrequest { on string a { } }\n" });
    {
        var st = ravine.ravine_extension_files_check(str(path), str(manifest_text));
        defer _ = ravine.ravine_buf_free(&st.message);
        try testing.expectEqual(@as(i32, @backingInt(api.ErrorCode.invalid_input)), st.code);
        try testing.expectEqualStrings("{\"error\":\"syntax\",\"field\":\"\",\"file\":\"a.rvn\",\"about\":\"a.rvn, line 3: expected how the body comes: json, events, messages, git_pktline, form_urlencoded or jwt_claim, but found \\\"request\\\".\"}", bufText(&st.message));
    }
    // No path, no file read; bytes that are no manifest are the engine's to refuse.
    try expectOk(ravine.ravine_extension_files_check(str(""), str(manifest_text)));
    try expectOk(ravine.ravine_extension_files_check(str(path), str("{")));

    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_extension_refusal_about(str(path), str(bad_host_manifest), str("badHost"), str("presets.hosts[0]"), &out));
    try testing.expect(std.mem.startsWith(u8, bufText(&out), "ext.json, line 2 (badHost at presets.hosts[0]): a host is "));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_extension_refusal_about(str(path), str(bad_host_manifest), str("badMoon"), str(""), &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

/// Holds an `about` the library gave to what a person can be shown: a whole sentence of visible
/// ASCII, and no word of the file's that would act on a terminal.
fn expectShown(about: []const u8) !void {
    for (about) |b| try testing.expect(b >= ' ' and b < 0x7f);
    try testing.expect(about.len > 0 and about.len < ravine.extensions.refusal.text_max and about[about.len - 1] == '.');
}

test "no manifest, map or panel a stranger wrote stops the program that asks the library why it is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.fmt.allocPrint(gpa, "{s}/ext.json", .{path_buf[0..n]});
    defer gpa.free(path);
    const beside = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"ext\",\"name\":\"Ext\",\"decoders\":[\"a.rvn\"],\"panels\":[\"p.json\"]}";
    const map = "reading t\nroute ends \"/t\"\nframing json\nrequest { on string a { } }\n";
    const panel = "{\"id\":\"p\",\"title\":\"P\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"Calls\",\"value\":{\"op\":\"count\"}}]}]}";
    // The one that ends in a list closed by `}`, past a name written twice.
    const planted_text = "{\"v\":1,\"v\":1,\"rules\":[1}}";
    var prng = std.Random.DefaultPrng.init(0xc4ef5);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const Told = struct { @"error": []const u8, field: []const u8, file: []const u8 = "", about: []const u8 = "" };
    var refused: [2]usize = @splat(0);
    for (0..2000) |i| {
        errdefer std.log.err("case {d}: {s}", .{ i, text.items });
        try ravine.extensions.mutate(random, gpa, if (i % 2 == 0) acme else beside, &text);
        if (i == 0) {
            text.clearRetainingCapacity();
            try text.appendSlice(gpa, planted_text);
        }
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        var read = ravine.ravine_extension_manifest_read(str(text.items), &out);
        defer _ = ravine.ravine_buf_free(&read.message);
        try expectOk(ravine.ravine_buf_free(&out));
        if (read.code != 0) {
            refused[0] += 1;
            const told = try std.json.parseFromSlice(Told, gpa, bufText(&read.message), .{});
            defer told.deinit();
            try expectOk(ravine.ravine_extension_refusal_about(str(path), str(text.items), str(told.value.@"error"), str(told.value.field), &out));
            try expectShown(bufText(&out));
            try expectOk(ravine.ravine_buf_free(&out));
        }

        // The manifest's own text, changed too, beside a map or a panel that is.
        const file: []const u8 = if (i % 4 < 2) "a.rvn" else "p.json";
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.rvn", .data = map });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "p.json", .data = panel });
        var st = ravine.ravine_extension_files_check(str(path), str(text.items));
        try expectOk(ravine.ravine_buf_free(&st.message));
        try ravine.extensions.mutate(random, gpa, if (i % 4 < 2) map else panel, &text);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = text.items });
        st = ravine.ravine_extension_files_check(str(path), str(beside));
        defer _ = ravine.ravine_buf_free(&st.message);
        if (st.code != 0) {
            refused[1] += 1;
            const told = try std.json.parseFromSlice(Told, gpa, bufText(&st.message), .{});
            defer told.deinit();
            try testing.expectEqualStrings(file, told.value.file);
            try expectShown(told.value.about);
        }
    }
    for (refused) |count| try testing.expect(count > 500);
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "planted: an answer that differs from its manifest in any part is caught" {
    const reply = try readManifest(acme);
    defer reply.deinit();
    try checkManifestAnswer(acme, reply.text);
    const faults = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "\"digest\":\"", .to = "\"digest\":\"0" },
        .{ .from = "\"cdn.acme.dev\"", .to = "\"cdn.acme.org\"" },
        .{ .from = "\"about\":null,", .to = "" },
        .{ .from = "\"known_prefix\":null", .to = "\"known_prefix\":\"\"" },
        .{ .from = "\"equals\":\"admin\"", .to = "\"versioned_prefix\":\"admin\"" },
        .{ .from = "\"ask\":null", .to = "\"ask\":\"\"" },
        .{ .from = "\"title\":\"Acme calls\"", .to = "\"title\":\"Acme calls\",\"where\":\"traffic\"" },
        .{ .from = "\"v\":1,\"kind\":\"declarative\"", .to = "\"kind\":\"declarative\",\"v\":1" },
    };
    planting = true;
    defer planting = false;
    for (faults) |f| {
        const at = std.mem.indexOf(u8, reply.text, f.from) orelse return error.TestUnexpectedResult;
        const planted = try std.mem.concat(gpa, u8, &.{ reply.text[0..at], f.to, reply.text[at + f.from.len ..] });
        defer gpa.free(planted);
        if (checkManifestAnswer(acme, planted)) |_| {
            std.debug.print("not caught: {s} written as {s}\n", .{ f.from, f.to });
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.TestUnexpectedResult => {},
            else => return err,
        }
    }
}

test "ravine_extension_manifest_read refuses each fault with the engine's reason at the engine's path" {
    for (refusals) |r| {
        const bad = try acmeWith(r.from, r.to);
        defer gpa.free(bad);
        try checkRefusal(bad, r.message);
    }
    const large = try gpa.alloc(u8, extension_manifest.limits.manifest_bytes + 1);
    defer gpa.free(large);
    @memset(large, ' ');
    try checkRefusal(large, too_large_message);
    // Every reason a manifest is refused for is answered by one case above, named as the app
    // names it.
    inline for (comptime @typeInfo(extension_manifest.Error).error_set.error_names.?) |e_name| {
        const e = .{ .name = e_name };
        const err = @field(extension_manifest.Error, e.name);
        if (comptime !std.mem.eql(u8, e.name, "OutOfMemory")) {
            const name = extension_manifest.reasonName(err);
            try testing.expect(std.ascii.isLower(name[0]) and std.mem.eql(u8, name[1..], e.name[1..]));
            var needle_buf: [64]u8 = undefined;
            const needle = try std.fmt.bufPrint(&needle_buf, "{{\"error\":\"{s}\",", .{name});
            const covered = std.mem.startsWith(u8, too_large_message, needle) or for (refusals) |r| {
                if (std.mem.startsWith(u8, r.message, needle)) break true;
            } else false;
            if (!covered) {
                std.debug.print("no case is refused for {s}\n", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "planted: a refusal for another reason, at another path, or no refusal at all is caught" {
    const bad = try acmeWith("\"cdn.acme.dev\"", "\"printer.local\"");
    defer gpa.free(bad);
    try checkRefusal(bad, "{\"error\":\"badHost\",\"field\":\"presets.hosts[1]\"}");
    planting = true;
    defer planting = false;
    for ([_]struct { bytes: []const u8, message: []const u8 }{
        .{ .bytes = bad, .message = "{\"error\":\"badHost\",\"field\":\"presets.hosts[0]\"}" },
        .{ .bytes = bad, .message = "{\"error\":\"BadHost\",\"field\":\"presets.hosts[1]\"}" },
        .{ .bytes = bad, .message = "{\"error\":\"badHost\",\"field\":\"presets.hosts[1]\"} " },
        .{ .bytes = acme, .message = "{\"error\":\"badHost\",\"field\":\"presets.hosts[1]\"}" },
    }) |planted| {
        try testing.expectError(error.TestUnexpectedResult, checkRefusal(planted.bytes, planted.message));
    }
}

test "ravine_extension_manifest_read refuses a NULL out and text that points nowhere, with a message to free" {
    var st = ravine.ravine_extension_manifest_read(str(acme), null);
    try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
    try testing.expectEqualStrings("out_json is NULL", bufText(&st.message));
    try expectOk(ravine.ravine_buf_free(&st.message));
    var out: ravine.RavineBuf = .{ .ptr = @constCast(acme.ptr), .len = 3 };
    st = ravine.ravine_extension_manifest_read(.{ .ptr = null, .len = 4 }, &out);
    try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
    try testing.expectEqualStrings("manifest_json", bufText(&st.message));
    // The out is cleared before anything is read, so a caller frees nothing it did not get.
    try testing.expectEqual(@as(?[*]u8, null), out.ptr);
    try expectOk(ravine.ravine_buf_free(&st.message));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "a manifest's buffers outlive a start and a stop of the library, which neither frees nor counts them" {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_extension_manifest_read(str(acme), &out));
    try begin();
    // Read while the library runs: still a loose buffer, not one of the library's.
    var during: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_extension_manifest_read(str(acme), &during));
    try testing.expectEqual(@as(usize, 0), ravine.liveBuffers());
    try testing.expectEqual(@as(usize, 2), ravine.looseBuffers());
    // A stop finds nothing left open.
    try end();
    try checkManifestAnswer(acme, bufText(&during));
    const copy = out;
    try expectOk(ravine.ravine_buf_free(&out));
    try testing.expectEqual(@as(?[*]u8, null), out.ptr);
    // Freed once: the same buffer again is no buffer of the library's, whether it runs or not.
    var again = copy;
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&again));
    try testing.expectEqual(copy.ptr, again.ptr);
    // A buffer the library never issued is refused the same, started or not.
    var never_bytes: [4]u8 = "none".*;
    var never: ravine.RavineBuf = .{ .ptr = &never_bytes, .len = never_bytes.len };
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&never));
    try begin();
    var freed_while_running = copy;
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&freed_while_running));
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&never));
    try end();
    // A wrong length leaves the buffer to the free that names it right.
    var wrong = during;
    wrong.len += 1;
    try expectCode(@backingInt(ravine.Code.invalid_buffer), ravine.ravine_buf_free(&wrong));
    try expectOk(ravine.ravine_buf_free(&during));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

/// Fails unless every loose buffer was freed.
fn expectNoLooseBuffers() !void {
    const left = ravine.looseBuffers();
    if (left != 0) {
        note("{d} buffers of ravine_extension_manifest_read left\n", .{left});
        return error.TestUnexpectedResult;
    }
}

test "every allocation of ravine_extension_manifest_read failed in turn answers out_of_memory and frees every byte" {
    const bad = try acmeWith("\"cdn.acme.dev\"", "\"printer.local\"");
    defer gpa.free(bad);
    const cases = [_]struct { bytes: []const u8, code: i32 }{
        .{ .bytes = acme, .code = 0 },
        .{ .bytes = bad, .code = invalid_input },
    };
    defer ravine.useAllocator(null);
    for (cases) |case| {
        const plain = try readManifest(case.bytes);
        defer plain.deinit();
        // Each alone, then with every one after it.
        for ([_]bool{ false, true }) |on| for (0..10_000) |fail_at| {
            var failing: support.Failing = .{ .child = gpa, .on = on, .fail_at = fail_at };
            ravine.useAllocator(failing.allocator());
            const reply = try readManifest(case.bytes);
            ravine.useAllocator(null);
            defer reply.deinit();
            try expectNoLooseBuffers();
            if (failing.failed) {
                try testing.expectEqual(@as(i32, @backingInt(ravine.Code.out_of_memory)), reply.code);
                continue;
            }
            // Once no allocation fails, the answer is the one memory never ran out for.
            try testing.expectEqual(case.code, reply.code);
            try testing.expectEqualStrings(plain.text, reply.text);
            break;
        } else return error.TestUnexpectedResult;
    }
}

test "planted: a buffer of ravine_extension_manifest_read left unfreed is caught" {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_extension_manifest_read(str(acme), &out));
    planting = true;
    try testing.expectError(error.TestUnexpectedResult, expectNoLooseBuffers());
    planting = false;
    try expectOk(ravine.ravine_buf_free(&out));
    try expectNoLooseBuffers();
}

test "ravine_ssh_include_state reports local and remote include states and safety refusals without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var td = try support.TmpDir.make("c-ssh-inc");
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    try sys.mkdirPrivate(data);
    var real_buf: [sys.path_max]u8 = undefined;
    const real_data = try sys.realpath(data, &real_buf);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/ssh_config", .{td.path()});

    // Absent file.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_state(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"local\":\"absent\",\"remote\":\"absent\",\"error\":null");
    }

    // Both includes installed at the top of the file.
    var both_buf: [1024]u8 = undefined;
    const both = try std.fmt.bufPrint(&both_buf, "Include \"{s}/ssh/config\"\nInclude \"{s}/ssh/remote.conf\"\nHost prod\n", .{ real_data, real_data });
    try sys.writeFileAtomic(td.path(), "ssh_config", both);
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_state(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"local\":\"first\",\"remote\":\"first\",\"error\":null");
    }

    // Remote include misplaced inside a Host block.
    const misplaced = try std.fmt.bufPrint(&both_buf, "Include \"{s}/ssh/config\"\nHost prod\n  Include \"{s}/ssh/remote.conf\"\n", .{ real_data, real_data });
    try sys.writeFileAtomic(td.path(), "ssh_config", misplaced);
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_state(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"local\":\"first\",\"remote\":\"misplaced\",\"error\":null");
    }

    // Writable by others is reported under error without failing the call.
    try sys.chmod(cfg, 0o666);
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_state(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"local\":\"absent\",\"remote\":\"absent\",\"error\":\"writable_by_others\"");
    }

    // NULL out and empty data_dir are refused with invalid_argument.
    {
        var st = ravine.ravine_ssh_include_state(str(data), str(cfg), null);
        try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
        try expectOk(ravine.ravine_buf_free(&st.message));
    }
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        var st = ravine.ravine_ssh_include_state(str(""), str(cfg), &out);
        try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
        try expectOk(ravine.ravine_buf_free(&st.message));
    }
    try expectNoLooseBuffers();
}

/// Asks for the change `what` of the host whose entry is `entry`, and fails unless the answer names `want`.
fn expectHostsChange(data: []const u8, what: []const u8, entry: []const u8, want: ?[]const u8) !void {
    errdefer note("{s} {s}\n", .{ what, entry });
    var change_buf: [512]u8 = undefined;
    const change = try std.fmt.bufPrint(&change_buf, "{{\"change\":\"{s}\",\"host\":{{{s}}}}}", .{ what, entry });
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_hosts_change(str(data), str(change), &out));
    defer _ = ravine.ravine_buf_free(&out);
    var want_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        if (want) |tag| try std.fmt.bufPrint(&want_buf, "{{\"v\":10,\"error\":\"{s}\"}}", .{tag}) else "{\"v\":10,\"error\":null}",
        bufText(&out),
    );
}

/// Fails unless the list of `data` reads as `want`, all after the answer's `"v"`.
fn expectHosts(data: []const u8, want: []const u8) !void {
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_hosts_read(str(data), &out));
    defer _ = ravine.ravine_buf_free(&out);
    try testing.expect(std.mem.startsWith(u8, bufText(&out), "{\"v\":10,"));
    try testing.expectEqualStrings(want, bufText(&out)["{\"v\":10,".len..]);
}

test "ravine_hosts_change writes the list ravine_hosts_read gives, without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-hosts");
    defer tmp.remove();
    const data = tmp.path();
    const devbox = "\"name\":\"devbox\",\"ssh_target\":\"me@devbox\"";
    const empty = "\"whole\":true,\"hosts\":[],\"error\":null}";
    try expectHosts(data, empty);

    // A check answers as an add does and writes nothing, not even the lock's file.
    try expectHostsChange(data, "check", devbox, null);
    {
        const left = try sys.listDir(gpa, data);
        defer sys.freeNames(gpa, left);
        try testing.expectEqual(@as(usize, 0), left.len);
    }
    // A word of what the host is that does not read is not kept.
    try expectHostsChange(data, "add", devbox ++ ",\"added_at_ns\":5,\"arch\":\"x86;64\",\"os\":\"linux\"", null);
    try expectHosts(data, "\"whole\":true,\"hosts\":[{" ++ devbox ++ ",\"remote_data_dir\":null,\"remote_ravine_path\":null,\"added_at_ns\":5,\"last_seen_ns\":null,\"arch\":null,\"os\":\"linux\"}],\"error\":null}");

    // What an update learned: a field left out stays, and the empty data directory is the default one.
    try expectHostsChange(data, "seen", devbox ++ ",\"last_seen_ns\":9,\"arch\":\"arm64\"", null);
    try expectHostsChange(data, "update_path", devbox ++ ",\"remote_data_dir\":\"/srv/ravine\"", null);
    try expectHostsChange(data, "update_path", devbox ++ ",\"remote_ravine_path\":\"/opt/ravine\"", null);
    const seen = ",\"remote_ravine_path\":\"/opt/ravine\",\"added_at_ns\":5,\"last_seen_ns\":9,\"arch\":\"arm64\",\"os\":\"linux\"}],\"error\":null}";
    try expectHosts(data, "\"whole\":true,\"hosts\":[{" ++ devbox ++ ",\"remote_data_dir\":\"/srv/ravine\"" ++ seen);
    try expectHostsChange(data, "update_path", devbox ++ ",\"remote_data_dir\":\"\"", null);
    try expectHosts(data, "\"whole\":true,\"hosts\":[{" ++ devbox ++ ",\"remote_data_dir\":null" ++ seen);

    // Refused, and nothing is written: another host has the name, or a path is none.
    const other = "\"name\":\"devbox\",\"ssh_target\":\"me@other\"";
    try expectHostsChange(data, "seen", other ++ ",\"last_seen_ns\":10", "unknown");
    try expectHostsChange(data, "update_path", other ++ ",\"remote_ravine_path\":\"/r\"", "unknown");
    try expectHostsChange(data, "update_path", devbox ++ ",\"remote_ravine_path\":\"r\"", "invalid_remote_ravine_path");
    try expectHostsChange(data, "update_path", devbox ++ ",\"remote_data_dir\":\"/a b\"", "invalid_remote_data_dir");
    try expectHostsChange(data, "remove", "\"name\":\"mini\",\"ssh_target\":\"\"", "unknown");
    try expectHosts(data, "\"whole\":true,\"hosts\":[{" ++ devbox ++ ",\"remote_data_dir\":null" ++ seen);

    try expectHostsChange(data, "remove", "\"name\":\"devbox\",\"ssh_target\":\"\"", null);
    try expectHosts(data, empty);
}

test "ravine_hosts_change refuses the servers ravine refuses, by name, on a check and on an add" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-hosts-refused");
    defer tmp.remove();
    const data = tmp.path();
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{data});
    try sys.mkdirPrivate(ssh_dir);
    try sys.writeFileAtomic(ssh_dir, "config", "Host web\n");
    try sys.writeFileAtomic(ssh_dir, "remote.conf", "Host api.devbox\n");
    // Registered before its name was refused: it stays, and is changed as any other.
    try sys.writeFileAtomic(data, io.hosts.file_name, "{\"v\":1,\"hosts\":[{\"name\":\"dev\",\"ssh_target\":\"h\",\"added_at_ns\":1}]}");
    try expectHostsChange(data, "seen", "\"name\":\"dev\",\"ssh_target\":\"h\",\"last_seen_ns\":2", null);

    const cases = [_][2][]const u8{
        .{ "\"name\":\"local\",\"ssh_target\":\"h\"", "reserved_name" },
        .{ "\"name\":\"localhost\",\"ssh_target\":\"h\"", "reserved_name" },
        .{ "\"name\":\"Dev box\",\"ssh_target\":\"h\"", "invalid_name" },
        .{ "\"name\":\"box\",\"ssh_target\":\"-oProxyCommand=x\"", "invalid_ssh_target" },
        .{ "\"name\":\"box\",\"ssh_target\":\"h\",\"remote_data_dir\":\"\"", "invalid_remote_data_dir" },
        .{ "\"name\":\"box\",\"ssh_target\":\"h\",\"remote_ravine_path\":\"/a;id\"", "invalid_remote_ravine_path" },
        .{ "\"name\":\"dev\",\"ssh_target\":\"h\"", "duplicate" },
        .{ "\"name\":\"io\",\"ssh_target\":\"h\"", "domain_ending" },
        .{ "\"name\":\"box\",\"ssh_target\":\"me@WEB\"", "computer_here" },
        .{ "\"name\":\"box\",\"ssh_target\":\"me@API.DEVBOX\"", "computer_remote" },
    };
    for ([_][]const u8{ "check", "add" }) |what| {
        for (cases) |case| try expectHostsChange(data, what, case[0], case[1]);
    }
    var name_buf: [64]u8 = undefined;
    for (1..io.hosts.hosts_max) |i| {
        try expectHostsChange(data, "add", try std.fmt.bufPrint(&name_buf, "\"name\":\"h{d}\",\"ssh_target\":\"h\"", .{i}), null);
    }
    for ([_][]const u8{ "check", "add" }) |what| try expectHostsChange(data, what, "\"name\":\"last\",\"ssh_target\":\"h\"", "full");
}

test "a hosts.json with a server not taken is read without it and never written, and one that is no list is damaged" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-hosts-damaged");
    defer tmp.remove();
    const data = tmp.path();
    const devbox = "\"name\":\"devbox\",\"ssh_target\":\"me@devbox\"";
    const change = devbox ++ ",\"last_seen_ns\":2,\"remote_ravine_path\":\"/r\"";
    const files = [_][3][]const u8{
        .{
            "{\"v\":1,\"hosts\":[{" ++ devbox ++ "},{\"name\":\"My Box\",\"ssh_target\":\"h\"}]}",
            "\"whole\":false,\"hosts\":[{" ++ devbox ++ ",\"remote_data_dir\":null,\"remote_ravine_path\":null,\"added_at_ns\":0,\"last_seen_ns\":null,\"arch\":null,\"os\":null}],\"error\":null}",
            "not_whole",
        },
        .{ "not json", "\"whole\":false,\"hosts\":[],\"error\":\"damaged\"}", "damaged" },
        .{ "{\"v\":2,\"hosts\":[]}", "\"whole\":false,\"hosts\":[],\"error\":\"damaged\"}", "damaged" },
    };
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/{s}", .{ data, io.hosts.file_name });
    for (files) |file| {
        try sys.writeFileAtomic(data, io.hosts.file_name, file[0]);
        try expectHosts(data, file[1]);
        for ([_][]const u8{ "check", "add", "remove", "seen", "update_path" }) |what| try expectHostsChange(data, what, change, file[2]);
        const kept = try sys.readFileAlloc(gpa, path, 4096);
        defer gpa.free(kept);
        try testing.expectEqualStrings(file[0], kept);
    }
    // A directory in the file's place cannot be read, and one that is not there takes no lock.
    try sys.unlink(path);
    try sys.mkdirPrivate(path);
    try expectHosts(data, "\"whole\":false,\"hosts\":[],\"error\":\"read_failed\"}");
    try expectHostsChange("/nonexistent/ravine/data", "add", devbox, "write_failed");
}

test "ravine_hosts_read and ravine_hosts_change refuse NULL and what is no change, with a message to free" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-hosts-args");
    defer tmp.remove();
    const data = str(tmp.path());
    const invalid = @backingInt(ravine.Code.invalid_argument);
    const nowhere: ravine.RavineStr = .{ .ptr = null, .len = 4 };
    const add = str("{\"change\":\"add\",\"host\":{\"name\":\"devbox\",\"ssh_target\":\"h\"}}");
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectCode(invalid, ravine.ravine_hosts_read(data, null));
    try expectCode(invalid, ravine.ravine_hosts_change(data, add, null));
    for ([_]ravine.RavineStr{ nowhere, no_str }) |bad| {
        try expectCode(invalid, ravine.ravine_hosts_read(bad, &out));
        try expectCode(invalid, ravine.ravine_hosts_change(bad, add, &out));
    }
    try expectCode(invalid, ravine.ravine_hosts_change(data, nowhere, &out));
    for ([_][]const u8{
        "",
        "[]",
        "{\"change\":\"add\"}",
        "{\"change\":\"add\",\"host\":[]}",
        "{\"change\":\"add\",\"host\":{\"name\":\"devbox\"}}",
        "{\"change\":\"rename\",\"host\":{\"name\":\"devbox\",\"ssh_target\":\"h\"}}",
        "{\"host\":{\"name\":\"devbox\",\"ssh_target\":\"h\"}}",
        // Seen, and not when.
        "{\"change\":\"seen\",\"host\":{\"name\":\"devbox\",\"ssh_target\":\"h\"}}",
    }) |bad| try expectCode(invalid, ravine.ravine_hosts_change(data, str(bad), &out));
    // None of them touched the directory: not even the lock's file is there.
    const left = try sys.listDir(gpa, tmp.path());
    defer sys.freeNames(gpa, left);
    try testing.expectEqual(@as(usize, 0), left.len);
    try testing.expectEqual(@as(?[*]u8, null), out.ptr);
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "ravine_hosts_infer_name offers a name ravine_hosts_change takes, or none" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-hosts-name");
    defer tmp.remove();
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    for ([_][2][]const u8{ .{ "me@devbox.ts.net", "devbox" }, .{ "me@dev.example.com", "dev-box" }, .{ "me@10.0.0.7", "" } }) |case| {
        try expectOk(ravine.ravine_hosts_infer_name(str(case[0]), &out));
        try testing.expectEqualStrings(case[1], bufText(&out));
        try expectOk(ravine.ravine_buf_free(&out));
        if (case[1].len == 0) continue;
        var entry_buf: [128]u8 = undefined;
        try expectHostsChange(tmp.path(), "check", try std.fmt.bufPrint(&entry_buf, "\"name\":\"{s}\",\"ssh_target\":\"{s}\"", .{ case[1], case[0] }), null);
    }
    const invalid = @backingInt(ravine.Code.invalid_argument);
    try expectCode(invalid, ravine.ravine_hosts_infer_name(str("devbox"), null));
    try expectCode(invalid, ravine.ravine_hosts_infer_name(.{ .ptr = null, .len = 4 }, &out));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "what a host reads of a record's lines and asks of a receipt is answered without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    const after: ravine.RavineOptU64 = .{ .present = true, .value = 4 };
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_record_read(str("\n{\n" ++ checkpoint_line ++ "\n"), after, &out));
    try testing.expectEqualStrings(
        \\{"unreadable":"RecordLine: invalid JSON","after":4,"ordinal":0,"text":"{","text_more":0,"spoken":"{","spoken_more":0}
        \\{"seq":5,"time_ns":1795860000000000000,"shown":"fact","query":"control","tells":true}
        \\
    , bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_record_read(str(""), after, &out));
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectOk(ravine.ravine_buf_free(&out));

    try expectOk(ravine.ravine_line_places(str("{\"lines\":[" ++ checkpoint_line ++ "],\"places\":[]}"), &out));
    try testing.expectEqualStrings("{\"v\":10,\"at\":{\"checkpoint\":3,\"seq\":5},\"since\":null,\"gaps\":[],\"other_counts\":[]}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_receipt_cut(str(cut_request), &out));
    try testing.expectEqualStrings("{\"v\":10,\"outcome\":\"cut\",\"computer\":null,\"segments\":[{\"computer\":1,\"after\":0,\"through\":5,\"kept\":null}]}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_receipt_cut(str("{\"computer\":2,\"from\":1,\"to\":3,\"records\":[]}"), &out));
    try testing.expectEqualStrings("{\"v\":10,\"outcome\":\"needs_record\",\"computer\":2,\"segments\":[]}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    const invalid = @backingInt(ravine.Code.invalid_argument);
    const nowhere: ravine.RavineStr = .{ .ptr = null, .len = 4 };
    try expectCode(invalid, ravine.ravine_record_read(str(""), after, null));
    try expectCode(invalid, ravine.ravine_record_read(nowhere, after, &out));
    for ([_]*const fn (ravine.RavineStr, ?*ravine.RavineBuf) callconv(.c) ravine.RavineStatus{ ravine.ravine_line_places, ravine.ravine_receipt_cut, ravine.ravine_preview_check }) |ask| {
        try expectCode(invalid, ask(str("{}"), null));
        for ([_]ravine.RavineStr{ nowhere, str(""), str("[]"), str("{\"lines\":[1],\"places\":[]}") }) |bad| try expectCode(invalid, ask(bad, &out));
    }
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "a window finds its engine, starts it, and sees its lock and its image's status, without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-launch");
    defer tmp.remove();
    const data = tmp.path();
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_launcher_resolve(str(launch_config), &out));
    try testing.expectEqualStrings(
        "{\"v\":10,\"plan\":{\"executable\":\"/bin/sh\",\"arguments\":[\"--data\",\"/d\",\"--managed-by-app\",\"--keychain-in-memory\"],\"uses_helper\":false,\"log_path\":null}}",
        bufText(&out),
    );
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_launcher_resolve(str("{\"data_dir\":\"/d\",\"environment\":{},\"keychain_in_memory\":false}"), &out));
    try testing.expectEqualStrings("{\"v\":10,\"plan\":null}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    var log_buf: sys.PathBuf = undefined;
    const log = try sys.pathZ(&log_buf, "{s}/logs/engine.log", .{data});
    var pid: i32 = 0;
    try expectOk(ravine.ravine_launcher_spawn(str("{\"executable\":\"/bin/sh\",\"arguments\":[\"-c\",\"echo $HOME >&2; exit 3\"]}"), str(log), str("{\"HOME\":\"/h\"}"), &pid));
    try testing.expectEqual(io.proc.Ended{ .exited = 3 }, io.proc.wait(pid));
    const said = try sys.readFileAlloc(gpa, log, 64);
    defer gpa.free(said);
    try testing.expectEqualStrings("/h\n", said);
    try expectCode(@backingInt(api.ErrorCode.engine_unreachable), ravine.ravine_launcher_spawn(str("{\"executable\":\"/nonexistent/engine\",\"arguments\":[]}"), no_str, str("{}"), &pid));
    try testing.expectEqual(0, pid);

    var free = false;
    try expectOk(ravine.ravine_launcher_lock_free(str(data), &free));
    try testing.expect(free);
    const held = try sys.openDir(data);
    defer sys.close(held);
    try sys.lockExclusive(held);
    try expectOk(ravine.ravine_launcher_lock_free(str(data), &free));
    try testing.expect(!free);

    var base_buf: sys.PathBuf = undefined;
    const base = try sys.pathZ(&base_buf, "{s}/base", .{data});
    try sys.mkdirPrivate(base);
    const status = "{\"state\":\"offline\",\"downloaded_bytes\":0,\"total_bytes\":9,\"image\":\"Ubuntu\",\"message\":\"No internet connection.\"}";
    try sys.writeFileAtomic(base, "status.json", status);
    try expectOk(ravine.ravine_base_image_status(str(data), .{ .present = true, .value = 1 }, &out));
    try testing.expectEqualStrings("{\"v\":10,\"status\":" ++ status ++ "}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));
    try expectOk(ravine.ravine_base_image_status(str(data), .{ .present = true, .value = std.math.maxInt(i64) }, &out));
    try testing.expectEqualStrings("{\"v\":10,\"status\":null}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    const invalid = @backingInt(ravine.Code.invalid_argument);
    const nowhere: ravine.RavineStr = .{ .ptr = null, .len = 4 };
    try expectCode(invalid, ravine.ravine_launcher_resolve(str(launch_config), null));
    for ([_]ravine.RavineStr{ nowhere, str("{}") }) |bad| {
        try expectCode(invalid, ravine.ravine_launcher_resolve(bad, &out));
        try expectCode(invalid, ravine.ravine_launcher_spawn(bad, no_str, str("{}"), &pid));
    }
    for ([_]ravine.RavineStr{ nowhere, str("/l\x00/engine.log") }) |bad| {
        try expectCode(invalid, ravine.ravine_launcher_spawn(str("{\"executable\":\"/bin/sh\",\"arguments\":[]}"), bad, str("{}"), &pid));
    }
    try expectCode(invalid, ravine.ravine_launcher_spawn(str("{\"executable\":\"/bin/sh\",\"arguments\":[]}"), no_str, nowhere, &pid));
    try expectCode(invalid, ravine.ravine_launcher_spawn(str("{\"executable\":\"/bin/sh\",\"arguments\":[]}"), no_str, str("{}"), null));
    try expectCode(invalid, ravine.ravine_launcher_lock_free(str(data), null));
    try expectCode(invalid, ravine.ravine_base_image_status(str(data), .{ .present = false, .value = 0 }, null));
    for ([_]ravine.RavineStr{ nowhere, no_str, str("/nonexistent\x00/data") }) |bad| {
        try expectCode(invalid, ravine.ravine_launcher_lock_free(bad, &free));
        try expectCode(invalid, ravine.ravine_base_image_status(bad, .{ .present = false, .value = 0 }, &out));
    }
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "ravine_recipes_list gives each recipe as registered and names those of an earlier Ravine, without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-recipes");
    defer tmp.remove();
    const data = str(tmp.path());
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try support.registerRecipe(tmp.path(), "dev", support.recipe_lock);
    try support.registerRecipe(tmp.path(), "old", "{\"lock_version\":1}");
    try expectOk(ravine.ravine_recipes_list(data, &out));
    try testing.expectEqualStrings(
        "{\"v\":10,\"recipes\":[{\"name\":\"dev\",\"system\":\"ubuntu-26.04\",\"packages\":[{\"name\":\"git\",\"version\":\"2.49.0\"}],\"allowed_hosts\":[\"github.com\"],\"required_secrets\":[\"GITHUB_TOKEN\"]}],\"earlier_ravine\":[\"old\"],\"error\":null}",
        bufText(&out),
    );
    try expectOk(ravine.ravine_buf_free(&out));

    // A file where the recipes are to be is no folder of them.
    var other = try support.TmpDir.make("c-recipes-unread");
    defer other.remove();
    try sys.writeFileAtomic(other.path(), "recipes", "");
    try expectOk(ravine.ravine_recipes_list(str(other.path()), &out));
    try testing.expectEqualStrings("{\"v\":10,\"recipes\":[],\"earlier_ravine\":[],\"error\":\"read_failed\"}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    const invalid = @backingInt(ravine.Code.invalid_argument);
    try expectCode(invalid, ravine.ravine_recipes_list(data, null));
    for ([_]ravine.RavineStr{ .{ .ptr = null, .len = 4 }, no_str, str("/tmp\x00/recipes") }) |bad| try expectCode(invalid, ravine.ravine_recipes_list(bad, &out));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

/// A window that names its engine itself.
const launch_config = "{\"data_dir\":\"/d\",\"executable_dir\":null,\"environment\":{\"RAVINE_ENGINE_BIN\":\"/bin/sh\"},\"keychain_in_memory\":true,\"log_path\":\"/d/engine.log\"}";

/// The line of a checkpoint, as the recorder writes it, and what a host asks of a record that is it alone.
const checkpoint_line = "{\"v\":1,\"seq\":5,\"prev\":\"" ++ @as([64]u8, @splat('0')) ++ "\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\"," ++
    "\"source\":{\"engine_event\":9},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":3,\"parent\":null,\"taken\":true}";
const cut_request = "{\"computer\":1,\"from\":null,\"to\":3,\"records\":[{\"computer\":1,\"origin\":{\"set_up\":{}},\"lines\":[" ++ checkpoint_line ++
    "],\"places\":[],\"held_from\":0,\"first\":5,\"let_go\":null,\"unreadable\":[]}]}";

/// Asks for the preview of computer 7 to load its one open forward.
const preview_request = "{\"history\":\"0000000000000000000000000000abcd\",\"computer\":7,\"url\":\"http://3000.c7.localhost:49152/\",\"addresses\":[{\"guest_port\":3000,\"host_port\":49152}]}";

/// Puts a record of two lines, the last the one of checkpoint 3, in the feed of computer 1.
fn putRecord(_: void, p: *ravine.appcore.presenter.Presenter) anyerror!void {
    p.mu.lock();
    defer p.mu.unlock();
    const f = try p.feedFor(0, 1);
    var reading: ravine.appcore.feed.Reading = .after(f, 0);
    defer reading.deinit(p.gpa);
    try reading.take(p.gpa, comptime tool: {
        @setEvalBranchQuota(10_000);
        const source = "\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"tool_call\",\"tool\":\"bash\"}\n";
        break :tool "{\"v\":1,\"seq\":4," ++ checkpoint_line[std.mem.indexOf(u8, checkpoint_line, "\"prev\"").?..std.mem.indexOf(u8, checkpoint_line, "\"source\"").?] ++ source;
    });
    try reading.take(p.gpa, checkpoint_line ++ "\n");
    try f.settle(p.gpa, &reading);
}

/// Opens a presenter through the functions `lib` gives, and reads all it draws of a record.
fn presentedOver(comptime of: anytype) !void {
    const config = "{\"hosts\":[{}]}";
    var p: ravine.RavinePresenter = 0;
    try testing.expectEqual(0, of("ravine_presenter_open")(config, config.len, &p));
    try ravine.withPresenter(p, {}, putRecord);
    const at = io.json.parseRfc3339("2026-11-28T10:00:00.000000000Z").?;

    var meta: ravine.RavineFeedMeta = undefined;
    try testing.expectEqual(0, of("ravine_presenter_feed_meta")(p, 0, 1, &meta));
    try testing.expectEqual(5, meta.last_seq);
    try testing.expectEqual(2, meta.lines);
    try testing.expectEqual(at, meta.first_ns);

    var columns: [2]ravine.RavineGrainCol = undefined;
    var len: usize = 0;
    for ([_]u64{ 0, 3 }) |to| {
        try testing.expectEqual(0, of("ravine_presenter_grain_project")(p, &.{ .computer = 1, .t0_ns = at, .t1_ns = at, .from_checkpoint = 0, .to_checkpoint = to, .host = 0, .keeps_later = false }, &columns, 2, &len));
        try testing.expectEqual(2, len);
        try testing.expectEqual([5]u64{ 0, 1, 0, 0, 0 }, columns[0].counts);
        try testing.expectEqual(@as(u8, h.RAVINE_GRAIN_CONTROL), columns[0].flags);
    }

    var counts: ravine.RavineStratumCounts = undefined;
    var particles: [h.RAVINE_APERTURE_SLOTS]ravine.RavineApertureParticle = undefined;
    try testing.expectEqual(0, of("ravine_presenter_stratum_counts")(p, 0, 1, at, &counts, &particles, particles.len, &len));
    try testing.expectEqual(1, len);
    try testing.expectEqual(1, counts.of_kind[h.RAVINE_LINE_TOOL]);
    try testing.expectEqualStrings("Tool \u{b7} bash", particles[0].summary[0..particles[0].summary_len]);

    var slots: [2]ravine.RavineReceiptSlot = undefined;
    try testing.expectEqual(0, of("ravine_presenter_receipt_aperture")(p, 0, 1, 0, 3, &counts, &slots, slots.len, &len));
    // There are more than there is room for.
    try testing.expectEqual(h.RAVINE_APERTURE_SLOTS, len);
    try testing.expectEqual(@as(u32, h.RAVINE_LINE_TOOL), slots[1].kind);

    try testing.expectEqual(0, of("ravine_presenter_show")(p, "{\"computer\":1}", 14));
    try testing.expect(try io.socket.pollReadable(of("ravine_presenter_wake_fd")(p), 0));
    var versions: ravine.RavineVersions = undefined;
    try testing.expectEqual(0, of("ravine_presenter_poll_versions")(p, &versions));
    try testing.expectEqual(1, versions.record);
    try testing.expect(!try io.socket.pollReadable(of("ravine_presenter_wake_fd")(p), 0));
    var id: u64 = 7;
    const again = "{\"do\":{\"kind\":\"reconnect\"}}";
    try testing.expectEqual(@backingInt(api.ErrorCode.engine_unreachable), of("ravine_presenter_act")(p, again, again.len, null, 0, &id));
    try testing.expectEqual(0, id);
    var line: [1024]u8 = undefined;
    const inspected = "{\"kind\":\"record_inspector\",\"data\":{\"computer\":1,\"seq\":5}}";
    try testing.expectEqual(0, of("ravine_presenter_read")(p, inspected, inspected.len, &line, line.len, &len));
    try expectHolds(line[0..len], "computer_checkpoint");
    try testing.expectEqual(0, of("ravine_presenter_close")(p, h.RAVINE_QUIT_DETACH, 0));
    try testing.expectEqual(@backingInt(ravine.Code.invalid_handle), of("ravine_presenter_close")(p, h.RAVINE_QUIT_DETACH, 0));
}

/// The exported function `name`, not noted as called.
fn calledDirectly(comptime name: []const u8) *const @TypeOf(@field(ravine, name)) {
    return &@field(ravine, name);
}

test "a presenter draws a record into the caller's memory, without a started library, and refuses what it does not know" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    try presentedOver(calledDirectly);

    const kinds = [_]c_int{ h.RAVINE_LINE_MODEL, h.RAVINE_LINE_TOOL, h.RAVINE_LINE_FILE, h.RAVINE_LINE_HOST, h.RAVINE_LINE_DENIED, h.RAVINE_LINE_REPORT, h.RAVINE_LINE_GAP, h.RAVINE_LINE_UNREADABLE };
    for (kinds, std.enums.values(ravine.appcore.grain.Kind)[0..kinds.len]) |of_header, kind| try testing.expectEqual(@as(c_int, @backingInt(kind)), of_header);
    try testing.expectEqual(ravine.appcore.stratum.slots_max, h.RAVINE_APERTURE_SLOTS);
    // Another language lays out the same fields with none between them (Blood's `@repr(C, nopad)`).
    inline for (.{ .{ ravine.RavineVersions, 128 }, .{ ravine.RavineGrainReq, 48 }, .{ ravine.RavineGrainCol, 48 }, .{ ravine.RavineStratumCounts, 64 }, .{ ravine.RavineApertureParticle, 224 }, .{ ravine.RavineReceiptSlot, 16 }, .{ ravine.RavineFeedMeta, 64 } }) |size| comptime {
        var fields: usize = 0;
        for (@typeInfo(size[0]).@"struct".field_types) |F| fields += @sizeOf(F);
        if (fields != @sizeOf(size[0])) @compileError(@typeName(size[0]) ++ " has bytes that are of no field");
        if (@sizeOf(size[0]) != size[1]) @compileError(@typeName(size[0]) ++ " has another size than the header says");
    };

    const invalid = @backingInt(ravine.Code.invalid_argument);
    const none = @backingInt(ravine.Code.invalid_handle);
    const unknown = @backingInt(api.ErrorCode.unknown_computer);
    var p: ravine.RavinePresenter = 7;
    try testing.expectEqual(invalid, ravine.ravine_presenter_open("{}", 2, null));
    try testing.expectEqual(invalid, ravine.ravine_presenter_open(null, 2, &p));
    try testing.expectEqual(0, p);
    try testing.expectEqual(invalid, ravine.ravine_presenter_open("{}", 2, &p));
    const config = "{\"hosts\":[{}]}";
    try testing.expectEqual(0, ravine.ravine_presenter_open(config, config.len, &p));
    defer _ = ravine.ravine_presenter_close(p, h.RAVINE_QUIT_DETACH, 0);
    var len: usize = 9;
    var meta: ravine.RavineFeedMeta = undefined;
    var counts: ravine.RavineStratumCounts = undefined;
    const asked: ravine.RavineGrainReq = .{ .computer = 1, .t0_ns = 0, .t1_ns = 1, .from_checkpoint = 0, .to_checkpoint = 0, .host = 0, .keeps_later = false };
    for ([_]struct { u64, i32 }{ .{ p, unknown }, .{ p + 1, none }, .{ 0, none } }) |case| {
        try testing.expectEqual(case[1], ravine.ravine_presenter_feed_meta(case[0], 0, 1, &meta));
        try testing.expectEqual(case[1], ravine.ravine_presenter_stratum_counts(case[0], 0, 1, 0, &counts, null, 0, &len));
        try testing.expectEqual(case[1], ravine.ravine_presenter_receipt_aperture(case[0], 0, 1, 0, 1, &counts, null, 0, &len));
        try testing.expectEqual(case[1], ravine.ravine_presenter_grain_project(case[0], &asked, null, 0, &len));
        try testing.expectEqual(0, len);
    }
    try testing.expectEqual(unknown, ravine.ravine_presenter_feed_meta(p, 1, 1, &meta));
    try ravine.withPresenter(p, {}, putRecord);
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_receipt), ravine.ravine_presenter_receipt_aperture(p, 0, 1, 0, 9, &counts, null, 0, &len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_feed_meta(p, 0, 1, null));
    try testing.expectEqual(invalid, ravine.ravine_presenter_stratum_counts(p, 0, 1, 0, null, null, 0, &len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_receipt_aperture(p, 0, 1, 0, 3, &counts, null, 0, null));
    try testing.expectEqual(invalid, ravine.ravine_presenter_grain_project(p, null, null, 0, &len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_grain_project(p, &asked, null, 1, &len));
    // Room said to be where there is none is no room of the caller's.
    try testing.expectEqual(invalid, ravine.ravine_presenter_stratum_counts(p, 0, 1, 0, &counts, null, 1, &len));
    try testing.expectEqual(invalid, ravine.ravine_presenter_receipt_aperture(p, 0, 1, 0, 3, &counts, null, 1, &len));
    try testing.expectEqual(0, len);
    // A receipt from a checkpoint to none.
    var to_none = asked;
    to_none.from_checkpoint = 3;
    try testing.expectEqual(@backingInt(api.ErrorCode.unknown_receipt), ravine.ravine_presenter_grain_project(p, &to_none, null, 0, &len));
    try testing.expectEqual(unknown, ravine.ravine_presenter_receipt_aperture(p, 0, 8, 3, 0, &counts, null, 0, &len));
}

/// Fails unless `status` refuses what was checked as `why`.
fn expectRefused(why: []const u8, status: ravine.RavineStatus) !void {
    var said = status.message;
    defer _ = ravine.ravine_buf_free(&said);
    try testing.expectEqual(@backingInt(api.ErrorCode.invalid_input), status.code);
    try testing.expectEqualStrings(why, bufText(&said));
}

test "what a window checks is taken, or refused by the name of why, without a started library" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    try expectOk(ravine.ravine_text_check(h.RAVINE_TEXT_RULE_PATH, no_str));
    try expectRefused("ambiguous", ravine.ravine_text_check(h.RAVINE_TEXT_RULE_PATH, str("/a/../b")));
    try expectRefused("empty", ravine.ravine_text_check(h.RAVINE_TEXT_GUEST_PATH, no_str));
    try expectRefused("invalid", ravine.ravine_text_check(h.RAVINE_TEXT_LINK, str("https://good.example@evil.example/")));

    const share = engine.core.limits.secrets_per_computer;
    try expectOk(ravine.ravine_attach_check(share - 1, 0, 0));
    try expectRefused("computer_full", ravine.ravine_attach_check(share, 0, 0));

    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    for ([_][]const u8{ "r.md", "/r.md\x00.txt" }) |bad| try expectRefused("not_absolute", ravine.ravine_export_path(str(bad), &out));
    try testing.expectEqual(@as(?[*]u8, null), out.ptr);
    try expectOk(ravine.ravine_preview_check(str(preview_request), &out));
    try testing.expectEqualStrings("{\"v\":10,\"data_store_id\":\"08566743-0445-81ef-bc95-87b75daf5680\",\"main_frame\":true,\"subframe\":true}", bufText(&out));
    try expectOk(ravine.ravine_buf_free(&out));

    const invalid = @backingInt(ravine.Code.invalid_argument);
    const nowhere: ravine.RavineStr = .{ .ptr = null, .len = 4 };
    for ([_]i32{ 0, -1, h.RAVINE_TEXT_LINK + 1 }) |kind| try expectCode(invalid, ravine.ravine_text_check(kind, str("a")));
    try expectCode(invalid, ravine.ravine_text_check(h.RAVINE_TEXT_LINK, nowhere));
    try expectCode(invalid, ravine.ravine_export_path(str("/r.md"), null));
    try expectCode(invalid, ravine.ravine_export_path(nowhere, &out));
    try expectCode(invalid, ravine.ravine_preview_check(str(preview_request), null));
    for ([_]ravine.RavineStr{ nowhere, no_str, str("{}") }) |bad| try expectCode(invalid, ravine.ravine_preview_check(bad, &out));
    try testing.expectEqual(@as(usize, 0), ravine.looseBuffers());
}

test "ravine_host_sync_ssh, ravine_host_drop_ssh and ravine_host_platform work without a started library and surface AliasCollision" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);

    var tmp = try support.TmpDir.make("c-host-sync");
    defer tmp.remove();
    const root = tmp.path();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{root});
    try sys.mkdirPrivate(data);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/ssh-config", .{root});
    try sys.writeFileAtomic(root, "ssh-config", "");

    // Register host devbox with a custom remote_ravine_path.
    const key = "AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f";
    try sys.writeFileAtomic(data, io.hosts.file_name,
        \\{"v":1,"hosts":[{"name":"devbox","ssh_target":"me@devbox","remote_data_dir":"/srv/ravine","remote_ravine_path":"/home/u/.local/bin/ravine","added_at_ns":1}]}
        \\
    );
    var body_buf: [1024]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\if [ "$1" = uname ]; then echo "Darwin arm64"; exit 0; fi
        \\if [ "$1" != /home/u/.local/bin/ravine ]; then exit 127; fi
        \\case "$2" in
        \\  host) IFS= read -r k; echo "Let the key in." ;;
        \\  ssh-entries) printf 'ravine-ssh-entries 1\n3 api ravine {s}\n' ;;
        \\  *) echo "ravine: There is no group \`$2\`." >&2; exit 2 ;;
        \\esac
    , .{key});
    var ssh_buf: sys.PathBuf = undefined;
    const fake = try io.remote.writeFakeSsh(root, "ssh", body, &ssh_buf);
    ravine.useSsh(fake);
    defer ravine.useSsh(null);

    // 1. Platform probe returns darwin/arm64.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_host_platform(str("me@devbox"), str(fake), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"ok\":true,\"os\":\"darwin\",\"arch\":\"arm64\"");
    }

    // 2. Sync writes remote.conf with Host api.devbox and bundled ravine path.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_host_sync_ssh(str(data), str("devbox"), str("/Applications/Ravine.app/Contents/Helpers/ravine"), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"ok\":true,\"computers\":1,\"pinned\":1,\"entries\":1,\"error\":null");
        try expectHolds(bufText(&out), "\"cert_signed\":false");
        var conf_buf: sys.PathBuf = undefined;
        const conf = try sys.readFileAlloc(gpa, try sys.pathZ(&conf_buf, "{s}/ssh/remote.conf", .{data}), 1 << 16);
        defer gpa.free(conf);
        try expectHolds(conf, "\nHost api.devbox\n");
        try expectHolds(conf, "ProxyCommand \"/Applications/Ravine.app/Contents/Helpers/ravine\" proxy 3 --host devbox");
    }

    // 3. AliasCollision in user's SSH config is surfaced visibly and never swallowed.
    try sys.writeFileAtomic(root, "ssh-config", "Host api.devbox\n  HostName 10.0.0.9\n");
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_host_sync_ssh(str(data), str("devbox"), str("/Applications/Ravine.app/Contents/Helpers/ravine"), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"ok\":false");
        try expectHolds(bufText(&out), "\"error\":\"alias_collision\"");
    }

    // 4. Drop removes ssh/remote/devbox and drops Host api.devbox from remote.conf.
    try sys.writeFileAtomic(root, "ssh-config", "");
    try sys.writeFileAtomic(data, io.hosts.file_name, "{\"v\":1,\"hosts\":[]}\n");
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_host_drop_ssh(str(data), str("devbox"), str("/Applications/Ravine.app/Contents/Helpers/ravine"), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"ok\":true,\"entries\":0,\"error\":null");
        var conf_buf: sys.PathBuf = undefined;
        const conf = try sys.readFileAlloc(gpa, try sys.pathZ(&conf_buf, "{s}/ssh/remote.conf", .{data}), 1 << 16);
        defer gpa.free(conf);
        try testing.expect(std.mem.indexOf(u8, conf, "Host api.devbox") == null);
        var kept_buf: sys.PathBuf = undefined;
        try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&kept_buf, "{s}/ssh/remote/devbox", .{data})));
    }
    try expectNoLooseBuffers();
}

fn makeServerFakeBundle(root: [:0]const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const bundle = try sys.pathZ(buf, "{s}/server-bundle", .{root});
    try sys.mkdirPrivate(bundle);
    try sys.writeFileAtomic(bundle, "ravine", "#!/bin/sh\nif [ \"$1\" != --version ]; then exec ask-engine; fi\necho 'ravine 0.2.0, protocol 9'\n");
    try sys.writeFileAtomic(bundle, "ravine-engine", "\x7fELF_FAKE_RAVINE_ENGINE_BINARY_PAYLOAD_0123456789");
    try sys.writeFileAtomic(bundle, "ravine-helper", "ELF_FAKE_RAVINE_HELPER_BINARY_PAYLOAD_ABCDEFGHIJ");
    try sys.writeFileAtomic(bundle, "libkrun.so", "ELF_FAKE_LIBKRUN_SHARED_OBJECT_PAYLOAD_KLMNOPQRST");
    try sys.writeFileAtomic(bundle, "gvproxy", "ELF_FAKE_GVPROXY_BINARY_PAYLOAD_UVWXYZ0123456789");
    try sys.writeFileAtomic(bundle, "vmlinux", "ELF_FAKE_VMLINUX_KERNEL_IMAGE_PAYLOAD_9876543210");
    return bundle;
}

fn writeExecutableFile(dir: [:0]const u8, name: []const u8, body: []const u8, buf: *sys.PathBuf) ![:0]const u8 {
    const path = try sys.pathZ(buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
    try sys.chmod(path, 0o755);
    return path;
}

test "ravine_version_info and ravine_client_protocol_version work and free cleanly" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);

    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_version_info(&out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqual(@as(i64, io.json.form_version), obj.get("v").?.integer);
        try testing.expectEqualStrings(ravine.build_version, obj.get("version").?.string);
        try testing.expectEqual(@as(i64, api.version), obj.get("protocol").?.integer);
        try testing.expectEqual(@as(i64, 8), obj.get("min_protocol").?.integer);
        const versions = obj.get("versions").?.array.items;
        try testing.expectEqual(@as(usize, 3), versions.len);
        try testing.expectEqual(@as(i64, 8), versions[0].integer);
        try testing.expectEqual(@as(i64, 9), versions[1].integer);
        try testing.expectEqual(@as(i64, 10), versions[2].integer);
    }

    // NULL out_json is refused with invalid_argument.
    {
        var st = ravine.ravine_version_info(null);
        try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
        try expectOk(ravine.ravine_buf_free(&st.message));
    }

    // Uninitialized / invalid / closed handle returns 0 for ravine_client_protocol_version.
    try testing.expectEqual(@as(u16, 0), ravine.ravine_client_protocol_version(1));
    try begin();
    defer endChecked();
    try testing.expectEqual(@as(u16, 0), ravine.ravine_client_protocol_version(0));
    try testing.expectEqual(@as(u16, 0), ravine.ravine_client_protocol_version(9999));

    var tmp = try support.TmpDir.make("c-proto-ver");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &support.no_flush_sys });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var handle: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &handle));
    try testing.expectEqual(@as(u16, api.version), ravine.ravine_client_protocol_version(handle));
    try expectOk(ravine.ravine_client_close(handle));
    try testing.expectEqual(@as(u16, 0), ravine.ravine_client_protocol_version(handle));
    stopped = true;
    try r.stop(gpa);
    try expectNoLooseBuffers();
}

test "ravine_ssh_include_install, state and uninstall manage ravine.conf and detect symlinks without modifying them" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);

    var td = try support.TmpDir.make("c-ssh-inc-rw");
    defer td.remove();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{td.path()});
    try sys.mkdirPrivate(data);
    var real_buf: [sys.path_max]u8 = undefined;
    const real_data = try sys.realpath(data, &real_buf);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/ssh_config", .{td.path()});

    const original = "# user header\nHost prod\n  HostName 10.0.0.5\n";
    try sys.writeFileAtomic(td.path(), "ssh_config", original);

    // 1. Install creates ssh/ravine.conf and puts single Include line at top of ssh_config.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_install(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expect(obj.get("changed").?.bool);
        try testing.expectEqualStrings("first", obj.get("state").?.string);
        try testing.expect(!obj.get("is_symlink").?.bool);
        try testing.expectEqualStrings("first", obj.get("local").?.string);
        try testing.expectEqualStrings("first", obj.get("remote").?.string);
        try testing.expect(obj.get("error").? == .null);

        var want_conf_buf: sys.PathBuf = undefined;
        const want_conf = try sys.pathZ(&want_conf_buf, "{s}/ssh/ravine.conf", .{real_data});
        try testing.expectEqualStrings(want_conf, obj.get("ravine_conf_path").?.string);

        var want_line_buf: [1200]u8 = undefined;
        const want_line = try std.fmt.bufPrint(&want_line_buf, "Include \"{s}\"", .{want_conf});
        try testing.expectEqualStrings(want_line, obj.get("include_line").?.string);

        const cfg_bytes = try sys.readFileAlloc(gpa, cfg, 1 << 16);
        defer gpa.free(cfg_bytes);
        try expectHolds(cfg_bytes, want_line);
        try expectHolds(cfg_bytes, original);

        const conf_bytes = try sys.readFileAlloc(gpa, want_conf, 1 << 16);
        defer gpa.free(conf_bytes);
        try expectHolds(conf_bytes, "/ssh/config\"");
        try expectHolds(conf_bytes, "/ssh/remote.conf\"");
    }

    // 2. Second install is idempotent (changed: false).
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_install(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"changed\":false");
        try expectHolds(bufText(&out), "\"state\":\"first\"");
    }

    // 3. State reports unified and backward-compatible fields.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_state(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"state\":\"first\",\"is_symlink\":false");
        try expectHolds(bufText(&out), "\"local\":\"first\",\"remote\":\"first\",\"error\":null");
    }

    // 4. Uninstall restores original bytes cleanly.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_uninstall(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"changed\":true");
        try expectHolds(bufText(&out), "\"state\":\"absent\"");
        const cfg_bytes = try sys.readFileAlloc(gpa, cfg, 1 << 16);
        defer gpa.free(cfg_bytes);
        try testing.expectEqualStrings(original, cfg_bytes);
    }

    // 5. Symlinked SSH config is refused without modifying symlink or target, returning RAVINE_OK + is_symlink:true.
    try sys.unlink(cfg);
    var dotfiles_buf: sys.PathBuf = undefined;
    const dotfiles = try sys.pathZ(&dotfiles_buf, "{s}/dotfiles_ssh_config", .{td.path()});
    try sys.writeFileAtomic(td.path(), "dotfiles_ssh_config", original);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(dotfiles.ptr, cfg.ptr));

    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_install(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expect(!obj.get("changed").?.bool);
        try testing.expect(obj.get("is_symlink").?.bool);
        try testing.expectEqualStrings("absent", obj.get("state").?.string);
        try testing.expectEqualStrings("symlink", obj.get("error").?.string);
        try testing.expect(obj.get("include_line").?.string.len > 0);
        try testing.expect(obj.get("ravine_conf_path").?.string.len > 0);
        // Symlink and target remain intact.
        try testing.expectEqual(sys.Info.Kind.symlink, (try sys.stat(cfg)).kind);
        const target_bytes = try sys.readFileAlloc(gpa, dotfiles, 1 << 16);
        defer gpa.free(target_bytes);
        try testing.expectEqualStrings(original, target_bytes);
    }
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_ssh_include_uninstall(str(data), str(cfg), &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"changed\":false");
        try expectHolds(bufText(&out), "\"is_symlink\":true");
        try expectHolds(bufText(&out), "\"error\":\"symlink\"");
    }
    try expectNoLooseBuffers();
}

test "ravine_cli_link_state, install and remove manage Ravine symlinks and leave foreign files intact" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);

    var td = try support.TmpDir.make("c-cli-link");
    defer td.remove();
    const root = td.path();

    var home_buf: sys.PathBuf = undefined;
    const home = try sys.pathZ(&home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(home);

    var bin_buf: sys.PathBuf = undefined;
    const bin = try sys.pathZ(&bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(bin);

    var app_dir_buf: sys.PathBuf = undefined;
    const app_dir = try sys.pathZ(&app_dir_buf, "{s}/Ravine.app", .{root});
    try sys.mkdirPrivate(app_dir);
    var contents_buf: sys.PathBuf = undefined;
    const contents_dir = try sys.pathZ(&contents_buf, "{s}/Contents", .{app_dir});
    try sys.mkdirPrivate(contents_dir);
    var helpers_buf: sys.PathBuf = undefined;
    const helpers_dir = try sys.pathZ(&helpers_buf, "{s}/Helpers", .{contents_dir});
    try sys.mkdirPrivate(helpers_dir);
    var app_bin_buf: sys.PathBuf = undefined;
    const app_bin = try writeExecutableFile(helpers_dir, "ravine", "#!/bin/sh\necho ravine 0.2.0\n", &app_bin_buf);

    var link_buf: sys.PathBuf = undefined;
    const link = try sys.pathZ(&link_buf, "{s}/ravine", .{bin});

    // 1. Regular file in the way: file_in_way, left untouched.
    try sys.writeFileAtomic(bin, "ravine", "foreign-binary");
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_install(str(app_bin), str(bin), str(home), false, &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"status\":\"file_in_way\"");
        try expectHolds(bufText(&out), "\"target_path\":null");
        try expectHolds(bufText(&out), "\"dir_on_path\":true");
        const bytes = try sys.readFileAlloc(gpa, link, 128);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("foreign-binary", bytes);
    }

    // 2. Foreign symlink in the way: file_in_way with target_path, left untouched.
    try sys.unlink(link);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink("/usr/local/bin/other-tool", link.ptr));
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_install(str(app_bin), str(bin), str(home), false, &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"status\":\"file_in_way\"");
        try expectHolds(bufText(&out), "\"target_path\":\"/usr/local/bin/other-tool\"");
        var rm_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_remove(str(app_bin), str(bin), str(home), false, &rm_out));
        defer _ = ravine.ravine_buf_free(&rm_out);
        try expectHolds(bufText(&rm_out), "\"status\":\"file_in_way\"");
    }

    // 3. Contrast: once foreign symlink is removed, install links cleanly and remove unlinks cleanly.
    try sys.unlink(link);
    {
        var st_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_state(str(app_bin), str(bin), str(home), false, &st_out));
        defer _ = ravine.ravine_buf_free(&st_out);
        try expectHolds(bufText(&st_out), "\"status\":\"absent\"");

        var in_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_install(str(app_bin), str(bin), str(home), false, &in_out));
        defer _ = ravine.ravine_buf_free(&in_out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&in_out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("linked", obj.get("status").?.string);
        try testing.expectEqualStrings(link, obj.get("link_path").?.string);
        try testing.expectEqualStrings(app_bin, obj.get("target_path").?.string);
        try testing.expect(obj.get("dir_on_path").?.bool);

        var rm_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_cli_link_remove(str(app_bin), str(bin), str(home), false, &rm_out));
        defer _ = ravine.ravine_buf_free(&rm_out);
        try expectHolds(bufText(&rm_out), "\"status\":\"absent\"");
        try testing.expectError(error.NotFound, sys.stat(link));
    }

    // 4. Empty home_dir (`{ "", 0 }` and `{ NULL, 0 }`) both fall back to $HOME.
    if (sys.getenv("HOME") != null) {
        for ([_]ravine.RavineStr{ str(""), no_str }) |empty_home| {
            var st_out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
            try expectOk(ravine.ravine_cli_link_state(str(app_bin), str(bin), empty_home, false, &st_out));
            defer _ = ravine.ravine_buf_free(&st_out);
            try expectHolds(bufText(&st_out), "\"status\":\"absent\"");
        }
    }
    try expectNoLooseBuffers();
}

const CProgressLog = struct {
    saw_programs: bool = false,
    saw_runtime: bool = false,
    saw_service: bool = false,
    bad_phase: bool = false,
    programs_done: u64 = 0,
    programs_total: u64 = 0,
    runtime_done: u64 = 0,
    runtime_total: u64 = 0,
    service_done: u64 = 0,

    fn onProgress(ctx: ?*anyopaque, phase_c: [*c]const u8, bytes_sent: u64, bytes_total: u64) callconv(.c) void {
        const self: *CProgressLog = @ptrCast(@alignCast(ctx.?));
        const phase = std.mem.span(phase_c);
        if (std.mem.eql(u8, phase, "programs")) {
            self.saw_programs = true;
            self.programs_done = bytes_sent;
            self.programs_total = bytes_total;
        } else if (std.mem.eql(u8, phase, "runtime")) {
            self.saw_runtime = true;
            self.runtime_done = bytes_sent;
            self.runtime_total = bytes_total;
        } else if (std.mem.eql(u8, phase, "service")) {
            self.saw_service = true;
            self.service_done = bytes_sent;
        } else {
            self.bad_phase = true;
        }
    }
};

test "ravine_server_check, install and uninstall work against fake ssh scripts" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);

    var td = try support.TmpDir.make("c-srv-setup");
    defer td.remove();
    const root = td.path();

    var bundle_buf: sys.PathBuf = undefined;
    const bundle = try makeServerFakeBundle(root, &bundle_buf);

    var fake_home_buf: sys.PathBuf = undefined;
    const fake_home = try sys.pathZ(&fake_home_buf, "{s}/home", .{root});
    try sys.mkdirPrivate(fake_home);

    var fake_bin_buf: sys.PathBuf = undefined;
    const fake_bin = try sys.pathZ(&fake_bin_buf, "{s}/bin", .{root});
    try sys.mkdirPrivate(fake_bin);

    // 1. Check: root_needed when kvm/linger missing.
    {
        const body =
            \\cat >/dev/null
            \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\ndistro=Ubuntu 26.04\nhome=/home/me\ndata_dir=/home/me/.local/share/ravine\nkvm_state=denied\ncow_state=ok\ncow_detail=XFS reflink\nlinger_state=off\nravine_path=\nravine_version=\nservice_active=no\nlib_exists=no\nRAVINE_CHECK_END\n'
        ;
        var ssh_buf: sys.PathBuf = undefined;
        const fake_ssh = try io.remote.writeFakeSsh(root, "ssh-root", body, &ssh_buf);
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_check(str("me@gpu-box"), no_str, str("0.2.0"), str(fake_ssh), &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("root_needed", obj.get("outcome").?.string);
        try testing.expectEqualStrings("linux", obj.get("platform").?.string);
        try testing.expect(!obj.get("kvm_ok").?.bool);
        try testing.expect(obj.get("cow_ok").?.bool);
        try testing.expect(!obj.get("linger_ok").?.bool);
        try testing.expect(obj.get("root_command").?.string.len > 0);
        try testing.expect(obj.get("serves_data_dir").?.bool);
        const paths = obj.get("install_paths").?.object;
        try testing.expectEqualStrings("~/.local/lib/ravine/0.2.0/", paths.get("lib_dir").?.string);
        try testing.expectEqualStrings("~/.local/bin/ravine", paths.get("bin_link").?.string);
        try testing.expectEqualStrings("~/.config/systemd/user/ravine-engine.service", paths.get("service_unit").?.string);
    }

    // The data directory of the service is the one an install keeps, or the one it leaves for the one given.
    {
        var ssh_buf: sys.PathBuf = undefined;
        const fake_ssh = try io.remote.writeFakeSsh(root, "ssh-own-data",
            \\cat >/dev/null
            \\if [ -n "$4" ]; then data=$4; same=no; else data=/srv/ravine; same=yes; fi
            \\printf 'RAVINE_CHECK_BEGIN\nos=Linux\narch=x86_64\nhome=/home/me\ndata_dir=%s\nkvm_state=ok\ncow_state=ok\nlinger_state=on\nserved_path=/home/me/.local/bin/ravine\nserved_version=ravine 0.2.0, protocol 10\nsame_data=%s\nown_data=/srv/ravine\nservice_active=yes\nlib_exists=yes\nRAVINE_CHECK_END\n' "$data" "$same"
        , &ssh_buf);
        for ([_]?[]const u8{ null, "/srv/b" }) |asked| {
            var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
            try expectOk(ravine.ravine_server_check(str("me@gpu-box"), if (asked) |dir| str(dir) else no_str, str("0.2.0"), str(fake_ssh), &out));
            defer _ = ravine.ravine_buf_free(&out);
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
            defer parsed.deinit();
            const obj = parsed.value.object;
            try testing.expectEqualStrings("installed", obj.get("outcome").?.string);
            try testing.expectEqualStrings(asked orelse "/srv/ravine", obj.get("data_dir").?.string);
            try testing.expectEqual(asked == null, obj.get("serves_data_dir").?.bool);
            const named, const other = if (asked == null) .{ "kept_data_dir", "left_data_dir" } else .{ "left_data_dir", "kept_data_dir" };
            try testing.expectEqualStrings("/srv/ravine", obj.get(named).?.string);
            try testing.expect(obj.get(other).? == .null);
        }
    }

    // 2. Check: invalid ssh_target is refused before running ssh.
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        var st = ravine.ravine_server_check(str("-oProxyCommand=bad"), no_str, no_str, str("/usr/bin/false"), &out);
        try testing.expectEqual(@backingInt(ravine.Code.invalid_argument), st.code);
        try expectOk(ravine.ravine_buf_free(&st.message));
    }

    // 3. Install with progress callback succeeds, then uninstall leaves kept_data_dir untouched.
    try io.server_setup.writeFakeSystemd(fake_bin, root);
    // A Mac has none, and nothing holds a lock here.
    var fl_path_buf: sys.PathBuf = undefined;
    _ = try writeExecutableFile(fake_bin, "flock", "#!/bin/sh\nif [ \"$1\" = --help ]; then echo ' -w, --timeout <secs>'; exit; fi\nif [ -x /usr/bin/flock ]; then exec /usr/bin/flock \"$@\"; fi\n", &fl_path_buf);

    var ssh_body_buf: [512]u8 = undefined;
    const ssh_body = try std.fmt.bufPrint(&ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, fake_bin });
    var ssh_buf: sys.PathBuf = undefined;
    const fake_ssh = try io.remote.writeFakeSsh(root, "ssh-exec", ssh_body, &ssh_buf);

    {
        var progress: CProgressLog = .{};
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_install(str("me@gpu-box"), no_str, str("0.2.0"), str(bundle), str(fake_ssh), CProgressLog.onProgress, &progress, &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("ok", obj.get("outcome").?.string);
        try testing.expect(!progress.bad_phase);
        try testing.expect(progress.saw_programs and progress.programs_done == progress.programs_total);
        try testing.expect(progress.saw_runtime and progress.runtime_done == progress.runtime_total);
        try testing.expect(progress.saw_service and progress.service_done == 1);
        try testing.expect(obj.get("kept_data_dir").? == .null);
    }

    // The service it has keeps its data directory when the next install is given none.
    var other_buf: sys.PathBuf = undefined;
    const other = try sys.pathZ(&other_buf, "{s}/other", .{fake_home});
    for ([_]?[]const u8{ other, null }) |asked| {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_install(str("me@gpu-box"), if (asked) |dir| str(dir) else no_str, str("0.2.0"), str(bundle), str(fake_ssh), null, null, &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("ok", obj.get("outcome").?.string);
        try testing.expectEqualStrings(other, obj.get("remote_data_dir").?.string);
        if (asked == null) try testing.expectEqualStrings(other, obj.get("kept_data_dir").?.string) else try testing.expect(obj.get("kept_data_dir").? == .null);
    }

    // Create sentinel in data dir before uninstall.
    var share_buf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&share_buf, "{s}/.local/share", .{fake_home}));
    var data_buf: sys.PathBuf = undefined;
    const srv_data = try sys.pathZ(&data_buf, "{s}/.local/share/ravine", .{fake_home});
    try sys.mkdirPrivate(srv_data);
    try sys.writeFileAtomic(srv_data, "sentinel.txt", "keep-data-intact");

    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_uninstall(str("me@gpu-box"), no_str, str(fake_ssh), &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqualStrings("ok", obj.get("outcome").?.string);
        try testing.expect(obj.get("removed_service").?.bool);
        try testing.expect(obj.get("removed_bin").?.bool);
        try testing.expect(obj.get("removed_lib").?.bool);
        try testing.expectEqualStrings(srv_data, obj.get("kept_data_dir").?.string);

        var sen_buf: sys.PathBuf = undefined;
        const sen = try sys.readFileAlloc(gpa, try sys.pathZ(&sen_buf, "{s}/sentinel.txt", .{srv_data}), 128);
        defer gpa.free(sen);
        try testing.expectEqualStrings("keep-data-intact", sen);
    }

    // 4. Tampered transfer triggers hash_mismatch before chmod +x.
    var tamper_bin_buf: sys.PathBuf = undefined;
    const tamper_bin = try sys.pathZ(&tamper_bin_buf, "{s}/tamper-bin", .{root});
    try sys.mkdirPrivate(tamper_bin);
    try io.server_setup.writeFakeSystemd(tamper_bin, root);
    _ = try writeExecutableFile(tamper_bin, "flock", "#!/bin/sh\nif [ \"$1\" = --help ]; then echo ' -w, --timeout <secs>'; exit; fi\nif [ -x /usr/bin/flock ]; then exec /usr/bin/flock \"$@\"; fi\n", &fl_path_buf);
    var tamper_tar_buf: sys.PathBuf = undefined;
    _ = try writeExecutableFile(tamper_bin, "tar",
        \\#!/bin/sh
        \\STAGE=""
        \\prev=""
        \\for arg in "$@"; do
        \\  if [ "$prev" = "-C" ]; then STAGE="$arg"; fi
        \\  prev="$arg"
        \\done
        \\if [ -x /usr/bin/tar ]; then TAR=/usr/bin/tar; else TAR=/bin/tar; fi
        \\"$TAR" "$@" || exit $?
        \\if [ -n "$STAGE" ] && [ -f "$STAGE/ravine-helper" ]; then
        \\  printf 'X' | dd of="$STAGE/ravine-helper" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
        \\fi
    , &tamper_tar_buf);
    var tamper_ssh_body_buf: [512]u8 = undefined;
    const tamper_ssh_body = try std.fmt.bufPrint(&tamper_ssh_body_buf, "HOME='{s}'\nPATH='{s}:/usr/bin:/bin'\nexport HOME PATH\nshift\nexec /bin/sh \"$@\"", .{ fake_home, tamper_bin });
    var tamper_ssh_buf: sys.PathBuf = undefined;
    const tamper_ssh = try io.remote.writeFakeSsh(root, "ssh-tamper", tamper_ssh_body, &tamper_ssh_buf);
    {
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_install(str("me@gpu-box"), no_str, str("0.2.0"), str(bundle), str(tamper_ssh), null, null, &out));
        defer _ = ravine.ravine_buf_free(&out);
        try expectHolds(bufText(&out), "\"outcome\":\"hash_mismatch\"");
        try expectHolds(bufText(&out), "\"failed_file\":\"ravine-helper\"");
    }

    // An install that does not do what it is asked names its reason.
    for ([_]struct { seen: []const u8, reason: ?[]const u8, found: ?[]const u8 = null }{
        .{ .seen = "yes|yes|yes|yes|ravine 9.9.9, protocol 9|", .reason = "newer_installed", .found = "9.9.9" },
        .{ .seen = "yes|yes|no|yes||ravine 0.1.0, protocol 9", .reason = "engine_unknown" },
        .{ .seen = std.fmt.comptimePrint("yes|yes|yes|yes|ravine 0.2.0, protocol {d}|", .{api.version}), .reason = null },
    }) |row| {
        var body_buf: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "printf 'DATA=/d\\nRAVINE_AT /home/me/.local/bin/ravine\\nRAVINE_SEEN {s}\\nRAVINE_READY\\n'\ncat >/dev/null", .{row.seen});
        var seen_buf: sys.PathBuf = undefined;
        const seen_ssh = try io.remote.writeFakeSsh(root, "ssh-seen", body, &seen_buf);
        var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
        try expectOk(ravine.ravine_server_install(str("me@gpu-box"), no_str, str("0.2.0"), str(bundle), str(seen_ssh), null, null, &out));
        defer _ = ravine.ravine_buf_free(&out);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bufText(&out), .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (row.reason) |reason| {
            try testing.expectEqualStrings("failed", obj.get("outcome").?.string);
            try testing.expectEqualStrings(reason, obj.get("reason").?.string);
            try testing.expect(obj.get("detail").?.string.len > 0);
        } else {
            try testing.expectEqualStrings("ok", obj.get("outcome").?.string);
            try testing.expect(obj.get("reason").? == .null);
            try testing.expectEqualStrings("/home/me/.local/bin/ravine", obj.get("remote_ravine_path").?.string);
        }
        if (row.found) |found| try testing.expectEqualStrings(found, obj.get("found_version").?.string) else try testing.expect(obj.get("found_version").? == .null);
    }
    try expectNoLooseBuffers();
}

test "a sync of a removed host that ends after ravine registered its name again, and the app's drop after it, leave the new host's entries" {
    ravine.useAllocator(gpa);
    defer ravine.useAllocator(null);
    var tmp = try support.TmpDir.make("c-late-sync");
    defer tmp.remove();
    const root = tmp.path();
    var data_buf: sys.PathBuf = undefined;
    const data = try sys.pathZ(&data_buf, "{s}/data", .{root});
    try sys.mkdirPrivate(data);
    var cfg_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&cfg_buf, "{s}/ssh-config", .{root});
    try sys.writeFileAtomic(root, "ssh-config", "");
    const old_key = "AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f";
    const new_key = "AAAAC3NzaC1lZDI1NTE5AAAAIB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgEA";
    var body_buf: [2048]u8 = undefined;
    // The old host is asked for its computers, and answers once `go` is there.
    const body = try std.fmt.bufPrint(&body_buf,
        \\case "$2" in
        \\  host) cat >/dev/null; echo "Let the key in." ;;
        \\  ssh-entries)
        \\    if [ "$RAVINE_TARGET" = me@old ]; then
        \\      : > "{0s}/waiting"; while [ ! -e "{0s}/go" ]; do sleep 0.01; done
        \\      printf 'ravine-ssh-entries 1\n3 api ravine {1s}\n4 gone ravine {1s}\n'
        \\    else printf 'ravine-ssh-entries 1\n9 api ravine {2s}\n'; fi ;;
        \\  *) cat >/dev/null; echo "ravine: There is no group \`$2\`." >&2; exit 2 ;;
        \\esac
    , .{ root, old_key, new_key });
    var ssh_buf: sys.PathBuf = undefined;
    ravine.useSsh(try io.remote.writeFakeSsh(root, "ssh", body, &ssh_buf));
    defer ravine.useSsh(null);

    const Command = struct {
        fn run(d: [:0]const u8, dir: [:0]const u8, words: []const u8) !void {
            var name_buf: sys.PathBuf = undefined;
            var line: [1024]u8 = undefined;
            const script = try std.fmt.bufPrint(&line, "'{s}' server {s} --data '{s}'", .{ ravine_bin.path, words, d });
            const program = try io.remote.writeFakeSsh(dir, "run", script, &name_buf);
            const ran = (try io.remote.runBounded(gpa, program, "x", &.{"x"}, .{ .stdout_max = 4096 })).?;
            defer ran.deinit(gpa);
            try testing.expectEqual(@as(u8, 0), ran.ended.exited);
        }
        fn sync(d: [:0]const u8, c: [:0]const u8, want_ok: bool) !void {
            var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
            try expectOk(ravine.ravine_host_sync_ssh(str(d), str("devbox"), str("/usr/local/bin/ravine"), str(c), &out));
            defer _ = ravine.ravine_buf_free(&out);
            try expectHolds(bufText(&out), if (want_ok) "\"ok\":true" else "\"ok\":false");
        }
        fn late(d: [:0]const u8, c: [:0]const u8, failed: *bool) void {
            sync(d, c, false) catch {
                failed.* = true;
            };
        }
    };
    try Command.run(data, root, "add devbox me@old");
    var failed = false;
    const late = try std.Thread.spawn(.{}, Command.late, .{ data, cfg, &failed });
    var flag_buf: sys.PathBuf = undefined;
    const waiting = try sys.pathZ(&flag_buf, "{s}/waiting", .{root});
    while (true) {
        _ = sys.stat(waiting) catch {
            sys.sleepMs(2);
            continue;
        };
        break;
    }
    try Command.run(data, root, "remove devbox");
    try Command.run(data, root, "add devbox me@new");
    try Command.sync(data, cfg, true);
    try sys.writeFileAtomic(root, "go", "");
    late.join();
    // What the app does with its stale row once that sync ended.
    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    try expectOk(ravine.ravine_host_drop_ssh(str(data), str("devbox"), str("/usr/local/bin/ravine"), str(cfg), &out));
    defer _ = ravine.ravine_buf_free(&out);
    var p: sys.PathBuf = undefined;
    const conf = try sys.readFileAlloc(gpa, try sys.pathZ(&p, "{s}/ssh/remote.conf", .{data}), 1 << 16);
    defer gpa.free(conf);
    try expectHolds(conf, " proxy 9 --host devbox");
    try testing.expect(std.mem.indexOf(u8, conf, "gone.devbox") == null);
    const listing = try sys.readFileAlloc(gpa, try sys.pathZ(&p, "{s}/ssh/remote/devbox/entries", .{data}), 1 << 16);
    defer gpa.free(listing);
    try expectHolds(listing, new_key);
    try testing.expect(!failed);
}

test "ravine_record_browse refuses pre-v10 negotiated engines with not_supported_in_mvp without sending a browse read" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-browse-v9");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    const listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path()));
    defer sys.close(listen_fd);

    const V9Server = struct {
        fd: sys.Fd,
        fn serve(self: *@This()) void {
            const buf = gpa.create(io.socket.FrameBuf) catch return;
            defer gpa.destroy(buf);
            // Accept both the client's main connection and its read connection (2 welcomes at v9).
            for (0..2) |_| {
                if (!(io.socket.pollReadable(self.fd, 5000) catch return)) return;
                const c = (io.socket.acceptNext(self.fd) catch return) orelse return;
                io.socket.setTimeouts(c, 5000);
                defer sys.close(c);
                var count: u64 = 0;
                switch (io.socket.readFrame(c, buf, &count)) {
                    .message => |m| if (m.header.kind != .hello) return,
                    .closed, .bad, .refuse => return,
                }
                const w: api.Welcome = .{ .version = 9, .history = @fromBackingInt(0x1234), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
                io.socket.sendMessageVersioned(c, buf, 9, .welcome, 0, 0, &io.socket.no_nonce, &w) catch return;
                // Keep reading until the client closes; if it ever sends a `.read` we would see it.
                switch (io.socket.readFrameVersioned(c, buf, 9, &count)) {
                    .message => |m| if (m.header.kind == .register) {
                        const r: api.Registered = .{ .session = @fromBackingInt(1) };
                        io.socket.sendMessageVersioned(c, buf, 9, .registered, 1, 0, &io.socket.no_nonce, &r) catch return;
                        _ = io.socket.readFrameVersioned(c, buf, 9, &count);
                    },
                    .closed, .bad, .refuse => {},
                }
            }
        }
    };
    var srv: V9Server = .{ .fd = listen_fd };
    const thread = try std.Thread.spawn(.{}, V9Server.serve, .{&srv});
    defer thread.join();

    var cl: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &cl));
    defer _ = ravine.ravine_client_close(cl);
    try testing.expectEqual(@as(u16, 9), ravine.ravine_client_protocol_version(cl));

    var out: ravine.RavineBuf = .{ .ptr = null, .len = 0 };
    var next_before: ravine.RavineOptU64 = .{ .present = false, .value = 0 };
    var total_lines: u64 = 0;
    var report_count: u64 = 0;
    try expectCode(
        @backingInt(api.ErrorCode.not_supported_in_mvp),
        ravine.ravine_record_browse(
            cl,
            1,
            .{ .present = false, .value = 0 },
            .{ .present = false, .value = 0 },
            .{ .present = false, .value = 0 },
            h.RAVINE_RECORD_ALL,
            .{ .present = true, .value = 10 },
            .{ .present = false, .value = 0 },
            .{ .present = false, .value = 0 },
            str(""),
            &out,
            &next_before,
            &total_lines,
            &report_count,
        ),
    );
}

/// An engine that welcomes each connection and answers its reads with `answer`, until it is stopped.
const ReadsEngine = struct {
    listen_fd: sys.Fd,
    /// Writes the reply to a read.
    answer: *const fn (asked: *const api.Read, reply: *api.ReadReply) void,
    is_stopped: std.atomic.Value(bool) = .init(false),
    failed: ?anyerror = null,
    thread: std.Thread = undefined,

    fn start(self: *ReadsEngine) !void {
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *ReadsEngine) void {
        self.is_stopped.store(true, .release);
        self.thread.join();
        sys.close(self.listen_fd);
    }

    fn serve(self: *ReadsEngine) void {
        while (!self.is_stopped.load(.acquire)) self.serveNext() catch |err| {
            self.failed = err;
            return;
        };
    }

    fn serveNext(self: *ReadsEngine) !void {
        if (!try io.socket.pollReadable(self.listen_fd, 20)) return;
        const fd = (try io.socket.acceptNext(self.listen_fd)) orelse return;
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        const buf = try gpa.create(io.socket.FrameBuf);
        defer gpa.destroy(buf);
        const asked = try gpa.create(api.Read);
        defer gpa.destroy(asked);
        const reply = try gpa.create(api.ReplyBody);
        defer gpa.destroy(reply);
        while (true) {
            var count: u64 = 0;
            const msg = switch (io.socket.readFrame(fd, buf, &count)) {
                .message => |m| m,
                .closed, .bad, .refuse => return,
            };
            switch (msg.header.kind) {
                .hello => {
                    const w: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(0xfa4e), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
                    try io.socket.sendMessage(fd, buf, .welcome, 0, 0, &io.socket.no_nonce, &w);
                },
                .register => {
                    const r: api.Registered = .{ .session = @fromBackingInt(1) };
                    try io.socket.sendMessage(fd, buf, .registered, 1, 0, &io.socket.no_nonce, &r);
                },
                .read => {
                    try io.socket.decodeBody(.read, &msg, asked);
                    reply.* = .{ .read = undefined };
                    self.answer(asked, &reply.read);
                    // A client that takes no more of an answer closes the connection.
                    io.socket.sendMessage(fd, buf, .reply, 0, 0, &io.socket.no_nonce, reply) catch return;
                },
                else => return error.UnexpectedKind,
            }
        }
    }
};

/// An allocator that knows every block that is out, and what the block at `watched` held as it was freed.
const BlocksHeld = struct {
    mutex: sys.Mutex = .{},
    blocks: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    watched: usize = 0,
    freed_as: enum { not_freed, zeroes, other } = .not_freed,

    fn allocator(b: *BlocksHeld) std.mem.Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn deinit(b: *BlocksHeld) void {
        b.blocks.deinit(std.heap.smp_allocator);
    }

    fn of(ctx: *anyopaque) *BlocksHeld {
        return @ptrCast(@alignCast(ctx));
    }

    /// How many of the blocks that are out hold `needle`.
    fn holding(b: *BlocksHeld, needle: []const u8) usize {
        b.mutex.lock();
        defer b.mutex.unlock();
        var n: usize = 0;
        var it = b.blocks.iterator();
        while (it.next()) |e| {
            const p: [*]const u8 = @ptrFromInt(e.key_ptr.*);
            if (std.mem.indexOf(u8, p[0..e.value_ptr.*], needle) != null) n += 1;
        }
        return n;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const b = of(ctx);
        const p = gpa.rawAlloc(len, alignment, ra) orelse return null;
        b.mutex.lock();
        defer b.mutex.unlock();
        b.blocks.put(std.heap.smp_allocator, @intFromPtr(p), len) catch @panic("no memory for a test's table");
        return p;
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const b = of(ctx);
        {
            b.mutex.lock();
            defer b.mutex.unlock();
            if (@intFromPtr(memory.ptr) == b.watched) {
                b.freed_as = if (std.mem.allEqual(u8, memory, 0)) .zeroes else .other;
                b.watched = 0;
            }
            _ = b.blocks.remove(@intFromPtr(memory.ptr));
        }
        gpa.rawFree(memory, alignment, ra);
    }
};

const held_key = "PREVIEW-KEY-7781";

fn answerKey(_: *const api.Read, reply: *api.ReadReply) void {
    reply.* = .{ .ports_preview_key = .{ .key = api.PreviewKeyText.init(held_key) catch unreachable } };
}

test "the key of a preview is in no memory of the library once its buffer is freed, and every buffer is freed as zeroes" {
    var held: BlocksHeld = .{};
    defer held.deinit();
    var tmp = try support.TmpDir.make("c-key");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: ReadsEngine = .{ .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())), .answer = answerKey };
    try engine_at.start();
    defer engine_at.stop();
    ravine.useAllocator(held.allocator());
    defer ravine.useAllocator(null);
    {
        try expectOk(ravine.ravine_client_init());
        defer _ = ravine.ravine_client_deinit();
        var cl: ravine.RavineClient = 0;
        try expectOk(ravine.ravine_client_open(str(tmp.path()), &cl));
        defer _ = ravine.ravine_client_close(cl);
        var out: ravine.RavineBuf = undefined;
        try expectOk(ravine.ravine_ports_preview_key(cl, 3, &out));
        try expectHolds(bufText(&out), "\"kind\":\"key\",\"data\":\"" ++ held_key ++ "\"");
        // The caller's buffer alone has it: not the connection's, nor the reply it was read into.
        try testing.expectEqual(1, held.holding(held_key));
        held.watched = @intFromPtr(out.ptr.?);
        try expectOk(ravine.ravine_buf_free(&out));
        try testing.expectEqual(.zeroes, held.freed_as);
        try testing.expectEqual(0, held.holding(held_key));
        // An empty buffer, and one freed already, are freed as before.
        try expectOk(ravine.ravine_buf_free(&out));
    }
    // A buffer of a call that needs no library started.
    held.freed_as = .not_freed;
    var info: ravine.RavineBuf = undefined;
    try expectOk(ravine.ravine_version_info(&info));
    held.watched = @intFromPtr(info.ptr.?);
    try expectOk(ravine.ravine_buf_free(&info));
    try testing.expectEqual(.zeroes, held.freed_as);
    // A buffer the caller left to the stop of the library.
    held.freed_as = .not_freed;
    try expectOk(ravine.ravine_client_init());
    var cl: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &cl));
    var left: ravine.RavineBuf = undefined;
    try expectOk(ravine.ravine_ports_preview_key(cl, 3, &left));
    held.watched = @intFromPtr(left.ptr.?);
    try expectOk(ravine.ravine_client_close(cl));
    try testing.expectEqual(@backingInt(ravine.Code.left_open), ravine.ravine_client_deinit().code);
    try testing.expectEqual(.zeroes, held.freed_as);
}

/// The bytes of JSON one page of `answerDiff` comes to, at least: each byte of a path is written as six.
const diff_page_json = 48 * api.Path.capacity * "\\u0001".len;
const diff_pages_over = api.answer_size_max / diff_page_json + 1;

/// A diff of computer 1 of one page, and of any other of more pages than an answer may hold.
fn answerDiff(asked: *const api.Read, reply: *api.ReadReply) void {
    const pages: usize = if (@backingInt(asked.call.checkpoints.diff.computer) == 1) 1 else diff_pages_over;
    reply.* = .{ .checkpoints_diff = .{ .rows = .{}, .next = null } };
    const list = &reply.checkpoints_diff;
    const after = asked.call.checkpoints.diff.after;
    // An engine that cannot say what its record is missing answers with rows.
    if (after == api.diff_gaps) return;
    const page = after orelse 0;
    const row: api.DiffRow = .{ .path = api.Path.init(&@as([api.Path.capacity]u8, @splat(1))) catch unreachable, .kind = .added, .size_before = null, .size_after = null };
    for (0..48) |_| list.rows.append(row) catch unreachable;
    if (page + 1 < pages) list.next = page + 1;
}

test "a list whose pages hold more than an answer may ends with RAVINE_PROTOCOL_VIOLATION and hands out nothing" {
    try begin();
    defer endChecked();
    var tmp = try support.TmpDir.make("c-pages");
    defer tmp.remove();
    var pbuf: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&pbuf, "run"));
    var engine_at: ReadsEngine = .{ .listen_fd = try io.socket.listen(try loop.datadir.socketPathOf(&pbuf, tmp.path())), .answer = answerDiff };
    try engine_at.start();
    defer engine_at.stop();
    var cl: ravine.RavineClient = 0;
    try expectOk(ravine.ravine_client_open(str(tmp.path()), &cl));
    defer _ = ravine.ravine_client_close(cl);
    var out: ravine.RavineBuf = undefined;
    try expectOk(ravine.ravine_checkpoints_diff(cl, 1, 1, 2, &out));
    try testing.expect(out.len > diff_page_json);
    try expectOk(ravine.ravine_buf_free(&out));
    var st = ravine.ravine_checkpoints_diff(cl, 2, 1, 2, &out);
    defer _ = ravine.ravine_buf_free(&st.message);
    defer _ = ravine.ravine_buf_free(&out);
    try testing.expectEqual(@backingInt(ravine.Code.protocol_violation), st.code);
    try testing.expectEqual(0, out.len);
}
