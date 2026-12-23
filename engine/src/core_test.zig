//! Tests of the core, through its one way in. They live outside `core/` so the source check
//! reads only what ships.

const std = @import("std");
const api = @import("protocol/api.zig");
const core = @import("core/core.zig");

const ids = core.ids;
const input = core.input;
const events = core.events;
const codec = core.codec;
const limits = core.limits;
const projection = core.projection;
const State = core.State;
const testing = std.testing;

const secret_key: [32]u8 = @splat(7);

const Harness = struct {
    state: *State,
    follower: *projection.Follower,
    out: core.Outputs = .{},
    /// The input applied last, as its slot of the log holds it.
    last: input.Body = undefined,
    buf: [8192]u8 = undefined,
    sealed_buf: [8192]u8 = undefined,

    fn init() !Harness {
        const state = try testing.allocator.create(State);
        state.init(ids.make(ids.HistoryId, 7));
        const follower = try testing.allocator.create(projection.Follower);
        follower.reset(state);
        return .{ .state = state, .follower = follower };
    }

    fn deinit(h: *Harness) void {
        testing.allocator.destroy(h.state);
        testing.allocator.destroy(h.follower);
    }

    /// Applies one input, and holds the state it leaves to every invariant.
    fn run(h: *Harness, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        h.last = in.body;
        const before = core.invariants.marksOf(h.state);
        try core.apply(h.state, &in, &h.out);
        try h.state.check();
        try core.invariants.checkFollows(&before, h.state);
    }

    fn register(h: *Harness) !ids.SessionId {
        try h.run(.{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } });
        return switch (h.out.answer.?) {
            .registered => |id| id,
            .reply => error.TestUnexpectedResult,
        };
    }

    fn call(h: *Harness, session: ids.SessionId, number: u64, c: api.MutationCall) !api.Reply {
        return h.callAs(.host, h.state.history, session, number, c);
    }

    fn callAs(h: *Harness, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: api.MutationCall) !api.Reply {
        return h.callSealed(origin, history, session, number, c, 0);
    }

    /// An extension's install or enable, sealed with the count of the parts staged for it.
    fn callStaged(h: *Harness, session: ids.SessionId, number: u64, c: api.MutationCall, staged: u16) !api.Reply {
        return h.callSealed(.host, h.state.history, session, number, c, staged);
    }

    fn callSealed(h: *Harness, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: api.MutationCall, staged: u16) !api.Reply {
        const request: api.Request = .{ .history = history, .call = c };
        const body = try api.encodeToBuffer(api.Request, &request, &h.buf);
        const head = header(.request, ids.raw(session), number, body);
        // The transport seals the body; only the sealed body reaches the core.
        const scratch = try testing.allocator.create(api.Request);
        defer testing.allocator.destroy(scratch);
        const sealed = try api.seal(&secret_key, head, body, &h.sealed_buf, scratch, staged);
        try h.run(.{ .frame = .{ .origin = origin, .header = head, .sealed = sealed.body } });
        return switch (h.out.answer.?) {
            .reply => |r| r,
            .registered => error.TestUnexpectedResult,
        };
    }

    fn lastEffect(h: *Harness) core.EffectRow {
        return h.out.effects.constSlice()[0];
    }

    fn finish(h: *Harness, row: core.EffectRow, outcome: core.effects.DriverOutcome) !void {
        try h.run(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
    }

    fn driverOk(h: *Harness) !void {
        try h.finish(h.lastEffect(), .ok);
    }

    /// Brings the client up to date, one event at a time, and checks its view equals the
    /// engine's state.
    fn follow(h: *Harness) !void {
        var batch: events.Batch = undefined;
        while (h.follower.view().seq != h.state.lastEvent()) {
            switch (events.read(.none, &h.state.ring, h.state.history, h.follower.view().history, h.follower.view().seq, &batch)) {
                .events => for (batch.constSlice()) |*record| try h.follower.receive(h.state.history, record),
                .resync => h.follower.reset(h.state),
            }
        }
        const fresh = try testing.allocator.create(projection.Projection);
        defer testing.allocator.destroy(fresh);
        fresh.fill(h.state);
        try fresh.check();
        try h.follower.view().check();
        try testing.expectEqualSlices(u8, &projection.digest(fresh), &projection.digest(h.follower.view()));
    }

    fn digest(h: *const Harness) [32]u8 {
        return api.digest(State, h.state);
    }
};

fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
    return .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
    };
}

fn acceptedOf(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    };
}

fn refused(code: api.ErrorCode) api.Reply {
    return .{ .refused = code };
}

fn setupCall(name: []const u8) !api.MutationCall {
    return .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } } };
}

fn hostCall(comptime action: enum { allow, revoke, read, unread }, computer: ids.ComputerId, host: []const u8) !api.MutationCall {
    const change: api.HostChange = .{ .computer = computer, .host = try api.Host.init(host) };
    return .{ .network = switch (action) {
        .allow => .{ .allow_host = change },
        .revoke => .{ .revoke_host = change },
        .read => .{ .read_host = change },
        .unread => .{ .unread_host = change },
    } };
}

fn secretAdd(name: []const u8, host: []const u8, value: []const u8) !api.MutationCall {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{
        .name = try api.SecretName.init(name),
        .allowed_hosts = hosts,
        .value = try api.SecretValue.init(value),
    } } };
}

/// A harness with a session and one computer set up.
fn withComputer(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64 } {
    const s = try h.register();
    const base = (try acceptedOf(try h.call(s, 1, try setupCall("main")))).computer.computer;
    try h.driverOk();
    return .{ .session = s, .base = base, .next = 2 };
}

/// A computer set up and started: its helper is of generation 1, and programs inside it may ask
/// for links.
fn withRunning(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64 } {
    const m = try withComputer(h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    return .{ .session = m.session, .base = m.base, .next = m.next + 1 };
}

/// A link a program inside `computer`'s helper of generation 1 asked to open.
fn asked(computer: ids.ComputerId, url: []const u8) !input.Raw {
    return askedGen(computer, 1, url);
}

fn askedGen(computer: ids.ComputerId, helper_gen: u32, url: []const u8) !input.Raw {
    return .{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = helper_gen, .url = try api.Url.init(url) } } };
}

// ---------------------------------------------------------------------------------------------
// Sessions and callers
// ---------------------------------------------------------------------------------------------

test "a call runs once, its repeat changes nothing, and a client follows every change" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    try h.follow();

    const first = try acceptedOf(try h.call(s, 1, try setupCall("main")));
    const base = first.computer.computer;
    const setup_effect = h.lastEffect();
    try h.follow();

    // The reply is lost; the caller repeats the call while the operation is still under way.
    const before_seq = h.state.ring.last;
    const before = h.digest();
    try testing.expectEqualDeep(api.Reply{ .accepted = first }, try h.call(s, 1, try setupCall("main")));
    try testing.expect(!h.out.changed);
    try testing.expectEqual(@as(u16, 0), h.out.effects.len);
    try testing.expectEqual(before_seq, h.state.ring.last);
    try testing.expectEqualSlices(u8, &before, &h.digest());

    // The same number with other content, and a number past the next, are refused.
    try testing.expectEqual(refused(.content_differs), try h.call(s, 1, try setupCall("other")));
    try testing.expectEqual(refused(.invalid_input), try h.call(s, 3, try setupCall("other")));
    try testing.expectEqualSlices(u8, &before, &h.digest());

    try h.finish(setup_effect, .ok);
    try h.follow();
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = base } } };
    _ = try acceptedOf(try h.call(s, 2, start));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(refused(.number_too_low), try h.call(s, 1, try setupCall("main")));
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);

    // A refused call is answered, numbered, and kept for its repeat.
    try testing.expectEqual(refused(.invalid_state), try h.call(s, 3, start));
    try testing.expectEqual(refused(.invalid_state), try h.call(s, 3, start));
    try h.follow();

    // A stale driver result changes nothing.
    try h.finish(setup_effect, .ok);
    try testing.expect(!h.out.changed);
}

test "a call from inside a computer never reads or uses a session of your Mac" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = m.base } } };
    const before = h.digest();

    // Replaying the host's last number does not hand out its cached reply.
    try testing.expectEqual(refused(.not_allowed), try h.callAs(.computer, h.state.history, m.session, 1, try setupCall("main")));
    // Taking the host's next number does not consume it.
    try testing.expectEqual(refused(.not_allowed), try h.callAs(.computer, h.state.history, m.session, 2, start));
    try testing.expect(!h.out.changed);
    try testing.expectEqualSlices(u8, &before, &h.digest());
    // The host's next number is still free.
    _ = try acceptedOf(try h.call(m.session, 2, start));

    // A computer cannot register either.
    try h.run(.{ .frame = .{ .origin = .computer, .header = header(.register, 0, 0, ""), .sealed = "" } });
    try testing.expectEqual(refused(.not_allowed), h.out.answer.?.reply);
}

test "a session of an older history is evicted, never taken for the new history's session" {
    var h = try Harness.init();
    defer h.deinit();
    const old = try h.register();
    _ = try acceptedOf(try h.call(old, 1, try setupCall("main")));
    const old_history = h.state.history;

    // The engine is rebuilt; its first session has the same id as the old one.
    h.state.init(ids.make(ids.HistoryId, 8));
    const fresh = try h.register();
    try testing.expectEqual(old, fresh);
    const before = h.digest();
    try testing.expectEqual(refused(.session_evicted), try h.callAs(.host, old_history, old, 1, try setupCall("main")));
    try testing.expectEqualSlices(u8, &before, &h.digest());
    _ = try acceptedOf(try h.call(fresh, 1, try setupCall("main")));
}

test "a repeated secrets.add with another value is refused as content_differs" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const added = try acceptedOf(try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_first")));
    try testing.expectEqualStrings("github", added.secret.name.slice());
    try testing.expectEqual(@as(u16, 1), added.secret.allowed_hosts.len);
    try testing.expectEqualDeep(api.Reply{ .accepted = added }, try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_first")));
    try testing.expectEqual(refused(.content_differs), try h.call(s, 1, try secretAdd("github", "api.github.com", "ghp_other")));

    // Sealing hands the value to the transport, and the core only its digest.
    const request: api.Request = .{ .history = h.state.history, .call = try secretAdd("x", "pypi.org", "the-value-bytes") };
    const body = try api.encodeToBuffer(api.Request, &request, &h.buf);
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    const sealed = try api.seal(&secret_key, header(.request, ids.raw(s), 2, body), body, &h.sealed_buf, scratch, 0);
    try testing.expectEqualStrings("the-value-bytes", sealed.secret_value.?);
    try testing.expect(std.mem.indexOf(u8, sealed.body, "the-value-bytes") == null);
    // A body that was never sealed is refused, never read as a sealed one.
    try testing.expectError(error.InvalidInput, h.run(.{ .frame = .{ .origin = .host, .header = header(.request, ids.raw(s), 2, body), .sealed = body } }));

    // The value is in no saved byte of the core.
    const saved = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved);
    const bytes = try codec.encodeState(h.state, 1, saved);
    try testing.expect(std.mem.indexOf(u8, bytes, "ghp_first") == null);
}

// ---------------------------------------------------------------------------------------------
// Links, ports, secrets and hosts
// ---------------------------------------------------------------------------------------------

test "links, callback ports, secrets and hosts follow their events" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;

    const added = try acceptedOf(try h.call(s, 3, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    const attached = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{
        .secret = added.secret.secret,
        .computer = m.base,
        .env_var = try api.EnvVar.init("GITHUB_TOKEN"),
    } } }));
    try testing.expectEqualStrings("ravine-secret-0000000000000001", attached.attachment.placeholder.slice());
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(@as(u16, 1), h.state.attachments.len);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);
    // Each change took the next policy number, and the helper confirmed both.
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].policy_epoch);
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);

    // The callback port is read from the link's own `redirect_uri`.
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:50946/callback"));
    const link = h.state.links.items[0].id;
    try testing.expectEqual(@as(?u16, 50946), h.state.links.items[0].callback_port);
    const approved = try acceptedOf(try h.call(s, 6, .{ .links = .{ .approve = .{ .link = link } } }));
    // The browser comes back to the port of the `redirect_uri`, on your Mac.
    try testing.expectEqual(@as(u16, 50946), approved.link_callback.host_port);
    try testing.expectEqual(@as(u16, 50946), h.state.ports.items[0].guest_port);
    // The port is bound first; the link is opened only once it is.
    switch (h.lastEffect().effect) {
        .open_port => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    switch (h.lastEffect().effect) {
        .open_link => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    try h.follow();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = approved.link_callback.port } } });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    // You open a forward at the lowest port the engine gives; a callback opens only with its link.
    const forward = try acceptedOf(try h.call(s, 7, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(limits.host_port_first, forward.port.host_port);
    try h.driverOk();
    try testing.expectEqual(api.PortState.open, h.state.ports.items[0].state);
    try testing.expectEqual(api.PortGrantedBy.you, h.state.ports.items[0].granted_by);
    try testing.expectEqual(refused(.not_allowed), try h.call(s, 8, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 8080, .kind = .oneshot_callback } } }));

    // A link left unanswered expires with the clock, which the core asks for.
    try h.run(try asked(m.base, "https://example.com"));
    try testing.expectEqual(@as(?u64, limits.link_ttl_ns), h.out.deadline_awake_ns);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try h.follow();
}

test "a callback port that cannot be bound is bound again until its link's time passes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A8085%2Fcb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const first = h.lastEffect();
    try h.finish(first, .{ .failed = .port_busy });
    // The same operation binds again once its wait passed, with an effect of its own: the first
    // answer no longer finds anything.
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    try tickToDeadline(&h);
    const again = h.lastEffect();
    try testing.expect(again.id != first.id and again.op == first.op);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try h.finish(first, .ok);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    // Once the link's time passed, a failed bind ends the operation and the port.
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try h.finish(again, .{ .failed = .port_busy });
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a stop cancels its computer's links and closes its ports; an old helper's word is not heard" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://example.com/a"));
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[1].id } } }));
    try h.driverOk();
    try h.driverOk();
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    // The open port closes by an operation of its own, started with the stop, that must hold.
    try testing.expectEqual(api.PortState.closing, h.state.ports.items[0].state);
    try testing.expectEqual(@as(usize, 2), h.out.effects.len);
    const stop_row = h.out.effects.constSlice()[0];
    const close_row = h.out.effects.constSlice()[1];
    try testing.expect(h.state.operations.items[1].work.close_port.must);
    try h.finish(close_row, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.finish(stop_row, .ok);
    // A link asked by the helper of the run that ended is not kept, nor one of a stopped computer.
    try h.run(try asked(m.base, "https://example.com/b"));
    try testing.expect(!h.out.changed);
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u32, 2), h.state.computers.items[0].helper_gen);
    try h.run(try asked(m.base, "https://example.com/c"));
    try testing.expect(!h.out.changed);
    // The exit of the first helper says nothing of the second.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expect(!h.out.changed);
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    // The second's exit stops the computer.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 2 } } });
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    try h.follow();
}

test "a start that gave up leaves the computer not observed until its helper is seen gone" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(api.ComputerState.not_observed, h.state.computers.items[0].state);
    // Nothing is launched beside a helper that may live, and nothing reads its disk.
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try testing.expectEqual(refused(.computer_running), try h.call(m.session, m.next + 3, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    try h.follow();
}

test "a narrowing is in force from its call, and a failed driver never undoes it" {
    var h = try Harness.init();
    defer h.deinit();
    // A helper runs: a narrowing is asked of it until it applies it.
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, try hostCall(.revoke, m.base, "pypi.org")));
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[0].hosts.len);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[0].hosts.len);
    // The helper has not confirmed it, and it is asked again.
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].policy_epoch);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try tickToDeadline(&h);
    try h.driverOk();
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);
    _ = try acceptedOf(try h.call(s, 5, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try tickToDeadline(&h);
    try h.driverOk();
    // A widening is in force only once the helper applied it.
    _ = try acceptedOf(try h.call(s, 6, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .open } } }));
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[0].network_mode);
    try h.driverOk();
    try testing.expectEqual(api.NetworkMode.open, h.state.computers.items[0].network_mode);
    try testing.expectEqual(@as(u64, 4), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a secret is deleted once every helper that held it wiped it, asked again until then" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, 3, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    try testing.expectEqual(api.secretValueDigest(&secret_key, "ghp_secret_value"), h.state.secret_digests.items[0].value_digest);
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, .{ .secrets = .{ .delete = .{ .secret = added.secret.secret } } }));
    const first = h.lastEffect();
    try testing.expectEqual(@as(usize, 1), first.effect.delete_secret.holders.len);
    try h.finish(first, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 1), h.state.secrets.len);
    try tickToDeadline(&h);
    try testing.expect(h.lastEffect().id != first.id);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try testing.expectEqual(@as(u16, 0), h.state.secret_digests.len);
    try testing.expectEqual(@as(u16, 0), h.state.attachments.len);
    try h.follow();
}

test "a restore and a drop each take a checkpoint first, and swap or drop only once it is taken" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const cp = (try acceptedOf(try h.call(s, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    const save = h.lastEffect();
    try testing.expectEqual(api.CheckpointTrigger.before_restore, save.effect.create_checkpoint.trigger);
    // Nothing is forked of a computer being restored.
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, 4, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = save.effect.create_checkpoint.checkpoint, .name = try api.ComputerName.init("early") } } }));
    try h.finish(save, .ok);
    try testing.expectEqual(@as(?ids.CheckpointId, save.effect.create_checkpoint.checkpoint), h.state.computers.items[0].last_checkpoint);
    const swap = h.lastEffect();
    try testing.expectEqual(save.effect.create_checkpoint.checkpoint, swap.effect.restore_checkpoint.save);
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp), h.state.computers.items[0].last_checkpoint);
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);

    // A save that cannot be taken ends the restore, and nothing is swapped.
    _ = try acceptedOf(try h.call(s, 5, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    try h.finish(h.lastEffect(), .{ .failed = .disk_too_small });
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(?ids.CheckpointId, cp), h.state.computers.items[0].last_checkpoint);

    _ = try acceptedOf(try h.call(s, 6, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try testing.expectEqual(api.CheckpointTrigger.before_drop, h.lastEffect().effect.create_checkpoint.trigger);
    try h.driverOk();
    switch (h.lastEffect().effect) {
        .drop_computer => {},
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.computers.len);
    try h.follow();
}

test "a computer whose last checkpoint cannot be taken is dropped without it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const cp = (try acceptedOf(try h.call(s, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    // A log of an engine before this failure had a name says the save of a drop failed in other
    // words, and the computer stayed.
    for ([_]core.effects.DriverFailure{ .failed, .disk_too_small }, 3..) |failure, n| {
        _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
        try h.finish(h.lastEffect(), .{ .failed = failure });
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    }
    _ = try acceptedOf(try h.call(s, 5, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    const save = h.lastEffect();
    try h.finish(save, .{ .failed = .cannot_save });
    // The computer is not said to be at a checkpoint that was not taken, and nobody forks it.
    try testing.expectEqual(api.ComputerState.dropping, h.state.computers.items[0].state);
    try testing.expectEqual(@as(?ids.CheckpointId, cp), h.state.computers.items[0].last_checkpoint);
    try testing.expectEqual(save.effect.create_checkpoint.checkpoint, h.state.failed_checkpoints.items[h.state.failed_checkpoints.len - 1]);
    const dropped = h.lastEffect();
    try testing.expectEqual(m.base, dropped.effect.drop_computer.computer);
    try testing.expect(dropped.id != save.id);
    // Said again, the answer to the save changes nothing.
    try h.finish(save, .{ .failed = .cannot_save });
    try testing.expectEqual(api.ComputerState.dropping, h.state.computers.items[0].state);
    try h.finish(dropped, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.computers.len);
    const record = h.state.ring.get(h.state.ring.last).?;
    try testing.expectEqualDeep(api.OperationOutcome.done, record.event.operation_finished.outcome);
    try h.follow();
}

test "a callback port is held by one computer of your Mac at a time" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 4, .{ .checkpoints = .{ .fork = .{
        .computer = m.base,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("fork"),
    } } }))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .computers = .{ .start = .{ .computer = fork } } }));
    try h.driverOk();
    for ([_]ids.ComputerId{ m.base, fork }) |c| {
        try h.run(try asked(c, "https://accounts.example.com/auth?redirect_uri=http://localhost:50946/cb"));
    }
    _ = try acceptedOf(try h.call(m.session, 6, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, 7, .{ .links = .{ .approve = .{ .link = h.state.links.items[1].id } } }));
}

test "a sign-in's callback port is refused on a port a computer is granted as a service, while its grant or revoke is under way and once it is granted, and is taken once the revoke is done" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    var n = m.next;
    _ = try acceptedOf(try h.call(s, n, try grantCall(m.base, 11434, "ollama")));
    n += 1;
    const granting = h.lastEffect();
    try h.run(try asked(m.base, "https://auth.example.com/a?redirect_uri=http://127.0.0.1:11434/cb"));
    const link = h.state.links.items[0].id;
    // The grant is under way.
    try testing.expectEqual(refused(.port_busy), try h.call(s, n, .{ .links = .{ .approve = .{ .link = link } } }));
    n += 1;
    try h.finish(granting, .ok);
    // The grant is in the row.
    try testing.expectEqual(refused(.port_busy), try h.call(s, n, .{ .links = .{ .approve = .{ .link = link } } }));
    n += 1;
    try testing.expectEqual(@as(usize, 1), h.state.links.len);
    try testing.expectEqual(@as(usize, 0), h.state.ports.len);
    // The revoke is out of the row at once, and still under way until the helper cut the calls.
    _ = try acceptedOf(try h.call(s, n, revokeCall(m.base, 11434)));
    n += 1;
    const revoking = h.lastEffect();
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[state_index(&h, m.base)].services.len);
    try testing.expectEqual(refused(.port_busy), try h.call(s, n, .{ .links = .{ .approve = .{ .link = link } } }));
    n += 1;
    try h.finish(revoking, .ok);
    _ = try acceptedOf(try h.call(s, n, .{ .links = .{ .approve = .{ .link = link } } }));
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
    try testing.expectEqual(@as(u16, 11434), h.state.ports.items[0].host_port);
}

test "a one-shot port that finishes before its opening is answered closes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
    const opened = try acceptedOf(try h.call(m.session, 3, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const open_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = opened.link_callback.port } } });
    try testing.expect(h.out.changed);
    try h.finish(open_effect, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();

    // During a close, a finished port that fails to close still closes.
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
    const again = try acceptedOf(try h.call(m.session, 4, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.driverOk();
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .ports = .{ .close = .{ .port = again.link_callback.port } } }));
    const close_effect = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = again.link_callback.port } } });
    try h.finish(close_effect, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "effects under way on the same thing are refused, and their room is kept" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    var n: u64 = 2;

    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, m.base, "pypi.org")));
    n += 1;
    const allow_effect = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.revoke, m.base, "pypi.org")));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.allow, m.base, "pypi.org")));
    n += 1;
    _ = try acceptedOf(try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .open } } }));
    n += 1;

    // A fork with something under way is not dropped.
    _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    n += 1;
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("f") } } }))).computer.computer;
    n += 1;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, fork, "crates.io")));
    n += 1;
    const fork_allow = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = fork } } }));
    n += 1;
    try h.finish(fork_allow, .ok);
    _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = fork } } }));
    n += 1;

    // Secrets: attach and detach of one pair, and a delete, never race.
    const secret = (try acceptedOf(try h.call(s, n, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    n += 1;
    const attach: api.MutationCall = .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } };
    _ = try acceptedOf(try h.call(s, n, attach));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.base } } }));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    n += 1;
    const other = (try acceptedOf(try h.call(s, n, try secretAdd("other", "pypi.org", "v")))).secret.secret;
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .secrets = .{ .attach = .{ .secret = other, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } }));
    n += 1;

    // The first allow ends, but the closing asked after it passed it: its host stays out.
    try h.finish(allow_effect, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[0].hosts.len);
    try h.follow();
}

test "a second widening of a computer's policy waits for the one under way, and a narrowing never does" {
    // Each change of policy is written to the helper whole, from the hosts the computer has: a
    // widening asked while another is under way would write a policy without the first.
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    var n: u64 = m.next;
    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, m.base, "pypi.org")));
    n += 1;
    const allow = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.read, m.base, "crates.io")));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try hostCall(.allow, m.base, "crates.io")));
    n += 1;
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .open } } }));
    n += 1;
    // Another computer's policy is its own.
    const other = (try acceptedOf(try h.call(s, n, try setupCall("other")))).computer.computer;
    n += 1;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, n, try hostCall(.read, other, "crates.io")));
    n += 1;
    try h.driverOk();
    // Narrowings are wanted from their call on, whatever is under way.
    _ = try acceptedOf(try h.call(s, n, try hostCall(.unread, other, "crates.io")));
    n += 1;
    _ = try acceptedOf(try h.call(s, n, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    n += 1;
    // Once the first widening ends, the next is taken.
    try h.finish(allow, .ok);
    _ = try acceptedOf(try h.call(s, n, try hostCall(.read, m.base, "crates.io")));
    try h.follow();
}

test "a widening a narrowing passed while it was under way is never taken in, in either order" {
    // The narrowing's policy is built from the hosts the computer has, without the host still
    // being allowed: whichever the helper applies last, it ends without that host.
    for ([_]bool{ true, false }) |widening_first| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const s = m.session;
        var n: u64 = m.next;
        _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, m.base, "crates.io")));
        n += 1;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, n, try hostCall(.read, m.base, "pypi.org")));
        n += 1;
        const read = h.lastEffect();
        _ = try acceptedOf(try h.call(s, n, try hostCall(.revoke, m.base, "crates.io")));
        n += 1;
        const revoke = h.lastEffect();
        if (widening_first) {
            try h.finish(read, .ok);
            try h.finish(revoke, .ok);
        } else {
            try h.finish(revoke, .ok);
            try h.finish(read, .ok);
        }
        const c = &h.state.computers.items[0];
        try testing.expectEqual(@as(u16, 0), c.read_hosts.len);
        try testing.expectEqual(@as(u16, 0), c.hosts.len);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        try h.follow();
        // The next read is taken in as asked.
        _ = try acceptedOf(try h.call(s, n, try hostCall(.read, m.base, "pypi.org")));
        try h.driverOk();
        try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].read_hosts.len);
    }
}

test "a start launched while a widening is under way is given the policy without it, numbered below it" {
    // The helper launched reads its policy whole from the lease: numbered as the widening, it
    // would take the widening's own policy later as one it already holds.
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, m.next, try hostCall(.read, m.base, "pypi.org")));
    const read = h.lastEffect();
    const epoch = read.effect.read_host.epoch;
    try testing.expectEqual(epoch - 1, h.state.rowPolicyEpoch(m.base));
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    try testing.expectEqual(epoch - 1, start.effect.start_computer.policy_epoch);
    try h.finish(start, .ok);
    // The start confirmed what it read, not the read still under way.
    try testing.expectEqual(epoch - 1, h.state.computers.items[0].acked_epoch);
    try h.finish(read, .ok);
    try testing.expectEqual(epoch, h.state.computers.items[0].acked_epoch);
    try testing.expectEqual(epoch, h.state.rowPolicyEpoch(m.base));
    try h.follow();
}

test "a detach asked while a widening is under way never keeps the widening out, in either order" {
    // A detach takes a secret out and leaves the policy as it is: the helper and the lease take
    // the widening whichever comes first, so the row does too.
    for ([_]bool{ true, false }) |widening_first| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const s = m.session;
        var n: u64 = m.next;
        const secret = (try acceptedOf(try h.call(s, n, try secretAdd("tok", "api.github.com", "v-1")))).secret.secret;
        n += 1;
        _ = try acceptedOf(try h.call(s, n, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOK") } } }));
        n += 1;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, n, try hostCall(.read, m.base, "pypi.org")));
        n += 1;
        const read = h.lastEffect();
        _ = try acceptedOf(try h.call(s, n, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.base } } }));
        n += 1;
        const detach = h.lastEffect();
        if (widening_first) {
            try h.finish(read, .ok);
            try h.finish(detach, .ok);
        } else {
            try h.finish(detach, .ok);
            try h.finish(read, .ok);
        }
        const c = &h.state.computers.items[0];
        try testing.expectEqual(@as(u16, 1), c.read_hosts.len);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        try h.follow();
    }
}

test "hosts being allowed count against the table before the driver answers" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    var n: u64 = 2;
    var name: [16]u8 = undefined;
    // One widening of a computer is under way at a time: the last host is still being allowed
    // when one more is asked for, which waits; once it is in, the table has no room left.
    for (0..limits.allowed_hosts_per_computer) |i| {
        _ = try acceptedOf(try h.call(m.session, n, try hostCall(.allow, m.base, try std.fmt.bufPrint(&name, "h{d}.example.com", .{i}))));
        n += 1;
        if (i < limits.allowed_hosts_per_computer - 1) try h.driverOk();
    }
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try testing.expectEqual(refused(.operation_under_way), try h.call(m.session, n, try hostCall(.allow, m.base, "one-more.example.com")));
    n += 1;
    // The allow under way completes: room was kept for it.
    try h.finish(h.state.operations.items[0].effectRow(), .ok);
    try testing.expectEqual(@as(u16, limits.allowed_hosts_per_computer), h.state.computers.items[0].hosts.len);
    try testing.expectEqual(refused(.table_full), try h.call(m.session, n, try hostCall(.allow, m.base, "one-more.example.com")));
    try h.follow();
}

test "a checkpoint that failed or is still being made is never restored or forked" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const cp = (try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    const create = h.lastEffect();
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp, .name = try api.ComputerName.init("f") } } }));
    try h.finish(create, .{ .failed = .disk_too_small });
    // The failure carries its name.
    const record = h.state.ring.get(h.state.ring.last).?;
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .disk_too_small }, record.event.operation_finished.outcome);
    try testing.expectEqual(refused(.unknown_checkpoint), try h.call(m.session, 4, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Events and following
// ---------------------------------------------------------------------------------------------

test "a client applies an input's events only once they have all arrived" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    try h.follow();
    var hosts: api.SecretHosts = .{};
    for ([_][]const u8{ "a.example.com", "b.example.com", "c.example.com" }) |host| try hosts.append(try api.Host.init(host));
    _ = try acceptedOf(try h.call(s, 1, .{ .secrets = .{ .add = .{ .name = try api.SecretName.init("s"), .allowed_hosts = hosts, .value = try api.SecretValue.init("v") } } }));
    try testing.expectEqual(@as(u64, 3), h.out.events.?.last - h.out.events.?.first);

    var batch: events.Batch = undefined;
    try testing.expectEqual(events.Read.events, events.read(.none, &h.state.ring, h.state.history, h.follower.view().history, h.follower.view().seq, &batch));
    const before = projection.digest(h.follower.view());
    for (batch.constSlice()[0..3]) |*record| {
        try h.follower.receive(h.state.history, record);
        // Part of an input is never shown.
        try testing.expectEqualSlices(u8, &before, &projection.digest(h.follower.view()));
    }
    try h.follower.receive(h.state.history, &batch.constSlice()[3]);
    try testing.expectEqual(@as(u16, 3), h.follower.view().secrets.items[0].hosts.len);

    // A gap, or another history, is refused.
    try testing.expectError(error.Gap, h.follower.receive(h.state.history, &batch.constSlice()[3]));
    try testing.expectError(error.HistoryMismatch, h.follower.receive(ids.make(ids.HistoryId, 99), &batch.constSlice()[0]));

    // A read from inside an input starts again from the whole state.
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, h.state.history, h.state.history, ids.make(ids.EventSeq, h.state.ring.last - 1), &batch));
}

test "a tick expires at most one message of links, and asks for the clock again" {
    var h = try Harness.init();
    defer h.deinit();
    // Each computer has its share of pending links: enough computers run to fill the table.
    const s = try h.register();
    var n: u64 = 1;
    for (0..(limits.links + limits.links_per_computer - 1) / limits.links_per_computer) |i| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "c{d}", .{i});
        const c = (try acceptedOf(try h.call(s, n, try setupCall(name)))).computer.computer;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, n + 1, .{ .computers = .{ .start = .{ .computer = c } } }));
        try h.driverOk();
        n += 2;
        for (0..limits.links_per_computer) |_| try h.run(try asked(c, "https://example.com"));
    }
    try testing.expectEqual(@as(u16, limits.links), h.state.links.len);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try testing.expectEqual(@as(u64, limits.link_expiries_per_tick), h.out.events.?.last - h.out.events.?.first + 1);
    try testing.expectEqual(@as(?u64, limits.link_ttl_ns), h.out.deadline_awake_ns);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } });
    try testing.expect(h.out.changed);
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(?u64, null), h.out.deadline_awake_ns);
    try h.follow();
}

test "a read of the ring never hands out a hole" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var number: u64 = 1;
    while (h.state.ring.last < limits.events + 10) : (number += 1) {
        _ = try h.call(s, number, .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 99) } } });
    }
    var batch: events.Batch = undefined;
    const history = h.state.history;
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, 1), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, ids.make(ids.HistoryId, 8), h.state.lastEvent(), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, h.state.ring.last + 1), &batch));
    const oldest = h.state.ring.oldest();
    try testing.expectEqual(events.Read.events, events.read(.none, &h.state.ring, history, history, ids.make(ids.EventSeq, oldest), &batch));
    try testing.expectEqual(oldest + 1, ids.raw(batch.items[0].seq));
}

// ---------------------------------------------------------------------------------------------
// The saved state and the log
// ---------------------------------------------------------------------------------------------

const Log = struct {
    slots: [6][limits.log_slot_size]u8 = undefined,
    used: [6][]u8 = undefined,
    len: usize = 0,

    fn write(log: *Log, h: *Harness, save: u64, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        try core.apply(h.state, &in, &h.out);
        log.used[log.len] = try codec.encodeSlot(.{ .input = h.state.last_input, .save = save, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &in.body, h.out.by_new_rule, &log.slots[log.len]);
        log.len += 1;
    }

    fn view(log: *Log) []const []const u8 {
        return log.used[0..log.len];
    }
};

test "a saved state and its log replay to the same state, over the slots of older saves" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);

    // Save 1, and three inputs after it.
    var log: Log = .{};
    const save1 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save1);
    const register: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
    for (0..3) |_| try log.write(&h, 1, register);
    const after_three = h.digest();
    const r1 = try codec.replay(.none, back, save1, log.view());
    try testing.expectEqual(@as(usize, 3), r1.applied);
    try testing.expectEqualSlices(u8, &after_three, &api.digest(State, back));

    // Save 2; the log starts again at its first slot, over the slots of save 1.
    const save2 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 2, saved_buf));
    defer testing.allocator.free(save2);
    log.len = 0;
    try log.write(&h, 2, register);
    const after_one = h.digest();
    log.len = 3;
    const r2 = try codec.replay(.none, back, save2, log.view());
    try testing.expectEqual(@as(usize, 1), r2.applied);
    try testing.expectEqualSlices(u8, &after_one, &api.digest(State, back));

    // A torn write at slot 1, over a slot of save 1, is dropped.
    var torn = log.slots[1];
    torn[60] ^= 0xff;
    log.used[1] = torn[0..log.used[1].len];
    const r3 = try codec.replay(.none, back, save2, log.view());
    try testing.expect(r3.dropped_torn_tail);
    try testing.expectEqualSlices(u8, &after_one, &api.digest(State, back));

    // A slot of save 2 after a hole is damage, not a tail.
    var later: [limits.log_slot_size]u8 = undefined;
    const later_in = try input.validate(&register);
    const later_used = try codec.encodeSlot(.{ .input = 9, .save = 2, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &later_in.body, false, &later);
    const holed = [_][]const u8{ log.used[0], torn[0..log.used[1].len], later_used };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &holed));
    const stale_then_current = [_][]const u8{ log.used[0], log.used[2], later_used };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &stale_then_current));
    // A slot of save 2 with the wrong number is damage.
    const wrong_number = [_][]const u8{later_used};
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save2, &wrong_number));
}

test "a report an older build logged and this one takes as nothing new replays, numbered as it was" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save);

    // Builds up to 0.1.0-preview.1 logged a request told again at the same awake time, and one
    // told to a full ask, as inputs of their own; this one changes nothing on either. An answer
    // to an effect they asked again and this one ended finds nothing of it.
    const told = try heldOf(m.base, gen, 1, "api.example.com", 0, 1);
    const late: input.Raw = .{ .driver = .{ .op = ids.make(ids.OperationId, h.state.next.operation - 1), .effect = ids.make(ids.EffectId, h.state.next.effect - 1), .outcome = .ok } };
    var log: Log = .{};
    try log.write(&h, 1, told);
    for ([_]input.Raw{ told, late }) |again| {
        const before = h.digest();
        const number = h.state.last_input;
        try h.run(again);
        try testing.expect(!h.out.changed);
        try testing.expectEqualSlices(u8, &before, &h.digest());
        h.state.last_input = number + 1;
        const in = try input.validate(&again);
        log.used[log.len] = try codec.encodeSlot(.{ .input = number + 1, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &in.body, h.out.by_new_rule, &log.slots[log.len]);
        log.len += 1;
    }
    try log.write(&h, 1, try heldOf(m.base, gen, 2, "api.example.com", 0, 1));
    const r = try codec.replay(.none, back, save, log.view());
    try testing.expectEqual(@as(usize, 4), r.applied);
    try testing.expectEqualSlices(u8, &h.digest(), &api.digest(State, back));

    // The clock is logged only when it moves something: a tick that does not is damage.
    log.len = 1;
    const tick: input.Body = .{ .clock = .{ .awake_ns = 0 } };
    log.used[1] = try codec.encodeSlot(.{ .input = h.state.last_input - 2, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &tick, false, &log.slots[1]);
    log.len = 2;
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save, log.view()));
}

test "a report that changes nothing is damage when it names what the state has not given out" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save = try codec.encodeState(h.state, 1, saved_buf);
    const next = &h.state.next;
    const no_computer = ids.make(ids.ComputerId, next.computer);
    const last_op = ids.make(ids.OperationId, next.operation - 1);
    const last_effect = ids.make(ids.EffectId, next.effect - 1);
    const slot: codec.Slot = .{ .input = h.state.last_input + 1, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 };

    const Told = struct { body: input.Body, given_out: bool };
    for (&[_]Told{
        .{ .body = .{ .driver = .{ .op = last_op, .effect = last_effect, .outcome = .ok } }, .given_out = true },
        .{ .body = .{ .driver = .{ .op = ids.make(ids.OperationId, next.operation), .effect = last_effect, .outcome = .ok } }, .given_out = false },
        .{ .body = .{ .driver = .{ .op = last_op, .effect = ids.make(ids.EffectId, next.effect), .outcome = .ok } }, .given_out = false },
        .{ .body = .{ .observation = .{ .held = (try heldOf(m.base, gen, 1, "api.example.com", 0, 1)).observation.held } }, .given_out = true },
        .{ .body = .{ .observation = .{ .helper_listening = .{ .computer = no_computer, .helper_gen = 1 } } }, .given_out = false },
        .{ .body = .{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = gen + 1 } } }, .given_out = false },
        .{ .body = .{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen + 1, .fingerprint = @splat(1), .how = .limit } } }, .given_out = false },
        .{ .body = .{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = h.state.next_ask_line } } }, .given_out = false },
        .{ .body = .{ .observation = .{ .port_finished = .{ .port = ids.make(ids.PortId, next.port) } } }, .given_out = false },
    }) |*told| {
        var bytes: [limits.log_slot_size]u8 = undefined;
        const written = try codec.encodeSlot(slot, &told.body, false, &bytes);
        const replayed = codec.replay(.none, back, save, &.{written});
        if (told.given_out) {
            try testing.expectEqual(@as(usize, 1), (try replayed).applied);
            try testing.expectEqual(slot.input, back.last_input);
        } else try testing.expectError(error.LogDamaged, replayed);
    }
}

// The builds before refuse, as damaged, a log with a held request whose host, method or path no rule
// can name. In the newest format, the store empties the log of it at once (`Store.saveIfDue`).
test "a held request no rule can name is a slot of the newest format, and one in an older format still reads" {
    for ([_]struct { host: []const u8 = "api.example.com", method: []const u8 = "GET", path: []const u8 = "/v1/x", format: u16 }{
        .{ .format = codec.slot_format_plain },
        .{ .method = "", .path = "", .format = codec.slot_format_plain },
        .{ .host = "my_app.example.com", .method = "", .path = "", .format = codec.slot_format_version },
        .{ .method = "patch", .format = codec.slot_format_version },
        .{ .path = "/search?q=\"a\"", .format = codec.slot_format_version },
    }) |k| {
        errdefer std.debug.print("host {s}, method {s}, path {s}\n", .{ k.host, k.method, k.path });
        var raw = try heldOf(ids.make(ids.ComputerId, 1), 1, 9, k.host, 0, 1);
        raw.observation.held.method = try api.RuleMethod.init(k.method);
        raw.observation.held.path = try api.RulePath.init(k.path);
        const in = try input.validate(&raw);
        try testing.expectEqual(k.format, codec.slotFormatOf(&in.body, false));
        var bytes: [limits.log_slot_size]u8 = undefined;
        const slot = try codec.encodeSlot(.{ .input = 1, .save = 1, .history = ids.make(ids.HistoryId, 7), .wall_ns = 0, .awake_ns = 0 }, &in.body, false, &bytes);
        var body: input.Body = undefined;
        for ([_]u16{ k.format, 8, 7 }) |format| {
            std.mem.writeInt(u16, slot[32..34], format, .little);
            codec.resealSlot(slot);
            try testing.expectEqual(format, (try codec.decodeSlot(slot, &body)).format_version);
            _ = try input.fromLog(&body);
        }
    }
    // A call to a service names no host, and every build reads it.
    var call = try heldOf(ids.make(ids.ComputerId, 1), 1, 9, "", 0, 1);
    call.observation.held.port = 0;
    call.observation.held.service = 11434;
    try testing.expectEqual(codec.slot_format_plain, codec.slotFormatOf(&(try input.validate(&call)).body, false));
}

fn operationOf(h: *const Harness, id: ids.OperationId) ?*const core.Operation {
    for (h.state.operations.constSlice()) |*op| {
        if (op.id == id) return op;
    }
    return null;
}

// Two callback ports are open and their time passes at the clock that also passes the wait of two
// binds asked again, whose ports finished. The clock ends one wait at a time. An engine that
// started meanwhile handed both binds out, so the one still waiting is answered.
test "a log of this build replays to its state when a bind the clock left waiting is answered" {
    // The tiny limits give a computer fewer ports than the four this takes.
    if (limits.ports_per_computer < 4) return;
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    var number = m.next;
    const urls = [_][]const u8{
        "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb",
        "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8086/cb",
        "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8087/cb",
        "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8088/cb",
    };
    var binds: [2]core.EffectRow = undefined;
    var ports: [2]ids.PortId = undefined;
    for (urls, 0..) |url, i| {
        if (i == 2) try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns - limits.retry_first_ns } });
        try h.run(try asked(m.base, url));
        const links = h.state.links.constSlice();
        const approved = try acceptedOf(try h.call(m.session, number, .{ .links = .{ .approve = .{ .link = links[links.len - 1].id } } }));
        number += 1;
        if (i < 2) {
            try h.driverOk();
            try h.driverOk();
        } else {
            binds[i - 2] = h.lastEffect();
            ports[i - 2] = approved.link_callback.port;
        }
    }
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save = try codec.encodeState(h.state, 1, saved_buf);

    var log: Log = .{};
    for (binds) |row| try log.write(&h, 1, .{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .gave_up } });
    for (ports) |port| try log.write(&h, 1, .{ .observation = .{ .port_finished = .{ .port = port } } });
    try log.write(&h, 1, .{ .clock = .{ .awake_ns = limits.link_ttl_ns + limits.retry_first_ns } });
    try testing.expect(operationOf(&h, binds[0].op) == null);
    const left = operationOf(&h, binds[1].op).?.*;
    try testing.expect(left.waitingUntil() != null);
    try log.write(&h, 1, .{ .driver = .{ .effect = left.effect, .op = left.id, .outcome = .ok } });
    try testing.expect(operationOf(&h, binds[1].op) == null);

    for (0..log.len + 1) |n| {
        const r = try codec.replay(.none, back, save, log.view()[0..n]);
        try testing.expectEqual(n, r.applied);
    }
    try testing.expectEqual(h.state.ring.last, back.ring.last);
    try testing.expectEqual(h.state.next, back.next);
    try testing.expectEqualSlices(u8, &h.digest(), &api.digest(State, back));
}

// The slots after the log are those of the saves before. A state built again has a history of its
// own and counts its operations and effects from the start, so a slot from before it can hold an
// answer to the very effect a bind of this one waits with.
test "an answer the slot of an older save or another history holds is none of this log" {
    for ([_]bool{ false, true }) |other_history| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const back = try testing.allocator.create(State);
        defer testing.allocator.destroy(back);
        const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
        defer testing.allocator.free(saved_buf);

        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
        const links = h.state.links.constSlice();
        const approved = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = links[links.len - 1].id } } }));
        const bind = h.lastEffect();
        try h.run(.{ .driver = .{ .effect = bind.id, .op = bind.op, .outcome = .gave_up } });
        const waits = operationOf(&h, bind.op).?.*;

        // The bind's port is done, and the clock passes the bind's wait and ends it.
        const save = try codec.encodeState(h.state, 2, saved_buf);
        var log: Log = .{};
        try log.write(&h, 2, .{ .observation = .{ .port_finished = .{ .port = approved.link_callback.port } } });
        try log.write(&h, 2, .{ .clock = .{ .awake_ns = waits.waitingUntil().? } });
        try testing.expect(operationOf(&h, bind.op) == null);

        // The slot after them, from before the save.
        const history = if (other_history) ids.make(ids.HistoryId, ids.raw(h.state.history) + 1) else h.state.history;
        const raw: input.Raw = .{ .driver = .{ .effect = waits.effect, .op = waits.id, .outcome = .ok } };
        const answer = try input.validate(&raw);
        const old = try codec.encodeSlot(.{ .input = 1, .save = if (other_history) 2 else 1, .history = history, .wall_ns = 0, .awake_ns = 0 }, &answer.body, false, &log.slots[2]);

        const r = try codec.replay(.none, back, save, &.{ log.used[0], log.used[1], old });
        try testing.expectEqual(@as(usize, 2), r.applied);
        try testing.expectEqual(h.state.ring.last, back.ring.last);
        try testing.expectEqualSlices(u8, &h.digest(), &api.digest(State, back));
    }
}

test "a slot or a state of another format is refused by name, and damage is never read as one" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const saved = try codec.encodeState(h.state, 1, saved_buf);

    var log: Log = .{};
    try log.write(&h, 1, .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } });
    const slot = log.used[0];

    // The next format, with its checksum made: refused by name, never dropped as a tail.
    var newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], codec.slot_format_version + 1, .little);
    codec.resealSlot(newer[0..slot.len]);
    var body: input.Body = undefined;
    try testing.expectError(error.VersionUnsupported, codec.decodeSlot(newer[0..slot.len], &body));
    try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, saved, &.{newer[0..slot.len]}));
    // The next format without its checksum: damage.
    newer = log.slots[0];
    std.mem.writeInt(u16, newer[32..34], codec.slot_format_version + 1, .little);
    try testing.expectError(error.Torn, codec.decodeSlot(newer[0..slot.len], &body));
    // Formats 1 to 5, the layouts before v6: refused by name, never read as damage.
    for ([_]u16{ 1, 2, 3, 4, 5 }) |older| {
        var old_slot = log.slots[0];
        std.mem.writeInt(u16, old_slot[32..34], older, .little);
        codec.resealSlot(old_slot[0..slot.len]);
        try testing.expectError(error.VersionUnsupported, codec.decodeSlot(old_slot[0..slot.len], &body));
        try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, saved, &.{old_slot[0..slot.len]}));
    }
    // Formats 6 and 7 are read and replay cleanly, and are written no more (migrated == true). Format
    // 8 is the one an input that needs nothing newer is written in, and format 9 reads the same.
    for ([_]u16{ 6, 7, 8, 9 }) |older| {
        var old_slot = log.slots[0];
        std.mem.writeInt(u16, old_slot[32..34], older, .little);
        codec.resealSlot(old_slot[0..slot.len]);
        const decoded_slot = try codec.decodeSlot(old_slot[0..slot.len], &body);
        try testing.expectEqual(older, decoded_slot.format_version);
        const rep = try codec.replay(.none, back, saved, &.{old_slot[0..slot.len]});
        try testing.expectEqual(older < 8, rep.migrated);
        try testing.expectEqual(older == 9, rep.newest_slots);
        try testing.expectEqual(@as(usize, 1), rep.applied);
    }
    // Reserved bytes set, with the checksum made: damage.
    var reserved = log.slots[0];
    reserved[34] = 1;
    codec.resealSlot(reserved[0..slot.len]);
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, saved, &.{reserved[0..slot.len]}));
    // A body that does not read, with the checksum made: damage, never a tail.
    var bad_body = log.slots[0];
    bad_body[codec.slot_header_size] = 0xee;
    codec.resealSlot(bad_body[0..slot.len]);
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, saved, &.{bad_body[0..slot.len]}));

    const state_copy = try testing.allocator.dupe(u8, saved);
    defer testing.allocator.free(state_copy);
    // A state is saved as format 12, and a slot as format 8, for nothing here needs a newer one: each
    // has its own version.
    try testing.expectEqual(@as(u16, 12), std.mem.readInt(u16, state_copy[8..10], .little));
    try testing.expectEqual(@as(u16, 8), std.mem.readInt(u16, log.slots[0][32..34], .little));
    // Format 14, without and then with its checksum made.
    std.mem.writeInt(u16, state_copy[8..10], 14, .little);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    codec.resealState(state_copy);
    try testing.expectError(error.VersionUnsupported, codec.decodeState(state_copy, back));
    // Formats 1 to 10, the layouts before v11: refused by name, never read as damage.
    for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }) |older| {
        std.mem.writeInt(u16, state_copy[8..10], older, .little);
        codec.resealState(state_copy);
        try testing.expectError(error.VersionUnsupported, codec.decodeState(state_copy, back));
        try testing.expectError(error.VersionUnsupported, codec.replay(.none, back, state_copy, &.{}));
    }
    // A v12 body merely stamped with format 11 fails as StateDamaged; a genuine v11 or v12 encoding
    // decodes cleanly with its own format_version.
    std.mem.writeInt(u16, state_copy[8..10], 11, .little);
    codec.resealState(state_copy);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    {
        const older_buf = try testing.allocator.alloc(u8, codec.state_size_max);
        defer testing.allocator.free(older_buf);
        inline for (.{ codec.encodeStateV11, codec.encodeStateV12 }, .{ 11, 12 }) |encodeOlder, format| {
            const older = try encodeOlder(h.state, 1, older_buf);
            const dec = try codec.decodeState(older, back);
            try testing.expectEqual(@as(u16, format), dec.format_version);
            const rep = try codec.replay(.none, back, older, &.{});
            // Format 12 is still written, for a state with no cause.
            try testing.expectEqual(format == 11, rep.migrated);
            try back.check();
        }
    }
    std.mem.writeInt(u16, state_copy[8..10], 13, .little);
    state_copy[12] = 1;
    codec.resealState(state_copy);
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
    state_copy[12] = 0;
    state_copy[200] ^= 1;
    try testing.expectError(error.StateDamaged, codec.decodeState(state_copy, back));
}

test "a fork in the log starts in the mode the engine that wrote its slot gave it" {
    const Case = struct { source: api.NetworkMode, format: u16, fork: api.NetworkMode };
    const cases = [_]Case{
        .{ .source = .open, .format = 6, .fork = .open },
        .{ .source = .open, .format = 7, .fork = .open },
        .{ .source = .open, .format = 8, .fork = .limited },
        .{ .source = .limited, .format = 7, .fork = .limited },
        .{ .source = .limited, .format = 8, .fork = .limited },
        .{ .source = .closed, .format = 7, .fork = .closed },
        .{ .source = .closed, .format = 8, .fork = .closed },
    };
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    for (cases) |case| {
        errdefer std.debug.print("a fork of a computer {t}, in a slot of format {d}\n", .{ case.source, case.format });
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        const calls = [_]api.MutationCall{
            .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = case.source } } },
            .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } },
        };
        for (calls, m.next..) |c, n| {
            _ = try acceptedOf(try h.call(m.session, n, c));
            try h.driverOk();
        }
        const saved = try codec.encodeState(h.state, 1, saved_buf);

        const request: api.Request = .{ .history = h.state.history, .call = .{ .checkpoints = .{ .fork = .{
            .computer = m.base,
            .checkpoint = ids.make(ids.CheckpointId, 1),
            .name = try api.ComputerName.init("fork"),
        } } } };
        const body = try api.encodeToBuffer(api.Request, &request, &h.buf);
        const head = header(.request, ids.raw(m.session), m.next + calls.len, body);
        const scratch = try testing.allocator.create(api.Request);
        defer testing.allocator.destroy(scratch);
        const sealed = try api.seal(&secret_key, head, body, &h.sealed_buf, scratch, 0);
        var log: Log = .{};
        try log.write(&h, 1, .{ .frame = .{ .origin = .host, .header = head, .sealed = sealed.body } });
        std.mem.writeInt(u16, log.used[0][32..34], case.format, .little);
        codec.resealSlot(log.used[0]);

        const r = try codec.replay(.none, back, saved, log.view());
        try testing.expectEqual(@as(usize, 1), r.applied);
        try testing.expectEqual(case.format < 8, r.migrated);
        try back.check();
        const fork = back.computers.constSlice()[back.computers.len - 1];
        try testing.expectEqual(m.base, fork.parent_computer.?);
        try testing.expectEqual(case.fork, fork.network_mode);
        // The event that tells a client of the fork names the same mode.
        const added = back.ring.get(h.out.events.?.first).?.event.computer_added;
        try testing.expectEqual(case.fork, added.network_mode);
    }
}

// ---------------------------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------------------------

test "hosts: public DNS names pass, local/internal names and bare IP addresses are refused" {
    for ([_][]const u8{ "api.example.com", "a.b", "x-1.example.org", "my_app.example.com", "a_b.c__d-e.example.com" }) |host| {
        try testing.expect(input.validHost(host));
    }
    for ([_][]const u8{
        "",            "localhost",     "printer.local", "a.localhost", "127.0.0.1",    "10.1.2.3",
        "172.16.0.1",  "192.168.1.1",   "169.254.1.1",   "0.0.0.0",     "100.64.0.1",   "224.0.0.1",
        "Example.com", "a..b",          "-a.com",        "a.com.",      "*.a.com",      "a.com:443",
        "1.2.3",       "1.2.3.4.5",     "01.2.3.4",      "a.123",       "256.1.1.1",    "8.8.8.8",
        "1.1.1.1",     "a.home.arpa",   "home.arpa",     "a.internal",  "internal",     "my_app",
        "_app.a.com",  "app_.a.com",    "_.a.com",       "a.b_c",       "my_app.local", "my_app..com",
        "my app.com",  "my_app.a.com ", "my\x00_a.com",  "1_1.1.1.1",   "1.1.1.1_1",
    }) |host| {
        try testing.expect(!input.validHost(host));
    }
    // Public IPv4 addresses are allowed in sign-in link URLs (`validUrlHost`), not allowlist hosts.
    for ([_][]const u8{ "8.8.8.8", "1.1.1.1" }) |host| {
        try testing.expect(input.validUrlHost(host));
    }
    // A sign-in's link names a host as `signin/url.zig` reads one, without `_`.
    try testing.expect(!input.validUrlHost("my_app.example.com"));
}

test "AUDIT-A: an address written in hex, in octal or in fewer parts is refused as a host" {
    // Most read, by `inet_aton` and the resolvers built on it, as a loopback, private or
    // link-local address, the cloud's metadata service among them; `8.8.8.0x8` reads as a public
    // address in another spelling. `a.0x1` and `example.1e` are no address `inet_aton` reads, and
    // are refused only because their last label starts with a digit.
    for ([_][]const u8{
        "0x7f.0x0.0x0.0x1", "0x7f000001",        "0x7f.0x1",            "0177.0.0.0x1",
        "0xa.0x0.0x0.0x1",  "0xc0.0xa8.0x1.0x1", "0xa9.0xfe.0xa9.0xfe", "0xa9fea9fe",
        "8.8.8.0x8",        "a.0x1",             "example.1e",
    }) |host| {
        if (input.validHost(host)) {
            std.debug.print("taken as a host: {s}\n", .{host});
            return error.TestUnexpectedResult;
        }
    }
    // A name whose other labels start with a digit is still a name.
    for ([_][]const u8{ "1password.com", "0x.example.com", "123.example.org", "a.b1" }) |host| {
        try testing.expect(input.validHost(host));
    }
}

test "CLI-AUDIT-4: a name of one label and an address no one reaches from the internet are refused as a host" {
    // A name of one label is found by the Mac's own search domains and hosts file, never by a
    // public resolver: `ip6-localhost` and `ip6-loopback` are loopback in a Linux hosts file,
    // `broadcasthost` is 255.255.255.255 in the Mac's, and a Mac's own name is one label.
    // The addresses are those IANA's special-purpose registry says are not reachable from the
    // internet, beyond the ranges refused already: IETF protocol assignments, the three
    // documentation ranges, and the benchmarking range, which proxies on a Mac use for the
    // addresses they make up.
    for ([_][]const u8{
        "ip6-localhost", "ip6-loopback", "broadcasthost",  "router",       "polarzero-mbp",
        "192.0.0.8",     "192.0.2.1",    "198.18.0.1",     "198.19.255.1", "198.51.100.7",
        "203.0.113.9",   "192.0.0.170",  "198.18.255.255",
    }) |host| {
        if (input.validHost(host)) {
            std.debug.print("taken as a host: {s}\n", .{host});
            return error.TestUnexpectedResult;
        }
    }
    // Their neighbours are public URL hosts, while `validHost` refuses all bare IPv4 addresses.
    for ([_][]const u8{ "192.0.1.1", "192.0.3.1", "198.17.255.1", "198.20.0.1", "198.51.99.1", "203.0.112.1", "203.0.114.1" }) |host| {
        try testing.expect(input.validUrlHost(host));
        try testing.expect(!input.validHost(host));
    }
    try testing.expect(input.validHost("a.b"));
}

test "names, variables, labels and urls" {
    try testing.expect(input.validComputerName("main"));
    try testing.expect(!input.validComputerName("Main"));
    try testing.expect(!input.validComputerName("1main"));
    try testing.expect(input.validEnvVar("GITHUB_TOKEN"));
    try testing.expect(!input.validEnvVar("github_token"));
    try testing.expect(input.validUrl("https://example.com/auth?x=1"));
    try testing.expect(!input.validUrl("file:///etc/passwd"));
    try testing.expect(!input.validUrl("https://"));
}

test "B20e: validHost rejects .home.arpa, .internal, and bare IPv4 matching boundary limited mode" {
    for ([_][]const u8{
        "router.home.arpa", "home.arpa", "api.internal", "internal", "8.8.8.8", "1.1.1.1", "192.0.1.1",
    }) |host| {
        try testing.expect(!input.validHost(host));
    }
}

test "reads, bad hosts, bad numbers, bad lengths and versions are refused" {
    var h = try Harness.init();
    defer h.deinit();
    var buf: [1024]u8 = undefined;
    // A read never reads as a request, whatever frame carries it.
    const read: api.Read = .{ .history = h.state.history, .call = .{ .computers = .list } };
    const read_bytes = try api.encodeToBuffer(api.Read, &read, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, read_bytes), .sealed = read_bytes } }));

    try testing.expectError(error.InvalidHost, h.callAs(.host, h.state.history, ids.make(ids.SessionId, 1), 1, try hostCall(.allow, ids.make(ids.ComputerId, 1), "127.0.0.1")));
    try testing.expectEqual(api.ErrorCode.invalid_host, input.refusal(error.InvalidHost));

    const start: api.Request = .{ .history = h.state.history, .call = .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 1) } } } };
    const start_bytes = try api.encodeToBuffer(api.Request, &start, &buf);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 1, 0, start_bytes), .sealed = start_bytes } }));
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.request, 0, 1, start_bytes), .sealed = start_bytes } }));
    var raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, start_bytes), .sealed = start_bytes } };
    for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 11 }) |other| {
        raw.frame.header.version = other;
        try testing.expectError(error.VersionUnsupported, input.validate(&raw));
    }
    for ([_]u16{ 8, 9 }) |older| {
        raw.frame.header.version = older;
        _ = try input.validate(&raw);
    }
    // A frame whose checksum fails never gets sealed.
    var bad_crc = header(.request, 1, 1, start_bytes);
    bad_crc.body_crc +%= 1;
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    var sealed_buf: [1024]u8 = undefined;
    try testing.expectError(error.CrcMismatch, api.seal(&secret_key, bad_crc, start_bytes, &sealed_buf, scratch, 0));
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = header(.register, 1, 0, ""), .sealed = "" } }));

    // A length past its bound is refused before anything reads the text.
    var url = try api.Url.init("https://example.com");
    url.len = api.Url.capacity + 1;
    try testing.expectError(error.InvalidInput, input.validate(&.{ .observation = .{ .link_requested = .{ .computer = ids.make(ids.ComputerId, 1), .helper_gen = 1, .url = url } } }));
    var body: input.Body = .{ .request = .{
        .origin = .host,
        .history = h.state.history,
        .session = ids.make(ids.SessionId, 1),
        .number = 1,
        .content_hash = @splat(0),
        .call = .{ .computers_setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .open } },
    } };
    body.request.call.computers_setup.name.len = 999;
    try testing.expectError(error.InvalidInput, input.fromLog(&body));
}

// ---------------------------------------------------------------------------------------------
// Round 2: races with a drop, rollback of a client's view, the log
// ---------------------------------------------------------------------------------------------

/// The base computer with a checkpoint, and a stopped fork of it.
fn withFork(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, fork: ids.ComputerId, next: u64 } {
    const m = try withComputer(h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .fork = .{
        .computer = m.base,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("fork"),
    } } }))).computer.computer;
    try h.driverOk();
    return .{ .session = m.session, .base = m.base, .fork = fork, .next = 4 };
}

test "a computer being forked from is not dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    // A second fork is made from the first one; while it is under way, its source stays.
    _ = try acceptedOf(try h.call(f.session, f.next, .{ .checkpoints = .{ .fork = .{
        .computer = f.fork,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("grandchild"),
    } } }));
    const making = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(f.session, f.next + 1, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    try h.finish(making, .ok);
    _ = try acceptedOf(try h.call(f.session, f.next + 2, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    try h.follow();
}

test "nothing new starts on a computer being dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    _ = try acceptedOf(try h.call(f.session, f.next, .{ .computers = .{ .drop = .{ .computer = f.fork } } }));
    const saving = h.lastEffect();
    var n = f.next + 1;
    const calls = [_]api.MutationCall{
        .{ .checkpoints = .{ .fork = .{ .computer = f.fork, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("late") } } },
        try hostCall(.allow, f.fork, "pypi.org"),
        try hostCall(.revoke, f.fork, "pypi.org"),
        .{ .network = .{ .set_mode = .{ .computer = f.fork, .mode = .open } } },
        .{ .checkpoints = .{ .create = .{ .computer = f.fork, .label = null } } },
        .{ .checkpoints = .{ .restore = .{ .computer = f.fork, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
        .{ .ports = .{ .open = .{ .computer = f.fork, .guest_port = 3000, .kind = .oneshot_callback } } },
    };
    for (calls) |c| {
        try testing.expectEqual(refused(.operation_under_way), try h.call(f.session, n, c));
        n += 1;
    }
    // A link it asks to open is not kept: it does not run.
    try h.run(try asked(f.fork, "https://example.com"));
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    // Its save is taken, then it is dropped.
    try h.finish(saving, .ok);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 1), h.state.computers.len);
    try h.follow();
}

test "an input whose last event fails leaves the client's view as it was" {
    var h = try Harness.init();
    defer h.deinit();
    const before = projection.digest(h.follower.view());
    const seq = ids.raw(h.follower.view().seq);
    const added: api.EventRecord = .{
        .seq = ids.make(ids.EventSeq, seq + 1),
        .ends_input = false,
        .event = .{ .secret_added = .{ .secret = ids.make(ids.SecretId, 1), .name = try api.SecretName.init("s") } },
    };
    // The host is said to belong to a secret the client never saw.
    const broken: api.EventRecord = .{
        .seq = ids.make(ids.EventSeq, seq + 2),
        .ends_input = true,
        .event = .{ .secret_host = .{ .secret = ids.make(ids.SecretId, 9), .host = try api.Host.init("pypi.org") } },
    };
    try h.follower.receive(h.state.history, &added);
    try testing.expectError(error.UnknownRow, h.follower.receive(h.state.history, &broken));
    try testing.expectEqualSlices(u8, &before, &projection.digest(h.follower.view()));
    try testing.expectEqual(@as(u16, 0), h.follower.view().secrets.len);
}

test "an event that adds a row under an id given before is not followed, whatever its table" {
    const gpa = testing.allocator;
    const state = try gpa.create(State);
    defer gpa.destroy(state);
    core.invariants.fixture(state);
    const follower = try gpa.create(projection.Follower);
    defer gpa.destroy(follower);
    follower.reset(state);
    const view = follower.view();
    const before = projection.digest(view);
    // The rows are in the order of their ids: under the last one, a row would be listed twice;
    // under one before it that no row has now, a row would be where no search finds it.
    const computer = view.computers.constSlice()[view.computers.len - 1];
    const secret = view.secrets.constSlice()[view.secrets.len - 1];
    const link = view.links.constSlice()[view.links.len - 1];
    const port = view.ports.constSlice()[view.ports.len - 1];
    const op = view.operations.constSlice()[view.operations.len - 1];
    for ([_]api.Event{
        .{ .computer_added = .{ .computer = computer.id, .name = try api.ComputerName.init("again"), .state = .stopped, .network_mode = .limited, .parent_computer = null, .parent_checkpoint = null, .op = null } },
        .{ .computer_added = .{ .computer = ids.make(ids.ComputerId, 0), .name = try api.ComputerName.init("again"), .state = .stopped, .network_mode = .limited, .parent_computer = null, .parent_checkpoint = null, .op = null } },
        .{ .secret_added = .{ .secret = secret.id, .name = try api.SecretName.init("again") } },
        .{ .link_requested = link },
        .{ .port_opening = port },
        .{ .operation_started = .{ .op = op.id, .computer = op.computer, .kind = op.kind, .holds_computer = false } },
    }) |event| {
        const record: api.EventRecord = .{ .seq = ids.make(ids.EventSeq, ids.raw(view.seq) + 1), .ends_input = true, .event = event };
        try testing.expectError(error.IdNotNew, follower.receive(state.history, &record));
        try testing.expectEqualSlices(u8, &before, &projection.digest(follower.view()));
        follower.reset(state);
    }
}

test "a log slot of a newer save, or one that does not read, is damage" {
    var h = try Harness.init();
    defer h.deinit();
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save1 = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save1);

    const register: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
    var log: Log = .{};
    try log.write(&h, 1, register);
    // A slot of save 2 where the log of save 1 ends: the saved state is older than its log.
    var newer: Log = .{};
    try newer.write(&h, 2, register);
    const with_newer = [_][]const u8{ log.used[0], newer.used[0] };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &with_newer));
    const only_newer = [_][]const u8{newer.used[0]};
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &only_newer));

    // A slot of an older history past the end reads, or is damage.
    var other: Log = .{};
    h.state.init(ids.make(ids.HistoryId, 3));
    try other.write(&h, 1, register);
    const with_other = [_][]const u8{ log.used[0], other.used[0] };
    _ = try codec.replay(.none, back, save1, &with_other);
    var unreadable = other.slots[0];
    unreadable[codec.slot_header_size] = 0xee;
    codec.resealSlot(unreadable[0..other.used[0].len]);
    const with_unreadable = [_][]const u8{ log.used[0], unreadable[0..other.used[0].len] };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, save1, &with_unreadable));
}

// ---------------------------------------------------------------------------------------------
// A computer being set up
// ---------------------------------------------------------------------------------------------

test "nothing starts on a computer that is still being set up" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const base = (try acceptedOf(try h.call(s, 1, try setupCall("main")))).computer.computer;
    const setup_effect = h.lastEffect();
    try testing.expectEqual(api.ComputerState.setting_up, h.state.computers.items[0].state);

    // Every call that would start something on it is refused until its setup is answered.
    const secret = (try acceptedOf(try h.call(s, 2, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    const calls = [_]api.MutationCall{
        .{ .ports = .{ .open = .{ .computer = base, .guest_port = 8080, .kind = .oneshot_callback } } },
        try hostCall(.allow, base, "pypi.org"),
        try hostCall(.revoke, base, "pypi.org"),
        .{ .network = .{ .set_mode = .{ .computer = base, .mode = .open } } },
        .{ .secrets = .{ .attach = .{ .secret = secret, .computer = base, .env_var = try api.EnvVar.init("TOKEN") } } },
        .{ .secrets = .{ .detach = .{ .secret = secret, .computer = base } } },
        .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } },
        .{ .checkpoints = .{ .restore = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
        .{ .checkpoints = .{ .fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("early") } } },
        .{ .computers = .{ .start = .{ .computer = base } } },
    };
    var n: u64 = 3;
    for (calls) |c| {
        const reply = try h.call(s, n, c);
        n += 1;
        if (!std.meta.eql(reply, refused(.operation_under_way))) {
            std.debug.print("not refused on a computer being set up: {s}\n", .{@tagName(c)});
            return error.TestUnexpectedResult;
        }
    }
    // Nor is it dropped while it is being made.
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, .{ .computers = .{ .drop = .{ .computer = base } } }));
    n += 1;
    // A link it asks to open is not kept: no helper of it runs yet.
    try h.run(.{ .observation = .{ .link_requested = .{ .computer = base, .helper_gen = 0, .url = try api.Url.init("https://example.com/?redirect_uri=http://localhost:8085") } } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);

    // The setup fails: the computer goes with its link, and nothing is left under way for it.
    try h.finish(setup_effect, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 0), h.state.computers.len);
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Controls: every cell of the table
// ---------------------------------------------------------------------------------------------

const moves = core.moves;

/// What a control does to a computer in one state, written out by hand: the table is held
/// against it, cell by cell.
fn expectedStep(control: moves.Control, state: api.ComputerState) moves.Step {
    const invalid: moves.Step = .{ .refused = .invalid_state };
    switch (control) {
        .start => return if (state == .stopped) .{ .moves = .{ .during = .starting, .done = .{ .state = .running } } } else invalid,
        .stop => return if (state == .running or state == .paused or state == .not_observed) .{ .moves = .{ .during = .stopping, .done = .{ .state = .stopped } } } else invalid,
        .pause => return if (state == .running) .{ .moves = .{ .during = .pausing, .done = .{ .state = .paused } } } else invalid,
        .@"resume" => return if (state == .paused) .{ .moves = .{ .during = .resuming, .done = .{ .state = .running } } } else invalid,
        .drop => {
            if (state == .stopped) return .{ .moves = .{ .during = .dropping, .done = .removed } };
            if (state == .running or state == .paused or state == .not_observed) return .{ .refused = .computer_running };
            return invalid;
        },
    }
}

/// How a computer came to be: every computer is a peer, and the table holds of both alike.
const Origin = enum { set_up, forked };

/// A harness with a computer of `origin` brought to `state` by the calls a caller would make,
/// the last of them left under way when the state is one between two others.
const Brought = struct { h: Harness, session: ids.SessionId, computer: ids.ComputerId, next: u64, held: bool };

fn bring(origin: Origin, state: api.ComputerState) !Brought {
    var h = try Harness.init();
    errdefer h.deinit();
    const s = try h.register();
    var n: u64 = 1;
    const base = (try acceptedOf(try h.call(s, n, try setupCall("main")))).computer.computer;
    n += 1;
    var computer = base;
    switch (origin) {
        .set_up => if (state == .setting_up) return .{ .h = h, .session = s, .computer = computer, .next = n, .held = true },
        .forked => {
            try h.driverOk();
            _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } }));
            n += 1;
            try h.driverOk();
            computer = (try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("fork") } } }))).computer.computer;
            n += 1;
            if (state == .setting_up) return .{ .h = h, .session = s, .computer = computer, .next = n, .held = true };
        },
    }
    try h.driverOk();
    // From stopped, the calls that lead to `state`; the last is left under way when `held`.
    const ref: api.ComputerRef = .{ .computer = computer };
    const start: api.MutationCall = .{ .computers = .{ .start = ref } };
    const stop: api.MutationCall = .{ .computers = .{ .stop = ref } };
    const pause: api.MutationCall = .{ .computers = .{ .pause = ref } };
    const unpause: api.MutationCall = .{ .computers = .{ .@"resume" = ref } };
    const drop: api.MutationCall = .{ .computers = .{ .drop = ref } };
    const restore: api.MutationCall = .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = ids.make(ids.CheckpointId, 1) } } };
    const Path = struct { calls: []const api.MutationCall, held: bool };
    const path: Path = switch (state) {
        .setting_up => unreachable,
        .stopped => .{ .calls = &.{}, .held = false },
        .starting => .{ .calls = &.{start}, .held = true },
        .running => .{ .calls = &.{start}, .held = false },
        .stopping => .{ .calls = &.{ start, stop }, .held = true },
        .pausing => .{ .calls = &.{ start, pause }, .held = true },
        .paused => .{ .calls = &.{ start, pause }, .held = false },
        .resuming => .{ .calls = &.{ start, pause, unpause }, .held = true },
        .dropping => .{ .calls = &.{drop}, .held = true },
        // A computer set up from nothing has no checkpoint until one is taken of it.
        // A start that gave up.
        .not_observed => .{ .calls = &.{start}, .held = true },
        .restoring => blk: {
            if (origin == .set_up) {
                _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = base, .label = null } } }));
                n += 1;
                try h.driverOk();
            }
            break :blk .{ .calls = &.{restore}, .held = true };
        },
    };
    for (path.calls, 0..) |c, i| {
        _ = try acceptedOf(try h.call(s, n, c));
        n += 1;
        if (!path.held or i + 1 < path.calls.len) try h.driverOk();
    }
    var held = path.held;
    if (state == .not_observed) {
        try h.finish(h.lastEffect(), .gave_up);
        held = false;
    }
    try testing.expectEqual(state, h.state.computers.items[state_index(&h, computer)].state);
    return .{ .h = h, .session = s, .computer = computer, .next = n, .held = held };
}

fn state_index(h: *const Harness, computer: ids.ComputerId) usize {
    for (h.state.computers.constSlice(), 0..) |*c, i| {
        if (c.id == computer) return i;
    }
    unreachable;
}

fn controlCall(control: moves.Control, computer: ids.ComputerId) api.MutationCall {
    const ref: api.ComputerRef = .{ .computer = computer };
    return .{ .computers = switch (control) {
        .start => .{ .start = ref },
        .stop => .{ .stop = ref },
        .pause => .{ .pause = ref },
        .@"resume" => .{ .@"resume" = ref },
        .drop => .{ .drop = ref },
    } };
}

test "every control, for a computer set up and one forked, in every state, with every outcome" {
    var moved: usize = 0;
    var cells: usize = 0;
    for (std.enums.values(moves.Control)) |control| {
        for (std.enums.values(Origin)) |origin| {
            for (std.enums.values(api.ComputerState)) |state| {
                // The table says what this hand-written copy says, for this cell.
                const expected = expectedStep(control, state);
                try testing.expectEqualDeep(expected, moves.step(control, state));
                for (std.enums.values(moves.Outcome)) |outcome| {
                    cells += 1;
                    const want_end: moves.End = switch (expected) {
                        .refused => .{ .state = state },
                        .moves => |m| switch (outcome) {
                            .done => m.done,
                            .failed => .{ .state = state },
                            // A start or a stop that gave up may leave a helper running.
                            .gave_up => if (control == .start or control == .stop) .{ .state = .not_observed } else .{ .state = state },
                        },
                    };
                    try testing.expectEqualDeep(want_end, moves.end(control, state, outcome));

                    // The core does what the cell says, from a state reached by real calls.
                    var b = try bring(origin, state);
                    defer b.h.deinit();
                    errdefer std.debug.print("{s} of a computer {s} that is {s}, driver {s}\n", .{ @tagName(control), @tagName(origin), @tagName(state), @tagName(outcome) });
                    const before = b.h.digest();
                    const reply = try b.h.call(b.session, b.next, controlCall(control, b.computer));
                    const told: api.ErrorCode = switch (expected) {
                        .moves => |m| {
                            try testing.expect(!b.held);
                            _ = try acceptedOf(reply);
                            const row = &b.h.state.computers.items[state_index(&b.h, b.computer)];
                            try testing.expectEqual(m.during, row.state);
                            const answer: core.effects.DriverOutcome = switch (outcome) {
                                .done => .ok,
                                .failed => .{ .failed = .failed },
                                .gave_up => .gave_up,
                            };
                            // A drop takes its save first: once taken, the drop itself is
                            // answered. A save that is not taken ends the drop.
                            if (control == .drop and outcome == .done) try b.h.driverOk();
                            try b.h.finish(b.h.lastEffect(), answer);
                            switch (want_end) {
                                .state => |s| try testing.expectEqual(s, b.h.state.computers.items[state_index(&b.h, b.computer)].state),
                                .removed => for (b.h.state.computers.constSlice()) |*c| try testing.expect(c.id != b.computer),
                            }
                            try testing.expectEqual(@as(u16, 0), b.h.state.operations.len);
                            try b.h.follow();
                            moved += 1;
                            continue;
                        },
                        // A computer being made or dropped answers nothing but that, and one
                        // held by an operation is told that first.
                        .refused => |code| if (state == .setting_up or state == .dropping)
                            .operation_under_way
                        else if (b.held) .operation_under_way else code,
                    };
                    try testing.expectEqual(refused(told), reply);
                    // A refused control changes nothing but the session's last reply.
                    try testing.expectEqual(state, b.h.state.computers.items[state_index(&b.h, b.computer)].state);
                    try testing.expect(!std.mem.eql(u8, &before, &b.h.digest()));
                    try b.h.follow();
                }
            }
        }
    }
    // 5 controls, 2 origins, 11 states, 3 outcomes. 14 of the 110 cells move a computer: start
    // from stopped, stop from running, paused and not observed, pause from running, resume from
    // paused and drop from stopped, each for a computer set up and one forked.
    try testing.expectEqual(@as(usize, 330), cells);
    try testing.expectEqual(@as(usize, 42), moved);
}

// ---------------------------------------------------------------------------------------------
// Forks and checkpoints
// ---------------------------------------------------------------------------------------------

/// Whether `computer` reaches nothing until you allow it something: it is not open, and has no
/// host, no service and no rule.
fn reachesNothing(h: *const Harness, computer: ids.ComputerId) bool {
    const c = &h.state.computers.items[state_index(h, computer)];
    for (h.state.rules.constSlice()) |*r| {
        if (r.computer == computer) return false;
    }
    const by_mode = switch (c.network_mode) {
        .open => false,
        .limited, .closed => true,
    };
    return by_mode and c.hosts.len == 0 and c.read_hosts.len == 0 and c.services.len == 0 and !c.ask_unlisted;
}

test "a fork never reaches more than its source: one of an open computer starts limited, with no host" {
    const Case = struct { source: api.NetworkMode, fork: api.NetworkMode };
    const cases = [_]Case{
        .{ .source = .open, .fork = .limited },
        .{ .source = .limited, .fork = .limited },
        .{ .source = .closed, .fork = .closed },
    };
    // What the rules deny or hold is what the source does not reach on its own.
    const deny = try userRule("no-pastebin", .deny, "pastebin.com", .none);
    var hold = try userRule("hold-delete", .hold, "api.github.com", .none);
    hold.method = try api.RuleMethod.init("DELETE");
    for (cases) |case| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        var n = m.next;
        const calls = [_]api.MutationCall{
            .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = case.source } } },
            try hostCall(.allow, m.base, "pypi.org"),
            try hostCall(.read, m.base, "api.github.com"),
            .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = deny } } },
            .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = hold } } },
            .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } },
        };
        for (calls) |c| {
            _ = try acceptedOf(try h.call(m.session, n, c));
            n += 1;
            try h.driverOk();
        }
        try testing.expectEqual(case.source, h.state.computers.items[0].network_mode);
        try testing.expectEqual(@as(u16, 2), h.state.rules.len);

        // A fork, and a fork of that fork.
        var source = m.base;
        for ([_][]const u8{ "fork", "grandchild" }) |name| {
            source = (try acceptedOf(try h.call(m.session, n, .{ .checkpoints = .{ .fork = .{
                .computer = source,
                .checkpoint = ids.make(ids.CheckpointId, 1),
                .name = try api.ComputerName.init(name),
            } } }))).computer.computer;
            n += 1;
            try testing.expectEqual(case.fork, h.state.computers.items[state_index(&h, source)].network_mode);
            try testing.expect(reachesNothing(&h, source));
            try h.driverOk();
            try testing.expectEqual(case.fork, h.state.computers.items[state_index(&h, source)].network_mode);
            try testing.expect(reachesNothing(&h, source));
        }
        // The source keeps what it had.
        try testing.expectEqual(case.source, h.state.computers.items[0].network_mode);
        try testing.expectEqual(@as(u16, 2), h.state.rules.len);

        // Only you open the fork, as any computer.
        _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .set_mode = .{ .computer = source, .mode = .open } } }));
        try testing.expectEqual(case.fork, h.state.computers.items[state_index(&h, source)].network_mode);
        try h.driverOk();
        try testing.expectEqual(api.NetworkMode.open, h.state.computers.items[state_index(&h, source)].network_mode);
        try h.follow();
    }
}

test "a fork takes none of its source's hosts, checkpoints or operations" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 2, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    const cp = (try acceptedOf(try h.call(s, 4, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    // The base computer is held by an operation while the fork is made.
    _ = try acceptedOf(try h.call(s, 5, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const forked = try acceptedOf(try h.call(s, 6, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp, .name = try api.ComputerName.init("fork") } } }));
    const fork = &h.state.computers.items[1];
    try testing.expectEqual(forked.computer.computer, fork.id);
    try testing.expectEqualStrings("fork", fork.name.slice());
    try testing.expectEqual(@as(?ids.ComputerId, m.base), fork.parent_computer);
    try testing.expectEqual(api.ComputerState.setting_up, fork.state);
    try testing.expectEqual(api.NetworkMode.closed, fork.network_mode);
    try testing.expectEqual(@as(?ids.CheckpointId, null), fork.last_checkpoint);
    try testing.expectEqual(@as(?ids.CheckpointId, cp), fork.parent_checkpoint);
    try testing.expectEqual(@as(?ids.OperationId, forked.computer.op), fork.op);
    try testing.expectEqual(@as(u16, 0), fork.hosts.len);
    try h.follow();
}

test "every computer is a peer: any number set up, one name each, and any dropped while its forks stay" {
    var h = try Harness.init();
    defer h.deinit();
    const f = try withFork(&h);
    var n = f.next;
    // Another computer is set up from nothing beside the first, under a name of its own.
    const second = (try acceptedOf(try h.call(f.session, n, try setupCall("second")))).computer.computer;
    n += 1;
    try h.driverOk();
    const row = &h.state.computers.items[state_index(&h, second)];
    try testing.expectEqual(@as(?ids.ComputerId, null), row.parent_computer);
    try testing.expectEqual(@as(?ids.CheckpointId, null), row.parent_checkpoint);
    // A name already taken, by a computer set up or forked, is refused.
    for ([_][]const u8{ "main", "fork", "second" }) |taken| {
        try testing.expectEqual(refused(.invalid_input), try h.call(f.session, n, try setupCall(taken)));
        n += 1;
    }
    try testing.expectEqual(@as(u16, 3), h.state.computers.len);

    // The computer the fork was made from is dropped like any other; the fork keeps naming it.
    _ = try acceptedOf(try h.call(f.session, n, .{ .computers = .{ .drop = .{ .computer = f.base } } }));
    n += 1;
    // Its save is taken, then it is dropped.
    try h.driverOk();
    try h.driverOk();
    for (h.state.computers.constSlice()) |*c| try testing.expect(c.id != f.base);
    const fork = &h.state.computers.items[state_index(&h, f.fork)];
    try testing.expectEqual(@as(?ids.ComputerId, f.base), fork.parent_computer);
    try testing.expectEqual(@as(?ids.CheckpointId, ids.make(ids.CheckpointId, 1)), fork.parent_checkpoint);
    // Its name is free again.
    _ = try acceptedOf(try h.call(f.session, n, try setupCall("main")));
    try h.driverOk();
    try h.follow();
}

/// The checkpoint the last event says its computer was at before.
fn lastParent(h: *const Harness) !?ids.CheckpointId {
    var seq = h.out.events.?.first;
    while (seq <= h.out.events.?.last) : (seq += 1) {
        switch (h.state.ring.get(seq).?.event) {
            .computer_checkpoint => |e| return e.parent,
            else => {},
        }
    }
    return error.TestUnexpectedResult;
}

test "a checkpoint's parent is the one its computer was at: after a restore, and in a fork" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const create: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } };
    const cp1 = (try acceptedOf(try h.call(s, 2, create))).checkpoint.checkpoint;
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, null), try lastParent(&h));
    const cp2 = (try acceptedOf(try h.call(s, 3, create))).checkpoint.checkpoint;
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp1), try lastParent(&h));
    // The computer goes back to the first; the next checkpoint descends from it, not from the
    // second.
    _ = try acceptedOf(try h.call(s, 4, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp1 } } }));
    // The restore's save descends from the second.
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp2), try lastParent(&h));
    const save = h.state.computers.items[0].last_checkpoint;
    try h.driverOk();
    try testing.expectEqual(save, try lastParent(&h));
    _ = try acceptedOf(try h.call(s, 5, create));
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp1), try lastParent(&h));
    // The first checkpoint of a fork descends from the checkpoint the fork was made from.
    const fork = (try acceptedOf(try h.call(s, 6, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp2, .name = try api.ComputerName.init("fork") } } }))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 7, .{ .checkpoints = .{ .create = .{ .computer = fork, .label = null } } }));
    try h.driverOk();
    try testing.expectEqual(@as(?ids.CheckpointId, cp2), try lastParent(&h));
    try h.follow();
}

test "a saved state that reads and is not one the engine could be in is refused as damaged" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8080/cb"));
    _ = try acceptedOf(try h.call(m.session, 3, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    _ = try codec.decodeState(try codec.encodeState(h.state, 1, saved_buf), back);

    // The port goes while the operation that opens it stays: what a port opened during a setup
    // that then failed used to leave. Its checksum is made, so only the state itself is wrong.
    h.state.ports.len = 0;
    try testing.expectError(error.RowMissing, h.state.check());
    const damaged = try codec.encodeState(h.state, 1, saved_buf);
    try testing.expectError(error.StateDamaged, codec.decodeState(damaged, back));
    try testing.expectError(error.StateDamaged, codec.replay(.none, back, damaged, &.{}));
}

// ---------------------------------------------------------------------------------------------
// A helper's exit while an operation holds its computer, policy numbers, holders of a secret,
// retries and callback ports
// ---------------------------------------------------------------------------------------------

/// The exit of `computer`'s current helper.
fn exitOf(h: *const Harness, computer: ids.ComputerId) input.Raw {
    const row = h.state.computers.items[state_index(h, computer)];
    return .{ .observation = .{ .computer_exited = .{ .computer = computer, .helper_gen = row.helper_gen } } };
}

/// Ticks the clock to when the core asked for it: an effect that waits to be asked again goes
/// out.
fn tickToDeadline(h: *Harness) !void {
    const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
    try h.run(.{ .clock = .{ .awake_ns = due } });
}

fn stateOf(h: *const Harness, computer: ids.ComputerId) api.ComputerState {
    return h.state.computers.items[state_index(h, computer)].state;
}

test "a helper that exits while an operation holds its computer leaves it stopped once the operation ends" {
    const Case = enum { starting, stopping, pausing, resuming, restoring, checkpoint };
    for (std.enums.values(Case)) |case| {
        for ([_]core.effects.DriverOutcome{ .ok, .{ .failed = .failed }, .gave_up }) |answer| {
            var h = try Harness.init();
            defer h.deinit();
            errdefer std.debug.print("{s}, driver {s}\n", .{ @tagName(case), @tagName(answer) });
            const m = try withComputer(&h);
            const s = m.session;
            var n = m.next;
            if (case != .starting) {
                _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                n += 1;
                try h.driverOk();
            }
            if (case == .resuming or case == .restoring) {
                const call: api.MutationCall = if (case == .resuming)
                    .{ .computers = .{ .pause = .{ .computer = m.base } } }
                else
                    .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } };
                _ = try acceptedOf(try h.call(s, n, call));
                n += 1;
                try h.driverOk();
            }
            const call: api.MutationCall = switch (case) {
                .starting => .{ .computers = .{ .start = .{ .computer = m.base } } },
                .stopping => .{ .computers = .{ .stop = .{ .computer = m.base } } },
                .pausing => .{ .computers = .{ .pause = .{ .computer = m.base } } },
                .resuming => .{ .computers = .{ .@"resume" = .{ .computer = m.base } } },
                .restoring => .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } },
                .checkpoint => .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } },
            };
            _ = try acceptedOf(try h.call(s, n, call));
            // A restore's save is taken first; its swap is what is answered below.
            if (case == .restoring) try h.driverOk();
            const effect = h.lastEffect();
            // The helper that exits is the one the computer is under once the operation ends: a
            // swap that fails did not run, and leaves the one it would have replaced.
            // A swap that runs, or may have, leaves the computer under the helper it launched.
            const swap_runs = case == .restoring and answer != .failed;
            try h.run(if (swap_runs)
                .{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 2 } } }
            else
                exitOf(&h, m.base));
            try h.finish(effect, answer);
            try testing.expectEqual(@as(u16, 0), h.state.operations.len);
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
            try h.follow();
        }
    }
}

test "a restore of a stopped computer whose swap gave up leaves it stopped: no helper was launched to run" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const cp = (try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    // The helper exits: the computer is stopped, and its helper is known gone.
    try h.run(exitOf(&h, m.base));
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    try h.driverOk();
    // The swap of a stopped computer starts nothing again, whether or not it ran.
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try h.follow();
}

test "an exit of the helper a restore replaced does not stop the computer the restore started again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const old_exit = exitOf(&h, m.base);
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    // The restore launches a helper of its own with its swap, asked once its save is taken.
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    try h.driverOk();
    const swap = h.lastEffect();
    try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
    try h.run(old_exit);
    try h.finish(swap, .ok);
    try testing.expectEqual(@as(u32, 2), h.state.computers.items[0].helper_gen);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.run(old_exit);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
}

test "a policy number is confirmed only once every change before it is applied" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 3, try hostCall(.allow, m.base, "pypi.org")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The revoke (2) is under way when the allow (3) is applied: 3 is not confirmed past 2.
    _ = try acceptedOf(try h.call(s, 4, try hostCall(.revoke, m.base, "pypi.org")));
    const revoke = h.lastEffect();
    _ = try acceptedOf(try h.call(s, 5, try hostCall(.allow, m.base, "crates.io")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The revoke fails: it is asked again, and the number stays below it.
    try h.finish(revoke, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a start confirms the policy its helper is launched with" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, 2, try hostCall(.allow, m.base, "pypi.org")));
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(@as(u64, 0), h.state.computers.items[0].acked_epoch);
    _ = try acceptedOf(try h.call(m.session, 3, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(h.state.computers.items[0].policy_epoch, h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a detach never confirmed is asked again, and its computer holds the value until it is" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const secret = (try acceptedOf(try h.call(s, 3, try secretAdd("tok", "api.github.com", "v-1")))).secret.secret;
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOK") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 5, .{ .secrets = .{ .detach = .{ .secret = secret, .computer = m.base } } }));
    // The detach gives up again and again: it is asked again each time, never given up.
    for (0..limits.retries_max + 4) |_| {
        try h.finish(h.lastEffect(), .gave_up);
        try testing.expectEqual(@as(u16, 1), h.state.operations.len);
        try testing.expect(holder(&h, secret, m.base) != null);
        try tickToDeadline(&h);
    }
    const detach = h.lastEffect();
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, 6, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try h.finish(detach, .ok);
    try testing.expect(holder(&h, secret, m.base) == null);
    _ = try acceptedOf(try h.call(s, 7, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try testing.expectEqual(@as(usize, 0), h.lastEffect().effect.delete_secret.holders.len);
}

test "a failed deletion is asked again only once its wait has passed, and a holder dropped meanwhile is left out" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const secret = (try acceptedOf(try h.call(s, 2, try secretAdd("tok", "api.github.com", "v-1")))).secret.secret;
    _ = try acceptedOf(try h.call(s, 3, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOK") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    // Nothing is asked of the driver at once: the core waits for the clock.
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
    try testing.expect(due > h.state.awake_ns);
    // The computer that held it is dropped meanwhile.
    _ = try acceptedOf(try h.call(s, 5, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.driverOk();
    try h.driverOk();
    try h.run(.{ .clock = .{ .awake_ns = due } });
    try testing.expectEqual(@as(usize, 1), h.out.effects.len);
    try testing.expectEqual(@as(usize, 0), h.lastEffect().effect.delete_secret.holders.len);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
}

test "a link with a callback is approved only once its port is bound, and expires if it never is" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    // Binding fails until the link's time passes: the link expires, the port closes, and no
    // browser is ever sent to it.
    var steps: usize = 0;
    while (h.state.operations.len > 0 and steps < 64) : (steps += 1) {
        if (h.out.effects.len > 0) {
            switch (h.lastEffect().effect) {
                .open_link => return error.TestUnexpectedResult,
                else => {},
            }
            try h.finish(h.lastEffect(), .{ .failed = .port_busy });
        } else try h.run(.{ .clock = .{ .awake_ns = @max(h.state.awake_ns + limits.link_ttl_ns / 4, h.out.deadline_awake_ns orelse 0) } });
    }
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a callback port bound once its link is gone is closed, and the browser never sent" {
    const Gone = enum { expired, stopped_and_started, closed };
    for (std.enums.values(Gone)) |gone| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(gone)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        switch (gone) {
            .expired => try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } }),
            .stopped_and_started => {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                try h.driverOk();
            },
            .closed => _ = try acceptedOf(try h.call(s, m.next + 1, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } })),
        }
        try h.finish(bind, .ok);
        for (h.out.effects.constSlice()) |*row| switch (row.effect) {
            .open_link => return error.TestUnexpectedResult,
            else => {},
        };
        for (h.state.ports.constSlice()) |*p| try testing.expect(p.state != .open);
        try h.follow();
    }
}

test "an open callback port closes once its time passes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.driverOk();
    try h.driverOk();
    try testing.expectEqual(api.PortState.open, h.state.ports.items[0].state);
    try h.run(.{ .clock = .{ .awake_ns = 4 * limits.link_ttl_ns } });
    try testing.expect(h.state.ports.len == 0 or h.state.ports.items[0].state == .closing);
    try h.follow();
}

test "no fork is made of a computer being restored or not observed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, 2, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 3, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    const save = h.lastEffect();
    const fork_call: api.MutationCall = .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = try api.ComputerName.init("f") } } };
    try testing.expectEqual(refused(.operation_under_way), try h.call(m.session, 4, fork_call));
    try h.finish(save, .ok);
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, 5, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, 6, fork_call));
}

// ---------------------------------------------------------------------------------------------
// A restore's save before its swap, narrowings and deletions asked again until they hold, a
// secret being deleted, a port bound late, and policy failures around a start
// ---------------------------------------------------------------------------------------------

/// Restores checkpoint 1 of `m.base`, a computer that runs, after taking it: the restore's save
/// is out with its driver when this returns.
fn restoreRunning(h: *Harness, m: anytype) !core.EffectRow {
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    return h.lastEffect();
}

test "a helper that exits while a restore's save is taken stops its computer when the save fails" {
    for ([_]core.effects.DriverOutcome{ .{ .failed = .failed }, .gave_up }) |answer| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        // The helper the computer runs under until the swap is still the one of generation 1.
        try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.finish(save, answer);
        try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        try h.follow();
    }
}

test "a restore whose save fails leaves its computer under the helper it had, heard as before" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const save = try restoreRunning(&h, m);
    try h.finish(save, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    // A link its programs ask for is heard, and so is its exit.
    try h.run(try asked(m.base, "https://accounts.example.com/auth"));
    try testing.expectEqual(@as(u16, 1), h.state.links.len);
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try h.follow();
}

/// Fails the effect out with its driver `times` times, each time waiting until it is asked
/// again, and checks no wait is longer than `limits.retry_wait_max_ns`.
fn failAgainAndAgain(h: *Harness, times: usize) !void {
    for (0..times) |_| {
        try h.finish(h.lastEffect(), .{ .failed = .failed });
        const due = h.out.deadline_awake_ns orelse return error.TestUnexpectedResult;
        try testing.expect(due - h.state.awake_ns <= limits.retry_wait_max_ns);
        try tickToDeadline(h);
    }
}

test "a narrowing and a deletion are asked again however often they fail, and hold once applied" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, m.next, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try failAgainAndAgain(&h, limits.retries_max + 3);
    try h.driverOk();
    const c = h.state.computers.items[0];
    try testing.expectEqual(c.policy_epoch, c.acked_epoch);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);

    const added = try acceptedOf(try h.call(s, m.next + 1, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, m.next + 3, .{ .secrets = .{ .delete = .{ .secret = added.secret.secret } } }));
    try failAgainAndAgain(&h, limits.retries_max + 3);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try testing.expectEqual(@as(u16, 0), h.state.holders.len);
    try h.follow();
}

test "a computer started while its secret is being deleted is never handed the secret" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, m.next, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    const secret = added.secret.secret;
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    try h.driverOk();
    // A stopped computer holds no value: the deletion has no helper to wipe.
    _ = try acceptedOf(try h.call(s, m.next + 3, .{ .secrets = .{ .delete = .{ .secret = secret } } }));
    const deletion = h.lastEffect();
    try testing.expectEqual(@as(usize, 0), deletion.effect.delete_secret.holders.len);
    // From the deletion on, the secret is attached nowhere: no helper launched is handed it.
    for (h.state.attachments.constSlice()) |*a| try testing.expect(a.secret != secret);
    _ = try acceptedOf(try h.call(s, m.next + 4, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expect(holder(&h, secret, m.base) == null);
    try h.finish(deletion, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.secrets.len);
    try h.follow();
}

test "a secret attached to a computer that does not run is held by no helper" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    const added = try acceptedOf(try h.call(s, m.next, try secretAdd("github", "api.github.com", "ghp_secret_value")));
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try h.driverOk();
    try testing.expect(holder(&h, added.secret.secret, m.base) == null);
    // A start that fails launches no helper that keeps it.
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try testing.expect(holder(&h, added.secret.secret, m.base) != null);
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expect(holder(&h, added.secret.secret, m.base) == null);
}

fn holder(h: *const Harness, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (h.state.holders.constSlice(), 0..) |*row, i| {
        if (row.secret == secret and row.computer == computer) return i;
    }
    return null;
}

test "a callback port bound while a stop that then fails holds its computer is closed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    // The port is bound into a helper that may outlive the stop: it is closed there.
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    const closing = close orelse return error.TestUnexpectedResult;
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.finish(closing, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a start confirms only the policy it read: a failure after it stays, one before it is forgotten" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    // Changes 1 and 2 fail around a start launched with policy 1. Change 1 attaches a secret,
    // which a start reads whole; change 2 allows a host, which it would not read while under way.
    const secret = (try acceptedOf(try h.call(s, m.next, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } }));
    const one = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 3, try hostCall(.allow, m.base, "pypi.org")));
    const two = h.lastEffect();
    try h.finish(one, .{ .failed = .failed });
    try h.finish(two, .{ .failed = .failed });
    try h.finish(start, .ok);
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // Change 3 is applied; change 2 failed after the start read its policy, so 3 is not
    // confirmed past it.
    _ = try acceptedOf(try h.call(s, m.next + 4, try hostCall(.allow, m.base, "npmjs.org")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a failure of a change a start already read whole never holds back the changes after it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    // Change 1 attaches a secret, which a start reads whole even while it is under way.
    const secret = (try acceptedOf(try h.call(s, m.next, try secretAdd("token", "api.github.com", "v")))).secret.secret;
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = secret, .computer = m.base, .env_var = try api.EnvVar.init("TOKEN") } } }));
    const one = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 1), h.state.computers.items[0].acked_epoch);
    // The answer to change 1 comes after the start read it.
    try h.finish(one, .{ .failed = .failed });
    _ = try acceptedOf(try h.call(s, m.next + 3, try hostCall(.allow, m.base, "crates.io")));
    try h.driverOk();
    try testing.expectEqual(@as(u64, 2), h.state.computers.items[0].acked_epoch);
    try h.follow();
}

test "a restore whose swap fails leaves its computer under the helper it ran under, whose exit then stops it" {
    for ([_]bool{ false, true }) |exits| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        try h.finish(save, .ok);
        const swap = h.lastEffect();
        try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
        if (exits) try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.finish(swap, .{ .failed = .failed });
        try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
        if (exits) {
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        } else {
            try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
            try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
            try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        }
        try h.follow();
    }
}

test "a bind waiting to be asked again once its link is gone ends, and is not asked again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    // The bind waits; meanwhile the link's time passes.
    try testing.expectEqual(@as(u16, 1), h.state.operations.len);
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    for (h.out.effects.constSlice()) |*row| switch (row.effect) {
        .open_port => return error.TestUnexpectedResult,
        else => {},
    };
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    for (h.state.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => return error.TestUnexpectedResult,
        else => {},
    };
    try h.follow();
}

test "failures past those a mark keeps, a start between them, then more: the state holds and reads back" {
    const Case = struct { fails: u64, whole: u64, then: u64 };
    for ([_]Case{ .{ .fails = 6, .whole = 2, .then = 7 }, .{ .fails = 5, .whole = 4, .then = 6 } }) |case| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        // Policy numbers up to the last failure are given out.
        h.state.computers.items[0].policy_epoch = case.then;
        const mark = &h.state.computer_marks.items[0];
        var e: u64 = 1;
        while (e <= case.fails) : (e += 1) mark.fail(e);
        mark.readWhole(case.whole);
        mark.fail(case.then);
        try h.state.check();
        const saved = try testing.allocator.alloc(u8, codec.state_size_max);
        defer testing.allocator.free(saved);
        const bytes = try codec.encodeState(h.state, 1, saved);
        const back = try testing.allocator.create(State);
        defer testing.allocator.destroy(back);
        _ = try codec.decodeState(bytes, back);
        // No failure above the one read whole is forgotten: the lowest still counts.
        try testing.expectEqual(@as(?u64, case.whole + 1), back.computer_marks.items[0].lowestFailed());
        _ = m;
    }
}

test "a bind that once gave up and then failed until its tries end closes its port, its outcome unknown" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    const bind_op = (try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }))).link_callback.op;
    try h.finish(h.lastEffect(), .gave_up);
    var ended: ?api.OperationOutcome = null;
    var steps: usize = 0;
    var close = false;
    while (ended == null and steps < 64) : (steps += 1) {
        try tickToDeadline(&h);
        // A bind is asked again while its link waits; once its time passed it ends on the tick.
        if (h.out.effects.len > 0) switch (h.lastEffect().effect) {
            .open_port => try h.finish(h.lastEffect(), .{ .failed = .port_busy }),
            else => {},
        };
        for (h.out.effects.constSlice()) |*row| switch (row.effect) {
            .close_port => close = true,
            else => {},
        };
        var seq = h.state.ring.last;
        while (seq > 0) : (seq -= 1) {
            const record = h.state.ring.get(seq) orelse break;
            switch (record.event) {
                .operation_finished => |f| if (f.op == bind_op) {
                    ended = f.outcome;
                    break;
                },
                else => {},
            }
        }
    }
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .outcome_unknown }, ended orelse return error.TestUnexpectedResult);
    try testing.expect(close);
    try h.follow();
}

test "a generation a failed swap gave out is never given again, and the computer keeps its own until a swap runs" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const save = try restoreRunning(&h, m);
    try h.finish(save, .ok);
    const swap = h.lastEffect();
    try testing.expectEqual(@as(u32, 2), swap.effect.restore_checkpoint.helper_gen);
    // While the swap is out the computer is under the helper it ran under.
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    try h.finish(swap, .{ .failed = .failed });
    try testing.expectEqual(@as(u32, 1), h.state.computers.items[0].helper_gen);
    // The next restore's swap launches generation 3, never 2 again.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    try h.driverOk();
    try testing.expectEqual(@as(u32, 3), h.lastEffect().effect.restore_checkpoint.helper_gen);
    try h.driverOk();
    try testing.expectEqual(@as(u32, 3), h.state.computers.items[0].helper_gen);
    // No helper_gen told ever went back.
    var last: u32 = 0;
    for (1..h.state.ring.last + 1) |seq| {
        const record = h.state.ring.get(seq) orelse continue;
        switch (record.event) {
            .computer_epochs => |e| {
                try testing.expect(e.helper_gen >= last);
                last = e.helper_gen;
            },
            else => {},
        }
    }
    try h.follow();
}

test "a callback port the old helper bound while a swap that then fails is out is closed" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
    try h.driverOk();
    const swap = h.lastEffect();
    try h.finish(bind, .ok);
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    _ = close orelse return error.TestUnexpectedResult;
    try h.finish(swap, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.follow();
}

test "a close that fails while a stop that then fails holds the computer keeps the port, and is asked again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    var close: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => close = row,
        else => {},
    };
    try h.finish(close orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    // The helper may outlive the stop: the port is kept, and its close asked again.
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 1), h.state.ports.len);
    try tickToDeadline(&h);
    var again: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => again = row,
        else => {},
    };
    try h.finish(again orelse return error.TestUnexpectedResult, .ok);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "both helpers exit while a swap is out: the computer is stopped whether the swap fails or runs" {
    for ([_]core.effects.DriverOutcome{ .{ .failed = .failed }, .ok }) |answer| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        const save = try restoreRunning(&h, m);
        try h.finish(save, .ok);
        const swap = h.lastEffect();
        // As the driver's sink hands them over: the replaced helper's exit, then the new one's.
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = 1 } } });
        try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = swap.effect.restore_checkpoint.helper_gen } } });
        try h.finish(swap, answer);
        try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
        try h.follow();
    }
}

/// The `close_port` among the effects the last input put out.
fn closeOut(h: *const Harness) ?core.EffectRow {
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .close_port => return row,
        else => {},
    };
    return null;
}

test "a close asked again while a stop or a swap held the computer ends once that stop or swap ran, never sent" {
    const Held = enum { stop, swap };
    for (std.enums.values(Held)) |held| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(held)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        const holding: core.EffectRow = switch (held) {
            .stop => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                break :blk h.lastEffect();
            },
            .swap => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
                try h.driverOk();
                break :blk h.lastEffect();
            },
        };
        try h.finish(bind, .ok);
        try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
        // The close waits to be asked again; the stop or the swap runs meanwhile.
        try h.finish(holding, .ok);
        // Nothing waits for the clock any more; a tick sends no close all the same.
        try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + core.limits.retry_wait_max_ns } });
        try testing.expect(closeOut(&h) == null);
        try testing.expectEqual(@as(u16, 0), h.state.ports.len);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        try h.follow();
    }
}

test "a close asked again while a stop or a swap held the computer ends with that stop or swap, at once" {
    const Held = enum { stop, swap };
    for (std.enums.values(Held)) |held| {
        var h = try Harness.init();
        defer h.deinit();
        errdefer std.debug.print("{s}\n", .{@tagName(held)});
        const m = try withRunning(&h);
        const s = m.session;
        try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
        _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
        const bind = h.lastEffect();
        const holding: core.EffectRow = switch (held) {
            .stop => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                break :blk h.lastEffect();
            },
            .swap => blk: {
                _ = try acceptedOf(try h.call(s, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = ids.make(ids.CheckpointId, 1) } } }));
                try h.driverOk();
                break :blk h.lastEffect();
            },
        };
        try h.finish(bind, .ok);
        try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
        // The stop or the swap runs; no tick of the clock follows.
        const before_end = h.state.ring.last;
        try h.finish(holding, .ok);
        try testing.expectEqual(@as(u16, 0), h.state.ports.len);
        // The close ends after what held the computer: its port closed, then itself.
        var told: [2]?std.meta.Tag(api.Event) = .{ null, null };
        var k: usize = 0;
        var seq = before_end + 1;
        var holding_done = false;
        while (seq <= h.state.ring.last) : (seq += 1) {
            const event = h.state.ring.get(seq).?.event;
            switch (event) {
                .operation_finished => |f| if (f.op == holding.op) {
                    holding_done = true;
                    continue;
                },
                else => {},
            }
            if (!holding_done) continue;
            switch (event) {
                .port_closed, .operation_finished => if (k < 2) {
                    told[k] = std.meta.activeTag(event);
                    k += 1;
                },
                else => {},
            }
        }
        try testing.expectEqual(@as(?std.meta.Tag(api.Event), .port_closed), told[0]);
        try testing.expectEqual(@as(?std.meta.Tag(api.Event), .operation_finished), told[1]);
        try testing.expectEqual(@as(u16, 0), h.state.operations.len);
        // The same port opens again at once, and a stopped computer is dropped at once.
        switch (held) {
            .stop => {
                _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .start = .{ .computer = m.base } } }));
                try h.driverOk();
                try h.run(try askedGen(m.base, h.state.computers.items[0].helper_gen, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
                _ = try acceptedOf(try h.call(s, m.next + 3, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
                try h.driverOk();
                try h.driverOk();
                _ = try acceptedOf(try h.call(s, m.next + 4, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
                // The stop and the close of the callback port it started.
                const stop_rows = h.out.effects;
                for (stop_rows.constSlice()) |row| try h.finish(row, .ok);
                _ = try acceptedOf(try h.call(s, m.next + 5, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
            },
            .swap => {
                try h.run(try askedGen(m.base, h.state.computers.items[0].helper_gen, "https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"));
                _ = try acceptedOf(try h.call(s, m.next + 3, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
            },
        }
        try h.follow();
    }
}

/// Approves `n` links of `m.base` with callbacks, binds each port while a stop holds the
/// computer, fails each port's close, then fails the stop: the computer runs again, a close of
/// each port waiting to be asked again. Returns the next call number.
fn closesWaiting(h: *Harness, m: anytype, n: usize) !u64 {
    var number = m.next;
    var binds: [3]core.EffectRow = undefined;
    for (0..n) |i| {
        var buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://accounts.example.com/auth?redirect_uri=http://localhost:{d}/cb", .{8085 + i});
        try h.run(try asked(m.base, url));
        _ = try acceptedOf(try h.call(m.session, number, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
        number += 1;
        binds[i] = h.lastEffect();
    }
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    number += 1;
    const stop = h.lastEffect();
    for (binds[0..n]) |bind| {
        try h.finish(bind, .ok);
        try h.finish(closeOut(h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    }
    try h.finish(stop, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, stateOf(h, m.base));
    return number;
}

test "a checkpoint whose helper exited ends the run of a computer full of links and waiting closes in one input" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    var number = try closesWaiting(&h, m, 3);
    for (0..limits.links_per_computer) |_| try h.run(try asked(m.base, "https://accounts.example.com/auth"));
    _ = try acceptedOf(try h.call(m.session, number, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    number += 1;
    const checkpoint = h.lastEffect();
    try h.run(exitOf(&h, m.base));
    try h.finish(checkpoint, .ok);
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try h.follow();
}

test "a helper that exits by itself takes the closes waiting for it along, at once" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const number = try closesWaiting(&h, m, 1);
    try h.run(exitOf(&h, m.base));
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.follow();
}

test "a computer whose stop ran while a close of its port waited is dropped at once" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    try h.run(try asked(m.base, "https://accounts.example.com/auth?redirect_uri=http://localhost:8085/cb"));
    _ = try acceptedOf(try h.call(s, m.next, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    const bind = h.lastEffect();
    _ = try acceptedOf(try h.call(s, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop = h.lastEffect();
    try h.finish(bind, .ok);
    try h.finish(closeOut(&h) orelse return error.TestUnexpectedResult, .{ .failed = .failed });
    try h.finish(stop, .ok);
    // No tick of the clock: the drop is taken.
    _ = try acceptedOf(try h.call(s, m.next + 2, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    try h.follow();
}

test "a tick that expires every link while binds waiting for them are due tells no more than one input holds" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var number: u64 = 1;
    // Computers that run, enough to hold every link the table has.
    const count = (limits.links + limits.links_per_computer - 1) / limits.links_per_computer;
    var computers: [limits.computers]ids.ComputerId = undefined;
    for (0..count) |c| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "c{d}", .{c});
        computers[c] = (try acceptedOf(try h.call(s, number, try setupCall(name)))).computer.computer;
        number += 1;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, number, .{ .computers = .{ .start = .{ .computer = computers[c] } } }));
        number += 1;
        try h.driverOk();
    }
    // Binds waiting to be asked again, each for a link, and links that only wait: every link
    // the table holds.
    const binds = @min(9, limits.links / 2, limits.ports_per_computer);
    for (0..limits.links) |i| {
        const computer = computers[i % count];
        var url_buf: [128]u8 = undefined;
        const url = if (i < binds)
            try std.fmt.bufPrint(&url_buf, "https://accounts.example.com/auth?redirect_uri=http://localhost:{d}/cb", .{8085 + i})
        else
            "https://accounts.example.com/auth";
        try h.run(try asked(computer, url));
        if (i < binds) {
            _ = try acceptedOf(try h.call(s, number, .{ .links = .{ .approve = .{ .link = h.state.links.items[h.state.links.len - 1].id } } }));
            number += 1;
            try h.finish(h.lastEffect(), .{ .failed = .port_busy });
        }
    }
    try testing.expectEqual(@as(u16, limits.links), h.state.links.len);
    // Every link's time passes, and every bind's wait: one tick ends no more binds than its
    // bound, and asks for the clock again at once for the rest.
    const now = limits.link_ttl_ns + 1;
    try h.run(.{ .clock = .{ .awake_ns = now } });
    try testing.expectEqual(@as(usize, binds - limits.waits_ended_per_tick), h.state.operations.len);
    try testing.expectEqual(@as(usize, binds - limits.waits_ended_per_tick), h.state.ports.len);
    try testing.expectEqual(@as(?u64, now), h.out.deadline_awake_ns);
    // The core takes as many ticks as it asks.
    var ticks: usize = 0;
    while (h.out.deadline_awake_ns) |due| : (ticks += 1) {
        if (ticks > 64) return error.TestUnexpectedResult;
        try h.run(.{ .clock = .{ .awake_ns = @max(due, h.state.awake_ns) } });
    }
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Held requests and the lines of asks
// ---------------------------------------------------------------------------------------------

/// A request `computer`'s helper of `gen` holds, of fingerprint `fp` repeated, to `host`.
fn heldOf(computer: ids.ComputerId, gen: u32, fp: u8, host: []const u8, version: u64, copies: u16) !input.Raw {
    return .{ .observation = .{ .held = .{
        .computer = computer,
        .helper_gen = gen,
        .fingerprint = @splat(fp),
        .host = try api.Host.init(host),
        .port = 443,
        .method = try api.RuleMethod.init("GET"),
        .path = try api.RulePath.init("/"),
        .body_sha256 = null,
        .rule_version = version,
        .copies = copies,
    } } };
}

fn genOf(h: *const Harness, computer: ids.ComputerId) u32 {
    return h.state.computers.items[state_index(h, computer)].helper_gen;
}

fn askRevisionOf(h: *const Harness, computer: ids.ComputerId) u64 {
    return h.state.computers.items[state_index(h, computer)].ask_revision;
}

fn lineAt(h: *const Harness, computer: ids.ComputerId, fp: u8) ?*const api.AskLineRow {
    const key: [32]u8 = @splat(fp);
    for (h.state.ask_lines.constSlice()) |*l| {
        if (l.computer == computer and std.mem.eql(u8, &l.fingerprint, &key)) return l;
    }
    return null;
}

fn linesOf(h: *const Harness, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (h.state.ask_lines.constSlice()) |*l| n += @intFromBool(l.computer == computer);
    return n;
}

/// Your answer to the line of `fp`, on the ask as it is now.
fn answerLine(h: *Harness, s: ids.SessionId, number: u64, computer: ids.ComputerId, fp: u8, action: api.AskAction) !api.Reply {
    const line = lineAt(h, computer, fp) orelse return error.TestUnexpectedResult;
    return h.call(s, number, .{ .network = .{ .answer_ask = .{ .computer = computer, .fingerprint = @splat(fp), .line = line.line, .action = action, .revision = askRevisionOf(h, computer) } } });
}

fn answerOut(h: *const Harness) ?effects.AnswerAsk {
    for (h.out.effects.constSlice()) |*row| switch (row.effect) {
        .answer_ask => |a| return a,
        else => {},
    };
    return null;
}

const effects = core.effects;

test "an answer whose reply was lost stays answered and goes again, the same, even once the helper refuses a copy" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "api.example.com", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    const first = answerOut(&h) orelse return error.TestUnexpectedResult;
    // The reply is lost: the helper may hold the answer. The line keeps it, and no second answer
    // is taken that could meet the first (`YesSpentOnce`).
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    try testing.expectEqual(refused(.operation_under_way), try answerLine(&h, m.session, m.next + 1, m.base, 1, .deny));
    try tickToDeadline(&h);
    const again = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(first.line, again.line);
    try testing.expectEqual(first.action, again.action);
    try testing.expectEqual(first.version, again.version);
    // The helper refuses the copy: it may still hold the first, so the line keeps its answer
    // and takes no other.
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    try testing.expectEqual(api.AskAction.allow_once, lineAt(&h, m.base, 1).?.answer.?);
    try testing.expectEqual(refused(.operation_under_way), try answerLine(&h, m.session, m.next + 2, m.base, 1, .deny));
    try h.follow();
}

test "an Allow once after a secret was attached goes under the helper's rule version, not the computer's number" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const held_at = h.state.computers.items[state_index(&h, m.base)].policy_epoch;
    try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "api.example.com", held_at, 1));
    const added = try acceptedOf(try h.call(m.session, m.next, try secretAdd("GH", "api.github.com", "ghp_value")));
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .secrets = .{ .attach = .{ .secret = added.secret.secret, .computer = m.base, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    // The attachment raised the computer's number; the helper's rules did not change.
    try testing.expect(h.state.computers.items[state_index(&h, m.base)].policy_epoch > held_at);
    _ = try acceptedOf(try answerLine(&h, m.session, m.next + 2, m.base, 1, .allow_once));
    try testing.expectEqual(held_at, (answerOut(&h) orelse return error.TestUnexpectedResult).version);
}

test "a computer holding its share of lines never starves another, and a line set aside frees its place" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const other = (try acceptedOf(try h.call(m.session, m.next, try setupCall("other")))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = other } } }));
    try h.driverOk();
    const gen = genOf(&h, m.base);
    // Main holds a request for every line the table has: it shows only its share.
    for (0..limits.ask_lines) |i| try h.run(try heldOf(m.base, gen, @intCast(i + 1), "api.example.com", 0, 1));
    try testing.expectEqual(@as(usize, limits.ask_lines_per_computer), linesOf(&h, m.base));
    try h.run(try heldOf(other, genOf(&h, other), 200, "api.example.com", 0, 1));
    try testing.expectEqual(@as(usize, 1), linesOf(&h, other));
    // A line whose request still waits is not set aside; once it ended unanswered, it is, and
    // a new request takes its place.
    const first = lineAt(&h, m.base, 1).?.line;
    const dismiss: api.MutationCall = .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(1), .line = first } } };
    try testing.expectEqual(refused(.operation_under_way), try h.call(m.session, m.next + 2, dismiss));
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .how = .limit } } });
    _ = try acceptedOf(try h.call(m.session, m.next + 3, dismiss));
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try testing.expectEqual(@as(usize, limits.ask_lines_per_computer - 1), linesOf(&h, m.base));
    try h.run(try heldOf(m.base, gen, 250, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, 250) != null);
    // Full again, a new request takes the place of the oldest line not answered.
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(2), .how = .limit } } });
    try h.run(try heldOf(m.base, gen, 251, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, 2) == null);
    try testing.expect(lineAt(&h, m.base, 251) != null);
    try h.follow();
}

test "a copy of a request whose answer was never confirmed sends the same answer again" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    try h.finish(h.lastEffect(), .gave_up);
    for (0..limits.retries_max) |_| {
        try tickToDeadline(&h);
        try h.finish(h.lastEffect(), .gave_up);
    }
    // The answer is no longer under way; the line still holds it.
    try testing.expect(answerOut(&h) == null);
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    const again = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.allow_once, again.action);
    // The helper says the yes was spent: the line closes.
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = again.line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try h.follow();
}

test "an Always deny that passes an Allow & add under way keeps the rule the Allow & add adds" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try h.run(try heldOf(m.base, gen, 2, "ads.example.com", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
    var widening: ?core.EffectRow = null;
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .change_rules => widening = row,
        else => {},
    };
    _ = try acceptedOf(try answerLine(&h, m.session, m.next + 1, m.base, 2, .always_deny));
    // The widening, applied after the narrowing was asked, is in force.
    try h.finish(widening orelse return error.TestUnexpectedResult, .ok);
    var allows = false;
    for (h.state.rules.constSlice()) |*r| {
        if (r.computer == m.base and r.rule.action == .allow and r.rule.host.eql(&try api.Host.init("api.example.com"))) allows = true;
    }
    try testing.expect(allows);
    try h.follow();
}

test "a copy joining a line keeps the ask's revision, and the same count told again changes nothing" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    const revision = askRevisionOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 2));
    try testing.expectEqual(revision, askRevisionOf(&h, m.base));
    try testing.expectEqual(@as(u16, 2), lineAt(&h, m.base, 1).?.copies);
    // Told again on reconnecting: the same two copies.
    const last = h.state.lastEvent();
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 2));
    try testing.expectEqual(@as(u16, 2), lineAt(&h, m.base, 1).?.copies);
    try testing.expectEqual(last, h.state.lastEvent());
    // An answer given on the ask as it was when the copy joined still holds.
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .network = .{ .answer_ask = .{ .computer = m.base, .fingerprint = @splat(1), .line = lineAt(&h, m.base, 1).?.line, .action = .deny, .revision = revision } } }));
    try h.follow();
}

test "a line is shown once its burst's time passed, and one left unanswered long ago is not joined" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    const revision = askRevisionOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try h.run(try heldOf(m.base, gen, 2, "api.example.com", 0, 1));
    // Gathered: on no ask yet, and not answered.
    try testing.expectEqual(revision, askRevisionOf(&h, m.base));
    try testing.expectEqual(refused(.expired), try answerLine(&h, m.session, m.next, m.base, 1, .deny));
    try h.follow();
    try testing.expectEqual(@as(usize, 0), h.follower.view().ask_lines.len);
    try tickToDeadline(&h);
    try testing.expect(askRevisionOf(&h, m.base) > revision);
    try h.follow();
    try testing.expectEqual(@as(usize, 2), h.follower.view().ask_lines.len);
    // Ended unanswered, then sent again long after: a new line.
    const first = lineAt(&h, m.base, 1).?.line;
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .how = .limit } } });
    try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + limits.ask_rejoin_ns } });
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, 1).?.line != first);
    try h.follow();
}

test "a yes spent or a hold ended told by an older helper changes no line" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    const line = lineAt(&h, m.base, 1).?.line;
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen - 1, .fingerprint = @splat(1), .line = line } } });
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen - 1, .fingerprint = @splat(1), .how = .limit } } });
    try testing.expectEqual(api.AskLineStatus.held, lineAt(&h, m.base, 1).?.status);
}

/// The effect rows of the last input, of a rule change and of an answer.
fn rulesRow(h: *const Harness) ?core.EffectRow {
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .change_rules => return row,
        else => {},
    };
    return null;
}
fn answerRow(h: *const Harness) ?core.EffectRow {
    for (h.out.effects.constSlice()) |row| switch (row.effect) {
        .answer_ask => return row,
        else => {},
    };
    return null;
}

/// Gives up on the answer under way until no try is left.
fn exhaustAnswer(h: *Harness, row: core.EffectRow) !void {
    try h.finish(row, .gave_up);
    for (0..limits.retries_max) |_| {
        try tickToDeadline(h);
        try h.finish(answerRow(h) orelse return error.TestUnexpectedResult, .gave_up);
    }
}

test "an Allow & add sent again carries the number of the rule it added" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
    const first = answerOut(&h) orelse return error.TestUnexpectedResult;
    const rules = rulesRow(&h) orelse return error.TestUnexpectedResult;
    const answer = answerRow(&h) orelse return error.TestUnexpectedResult;
    try h.finish(rules, .ok);
    try exhaustAnswer(&h, answer);
    // A copy comes: the answer goes again, under the rule's number.
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    const again = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.allow_and_add, again.action);
    try testing.expectEqual(first.version, again.version);
}

test "an answered line set aside is withdrawn at the helper with a Deny, and closes once the helper used its yes up" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    try exhaustAnswer(&h, h.lastEffect());
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .how = .limit } } });
    const line = lineAt(&h, m.base, 1).?.line;
    // Its yes may be kept at the helper: setting it aside sends a Deny that uses it up, so the
    // same request sent again never passes without asking.
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(1), .line = line } } }));
    const withdrawn = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.deny, withdrawn.action);
    try testing.expectEqual(line, withdrawn.line);
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    try h.finish(answerRow(&h).?, .ok);
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try h.follow();
}

test "a Deny withdrawing a yes the helper took, refused by the helper, keeps the line answered until a Deny reaches it" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    const line = lineAt(&h, m.base, 1).?.line;
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    // The helper took the yes; the program went before using it.
    try h.finish(answerRow(&h).?, .ok);
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .how = .closed } } });
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(1), .line = line } } }));
    // The helper refuses the Deny (its answers log failed, or its boundary is down): it still
    // keeps the yes, so the line stays answered Deny, never reopened or dropped.
    try h.finish(answerRow(&h).?, .{ .failed = .failed });
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    try testing.expectEqual(api.AskAction.deny, lineAt(&h, m.base, 1).?.answer.?);
    // Set aside again: the Deny goes again, and the line waits for the helper.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(1), .line = line } } }));
    try testing.expectEqual(api.AskAction.deny, (answerOut(&h) orelse return error.TestUnexpectedResult).action);
    try testing.expect(lineAt(&h, m.base, 1) != null);
    try h.finish(answerRow(&h).?, .{ .failed = .failed });
    // A copy of the request sends it too.
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try testing.expectEqual(api.AskAction.deny, (answerOut(&h) orelse return error.TestUnexpectedResult).action);
    try h.finish(answerRow(&h).?, .ok);
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try h.follow();
}

test "a line set aside while its first answer is on its way closes when the helper refuses that answer" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    var number = m.next;
    for ([_]api.AskAction{ .allow_once, .deny }, 1..) |action, i| {
        const fp: u8 = @intCast(i);
        try h.run(try heldOf(m.base, gen, fp, "api.example.com", 0, 1));
        const line = lineAt(&h, m.base, fp).?.line;
        _ = try acceptedOf(try answerLine(&h, m.session, number, m.base, fp, action));
        number += 1;
        const answer = answerRow(&h).?;
        try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(fp), .how = .closed } } });
        _ = try acceptedOf(try h.call(m.session, number, .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(fp), .line = line } } }));
        number += 1;
        // The helper refuses the only answer it was sent: it holds nothing of the line, and the
        // line you set aside closes, with nothing more sent.
        try h.finish(answer, .{ .failed = .failed });
        try testing.expect(answerRow(&h) == null);
        try testing.expect(lineAt(&h, m.base, fp) == null);
    }
    try h.follow();
}

test "a computer whose every line was answered and abandoned asks again once you set them aside" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    var number = m.next;
    // Each of the computer's lines answered Allow once, the program gone before the yes was used.
    for (0..limits.ask_lines_per_computer) |i| {
        const fp: u8 = @intCast(i + 1);
        try h.run(try heldOf(m.base, gen, fp, "api.example.com", 0, 1));
        _ = try acceptedOf(try answerLine(&h, m.session, number, m.base, fp, .allow_once));
        number += 1;
        try h.finish(answerRow(&h).?, .ok);
        try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(fp), .how = .closed } } });
    }
    // The ask is full: a new request opens no line.
    const extra: u8 = @intCast(limits.ask_lines_per_computer + 1);
    try h.run(try heldOf(m.base, gen, extra, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, extra) == null);
    // Set aside, each is withdrawn, and closes once the helper used its yes up.
    for (0..limits.ask_lines_per_computer) |i| {
        const fp: u8 = @intCast(i + 1);
        const line = lineAt(&h, m.base, fp).?.line;
        _ = try acceptedOf(try h.call(m.session, number, .{ .network = .{ .dismiss_ask = .{ .computer = m.base, .fingerprint = @splat(fp), .line = line } } }));
        number += 1;
        try h.finish(answerRow(&h).?, .ok);
        try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(fp), .line = line } } });
    }
    try h.run(try heldOf(m.base, gen, extra, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, extra) != null);
    try h.follow();
}

test "an Allow & add whose rule failed is withdrawn at the helper with a Deny of its line, never left to apply under a later rule" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    const line = lineAt(&h, m.base, 1).?.line;
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
    const rules = rulesRow(&h) orelse return error.TestUnexpectedResult;
    const answer = answerRow(&h) orelse return error.TestUnexpectedResult;
    // The helper wrote the answer, waiting for the rule; the rule fails.
    try h.finish(answer, .ok);
    try h.finish(rules, .{ .failed = .failed });
    const withdrawn = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.deny, withdrawn.action);
    try testing.expectEqual(line, withdrawn.line);
    try h.finish(answerRow(&h).?, .ok);
    // The helper used the yes up: the line closes.
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try h.follow();
}

/// How the operation `op` ended, as the last events tell it.
fn endOf(h: *const Harness, op: ids.OperationId) ?api.OperationOutcome {
    var seq = h.state.ring.last;
    while (seq > 0) : (seq -= 1) {
        const record = h.state.ring.get(seq) orelse return null;
        switch (record.event) {
            .operation_finished => |*f| if (f.op == op) return f.outcome,
            else => {},
        }
    }
    return null;
}

test "an Allow & add is told failed to who asked when its rule failed, whichever of its two operations ends first" {
    for ([_]bool{ true, false }) |answer_first| for ([_]bool{ true, false }) |rule_holds| {
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "new.example", 0, 1));
        const op = (try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add))).op;
        const rules = rulesRow(&h) orelse return error.TestUnexpectedResult;
        const answer = answerRow(&h) orelse return error.TestUnexpectedResult;
        if (answer_first) try h.finish(answer, .ok);
        try h.finish(rules, if (rule_holds) .ok else .{ .failed = .failed });
        if (!answer_first) try h.finish(answer, .ok);
        const told: api.OperationOutcome = if (rule_holds) .done else .{ .failed = .driver_failed };
        try testing.expectEqualDeep(@as(?api.OperationOutcome, told), endOf(&h, op));
        try testing.expectEqual(@as(usize, @intFromBool(rule_holds)), h.state.rules.len);
    };
}

test "an Allow & add whose rule failed while its answer was on its way is withdrawn once that answer is done" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
    const rules = rulesRow(&h) orelse return error.TestUnexpectedResult;
    const answer = answerRow(&h) orelse return error.TestUnexpectedResult;
    try h.finish(rules, .{ .failed = .failed });
    try h.finish(answer, .ok);
    const withdrawn = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.deny, withdrawn.action);
}

test "an answer the helper never confirmed is sent again, its tries from zero, once the engine reaches the helper again" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    const line = lineAt(&h, m.base, 1).?.line;
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
    const first = answerOut(&h) orelse return error.TestUnexpectedResult;
    const answer = answerRow(&h) orelse return error.TestUnexpectedResult;
    try h.finish(rulesRow(&h) orelse return error.TestUnexpectedResult, .ok);
    try exhaustAnswer(&h, answer);
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    // An older helper reached says nothing of the one there is now.
    try h.run(.{ .observation = .{ .helper_listening = .{ .computer = m.base, .helper_gen = gen - 1 } } });
    try testing.expect(answerRow(&h) == null);
    // No copy comes; the engine reaches the helper again: the answer goes, as it was given.
    try h.run(.{ .observation = .{ .helper_listening = .{ .computer = m.base, .helper_gen = gen } } });
    const again = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.allow_and_add, again.action);
    try testing.expectEqual(first.version, again.version);
    try exhaustAnswer(&h, answerRow(&h).?);
    // The helper had spent the yes: it says so, and the line closes.
    try h.run(.{ .observation = .{ .helper_listening = .{ .computer = m.base, .helper_gen = gen } } });
    try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .ok);
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try h.follow();
}

test "an answered line of a computer being dropped is not sent again when its helper is reached" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "new.example", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .ok);
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 1).?.status);
    // The computer's helper exits, and a drop of it is under way.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = m.base, .helper_gen = gen } } });
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .drop = .{ .computer = m.base } } }));
    // The helper of the run that ended is reached again: nothing is sent to it.
    try h.run(.{ .observation = .{ .helper_listening = .{ .computer = m.base, .helper_gen = gen } } });
    try testing.expect(answerRow(&h) == null);
}

test "an answer waiting out its pause goes at once, its tries from zero, when the engine reaches the helper again" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .deny));
    try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .gave_up);
    for (0..limits.retries_max - 1) |_| {
        try tickToDeadline(&h);
        try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .gave_up);
    }
    // One try left, and a pause before it: reached again, the helper is sent the answer now.
    try h.run(.{ .observation = .{ .helper_listening = .{ .computer = m.base, .helper_gen = gen } } });
    try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns } });
    const row = answerRow(&h) orelse return error.TestUnexpectedResult;
    try h.finish(row, .gave_up);
    for (0..limits.retries_max - 1) |_| {
        try tickToDeadline(&h);
        try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .gave_up);
    }
    try tickToDeadline(&h);
    try testing.expect(answerRow(&h) != null);
}

test "every computer's share of ask lines fits the table at once" {
    try testing.expect(limits.ask_lines >= limits.computers * limits.ask_lines_per_computer);
}

test "an ask line shows the rule that holds its request, and the tool a tool rule holds a model call for" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    var raw = try heldOf(m.base, genOf(&h, m.base), 1, "api.anthropic.com", 0, 1);
    raw.observation.held.rule = try api.RuleId.init("hold-anthropic-web-fetch");
    raw.observation.held.tool = try api.ToolKind.init("web_fetch_20250910");
    try h.run(raw);
    const line = lineAt(&h, m.base, 1) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("hold-anthropic-web-fetch", line.rule.slice());
    try testing.expectEqualStrings("web_fetch_20250910", line.tool.slice());
    // A rule id or a tool kind an ask line cannot show as it is is refused.
    var bad = raw;
    bad.observation.held.rule = try api.RuleId.init("a b");
    try testing.expectError(error.InvalidInput, input.validate(&bad));
    bad = raw;
    bad.observation.held.tool = try api.ToolKind.init("a\"b");
    try testing.expectError(error.InvalidInput, input.validate(&bad));
}

test "an Always deny on a line a tool rule holds denies that tool on its host, and an Allow & add on a line a rule holds is refused" {
    const host = try api.Host.init("api.anthropic.com");
    // Always deny: a deny of the tool alone, so the host's other model calls still go on.
    {
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        var raw = try heldOf(m.base, genOf(&h, m.base), 1, "api.anthropic.com", 0, 1);
        raw.observation.held.rule = try api.RuleId.init("hold-anthropic-web-fetch");
        raw.observation.held.tool = try api.ToolKind.init("web_fetch_20250910");
        try h.run(raw);
        _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .always_deny));
        var found: ?api.Rule = null;
        for (h.state.rules.constSlice()) |*r| {
            if (r.computer == m.base and std.mem.startsWith(u8, r.rule.id.slice(), "ask-")) found = r.rule;
        }
        const rule = found orelse return error.TestUnexpectedResult;
        try testing.expectEqual(api.RuleAction.deny, rule.action);
        try testing.expect(rule.host.eql(&host));
        switch (rule.tool) {
            .equals => |*k| try testing.expectEqualStrings("web_fetch_20250910", k.slice()),
            .none, .any, .versioned_prefix => return error.TestUnexpectedResult,
        }
        try testing.expect(rule.method.len == 0 and rule.path.len == 0);
        try h.follow();
    }
    // When the shown tool kind had bytes replaced (`?`) or a secret masked (`*`), an exact
    // `equals` rule would miss the real tool; Always deny denies any tool on that host instead.
    for ([_][]const u8{ "web_fetch_??", "web_fetch_****" }) |masked| {
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        var raw = try heldOf(m.base, genOf(&h, m.base), 1, "api.anthropic.com", 0, 1);
        raw.observation.held.rule = try api.RuleId.init("hold-anthropic-web-fetch");
        raw.observation.held.tool = try api.ToolKind.init(masked);
        try h.run(raw);
        _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .always_deny));
        var found: ?api.Rule = null;
        for (h.state.rules.constSlice()) |*r| {
            if (r.computer == m.base and std.mem.startsWith(u8, r.rule.id.slice(), "ask-")) found = r.rule;
        }
        const rule = found orelse return error.TestUnexpectedResult;
        try testing.expectEqual(api.RuleAction.deny, rule.action);
        try testing.expect(rule.host.eql(&host));
        switch (rule.tool) {
            .any => {},
            .none, .equals, .versioned_prefix => return error.TestUnexpectedResult,
        }
        try h.follow();
    }
    // Allow & add: an allow never wins over the hold that holds the line, so it adds nothing
    // and is refused; on a line held as its host is not listed, it adds the host.
    for ([_]struct { rule: []const u8, tool: []const u8 }{
        .{ .rule = "hold-anthropic-web-fetch", .tool = "web_fetch_20250910" },
        .{ .rule = "hold-messages", .tool = "" },
    }) |held| {
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        var raw = try heldOf(m.base, genOf(&h, m.base), 1, "api.anthropic.com", 0, 1);
        raw.observation.held.rule = try api.RuleId.init(held.rule);
        raw.observation.held.tool = try api.ToolKind.init(held.tool);
        try h.run(raw);
        const rules = h.state.rules.len;
        const ops = h.state.operations.len;
        try testing.expectEqualDeep(api.Reply{ .refused = .invalid_input }, try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
        try testing.expectEqual(rules, h.state.rules.len);
        try testing.expectEqual(ops, h.state.operations.len);
        try testing.expectEqual(api.AskLineStatus.held, (lineAt(&h, m.base, 1) orelse return error.TestUnexpectedResult).status);
        // Allow once still answers it.
        _ = try acceptedOf(try answerLine(&h, m.session, m.next + 1, m.base, 1, .allow_once));
        try h.follow();
    }
    {
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "api.example.com", 0, 1));
        _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_and_add));
        try h.follow();
    }
}

// ---------------------------------------------------------------------------------------------
// Extensions (`importing-an-extension`, `import-then-install`)
// ---------------------------------------------------------------------------------------------

const acme_id = "acme";
const acme_digest: [32]u8 = @splat(4);

/// A rule of yours, of no extension.
fn userRule(id: []const u8, action: api.RuleAction, host: []const u8, tool: api.ToolMatch) !api.Rule {
    var r = try acmeRule(id, action, host, tool);
    r.extension = .{};
    return r;
}

/// A rule of the extension `acme` on `host`.
fn acmeRule(id: []const u8, action: api.RuleAction, host: []const u8, tool: api.ToolMatch) !api.Rule {
    return .{
        .id = try api.RuleId.init(id),
        .action = action,
        .host = try api.Host.init(host),
        .method = .{},
        .path = .{},
        .reason = try api.RuleReason.init(switch (action) {
            .hold => "Allow it?",
            .allow, .deny => "",
        }),
        .tool = tool,
        .extension = try api.ExtensionId.init(acme_id),
    };
}

/// Stages `items` for an install or an enable of `acme` on `computer`, each as the engine
/// stages it: a part of its own, numbered.
fn stage(h: *Harness, computer: ids.ComputerId, items: []const input.ExtensionItem) !void {
    for (items, 0..) |item, i| {
        try h.run(.{ .extension_part = .{
            .computer = computer,
            .id = try api.ExtensionId.init(acme_id),
            .digest = acme_digest,
            .index = @intCast(i),
            .total = @intCast(items.len),
            .item = item,
        } });
    }
}

/// An install or an enable of `acme`, sealed with the count of its parts.
fn activate(h: *Harness, session: ids.SessionId, number: u64, comptime which: enum { install, enable }, computer: ids.ComputerId, staged: u16) !api.Reply {
    const change: api.ExtensionInstall = .{ .computer = computer, .id = try api.ExtensionId.init(acme_id), .shown_digest = acme_digest };
    const c: api.MutationCall = .{ .extensions = switch (which) {
        .install => .{ .install = change },
        .enable => .{ .enable = change },
    } };
    return h.callStaged(session, number, c, staged);
}

fn disableCall(computer: ids.ComputerId) !api.MutationCall {
    return .{ .extensions = .{ .disable = .{ .computer = computer, .id = try api.ExtensionId.init(acme_id) } } };
}

fn removeCall() !api.MutationCall {
    return .{ .extensions = .{ .remove = .{ .id = try api.ExtensionId.init(acme_id) } } };
}

fn hostListed(c: *const api.ComputerRow, host: []const u8) bool {
    for (c.hosts.constSlice()) |*h| if (std.mem.eql(u8, h.slice(), host)) return true;
    return false;
}

fn rulesOfAcme(h: *const Harness) usize {
    var n: usize = 0;
    for (h.state.rules.constSlice()) |*r| {
        if (std.mem.eql(u8, r.rule.extension.slice(), acme_id)) n += 1;
    }
    return n;
}

test "extension-manifest-inspect-enable-and-prefill: an install takes in its staged hosts and rules once applied, a disable takes its rules out and leaves its hosts, an enable puts them back, a remove drops its rows" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    var n = m.next;
    const items = [_]input.ExtensionItem{
        .{ .host = try api.Host.init("api.acme.dev") },
        .{ .read_host = try api.Host.init("api.acme.dev") },
        .{ .rule = try acmeRule("allow-acme-search", .allow, "api.acme.dev", .{ .versioned_prefix = try api.ToolKind.init("search_") }) },
        .{ .rule = try acmeRule("hold-acme-delete", .hold, "api.acme.dev", .any) },
    };
    try stage(&h, m.base, &items);
    // Staged parts change no computer: nothing of them is taken in before the change is applied.
    try testing.expectEqual(@as(usize, 0), h.state.rules.len);
    try testing.expect(!hostListed(&h.state.computers.items[0], "api.acme.dev"));
    _ = try acceptedOf(try activate(&h, m.session, n, .install, m.base, items.len));
    n += 1;
    try testing.expectEqual(@as(usize, 0), h.state.rules.len);
    try testing.expectEqual(@as(usize, 0), h.state.extensions.len);
    try h.driverOk();
    try h.follow();
    const c = &h.state.computers.items[0];
    try testing.expect(hostListed(c, "api.acme.dev"));
    try testing.expectEqual(@as(usize, 1), c.read_hosts.len);
    try testing.expectEqual(@as(usize, 2), rulesOfAcme(&h));
    try testing.expectEqual(@as(usize, 1), h.state.extensions.len);
    try testing.expect(h.state.extensions.items[0].enabled);
    try testing.expectEqual(@as(usize, 0), h.state.extension_staging.len);

    // Installed already: an install is refused, and so is a remove while it is enabled.
    try testing.expectEqualDeep(refused(.extension_installed), try activate(&h, m.session, n, .install, m.base, 0));
    n += 1;
    try testing.expectEqualDeep(refused(.extension_enabled), try h.call(m.session, n, try removeCall()));
    n += 1;
    try testing.expectEqualDeep(refused(.extension_enabled), try activate(&h, m.session, n, .enable, m.base, 0));
    n += 1;

    // A disable that only narrows is in force from its call on.
    _ = try acceptedOf(try h.call(m.session, n, try disableCall(m.base)));
    n += 1;
    try testing.expectEqual(@as(usize, 0), rulesOfAcme(&h));
    try testing.expect(!h.state.extensions.items[0].enabled);
    try testing.expect(hostListed(&h.state.computers.items[0], "api.acme.dev"));
    try h.driverOk();
    try h.follow();
    // Disabled again: nothing to do.
    try testing.expectEqualDeep(api.Reply{ .accepted = .unchanged }, try h.call(m.session, n, try disableCall(m.base)));
    n += 1;

    // An enable stages the rules again, and takes them in once applied.
    try stage(&h, m.base, items[2..]);
    _ = try acceptedOf(try activate(&h, m.session, n, .enable, m.base, 2));
    n += 1;
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(@as(usize, 2), rulesOfAcme(&h));
    try testing.expect(h.state.extensions.items[0].enabled);

    // Disabled, then removed: its row goes, its hosts stay.
    _ = try acceptedOf(try h.call(m.session, n, try disableCall(m.base)));
    n += 1;
    try h.driverOk();
    const removed = try acceptedOf(try h.call(m.session, n, try removeCall()));
    try testing.expectEqualStrings(acme_id, removed.extension_removed.id.slice());
    try testing.expectEqual(@as(usize, 0), h.state.extensions.len);
    try testing.expect(hostListed(&h.state.computers.items[0], "api.acme.dev"));
    try h.follow();
}

test "an extension's disable is in force from its call when no rule it takes out can weaken a verdict, and once applied when one can" {
    const Case = struct { rules: []const input.ExtensionItem, user: ?api.Rule, narrows: bool };
    const tool_deny = try acmeRule("deny-acme-admin", .deny, "api.acme.dev", .{ .equals = try api.ToolKind.init("admin") });
    const tool_hold = try acmeRule("hold-acme-delete", .hold, "api.acme.dev", .any);
    const request_deny = try acmeRule("deny-acme-upload", .deny, "api.acme.dev", .none);
    var user_allow = try acmeRule("mine", .allow, "api.acme.dev", .any);
    user_allow.extension = .{};
    var user_hold = try acmeRule("mine", .hold, "api.acme.dev", .any);
    user_hold.extension = .{};
    const cases = [_]Case{
        // A tool rule that denies, with no weaker tool rule left on its host: a tool it denied is
        // denied by none.
        .{ .rules = &.{.{ .rule = tool_deny }}, .user = null, .narrows = true },
        // The same with a tool rule of yours that allows: what it denied may now pass.
        .{ .rules = &.{.{ .rule = tool_deny }}, .user = user_allow, .narrows = false },
        // A hold of yours left is weaker than a deny taken out.
        .{ .rules = &.{.{ .rule = tool_deny }}, .user = user_hold, .narrows = false },
        // A hold of yours left is not weaker than a hold taken out.
        .{ .rules = &.{.{ .rule = tool_hold }}, .user = user_hold, .narrows = true },
        // A rule that denies requests: what it denied may now pass.
        .{ .rules = &.{.{ .rule = request_deny }}, .user = null, .narrows = false },
    };
    for (cases) |case| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        var n = m.next;
        if (case.user) |r| {
            _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = r } } }));
            n += 1;
            try h.driverOk();
        }
        try stage(&h, m.base, case.rules);
        _ = try acceptedOf(try activate(&h, m.session, n, .install, m.base, @intCast(case.rules.len)));
        n += 1;
        try h.driverOk();
        try testing.expectEqual(case.rules.len, rulesOfAcme(&h));
        _ = try acceptedOf(try h.call(m.session, n, try disableCall(m.base)));
        const op = h.state.operations.items[h.state.operations.len - 1];
        try testing.expectEqual(case.narrows, op.work.apply_extension.narrowing);
        // In force from the call when it narrows; still there until applied when it widens.
        try testing.expectEqual(@as(usize, if (case.narrows) 0 else case.rules.len), rulesOfAcme(&h));
        try h.driverOk();
        try testing.expectEqual(@as(usize, 0), rulesOfAcme(&h));
        try h.follow();
    }
}

test "a tool rule added or removed is in force from its call when it can only narrow, as a tool no rule matches is denied, and once applied when it can widen" {
    const Edit = union(enum) { add: api.Rule, remove: []const u8 };
    const Case = struct { before: []const api.Rule, edit: Edit, narrows: bool };
    const host = "api.acme.dev";
    const allow = try userRule("allow-search", .allow, host, .{ .versioned_prefix = try api.ToolKind.init("web_search_") });
    const hold = try userRule("hold-fetch", .hold, host, .{ .versioned_prefix = try api.ToolKind.init("web_fetch_") });
    const deny = try userRule("deny-fetch", .deny, host, .{ .equals = try api.ToolKind.init("web_fetch_20250910") });
    const other_host_allow = try userRule("allow-elsewhere", .allow, "api.other.dev", .any);
    const cases = [_]Case{
        // Added: a tool rule that allows or holds lets a tool through that was denied by none.
        .{ .before = &.{}, .edit = .{ .add = allow }, .narrows = false },
        .{ .before = &.{}, .edit = .{ .add = hold }, .narrows = false },
        // Added: a tool rule that denies only narrows.
        .{ .before = &.{ allow, hold }, .edit = .{ .add = deny }, .narrows = true },
        // Taken out alone: what an allow or a hold let through is denied by none.
        .{ .before = &.{allow}, .edit = .{ .remove = "allow-search" }, .narrows = true },
        .{ .before = &.{hold}, .edit = .{ .remove = "hold-fetch" }, .narrows = true },
        .{ .before = &.{ hold, other_host_allow }, .edit = .{ .remove = "hold-fetch" }, .narrows = true },
        // Taken out with a weaker tool rule left on its host: what it held or denied may pass.
        .{ .before = &.{ hold, allow }, .edit = .{ .remove = "hold-fetch" }, .narrows = false },
        .{ .before = &.{ deny, hold }, .edit = .{ .remove = "deny-fetch" }, .narrows = false },
        // A deny taken out with none weaker left: a tool it denied is denied by none.
        .{ .before = &.{deny}, .edit = .{ .remove = "deny-fetch" }, .narrows = true },
    };
    for (cases, 0..) |case, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        var n = m.next;
        for (case.before) |r| {
            _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = r } } }));
            n += 1;
            try h.driverOk();
        }
        const held = h.state.rules.len;
        const mark = h.state.computer_marks.items[0].last_narrowing;
        _ = try acceptedOf(try h.call(m.session, n, switch (case.edit) {
            .add => |r| .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = r } } },
            .remove => |id| .{ .network = .{ .remove_rule = .{ .computer = m.base, .id = try api.RuleId.init(id) } } },
        }));
        const op = h.state.operations.items[h.state.operations.len - 1];
        try testing.expectEqual(case.narrows, op.work.change_rules.narrowing);
        // In force from the call when it narrows, and the computer's last narrowing moves with
        // it; a widening changes neither until it is applied.
        const changed: usize = switch (case.edit) {
            .add => held + 1,
            .remove => held - 1,
        };
        try testing.expectEqual(if (case.narrows) changed else held, h.state.rules.len);
        try testing.expectEqual(case.narrows, h.state.computer_marks.items[0].last_narrowing != mark);
        try h.driverOk();
        try testing.expectEqual(changed, h.state.rules.len);
        try h.follow();
    }
}

test "an extension's disable under way on one computer holds back changes of that computer alone, and an install or enable under way holds back the others' installs and enables" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var n: u64 = 1;
    var computers: [3]ids.ComputerId = undefined;
    for (&computers, [_][]const u8{ "a", "b", "c" }) |*c, name| {
        c.* = (try acceptedOf(try h.call(s, n, try setupCall(name)))).computer.computer;
        n += 1;
        try h.driverOk();
    }
    const a, const b, const c = computers;
    // A rule that denies a tool: its disable narrows, so it is retried while A may run.
    const items = [_]input.ExtensionItem{.{ .rule = try acmeRule("deny-acme-admin", .deny, "api.acme.dev", .{ .equals = try api.ToolKind.init("admin") }) }};
    for ([_]ids.ComputerId{ a, b }) |on| {
        try stage(&h, on, &items);
        _ = try acceptedOf(try activate(&h, s, n, .install, on, items.len));
        n += 1;
        try h.driverOk();
    }
    // A's disable, its helper never answering.
    _ = try acceptedOf(try h.call(s, n, try disableCall(a)));
    n += 1;
    const stuck = h.lastEffect();
    try testing.expect(h.state.operations.items[h.state.operations.len - 1].work.apply_extension.narrowing);
    // A's own changes wait for it.
    try stage(&h, a, &items);
    try testing.expectEqualDeep(api.Reply{ .refused = .operation_under_way }, try activate(&h, s, n, .enable, a, items.len));
    n += 1;
    // Another computer's install, disable and enable go on.
    try stage(&h, c, &items);
    _ = try acceptedOf(try activate(&h, s, n, .install, c, items.len));
    n += 1;
    const install_c = h.lastEffect();
    // While C's install is under way, its staged parts are kept: B's enable waits for it, and
    // B's disable, which stages nothing, does not.
    _ = try acceptedOf(try h.call(s, n, try disableCall(b)));
    n += 1;
    try h.driverOk();
    try stage(&h, b, &items);
    try testing.expectEqualDeep(api.Reply{ .refused = .operation_under_way }, try activate(&h, s, n, .enable, b, items.len));
    n += 1;
    try h.finish(install_c, .ok);
    try stage(&h, b, &items);
    _ = try acceptedOf(try activate(&h, s, n, .enable, b, items.len));
    n += 1;
    try h.driverOk();
    for ([_]ids.ComputerId{ b, c }) |on| {
        const at = for (h.state.extensions.constSlice(), 0..) |*row, i| {
            if (row.computer == on) break i;
        } else return error.TestUnexpectedResult;
        try testing.expect(h.state.extensions.items[at].enabled);
    }
    try h.finish(stuck, .ok);
    try h.follow();
}

test "an extension's install is refused for parts short, a rule id the computer holds, no room, or a change under way, and changes nothing" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    var n = m.next;
    const rule = try acmeRule("hold-acme-delete", .hold, "api.acme.dev", .any);
    // No part staged, while the call counts one.
    try testing.expectEqualDeep(refused(.invalid_input), try activate(&h, m.session, n, .install, m.base, 1));
    n += 1;
    // Parts short of the count.
    try stage(&h, m.base, &.{ .{ .host = try api.Host.init("api.acme.dev") }, .{ .rule = rule } });
    try testing.expectEqualDeep(refused(.invalid_input), try activate(&h, m.session, n, .install, m.base, 3));
    n += 1;
    // A part out of its place is dropped, and leaves the staging as it was.
    const before = h.state.extension_staging;
    try h.run(.{ .extension_part = .{ .computer = m.base, .id = try api.ExtensionId.init(acme_id), .digest = acme_digest, .index = 3, .total = 4, .item = .{ .rule = rule } } });
    try testing.expect(!h.out.changed);
    try testing.expectEqualDeep(before.items[0].items.len, h.state.extension_staging.items[0].items.len);
    // A rule of yours under the id of one it brings.
    var mine = rule;
    mine.extension = .{};
    _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = mine } } }));
    n += 1;
    try h.driverOk();
    try stage(&h, m.base, &.{.{ .rule = rule }});
    try testing.expectEqualDeep(refused(.rule_id_taken), try activate(&h, m.session, n, .install, m.base, 1));
    n += 1;
    try testing.expectEqual(@as(usize, 0), h.state.extensions.len);
    try testing.expectEqual(@as(usize, 1), h.state.rules.len);
    // More rules than the computer's share holds.
    _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .remove_rule = .{ .computer = m.base, .id = mine.id } } }));
    n += 1;
    try h.driverOk();
    var filler: usize = 0;
    while (h.state.rules.len < limits.rules_per_computer and h.state.rules.len < limits.rules) : (filler += 1) {
        var buf: [16]u8 = undefined;
        var r = mine;
        r.id = try api.RuleId.init(try std.fmt.bufPrint(&buf, "mine-{d}", .{filler}));
        r.action = .deny;
        _ = try acceptedOf(try h.call(m.session, n, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = r } } }));
        n += 1;
        try h.driverOk();
    }
    try stage(&h, m.base, &.{.{ .rule = rule }});
    try testing.expectEqualDeep(refused(.table_full), try activate(&h, m.session, n, .install, m.base, 1));
    n += 1;
    try testing.expectEqual(@as(usize, 0), h.state.extensions.len);
    try h.follow();
}

test "an extension's parts staged and no change after them, as after a crash before its call: the log replays them and takes nothing in" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const save = try testing.allocator.dupe(u8, try codec.encodeState(h.state, 1, saved_buf));
    defer testing.allocator.free(save);
    var log: Log = .{};
    const host = try api.Host.init("api.acme.dev");
    const rule = try acmeRule("hold-acme-delete", .hold, "api.acme.dev", .any);
    for ([_]input.ExtensionItem{ .{ .host = host }, .{ .rule = rule } }, 0..) |item, i| {
        try log.write(&h, 1, .{ .extension_part = .{ .computer = m.base, .id = try api.ExtensionId.init(acme_id), .digest = acme_digest, .index = @intCast(i), .total = 2, .item = item } });
    }
    const r = try codec.replay(.none, back, save, log.view());
    try testing.expectEqual(@as(usize, 2), r.applied);
    try testing.expectEqualSlices(u8, &h.digest(), &api.digest(State, back));
    try back.check();
    // Nothing of the extension is on the computer: its parts wait for a call, which a new
    // staging starts over.
    try testing.expectEqual(@as(usize, 0), back.rules.len);
    try testing.expectEqual(@as(usize, 0), back.extensions.len);
    try testing.expectEqual(@as(usize, 0), back.computers.items[0].hosts.len);
    try testing.expectEqual(@as(usize, 2), back.extension_staging.items[0].items.len);
}

test "an extension's install is refused while a revoke or an unread of a host it adds is under way, and taken once that is done" {
    const Case = struct { on: enum { allow, read }, off: enum { revoke, unread }, item: input.ExtensionItem };
    const host = try api.Host.init("api.acme.dev");
    const cases = [_]Case{
        .{ .on = .allow, .off = .revoke, .item = .{ .host = host } },
        .{ .on = .read, .off = .unread, .item = .{ .read_host = host } },
    };
    for (cases) |case| {
        var h = try Harness.init();
        defer h.deinit();
        const m = try withComputer(&h);
        var n = m.next;
        _ = try acceptedOf(try h.call(m.session, n, switch (case.on) {
            .allow => try hostCall(.allow, m.base, "api.acme.dev"),
            .read => try hostCall(.read, m.base, "api.acme.dev"),
        }));
        n += 1;
        try h.driverOk();
        // The narrowing is in force from its call on, and its helper has not applied it yet.
        _ = try acceptedOf(try h.call(m.session, n, switch (case.off) {
            .revoke => try hostCall(.revoke, m.base, "api.acme.dev"),
            .unread => try hostCall(.unread, m.base, "api.acme.dev"),
        }));
        n += 1;
        const narrowing = h.lastEffect();
        // Taken in, the host would be back on the computer while the narrowing that took it
        // out is still under way.
        try stage(&h, m.base, &.{case.item});
        try testing.expectEqualDeep(refused(.operation_under_way), try activate(&h, m.session, n, .install, m.base, 1));
        n += 1;
        try testing.expectEqual(@as(usize, 0), h.state.extensions.len);
        try h.finish(narrowing, .ok);
        try stage(&h, m.base, &.{case.item});
        _ = try acceptedOf(try activate(&h, m.session, n, .install, m.base, 1));
        try h.driverOk();
        try testing.expectEqual(@as(usize, 1), h.state.extensions.len);
        try h.follow();
    }
}

// ---------------------------------------------------------------------------------------------
// Files imported from your Mac
// ---------------------------------------------------------------------------------------------

fn importSpecOf(dest: []const u8) !api.ImportSpec {
    return .{ .source = try api.Path.init("/Users/me/app"), .dest = try api.GuestPath.init(dest), .include_ignored = false, .include_env = true, .https_remotes = false };
}

const test_summary: api.ImportSummary = .{ .files = 9, .dirs = 2, .links = 1, .bytes = 2048, .skipped_ignored = 4, .skipped_env = 0, .skipped_links_outside = 1, .skipped_special = 0, .skipped_unreadable = 0, .repositories = 1, .ssh_remotes = 1, .remotes_rewritten = 0, .credentials_removed = 1, .attempts = 2 };

/// The lines of imports the events after `after` tell, in order.
fn importLinesSince(h: *const Harness, after: u64, out: []api.FilesImported) []api.FilesImported {
    var n: usize = 0;
    var seq = after + 1;
    while (seq <= h.state.ring.last) : (seq += 1) {
        const record = h.state.ring.get(seq) orelse continue;
        switch (record.event) {
            .files_imported => |e| {
                out[n] = e;
                n += 1;
            },
            else => {},
        }
    }
    return out[0..n];
}

/// Whether the event just before the last of the input is the import's line, and the last the
/// end of the operation it names.
fn lineBeforeItsEnd(h: *const Harness) bool {
    const range = h.out.events orelse return false;
    if (range.last == range.first) return false;
    const line = (h.state.ring.get(range.last - 1) orelse return false).event;
    const end = (h.state.ring.get(range.last) orelse return false).event;
    return switch (line) {
        .files_imported => |l| switch (end) {
            .operation_finished => |f| f.op == l.op,
            else => false,
        },
        else => false,
    };
}

fn runningComputer(h: *Harness, session: ids.SessionId, number: *u64) !ids.ComputerId {
    number.* += 1;
    const made = try acceptedOf(try h.call(session, number.*, try setupCall("main")));
    try h.driverOk();
    number.* += 1;
    _ = try acceptedOf(try h.call(session, number.*, .{ .computers = .{ .start = .{ .computer = made.computer.computer } } }));
    try h.driverOk();
    return made.computer.computer;
}

test "a setup's copy-in goes on to its start, then to its import once the computer runs, and is told by one line" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const since = h.state.ring.last;
    const spec = try importSpecOf("app");
    const made = try acceptedOf(try h.call(s, 1, .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited, .copy_in = spec } } }));
    const computer = made.computer.computer;
    // Set up: the computer starts at once, held by the start the copy-in leads to.
    try h.driverOk();
    const start = h.lastEffect();
    switch (start.effect) {
        .start_computer => |e| try testing.expectEqual(computer, e.computer),
        else => return error.TestUnexpectedResult,
    }
    const row = h.state.computers.items[0];
    try testing.expectEqual(api.ComputerState.starting, row.state);
    try testing.expect(row.op != null and row.op.? == start.op);
    // Started: the import follows, and holds the computer, which runs.
    try h.driverOk();
    const copy = h.lastEffect();
    switch (copy.effect) {
        .import_files => |e| {
            try testing.expectEqual(computer, e.computer);
            try testing.expect(e.spec.dest.eql(&spec.dest));
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    try testing.expect(h.state.computers.items[0].op.? == copy.op);
    var buf: [4]api.FilesImported = undefined;
    try testing.expectEqual(@as(usize, 0), importLinesSince(&h, since, &buf).len);
    // Copied: one line, done, with what the driver said it sent, just before the end.
    try h.run(.{ .driver = .{ .effect = copy.id, .op = copy.op, .outcome = .ok, .summary = test_summary } });
    try testing.expect(lineBeforeItsEnd(&h));
    const lines = importLinesSince(&h, since, &buf);
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqual(copy.op, lines[0].op);
    try testing.expectEqual(api.OperationOutcome.done, lines[0].outcome);
    try testing.expectEqualDeep(@as(?api.ImportSummary, test_summary), lines[0].summary);
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    try testing.expect(h.state.computers.items[0].op == null);
    try h.follow();
}

test "a copy-in whose setup or start fails, gives up, or leaves its computer stopped, ends failed as placing nothing and is told once" {
    const Case = struct { setup: core.effects.DriverOutcome, start: ?core.effects.DriverOutcome, exit: bool, told: api.ErrorCode };
    const cases = [_]Case{
        .{ .setup = .{ .failed = .disk_too_small }, .start = null, .exit = false, .told = .disk_too_small },
        // The start failed, not a copy: none was tried.
        .{ .setup = .ok, .start = .{ .failed = .failed }, .exit = false, .told = .invalid_state },
        .{ .setup = .{ .failed = .failed }, .start = null, .exit = false, .told = .invalid_state },
        // A setup or start whose outcome is not known issued no import: nothing was copied, so
        // the copy-in is never told as one that may be in place.
        .{ .setup = .gave_up, .start = null, .exit = false, .told = .invalid_state },
        .{ .setup = .ok, .start = .gave_up, .exit = false, .told = .invalid_state },
        // The helper the start launched exited before the start was told done.
        .{ .setup = .ok, .start = .ok, .exit = true, .told = .invalid_state },
    };
    for (cases) |c| {
        var h = try Harness.init();
        defer h.deinit();
        const s = try h.register();
        const since = h.state.ring.last;
        _ = try acceptedOf(try h.call(s, 1, .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited, .copy_in = try importSpecOf("app") } } }));
        const computer = h.state.computers.items[0].id;
        try h.finish(h.lastEffect(), c.setup);
        if (c.start) |outcome| {
            const start = h.lastEffect();
            if (c.exit) try h.run(.{ .observation = .{ .computer_exited = .{ .computer = computer, .helper_gen = 1 } } });
            try h.finish(start, outcome);
        }
        try testing.expect(lineBeforeItsEnd(&h));
        var buf: [4]api.FilesImported = undefined;
        const lines = importLinesSince(&h, since, &buf);
        try testing.expectEqual(@as(usize, 1), lines.len);
        try testing.expectEqual(api.OperationOutcome{ .failed = c.told }, lines[0].outcome);
        try testing.expect(lines[0].summary == null);
        // Nothing is under way: no import ever started.
        try testing.expectEqual(@as(usize, 0), h.state.operations.len);
        try h.follow();
    }
}

test "while an import holds a computer, every call that would stop, pause, swap, fork, copy or import again is refused as under way" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var n: u64 = 0;
    const computer = try runningComputer(&h, s, &n);
    n += 1;
    _ = try acceptedOf(try h.call(s, n, .{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } }));
    try h.driverOk();
    const checkpoint = h.state.computers.items[0].last_checkpoint.?;
    n += 1;
    const accepted = try acceptedOf(try h.call(s, n, .{ .computers = .{ .import = .{ .computer = computer, .spec = try importSpecOf("app") } } }));
    const copy = h.lastEffect();
    try testing.expectEqual(accepted.op, copy.op);
    const ref: api.ComputerRef = .{ .computer = computer };
    const held = [_]api.MutationCall{
        .{ .computers = .{ .start = ref } },
        .{ .computers = .{ .stop = ref } },
        .{ .computers = .{ .pause = ref } },
        .{ .computers = .{ .@"resume" = ref } },
        .{ .computers = .{ .drop = ref } },
        .{ .computers = .{ .import = .{ .computer = computer, .spec = try importSpecOf("other") } } },
        .{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } },
        .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = checkpoint } } },
        .{ .checkpoints = .{ .fork = .{ .computer = computer, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } } },
    };
    for (held) |c| {
        n += 1;
        try testing.expectEqualDeep(refused(.operation_under_way), try h.call(s, n, c));
    }
    // What does not touch the computer's run goes on: a host allowed meanwhile.
    n += 1;
    _ = try acceptedOf(try h.call(s, n, try hostCall(.allow, computer, "pypi.org")));
    try h.driverOk();
    // Its helper exits meanwhile: kept, and the computer lands stopped once the import ends.
    try h.run(.{ .observation = .{ .computer_exited = .{ .computer = computer, .helper_gen = 1 } } });
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    try h.finish(copy, .ok);
    try testing.expectEqual(api.ComputerState.stopped, h.state.computers.items[0].state);
    try testing.expect(h.state.computers.items[0].op == null);
    // Once it ended, the computer takes calls again; a stopped one takes no import.
    n += 1;
    try testing.expectEqualDeep(refused(.invalid_state), try h.call(s, n, .{ .computers = .{ .import = .{ .computer = computer, .spec = try importSpecOf("app") } } }));
    n += 1;
    try testing.expectEqualDeep(refused(.unknown_computer), try h.call(s, n, .{ .computers = .{ .import = .{ .computer = ids.make(ids.ComputerId, 9), .spec = try importSpecOf("app") } } }));
    try h.follow();
}

test "an import ends as its driver said, each failure by its name and a give-up as not known, each told by one line before its end" {
    const outcomes = [_]core.effects.DriverOutcome{ .ok, .{ .failed = .source_unreadable }, .{ .failed = .destination_exists }, .{ .failed = .import_too_large }, .{ .failed = .source_changed }, .{ .failed = .guest_disk_full }, .{ .failed = .nothing_to_import }, .{ .failed = .failed }, .gave_up };
    for (outcomes) |outcome| {
        var h = try Harness.init();
        defer h.deinit();
        const s = try h.register();
        var n: u64 = 0;
        const computer = try runningComputer(&h, s, &n);
        const since = h.state.ring.last;
        n += 1;
        _ = try acceptedOf(try h.call(s, n, .{ .computers = .{ .import = .{ .computer = computer, .spec = try importSpecOf("app") } } }));
        const copy = h.lastEffect();
        try h.run(.{ .driver = .{ .effect = copy.id, .op = copy.op, .outcome = outcome, .summary = test_summary } });
        try testing.expect(lineBeforeItsEnd(&h));
        var buf: [4]api.FilesImported = undefined;
        const lines = importLinesSince(&h, since, &buf);
        try testing.expectEqual(@as(usize, 1), lines.len);
        const want: api.OperationOutcome = switch (outcome) {
            .ok => .done,
            .failed => |f| .{ .failed = f.code() },
            .gave_up => .{ .failed = .outcome_unknown },
        };
        try testing.expectEqual(want, lines[0].outcome);
        try testing.expectEqualDeep(@as(?api.ImportSummary, test_summary), lines[0].summary);
        try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
        // A result for the import that already ended changes nothing.
        const after = h.digest();
        try h.run(.{ .driver = .{ .effect = copy.id, .op = copy.op, .outcome = .ok, .summary = test_summary } });
        try testing.expectEqualSlices(u8, &after, &h.digest());
        try h.follow();
    }
}

// ---------------------------------------------------------------------------------------------
// Services of your Mac (`host-service-channel`)
// ---------------------------------------------------------------------------------------------

fn grantCall(computer: ids.ComputerId, port: u16, name: []const u8) !api.MutationCall {
    return .{ .network = .{ .grant_service = .{ .computer = computer, .port = port, .name = try api.ServiceName.init(name) } } };
}

fn revokeCall(computer: ids.ComputerId, port: u16) api.MutationCall {
    return .{ .network = .{ .revoke_service = .{ .computer = computer, .port = port } } };
}

fn grantIn(h: *const Harness, computer: ids.ComputerId, port: u16) ?api.ServiceGrant {
    for (h.state.computers.items[state_index(h, computer)].services.constSlice()) |g| {
        if (g.port == port) return g;
    }
    return null;
}

test "a fork of a computer granted a service starts with none, even one under way, and its own grant has an id of its own" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    // The source's policy moves first, so its grants' ids are not the fork's.
    _ = try acceptedOf(try h.call(s, 2, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, try grantCall(m.base, 11434, "ollama")));
    try h.driverOk();
    const granted = grantIn(&h, m.base, 11434) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 2), granted.grant);
    const cp = (try acceptedOf(try h.call(s, 4, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    try h.driverOk();
    // A grant of another port under way while the fork is made.
    _ = try acceptedOf(try h.call(s, 5, try grantCall(m.base, 5000, "web")));
    const under_way = h.lastEffect();
    const fork = (try acceptedOf(try h.call(s, 6, .{ .checkpoints = .{ .fork = .{ .computer = m.base, .checkpoint = cp, .name = try api.ComputerName.init("fork") } } }))).computer.computer;
    const making = h.lastEffect();
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[state_index(&h, fork)].services.len);
    try h.finish(under_way, .ok);
    try h.finish(making, .ok);
    try testing.expectEqual(@as(u16, 2), h.state.computers.items[state_index(&h, m.base)].services.len);
    try testing.expectEqual(@as(u16, 0), h.state.computers.items[state_index(&h, fork)].services.len);
    try testing.expectEqual(api.NetworkMode.closed, h.state.computers.items[state_index(&h, fork)].network_mode);
    // Granted by its own name, the fork holds a grant of its own policy's number.
    _ = try acceptedOf(try h.call(s, 7, try grantCall(fork, 11434, "ollama")));
    try h.driverOk();
    const own = grantIn(&h, fork, 11434) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(h.state.computers.items[state_index(&h, fork)].policy_epoch, own.grant);
    try testing.expect(own.grant != granted.grant);
    try testing.expectEqual(granted.grant, (grantIn(&h, m.base, 11434) orelse return error.TestUnexpectedResult).grant);
    try h.follow();
}

test "a grant is refused below 1024, of a port granted, of a port of your Mac a computer holds, past eight; a revoke of a port not granted is refused" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    var n = m.next;
    // A sign-in's callback port holds 8085 on your Mac.
    try h.run(try asked(m.base, "https://auth.example.com/a?redirect_uri=http://127.0.0.1:8085/cb"));
    _ = try acceptedOf(try h.call(s, n, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } }));
    n += 1;
    try h.driverOk();
    for ([_]u16{ 0, 80, 1023 }) |port| {
        try testing.expectEqual(refused(.invalid_port), try h.call(s, n, try grantCall(m.base, port, "ollama")));
        n += 1;
    }
    try testing.expectEqual(refused(.port_busy), try h.call(s, n, try grantCall(m.base, 8085, "signin")));
    n += 1;
    _ = try acceptedOf(try h.call(s, n, try grantCall(m.base, 11434, "ollama")));
    n += 1;
    const granting = h.lastEffect();
    // The same port again while its grant is under way, then once it is granted.
    try testing.expectEqual(refused(.operation_under_way), try h.call(s, n, try grantCall(m.base, 11434, "ollama")));
    n += 1;
    try h.finish(granting, .ok);
    try testing.expectEqual(refused(.service_granted), try h.call(s, n, try grantCall(m.base, 11434, "other")));
    n += 1;
    for (0..api.services_max - 1) |i| {
        _ = try acceptedOf(try h.call(s, n, try grantCall(m.base, @intCast(5000 + i), "web")));
        n += 1;
        try h.driverOk();
    }
    try testing.expectEqual(@as(u16, api.services_max), h.state.computers.items[state_index(&h, m.base)].services.len);
    try testing.expectEqual(refused(.table_full), try h.call(s, n, try grantCall(m.base, 6000, "web")));
    n += 1;
    try testing.expectEqual(refused(.unknown_service), try h.call(s, n, revokeCall(m.base, 6000)));
    n += 1;
    // A label is validated before the core: capitals are refused.
    const bad: api.Request = .{ .history = h.state.history, .call = try grantCall(m.base, 6000, "Ollama") };
    const body = try api.encodeToBuffer(api.Request, &bad, &h.buf);
    const head = header(.request, ids.raw(s), n, body);
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    const sealed = try api.seal(&secret_key, head, body, &h.sealed_buf, scratch, 0);
    try testing.expectError(error.InvalidInput, input.validate(&.{ .frame = .{ .origin = .host, .header = head, .sealed = sealed.body } }));
    try h.follow();
}

test "a revoke is out of the row at once and in force only once its helper applied it; a grant again of the port has another id" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    _ = try acceptedOf(try h.call(s, 3, try grantCall(m.base, 11434, "ollama")));
    // A widening is in the row only once applied.
    try testing.expect(grantIn(&h, m.base, 11434) == null);
    try h.driverOk();
    const first = grantIn(&h, m.base, 11434) orelse return error.TestUnexpectedResult;
    _ = try acceptedOf(try h.call(s, 4, revokeCall(m.base, 11434)));
    const c = &h.state.computers.items[state_index(&h, m.base)];
    try testing.expect(grantIn(&h, m.base, 11434) == null);
    try testing.expect(c.acked_epoch < c.policy_epoch);
    // The helper fails to apply it: it is asked again, and not counted in force.
    try h.finish(h.lastEffect(), .{ .failed = .failed });
    try testing.expect(grantIn(&h, m.base, 11434) == null);
    try testing.expect(h.state.computers.items[state_index(&h, m.base)].acked_epoch < h.state.computers.items[state_index(&h, m.base)].policy_epoch);
    try tickToDeadline(&h);
    try h.driverOk();
    try testing.expectEqual(h.state.computers.items[state_index(&h, m.base)].policy_epoch, h.state.computers.items[state_index(&h, m.base)].acked_epoch);
    _ = try acceptedOf(try h.call(s, 5, try grantCall(m.base, 11434, "ollama")));
    try h.driverOk();
    const again = grantIn(&h, m.base, 11434) orelse return error.TestUnexpectedResult;
    try testing.expect(again.grant != first.grant);
    try testing.expectEqual(h.state.computers.items[state_index(&h, m.base)].policy_epoch, again.grant);
    try h.follow();
}

test "a revoke asked while a start is under way is never counted in force by that start" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const s = m.session;
    // No helper runs: the driver answers the grant for the lease the next helper reads.
    _ = try acceptedOf(try h.call(s, 2, try grantCall(m.base, 11434, "ollama")));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 3, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    const launched_with = start.effect.start_computer.policy_epoch;
    _ = try acceptedOf(try h.call(s, 4, revokeCall(m.base, 11434)));
    const revoke = h.lastEffect();
    const revoke_epoch = revoke.effect.revoke_service.epoch;
    try testing.expect(revoke_epoch > launched_with);
    // The start's helper read the policy it was launched with, which holds the grant: the revoke
    // is not in force until a helper applied it.
    try h.finish(start, .ok);
    try testing.expectEqual(launched_with, h.state.computers.items[state_index(&h, m.base)].acked_epoch);
    try h.finish(revoke, .ok);
    try testing.expectEqual(revoke_epoch, h.state.computers.items[state_index(&h, m.base)].acked_epoch);
    try testing.expect(grantIn(&h, m.base, 11434) == null);
    try h.follow();
}

test "a held call to a service is answered Allow once or Deny: Allow & add and Always deny are refused once_only" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, try grantCall(m.base, 11434, "ollama")));
    try h.driverOk();
    const version = h.state.computers.items[state_index(&h, m.base)].policy_epoch;
    try h.run(.{ .observation = .{ .held = .{
        .computer = m.base,
        .helper_gen = genOf(&h, m.base),
        .fingerprint = @splat(3),
        .host = .{},
        .port = 0,
        .method = try api.RuleMethod.init("POST"),
        .path = try api.RulePath.init("/api/chat"),
        .body_sha256 = @splat(1),
        .rule_version = version,
        .rule = try api.RuleId.init("hold-chat"),
        .service = 11434,
    } } });
    const line = lineAt(&h, m.base, 3) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 11434), line.service);
    try testing.expectEqual(@as(u16, 0), line.host.len);
    const rules = h.state.rules.len;
    try testing.expectEqual(refused(.once_only), try answerLine(&h, m.session, m.next + 1, m.base, 3, .allow_and_add));
    try testing.expectEqual(refused(.once_only), try answerLine(&h, m.session, m.next + 2, m.base, 3, .always_deny));
    try testing.expectEqual(rules, h.state.rules.len);
    _ = try acceptedOf(try answerLine(&h, m.session, m.next + 3, m.base, 3, .allow_once));
    try testing.expectEqual(rules, h.state.rules.len);
    try h.follow();
}

test "a held connection to a host no rule can name is answered Allow once or Deny" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    try h.run(.{ .observation = .{ .held = .{
        .computer = m.base,
        .helper_gen = genOf(&h, m.base),
        .fingerprint = @splat(3),
        .host = try api.Host.init("_app.example.com"),
        .port = 443,
        .method = .{},
        .path = .{},
        .body_sha256 = null,
        .rule_version = h.state.computers.items[state_index(&h, m.base)].policy_epoch,
    } } });
    try testing.expectEqualStrings("_app.example.com", (lineAt(&h, m.base, 3) orelse return error.TestUnexpectedResult).host.slice());
    const rules = h.state.rules.len;
    try testing.expectEqual(refused(.once_only), try answerLine(&h, m.session, m.next, m.base, 3, .allow_and_add));
    try testing.expectEqual(refused(.once_only), try answerLine(&h, m.session, m.next + 1, m.base, 3, .always_deny));
    _ = try acceptedOf(try answerLine(&h, m.session, m.next + 2, m.base, 3, .allow_once));
    try testing.expectEqual(rules, h.state.rules.len);
    try h.follow();
}

test "a held connection to a host with an underscore in its name takes a rule from Allow & add, and from Always deny" {
    for ([_]api.AskAction{ .allow_and_add, .always_deny }) |action| {
        errdefer std.debug.print("{t}\n", .{action});
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        try h.run(try heldOf(m.base, genOf(&h, m.base), 3, "my_app.example.com", 0, 1));
        _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 3, action));
        const rules_row = rulesRow(&h) orelse return error.TestUnexpectedResult;
        const answer_row = answerRow(&h) orelse return error.TestUnexpectedResult;
        try h.finish(rules_row, .ok);
        try h.finish(answer_row, .ok);
        const rule = &h.state.rules.items[h.state.rules.len - 1].rule;
        try testing.expectEqualStrings("my_app.example.com", rule.host.slice());
        try testing.expectEqual(@as(api.RuleAction, if (action == .always_deny) .deny else .allow), rule.action);
        try h.follow();
    }
}

test "a request that names a host with an underscore is a slot of the newest format, which the build before refuses whole" {
    const computer = ids.make(ids.ComputerId, 1);
    const rule: api.Rule = .{ .id = try api.RuleId.init("r1"), .action = .hold, .host = try api.Host.init("my_app.example.com"), .method = .{}, .path = .{}, .reason = .{} };
    const change: api.HostChange = .{ .computer = computer, .host = rule.host };
    const plain: api.HostChange = .{ .computer = computer, .host = try api.Host.init("my-app.example.com") };
    for ([_]input.Call{
        .{ .network_allow_host = change },
        .{ .network_revoke_host = change },
        .{ .network_read_host = change },
        .{ .network_unread_host = change },
        .{ .network_add_rule = .{ .computer = computer, .rule = rule } },
        .{ .network_allow_host = plain },
    }) |call| {
        errdefer std.debug.print("{t}\n", .{call});
        const body: input.Body = .{ .request = .{ .origin = .host, .history = ids.make(ids.HistoryId, 7), .session = ids.make(ids.SessionId, 1), .number = 1, .content_hash = @splat(0), .call = call } };
        _ = try input.fromLog(&body);
        const older = std.meta.activeTag(call) == .network_allow_host and call.network_allow_host.host.eql(&plain.host);
        try testing.expectEqual(if (older) codec.slot_format_plain else codec.slot_format_version, codec.slotFormatOf(&body, false));
    }
    const id = try api.ExtensionId.init("acme");
    for ([_]input.ExtensionItem{ .{ .host = change.host }, .{ .read_host = change.host } }) |item| {
        const body: input.Body = .{ .extension_part = .{ .computer = computer, .id = id, .digest = @splat(4), .total = 1, .index = 0, .item = item } };
        _ = try input.fromLog(&body);
        try testing.expectEqual(codec.slot_format_version, codec.slotFormatOf(&body, false));
    }
}

test "a rule names a host or a service, never both; a field is a service rule's, and a tool never is" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    var values: api.List(api.FieldValue, api.field_values_max) = .{};
    try values.append(try api.FieldValue.init("llama3:"));
    const field: api.FieldMatch = .{ .key = try api.FieldKey.init("model"), .op = .prefix, .values = values };
    const service_rule: api.Rule = .{
        .id = try api.RuleId.init("chat"),
        .action = .allow,
        .host = .{},
        .method = try api.RuleMethod.init("POST"),
        .path = try api.RulePath.init("/api/chat"),
        .reason = .{},
        .service = 11434,
        .field = field,
    };
    const Case = struct { rule: api.Rule, err: ?anyerror };
    var with_host = service_rule;
    with_host.host = try api.Host.init("api.example.com");
    var low = service_rule;
    low.service = 80;
    var tool = service_rule;
    tool.method = .{};
    tool.path = .{};
    tool.field = null;
    tool.tool = .any;
    var field_on_host = service_rule;
    field_on_host.service = 0;
    field_on_host.host = try api.Host.init("api.example.com");
    var no_value = service_rule;
    no_value.field.?.values = .{};
    var bad_value = service_rule;
    bad_value.field.?.values.items[0] = try api.FieldValue.init("a b");
    var no_target = service_rule;
    no_target.service = 0;
    const cases = [_]Case{
        .{ .rule = with_host, .err = error.InvalidInput },
        .{ .rule = low, .err = error.InvalidInput },
        .{ .rule = tool, .err = error.InvalidInput },
        .{ .rule = field_on_host, .err = error.InvalidInput },
        .{ .rule = no_value, .err = error.InvalidInput },
        .{ .rule = bad_value, .err = error.InvalidInput },
        .{ .rule = no_target, .err = error.InvalidHost },
    };
    const scratch = try testing.allocator.create(api.Request);
    defer testing.allocator.destroy(scratch);
    for (cases) |case| {
        const req: api.Request = .{ .history = h.state.history, .call = .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = case.rule } } } };
        const body = try api.encodeToBuffer(api.Request, &req, &h.buf);
        const head = header(.request, ids.raw(m.session), m.next, body);
        const sealed = try api.seal(&secret_key, head, body, &h.sealed_buf, scratch, 0);
        try testing.expectError(case.err.?, input.validate(&.{ .frame = .{ .origin = .host, .header = head, .sealed = sealed.body } }));
    }
    // A service rule that allows is a widening, in force once applied; one that denies is in
    // force from the call on.
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = service_rule } } }));
    try testing.expectEqual(@as(u16, 0), h.state.rules.len);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 1), h.state.rules.len);
    try testing.expect(h.state.rules.items[0].rule.eql(&service_rule));
    var deny = service_rule;
    deny.id = try api.RuleId.init("no-pull");
    deny.action = .deny;
    deny.path = try api.RulePath.init("/api/pull");
    deny.field = null;
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .network = .{ .add_rule = .{ .computer = m.base, .rule = deny } } }));
    try testing.expectEqual(@as(u16, 2), h.state.rules.len);
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// Ports reached from your Mac (`ports-reached-from-your-mac`)
// ---------------------------------------------------------------------------------------------

/// What `computer`'s helper of generation `helper_gen` reports it listens on.
fn listening(computer: ids.ComputerId, helper_gen: u32, ports: []const u16) input.Raw {
    var seen: input.ListenersSeen = .{ .computer = computer, .helper_gen = helper_gen, .listeners = .{} };
    for (ports) |p| seen.listeners.appendAssumeCapacity(.{ .port = p, .loopback_only = p % 2 == 0 });
    return .{ .observation = .{ .listeners_seen = seen } };
}

fn portOf(h: *const Harness, computer: ids.ComputerId, guest_port: u16) ?*const api.PortRow {
    for (h.state.ports.constSlice()) |*p| {
        if (p.computer == computer and p.guest_port == guest_port) return p;
    }
    return null;
}

fn listenerOf(h: *const Harness, computer: ids.ComputerId, port: u16) ?*const api.ListenerRow {
    for (h.state.listeners.constSlice()) |*l| {
        if (l.computer == computer and l.port == port) return l;
    }
    return null;
}

/// Answers every effect the last input put out with `outcome`.
fn finishAll(h: *Harness, outcome: core.effects.DriverOutcome) !void {
    const rows = h.out.effects;
    for (rows.constSlice()) |row| try h.finish(row, outcome);
}

fn portsGrantCall(computer: ids.ComputerId, first: u16, last: u16) api.MutationCall {
    return .{ .ports = .{ .grant = .{ .computer = computer, .first = first, .last = last } } };
}

fn portsRevokeCall(computer: ids.ComputerId, first: u16, last: u16) api.MutationCall {
    return .{ .ports = .{ .revoke = .{ .computer = computer, .first = first, .last = last } } };
}

test "every computer holds its whole share of listeners and pre-grants at once" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    var n: u64 = 1;
    var made: [limits.computers]ids.ComputerId = undefined;
    for (&made, 0..) |*id, i| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "m{d}", .{i});
        id.* = (try acceptedOf(try h.call(s, n, try setupCall(name)))).computer.computer;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, n + 1, .{ .computers = .{ .start = .{ .computer = id.* } } }));
        try h.driverOk();
        n += 2;
        // Pre-grants of ports it does not listen on, so none opens a port.
        for (0..limits.port_grants_per_computer) |k| {
            const port: u16 = @intCast(20000 + 10 * k);
            _ = try acceptedOf(try h.call(s, n, portsGrantCall(id.*, port, port)));
            n += 1;
        }
        var ports: [limits.listeners_per_computer]u16 = undefined;
        for (&ports, 0..) |*p, k| p.* = @intCast(2000 + k);
        try h.run(listening(id.*, 1, &ports));
    }
    // A computer that fills its share never takes another's: the last one holds all of its own.
    for (made) |id| {
        var listeners: usize = 0;
        for (h.state.listeners.constSlice()) |*l| listeners += @intFromBool(l.computer == id);
        var grants: usize = 0;
        for (h.state.port_grants.constSlice()) |*g| grants += @intFromBool(g.computer == id);
        try testing.expectEqual(@as(usize, limits.listeners_per_computer), listeners);
        try testing.expectEqual(@as(usize, limits.port_grants_per_computer), grants);
    }
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.follow();
}

test "a report alone opens nothing; a pre-grant opens what it covers, and only that" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(listening(m.base, 1, &.{ 3000, 5173 }));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    // A report of another generation is not heard.
    try h.run(listening(m.base, 2, &.{4000}));
    try testing.expect(!h.out.changed);
    // The same report again changes nothing.
    try h.run(listening(m.base, 1, &.{ 3000, 5173 }));
    try testing.expect(!h.out.changed);
    const granted = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 5000, 5999)));
    try testing.expectEqual(@as(u16, 5000), granted.ports_granted.first);
    // 5173 opens, by the pre-grant, at the lowest port the engine gives; 3000 does not.
    const row = portOf(&h, m.base, 5173) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.PortGrantedBy.pre_grant, row.granted_by);
    try testing.expectEqual(limits.host_port_first, row.host_port);
    try testing.expect(portOf(&h, m.base, 3000) == null);
    switch (h.lastEffect().effect) {
        .open_port => |e| {
            try testing.expectEqual(api.PortKind.forward, e.kind);
            try testing.expectEqual(@as(u32, 1), e.helper_gen);
        },
        else => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    try testing.expectEqual(api.PortState.open, portOf(&h, m.base, 5173).?.state);
    // A grant that overlaps is refused; one of other ports is not.
    try testing.expectEqual(refused(.port_grant_overlaps), try h.call(m.session, m.next + 1, portsGrantCall(m.base, 5900, 6100)));
    // A listener that comes later in a pre-granted range opens as it is reported.
    try h.run(listening(m.base, 1, &.{ 5173, 5174 }));
    try testing.expectEqual(api.PortState.opening, portOf(&h, m.base, 5174).?.state);
    try h.driverOk();
    try h.follow();
}

test "you open a forward or the preview; each port of a computer once, only while it listens" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    // A stopped computer listens on nothing.
    try testing.expectEqual(refused(.invalid_state), try h.call(m.session, m.next, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    try h.driverOk();
    const forward = try acceptedOf(try h.call(m.session, m.next + 2, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try h.driverOk();
    const preview = try acceptedOf(try h.call(m.session, m.next + 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 0, .kind = .preview } } }));
    try testing.expectEqual(forward.port.host_port + 1, preview.port.host_port);
    try h.driverOk();
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 4, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 5, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 0, .kind = .preview } } }));
    // A forward of no port, or a preview of one, does not reach the core.
    try testing.expectError(error.InvalidInput, h.call(m.session, m.next + 6, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 0, .kind = .forward } } }));
    try testing.expectError(error.InvalidInput, h.call(m.session, m.next + 6, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 80, .kind = .preview } } }));
    try testing.expectError(error.InvalidInput, h.call(m.session, m.next + 6, portsGrantCall(m.base, 10, 9)));
    // A pre-grant or its revoke starts at 1024 at the lowest: the ports below are root's.
    try testing.expectError(error.InvalidInput, h.call(m.session, m.next + 6, portsGrantCall(m.base, 1023, 2000)));
    try testing.expectError(error.InvalidInput, h.call(m.session, m.next + 6, portsRevokeCall(m.base, 80, 80)));
    _ = try acceptedOf(try h.call(m.session, m.next + 6, portsGrantCall(m.base, 1024, 1024)));
    try h.follow();
}

test "a port of your Mac refused as busy is not given again: the next open, yours or a pre-grant's, takes another" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const first = try acceptedOf(try h.call(m.session, m.next, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(limits.host_port_first, first.port.host_port);
    // Another program of your Mac holds it: the helper refuses the open.
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    const again = try acceptedOf(try h.call(m.session, m.next + 1, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(limits.host_port_first + 1, again.port.host_port);
    try h.driverOk();
    // A pre-grant's open is given the next free one too.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, portsGrantCall(m.base, 5000, 5000)));
    try h.run(listening(m.base, 1, &.{5000}));
    try testing.expectEqual(limits.host_port_first + 2, portOf(&h, m.base, 5000).?.host_port);
    // It is refused too: the one after it is given next.
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    const preview = try acceptedOf(try h.call(m.session, m.next + 3, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 0, .kind = .preview } } }));
    try testing.expectEqual(limits.host_port_first + 3, preview.port.host_port);
    try h.driverOk();
    // A failure that is not your Mac's refusal moves nothing.
    _ = try acceptedOf(try h.call(m.session, m.next + 4, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 4000, .kind = .forward } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(@as(u16, 3), h.state.host_port_from);
    try h.follow();
}

test "the search for a free port of your Mac goes around past the last port given" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    // The given ports were refused up to the one before the last.
    h.state.host_port_from = limits.host_ports - 1;
    const last = try acceptedOf(try h.call(m.session, m.next, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(limits.host_port_first + limits.host_ports - 1, last.port.host_port);
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    try testing.expectEqual(@as(u16, 0), h.state.host_port_from);
    const around = try acceptedOf(try h.call(m.session, m.next + 1, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 3000, .kind = .forward } } }));
    try testing.expectEqual(limits.host_port_first, around.port.host_port);
    try h.driverOk();
    // Where the search starts is saved with the state, and so read back.
    h.state.host_port_from = 1;
    try h.state.check();
    h.state.host_port_from = limits.host_ports;
    try testing.expectError(error.HostPortOutOfRange, h.state.check());
    h.state.host_port_from = 0;
}

test "a forward never takes a port of your Mac granted to a computer as a service, or with a grant under way" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const s = m.session;
    var n = m.next;
    const open = struct {
        fn call(computer: ids.ComputerId, guest_port: u16) api.MutationCall {
            return .{ .ports = .{ .open = .{ .computer = computer, .guest_port = guest_port, .kind = .forward } } };
        }
    }.call;
    // A grant under way already holds the first port the engine gives.
    _ = try acceptedOf(try h.call(s, n, try grantCall(m.base, limits.host_port_first, "web")));
    n += 1;
    const granting = h.lastEffect();
    const first = try acceptedOf(try h.call(s, n, open(m.base, 3000)));
    n += 1;
    try testing.expectEqual(limits.host_port_first + 1, first.port.host_port);
    try h.driverOk();
    // Once granted, it is held still.
    try h.finish(granting, .ok);
    try testing.expect(grantIn(&h, m.base, limits.host_port_first) != null);
    const second = try acceptedOf(try h.call(s, n, open(m.base, 4000)));
    n += 1;
    try testing.expectEqual(limits.host_port_first + 2, second.port.host_port);
    try h.driverOk();
    // Revoked, it is given again.
    _ = try acceptedOf(try h.call(s, n, revokeCall(m.base, limits.host_port_first)));
    n += 1;
    try h.driverOk();
    const third = try acceptedOf(try h.call(s, n, open(m.base, 5000)));
    try testing.expectEqual(limits.host_port_first, third.port.host_port);
    try h.driverOk();
    try h.follow();
}

test "a fork does not take its source's pre-grants: what it listens on opens only once you grant it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 3000, 3001)));
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    try h.driverOk();
    const fork = (try acceptedOf(try h.call(m.session, m.next + 2, .{ .checkpoints = .{ .fork = .{
        .computer = m.base,
        .checkpoint = ids.make(ids.CheckpointId, 1),
        .name = try api.ComputerName.init("fork"),
    } } }))).computer.computer;
    try h.driverOk();
    for (h.state.port_grants.constSlice()) |*g| try testing.expect(g.computer != fork);
    try testing.expectEqual(@as(u16, 1), h.state.port_grants.len);
    // Started and reporting the port its source pre-granted, the fork opens nothing.
    _ = try acceptedOf(try h.call(m.session, m.next + 3, .{ .computers = .{ .start = .{ .computer = fork } } }));
    try h.driverOk();
    try h.run(listening(fork, 1, &.{3000}));
    try testing.expect(portOf(&h, fork, 3000) == null);
    try testing.expectEqual(@as(usize, 0), h.out.effects.len);
    // Granted on the fork itself, it opens.
    _ = try acceptedOf(try h.call(m.session, m.next + 4, portsGrantCall(fork, 3000, 3000)));
    try testing.expectEqual(api.PortState.opening, portOf(&h, fork, 3000).?.state);
    try h.follow();
}

test "a port you close passes its listener over until you grant it again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 3000, 3000)));
    try h.run(listening(m.base, 1, &.{3000}));
    try h.driverOk();
    const port = portOf(&h, m.base, 3000).?.id;
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .ports = .{ .close = .{ .port = port } } }));
    try testing.expect(listenerOf(&h, m.base, 3000).?.passed);
    try testing.expect(!h.state.operations.items[0].work.close_port.must);
    try h.driverOk();
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    // Reported again, it stays passed over: nothing opens it.
    try h.run(listening(m.base, 1, &.{3000}));
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    // Revoked and granted again, it opens.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, portsRevokeCall(m.base, 3000, 3000)));
    _ = try acceptedOf(try h.call(m.session, m.next + 3, portsGrantCall(m.base, 3000, 3000)));
    try testing.expect(!listenerOf(&h, m.base, 3000).?.passed);
    try testing.expectEqual(api.PortState.opening, portOf(&h, m.base, 3000).?.state);
    // An open that fails passes it over again.
    try h.finish(h.lastEffect(), .{ .failed = .port_busy });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expect(listenerOf(&h, m.base, 3000).?.passed);
    try h.follow();
}

test "a failed close you asked for leaves a wanted port open; one that must hold is asked again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 3000, 3001)));
    try h.run(listening(m.base, 1, &.{ 3000, 3001 }));
    try finishAll(&h, .ok);
    const first = portOf(&h, m.base, 3000).?.id;
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .ports = .{ .close = .{ .port = first } } }));
    try h.finish(h.lastEffect(), .gave_up);
    try testing.expectEqual(api.PortState.open, portOf(&h, m.base, 3000).?.state);
    // A revoke closes both by closes that hold: a failure is asked again, never leaves it open.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, portsRevokeCall(m.base, 3000, 3001)));
    try testing.expectEqual(@as(usize, 2), h.out.effects.len);
    const closes = h.out.effects;
    for (closes.constSlice()) |row| try h.finish(row, .{ .failed = .failed });
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 3000).?.state);
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 3001).?.state);
    var guard: usize = 0;
    while (h.state.ports.len > 0) : (guard += 1) {
        try testing.expect(guard < 4);
        try tickToDeadline(&h);
        try testing.expect(h.out.effects.len > 0);
        try finishAll(&h, .ok);
    }
    try h.follow();
}

test "a stop closes every open port by a close that holds; a stop that fails opens covered listeners again" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 3000, 3000)));
    try h.run(listening(m.base, 1, &.{3000}));
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const stop_row = h.out.effects.constSlice()[0];
    const close_row = h.out.effects.constSlice()[1];
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 3000).?.state);
    // Listeners stay until the computer is stopped.
    try testing.expect(listenerOf(&h, m.base, 3000) != null);
    try h.finish(stop_row, .{ .failed = .failed });
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);
    // The close goes on, and once done the pre-grant opens the listener again.
    try h.finish(close_row, .ok);
    try testing.expectEqual(api.PortState.opening, portOf(&h, m.base, 3000).?.state);
    try h.driverOk();
    // A stop that runs leaves nothing: the close's row goes once its driver answers, and the
    // listeners go with the run.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    const rows = h.out.effects;
    try h.finish(rows.constSlice()[0], .ok);
    try testing.expectEqual(@as(u16, 0), h.state.listeners.len);
    try h.finish(rows.constSlice()[1], .gave_up);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(@as(u16, 0), h.state.operations.len);
    // The pre-grant stays, across the stop.
    try testing.expectEqual(@as(u16, 1), h.state.port_grants.len);
    try h.follow();
}

test "a report read while the computer starts opens what is pre-granted once the start ends" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 8000, 8001)));
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    try h.run(listening(m.base, 1, &.{8000}));
    try testing.expect(listenerOf(&h, m.base, 8000) != null);
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try h.finish(start, .ok);
    try testing.expectEqual(api.PortState.opening, portOf(&h, m.base, 8000).?.state);
    try h.follow();
}

test "what one input cannot hold opens at once with the next tick" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 1024, 60000)));
    var ports: [limits.listeners_per_computer]u16 = undefined;
    for (&ports, 0..) |*p, i| p.* = @intCast(2000 + i);
    // Each listener's opening is an effect, and more than one input puts out wait.
    try h.run(listening(m.base, 1, &ports));
    const opened = @min(limits.ports_per_computer, limits.listeners_per_computer, limits.operations);
    var guard: usize = 0;
    while (h.state.realise_due) : (guard += 1) {
        try testing.expect(guard < 64);
        try testing.expectEqual(@as(?u64, h.state.awake_ns), h.out.deadline_awake_ns);
        try tickToDeadline(&h);
    }
    try testing.expectEqual(@as(usize, opened), h.state.ports.len);
    try h.follow();
}

// ---------------------------------------------------------------------------------------------
// A computer its helper paused by itself
// ---------------------------------------------------------------------------------------------

fn pausedSeen(computer: ids.ComputerId, helper_gen: u32, cause: ?api.PauseCause) input.Raw {
    return .{ .observation = .{ .computer_paused = .{ .computer = computer, .helper_gen = helper_gen, .cause = cause } } };
}

test "what a helper says until it is told is taken now, later or never, as the core takes it" {
    for (std.enums.values(Origin)) |origin| for (std.enums.values(api.ComputerState)) |state| for ([_]i2{ -1, 0, 1 }) |newer| {
        var b = try bring(origin, state);
        defer b.h.deinit();
        errdefer std.debug.print("{t} computer that is {t}, from helper {d}\n", .{ origin, state, newer });
        // A computer never started has helper 0: an older one is none of its.
        if (newer < 0 and genOf(&b.h, b.computer) == 0) continue;
        const gen: u32 = @intCast(@as(i64, genOf(&b.h, b.computer)) + newer);
        const link = try askedGen(b.computer, gen, "https://example.com/login");
        const in = try input.validate(&link);
        const fate = core.fateOf(b.h.state, &in.body.observation);
        const want: core.Fate = if (newer < 0) .settled else if (newer > 0) .later else switch (state) {
            .running, .pausing, .paused, .resuming => .now,
            .setting_up, .starting, .stopping, .restoring, .not_observed => .later,
            .stopped, .dropping => .settled,
        };
        try testing.expectEqual(want, fate);
        const links = b.h.state.links.len;
        try b.h.run(link);
        // What is not taken now changes nothing when it comes all the same.
        try testing.expectEqual(fate == .now, b.h.out.changed);
        try testing.expectEqual(links + @intFromBool(fate == .now), b.h.state.links.len);
        // Said again, it is there; of another computer, it is not.
        if (fate == .now) try testing.expectEqual(core.Fate.settled, core.fateOf(b.h.state, &in.body.observation));
        const ended = try input.validate(&.{ .observation = .{ .hold_ended = .{ .computer = b.computer, .helper_gen = gen, .fingerprint = @splat(1), .how = .limit } } });
        const end_want: core.Fate = if (newer < 0) .settled else if (newer > 0) .later else .now;
        try testing.expectEqual(end_want, core.fateOf(b.h.state, &ended.body.observation));
        const spent = try input.validate(&.{ .observation = .{ .yes_spent = .{ .computer = b.computer, .helper_gen = gen, .fingerprint = @splat(1), .line = 1 } } });
        try testing.expectEqual(end_want, core.fateOf(b.h.state, &spent.body.observation));
        // A request held for you is taken as a link is, and joins its line when it comes again.
        const held = try heldOf(b.computer, gen, 1, "api.example.com", 1, 1);
        const held_in = try input.validate(&held);
        try testing.expectEqual(want, core.fateOf(b.h.state, &held_in.body.observation));
        const lines = linesOf(&b.h, b.computer);
        try b.h.run(held);
        try testing.expectEqual(lines + @intFromBool(want == .now), linesOf(&b.h, b.computer));
        try testing.expectEqual(want, core.fateOf(b.h.state, &held_in.body.observation));
        const gone = try input.validate(&try askedGen(@fromBackingInt(999), gen, "https://example.com/login"));
        try testing.expectEqual(core.Fate.settled, core.fateOf(b.h.state, &gone.body.observation));
    };
    // A closed computer opens no link, whatever helper asks.
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } }));
    const in = try input.validate(&try askedGen(m.base, genOf(&h, m.base), "https://example.com/login"));
    try testing.expectEqual(core.Fate.settled, core.fateOf(h.state, &in.body.observation));
}

/// What a helper that says a link until it is taken comes to: taken in, or to be said again.
fn linkSaid(h: *Harness, computer: ids.ComputerId, n: usize) !core.Fate {
    var url_buf: [64]u8 = undefined;
    const raw = try asked(computer, try std.fmt.bufPrint(&url_buf, "https://example.com/?n={d}", .{n}));
    const in = try input.validate(&raw);
    const fate = core.fateOf(h.state, &in.body.observation);
    if (fate == .now) try h.run(raw);
    return fate;
}

test "the one sign-in link of a computer is never pushed out by a computer that has others waiting" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    // Computers whose shares fill the table, and one more. The tiny limits hold a share less.
    const crowd = (limits.links + limits.links_per_computer - 1) / limits.links_per_computer;
    var computers: [crowd + 1]ids.ComputerId = undefined;
    for (&computers, 0..) |*computer, i| {
        var name_buf: [8]u8 = undefined;
        computer.* = (try acceptedOf(try h.call(s, 2 * i + 1, try setupCall(try std.fmt.bufPrint(&name_buf, "c{d}", .{i}))))).computer.computer;
        try h.driverOk();
        _ = try acceptedOf(try h.call(s, 2 * i + 2, .{ .computers = .{ .start = .{ .computer = computer.* } } }));
        try h.driverOk();
    }
    var n: usize = 0;
    while (h.state.links.len < limits.links) : (n += 1) _ = try linkSaid(&h, computers[n % crowd], n);
    // The one more has no link yet: it is given a place, whoever was there.
    try testing.expectEqual(core.Fate.now, try linkSaid(&h, computers[crowd], n));
    n += 1;
    const link = h.state.links.items[h.state.links.len - 1].id;
    var later: usize = 0;
    for (0..20 * limits.links) |_| {
        later += @intFromBool(try linkSaid(&h, computers[n % crowd], n) == .later);
        n += 1;
        try testing.expect(linkIndex(&h, link) != null);
    }
    try testing.expect(later > 0);
    // The table stays full: only what would have taken that one waits.
    try testing.expectEqual(@as(usize, limits.links), h.state.links.len);
    _ = try acceptedOf(try h.call(s, 2 * computers.len + 1, .{ .links = .{ .approve = .{ .link = link } } }));
    // Its place is free, and what waited takes it when it is said again.
    try testing.expectEqual(core.Fate.now, try linkSaid(&h, computers[0], n));
}

fn linkIndex(h: *const Harness, link: ids.LinkId) ?usize {
    for (h.state.links.constSlice(), 0..) |*row, i| if (row.id == link) return i;
    return null;
}

test "a request a rule decided is asked about no more, unless you answered it or its hold ended before" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    h.state.ask_gather_ns = 0;
    const gen = genOf(&h, m.base);
    const ruled = struct {
        fn of(computer: ids.ComputerId, g: u32, fp: u8, how: input.HoldEnd) input.Raw {
            return .{ .observation = .{ .hold_ended = .{ .computer = computer, .helper_gen = g, .fingerprint = @splat(fp), .how = how } } };
        }
    }.of;
    for (1..3) |fp| try h.run(try heldOf(m.base, gen, @intCast(fp), "api.example.com", 0, 1));
    try h.run(ruled(m.base, gen, 1, .rule));
    try testing.expect(lineAt(&h, m.base, 1) == null);
    // Its yes, used up, closes a line you answered; one that waits for the next copy is yours to set aside.
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 2, .allow_once));
    try h.run(ruled(m.base, gen, 2, .rule));
    try testing.expectEqual(api.AskLineStatus.answered, lineAt(&h, m.base, 2).?.status);
    try h.run(try heldOf(m.base, gen, 3, "api.example.com", 0, 1));
    try h.run(ruled(m.base, gen, 3, .limit));
    try h.run(ruled(m.base, gen, 3, .rule));
    try testing.expectEqual(api.AskLineStatus.not_answered, lineAt(&h, m.base, 3).?.status);
}

test "a held request there is no line for is told again until there is one, and never counts twice" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    const share = limits.ask_lines_per_computer;
    for (0..share) |i| try h.run(try heldOf(m.base, gen, @intCast(i + 1), "api.example.com", 0, 1));
    const late = try input.validate(&try heldOf(m.base, gen, share + 1, "api.example.com", 0, 1));
    const known = try input.validate(&try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try testing.expectEqual(core.Fate.later, core.fateOf(h.state, &late.body.observation));
    // One that has its line is taken, and changes nothing you see.
    try testing.expectEqual(core.Fate.now, core.fateOf(h.state, &known.body.observation));
    // One of them ends unanswered: its line makes room.
    try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(2), .how = .limit } } });
    try testing.expectEqual(core.Fate.now, core.fateOf(h.state, &late.body.observation));
    try h.run(try heldOf(m.base, gen, share + 1, "api.example.com", 0, 1));
    try testing.expect(lineAt(&h, m.base, share + 1) != null);
    try testing.expect(lineAt(&h, m.base, 2) == null);
    try testing.expectEqual(@as(usize, share), linesOf(&h, m.base));
}

test "a running computer its helper holds paused is shown paused, once, and a resume takes it on" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    // The helper before this one says nothing of this run.
    try h.run(pausedSeen(m.base, gen - 1, .disk_full));
    try testing.expect(!h.out.changed);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expectEqual(api.ComputerState.paused, stateOf(&h, m.base));
    const told = h.state.ring.last;
    // Each time it is asked again it answers the same, and nothing new is told.
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expect(!h.out.changed);
    try testing.expectEqual(told, h.state.ring.last);
    try h.follow();
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .@"resume" = .{ .computer = m.base } } }));
    const resuming = h.lastEffect();
    // What it said before the resume, and is read during it, lands nothing.
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expect(!h.out.changed);
    try h.finish(resuming, .ok);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.follow();
}

test "a pause whose answer never came is shown once the helper says that it holds the computer paused" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .pause = .{ .computer = m.base } } }));
    const pause = h.lastEffect();
    try h.run(pausedSeen(m.base, gen, null));
    try testing.expect(!h.out.changed);
    try h.finish(pause, .gave_up);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.run(pausedSeen(m.base, gen, null));
    try testing.expectEqual(api.ComputerState.paused, stateOf(&h, m.base));
    try h.follow();
}

test "a pause seen while a checkpoint holds the computer waits for its end, and none lands on a computer that stopped" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }));
    const taking = h.lastEffect();
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expect(!h.out.changed);
    try testing.expectEqual(api.ComputerState.running, stateOf(&h, m.base));
    try h.finish(taking, .ok);
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expectEqual(api.ComputerState.paused, stateOf(&h, m.base));
    // Not observed after a stop that gave up, and stopped after one that was done.
    for ([_]core.effects.DriverOutcome{ .gave_up, .ok }, 1..) |outcome, n| {
        _ = try acceptedOf(try h.call(m.session, m.next + n, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
        const stopping = h.lastEffect();
        try h.run(pausedSeen(m.base, gen, .disk_full));
        try testing.expect(!h.out.changed);
        try h.finish(stopping, outcome);
        try h.run(pausedSeen(m.base, gen, .disk_full));
        try testing.expect(!h.out.changed);
    }
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    // Nor on one the engine does not hold.
    try h.run(pausedSeen(ids.make(ids.ComputerId, ids.raw(m.base) + 1), 1, .disk_full));
    try testing.expect(!h.out.changed);
    try h.follow();
}

fn causeOf(h: *const Harness, computer: ids.ComputerId) ?api.PauseCause {
    return h.state.computers.items[state_index(h, computer)].pause_cause;
}

test "a save says why a computer is paused while one is, and of a pause that is over it leaves the cause out alone" {
    var h = try Harness.init();
    defer h.deinit();
    const buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(buf);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const m = try withRunning(&h);
    try h.run(pausedSeen(m.base, genOf(&h, m.base), .disk_full));
    const told = h.state.ring.last;
    try testing.expectEqual(@as(u16, 13), (try codec.decodeState(try codec.encodeState(h.state, 1, buf), back)).format_version);
    try testing.expectEqual(h.digest(), api.digest(State, back));
    _ = try acceptedOf(try h.call(m.session, m.next, .{ .computers = .{ .@"resume" = .{ .computer = m.base } } }));
    // A resume that fails puts the pause back, with its cause.
    try testing.expectEqual(@as(u16, 13), codec.formatOf(h.state));
    try h.driverOk();
    try testing.expectEqual(@as(u16, 12), (try codec.decodeState(try codec.encodeState(h.state, 2, buf), back)).format_version);
    // The engine that runs tells a client that follows late what it told the others.
    const cause = &h.state.ring.slots[@intCast(told % core.events.capacity)].event.computer_state.pause_cause;
    try testing.expectEqual(api.PauseCause.disk_full, cause.*.?);
    var batch: core.events.Batch = .{};
    const before: ids.EventSeq = ids.make(ids.EventSeq, told - 1);
    try testing.expectEqual(core.events.Read.events, core.events.read(.none, &h.state.ring, h.state.history, h.state.history, before, &batch));
    // One started from the save has it no more, of the pause nor of the resume that said it too: a
    // client from before either starts from the whole state, and one that was told of both goes on.
    try testing.expectEqual(core.events.Read.resync, core.events.read(.none, &back.ring, back.history, back.history, before, &batch));
    try testing.expectEqual(core.events.Read.resync, core.events.read(.none, &back.ring, back.history, back.history, ids.make(ids.EventSeq, told), &batch));
    try testing.expect(told < back.ring.clients_from);
    var end = back.ring.clients_from;
    while (!back.ring.get(end).?.ends_input) end += 1;
    try testing.expectEqual(core.events.Read.events, core.events.read(.none, &back.ring, back.history, back.history, ids.make(ids.EventSeq, end), &batch));
    // All else is as it was.
    cause.* = null;
    h.state.ring.slots[@intCast(back.ring.clients_from % core.events.capacity)].event.computer_state.pause_cause = null;
    try testing.expectEqual(h.digest(), api.digest(State, back));
}

test "why a computer is paused stays with it until it runs or stops, and is never lost to a word that names none" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    var number = m.next;
    const cp = (try acceptedOf(try h.call(m.session, number, .{ .checkpoints = .{ .create = .{ .computer = m.base, .label = null } } }))).checkpoint.checkpoint;
    number += 1;
    try h.finish(h.lastEffect(), .ok);

    // An older helper says that it is paused and not why. The cause that comes later is told once.
    try h.run(pausedSeen(m.base, gen, null));
    try testing.expectEqual(null, causeOf(&h, m.base));
    try h.run(pausedSeen(m.base, gen, .disk_full));
    try testing.expect(h.out.changed);
    try testing.expectEqual(api.PauseCause.disk_full, causeOf(&h, m.base).?);
    const told = h.state.ring.last;
    for ([_]?api.PauseCause{ null, .disk_failed, .disk_full }) |later| {
        try h.run(pausedSeen(m.base, gen, later));
        try testing.expect(!h.out.changed);
    }
    try testing.expectEqual(told, h.state.ring.last);
    try testing.expectEqual(api.PauseCause.disk_full, causeOf(&h, m.base).?);
    try h.follow();

    // A resume, a stop and a restore that fail put the pause back with its cause.
    for ([_]api.MutationCall{
        .{ .computers = .{ .@"resume" = .{ .computer = m.base } } },
        .{ .computers = .{ .stop = .{ .computer = m.base } } },
        .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } },
    }) |call| {
        _ = try acceptedOf(try h.call(m.session, number, call));
        number += 1;
        try testing.expectEqual(api.PauseCause.disk_full, causeOf(&h, m.base).?);
        try h.follow();
        try h.finish(h.lastEffect(), .{ .failed = .failed });
        try testing.expectEqual(api.ComputerState.paused, stateOf(&h, m.base));
        try testing.expectEqual(api.PauseCause.disk_full, causeOf(&h, m.base).?);
        try h.follow();
    }

    // A restore done leaves it paused on another disk, under another helper: that one's to say.
    _ = try acceptedOf(try h.call(m.session, number, .{ .checkpoints = .{ .restore = .{ .computer = m.base, .checkpoint = cp } } }));
    number += 1;
    try h.finish(h.lastEffect(), .ok);
    try testing.expectEqual(api.PauseCause.disk_full, causeOf(&h, m.base).?);
    try h.finish(h.lastEffect(), .ok);
    try testing.expectEqual(api.ComputerState.paused, stateOf(&h, m.base));
    try testing.expectEqual(null, causeOf(&h, m.base));
    try h.follow();

    // A resume done ends it, and so does a stop.
    try h.run(pausedSeen(m.base, genOf(&h, m.base), .disk_failed));
    try testing.expectEqual(api.PauseCause.disk_failed, causeOf(&h, m.base).?);
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .@"resume" = .{ .computer = m.base } } }));
    number += 1;
    try h.finish(h.lastEffect(), .ok);
    try testing.expectEqual(null, causeOf(&h, m.base));
    try h.run(pausedSeen(m.base, genOf(&h, m.base), .disk_full));
    _ = try acceptedOf(try h.call(m.session, number, .{ .computers = .{ .stop = .{ .computer = m.base } } }));
    try h.finish(h.lastEffect(), .ok);
    try testing.expectEqual(api.ComputerState.stopped, stateOf(&h, m.base));
    try testing.expectEqual(null, causeOf(&h, m.base));
    try h.follow();
}

/// The next start reads the state as the engine saves it when it stops now.
fn expectReadAtNextStart(h: *const Harness) !void {
    const buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(buf);
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    _ = try codec.decodeState(try codec.encodeState(h.state, 1, buf), back);
}

test "an extension turned off while one of its rules is being taken out is read at the next start" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withComputer(&h);
    const allow = try acmeRule("allow-web-search", .allow, "api.acme.dev", .{ .versioned_prefix = try api.ToolKind.init("web_search_") });
    const hold = try acmeRule("hold-web-fetch", .hold, "api.acme.dev", .{ .versioned_prefix = try api.ToolKind.init("web_fetch_") });
    try stage(&h, m.base, &.{ .{ .rule = allow }, .{ .rule = hold } });
    _ = try acceptedOf(try activate(&h, m.session, m.next, .install, m.base, 2));
    try h.driverOk();
    // The computer starts: its driver answers none of what follows until it is done.
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = m.base } } }));
    const start = h.lastEffect();
    // A hold taken out lets more through: its rule stays until the driver has it.
    _ = try acceptedOf(try h.call(m.session, m.next + 2, .{ .network = .{ .remove_rule = .{ .computer = m.base, .id = hold.id } } }));
    const removal = h.lastEffect();
    try testing.expectEqual(@as(usize, 2), rulesOfAcme(&h));
    _ = try acceptedOf(try h.call(m.session, m.next + 3, try disableCall(m.base)));
    const off = h.lastEffect();
    try testing.expectEqual(@as(usize, 0), rulesOfAcme(&h));
    try expectReadAtNextStart(&h);
    try h.finish(start, .ok);
    try h.finish(removal, .ok);
    try h.finish(off, .ok);
    try testing.expectEqual(@as(usize, 0), rulesOfAcme(&h));
    try h.follow();
    try expectReadAtNextStart(&h);
}

test "a request answered again while its first answer waits to be sent again is read at the next start" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try tickToDeadline(&h);
    const line = lineAt(&h, m.base, 1).?.line;
    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .allow_once));
    const first = answerRow(&h) orelse return error.TestUnexpectedResult;
    // Lost after 10 s, then at once while the helper is silent: 1, 2, 4 s, and now 8 s.
    try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + 10 * std.time.ns_per_s } });
    try h.finish(first, .gave_up);
    for (0..3) |_| {
        try tickToDeadline(&h);
        try h.finish(answerRow(&h) orelse return error.TestUnexpectedResult, .gave_up);
    }
    const again_at = h.out.deadline_awake_ns.?;
    try testing.expectEqual(8 * std.time.ns_per_s, again_at - h.state.awake_ns);
    // The helper goes on a second later: the request passed, its yes spent.
    try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + std.time.ns_per_s } });
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = line } } });
    try testing.expect(lineAt(&h, m.base, 1) == null);
    // The same request comes again, and is shown before the first answer goes again.
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    try tickToDeadline(&h);
    try testing.expect(h.state.awake_ns < again_at);
    try testing.expect(lineAt(&h, m.base, 1).?.line != line);
    _ = try acceptedOf(try answerLine(&h, m.session, m.next + 1, m.base, 1, .allow_once));
    try expectReadAtNextStart(&h);
    // Each answer is asked of the driver by itself, and done by itself.
    var rows: [2]core.EffectRow = undefined;
    var n: usize = 0;
    for (h.state.operations.constSlice()) |*op| switch (op.work) {
        .answer_ask => {
            rows[n] = op.effectRow();
            n += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), n);
    for (&rows) |row| try h.finish(row, .ok);
    try h.follow();
    try expectReadAtNextStart(&h);
}

/// Every kind of call, of answer and of word from a computer, in any order and overlapping: each
/// state between two of them is one a stop may save, and `Harness.run` holds it to the check the
/// next start makes of it.
const Mixed = struct {
    h: *Harness,
    r: std.Random,
    session: ids.SessionId,
    next: u64,
    computers: [2]ids.ComputerId,
    secrets: std.ArrayList(ids.SecretId),
    /// The effects handed out and not answered yet.
    out: std.ArrayList(core.EffectRow),
    focus: Focus,

    const every_step: [40]u32 = blk: {
        var all: [40]u32 = undefined;
        for (&all, 0..) |*n, i| n.* = i;
        break :blk all;
    };

    /// What a run does most of, for what takes many steps of one kind to meet.
    const Focus = enum {
        all,
        rules,
        asks,

        /// The steps it picks from, as `step` numbers them.
        fn steps(f: Focus) []const u32 {
            return switch (f) {
                .all => &every_step,
                .rules => &.{ 0, 1, 2, 3, 8, 11, 12, 20, 21, 22, 23, 24, 25, 26 },
                .asks => &.{ 0, 1, 2, 3, 4, 5, 8, 31, 32, 33, 34, 35, 37, 38, 39 },
            };
        }
    };

    const hosts = [_][]const u8{ "api.acme.dev", "pypi.org" };
    const rule_ids = [_][]const u8{ "one", "two" };
    const tools = [_][]const u8{ "web_search_", "web_fetch_" };

    fn take(m: *Mixed) !void {
        for (m.h.out.effects.constSlice()) |row| try m.out.append(testing.allocator, row);
    }

    fn call(m: *Mixed, c: api.MutationCall) !void {
        const reply = try m.h.call(m.session, m.next, c);
        m.next += 1;
        switch (reply) {
            .accepted => |a| switch (a) {
                .secret => |s| try m.secrets.append(testing.allocator, s.secret),
                else => {},
            },
            .refused => {},
        }
        try m.take();
    }

    fn rule(m: *Mixed, of_acme: bool) !api.Rule {
        const id = rule_ids[m.r.uintLessThan(usize, rule_ids.len)];
        // Rules act on each other where they are of one host.
        const host = hosts[0];
        const tool: api.ToolMatch = if (of_acme or m.r.boolean()) .{ .versioned_prefix = try api.ToolKind.init(tools[m.r.uintLessThan(usize, tools.len)]) } else .none;
        const action = m.r.enumValue(api.RuleAction);
        return if (of_acme) acmeRule(id, action, host, tool) else userRule(id, action, host, tool);
    }

    fn step(m: *Mixed) !void {
        // What overlaps is of one computer: the other has a small share.
        const c = m.computers[@intFromBool(m.r.uintLessThan(u32, 8) == 0)];
        const host = hosts[m.r.uintLessThan(usize, hosts.len)];
        const gen = genOf(m.h, c);
        const steps = m.focus.steps();
        switch (steps[m.r.uintLessThan(usize, steps.len)]) {
            // An answer to what is out, in any order.
            0...7 => if (m.out.items.len > 0) {
                const at = m.r.uintLessThan(usize, m.out.items.len);
                // What a helper is slow to answer, or never does, is what others overtake.
                const slow = switch (m.out.items[at].effect) {
                    .change_rules, .answer_ask => m.r.uintLessThan(u32, 4) > 0,
                    else => false,
                };
                const lost = switch (m.out.items[at].effect) {
                    .answer_ask => true,
                    else => false,
                };
                if (slow and !lost) return;
                const row = m.out.swapRemove(at);
                const outcome: core.effects.DriverOutcome = if (slow) .gave_up else switch (m.r.uintLessThan(u32, 6)) {
                    0 => .gave_up,
                    1 => .{ .failed = .failed },
                    else => .ok,
                };
                try m.h.finish(row, outcome);
                try m.take();
            },
            8...10 => try m.call(.{ .computers = .{ .start = .{ .computer = c } } }),
            11 => try m.call(.{ .computers = .{ .stop = .{ .computer = c } } }),
            12 => try m.call(.{ .checkpoints = .{ .create = .{ .computer = c, .label = null } } }),
            13 => try m.call(.{ .checkpoints = .{ .restore = .{ .computer = c, .checkpoint = ids.make(ids.CheckpointId, m.r.intRangeAtMost(u64, 1, 3)) } } }),
            14 => try m.call(.{ .network = .{ .set_mode = .{ .computer = c, .mode = m.r.enumValue(api.NetworkMode) } } }),
            15 => try m.call(try hostCall(.allow, c, host)),
            16 => try m.call(try hostCall(.revoke, c, host)),
            17 => try m.call(try hostCall(.read, c, host)),
            18 => try m.call(try hostCall(.unread, c, host)),
            19 => try m.call(.{ .network = .{ .add_rule = .{ .computer = c, .rule = try m.rule(false) } } }),
            20, 21 => try m.call(.{ .network = .{ .remove_rule = .{ .computer = c, .id = try api.RuleId.init(rule_ids[m.r.uintLessThan(usize, rule_ids.len)]) } } }),
            22, 23, 24 => {
                var items: [3]input.ExtensionItem = undefined;
                var n: usize = 0;
                if (m.r.boolean()) {
                    items[n] = .{ .host = try api.Host.init(host) };
                    n += 1;
                }
                for (0..m.r.intRangeAtMost(usize, 1, 2)) |_| {
                    items[n] = .{ .rule = try m.rule(true) };
                    n += 1;
                }
                try stage(m.h, c, items[0..n]);
                if (m.r.boolean()) _ = try activate(m.h, m.session, m.next, .install, c, @intCast(n)) else _ = try activate(m.h, m.session, m.next, .enable, c, @intCast(n));
                m.next += 1;
                try m.take();
            },
            25, 26 => try m.call(try disableCall(c)),
            27 => try m.call(try removeCall()),
            28 => {
                var name: [16]u8 = undefined;
                try m.call(try secretAdd(try std.fmt.bufPrint(&name, "s{d}", .{m.r.uintLessThan(u32, 3)}), host, "a-secret-value"));
            },
            29, 30 => if (m.secrets.items.len > 0) {
                const s = m.secrets.items[m.r.uintLessThan(usize, m.secrets.items.len)];
                try m.call(.{ .secrets = switch (m.r.uintLessThan(u32, 4)) {
                    0 => .{ .delete = .{ .secret = s } },
                    1 => .{ .detach = .{ .secret = s, .computer = c } },
                    else => .{ .attach = .{ .secret = s, .computer = c, .env_var = try api.EnvVar.init(if (m.r.boolean()) "KEY" else "TOKEN") } },
                } });
            },
            31, 32 => {
                try m.h.run(try heldOf(c, gen, 1, hosts[1], 0, 1));
                try m.take();
            },
            33...35 => if (m.h.state.ask_lines.len > 0) {
                const line = m.h.state.ask_lines.items[m.r.uintLessThan(usize, m.h.state.ask_lines.len)];
                if (m.r.boolean()) {
                    try m.h.run(.{ .observation = .{ .yes_spent = .{ .computer = line.computer, .helper_gen = genOf(m.h, line.computer), .fingerprint = line.fingerprint, .line = line.line } } });
                    try m.take();
                } else {
                    _ = try answerLine(m.h, m.session, m.next, line.computer, line.fingerprint[0], if (m.r.boolean()) .allow_once else .deny);
                    m.next += 1;
                    try m.take();
                }
            },
            36 => {
                try m.h.run(exitOf(m.h, c));
                try m.take();
            },
            else => {
                try m.h.run(.{ .clock = .{ .awake_ns = m.h.state.awake_ns + m.r.uintLessThan(u64, 5) * std.time.ns_per_s } });
                try m.take();
            },
        }
    }
};

test "whatever calls, answers and words of computers overlap, each state between two is one the next start reads" {
    for (0..mixed_seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        var h = try Harness.init();
        defer h.deinit();
        const session = try h.register();
        var m: Mixed = .{ .h = &h, .r = prng.random(), .session = session, .next = 1, .computers = undefined, .secrets = .empty, .out = .empty, .focus = @fromBackingInt(@intCast(seed % 3)) };
        defer m.secrets.deinit(testing.allocator);
        defer m.out.deinit(testing.allocator);
        for (&m.computers, [_][]const u8{ "main", "other" }) |*c, name| {
            c.* = (try acceptedOf(try h.call(session, m.next, try setupCall(name)))).computer.computer;
            m.next += 1;
            try h.driverOk();
        }
        for (0..100) |n| m.step() catch |err| {
            std.debug.print("seed {d}, step {d}: {t}\n", .{ seed, n, err });
            return err;
        };
        try h.follow();
        try expectReadAtNextStart(&h);
    }
}

/// How many runs of `Mixed` the test makes.
const mixed_seeds = 200;

const signin_link = "https://auth.example.com/oauth/authorize?redirect_uri=http://localhost:1455/auth/callback&state=";

/// You say yes to the first link that waits.
fn approveFirst(h: *Harness, session: ids.SessionId, number: u64) !api.Reply {
    return h.call(session, number, .{ .links = .{ .approve = .{ .link = h.state.links.items[0].id } } });
}

test "a sign-in has its whole time from your yes, however late you gave it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withRunning(&h);
    try h.run(try asked(m.base, signin_link ++ "first"));
    // The link has a tenth of its time left as you say yes.
    const yes = limits.link_ttl_ns / 10 * 9;
    try h.run(.{ .clock = .{ .awake_ns = yes } });
    _ = try acceptedOf(try approveFirst(&h, m.session, m.next));
    try h.driverOk();
    try h.driverOk();
    // The password and the second factor take longer than that.
    try h.run(.{ .clock = .{ .awake_ns = yes + limits.link_ttl_ns - 1 } });
    try testing.expectEqual(api.PortState.open, portOf(&h, m.base, 1455).?.state);
    try h.run(.{ .clock = .{ .awake_ns = yes + limits.link_ttl_ns } });
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 1455).?.state);
}

/// The state that input `h.last` leaves `saved` in, read from a slot of `format`.
fn playedAs(h: *const Harness, saved: []const u8, format: u16, out: *State) !void {
    var bytes: [limits.log_slot_size]u8 = undefined;
    const slot = try codec.encodeSlot(.{ .input = h.state.last_input, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &h.last, h.out.by_new_rule, &bytes);
    if (std.mem.readInt(u16, slot[32..34], .little) != format) {
        std.mem.writeInt(u16, slot[32..34], format, .little);
        codec.resealSlot(slot);
    }
    try testing.expectEqual(@as(usize, 1), (try codec.replay(.none, out, saved, &.{slot})).applied);
}

test "an input that a newer rule decides is a slot of the newest format, and in an older one it is played by the older rules" {
    const Case = enum { granted_port_left, granted_port_closed, sign_in_again, whole_time, ruled, unused_yes, underscore };
    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const saved_buf = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved_buf);
    const yes = limits.link_ttl_ns / 2;
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        switch (case) {
            .granted_port_left => {
                _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 1024, 65535)));
                try h.run(try asked(m.base, signin_link ++ "first"));
            },
            .granted_port_closed => {
                _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 1024, 65535)));
                try h.run(listening(m.base, 1, &.{1455}));
                try h.driverOk();
                try h.run(try asked(m.base, signin_link ++ "first"));
            },
            .sign_in_again => {
                try h.run(try asked(m.base, signin_link ++ "first"));
                _ = try acceptedOf(try approveFirst(&h, m.session, m.next));
                try h.driverOk();
                try h.driverOk();
                try h.run(try asked(m.base, signin_link ++ "second"));
            },
            .whole_time => {
                try h.run(try asked(m.base, signin_link ++ "first"));
                try h.run(.{ .clock = .{ .awake_ns = yes } });
            },
            .ruled => try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "api.example.com", 0, 1)),
            .unused_yes => {
                _ = try leaveUnusedYeses(&h, m.session, m.next, m.base);
                try h.run(.{ .clock = .{ .awake_ns = 2 * limits.ask_yes_unused_ns } });
            },
            .underscore => try h.run(try heldOf(m.base, genOf(&h, m.base), 1, "my_app.example.com", 0, 1)),
        }
        const saved = try codec.encodeState(h.state, 1, saved_buf);
        switch (case) {
            .granted_port_left => try h.run(listening(m.base, 1, &.{1455})),
            .granted_port_closed, .sign_in_again => _ = try acceptedOf(try approveFirst(&h, m.session, m.next + 1)),
            .whole_time => _ = try acceptedOf(try approveFirst(&h, m.session, m.next)),
            .ruled => try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = genOf(&h, m.base), .fingerprint = @splat(1), .how = .rule } } }),
            .unused_yes => try h.run(try heldOf(m.base, genOf(&h, m.base), limits.ask_lines_per_computer + 1, "api.example.com", 0, 1)),
            .underscore => _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, 1, .always_deny)),
        }
        try testing.expect(h.out.by_new_rule);
        try testing.expectEqual(codec.slot_format_version, codec.slotFormatOf(&h.last, h.out.by_new_rule));
        try playedAs(&h, saved, codec.slot_format_version, back);
        try testing.expectEqualSlices(u8, &h.digest(), &api.digest(State, back));
        for ([_]u16{ 6, 7, 8 }) |format| {
            // Format 6 has no listeners, and no pre-grant.
            if (format == 6 and (case == .granted_port_left or case == .granted_port_closed)) continue;
            try playedAs(&h, saved, format, back);
            switch (case) {
                .granted_port_left => {
                    try testing.expectEqual(api.PortKind.forward, back.ports.items[0].kind);
                    try testing.expectEqual(h.state.next.operation + 1, back.next.operation);
                },
                .granted_port_closed, .sign_in_again => {
                    try testing.expectEqual(api.PortState.open, back.ports.items[0].state);
                    try testing.expectEqual(@as(usize, 0), back.operations.len);
                },
                .whole_time => {
                    try testing.expectEqual(limits.link_ttl_ns, back.ports.items[0].expires_awake_ns);
                    try testing.expectEqual(yes + limits.link_ttl_ns, h.state.ports.items[0].expires_awake_ns);
                },
                .ruled => {
                    try testing.expectEqual(.held, back.ask_lines.items[0].status);
                    try testing.expectEqual(@as(usize, 0), h.state.ask_lines.len);
                },
                .unused_yes => {
                    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(1)), &back.ask_lines.items[0].fingerprint);
                    try testing.expectEqual(@as(usize, 0), back.operations.len);
                    try testing.expectEqual(h.state.next_ask_line, back.next_ask_line + 1);
                },
                .underscore => {
                    try testing.expectEqual(.held, back.ask_lines.items[0].status);
                    try testing.expectEqual(h.state.rules.len, back.rules.len + 1);
                },
            }
        }
    }
}

test "an input that the older rules decide the same way stays in the format before" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    const gen = genOf(&h, m.base);
    // A sign-in answered at once, on a computer that listens where nothing is allowed in advance.
    try h.run(listening(m.base, 1, &.{1455}));
    try testing.expect(!h.out.by_new_rule);
    try h.run(try asked(m.base, signin_link ++ "first"));
    try testing.expect(!h.out.by_new_rule);
    _ = try acceptedOf(try approveFirst(&h, m.session, m.next));
    try testing.expect(!h.out.by_new_rule);
    // Its port takes the place of the one its listener would have.
    _ = try acceptedOf(try h.call(m.session, m.next + 1, portsGrantCall(m.base, 1024, 65535)));
    try testing.expect(!h.out.by_new_rule);
    // A request that ended without a rule, and one whose line a rule finds not answered.
    try h.run(try heldOf(m.base, gen, 1, "api.example.com", 0, 1));
    for ([_]input.HoldEnd{ .limit, .rule }) |how| {
        try h.run(.{ .observation = .{ .hold_ended = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .how = how } } });
        try testing.expect(!h.out.by_new_rule);
    }
    try testing.expectEqual(codec.slot_format_plain, codec.slotFormatOf(&h.last, h.out.by_new_rule));
}

/// A computer whose first sign-in you said yes to: its port is bound and its browser was sent, and the
/// program was then started again and asks once more, for the same port.
fn withSignInAgain(h: *Harness) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64, first: ids.PortId, again: ids.LinkId } {
    const m = try withRunning(h);
    try h.run(try asked(m.base, signin_link ++ "first"));
    _ = try acceptedOf(try approveFirst(h, m.session, m.next));
    try h.driverOk();
    try h.driverOk();
    try h.run(try asked(m.base, signin_link ++ "second"));
    return .{ .session = m.session, .base = m.base, .next = m.next + 1, .first = portOf(h, m.base, 1455).?.id, .again = h.state.links.items[0].id };
}

test "a yes to a sign-in started again closes the port of the one given up, and then binds its own" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withSignInAgain(&h);
    const said = (try acceptedOf(try approveFirst(&h, m.session, m.next))).link;
    try testing.expectEqual(m.again, said.link);
    try testing.expectEqual(m.first, h.lastEffect().effect.close_port.port);
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 1455).?.state);
    try expectReadAtNextStart(&h);
    // It is answered: a second yes changes nothing.
    try testing.expectEqual(refused(.operation_under_way), try approveFirst(&h, m.session, m.next + 1));
    try h.run(.{ .clock = .{ .awake_ns = 1 } });
    // A close whose answer was lost is asked again; no port is bound before it is answered.
    const close = core.EffectRow{ .id = h.state.operations.items[0].effect, .op = said.op, .effect = .{ .close_port = .{ .port = m.first } } };
    try h.finish(close, .gave_up);
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
    try tickToDeadline(&h);
    try testing.expectEqual(m.first, h.lastEffect().effect.close_port.port);
    try h.driverOk();
    const bind = h.lastEffect().effect.open_port;
    try testing.expect(bind.port != m.first);
    try testing.expectEqual(@as(u16, 1455), bind.host_port);
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
    try h.driverOk();
    try testing.expect(std.mem.endsWith(u8, h.lastEffect().effect.open_link.url.slice(), "state=second"));
    try testing.expectEqual(api.PortState.open, portOf(&h, m.base, 1455).?.state);
    try testing.expectEqual(@as(usize, 0), h.state.links.len);
    try h.follow();
}

test "the port of a sign-in given up closes for the next one's yes, and nothing is bound for a link that ended meanwhile" {
    const Ends = enum { denied, expired, computer_stopped, network_closed };
    for (std.enums.values(Ends)) |ends| {
        errdefer std.debug.print("case {s}\n", .{@tagName(ends)});
        var h = try Harness.init();
        defer h.deinit();
        const m = try withSignInAgain(&h);
        _ = try acceptedOf(try approveFirst(&h, m.session, m.next));
        const close = h.lastEffect();
        switch (ends) {
            .denied => _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .links = .{ .deny = .{ .link = m.again } } })),
            .expired => try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } }),
            .computer_stopped => _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .stop = .{ .computer = m.base } } })),
            .network_closed => _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .network = .{ .set_mode = .{ .computer = m.base, .mode = .closed } } })),
        }
        try testing.expectEqual(@as(usize, 0), h.state.links.len);
        try h.finish(close, .ok);
        try testing.expectEqual(@as(usize, 0), h.state.ports.len);
        for (h.out.effects.constSlice()) |*row| try testing.expect(std.meta.activeTag(row.effect) != .open_port);
    }
}

test "a sign-in that is done as you say yes to the next one makes room for it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withSignInAgain(&h);
    _ = try acceptedOf(try approveFirst(&h, m.session, m.next));
    const close = h.lastEffect();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = m.first } } });
    try h.finish(close, .{ .failed = .failed });
    try testing.expectEqual(@as(u16, 1455), h.lastEffect().effect.open_port.host_port);
    try testing.expect(portOf(&h, m.base, 1455).?.id != m.first);
}

test "a yes to a sign-in leaves the port of another computer's, of one being bound, and of one that closes" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withSignInAgain(&h);
    const other = (try acceptedOf(try h.call(m.session, m.next, try setupCall("other")))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = other } } }));
    try h.driverOk();
    try h.run(try asked(other, signin_link ++ "other"));
    const theirs = h.state.links.items[1].id;
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 2, .{ .links = .{ .approve = .{ .link = theirs } } }));
    _ = try acceptedOf(try approveFirst(&h, m.session, m.next + 3));
    const close = h.lastEffect();
    // While the first port closes, and while the second is bound.
    try h.run(try asked(m.base, signin_link ++ "third"));
    const third = h.state.links.items[2].id;
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 4, .{ .links = .{ .approve = .{ .link = third } } }));
    try h.finish(close, .ok);
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 5, .{ .links = .{ .approve = .{ .link = third } } }));
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
}

test "a pre-grant opens no port a sign-in waits for, before your yes and after it, and opens it once the link is gone" {
    const Then = enum { approved, denied, expired };
    for (std.enums.values(Then)) |then| {
        errdefer std.debug.print("case {s}\n", .{@tagName(then)});
        var h = try Harness.init();
        defer h.deinit();
        const m = try withRunning(&h);
        _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 1024, 65535)));
        // The program asks for its link, and the helper sees it listen within a second.
        try h.run(try asked(m.base, signin_link ++ "first"));
        try h.run(listening(m.base, 1, &.{ 1455, 3000 }));
        try testing.expect(portOf(&h, m.base, 1455) == null);
        try testing.expect(portOf(&h, m.base, 3000) != null);
        try expectReadAtNextStart(&h);
        // A build that opens every pre-granted listener does not read this state as its own.
        try testing.expectEqual(core.codec.state_format_version, core.codec.formatOf(h.state));
        try finishAll(&h, .ok);
        switch (then) {
            .approved => {
                _ = (try acceptedOf(try approveFirst(&h, m.session, m.next + 1))).link_callback;
                try testing.expectEqual(api.PortKind.oneshot_callback, portOf(&h, m.base, 1455).?.kind);
                continue;
            },
            .denied => _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .links = .{ .deny = .{ .link = h.state.links.items[0].id } } })),
            .expired => try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns } }),
        }
        try testing.expectEqual(api.PortKind.forward, portOf(&h, m.base, 1455).?.kind);
        try testing.expectEqual(core.codec.state_format_uncaused, core.codec.formatOf(h.state));
    }
}

/// A computer whose listener on 1455 a pre-grant opened to your Mac, or you did, before its program asked
/// for a sign-in that comes back there.
fn withForwardFirst(h: *Harness, granted_by: api.PortGrantedBy) !struct { session: ids.SessionId, base: ids.ComputerId, next: u64, forward: ids.PortId, link: ids.LinkId } {
    const m = try withRunning(h);
    switch (granted_by) {
        .pre_grant => {
            _ = try acceptedOf(try h.call(m.session, m.next, portsGrantCall(m.base, 1024, 65535)));
            try h.run(listening(m.base, 1, &.{1455}));
        },
        .you => _ = try acceptedOf(try h.call(m.session, m.next, .{ .ports = .{ .open = .{ .computer = m.base, .guest_port = 1455, .kind = .forward } } })),
        .link => return error.TestUnexpectedResult,
    }
    try h.driverOk();
    const row = portOf(h, m.base, 1455).?;
    try testing.expectEqual(granted_by, row.granted_by);
    try testing.expectEqual(api.PortState.open, row.state);
    const forward = row.id;
    try h.run(try asked(m.base, signin_link ++ "first"));
    return .{ .session = m.session, .base = m.base, .next = m.next + 1, .forward = forward, .link = h.state.links.items[0].id };
}

test "a yes to a sign-in closes the forward a pre-grant opened at its port, binds its own, and the forward comes back after it" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withForwardFirst(&h, .pre_grant);
    const said = (try acceptedOf(try approveFirst(&h, m.session, m.next))).link;
    try testing.expectEqual(m.link, said.link);
    try testing.expect(h.out.by_new_rule);
    const close = h.lastEffect();
    try testing.expectEqual(m.forward, close.effect.close_port.port);
    try testing.expectEqual(api.PortState.closing, portOf(&h, m.base, 1455).?.state);
    try expectReadAtNextStart(&h);
    // It is answered: a second yes changes nothing.
    try testing.expectEqual(refused(.operation_under_way), try approveFirst(&h, m.session, m.next + 1));
    try h.finish(close, .ok);
    const bind = h.lastEffect().effect.open_port;
    try testing.expectEqual(@as(u16, 1455), bind.host_port);
    try testing.expectEqual(api.PortKind.oneshot_callback, bind.kind);
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
    try h.driverOk();
    try testing.expect(std.mem.endsWith(u8, h.lastEffect().effect.open_link.url.slice(), "state=first"));
    try h.driverOk();
    // The sign-in is done: what you allowed in advance is open again.
    const callback = portOf(&h, m.base, 1455).?.id;
    try h.run(.{ .observation = .{ .port_finished = .{ .port = callback } } });
    while (h.state.operations.len > 0) try h.finish(h.state.operations.items[0].effectRow(), .ok);
    try testing.expectEqual(api.PortGrantedBy.pre_grant, portOf(&h, m.base, 1455).?.granted_by);
    try h.follow();
}

test "a yes to a sign-in leaves a forward you opened at its port, and is refused" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withForwardFirst(&h, .you);
    try testing.expectEqual(refused(.port_busy), try approveFirst(&h, m.session, m.next));
    try testing.expect(!h.out.by_new_rule);
    try testing.expectEqual(api.PortState.open, portOf(&h, m.base, 1455).?.state);
    try testing.expectEqual(m.forward, portOf(&h, m.base, 1455).?.id);
}

test "a pre-granted forward stays open when the sign-in's port of your Mac is another's, and nothing is bound where one took it meanwhile" {
    var h = try Harness.init();
    defer h.deinit();
    const m = try withForwardFirst(&h, .pre_grant);
    const other = (try acceptedOf(try h.call(m.session, m.next, try setupCall("other")))).computer.computer;
    try h.driverOk();
    _ = try acceptedOf(try h.call(m.session, m.next + 1, .{ .computers = .{ .start = .{ .computer = other } } }));
    try h.driverOk();
    try h.run(try asked(other, signin_link ++ "other"));
    const theirs = h.state.links.items[1].id;
    // The forward closes, and the other computer's sign-in takes port 1455 of your Mac before it has.
    _ = try acceptedOf(try approveFirst(&h, m.session, m.next + 2));
    const close = h.lastEffect();
    _ = try acceptedOf(try h.call(m.session, m.next + 3, .{ .links = .{ .approve = .{ .link = theirs } } }));
    try h.finish(close, .ok);
    try testing.expect(portOf(&h, m.base, 1455) == null);
    try testing.expectEqual(@as(usize, 1), h.state.ports.len);
    // Your yes says so when you give it again, and the link still waits.
    try testing.expectEqual(refused(.port_busy), try h.call(m.session, m.next + 4, .{ .links = .{ .approve = .{ .link = m.link } } }));
    try h.follow();

    // Taken before your yes: nothing is closed for a sign-in that cannot be bound.
    var g = try Harness.init();
    defer g.deinit();
    const n = try withForwardFirst(&g, .pre_grant);
    const second = (try acceptedOf(try g.call(n.session, n.next, try setupCall("other")))).computer.computer;
    try g.driverOk();
    _ = try acceptedOf(try g.call(n.session, n.next + 1, .{ .computers = .{ .start = .{ .computer = second } } }));
    try g.driverOk();
    try g.run(try asked(second, signin_link ++ "other"));
    _ = try acceptedOf(try g.call(n.session, n.next + 2, .{ .links = .{ .approve = .{ .link = g.state.links.items[1].id } } }));
    try testing.expectEqual(refused(.port_busy), try approveFirst(&g, n.session, n.next + 3));
    try testing.expectEqual(api.PortState.open, portOf(&g, n.base, 1455).?.state);
}

/// Has `computer`, which runs, hold a request for each of its lines, each answered Allow once after its
/// program gave up: each yes waits at the helper for a copy that never comes. Returns the number of the
/// next call of `session`.
fn leaveUnusedYeses(h: *Harness, session: ids.SessionId, first_number: u64, computer: ids.ComputerId) !u64 {
    const gen = genOf(h, computer);
    var number = first_number;
    for (0..limits.ask_lines_per_computer) |i| {
        const fp: u8 = @intCast(i + 1);
        try h.run(.{ .clock = .{ .awake_ns = h.state.awake_ns + 1 } });
        try h.run(try heldOf(computer, gen, fp, "api.example.com", 0, 1));
        try h.run(.{ .observation = .{ .hold_ended = .{ .computer = computer, .helper_gen = gen, .fingerprint = @splat(fp), .how = .closed } } });
        _ = try acceptedOf(try answerLine(h, session, number, computer, fp, .allow_once));
        number += 1;
        try h.finish(answerRow(h).?, .ok);
    }
    return number;
}

test "the oldest Allow once no request used makes room for a new request, and is taken back at the helper" {
    var h = try Harness.init();
    defer h.deinit();
    h.state.ask_gather_ns = 0;
    const m = try withRunning(&h);
    _ = try leaveUnusedYeses(&h, m.session, m.next, m.base);
    const gen = genOf(&h, m.base);
    const share = limits.ask_lines_per_computer;
    const extra = try heldOf(m.base, gen, share + 1, "api.example.com", 0, 1);
    const oldest = lineAt(&h, m.base, 1).?.line;
    const seen = h.state.ask_times.items[0].last_ns;
    // A yes given just now may be letting its request through: it is left, and the clock is asked for.
    try testing.expectEqual(core.Fate.later, core.fateOf(h.state, &(try input.validate(&extra)).body.observation));
    try h.run(extra);
    try testing.expect(lineAt(&h, m.base, share + 1) == null);
    try testing.expectEqual(seen + limits.ask_yes_unused_ns, h.out.deadline_awake_ns.?);
    try h.run(.{ .clock = .{ .awake_ns = seen + limits.ask_yes_unused_ns } });
    try testing.expectEqual(core.Fate.now, core.fateOf(h.state, &(try input.validate(&extra)).body.observation));
    try h.run(extra);
    try testing.expect(h.out.by_new_rule);
    try testing.expectEqual(api.AskLineStatus.held, lineAt(&h, m.base, share + 1).?.status);
    try testing.expect(lineAt(&h, m.base, 1) == null);
    try testing.expect(lineAt(&h, m.base, 2) != null);
    try testing.expectEqual(@as(usize, share), linesOf(&h, m.base));
    // The helper keeps the yes no longer: the same request sent again is asked about again.
    const taken_back = answerOut(&h) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(api.AskAction.deny, taken_back.action);
    try testing.expectEqual(oldest, taken_back.line);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(1)), &taken_back.fingerprint);
    try expectReadAtNextStart(&h);
    try h.finish(answerRow(&h).?, .ok);
    try h.run(.{ .observation = .{ .yes_spent = .{ .computer = m.base, .helper_gen = gen, .fingerprint = @splat(1), .line = oldest } } });
    try testing.expectEqual(@as(usize, share), linesOf(&h, m.base));
    try testing.expectEqual(@as(usize, 0), h.state.operations.len);
    try h.follow();
}

test "a request that waits, an answer on its way and an Allow & add make no room for a new request" {
    const Line = enum { held, on_its_way, added };
    for (std.enums.values(Line)) |kind| {
        errdefer std.debug.print("case {t}\n", .{kind});
        var h = try Harness.init();
        defer h.deinit();
        h.state.ask_gather_ns = 0;
        const m = try withRunning(&h);
        const gen = genOf(&h, m.base);
        const share = limits.ask_lines_per_computer;
        for (0..share) |i| {
            const fp: u8 = @intCast(i + 1);
            try h.run(try heldOf(m.base, gen, fp, "api.example.com", 0, 1));
            // Each host is another's: an Allow & add of one names no other.
            h.state.ask_lines.items[i].host = try api.Host.init(if (i == 0) "a.example.com" else "b.example.com");
            switch (kind) {
                .held => {},
                .on_its_way => _ = try acceptedOf(try answerLine(&h, m.session, m.next + i, m.base, fp, .allow_once)),
                .added => if (i == 0) {
                    _ = try acceptedOf(try answerLine(&h, m.session, m.next, m.base, fp, .allow_and_add));
                    while (h.state.operations.len > 0) try h.finish(h.state.operations.items[0].effectRow(), .ok);
                },
            }
        }
        try h.run(.{ .clock = .{ .awake_ns = 2 * limits.ask_yes_unused_ns } });
        const extra = try heldOf(m.base, gen, share + 1, "api.example.com", 0, 1);
        try testing.expectEqual(core.Fate.later, core.fateOf(h.state, &(try input.validate(&extra)).body.observation));
        try h.run(extra);
        try testing.expect(!h.out.by_new_rule);
        try testing.expect(lineAt(&h, m.base, share + 1) == null);
        try testing.expectEqual(@as(usize, share), linesOf(&h, m.base));
    }
}
