//! The channel to a service of your Mac (`host-service-channel`, `operation-of-a-request`).
//!
//! You grant a computer one TCP port of your Mac's loopback, with a label you choose. The guest
//! reaches it over a vsock port of its own, which libkrun connects to `{data}/h/<hex16>-serv`:
//! each connection starts with `RVHS` and the port, two bytes big-endian, then plain HTTP/1.1.
//! The computer is known from the socket, never from the bytes; the port is a claim, decided
//! against the grant the policy in force holds. A port with no grant is closed and recorded.
//!
//! Each call is read strictly, whatever the rules say: `http1.zig`'s refusals, and besides
//! `CONNECT`, any `Upgrade` (a WebSocket is never carried here), `HTTP2-Settings`, an `Expect`
//! other than `100-continue`, and a path a service could read as another (a `.` or `..`
//! segment, a back slash, `;`, an empty segment, a broken escape). Its Host is pinned to
//! `127.0.0.1:<port>` and every `Origin` removed, each edit written down; nothing else of it is
//! changed, its body least of all. The call is decided by the service's rules alone
//! (`rules.decideService`): no network setting takes part, so the channel works in a closed
//! computer too. Its method and path are decided first: a call no body could let through is
//! refused before any of its body is read (`rules.decideServiceHead`). Its body is read whole,
//! up to `fields.read_max` and to what the computer's calls may hold at once
//! (`relay.Shared.service_bodies`), only when a rule that may match it names a field of the
//! body or holds it; any other body goes on as it comes once the call is decided.
//!
//! What goes on is written down first: a call's fact (`service-call`) and its header edits are in
//! the record before any byte of it reaches the service, and before the yes that let a held call
//! go is spent; a call whose fact cannot be written is refused, its yes kept. The boundary dials
//! `127.0.0.1:<port>` itself, one connection for each of the guest's, opened again for a call that
//! finds it closed, and checks the call's grant and rules
//! once more just before it dials and just before it forwards. Calls on one connection are
//! served one after another: the next is read only once the reply to the one before ended, and
//! a reply is read as strictly as a call; one whose framing breaks cuts both sides. A program
//! that ends its side once its call is sent still gets the whole reply.
//!
//! A connection is admitted under the grant's id, the number of the policy that made it, and a
//! newer policy that does not hold that id cuts it, a call it holds for your answer with it,
//! before that policy is acknowledged (`policy.Registry`): a revoke, and a revoke then a new grant
//! of the same port, alike. So does a newer policy whose rules no longer let its call in flight
//! go on, decided again on what was read of it: a call dialed, sent or answered is cut by a deny
//! put in force, or by the allow that let it go taken out. A held call is answered Allow once or
//! Deny, and a yes kept for the next copy is a yes under that grant only.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const net = @import("net.zig");
const http1 = @import("http1.zig");
const hold = @import("hold.zig");
const policy = @import("policy.zig");
const rules = @import("rules.zig");
const fields = @import("fields.zig");
const config = @import("config.zig");
const refusal = @import("refusal.zig");
const rec = @import("record.zig");
const relay = @import("relay.zig");

/// The first bytes of every connection on the channel, before the port.
pub const magic = "RVHS";
pub const preamble_len = magic.len + 2;
/// The most connections of one computer served at once on the channel.
pub const workers_max = 64;

const read_max = 64 * 1024;
const client_slot: u1 = 0;
const upstream_slot: u1 = 1;

/// Serves the `services` socket on `path`: each connection a guest opens to a service of your Mac.
pub fn listen(l: *relay.HandoffListener, shared: *relay.Shared, path: []const u8) !void {
    try l.start(shared, path, .{ .max_workers = workers_max, .serve = serve });
}

/// Serves the `services_list` socket on `path`: each connection is told the ports the policy in force
/// grants, one decimal number per line, and closed. It reads nothing the guest sends.
pub fn listenList(l: *relay.HandoffListener, shared: *relay.Shared, path: []const u8) !void {
    try l.start(shared, path, .{ .max_workers = 4, .serve = serveList, .recorded = false });
}

/// Tells one connection the ports granted, and closes it.
pub fn serveList(shared: *relay.Shared, fd: net.Fd, cancel: net.Fd) void {
    var ports: [config.services_max]u16 = undefined;
    const n = shared.policies.registry.grantedPorts(&ports);
    var buf: [config.services_max * 6]u8 = undefined;
    var len: usize = 0;
    for (ports[0..n]) |p| {
        const line = std.fmt.bufPrint(buf[len..], "{d}\n", .{p}) catch break;
        len += line.len;
    }
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
    s.writeAll(buf[0..len], shared.timeouts.handshake_ms) catch |err| switch (err) {
        error.Closed, error.TimedOut => {},
    };
    s.end(false);
}

/// Serves one connection on the channel: its preamble, then its calls, until it ends.
pub fn serve(shared: *relay.Shared, fd: net.Fd, cancel: net.Fd) void {
    const id = shared.next_id.fetchAdd(1, .monotonic);
    const port = readPreamble(fd, cancel, shared.timeouts.handshake_ms) orelse {
        shared.record.write("\"kind\":\"service\",\"id\":{d},\"port\":0,\"way\":\"refused\",\"why\":\"no-preamble\"", .{id});
        net.close(fd);
        return;
    };
    var ch: Channel = .{ .shared = shared, .id = id, .client = .{ .fd = fd, .cancel = cancel }, .cancel = cancel, .port = port, .share = .{ .room = &shared.service_bodies } };
    ch.run();
    ch.leave();
}

/// The port the preamble names, read within `timeout_ms`; null when it is not one.
fn readPreamble(fd: net.Fd, cancel: net.Fd, timeout_ms: i32) ?u16 {
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
    const deadline = net.deadlineIn(timeout_ms);
    var head: [preamble_len]u8 = undefined;
    var got: usize = 0;
    while (got < head.len) {
        const n = s.readUntil(head[got..], deadline) catch return null;
        if (n == 0) return null;
        got += n;
    }
    if (!std.mem.eql(u8, head[0..magic.len], magic)) return null;
    return std.mem.readInt(u16, head[magic.len..][0..2], .big);
}

/// What the record says of one call.
const Fact = struct {
    verdict: []const u8,
    why: []const u8 = "",
    method: []const u8 = "",
    path: []const u8 = "",
    rule: []const u8 = "",
    version: u64 = 0,
    /// The key of the field the deciding rule matched, empty for none, and what the body gave
    /// for it: null when unclear.
    field: []const u8 = "",
    value: ?[]const u8 = null,
    /// Whether the body was read for that field and did not give it as one value.
    unread: bool = false,
    /// What let a held call go: `you` or `rule`; empty for a call that was not held.
    by: []const u8 = "",
    /// What the call asks the service to take in place of what it sends, when that is why it was
    /// refused (`rules.Overridden`); none otherwise.
    override: rules.Overridden = .{},
};

/// How a call's head is sent on: Host pinned, every Origin removed, nothing else changed.
const Rewritten = struct {
    head: []const u8,
    /// The Host the program wrote, when it was not the pinned one.
    host_was: ?[]const u8,
    origins: usize,
};

const OneError = net.Error || error{Cut};

const Channel = struct {
    shared: *relay.Shared,
    id: u64,
    client: net.Stream,
    upstream: net.Stream = .{ .fd = -1 },
    cancel: net.Fd,
    port: u16,
    entry: policy.Entry = .{},
    /// Whether the service was reached once on this connection.
    reached: bool = false,
    calls: u64 = 0,
    /// Bytes read from the program and not used yet.
    cbuf: []u8 = &.{},
    clen: usize = 0,
    /// Bytes read from the service and not used yet.
    ubuf: []u8 = &.{},
    ulen: usize = 0,
    /// The call's head as it is sent on.
    out: []u8 = &.{},
    /// A read of the call's body.
    bbuf: []u8 = &.{},
    /// The call's body as it came, framing and all, and its content once a chunked one is read.
    wire: std.ArrayList(u8) = .empty,
    content: std.ArrayList(u8) = .empty,
    /// What the program sent past the call's end: the start of its next call.
    left: std.ArrayList(u8) = .empty,
    body: http1.Body = .init(.none),
    chunked: bool = false,
    /// The bytes of body this connection counts against `relay.Shared.service_bodies`.
    share: relay.Share,
    /// What came of the body with its head, in `cbuf`, when `readBody` left it to `streamRest`.
    unfed: []const u8 = &.{},

    fn registry(self: *Channel) *policy.Registry {
        return &self.shared.policies.registry;
    }

    fn gpa(self: *Channel) std.mem.Allocator {
        return self.shared.gpa;
    }

    fn label(self: *const Channel) []const u8 {
        return self.entry.label();
    }

    fn endClient(self: *Channel) void {
        if (self.client.fd < 0) return;
        self.registry().detach(&self.entry, client_slot);
        self.client.end(false);
    }

    fn endUpstream(self: *Channel) void {
        if (self.upstream.fd < 0) return;
        self.registry().detach(&self.entry, upstream_slot);
        self.upstream.end(false);
    }

    /// Takes the connection out of the registry once its sockets are closed, and frees what it
    /// read with.
    fn leave(self: *Channel) void {
        self.endUpstream();
        self.endClient();
        self.registry().leave(&self.entry);
        self.dropBody();
        const a = self.gpa();
        for ([_][]u8{ self.cbuf, self.ubuf, self.out, self.bbuf }) |b| if (b.len > 0) a.free(b);
        self.wire.deinit(a);
        self.content.deinit(a);
        self.left.deinit(a);
    }

    fn refuseChannel(self: *Channel, why: []const u8) void {
        self.shared.record.write("\"kind\":\"service\",\"id\":{d},\"port\":{d},\"way\":\"refused\",\"why\":\"{s}\"", .{ self.id, self.port, why });
        self.endClient();
    }

    fn run(self: *Channel) void {
        // Admitted only under a grant the policy in force holds, and registered under its id,
        // in one step: a newer policy that does not hold it cuts the connection.
        const sv = self.registry().enterService(&self.entry, self.port) orelse return self.refuseChannel("not-granted");
        if (!self.registry().attach(&self.entry, client_slot, self.client.fd)) return self.refuseChannel("grant-revoked");
        const a = self.gpa();
        self.cbuf = a.alloc(u8, http1.head_max + read_max) catch return self.refuseChannel("out-of-memory");
        self.ubuf = a.alloc(u8, http1.head_max + read_max) catch return self.refuseChannel("out-of-memory");
        self.out = a.alloc(u8, http1.head_max + 64) catch return self.refuseChannel("out-of-memory");
        self.bbuf = a.alloc(u8, read_max) catch return self.refuseChannel("out-of-memory");
        var esc_buf: [200]u8 = undefined;
        self.shared.record.write("\"kind\":\"service\",\"id\":{d},\"port\":{d},\"label\":\"{s}\",\"grant\":{d},\"way\":\"opened\"", .{ self.id, self.port, rec.esc(&esc_buf, self.label()), sv.grant });
        while (true) {
            const more = self.one() catch |err| {
                // A newer policy cut the call while it was sent or answered: the record says so.
                switch (err) {
                    error.Cut => {},
                    error.Closed, error.TimedOut => if (self.entry.isCut()) {
                        self.shared.record.write("\"kind\":\"service\",\"id\":{d},\"port\":{d},\"way\":\"cut\",\"why\":\"{s}\"", .{ self.id, self.port, self.cutWhy() });
                    },
                }
                break;
            };
            if (!more) break;
        }
    }

    /// Writes the fact of a call that is about to go on. Returns whether it is in the record: one
    /// that is not goes nowhere.
    fn fact(self: *Channel, f: Fact) bool {
        return self.writeFact(.before_the_call, f);
    }

    /// Writes the fact of a call that goes no further. Nothing waits on it, so it is held to what
    /// the record may grow by: a program refused without end does not fill the disk.
    fn told(self: *Channel, f: Fact) void {
        _ = self.writeFact(.of_a_refusal, f);
    }

    fn writeFact(self: *Channel, comptime when: enum { before_the_call, of_a_refusal }, f: Fact) bool {
        var label_buf: [200]u8 = undefined;
        var path_buf: [600]u8 = undefined;
        var method_buf: [200]u8 = undefined;
        var why_buf: [200]u8 = undefined;
        var field_buf: [600]u8 = undefined;
        var field_key_buf: [200]u8 = undefined;
        var value_buf: [400]u8 = undefined;
        const field: []const u8 = if (f.field.len == 0)
            ""
        else if (f.value) |v|
            std.fmt.bufPrint(&field_buf, ",\"field\":\"{s}\",\"value\":\"{s}\"", .{ rec.esc(&field_key_buf, f.field), rec.esc(&value_buf, v) }) catch ""
        else
            std.fmt.bufPrint(&field_buf, ",\"field\":\"{s}\",\"value\":null", .{rec.esc(&field_key_buf, f.field)}) catch "";
        var by_buf: [32]u8 = undefined;
        const by: []const u8 = if (f.by.len == 0) "" else std.fmt.bufPrint(&by_buf, ",\"by\":\"{s}\"", .{f.by}) catch "";
        var override_buf: [40]u8 = undefined;
        const override: []const u8 = if (!f.override.any()) "" else std.fmt.bufPrint(&override_buf, ",\"override\":\"{s}\"", .{f.override.word()}) catch "";
        const path = self.shared.record.shown(&path_buf, f.path, 300);
        const line = "\"kind\":\"service-call\",\"id\":{d},\"call\":{d},\"port\":{d},\"label\":\"{s}\",\"grant\":{d},\"method\":\"{s}\",\"path\":\"{s}\",\"path_bytes\":{d},\"verdict\":\"{s}\",\"why\":\"{s}\",\"rule\":\"{s}\",\"rule_version\":{d}{s}{s}{s}";
        const args = .{
            self.id,                        self.calls,     self.port,  rec.esc(&label_buf, self.label()), self.entry.grant,
            rec.esc(&method_buf, f.method), path orelse "", f.path.len, f.verdict,                         rec.esc(&why_buf, f.why),
            f.rule,                         f.version,      field,      by,                                override,
        };
        switch (when) {
            // Without its path the line does not say which call went on.
            .before_the_call => return path != null and self.shared.record.put(line, args),
            .of_a_refusal => {
                self.shared.record.write(line, args);
                return true;
            },
        }
    }

    /// Refuses the call, says why in the record, answers the program in plain words and ends.
    fn refuse(self: *Channel, f: Fact, status: []const u8, words: []const u8) void {
        self.told(f);
        self.answer(status, words);
    }

    fn answer(self: *Channel, status: []const u8, words: []const u8) void {
        var body_buf: [refusal.text_max + 1]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{s}\n", .{words}) catch return;
        var buf: [1024]u8 = undefined;
        const text = http1.formatPlainReply(&buf, status, body) orelse return;
        self.client.writeAll(text, self.shared.timeouts.idle_ms) catch |err| switch (err) {
            error.Closed, error.TimedOut => {},
        };
    }

    /// Cuts both sides: what the service sent, or did, cannot be read as one reply.
    fn cut(self: *Channel, why: []const u8) OneError {
        self.shared.record.write("\"kind\":\"reply-cut\",\"id\":{d},\"call\":{d},\"port\":{d},\"why\":\"{s}\"", .{ self.id, self.calls, self.port, why });
        self.endUpstream();
        self.endClient();
        return error.Cut;
    }

    /// One call and its reply. Returns whether the connection can carry another.
    fn one(self: *Channel) OneError!bool {
        const timeouts = self.shared.timeouts;
        // Between calls, wait up to `idle_ms` for the next to begin; once it has, its head is read
        // within `request_head_ms`.
        if (self.calls > 0 and self.clen == 0) {
            const n = try self.client.read(self.cbuf, timeouts.idle_ms);
            if (n == 0) return false;
            self.clen = n;
        }
        const head_deadline = net.deadlineIn(timeouts.request_head_ms);
        const head_len = (http1.readHead(&self.client, self.cbuf, &self.clen, head_deadline) catch |err| switch (err) {
            error.Closed => return error.Closed,
            error.TimedOut => return error.TimedOut,
            else => {
                self.calls += 1;
                self.refuse(.{ .verdict = "refused", .why = http1.refusalName(err) }, "431 Request Header Fields Too Large", "Ravine did not forward this call: its head is too large.");
                return false;
            },
        }) orelse return false;
        self.calls += 1;
        const head = self.cbuf[0..head_len];
        var request: http1.Request = undefined;
        request.parseAnyHost(head) catch |err| {
            self.refuse(.{ .verdict = "refused", .why = http1.refusalName(err) }, "400 Bad Request", "Ravine did not forward this call: its head could not be read one way only.");
            return false;
        };
        const method = request.method.of(head);
        const path = request.path.of(head);
        if (structural(head, &request)) |why| {
            self.refuse(.{ .verdict = "refused", .why = why, .method = method, .path = path }, "403 Forbidden", "Ravine did not forward this call: a service of this Mac is called with plain HTTP/1.1 requests on paths read one way only.");
            return false;
        }
        const rewritten = self.rewrite(head, &request);
        // A call that asks the service to take another method or path (`http1.Overrides`) is
        // matched as one whose method or path is not known.
        const overridden = rules.Overridden.of(request.overrides(head));

        // Decided by its method and path before any of its body is read, when no body could
        // change the verdict: a call refused here is never read further, whatever length it
        // declares. Combined with the body-read check under one lock.
        var text: policy.RuleText = undefined;
        const head_check = self.registry().serviceHeadCheck(self.port, method, path, overridden, &text);
        if (head_check.denied) |early| {
            var f = factOf(.{ .method = method, .path = path }, &text, early.version, early.rule);
            // The override is why when the call is not refused so without it.
            if (overridden.any()) {
                var plain_text: policy.RuleText = undefined;
                if (self.registry().serviceHeadCheck(self.port, method, path, .{}, &plain_text).denied == null) f.override = overridden;
            }
            if (early.rule.len > 0) self.noteDecided(&request, head, false);
            self.refuseByRules(f, early.rule, &text);
            return false;
        }
        if (request.fields.expect_continue and request.body.hasBody()) {
            try self.client.writeAll("HTTP/1.1 100 Continue\r\n\r\n", timeouts.idle_ms);
        }
        // The body, as it came, read whole up to the limits only when a rule that may match the
        // call names a field of it or holds it: what the rules read, and what a held call's yes
        // is given for. Any other body goes on as it comes, once the call is decided.
        defer self.dropBody();
        const whole = self.readBody(&request, head_len, if (head_check.reads_body) fields.read_max else 0) catch |err| switch (err) {
            error.Framing => {
                self.refuse(.{ .verdict = "refused", .why = "bad-body-framing", .method = method, .path = path }, "400 Bad Request", "Ravine did not forward this call: its body's framing could not be read.");
                return false;
            },
            error.Closed, error.TimedOut, error.Cut, error.OutOfMemory => return error.Closed,
        };

        var read_fields: ReadFields = undefined;
        const json: ?[]const u8 = if (!whole or request.fields.content_encoding != null) null else if (self.chunked) self.content.items else self.wire.items;
        const call: rules.ServiceFacts = .{ .method = method, .path = path, .fields = read_fields.of(self.registry(), self.port, if (request.fields.content_type) |t| t.of(head) else null, json), .overridden = overridden };

        const got = self.registry().serviceVerdict(self.port, call, &text);
        var f: Fact = factOf(call, &text, got.version, got.rule);
        // The override is why when the call is let through further without it.
        if (overridden.any() and !got.v.action.allows()) {
            var plain_call = call;
            plain_call.overridden = .{};
            var plain_text: policy.RuleText = undefined;
            if (self.registry().serviceVerdict(self.port, plain_call, &plain_text).v.action.rank() < got.v.action.rank()) f.override = overridden;
        }
        // A held call: its fingerprint, and the yes that let it go (null when a rule did).
        var held: ?hold.Fingerprint = null;
        var yes: ?hold.Yes = null;
        switch (got.v.action) {
            .deny => {
                if (got.rule.len > 0) self.noteDecided(&request, head, whole);
                self.refuseByRules(f, got.rule, &text);
                return false;
            },
            .hold => {
                if (!whole) {
                    f.verdict = "refused";
                    f.why = "too-large-to-hold";
                    self.refuse(f, "413 Content Too Large", "Ravine did not forward this call: a call held for your answer is read whole first, and this one is too large.");
                    return false;
                }
                var b = hold.Fingerprint.Begun.ofService(self.port, self.entry.grant, method, request.target.of(head));
                b.overridesOf(&request, head);
                self.shared.clearShown(&b.f, method, request.target.of(head)) catch |err| switch (err) {
                    error.OutOfMemory => return error.Closed,
                };
                self.shared.sayAsks(&b.f, &request, head) catch |err| switch (err) {
                    error.OutOfMemory => return error.Closed,
                };
                var fp = b.finish(hold.bodyHash(self.wire.items));
                fp.keepFields(call.fields);
                fp.heldBy(got.rule, null);
                const released = (try self.holdCall(&fp, call)) orelse return false;
                held = fp;
                yes = released;
                // Decided again now, and once the service is reached: a deny put in force while it
                // waited wins, and uses the yes up (`DenyAlwaysWins`).
                if (self.deniedNow(call, yes, false)) return false;
                f.by = if (yes) |_| "you" else "rule";
            },
            .allow => self.noteDecided(&request, head, whole),
        }

        // In flight from here until its reply ended: a newer policy whose rules no longer let it
        // go on, or that no longer holds its grant, cuts it, while it is dialed, sent or
        // answered (`policy.Registry.callOn`).
        if (!self.registry().callOn(&self.entry, &call, yes != null)) {
            // A policy that came into force since it was decided: decided again by it.
            if (self.deniedNow(call, yes, false)) return false;
            self.keepYes(yes, &held);
            return self.cutCall(method, path);
        }
        defer self.registry().callOff(&self.entry);
        if (builtin.is_test) if (self.shared.test_service_dial) |hook| hook.f(hook.ctx);
        // Its grant and rules checked once more just before the service is dialed.
        if (self.registry().gate(&self.entry) == null) {
            self.keepYes(yes, &held);
            return self.cutCall(method, path);
        }

        // The service, reached at the literal `127.0.0.1:<port>`.
        if (!self.reachService()) {
            // A yes that let nothing through is kept for the next exact copy (`YesNeverLost`).
            self.keepYes(yes, &held);
            if (self.entry.isCut()) return self.cutCall(method, path);
            f.verdict = "refused";
            f.why = if (self.reached) "service-closed" else "service-down";
            self.refuse(f, "502 Bad Gateway", "Ravine did not forward this call: the service on this Mac could not be reached.");
            return false;
        }
        if (held != null and self.deniedNow(call, yes, false)) return false;

        // In the record before any byte reaches the service, and before a yes is spent: the
        // call, then each edit of its head. A call that cannot be written down goes nowhere, and
        // its yes is kept for the next exact copy.
        f.verdict = "allow";
        if (!self.fact(f) or !self.recordEdits(&rewritten)) {
            self.keepYes(yes, &held);
            // The computer's record may hold the call as one that goes on: it says now that it did not.
            f.verdict = "refused";
            f.why = "not-recorded";
            self.refuse(f, "503 Service Unavailable", "Ravine did not forward this call: it could not be written in the record first.");
            return false;
        }
        if (yes) |y| {
            // Written spent before the call goes on (`YesSpentOnce`).
            const fresh = self.shared.holds.spend(y) catch {
                self.keepYes(yes, &held);
                f.verdict = "refused";
                f.why = "yes-not-written";
                self.refuse(f, "503 Service Unavailable", "Ravine did not forward this call: your answer could not be written down.");
                return false;
            };
            if (!fresh) {
                f.verdict = "refused";
                f.why = "yes-already-used";
                var t: [refusal.text_max]u8 = undefined;
                self.refuse(f, "403 Forbidden", refusal.text(.yes_used, &t));
                return false;
            }
            // Writing the yes spent waits on the disk: a deny put in force meanwhile wins.
            if (self.deniedNow(call, null, true)) return false;
        }
        // Its grant and rules checked once more just before it goes: a revoke or a narrowing
        // since cuts it here.
        if (self.registry().gate(&self.entry) == null) return self.cutCall(method, path);
        const passed = try self.passCall(rewritten.head, std.mem.eql(u8, method, "HEAD"));
        // Answered whole: what was read of it is let go before the buffer it lies in is reused.
        self.registry().callOff(&self.entry);
        // Nothing tells where the next call starts when the rest of the body was not read.
        if (!passed.whole) return false;
        self.startNext();
        return passed.keep and !request.fields.connection_close;
    }

    /// What the program sent past this call is the start of its next. One read brought it, with the
    /// call's head or with the last of its body, so `cbuf` has room for it.
    fn startNext(self: *Channel) void {
        std.debug.assert(self.left.items.len <= self.cbuf.len);
        @memcpy(self.cbuf[0..self.left.items.len], self.left.items);
        self.clen = self.left.items.len;
    }

    /// Records each edit made to the call's head. Returns whether they are all in the record.
    fn recordEdits(self: *Channel, sent: *const Rewritten) bool {
        if (sent.host_was) |was| {
            var was_buf: [400]u8 = undefined;
            if (!self.shared.record.put("\"kind\":\"header-set\",\"id\":{d},\"call\":{d},\"port\":{d},\"name\":\"host\",\"was\":\"{s}\"", .{ self.id, self.calls, self.port, self.shared.record.shown(&was_buf, was, 200) orelse return false })) return false;
        }
        if (sent.origins == 0) return true;
        return self.shared.record.put("\"kind\":\"header-removed\",\"id\":{d},\"call\":{d},\"port\":{d},\"name\":\"origin\",\"count\":{d}", .{ self.id, self.calls, self.port, sent.origins });
    }

    /// Says a call the rules let through or refused at once was decided by them, when a yes is kept
    /// that may be for this one. One whose body was not read whole is not told: its key is not known.
    fn noteDecided(self: *Channel, request: *const http1.Request, head: []const u8, read_whole: bool) void {
        const holds = &self.shared.holds;
        if ((request.body.hasBody() and !read_whole) or !holds.keepsLate()) return;
        var b = hold.Fingerprint.Begun.ofService(self.port, self.entry.grant, request.method.of(head), request.target.of(head));
        b.overridesOf(request, head);
        holds.decidedByRules(b.finish(hold.bodyHash(if (read_whole) self.wire.items else "")).key);
    }

    /// Gives back the yes that let a held call go when the call goes nowhere: kept for the next
    /// exact copy, or spent when the rules in force decide that copy (`YesNeverLost`).
    fn keepYes(self: *Channel, yes: ?hold.Yes, held: *const ?hold.Fingerprint) void {
        const y = yes orelse return;
        const fp = held.* orelse return;
        self.shared.holds.giveBack(y, &fp);
    }

    /// Why a newer policy cut this connection: its grant is gone, or its call's rules changed.
    fn cutWhy(self: *Channel) []const u8 {
        const now = self.registry().grantNow(self.port) orelse return "grant-revoked";
        return if (now == self.entry.grant) "rules-narrowed" else "grant-revoked";
    }

    /// Records a call a newer policy cut before it went on, and ends the connection.
    fn cutCall(self: *Channel, method: []const u8, path: []const u8) OneError {
        self.told(.{ .verdict = "cut", .why = self.cutWhy(), .method = method, .path = path });
        self.endUpstream();
        self.endClient();
        return error.Cut;
    }

    /// Refuses a call the rules deny, naming the rule, or saying no rule allows it.
    fn refuseByRules(self: *Channel, f_in: Fact, rule: []const u8, text: *const policy.RuleText) void {
        var f = f_in;
        f.verdict = "deny";
        f.why = if (rule.len > 0) "denied-by-rule" else "no-rule-allows";
        var where_buf: [64]u8 = undefined;
        const where = std.fmt.bufPrint(&where_buf, "the service on port {d}", .{self.port}) catch "the service";
        if (rule.len > 0) {
            var t: [refusal.text_max]u8 = undefined;
            self.refuse(f, "403 Forbidden", refusal.text(.{ .rule = .{ .id = rule, .host = where, .reason = text.reasonText(), .overridden = f.override.words(), .unread = if (f.unread) f.field else "" } }, &t));
        } else if (f.override.any()) {
            var t: [refusal.text_max]u8 = undefined;
            self.refuse(f, "403 Forbidden", refusal.text(.{ .overridden = .{ .host = where, .what = f.override.words() } }, &t));
        } else {
            var words: [200]u8 = undefined;
            self.refuse(f, "403 Forbidden", std.fmt.bufPrint(&words, "denied: no rule of this computer allows this call to {s}", .{where}) catch "denied");
        }
    }

    /// Decides a held call again by the rules in force. A call a yes let go goes on unless they
    /// deny it; one a rule let go, only while they allow it. Returns whether it was refused: its
    /// yes is then used up, the record says so and the program is told (`DenyAlwaysWins`).
    fn deniedNow(self: *Channel, call: rules.ServiceFacts, yes: ?hold.Yes, spent_already: bool) bool {
        var text: policy.RuleText = undefined;
        const got = self.registry().serviceVerdict(self.port, call, &text);
        const goes = switch (got.v.action) {
            .allow => true,
            .hold => yes != null or spent_already,
            .deny => false,
        };
        if (goes) return false;
        if (yes) |y| self.shared.holds.useUp(y);
        const f = factOf(call, &text, got.version, got.rule);
        if (!got.v.action.denies()) {
            var held = f;
            held.verdict = "refused";
            held.why = "held-again";
            self.refuse(held, "403 Forbidden", refusal.held_sentence);
        } else self.refuseByRules(f, got.rule, &text);
        return true;
    }

    /// Whether the program of a held call left, or a newer policy cut its connection.
    fn gone(self: *Channel) bool {
        if (self.entry.isCut()) return true;
        return relay.peerGone(self.client.fd, false);
    }

    /// Holds the call for your answer. Returns the yes that let it go (null when a rule did),
    /// or null once it was refused here.
    fn holdCall(self: *Channel, fp: *const hold.Fingerprint, call: rules.ServiceFacts) OneError!??hold.Yes {
        const shared = self.shared;
        var w: hold.Waiter = .{ .fp = fp.* };
        const outcome = shared.holds.admitAndWait(&w, .hold, net.monotonicMs() + self.registry().limits().hold_ms, self, gone, shared.hold_slice_ms) catch {
            self.refuse(.{ .verdict = "refused", .why = "hold-not-written", .method = call.method orelse "", .path = call.path orelse "" }, "503 Service Unavailable", "Ravine did not forward this call: it could not be held for your answer.");
            return null;
        };
        switch (outcome) {
            .go => |y| {
                shared.record.write("\"kind\":\"hold-ended\",\"id\":{d},\"call\":{d},\"port\":{d},\"how\":\"{s}\",\"fingerprint\":\"{x}\"", .{ self.id, self.calls, self.port, if (y) |_| "allowed-by-you" else "allowed-by-rule", fp.key });
                return y;
            },
            .refuse => |why| {
                shared.record.write("\"kind\":\"hold-ended\",\"id\":{d},\"call\":{d},\"port\":{d},\"how\":\"{t}\",\"fingerprint\":\"{x}\"", .{ self.id, self.calls, self.port, why, fp.key });
                const f: Fact = .{ .verdict = "refused", .why = @tagName(why), .method = call.method orelse "", .path = call.path orelse "" };
                var t: [refusal.text_max]u8 = undefined;
                switch (why) {
                    // Nobody listens, or a newer policy cut the connection.
                    .closed => {
                        if (self.entry.isCut()) return self.cutCall(call.method orelse "", call.path orelse "");
                        self.told(f);
                        return error.Closed;
                    },
                    .rule => {
                        var text: policy.RuleText = undefined;
                        const now = self.registry().serviceVerdict(self.port, call, &text);
                        self.refuseByRules(factOf(call, &text, now.version, now.rule), now.rule, &text);
                    },
                    .you => self.refuse(f, "403 Forbidden", "denied: the call was refused in Ravine"),
                    .other_copy => self.refuse(f, "403 Forbidden", refusal.text(.other_copy, &t)),
                    .full => self.refuse(f, "403 Forbidden", refusal.text(.too_many_held, &t)),
                    .limit, .stopped => self.refuse(f, "403 Forbidden", refusal.held_sentence),
                }
                return null;
            },
        }
    }

    /// Whether the service's side is open: still open and quiet since the call before, or reached
    /// now. Many servers close a connection that says nothing for a few seconds, which a program
    /// of this channel does not see: the service is then reached again, since nothing of this call
    /// was sent. What it said as it left answers no call, and goes nowhere.
    fn reachService(self: *Channel) bool {
        if (self.upstream.fd >= 0) {
            if (self.ulen == 0) switch (receive(&self.upstream, self.ubuf)) {
                .again => return true,
                .bytes, .end, .broken => {},
            };
            self.ulen = 0;
            self.endUpstream();
        }
        const again = self.reached;
        const fd = fd: {
            // A revoke, or a deny of the call, ends the dial at once.
            var wake = policy.Wake.start(self.registry(), &self.entry, upstream_slot) orelse return false;
            defer wake.end();
            break :fd net.connectLoopbackOr(self.port, self.shared.timeouts.connect_ms, self.cancel, wake.fd()) catch return false;
        };
        self.upstream = .{ .fd = fd, .cancel = self.cancel };
        if (!self.registry().attach(&self.entry, upstream_slot, fd)) {
            self.endUpstream();
            return false;
        }
        self.reached = true;
        if (again) self.shared.record.write("\"kind\":\"service-reconnected\",\"id\":{d},\"call\":{d},\"port\":{d}", .{ self.id, self.calls, self.port });
        return true;
    }

    /// The call's head with its Host pinned to `127.0.0.1:<port>` and every Origin removed, in
    /// `out`, every other byte as it came.
    fn rewrite(self: *Channel, head: []const u8, request: *const http1.Request) Rewritten {
        var n: usize = 0;
        const first_end = (std.mem.find(u8, head, "\r\n") orelse 0) + 2;
        @memcpy(self.out[0..first_end], head[0..first_end]);
        n = first_end;
        var pinned_buf: [24]u8 = undefined;
        const pinned = std.fmt.bufPrint(&pinned_buf, "127.0.0.1:{d}", .{self.port}) catch "";
        var host_was: ?[]const u8 = null;
        var origins: usize = 0;
        for (request.headers()) |h| {
            const name = h.name.of(head);
            const line_end = (std.mem.findPos(u8, head, h.value.end, "\r\n") orelse head.len - 2) + 2;
            if (http1.eqlIgnoreCase(name, "origin")) {
                origins += 1;
                continue;
            }
            if (http1.eqlIgnoreCase(name, "host")) {
                const value = h.value.of(head);
                if (!std.mem.eql(u8, value, pinned)) host_was = value;
                const line = std.fmt.bufPrint(self.out[n..], "Host: {s}\r\n", .{pinned}) catch "";
                n += line.len;
                continue;
            }
            const line = head[h.name.start..line_end];
            @memcpy(self.out[n..][0..line.len], line);
            n += line.len;
        }
        @memcpy(self.out[n..][0..2], "\r\n");
        n += 2;
        return .{ .head = self.out[0..n], .host_was = host_was, .origins = origins };
    }

    const BodyError = OneError || error{ Framing, OutOfMemory };

    /// Reads the call's body as it came into `wire`: what came with its head, then more while
    /// `wire` holds less than `limit` and the computer's calls hold less than
    /// `service_bodies.max` of their bodies. Returns whether it was read whole; what is past it
    /// is read as it is forwarded (`passCall`).
    fn readBody(self: *Channel, request: *const http1.Request, head_len: usize, limit: usize) BodyError!bool {
        self.wire.clearRetainingCapacity();
        self.content.clearRetainingCapacity();
        self.left.clearRetainingCapacity();
        self.unfed = &.{};
        self.body = .init(request.body);
        self.chunked = request.body.isChunked();
        // A chunked body is kept twice: as it came, and its content.
        const copies: usize = if (self.chunked) 2 else 1;
        const initial = self.cbuf[head_len..self.clen];
        if (self.body.done()) {
            try self.feed(initial);
            return true;
        }
        const of_body = self.bodyPart(initial.len);
        if (of_body > limit or !self.share.add(of_body * copies)) {
            self.unfed = initial;
            return false;
        }
        try self.takeBody(initial, of_body * copies);
        while (!self.body.done()) {
            // Never past what may be kept: a read is counted before it is made.
            const room = self.shared.service_bodies.max -| self.shared.service_bodies.held.load(.monotonic);
            const most = self.bodyPart(@min(self.bbuf.len, limit -| self.wire.items.len, room / copies));
            if (most == 0 or !self.share.add(most * copies)) return false;
            const n = self.client.read(self.bbuf[0..most], self.shared.timeouts.idle_ms) catch |err| {
                self.share.give(most * copies);
                return err;
            };
            if (n == 0) {
                self.share.give(most * copies);
                return error.Closed;
            }
            try self.takeBody(self.bbuf[0..n], most * copies);
        }
        return true;
    }

    /// How many of the program's next `n` bytes can be of the call's body: all of them when only
    /// reading a chunked one tells where it ends.
    fn bodyPart(self: *const Channel, n: usize) usize {
        return if (self.chunked) n else @intCast(@min(self.body.remaining, n));
    }

    /// Takes `in` into `wire` and `content`, `counted` bytes reserved for it, and gives back what
    /// it did not take.
    fn takeBody(self: *Channel, in: []const u8, counted: usize) BodyError!void {
        const before = self.wire.items.len + self.content.items.len;
        try self.feed(in);
        self.share.give(counted -| (self.wire.items.len + self.content.items.len - before));
    }

    /// Lets go of the call's body once the call ended: what it counted against the computer's
    /// bound, and the memory of a body larger than a read.
    fn dropBody(self: *Channel) void {
        self.unfed = &.{};
        self.share.drop();
        const a = self.gpa();
        for ([_]*std.ArrayList(u8){ &self.wire, &self.content }) |list| {
            if (list.capacity > read_max) list.clearAndFree(a) else list.clearRetainingCapacity();
        }
    }

    /// What a call that went on came to: whether the service may be sent another on its connection,
    /// and whether all of the body went to it.
    const Passed = struct { keep: bool, whole: bool };

    /// The service's reply on its way to the program.
    const Reply = struct {
        /// The bytes at the start of `ubuf` checked and not yet taken by the program, and how many
        /// of `ubuf` they and those taken before them are.
        out: []const u8 = &.{},
        used: usize = 0,
        /// Its status, once its head came, an interim reply apart.
        status: ?u16 = null,
        kind: http1.BodyKind = undefined,
        body: http1.Body = undefined,
        bytes: u64 = 0,
        /// Whether the service ends the connection with this reply.
        closes: bool = false,
        /// Whether all of it went to the program.
        done: bool = false,
    };

    /// How long a wait for the service goes before the program's side is looked at.
    const look_ms = 50;

    /// Sends the call, `head` then its body, and passes on the service's reply, each as it comes
    /// and neither waiting on the other: a service may answer before the body ended, and read on
    /// or not. The body stops only once the service's side refuses bytes, or once it can never be
    /// whole, its program gone. A whole reply that says it closes says only that no further call is
    /// taken: a service asked to close says so at once and may still read this body to its end,
    /// slowly. Every wait is bounded by the idle limit.
    ///
    /// A program that sent its whole body and left does not end the call: it has nothing left to
    /// withdraw, and the service may still take what it sent. The cost: a service that neither
    /// reads nor closes holds such a call, and its two connections, for the idle limit.
    fn passCall(self: *Channel, head: []const u8, is_head: bool) OneError!Passed {
        const timeouts = self.shared.timeouts;
        var sending = head;
        // What of the body follows the head: what was read whole, what came with it past that,
        // then what the program sends from now on, or left in its socket as it went.
        var next: enum { kept, unfed, rest } = .kept;
        var last: std.ArrayList(u8) = .empty;
        defer last.deinit(self.gpa());
        var last_waits = false;
        var all_sent = false;
        var stopped = false;
        var reply: Reply = .{};
        // How long the reply's head may take, from the moment the body ended.
        var head_deadline: ?i64 = null;
        var idle_deadline = net.deadlineIn(timeouts.idle_ms);
        // Whether the service ended its writing: it closed, or only that.
        var ended = false;
        while (true) {
            while (sending.len == 0 and !all_sent and !stopped) switch (next) {
                .kept => {
                    sending = self.wire.items;
                    next = .unfed;
                },
                .unfed => {
                    const unfed = self.unfed;
                    self.unfed = &.{};
                    sending = try self.bodyOf(unfed);
                    next = .rest;
                },
                .rest => if (last_waits) {
                    sending = last.items;
                    last_waits = false;
                } else if (self.body.done()) {
                    all_sent = true;
                } else break,
            };
            if (reply.done and (all_sent or stopped)) return .{ .keep = !reply.closes, .whole = all_sent };

            const reads_body = sending.len == 0 and !all_sent and !stopped;
            const writes_body = sending.len > 0 and !stopped;
            const deadline = if ((all_sent or stopped) and reply.status == null and reply.out.len == 0) d: {
                const by = head_deadline orelse net.deadlineIn(timeouts.response_header_ms);
                head_deadline = by;
                break :d by;
            } else idle_deadline;
            // While bytes wait for the service nothing is read of the program, which may be gone.
            const looks = writes_body and !self.body.done();
            const until = if (looks) @min(deadline, net.deadlineIn(look_ms)) else deadline;
            const ready = self.waitBoth(.{ .read = reads_body, .write = reply.out.len > 0 }, .{ .read = reply.out.len == 0 and !ended, .write = writes_body }, until) catch |err| switch (err) {
                error.TimedOut => {
                    if (!looks or net.monotonicMs() >= deadline) return self.tooLate(&reply, all_sent or stopped);
                    if (relay.peerGone(self.client.fd, true)) {
                        try self.takeLast(&last);
                        last_waits = last.items.len > 0;
                    }
                    continue;
                },
                error.Closed => return error.Closed,
            };

            // The reply first: what the service said is read even when it reads no more.
            if (ready.service.read) {
                idle_deadline = net.deadlineIn(timeouts.idle_ms);
                var clean = true;
                read: switch (receive(&self.upstream, self.ubuf[self.ulen..])) {
                    .bytes => |n| {
                        self.ulen += n;
                        try self.readReply(&reply, is_head);
                    },
                    .again => {},
                    .broken => {
                        clean = false;
                        continue :read .end;
                    },
                    .end => {
                        // Its side shut down by a newer policy's cut, not closed by the service.
                        if (self.entry.isCut()) return error.Closed;
                        if (reply.status == null) {
                            self.told(.{ .verdict = "refused", .why = "service-closed-before-reply" });
                            self.answer("502 Bad Gateway", "Ravine forwarded this call, and the service on this Mac closed before it replied.");
                            return .{ .keep = false, .whole = false };
                        }
                        if (!reply.done) {
                            if (!reply.kind.isUntilClose() or !clean) return self.cut("reply-cut-short");
                            self.endReply(&reply);
                        }
                        reply.closes = true;
                        ended = true;
                        // A reply that ends with the connection ends for the program here too, while
                        // the rest of the body may still go.
                        if (reply.kind.isUntilClose()) _ = c.shutdown(self.client.fd, c.SHUT.WR);
                    },
                }
            }
            if (ready.service.write and writes_body) {
                if (send(&self.upstream, sending)) |n| {
                    sending = sending[n..];
                    if (n > 0) idle_deadline = net.deadlineIn(timeouts.idle_ms);
                } else {
                    // It takes no more. What it said before it closed is still there to read.
                    stopped = true;
                    sending = &.{};
                }
            }
            if (ready.program.write and reply.out.len > 0) {
                idle_deadline = net.deadlineIn(timeouts.idle_ms);
                const n = send(&self.client, reply.out) orelse gone: {
                    // The program is gone. What it sent whole still goes: only its reply is lost.
                    if (all_sent or !self.body.done()) return error.Closed;
                    reply.done = true;
                    reply.closes = true;
                    ended = true;
                    break :gone reply.out.len;
                };
                reply.out = reply.out[n..];
                if (reply.out.len == 0 and !ended) {
                    std.mem.copyForwards(u8, self.ubuf[0 .. self.ulen - reply.used], self.ubuf[reply.used..self.ulen]);
                    self.ulen -= reply.used;
                    reply.used = 0;
                    try self.readReply(&reply, is_head);
                }
            }
            if (ready.program.read and reads_body) {
                idle_deadline = net.deadlineIn(timeouts.idle_ms);
                switch (receive(&self.client, self.bbuf)) {
                    .bytes => |n| sending = try self.bodyOf(self.bbuf[0..n]),
                    .again => {},
                    .end, .broken => return error.Closed,
                }
            }
        }
    }

    /// Ends a call past its limit, `sent` when the service has all it takes of it. The program is
    /// told when nothing of a reply came: past that, only the cut tells it.
    fn tooLate(self: *Channel, reply: *const Reply, sent: bool) OneError {
        if (reply.status != null or reply.out.len > 0 or !sent) return self.cut("nothing-moved-in-time");
        var words: [160]u8 = undefined;
        const seconds = @divTrunc(self.shared.timeouts.response_header_ms, 1000);
        self.answer("504 Gateway Timeout", std.fmt.bufPrint(&words, "Ravine forwarded this call, and the service on this Mac did not begin to reply within {d} seconds.", .{seconds}) catch "the service did not reply in time");
        return self.cut("no-reply-in-time");
    }

    /// Takes the last of the call's body, once its program ended its side: what came with the head
    /// and was not looked at yet, then what is left in the socket. Ends the call when that is not
    /// the whole of it: it never can be. No read is made past the body's end: a socket may hold
    /// more than the next call is read with (`startNext`).
    fn takeLast(self: *Channel, last: *std.ArrayList(u8)) OneError!void {
        const unfed = self.unfed;
        self.unfed = &.{};
        last.appendSlice(self.gpa(), try self.bodyOf(unfed)) catch return error.Closed;
        // Not `bbuf`, whose bytes are still on their way to the service.
        var buf: [16 * 1024]u8 = undefined;
        while (!self.body.done()) switch (receive(&self.client, &buf)) {
            .bytes => |n| last.appendSlice(self.gpa(), try self.bodyOf(buf[0..n])) catch return error.Closed,
            .again, .end, .broken => break,
        };
        if (!self.body.done()) return error.Closed;
    }

    /// Reads strictly what came of the service's reply into what may go to the program: an interim
    /// reply or a head whole, then its body by the framing it declares.
    fn readReply(self: *Channel, reply: *Reply, is_head: bool) OneError!void {
        const came = self.ubuf[0..self.ulen];
        if (reply.status == null) {
            const head_len = (http1.headEnd(came) catch return self.cut("reply-head-too-large")) orelse return;
            var response: http1.Response = undefined;
            response.parse(came[0..head_len]) catch |err| return self.cut(http1.refusalName(err));
            // A switch of protocol is never carried here.
            if (response.status == 101) return self.cut("upgrade-not-on-service-channel");
            // An interim reply, such as 100 Continue: the reply is still to come.
            if (response.status >= 200) {
                reply.status = response.status;
                reply.kind = response.body(is_head);
                reply.body = .init(reply.kind);
                reply.closes = reply.kind.isUntilClose() or response.fields.connection_close;
            }
            reply.out = came[0..head_len];
            reply.used = head_len;
            return;
        }
        var i: usize = 0;
        while (i < came.len and !reply.body.done()) {
            const seg = reply.body.next(came[i..]) catch return self.cut("bad-reply-framing");
            i += seg.len;
        }
        reply.bytes += i;
        reply.out = came[0..i];
        reply.used = i;
        if (i > 0 or !reply.body.done()) return;
        // Bytes past the reply's end answer no call: the service does not speak HTTP/1.1 as it
        // was asked.
        if (came.len > 0) return self.cut("bytes-past-reply");
        if (!reply.done) self.endReply(reply);
    }

    /// The whole reply went to the program.
    fn endReply(self: *Channel, reply: *Reply) void {
        reply.done = true;
        self.shared.record.write("\"kind\":\"reply\",\"id\":{d},\"call\":{d},\"port\":{d},\"status\":{d},\"bytes\":{d}", .{ self.id, self.calls, self.port, reply.status orelse 0, reply.bytes });
    }

    /// The bytes of the call's body at the start of `in`, those past its end kept for the next
    /// call.
    fn bodyOf(self: *Channel, in: []const u8) OneError![]const u8 {
        var i: usize = 0;
        while (i < in.len and !self.body.done()) {
            const seg = self.body.next(in[i..]) catch return self.cut("bad-body-framing");
            i += seg.len;
        }
        if (i < in.len) self.left.appendSlice(self.gpa(), in[i..]) catch return error.Closed;
        return in[0..i];
    }

    const Wants = struct { read: bool = false, write: bool = false };

    /// Waits until the program's side or the service's is ready for something wanted of it, or
    /// ended. A side nothing is wanted of is not looked at.
    fn waitBoth(self: *Channel, program: Wants, service: Wants, deadline: i64) net.Error!struct { program: Wants, service: Wants } {
        const wants = [2]Wants{ program, service };
        var fds = [3]c.pollfd{
            .{ .fd = self.client.fd, .events = 0, .revents = 0 },
            .{ .fd = self.upstream.fd, .events = 0, .revents = 0 },
            .{ .fd = self.cancel, .events = c.POLL.IN, .revents = 0 },
        };
        for (fds[0..2], wants) |*p, w| {
            if (w.read) p.events |= c.POLL.IN;
            if (w.write) p.events |= c.POLL.OUT;
            if (p.events == 0) p.fd = -1;
        }
        while (true) {
            const rc = c.poll(&fds, fds.len, try net.leftMs(deadline));
            if (rc == 0) return error.TimedOut;
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.Closed,
            };
            if (fds[2].revents != 0) return error.Closed;
            var got: [2]Wants = undefined;
            for (fds[0..2], wants, &got) |p, w, *g| {
                const over = p.revents & (c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL) != 0;
                g.* = .{ .read = w.read and (over or p.revents & c.POLL.IN != 0), .write = w.write and (over or p.revents & c.POLL.OUT != 0) };
            }
            return .{ .program = got[0], .service = got[1] };
        }
    }

    const Received = union(enum) { bytes: usize, again, end, broken };

    /// Reads what is there of `s`, whose socket never waits (`net.accept`, `net.connectLoopback`).
    fn receive(s: *net.Stream, buf: []u8) Received {
        while (true) {
            const n = c.recv(s.fd, buf.ptr, buf.len, 0);
            if (n == 0) return .end;
            if (n > 0) {
                s.read_total += @intCast(n);
                return .{ .bytes = @intCast(n) };
            }
            switch (c.errno(n)) {
                .INTR => {},
                .AGAIN => return .again,
                else => return .broken,
            }
        }
    }

    /// Writes what `s` takes of `bytes` now, its socket one that never waits. Null once it takes
    /// none any more.
    fn send(s: *net.Stream, bytes: []const u8) ?usize {
        const flags: u32 = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
        while (true) {
            const n = c.send(s.fd, bytes.ptr, bytes.len, flags);
            if (n >= 0) {
                s.written_total += @intCast(n);
                return @intCast(n);
            }
            switch (c.errno(n)) {
                .INTR => {},
                .AGAIN => return 0,
                else => return null,
            }
        }
    }

    /// Takes the next bytes of the program: each of the body's goes to `wire` (and its content to
    /// `content`); those past its end to `left`.
    fn feed(self: *Channel, in: []const u8) BodyError!void {
        const a = self.gpa();
        var i: usize = 0;
        while (i < in.len and !self.body.done()) {
            const seg = self.body.next(in[i..]) catch return error.Framing;
            const piece = in[i..][0..seg.len];
            try self.wire.appendSlice(a, piece);
            if (self.chunked and seg.kind.isContent()) try self.content.appendSlice(a, piece);
            i += seg.len;
        }
        if (i < in.len) try self.left.appendSlice(a, in[i..]);
    }
};

/// What a call's body gives for each key the service's rules name, with the memory it lies in.
const ReadFields = struct {
    key_store: [rules.rules_max][rules.field_max]u8,
    values: fields.Bufs,
    facts: [rules.rules_max]rules.FieldFact,

    /// Reads the fields the rules in force on `port` name from the body `json`, whose head says it
    /// is `content_type`. None for a null `json`, a body not read whole or not as it is: the rules
    /// take each of them as unclear (`rules.ServiceFacts.fieldOf`).
    fn of(r: *ReadFields, registry: *policy.Registry, port: u16, content_type: ?[]const u8, json: ?[]const u8) []const rules.FieldFact {
        const body = json orelse return &.{};
        var lens: [rules.rules_max]usize = undefined;
        const n = registry.serviceKeys(port, &r.key_store, &lens);
        var keys: [rules.rules_max][]const u8 = undefined;
        for (keys[0..n], r.key_store[0..n], lens[0..n]) |*k, *stored, len| k.* = stored[0..len];
        const facts = r.facts[0..n];
        fields.readAs(content_type, body, keys[0..n], facts, &r.values);
        return facts;
    }
};

/// What the record says of a call decided by `text`'s rule: its method, path, and the field
/// the rule matched, with what the body gave for it.
fn factOf(call: rules.ServiceFacts, text: *const policy.RuleText, version: u64, rule: []const u8) Fact {
    var f: Fact = .{ .verdict = "", .method = call.method orelse "", .path = call.path orelse "", .rule = rule, .version = version };
    if (text.field_len > 0) {
        f.field = text.fieldKey();
        f.value = switch (call.fieldOf(f.field)) {
            .one => |v| v,
            .unclear => null,
        };
        // A body not read gives no field at all.
        f.unread = f.value == null and call.fields.len > 0;
    }
    return f;
}

/// Why the call's head is refused whatever the rules say, or null.
fn structural(head: []const u8, request: *const http1.Request) ?[]const u8 {
    if (std.mem.eql(u8, request.method.of(head), "CONNECT")) return "connect-not-on-service-channel";
    if (request.fields.upgrade_websocket) return "websocket-not-on-service-channel";
    for (request.headers()) |h| {
        const name = h.name.of(head);
        if (http1.eqlIgnoreCase(name, "upgrade")) return "upgrade-not-on-service-channel";
        if (http1.eqlIgnoreCase(name, "http2-settings")) return "http2-not-on-service-channel";
        if (http1.eqlIgnoreCase(name, "expect") and !http1.eqlIgnoreCase(h.value.of(head), "100-continue")) return "expect-not-100-continue";
    }
    return pathRefusal(request.path.of(head));
}

/// Why a call's path is refused, or null: one a service could read as another path, with a `.`
/// or `..` segment, escaped or not, a back slash written or escaped, a `;`, an empty segment, an
/// escape that is not two hex digits, or a byte that is not visible ASCII. `%2F` is kept as sent.
pub fn pathRefusal(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return "path-not-absolute";
    for (path, 0..) |ch, i| {
        switch (ch) {
            '\\' => return "backslash-in-path",
            ';' => return "parameter-in-path",
            '%' => {
                if (path.len - i < 3 or !std.ascii.isHex(path[i + 1]) or !std.ascii.isHex(path[i + 2])) return "bad-escape-in-path";
                if (std.ascii.eqlIgnoreCase(path[i + 1 .. i + 3], "5c")) return "backslash-in-path";
            },
            0x21...0x24, 0x26...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
            else => return "byte-in-path",
        }
    }
    if (std.mem.find(u8, path, "//") != null) return "empty-segment-in-path";
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| if (rules.dotSegment(seg)) return "dot-segment-in-path";
    return null;
}

// Tests: real calls through the `services` socket, the boundary and a fake service on this Mac's
// loopback.

const testing = std.testing;

/// What happened, in order, across the record and the fake service: `fact:<verdict>` for each
/// call's fact the record took, `got` for each call the service received.
const Events = struct {
    mutex: c.pthread_mutex_t = .{},
    items: [64][16]u8 = undefined,
    lens: [64]usize = @splat(0),
    n: usize = 0,

    fn add(e: *Events, what: []const u8) void {
        _ = c.pthread_mutex_lock(&e.mutex);
        defer _ = c.pthread_mutex_unlock(&e.mutex);
        if (e.n == e.items.len) return;
        const k = @min(what.len, 16);
        @memcpy(e.items[e.n][0..k], what[0..k]);
        e.lens[e.n] = k;
        e.n += 1;
    }

    fn first(e: *Events, what: []const u8) ?usize {
        _ = c.pthread_mutex_lock(&e.mutex);
        defer _ = c.pthread_mutex_unlock(&e.mutex);
        for (0..e.n) |i| if (std.mem.eql(u8, e.items[i][0..e.lens[i]], what)) return i;
        return null;
    }

    fn line(ctx: *anyopaque, text: []const u8) void {
        const e: *Events = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, text, "\"kind\":\"service-call\"") == null) return;
        const at = std.mem.find(u8, text, "\"verdict\":\"") orelse return;
        const rest = text[at + 11 ..];
        const end = std.mem.findScalar(u8, rest, '"') orelse return;
        var buf: [16]u8 = undefined;
        e.add(std.fmt.bufPrint(&buf, "fact:{s}", .{rest[0..@min(end, 10)]}) catch return);
    }
};

/// A service on this Mac's loopback: it answers each call `{"ok":true}`, keeps every byte it
/// received, and counts the connections it took and the calls it got. While `stall` is set it
/// answers nothing, until the boundary's side ends.
const FakeService = struct {
    fd: net.Fd = -1,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    stall: std.atomic.Value(bool) = .init(false),
    /// How it answers a call whose body has not all come.
    early: Early = .no,
    connects: std.atomic.Value(u32) = .init(0),
    calls: std.atomic.Value(u32) = .init(0),
    /// How long it waits before it answers, when it answers first.
    thinks_ms: i32 = 0,
    /// How long it waits before it reads on, when it answers first.
    pause_ms: i32 = 0,
    /// How much of its last call's body it read, when it answers first.
    taken: std.atomic.Value(usize) = .init(0),
    mutex: c.pthread_mutex_t = .{},
    got: [64 * 1024]u8 = undefined,
    got_len: usize = 0,
    events: ?*Events = null,
    thread: ?std.Thread = null,
    /// Its write end is closed when the service stops: accept and connection waits end at once.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },
    /// One thread per connection taken, joined on `stop`.
    conns: [16]std.Thread = undefined,
    conns_n: usize = 0,

    const Early = enum {
        /// Once it read the whole body.
        no,
        /// At once: `103`, then `413`. It then reads the body, and the next call.
        refuses,
        /// `413` that closes, once its buffer took all it takes, reading nothing of the body.
        refuses_and_closes,
        /// At once: `200`, then each piece of the body as it comes, its end once the body ended.
        echoes,
        /// At once: a whole `200` of two bytes that closes, as Node's own server writes it to a
        /// program that asked for `Connection: close`. It then reads the whole body, and closes.
        answers_first,
        /// The same, with a reply of no bytes.
        answers_first_empty,
        /// The same, with a reply that ends as it ends its writing.
        ends_its_writing,
        /// It reads a part of the body and closes, with no reply.
        hangs_up,
    };

    /// Listens on `port`, or on a free one when it is 0.
    fn start(f: *FakeService) !void {
        if (!net.pipeCloexec(&f.cancel_pipe)) return error.NoPipe;
        errdefer f.stop();
        f.fd = try net.listenTcp(net.Address.loopback(f.port));
        // A buffer of a size of its own never grows: once full, it stays full.
        const size: c_int = 32 * 1024;
        switch (f.early) {
            .refuses_and_closes => if (c.setsockopt(f.fd, c.SOL.SOCKET, c.SO.RCVBUF, &size, @sizeOf(c_int)) != 0) return error.NoBuffer,
            .no, .refuses, .echoes, .answers_first, .answers_first_empty, .ends_its_writing, .hangs_up => {},
        }
        f.port = net.boundPort(f.fd);
        f.thread = try std.Thread.spawn(.{}, loop, .{f});
    }

    /// Ends its threads and closes what it opened, however far `start` went.
    fn stop(f: *FakeService) void {
        f.stopping.store(true, .release);
        closeOpen(&f.cancel_pipe[1]);
        if (f.thread) |t| t.join();
        f.thread = null;
        for (f.conns[0..f.conns_n]) |t| t.join();
        f.conns_n = 0;
        closeOpen(&f.cancel_pipe[0]);
        closeOpen(&f.fd);
    }

    fn closeOpen(fd: *net.Fd) void {
        if (fd.* >= 0) net.close(fd.*);
        fd.* = -1;
    }

    /// Everything received so far.
    fn received(f: *FakeService) []const u8 {
        _ = c.pthread_mutex_lock(&f.mutex);
        defer _ = c.pthread_mutex_unlock(&f.mutex);
        return f.got[0..f.got_len];
    }

    fn loop(f: *FakeService) void {
        while (!f.stopping.load(.acquire)) {
            net.waitOr(f.fd, true, 50, f.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(f.fd) orelse continue;
            _ = f.connects.fetchAdd(1, .acq_rel);
            if (f.conns_n == f.conns.len) {
                net.close(fd);
                continue;
            }
            f.conns[f.conns_n] = std.Thread.spawn(.{}, serveOne, .{ f, fd }) catch {
                net.close(fd);
                continue;
            };
            f.conns_n += 1;
        }
    }

    fn serveOne(f: *FakeService, fd: net.Fd) void {
        var s: net.Stream = .{ .fd = fd, .cancel = f.cancel_pipe[0] };
        f.serveConn(&s);
        s.end(false);
    }

    /// Waits `ms`, or less when the service stops.
    fn pause(f: *FakeService, ms: i32) void {
        net.waitOr(f.cancel_pipe[0], true, ms, -1) catch |err| switch (err) {
            error.TimedOut, error.Closed => {},
        };
    }

    /// Reads what comes, until the service stops: null once the connection or the service ends.
    fn read(f: *FakeService, s: *net.Stream, buf: []u8) ?usize {
        while (!f.stopping.load(.acquire)) {
            const n = s.read(buf, 50) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return null,
            };
            return if (n == 0) null else n;
        }
        return null;
    }

    fn serveConn(f: *FakeService, s: *net.Stream) void {
        var buf: [16 * 1024]u8 = undefined;
        var have: usize = 0;
        while (!f.stopping.load(.acquire)) {
            const head_end = while (true) {
                if (std.mem.find(u8, buf[0..have], "\r\n\r\n")) |e| break e + 4;
                have += f.read(s, buf[have..]) orelse return;
            };
            const len = lengthOf(buf[0..head_end]) orelse return;
            switch (f.early) {
                .no => {},
                .refuses => {
                    s.writeAll("HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 413 Content Too Large\r\nContent-Length: 3\r\n\r\nbig", 3000) catch return;
                    var left = len - (have - head_end);
                    while (left > 0) left -= f.read(s, buf[0..@min(buf.len, left)]) orelse return;
                    have = 0;
                    _ = f.calls.fetchAdd(1, .acq_rel);
                    continue;
                },
                .refuses_and_closes => {
                    // What waits in its buffer no longer grows: whoever sends the rest waits.
                    var peeked: [64 * 1024]u8 = undefined;
                    var was: isize = 0;
                    while (!f.stopping.load(.acquire)) {
                        const there = c.recv(s.fd, &peeked, peeked.len, c.MSG.PEEK);
                        if (there > 0 and there == was) break;
                        was = there;
                        f.pause(100);
                    }
                    s.writeAll("HTTP/1.1 413 Content Too Large\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbig", 3000) catch return;
                    // Nothing more is read: what is sent meanwhile fills its buffer. Held open until
                    // the other side ends, so that no reset takes the reply back.
                    while (!f.stopping.load(.acquire) and !relay.peerGone(s.fd, true)) f.pause(2);
                    return;
                },
                .echoes => {
                    s.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", 3000) catch return;
                    var piece = buf[head_end..have];
                    var left = len;
                    while (true) {
                        if (piece.len > 0) {
                            var size: [20]u8 = undefined;
                            s.writeAll(std.fmt.bufPrint(&size, "{x}\r\n", .{piece.len}) catch return, 3000) catch return;
                            s.writeAll(piece, 3000) catch return;
                            s.writeAll("\r\n", 3000) catch return;
                        }
                        left -= piece.len;
                        if (left == 0) break;
                        piece = buf[0 .. f.read(s, buf[0..@min(buf.len, left)]) orelse return];
                    }
                    s.writeAll("0\r\n\r\n", 3000) catch return;
                    have = 0;
                    _ = f.calls.fetchAdd(1, .acq_rel);
                    continue;
                },
                .answers_first, .answers_first_empty, .ends_its_writing => {
                    if (f.thinks_ms > 0) f.pause(f.thinks_ms);
                    s.writeAll(switch (f.early) {
                        .answers_first => "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
                        .answers_first_empty => "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        .ends_its_writing => "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nok",
                        .no, .refuses, .refuses_and_closes, .echoes, .hangs_up => return,
                    }, 3000) catch return;
                    switch (f.early) {
                        .ends_its_writing => _ = c.shutdown(s.fd, c.SHUT.WR),
                        .no, .refuses, .refuses_and_closes, .echoes, .answers_first, .answers_first_empty, .hangs_up => {},
                    }
                    if (f.pause_ms > 0) f.pause(f.pause_ms);
                    var taken = have - head_end;
                    f.taken.store(taken, .release);
                    while (taken < len) {
                        taken += f.read(s, buf[0..@min(buf.len, len - taken)]) orelse return;
                        f.taken.store(taken, .release);
                    }
                    _ = f.calls.fetchAdd(1, .acq_rel);
                    return;
                },
                .hangs_up => {
                    _ = f.calls.fetchAdd(1, .acq_rel);
                    return;
                },
            }
            while (have < head_end + len) {
                have += f.read(s, buf[have..]) orelse return;
            }
            {
                _ = c.pthread_mutex_lock(&f.mutex);
                defer _ = c.pthread_mutex_unlock(&f.mutex);
                const k = @min(head_end + len, f.got.len - f.got_len);
                @memcpy(f.got[f.got_len..][0..k], buf[0..k]);
                f.got_len += k;
            }
            if (f.events) |e| e.add("got");
            _ = f.calls.fetchAdd(1, .acq_rel);
            std.mem.copyForwards(u8, buf[0 .. have - head_end - len], buf[head_end + len .. have]);
            have -= head_end + len;
            // Stalled: no answer, until the other side is gone.
            while (f.stall.load(.acquire) and !f.stopping.load(.acquire)) {
                if (relay.peerGone(s.fd, true)) return;
                var pfd = [1]c.pollfd{.{ .fd = f.cancel_pipe[0], .events = c.POLL.IN, .revents = 0 }};
                if (c.poll(&pfd, 1, 2) > 0) return;
            }
            s.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}", 3000) catch return;
        }
    }

    /// The call's `Content-Length`, 0 with none; null when it is not a number.
    fn lengthOf(head: []const u8) ?usize {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |l| {
            const prefix = "content-length:";
            if (l.len > prefix.len and std.ascii.startsWithIgnoreCase(l, prefix)) {
                return std.fmt.parseInt(usize, std.mem.trim(u8, l[prefix.len..], " "), 10) catch null;
            }
        }
        return 0;
    }
};

/// A computer's policy granting `port` under grant id `grant` (no grant when 0), with `rules`.
fn policyText(buf: []u8, epoch: u64, mode: []const u8, port: u16, grant: u64, rules_json: []const u8) ![]const u8 {
    var services_buf: [128]u8 = undefined;
    const services = if (grant == 0) "" else try std.fmt.bufPrint(&services_buf, "{{\"port\":{d},\"name\":\"ollama\",\"grant\":{d}}}", .{ port, grant });
    return std.fmt.bufPrint(buf, "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"{s}\",\"roots\":\"r\",\"hold_limit_ms\":5000,\"services\":[{s}],\"rules\":[{s}]}}", .{ epoch, mode, services, rules_json });
}

/// The rules the Local Model preset ships, on `PORT`: tags read, chats with a local model, no
/// pull or delete, and no model that runs in the cloud.
const local_rules =
    \\{"id":"tags","action":"allow","host":"","service":PORT,"method":"GET","path_prefix":"/api/tags"},
    \\{"id":"chat","action":"allow","host":"","service":PORT,"method":"POST","path_prefix":"/api/chat","field":{"key":"model","op":"prefix","values":["llama3:"]}},
    \\{"id":"show","action":"hold","host":"","service":PORT,"method":"POST","path_prefix":"/api/show"},
    \\{"id":"pull","action":"deny","host":"","service":PORT,"path_prefix":"/api/pull","reason":"no model is pulled from inside"},
    \\{"id":"delete","action":"deny","host":"","service":PORT,"path_prefix":"/api/delete"},
    \\{"id":"cloud","action":"deny","host":"","service":PORT,"method":"POST","field":{"key":"model","op":"suffix","values":["-cloud",":cloud"]}}
;

/// The channel of one test computer: its boundary, its `services` socket, and a fake service.
const Bench = struct {
    h: *relay.Harness,
    l: relay.HandoffListener = undefined,
    path_buf: [128]u8 = undefined,
    path: []const u8 = "",

    fn open(b: *Bench, cfg_text: []const u8) !void {
        b.h = try relay.Harness.create(cfg_text, null);
        errdefer b.h.destroy();
        b.path = try relay.testSocketPath(&b.path_buf, "services");
        try listen(&b.l, b.h.shared, b.path);
    }

    /// `open` for a computer in `mode` granted `service` under grant 1, with `rules_json`, whose
    /// every `PORT` is the service's.
    fn openFor(b: *Bench, service: *const FakeService, mode: []const u8, rules_json: []const u8) !void {
        var rules_buf: [2048]u8 = undefined;
        var cfg_buf: [4096]u8 = undefined;
        try b.open(try policyText(&cfg_buf, 1, mode, service.port, 1, try withPort(&rules_buf, rules_json, service.port)));
    }

    fn close(b: *Bench) void {
        b.l.stop();
        b.h.destroy();
    }

    /// A connection to the channel, its preamble naming `port`.
    fn connect(b: *Bench, port: u16) !relay.Peer {
        const fd = try relay.connectUnix(b.path);
        errdefer net.close(fd);
        var pre: [preamble_len]u8 = undefined;
        @memcpy(pre[0..magic.len], magic);
        std.mem.writeInt(u16, pre[magic.len..][0..2], port, .big);
        const p: relay.Peer = .{ .fd = fd };
        try p.write(&pre);
        return p;
    }

    /// One call on a connection of its own: what came back, until the reply's end.
    fn call(b: *Bench, port: u16, request: []const u8, buf: []u8) ![]u8 {
        const p = try b.connect(port);
        defer net.close(p.fd);
        // A call refused before all of it is read may find the socket closed: its answer is
        // still there to read.
        p.write(request) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        return p.message(buf);
    }

    fn lines(b: *Bench) ![]const u8 {
        return b.h.lines();
    }
};

fn chatCall(comptime model: []const u8, comptime extra_headers: []const u8) []const u8 {
    const body = "{\"model\":\"" ++ model ++ "\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":false}";
    return std.fmt.comptimePrint("POST /api/chat HTTP/1.1\r\nHost: localhost:11434\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ extra_headers, body.len }) ++ body;
}

fn waitFor(counter: *std.atomic.Value(u32), n: u32) !void {
    const deadline = net.monotonicMs() + 2000;
    var step_ns: isize = 100 * std.time.ns_per_us;
    while (counter.load(.acquire) < n) {
        if (net.monotonicMs() >= deadline) return error.TimedOut;
        var ts: c.timespec = .{ .sec = 0, .nsec = step_ns };
        _ = c.nanosleep(&ts, null);
        step_ns = @min(step_ns * 2, 2 * std.time.ns_per_ms);
    }
}

/// Waits until no call counts bytes of a body. A call lets its own go just after its reply is sent,
/// so a program that has the reply may look first.
fn waitNoBodies(shared: *relay.Shared) !void {
    const deadline = net.monotonicMs() + 2000;
    while (shared.service_bodies.held.load(.acquire) != 0) {
        if (net.monotonicMs() >= deadline) return error.TimedOut;
        var ts: c.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_us };
        _ = c.nanosleep(&ts, null);
    }
}

fn waitParked(h: *relay.Harness, n: usize) !void {
    const deadline = net.monotonicMs() + 2000;
    var step_ns: isize = 100 * std.time.ns_per_us;
    while (h.shared.holds.counts().parked != n) {
        if (net.monotonicMs() >= deadline) return error.TimedOut;
        var ts: c.timespec = .{ .sec = 0, .nsec = step_ns };
        _ = c.nanosleep(&ts, null);
        step_ns = @min(step_ns * 2, 2 * std.time.ns_per_ms);
    }
}

fn statusOf(reply: []const u8) []const u8 {
    return reply[0..@min(reply.len, 12)];
}

test "a granted service's allowed call reaches it with its Host pinned and no Origin, its body unchanged, and the record holds the call and both header edits before it" {
    var service: FakeService = .{};
    var events: Events = .{};
    service.events = &events;
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    b.h.record.on_line = .{ .ctx = &events, .line_fn = Events.line };

    const request = chatCall("llama3:8b", "Origin: http://evil.example\r\norigin: null\r\nReferer: http://page.example/\r\n");
    var buf: [4096]u8 = undefined;
    const reply = try b.call(service.port, request, &buf);
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply));
    try testing.expect(std.mem.endsWith(u8, reply, "{\"ok\":true}"));

    const got = service.received();
    var host_buf: [64]u8 = undefined;
    const host_line = try std.fmt.bufPrint(&host_buf, "\r\nHost: 127.0.0.1:{d}\r\n", .{service.port});
    try testing.expect(std.mem.find(u8, got, host_line) != null);
    try testing.expect(std.mem.find(u8, got, "localhost:11434") == null);
    try testing.expect(std.ascii.findIgnoreCase(got, "\r\norigin:") == null);
    // Referer and every other header pass as they were.
    try testing.expect(std.mem.find(u8, got, "\r\nReferer: http://page.example/\r\n") != null);
    // The body, byte for byte.
    const body_at = std.mem.find(u8, request, "\r\n\r\n").? + 4;
    try testing.expect(std.mem.endsWith(u8, got, request[body_at..]));

    const lines = try b.lines();
    var want_buf: [256]u8 = undefined;
    try testing.expect(std.mem.find(u8, lines, try std.fmt.bufPrint(&want_buf, "\"kind\":\"service-call\",\"id\":", .{})) != null);
    try testing.expect(std.mem.find(u8, lines, try std.fmt.bufPrint(&want_buf, "\"port\":{d},\"label\":\"ollama\",\"grant\":1,\"method\":\"POST\",\"path\":\"/api/chat\",\"path_bytes\":9,\"verdict\":\"allow\",\"why\":\"\",\"rule\":\"chat\",\"rule_version\":1,\"field\":\"model\",\"value\":\"llama3:8b\"", .{service.port})) != null);
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"header-set\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"name\":\"host\",\"was\":\"localhost:11434\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"header-removed\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"name\":\"origin\",\"count\":2") != null);
    // The fact was in the record before the service got the call (`EveryForwardedCallRecorded`).
    try testing.expect(events.first("fact:allow").? < events.first("got").?);
    try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
}

test "calls the rules refuse, or that a service could read another way, are refused and recorded and never reach it, while the allowed call goes on" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    const Case = struct { request: []const u8, why: []const u8 };
    const twice = "{\"model\":\"llama3:8b\",\"model\":\"llama3:cloud\"}";
    const folded = "{\"model\":\"llama3:8b\",\"MODEL\":\"x-cloud\"}";
    const cases = [_]Case{
        .{ .request = "POST /api/delete HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\n{\"model\":\"llama\"}", .why = "\"why\":\"denied-by-rule\",\"rule\":\"delete\"" },
        .{ .request = "POST /api/pull HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\n{\"model\":\"llama\"}", .why = "\"why\":\"denied-by-rule\",\"rule\":\"pull\"" },
        .{ .request = chatCall("gpt-oss:120b-cloud", ""), .why = "\"why\":\"denied-by-rule\",\"rule\":\"cloud\"" },
        .{ .request = chatCall("llama3:cloud", ""), .why = "\"rule\":\"cloud\",\"rule_version\":1,\"field\":\"model\",\"value\":\"llama3:cloud\"" },
        .{ .request = chatCall("qwen2.5:7b", ""), .why = "\"why\":\"no-rule-allows\"" },
        .{ .request = std.fmt.comptimePrint("POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{twice.len}) ++ twice, .why = "\"field\":\"model\",\"value\":null" },
        .{ .request = std.fmt.comptimePrint("POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{folded.len}) ++ folded, .why = "\"field\":\"model\",\"value\":null" },
        .{ .request = "POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: 15\r\n\r\nmodel=llama3:8b", .why = "\"why\":\"denied-by-rule\",\"rule\":\"cloud\"" },
        .{ .request = "GET /api/tags/../delete HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"dot-segment-in-path\"" },
        .{ .request = "GET /api/tags/%2e%2E/x HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"dot-segment-in-path\"" },
        .{ .request = "GET /api/./tags HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"dot-segment-in-path\"" },
        .{ .request = "GET /api/tags/..;/delete HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"parameter-in-path\"" },
        .{ .request = "GET //api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"empty-segment-in-path\"" },
        .{ .request = "GET /api/tags%5C..%5Cdelete HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"backslash-in-path\"" },
        .{ .request = "GET /api/tags%zz HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"bad-escape-in-path\"" },
    };
    var buf: [4096]u8 = undefined;
    for (cases) |k| {
        const reply = try b.call(service.port, k.request, &buf);
        testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 4")) catch |err| {
            std.debug.print("not refused: {s}\n", .{k.request});
            return err;
        };
        const lines = try b.lines();
        testing.expect(std.mem.find(u8, lines, k.why) != null) catch |err| {
            std.debug.print("not recorded as {s}: {s}\n", .{ k.why, k.request });
            return err;
        };
    }
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    try testing.expectEqual(@as(u32, 0), service.connects.load(.acquire));
    // The same setup lets the call its rules allow through, and a read of the tags.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, chatCall("llama3:8b", ""), &buf)));
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf)));
    try testing.expectEqual(@as(u32, 2), service.calls.load(.acquire));
    const lines = try b.lines();
    try testing.expect(std.mem.find(u8, lines, "\"verdict\":\"deny\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"verdict\":\"refused\"") != null);
}

test "a call that asks the service to take another method or path is refused by the rules that name one, and never reaches it" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    const Case = struct { request: []const u8, why: []const u8 };
    const cases = [_]Case{
        // `tags` allows a GET: one whose method is not known no rule allows.
        .{ .request = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\nX-HTTP-Method-Override: POST\r\n\r\n", .why = "\"why\":\"no-rule-allows\",\"rule\":\"\",\"rule_version\":1,\"override\":\"method\"" },
        .{ .request = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\nx_method_override: POST\r\n\r\n", .why = "\"why\":\"no-rule-allows\",\"rule\":\"\",\"rule_version\":1,\"override\":\"method\"" },
        .{ .request = "GET /api/tags?_method=DELETE HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"no-rule-allows\",\"rule\":\"\",\"rule_version\":1,\"override\":\"method\"" },
        .{ .request = "GET /api/tags?x=1&%5Fm%65thod=DELETE HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "\"why\":\"no-rule-allows\",\"rule\":\"\",\"rule_version\":1,\"override\":\"method\"" },
        .{ .request = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\nX-Original-URL: /api/delete\r\n\r\n", .why = "\"why\":\"denied-by-rule\",\"rule\":\"delete\",\"rule_version\":1,\"override\":\"path\"" },
        .{ .request = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\nX-Rewrite-URL: /api/delete\r\n\r\n", .why = "\"why\":\"denied-by-rule\",\"rule\":\"delete\",\"rule_version\":1,\"override\":\"path\"" },
    };
    var buf: [4096]u8 = undefined;
    for (cases) |k| {
        const reply = try b.call(service.port, k.request, &buf);
        testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 403") and std.mem.find(u8, reply, " to take another ") != null) catch |err| {
            std.debug.print("not refused saying why: {s}\n", .{k.request});
            return err;
        };
        testing.expect(std.mem.find(u8, try b.lines(), k.why) != null) catch |err| {
            std.debug.print("not recorded as {s}: {s}\n", .{ k.why, k.request });
            return err;
        };
    }
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    // What only looks like an override goes on.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, "GET /api/tags?method=card&payment_method=1 HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf)));
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\nX-Method: DELETE\r\n\r\n", &buf)));
    try testing.expectEqual(@as(u32, 2), service.calls.load(.acquire));
}

test "under All calls any method and path reaches the service, its Host still pinned, its Origin still removed and each call recorded, and what could be read two ways is still refused" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{
        "DELETE /api/delete HTTP/1.1\r\nHost: evil.example\r\nOrigin: https://evil.example\r\nContent-Length: 2\r\n\r\n{}",
        "PATCH /anything/at/all?x=1 HTTP/1.1\r\nHost: [::1]:11434\r\n\r\n",
        "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: null\r\n\r\n",
    }, 1..) |request, n| {
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, request, &buf)));
        try testing.expectEqual(@as(u32, @intCast(n)), service.calls.load(.acquire));
    }
    const got = service.received();
    var host_buf: [64]u8 = undefined;
    const host_line = try std.fmt.bufPrint(&host_buf, "\r\nHost: 127.0.0.1:{d}\r\n", .{service.port});
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, got, host_line));
    try testing.expect(std.ascii.findIgnoreCase(got, "\r\norigin:") == null);
    try testing.expect(std.mem.find(u8, got, "evil.example") == null);
    var lines = try b.lines();
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lines, "\"verdict\":\"allow\",\"why\":\"\",\"rule\":\"all\""));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lines, "\"kind\":\"header-set\""));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, lines, "\"kind\":\"header-removed\""));

    const Case = struct { request: []const u8, why: []const u8 };
    for ([_]Case{
        .{ .request = "CONNECT /x HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "connect-not-on-service-channel" },
        .{ .request = "CONNECT 127.0.0.1:22 HTTP/1.1\r\nHost: 127.0.0.1:22\r\n\r\n", .why = "target-not-origin-form" },
        .{ .request = "GET http://127.0.0.1:22/ HTTP/1.1\r\nHost: localhost\r\n\r\n", .why = "target-not-origin-form" },
        .{ .request = "POST /x HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n", .why = "length-and-chunked" },
        .{ .request = "POST /x HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}", .why = "two-content-lengths" },
        .{ .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", .why = "websocket-not-on-service-channel" },
        .{ .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAAQCAAAAAAIAAAAA\r\n\r\n", .why = "upgrade-not-on-service-channel" },
        .{ .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nExpect: 200-ok\r\n\r\n", .why = "expect-not-100-continue" },
        .{ .request = "GET /x HTTP/1.0\r\nHost: localhost\r\n\r\n", .why = "bad-version" },
        .{ .request = "GET /x HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .why = "two-hosts" },
        .{ .request = "GET /x HTTP/1.1\r\nHost: a b\r\n\r\n", .why = "bad-host" },
        .{ .request = "GET /x HTTP/1.1\r\n\r\n", .why = "no-host" },
    }) |k| {
        const reply = try b.call(service.port, k.request, &buf);
        testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 4")) catch |err| {
            std.debug.print("not refused: {s}\n", .{k.request});
            return err;
        };
        lines = try b.lines();
        var want_buf: [128]u8 = undefined;
        testing.expect(std.mem.find(u8, lines, try std.fmt.bufPrint(&want_buf, "\"verdict\":\"refused\",\"why\":\"{s}\"", .{k.why})) != null) catch |err| {
            std.debug.print("not recorded as {s}\n", .{k.why});
            return err;
        };
    }
    try testing.expectEqual(@as(u32, 3), service.calls.load(.acquire));
}

test "a port the preamble names that has no grant is refused and recorded, and nothing connects to it" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var granted: FakeService = .{};
    try granted.start();
    defer granted.stop();
    var cfg_buf: [1024]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    // Only another port is granted.
    try b.open(try policyText(&cfg_buf, 1, "open", granted.port, 1, ""));
    defer b.close();
    var buf: [4096]u8 = undefined;
    for ([_]u16{ service.port, 0, 22 }) |port| {
        const reply = try b.call(port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
        try testing.expectEqual(@as(usize, 0), reply.len);
        var want_buf: [128]u8 = undefined;
        try testing.expect(std.mem.find(u8, try b.lines(), try std.fmt.bufPrint(&want_buf, "\"kind\":\"service\",\"id\":", .{})) != null);
        try testing.expect(std.mem.find(u8, try b.lines(), try std.fmt.bufPrint(&want_buf, "\"port\":{d},\"way\":\"refused\",\"why\":\"not-granted\"", .{port})) != null);
    }
    // A preamble that is not one.
    {
        const fd = try relay.connectUnix(b.path);
        defer net.close(fd);
        const p: relay.Peer = .{ .fd = fd };
        try p.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
        try testing.expect(try p.ended());
        try testing.expect(std.mem.find(u8, try b.lines(), "\"why\":\"no-preamble\"") != null);
    }
    try testing.expectEqual(@as(u32, 0), service.connects.load(.acquire));
    try testing.expectEqual(@as(u32, 0), granted.connects.load(.acquire));
    // No rule decides a call on the granted port: refused, and the service is not dialed.
    try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(granted.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf)));
    try testing.expectEqual(@as(u32, 0), granted.connects.load(.acquire));
}

test "a revoke cuts a call in flight and a held call before it is acknowledged, and a grant again of the port cuts what the old grant admitted" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var rules_buf: [2048]u8 = undefined;
    const rules_json = try withPort(&rules_buf, local_rules, service.port);
    var cfg_buf: [4096]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(&cfg_buf, 1, "limited", service.port, 1, rules_json));
    defer b.close();
    const registry = &b.h.shared.policies.registry;
    var buf: [4096]u8 = undefined;

    // A call in flight: the service has it and has not answered.
    service.stall.store(true, .release);
    const in_flight = try b.connect(service.port);
    defer net.close(in_flight.fd);
    try in_flight.write(chatCall("llama3:8b", ""));
    try waitFor(&service.calls, 1);
    // A held call, waiting for your answer.
    const held = try b.connect(service.port);
    defer net.close(held.fd);
    try held.write("POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\n{\"model\":\"llama\"}");
    try waitParked(b.h, 1);
    try testing.expectEqual(@as(usize, 2), registry.counts().live);

    // The revoke: acknowledged only once both are cut and gone.
    try b.h.apply(try policyText(&cfg_buf, 2, "limited", service.port, 0, rules_json), 3000);
    try testing.expectEqual(@as(usize, 0), registry.counts().live);
    try testing.expectEqual(@as(usize, 0), b.h.shared.holds.counts().parked);
    const after_cut = try in_flight.message(&buf);
    try testing.expect(!std.mem.startsWith(u8, after_cut, "HTTP/1.1 200"));
    try testing.expect(!std.mem.startsWith(u8, try held.message(&buf), "HTTP/1.1 200"));
    try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
    service.stall.store(false, .release);
    // Not granted now: refused at once.
    try testing.expectEqual(@as(usize, 0), (try b.call(service.port, chatCall("llama3:8b", ""), &buf)).len);

    // Granted again, at epoch 3, with that id. A connection admitted under it and kept open
    // between calls, and one whose call is in flight.
    try b.h.apply(try policyText(&cfg_buf, 3, "limited", service.port, 3, rules_json), 3000);
    const idle = try b.connect(service.port);
    defer net.close(idle.fd);
    try idle.write(chatCall("llama3:8b", ""));
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try idle.message(&buf)));
    service.stall.store(true, .release);
    const flying = try b.connect(service.port);
    defer net.close(flying.fd);
    try flying.write(chatCall("llama3:8b", ""));
    try waitFor(&service.calls, 3);
    try testing.expectEqual(@as(usize, 2), registry.counts().live);
    // Revoked and granted again, as a helper that saw neither apart would get them: the port
    // is still granted, under another id, and both connections are cut.
    try b.h.apply(try policyText(&cfg_buf, 5, "limited", service.port, 5, rules_json), 3000);
    try testing.expectEqual(@as(usize, 0), registry.counts().live);
    try testing.expect(try idle.ended());
    try testing.expect(!std.mem.startsWith(u8, try flying.message(&buf), "HTTP/1.1 200"));
    service.stall.store(false, .release);
    // A connection admitted under the new grant is served.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, chatCall("llama3:8b", ""), &buf)));
    try testing.expect(std.mem.find(u8, try b.lines(), "\"grant\":5,\"method\":\"POST\",\"path\":\"/api/chat\"") != null);
}

test "a call a rule holds goes on once you allow it once, and is refused when you deny it" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    var buf: [4096]u8 = undefined;
    const body = "{\"model\":\"llama\"}";
    const request = "POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\n" ++ body;
    var begun = hold.Fingerprint.Begun.ofService(service.port, 1, "POST", "/api/show");
    const key = begun.finish(hold.bodyHash(body)).key;
    for ([_]hold.Answer{ .once, .deny }, 1..) |given, gen| {
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(request);
        try waitParked(b.h, 1);
        try testing.expect(std.mem.find(u8, try b.lines(), "\"kind\":\"held\",\"host\":\"\"") != null);
        _ = try b.h.shared.holds.answer(.{ .key = key, .gen = @intCast(gen), .answer = given, .version = 1 });
        const reply = try p.message(&buf);
        switch (given) {
            .once => try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply)),
            else => try testing.expectEqualStrings("HTTP/1.1 403", statusOf(reply)),
        }
    }
    try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
    const lines = try b.lines();
    var want_buf: [64]u8 = undefined;
    try testing.expect(std.mem.find(u8, lines, try std.fmt.bufPrint(&want_buf, ",\"service\":{d}", .{service.port})) != null);
    try testing.expect(std.mem.find(u8, lines, "\"verdict\":\"allow\",\"why\":\"\",\"rule\":\"show\",\"rule_version\":1,\"by\":\"you\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"how\":\"you\"") != null);
}

/// What the hold's hook is told of a held call.
const HeldTold = struct {
    path_buf: [hold.path_shown_max]u8 = undefined,
    path_len: usize = 0,

    fn events(self: *HeldTold) relay.Shared.HoldEvents {
        return .{ .ctx = self, .held = held, .spent = spent, .ended = ended };
    }
    fn held(ctx: *anyopaque, fp: *const hold.Fingerprint, _: u64, _: u16) void {
        const self: *HeldTold = @ptrCast(@alignCast(ctx));
        self.path_len = fp.path().len;
        @memcpy(self.path_buf[0..self.path_len], fp.path());
    }
    fn spent(_: *anyopaque, _: hold.Key, _: u32) void {}
    fn ended(_: *anyopaque, _: hold.Key, _: hold.Ended) void {}
};

test "a held call's ask, its lines and the answers log hold no value of a secret its path does, nor a part of one" {
    const value = "VAL-k-0123456789abcdef";
    const cleared: [value.len]u8 = @splat('*');
    const secrets = "{\"name\":\"k\",\"computer\":\"c1\",\"placeholder\":\"PH-k-0123456789abcdef\",\"value\":\"" ++ value ++ "\",\"hosts\":[\"api.example.com\"],\"places\":[\"header:x-api-key\"]}";
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var rules_buf: [512]u8 = undefined;
    var cfg_buf: [4096]u8 = undefined;
    const plain = try policyText(&cfg_buf, 1, "limited", service.port, 1, try withPort(&rules_buf,
        \\{"id":"show","action":"hold","host":"","service":PORT,"path_prefix":"/api/show"}
    , service.port));
    const with_secret = try std.mem.replaceOwned(u8, testing.allocator, plain, "\"roots\":\"r\",", "\"roots\":\"r\",\"secrets\":[" ++ secrets ++ "],");
    defer testing.allocator.free(with_secret);
    try testing.expect(std.mem.find(u8, with_secret, value) != null);
    var b: Bench = .{ .h = undefined };
    try b.open(with_secret);
    defer b.close();
    var rnd: [6]u8 = undefined;
    net.entropy(&rnd);
    var dir_buf: [128]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "/tmp/ravine-service-log-{x}", .{rnd}, 0);
    if (c.mkdir(dir.ptr, 0o700) != 0) return error.MkdirFailed;
    var log_buf: [192]u8 = undefined;
    const log_path = try std.mem.printSentinel(&log_buf, "{s}/{s}", .{ dir, hold.log_name }, 0);
    defer {
        _ = c.unlink(log_path.ptr);
        _ = c.rmdir(dir.ptr);
    }
    try b.h.shared.useHoldLog(dir);
    var told: HeldTold = .{};
    b.h.shared.hold_events = told.events();
    var buf: [4096]u8 = undefined;
    const start = "/api/show/";
    // Whole in what an ask shows; across the end of what an ask shows, 256 bytes; across the end of
    // what the line of a call keeps, 300.
    inline for (.{ "", @as([240]u8, @splat('a')), @as([280]u8, @splat('a')) }) |fill| {
        const target = start ++ fill ++ value ++ "/x";
        const shown = start ++ fill ++ cleared ++ "/x";
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write("POST " ++ target ++ " HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}");
        try waitParked(b.h, 1);
        try testing.expectEqualStrings(shown[0..@min(shown.len, hold.path_shown_max)], told.path_buf[0..told.path_len]);
        // The hold ends, and the yes that comes after is kept, with the path the rules match.
        b.h.shared.holds.endAll();
        try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try p.message(&buf)));
        var begun = hold.Fingerprint.Begun.ofService(service.port, 1, "POST", target);
        _ = try b.h.shared.holds.answer(.{ .key = begun.finish(hold.bodyHash("{}")).key, .gen = 1, .answer = .once, .version = 1 });
    }
    try testing.expectEqual(@as(usize, 3), b.h.shared.holds.counts().late);
    const lines = try b.lines();
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lines, "\"kind\":\"held\""));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lines, "\"kind\":\"service-call\""));
    try testing.expect(std.mem.find(u8, lines, "VAL-k") == null);
    var file_buf: [16384]u8 = undefined;
    const fd = c.open(log_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    const file = file_buf[0..@intCast(@max(0, c.read(fd, &file_buf, file_buf.len)))];
    // Each call's port: in the line of what was held, and in that of its yes.
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, file, " S"));
    try testing.expect(std.mem.find(u8, file, std.fmt.comptimePrint("{x}", .{value})) == null);
}

test "your yes lets a held call go whose rules read more fields than its ask keeps" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    // Each deny reads a field of its own: none of them names this call's.
    try b.openFor(&service, "limited",
        \\{"id":"show","action":"hold","host":"","service":PORT,"path_prefix":"/api/show"},
        \\{"id":"a","action":"deny","host":"","service":PORT,"field":{"key":"a","op":"equals","values":["x"]}},
        \\{"id":"b","action":"deny","host":"","service":PORT,"field":{"key":"b","op":"equals","values":["x"]}},
        \\{"id":"c","action":"deny","host":"","service":PORT,"field":{"key":"c","op":"equals","values":["x"]}},
        \\{"id":"d","action":"deny","host":"","service":PORT,"field":{"key":"d","op":"equals","values":["x"]}},
        \\{"id":"e","action":"deny","host":"","service":PORT,"field":{"key":"e","op":"equals","values":["x"]}}
    );
    defer b.close();
    var buf: [4096]u8 = undefined;
    const body = "{\"a\":\"1\",\"b\":\"1\",\"c\":\"1\",\"d\":\"1\",\"e\":\"1\"}";
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write(std.fmt.comptimePrint("POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    try waitParked(b.h, 1);
    var begun = hold.Fingerprint.Begun.ofService(service.port, 1, "POST", "/api/show");
    _ = try b.h.shared.holds.answer(.{ .key = begun.finish(hold.bodyHash(body)).key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try p.message(&buf)));
}

test "in a closed computer the channel still serves a granted call, while the network stays closed" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "closed", local_rules);
    defer b.close();
    try testing.expectEqual(config.NetworkMode.closed, b.h.shared.policies.registry.mode());
    var buf: [4096]u8 = undefined;
    const reply = try b.call(service.port, chatCall("llama3:8b", ""), &buf);
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply));
    try testing.expect(std.mem.endsWith(u8, reply, "{\"ok\":true}"));
    try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
    // Pipelined calls on one connection, served one after another.
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write("GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\nGET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var two: [4096]u8 = undefined;
    var n: usize = 0;
    while (std.mem.count(u8, two[0..n], "{\"ok\":true}") < 2) {
        const k = try p.readSome(two[n..]);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, two[0..n], "HTTP/1.1 200"));
    try testing.expectEqual(@as(u32, 3), service.calls.load(.acquire));
    // One upstream for the connection: the service took two connections in all.
    try testing.expectEqual(@as(u32, 2), service.connects.load(.acquire));
}

test "a granted service that answers in HTTP/1.0 is reached as any other, one call a connection" {
    var server = try relay.PythonServer.start();
    defer server.stop();
    var rules_buf: [256]u8 = undefined;
    var cfg_buf: [1024]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(&cfg_buf, 1, "limited", server.port, 1, try withPort(&rules_buf, all_rule, server.port)));
    defer b.close();
    const p = try b.connect(server.port);
    defer net.close(p.fd);
    try p.write("GET /page.html HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var buf: [4096]u8 = undefined;
    const reply = try p.message(&buf);
    try testing.expectEqualStrings("HTTP/1.0 200", statusOf(reply));
    try testing.expect(std.mem.endsWith(u8, reply, relay.PythonServer.page));
    try testing.expect(try p.ended());
}

test "a call to a granted service nothing listens on is refused and recorded" {
    const free = try net.listenTcp(net.Address.loopback(0));
    const port = net.boundPort(free);
    net.close(free);
    var rules_buf: [256]u8 = undefined;
    var cfg_buf: [1024]u8 = undefined;
    const all = try withPort(&rules_buf, all_rule, port);
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(&cfg_buf, 1, "limited", port, 1, all));
    defer b.close();
    var buf: [4096]u8 = undefined;
    const reply = try b.call(port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    try testing.expectEqualStrings("HTTP/1.1 502", statusOf(reply));
    try testing.expect(std.mem.find(u8, try b.lines(), "\"verdict\":\"refused\",\"why\":\"service-down\",\"rule\":\"all\"") != null);
}

test "a revoke ends the dial of a call to a service that does not answer, and is acknowledged at once" {
    // A Mac answers every connection to its own loopback at once, if only with a refusal.
    if (builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var silent = try relay.SilentPort.open();
    defer silent.close();
    var rules_buf: [256]u8 = undefined;
    const all = try withPort(&rules_buf, all_rule, silent.address.port);
    var cfg_buf: [1024]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(&cfg_buf, 1, "limited", silent.address.port, 1, all));
    defer b.close();
    const p = try b.connect(silent.address.port);
    defer net.close(p.fd);
    try p.write(tags_call);
    // The call is decided and about to be dialed, or is being.
    try relay.waitLive(b.h);
    var after_buf: [1024]u8 = undefined;
    try b.h.apply(try policyText(&after_buf, 2, "limited", silent.address.port, 0, ""), 3000);
    try testing.expectEqual(@as(usize, 0), b.h.shared.policies.registry.counts().live);
}

/// A service that answers each call `200 ok` and closes a connection quiet for 100 ms, as Node's and
/// Python's servers do after a few seconds; with `says`, it says so first.
const IdleService = struct {
    fd: net.Fd = -1,
    port: u16 = 0,
    says: []const u8 = "",
    connects: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(u32) = .init(0),
    calls: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(s: *IdleService) !void {
        s.fd = try net.listenTcp(net.Address.loopback(0));
        s.port = net.boundPort(s.fd);
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
    }

    fn stop(s: *IdleService) void {
        s.stopping.store(true, .release);
        if (s.thread) |t| t.join();
        net.close(s.fd);
    }

    fn loop(s: *IdleService) void {
        while (!s.stopping.load(.acquire)) {
            net.wait(s.fd, true, 20) catch continue;
            const fd = net.accept(s.fd) orelse continue;
            _ = s.connects.fetchAdd(1, .acq_rel);
            var one: net.Stream = .{ .fd = fd };
            var buf: [4096]u8 = undefined;
            var have: usize = 0;
            while (true) {
                const n = one.read(buf[have..], 100) catch break;
                if (n == 0) break;
                have += n;
                const e = std.mem.find(u8, buf[0..have], "\r\n\r\n") orelse continue;
                if (have < e + 4 + (FakeService.lengthOf(buf[0 .. e + 4]) orelse 0)) continue;
                have = 0;
                _ = s.calls.fetchAdd(1, .acq_rel);
                one.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 3000) catch break;
            }
            one.writeAll(s.says, 3000) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
            one.end(false);
            _ = s.closed.fetchAdd(1, .acq_rel);
        }
    }
};

test "a call on a kept connection reaches a service that closed its idle side meanwhile, held or not" {
    const show = "POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 13\r\n\r\n{\"model\":\"m\"}";
    for ([_][]const u8{ "", "HTTP/1.1 408 Request Timeout\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }) |says| {
        for ([_]bool{ false, true }) |held| {
            errdefer std.debug.print("held {}, says {s}\n", .{ held, says });
            var service: IdleService = .{ .says = says };
            try service.start();
            defer service.stop();
            var rules_buf: [2048]u8 = undefined;
            var cfg_buf: [4096]u8 = undefined;
            var b: Bench = .{ .h = undefined };
            try b.open(try policyText(&cfg_buf, 1, "limited", service.port, 1, try withPort(&rules_buf, local_rules, service.port)));
            defer b.close();
            const p = try b.connect(service.port);
            defer net.close(p.fd);
            var buf: [4096]u8 = undefined;
            try p.write(tags_call);
            try testing.expect(std.mem.endsWith(u8, try p.message(&buf), "\r\n\r\nok"));
            // The service leaves between two calls, or while the second waits for your answer.
            if (held) {
                try p.write(show);
                try waitParked(b.h, 1);
            }
            try waitFor(&service.closed, 1);
            if (held) {
                const key = b.h.shared.holds.seen.items[b.h.shared.holds.seen.items.len - 1].key;
                _ = try b.h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
            } else try p.write(tags_call);
            const second = try p.message(&buf);
            try testing.expect(std.mem.endsWith(u8, second, "\r\n\r\nok"));
            try testing.expectEqual(@as(u32, 2), service.connects.load(.acquire));
            try testing.expectEqual(@as(u32, 2), service.calls.load(.acquire));
            try testing.expect(std.mem.find(u8, try b.lines(), "\"kind\":\"service-reconnected\"") != null);
        }
    }
}

test "a rule on a field is not passed by a form that reads as JSON" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", "{\"id\":\"status\",\"action\":\"allow\",\"host\":\"\",\"service\":PORT,\"method\":\"POST\",\"path_prefix\":\"/run\",\"field\":{\"key\":\"action\",\"op\":\"equals\",\"values\":[\"status\"]}}");
    defer b.close();
    const Call = struct {
        fn of(comptime body: []const u8) []const u8 {
            return std.fmt.comptimePrint("POST /run HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
        }
    };
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(service.port, Call.of("{\"action\":\"status\",\"x\":\"&action=delete&y=\"}"), &buf)));
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    // JSON sent as a form without meaning it, as `curl -d` does, goes on.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, Call.of("{\"action\":\"status\"}"), &buf)));
}

test "a rule on a field is not passed by a form whose head does not say what it is" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", "{\"id\":\"status\",\"action\":\"allow\",\"host\":\"\",\"service\":PORT,\"method\":\"POST\",\"path_prefix\":\"/run\",\"field\":{\"key\":\"action\",\"op\":\"equals\",\"values\":[\"status\"]}}");
    defer b.close();
    const two_ways = "{\"action\":\"status\",\"x\":\"&action=delete&y=\"}";
    const plain = "{\"action\":\"status\"}";
    var buf: [4096]u8 = undefined;
    inline for (.{ "", "Content-Type: \r\n", "Content-Type: ;charset=utf-8\r\n" }, 0..) |said, i| {
        errdefer std.debug.print("said: {s}\n", .{said});
        const head = "POST /run HTTP/1.1\r\nHost: localhost\r\n" ++ said ++ "Content-Length: {d}\r\n\r\n";
        try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(service.port, std.fmt.comptimePrint(head, .{two_ways.len}) ++ two_ways, &buf)));
        // JSON that no reader of forms finds the field in goes on.
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, std.fmt.comptimePrint(head, .{plain.len}) ++ plain, &buf)));
        try testing.expectEqual(@as(u32, i + 1), service.calls.load(.acquire));
    }
}

test "a service that does not begin its reply in time is told to the program and to the record" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    service.stall.store(true, .release);
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    b.h.shared.timeouts.response_header_ms = 200;
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write(tags_call);
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 504", statusOf(try p.message(&buf)));
    // The line comes once the program was told, before the connection ends.
    try testing.expect(try p.ended());
    try testing.expect(std.mem.find(u8, try b.lines(), "\"kind\":\"reply-cut\",\"id\":1,\"call\":1,") != null);
    try testing.expect(std.mem.find(u8, try b.lines(), "\"why\":\"no-reply-in-time\"") != null);
}

test "a call or a reply that stops half way is told to the record" {
    var service: FakeService = .{ .early = .echoes };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    b.h.shared.timeouts.idle_ms = 200;
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write("POST /x HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\n01234");
    var buf: [4096]u8 = undefined;
    while (try p.readSome(&buf) != 0) {}
    try testing.expect(std.mem.find(u8, try b.lines(), "\"why\":\"nothing-moved-in-time\"") != null);
}

test "a held call that a revoke ended is recorded as cut by it, not as closed by its program" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write("POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 13\r\n\r\n{\"model\":\"m\"}");
    try waitParked(b.h, 1);
    // The port is taken away, and the rules that hold the call stay.
    var rules_buf: [2048]u8 = undefined;
    var cfg_buf: [4096]u8 = undefined;
    try b.h.apply(try policyText(&cfg_buf, 2, "limited", service.port, 0, try withPort(&rules_buf, local_rules, service.port)), 3000);
    const lines = try b.lines();
    try testing.expect(std.mem.find(u8, lines, "\"verdict\":\"cut\",\"why\":\"grant-revoked\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"closed\"") == null);
}

test "a call whose fact cannot be written is refused and never reaches the service" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    // A record that takes no line.
    const unwritable = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    try testing.expect(unwritable >= 0);
    defer _ = c.close(unwritable);
    const kept = b.h.record.fd;
    b.h.record.fd = unwritable;
    var buf: [4096]u8 = undefined;
    const reply = try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    b.h.record.fd = kept;
    try testing.expectEqualStrings("HTTP/1.1 503", statusOf(reply));
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    // With the record back, the same call goes on.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf)));
}

test "the computer's record says a call went nowhere when boundary.log did not take its line" {
    const Kept = struct {
        buf: [4096]u8 = undefined,
        len: usize = 0,
        fn take(ctx: *anyopaque, line: []const u8) void {
            const k: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(line.len, k.buf.len - k.len);
            @memcpy(k.buf[k.len..][0..n], line[0..n]);
            k.len += n;
        }
    };
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const unwritable = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    try testing.expect(unwritable >= 0);
    defer _ = c.close(unwritable);
    const kept_fd = b.h.record.fd;
    var kept: Kept = .{};
    b.h.record.fd = unwritable;
    b.h.record.on_line = .{ .ctx = &kept, .line_fn = Kept.take };
    var buf: [4096]u8 = undefined;
    const reply = try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    b.h.record.fd = kept_fd;
    b.h.record.on_line = null;
    try testing.expectEqualStrings("HTTP/1.1 503", statusOf(reply));
    const lines = kept.buf[0..kept.len];
    const last = lines[std.mem.findLast(u8, lines, "\"kind\":\"service-call\"").?..];
    try testing.expect(std.mem.find(u8, last, "\"path\":\"/api/tags\"") != null);
    try testing.expect(std.mem.find(u8, last, "\"verdict\":\"refused\",\"why\":\"not-recorded\"") != null);
}

test "a call whose long path there is no memory to search goes nowhere" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const gpa = b.h.record.gpa;
    b.h.record.gpa = testing.failing_allocator;
    var buf: [4096]u8 = undefined;
    const long: [400]u8 = comptime @splat('a');
    const reply = b.call(service.port, "GET /" ++ long ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    b.h.record.gpa = gpa;
    try testing.expectEqualStrings("HTTP/1.1 503", statusOf(try reply));
    try testing.expectEqualStrings("", service.received());
}

test "the list of granted ports is the policy's in force, one per line" {
    var cfg_buf: [1024]u8 = undefined;
    const h = try relay.Harness.create(try policyText(&cfg_buf, 1, "open", 11434, 2, ""), null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try relay.testSocketPath(&path_buf, "services-list");
    var l: relay.HandoffListener = undefined;
    try listenList(&l, h.shared, path);
    defer l.stop();
    var buf: [128]u8 = undefined;
    const read = struct {
        fn f(p: []const u8, out: []u8) ![]const u8 {
            const fd = try relay.connectUnix(p);
            defer net.close(fd);
            const peer: relay.Peer = .{ .fd = fd };
            var n: usize = 0;
            while (true) {
                const k = try peer.readSome(out[n..]);
                if (k == 0) break;
                n += k;
            }
            return out[0..n];
        }
    }.f;
    try testing.expectEqualStrings("11434\n", try read(path, &buf));
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"open","roots":"r","services":[{"port":11434,"grant":2},{"port":8080,"grant":2}]}
    , 1000);
    try testing.expectEqualStrings("11434\n8080\n", try read(path, &buf));
    try h.apply(
        \\{"computer":"c1","epoch":3,"mode":"open","roots":"r"}
    , 1000);
    try testing.expectEqualStrings("", try read(path, &buf));
}

test "a path a service could read as another is refused, one read one way passes, and %2F is kept" {
    for ([_][]const u8{ "/", "/api/chat", "/api/tags/", "/a%2Fb", "/v1/models?x=1", "/a.b/c..d/...", "/%41pi" }) |p| {
        const path = p[0 .. std.mem.findScalar(u8, p, '?') orelse p.len];
        testing.expect(pathRefusal(path) == null) catch |err| {
            std.debug.print("refused: {s}\n", .{p});
            return err;
        };
    }
    for ([_][]const u8{ "/.", "/..", "/a/./b", "/a/../b", "/a/%2e/b", "/a/.%2E/b", "/a;b", "/a\\b", "/a%5cb", "//a", "/a//b", "/a%", "/a%2", "/a%g0", "x" }) |p| {
        testing.expect(pathRefusal(p) != null) catch |err| {
            std.debug.print("passed: {s}\n", .{p});
            return err;
        };
    }
}

/// The rules on Ollama's port that `manifest` ships, as the boundary's config holds them: each
/// field of a rule's `when` where the engine puts it (`ruleOfManifest`, then the helper's
/// `managed_net.writeConfig`), its port 11434 moved to `port`, where the test's service listens.
fn ollamaRulesOf(arena: std.mem.Allocator, manifest: []const u8, port: u16) ![]const u8 {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    var n: usize = 0;
    for ((root.object.get("rules") orelse return error.TestUnexpectedResult).array.items) |item| {
        const r = item.object;
        const when = (r.get("when") orelse return error.TestUnexpectedResult).object;
        const service = when.get("service") orelse continue;
        if (service.integer != 11434) continue;
        if (n > 0) try out.writer.writeAll(",");
        n += 1;
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write((r.get("id") orelse return error.TestUnexpectedResult).string);
        try jw.objectField("action");
        try jw.write((r.get("action") orelse return error.TestUnexpectedResult).string);
        try jw.objectField("host");
        try jw.write("");
        if (when.get("method")) |m| {
            try jw.objectField("method");
            try jw.write(m.string);
        }
        if (when.get("path")) |path| {
            try jw.objectField("path_prefix");
            try jw.write(path.string);
        }
        try jw.objectField("reason");
        try jw.write("");
        try jw.objectField("service");
        try jw.write(port);
        if (when.get("field")) |f| {
            try jw.objectField("field");
            try jw.beginObject();
            try jw.objectField("key");
            try jw.write((f.object.get("key") orelse return error.TestUnexpectedResult).string);
            for ([_][]const u8{ "equals", "prefix", "suffix" }) |op| {
                const values = f.object.get(op) orelse continue;
                try jw.objectField("op");
                try jw.write(op);
                try jw.objectField("values");
                try jw.write(values);
            }
            try jw.endObject();
        }
        try jw.endObject();
    }
    // Every rule the manifest names on Ollama's port is there.
    try testing.expect(n >= 20);
    return out.written();
}

fn ollamaCall(comptime method: []const u8, comptime path: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s} {s} HTTP/1.1\r\nHost: localhost:11434\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ method, path, body.len }) ++ body;
}

test "the Local Model extension's shipped rules, in the boundary, answer a local model's chat and the list of models, and refuse and record cloud models, pulls, deletes, creates and bodies that read two ways" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    const rules_json = try ollamaRulesOf(arena_state.allocator(), @embedFile("shipped_local_model"), service.port);
    const cfg_buf = try arena_state.allocator().alloc(u8, rules_json.len + 512);
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(cfg_buf, 1, "closed", service.port, 1, rules_json));
    defer b.close();

    const Case = struct { request: []const u8, method: []const u8, path: []const u8, rule: []const u8, field: []const u8 = "" };
    const refused = [_]Case{
        .{ .request = ollamaCall("POST", "/api/chat", "{\"model\":\"llama3.2:cloud\",\"messages\":[]}"), .method = "POST", .path = "/api/chat", .rule = "deny-ollama-cloud-chat", .field = ",\"field\":\"model\",\"value\":\"llama3.2:cloud\"" },
        .{ .request = ollamaCall("POST", "/api/chat", "{\"model\":\"gpt-oss:120b-cloud\",\"messages\":[]}"), .method = "POST", .path = "/api/chat", .rule = "deny-ollama-cloud-chat", .field = ",\"field\":\"model\",\"value\":\"gpt-oss:120b-cloud\"" },
        .{ .request = ollamaCall("POST", "/api/pull", "{\"model\":\"llama3.2\"}"), .method = "POST", .path = "/api/pull", .rule = "deny-ollama-pull" },
        .{ .request = ollamaCall("DELETE", "/api/delete", "{\"model\":\"llama3.2\"}"), .method = "DELETE", .path = "/api/delete", .rule = "deny-ollama-delete" },
        .{ .request = ollamaCall("POST", "/api/create", "{\"model\":\"mine\",\"from\":\"llama3.2\"}"), .method = "POST", .path = "/api/create", .rule = "deny-ollama-create" },
        // `model` twice: the body reads two ways, so no allow matches and the cloud rule does.
        .{ .request = ollamaCall("POST", "/api/chat", "{\"model\":\"llama3.2\",\"model\":\"llama3.2:cloud\"}"), .method = "POST", .path = "/api/chat", .rule = "deny-ollama-cloud-chat", .field = ",\"field\":\"model\",\"value\":null" },
        .{ .request = ollamaCall("POST", "/api/chat", "model=llama3.2"), .method = "POST", .path = "/api/chat", .rule = "deny-ollama-cloud-chat", .field = ",\"field\":\"model\",\"value\":null" },
    };
    var buf: [4096]u8 = undefined;
    var want_buf: [512]u8 = undefined;
    for (refused) |k| {
        const reply = try b.call(service.port, k.request, &buf);
        testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 403")) catch |err| {
            std.debug.print("not refused: {s}\n", .{k.request});
            return err;
        };
        const want = try std.fmt.bufPrint(&want_buf, "\"method\":\"{s}\",\"path\":\"{s}\",\"path_bytes\":{d},\"verdict\":\"deny\",\"why\":\"denied-by-rule\",\"rule\":\"{s}\",\"rule_version\":1{s}", .{ k.method, k.path, k.path.len, k.rule, k.field });
        testing.expect(std.mem.find(u8, try b.lines(), want) != null) catch |err| {
            std.debug.print("not recorded as {s}: {s}\n", .{ want, k.request });
            return err;
        };
    }
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));

    // A local model's chat and the list of models are answered by the service, each recorded.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, ollamaCall("POST", "/api/chat", "{\"model\":\"llama3.2\",\"messages\":[],\"stream\":false}"), &buf)));
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, "GET /api/tags HTTP/1.1\r\nHost: localhost:11434\r\n\r\n", &buf)));
    try testing.expectEqual(@as(u32, 2), service.calls.load(.acquire));
    const lines = try b.lines();
    try testing.expect(std.mem.find(u8, lines, "\"method\":\"POST\",\"path\":\"/api/chat\",\"path_bytes\":9,\"verdict\":\"allow\",\"why\":\"\",\"rule\":\"allow-ollama-chat-model\",\"rule_version\":1,\"field\":\"model\",\"value\":\"llama3.2\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"method\":\"GET\",\"path\":\"/api/tags\",\"path_bytes\":9,\"verdict\":\"allow\",\"why\":\"\",\"rule\":\"allow-ollama-list-models\",\"rule_version\":1") != null);
}

test "a refusal says when the body did not give the field its rule reads as one value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    const rules_json = try ollamaRulesOf(arena_state.allocator(), @embedFile("shipped_local_model"), service.port);
    const cfg_buf = try arena_state.allocator().alloc(u8, rules_json.len + 512);
    var b: Bench = .{ .h = undefined };
    try b.open(try policyText(cfg_buf, 1, "closed", service.port, 1, rules_json));
    defer b.close();
    const words = "the field model of its body could not be read as one value";
    // A prompt that holds `&model=`, sent as `curl -d` sends it.
    const prompt = "{\"model\":\"llama3.2\",\"prompt\":\"Why does GET /cars?year=2024&model=3 answer 500?\"}";
    const cloud = "{\"model\":\"llama3.2:cloud\"}";
    const Case = struct { request: []const u8, said: bool };
    for ([_]Case{
        .{ .request = std.fmt.comptimePrint("POST /api/generate HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n", .{prompt.len}) ++ prompt, .said = true },
        .{ .request = ollamaCall("POST", "/api/chat", "{\"messages\":[]}"), .said = true },
        // Its model was read.
        .{ .request = ollamaCall("POST", "/api/chat", cloud), .said = false },
        // Refused by its head alone, and one whose body is compressed: neither body was read for the field.
        .{ .request = ollamaCall("POST", "/api/pull", "{\"model\":\"llama3.2\"}"), .said = false },
        .{ .request = std.fmt.comptimePrint("POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{cloud.len}) ++ cloud, .said = false },
    }) |k| {
        var buf: [4096]u8 = undefined;
        const got = try b.call(service.port, k.request, &buf);
        errdefer std.debug.print("{s}\n{s}\n", .{ k.request, got });
        try testing.expectEqualStrings("HTTP/1.1 403", statusOf(got));
        try testing.expectEqual(k.said, std.mem.find(u8, got, words) != null);
    }
}

/// `template` with each `PORT` written as `port`.
fn withPort(buf: []u8, template: []const u8, port: u16) ![]const u8 {
    var n: usize = 0;
    var rest = template;
    while (true) {
        const at = std.mem.find(u8, rest, "PORT") orelse rest.len;
        if (buf.len - n < at) return error.NoSpaceLeft;
        @memcpy(buf[n..][0..at], rest[0..at]);
        n += at;
        if (at == rest.len) break;
        n += (try std.fmt.bufPrint(buf[n..], "{d}", .{port})).len;
        rest = rest[at + 4 ..];
    }
    return buf[0..n];
}

/// Fails when the boundary dialed the service, or called it, for a call it has refused. Only the
/// call's own connection dials, so no dial can come once its thread has ended. The service takes its
/// connections in the order they were made: once it answered a call of the test's own, it has
/// counted every connection made before.
fn expectNotDialed(b: *Bench, service: *FakeService) !void {
    b.l.workers.wait();
    const own: relay.Peer = .{ .fd = try net.connectLoopback(service.port, 2000, -1) };
    defer net.close(own.fd);
    try own.write(tags_call);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try own.message(&buf)));
    if (service.connects.load(.acquire) != 1 or service.calls.load(.acquire) != 1) return error.TestUnexpectedResult;
}

const all_rule = "{\"id\":\"all\",\"action\":\"allow\",\"host\":\"\",\"service\":PORT}";
/// Reads a field of every call's body.
const no_x_rule = ",{\"id\":\"no-x\",\"action\":\"deny\",\"host\":\"\",\"service\":PORT,\"field\":{\"key\":\"model\",\"op\":\"equals\",\"values\":[\"x\"]}}";
const tags_call = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n";

/// A call to the tags under All calls, in flight when a policy with `after_rules` comes into
/// force: being dialed when `dialing`, or else sent and not yet answered. Checks that the
/// policy cuts it, and that it is gone before the policy is acknowledged, exactly when `cut`.
fn rulesChangeInFlight(dialing: bool, after_rules: []const u8, cut: bool) !void {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const registry = &b.h.shared.policies.registry;
    var after_rules_buf: [1024]u8 = undefined;
    var after_buf: [2048]u8 = undefined;
    // The same grant: only the rules change.
    const after = try policyText(&after_buf, 2, "limited", service.port, 1, try withPort(&after_rules_buf, after_rules, service.port));
    var buf: [4096]u8 = undefined;
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    if (dialing) {
        // The policy comes into force once the call is decided, before the service is dialed.
        var meanwhile: relay.ApplyMeanwhile = .{ .h = b.h, .cfg = after, .version = 2 };
        b.h.shared.test_service_dial = meanwhile.hook();
        defer b.h.shared.test_service_dial = null;
        try p.write(tags_call);
        const reply = try p.message(&buf);
        try meanwhile.join();
        if (cut) {
            try testing.expect(!std.mem.startsWith(u8, reply, "HTTP/1.1 200"));
            try expectNotDialed(&b, &service);
            try testing.expect(std.mem.find(u8, try b.lines(), "\"path\":\"/api/tags\",\"path_bytes\":9,\"verdict\":\"cut\",\"why\":\"rules-narrowed\"") != null);
        } else {
            try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply));
            try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
        }
    } else {
        service.stall.store(true, .release);
        defer service.stall.store(false, .release);
        try p.write(tags_call);
        try waitFor(&service.calls, 1);
        try b.h.apply(after, 3000);
        if (cut) {
            // Cut, and gone, before the policy was acknowledged.
            try testing.expectEqual(@as(usize, 0), registry.counts().live);
            try testing.expect(!std.mem.startsWith(u8, try p.message(&buf), "HTTP/1.1 200"));
            try testing.expect(std.mem.find(u8, try b.lines(), "\"way\":\"cut\",\"why\":\"rules-narrowed\"") != null);
        } else {
            try testing.expectEqual(@as(usize, 1), registry.counts().live);
            service.stall.store(false, .release);
            try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try p.message(&buf)));
        }
    }
    if (!cut) try testing.expect(std.mem.find(u8, try b.lines(), "\"verdict\":\"cut\"") == null);
}

fn runRulesChangeInFlightBoth(after_rules: []const u8, cut: bool) !void {
    const Run = struct {
        dialing: bool,
        after_rules: []const u8,
        cut: bool,
        err: ?anyerror = null,
        fn go(r: *@This()) void {
            rulesChangeInFlight(r.dialing, r.after_rules, r.cut) catch |err| {
                r.err = err;
            };
        }
    };
    var dial_run: Run = .{ .dialing = true, .after_rules = after_rules, .cut = cut };
    const th = try std.Thread.spawn(.{}, Run.go, .{&dial_run});
    var joined = false;
    defer if (!joined) th.join();
    const ans_res = rulesChangeInFlight(false, after_rules, cut);
    th.join();
    joined = true;
    try ans_res;
    if (dial_run.err) |err| return err;
}

test "a deny put in force cuts a call to a service being dialed and one being answered, before the policy is acknowledged" {
    const deny_tags = all_rule ++ ",{\"id\":\"no-tags\",\"action\":\"deny\",\"host\":\"\",\"service\":PORT,\"path_prefix\":\"/api/tags\"}";
    try runRulesChangeInFlightBoth(deny_tags, true);
}

test "All calls taken out cuts a call to a service being dialed and one being answered, before the policy is acknowledged" {
    const others_only = "{\"id\":\"version\",\"action\":\"allow\",\"host\":\"\",\"service\":PORT,\"path_prefix\":\"/api/version\"}";
    try runRulesChangeInFlightBoth(others_only, true);
}

test "rules widened, or narrowed only for other calls, cut neither a call being dialed nor one being answered" {
    const widened = all_rule ++ ",{\"id\":\"chat\",\"action\":\"allow\",\"host\":\"\",\"service\":PORT,\"path_prefix\":\"/api/chat\"}" ++
        ",{\"id\":\"no-pull\",\"action\":\"deny\",\"host\":\"\",\"service\":PORT,\"path_prefix\":\"/api/pull\"}";
    try runRulesChangeInFlightBoth(widened, false);
}

/// A revoke put in force once a call to a service is decided, before the service is dialed:
/// the check just before the dial cuts it, and the service is never dialed. `skip_gate` plants
/// the fault of a boundary that dials without that check.
fn revokeBeforeDial(skip_gate: bool) !void {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var rules_buf: [256]u8 = undefined;
    var cfg_buf: [1024]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    const all = try withPort(&rules_buf, all_rule, service.port);
    try b.open(try policyText(&cfg_buf, 1, "limited", service.port, 1, all));
    defer b.close();
    b.h.shared.policies.registry.test_gate_skipped = skip_gate;
    var revoke_buf: [1024]u8 = undefined;
    var meanwhile: relay.ApplyMeanwhile = .{ .h = b.h, .cfg = try policyText(&revoke_buf, 2, "limited", service.port, 0, all), .version = 2 };
    b.h.shared.test_service_dial = meanwhile.hook();
    var buf: [4096]u8 = undefined;
    const reply = try b.call(service.port, tags_call, &buf);
    try meanwhile.join();
    try testing.expect(!std.mem.startsWith(u8, reply, "HTTP/1.1 200"));
    try expectNotDialed(&b, &service);
    try testing.expect(std.mem.find(u8, try b.lines(), "\"verdict\":\"cut\",\"why\":\"grant-revoked\"") != null);
}

test "a revoke put in force between a call's decision and its dial is caught by the check before the dial: the service is never dialed" {
    try revokeBeforeDial(false);
}

test "planted: a boundary that dials a service without checking the grant again after the decision is caught" {
    if (revokeBeforeDial(true)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.TestUnexpectedResult => {},
        else => return err,
    }
}

test "a call no body could let through is refused before any of its body is read, whatever length it declares" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    // A boundary that waited for these bodies would answer nothing before its idle limit.
    b.h.shared.timeouts.idle_ms = 2000;
    var buf: [4096]u8 = undefined;
    const Case = struct { head: []const u8, why: []const u8 };
    for ([_]Case{
        .{ .head = "POST /api/pull HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1073741824\r\n\r\n", .why = "\"path\":\"/api/pull\",\"path_bytes\":9,\"verdict\":\"deny\",\"why\":\"denied-by-rule\",\"rule\":\"pull\"" },
        .{ .head = "POST /api/pull HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n", .why = "\"path\":\"/api/pull\",\"path_bytes\":9,\"verdict\":\"deny\",\"why\":\"denied-by-rule\",\"rule\":\"pull\"" },
        .{ .head = "POST /api/nothing HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1073741824\r\n\r\n", .why = "\"path\":\"/api/nothing\",\"path_bytes\":12,\"verdict\":\"deny\",\"why\":\"no-rule-allows\"" },
        .{ .head = "GET /api/tagsX HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1073741824\r\n\r\n", .why = "\"path\":\"/api/tagsX\",\"path_bytes\":10,\"verdict\":\"deny\",\"why\":\"no-rule-allows\"" },
    }) |k| {
        // Only the head is sent: the body it declares never is.
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(k.head);
        const reply = try p.message(&buf);
        testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 403")) catch |err| {
            std.debug.print("not refused at once: {s}\n", .{k.head});
            return err;
        };
        testing.expect(std.mem.find(u8, try b.lines(), k.why) != null) catch |err| {
            std.debug.print("not recorded as {s}\n", .{k.why});
            return err;
        };
    }
    try testing.expectEqual(@as(u32, 0), service.connects.load(.acquire));
    // A call a rule may let through by a field of its body is read whole first, and goes on.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, chatCall("llama3:8b", ""), &buf)));
    try waitNoBodies(b.h.shared);
}

test "a call whose rules read no field of its body goes on to the service before its body has come, its body passed on as it comes" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write("POST /api/anything HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\n");
    // Decided and on its way with none of its body read: the service is dialed.
    try waitFor(&service.connects, 1);
    try testing.expectEqual(@as(usize, 0), b.h.shared.service_bodies.held.load(.acquire));
    try p.write("{\"a\":\"bcd\"}");
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try p.message(&buf)));
    try testing.expect(std.mem.endsWith(u8, service.received(), "\r\n\r\n{\"a\":\"bcd\"}"));
}

/// Reads what `p` sends into `buf` until it holds `end`, or the connection ends. Returns it all.
fn readTo(p: relay.Peer, buf: []u8, end: []const u8) ![]const u8 {
    var have: usize = 0;
    while (std.mem.find(u8, buf[0..have], end) == null) {
        const n = try p.readSome(buf[have..]);
        if (n == 0) break;
        have += n;
    }
    return buf[0..have];
}

test "a service that answers before a call's body has all come is heard at once, and the body still goes to it" {
    var service: FakeService = .{ .early = .refuses };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    const refused = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 413 Content Too Large\r\nContent-Length: 3\r\n\r\nbig";
    var buf: [4096]u8 = undefined;
    // Twice: the connection carries the next call once the body has ended.
    for (1..3) |n| {
        try p.write("POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nstart");
        try testing.expectEqualStrings(refused, try readTo(p, &buf, "big"));
        try p.write(" - end");
        try waitFor(&service.calls, @intCast(n));
    }
    try testing.expect(std.mem.find(u8, try b.lines(), "\"status\":413") != null);
}

test "a service that answers 200 at once and streams its reply as the body comes gives the whole of it" {
    var service: FakeService = .{ .early = .echoes };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    var buf: [4096]u8 = undefined;
    for (1..3) |n| {
        try p.write("POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nstart");
        // The first piece is back before the second is sent.
        try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nstart\r\n", try readTo(p, &buf, "start\r\n"));
        try p.write(" - end");
        try testing.expectEqualStrings("6\r\n - end\r\n0\r\n\r\n", try readTo(p, &buf, "0\r\n\r\n"));
        try waitFor(&service.calls, @intCast(n));
    }
}

test "a service that refuses a body it does not read is heard though its buffer is full" {
    var service: FakeService = .{ .early = .refuses_and_closes };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    // A rule reads a field of the body: it is read whole, then sent in one piece, larger than all
    // the buffers on the way to the service hold.
    try b.openFor(&service, "limited", all_rule ++ no_x_rule);
    defer b.close();
    b.h.shared.timeouts.idle_ms = 2_000;
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    var head: [128]u8 = undefined;
    const body = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer testing.allocator.free(body);
    @memset(body, 'x');
    const start = "{\"model\":\"m\",\"pad\":\"";
    @memcpy(body[0..start.len], start);
    @memcpy(body[body.len - 2 ..], "\"}");
    try p.write(try std.fmt.bufPrint(&head, "POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{body.len}));
    try p.write(body);
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 413 Content Too Large\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbig", try readTo(p, &buf, "big"));
}

test "a service that answers first, closing, and reads on gets the whole body, however slowly the program sends it" {
    const body = try testing.allocator.alloc(u8, 3_000_000);
    defer testing.allocator.free(body);
    @memset(body, 'x');
    for ([_]FakeService.Early{ .answers_first, .answers_first_empty, .ends_its_writing }) |early| for ([_]usize{ 1_000, body.len }) |size| {
        var service: FakeService = .{ .early = early };
        try service.start();
        defer service.stop();
        var b: Bench = .{ .h = undefined };
        try b.openFor(&service, "limited", all_rule);
        defer b.close();
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        var head: [160]u8 = undefined;
        try p.write(try std.fmt.bufPrint(&head, "POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n", .{size}));
        try p.write(body[0 .. size / 2]);
        var buf: [4096]u8 = undefined;
        const end: []const u8 = switch (early) {
            .answers_first_empty => "\r\n\r\n",
            .answers_first, .ends_its_writing, .no, .refuses, .refuses_and_closes, .echoes, .hangs_up => "\r\n\r\nok",
        };
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try readTo(p, &buf, end)));
        // The whole reply is there, and the program takes its time.
        var pause: c.timespec = .{ .sec = 1, .nsec = 200 * std.time.ns_per_ms };
        if (size == 1_000) _ = c.nanosleep(&pause, null);
        try p.write(body[size / 2 .. size]);
        try waitFor(&service.calls, 1);
        try testing.expectEqual(size, service.taken.load(.acquire));
        try testing.expect(try p.ended());
    };
}

/// Waits until every call of `b` has ended.
fn waitEnded(b: *Bench) !void {
    const deadline = net.monotonicMs() + 3000;
    while (b.l.workers.active() > 0) {
        if (net.monotonicMs() >= deadline) return error.TimedOut;
        var ts: c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = c.nanosleep(&ts, null);
    }
}

test "a service that answered whole and is slow to read on gets the whole body, though its program left once it was sent, its reply read or not" {
    const body = try testing.allocator.alloc(u8, 3_000_000);
    defer testing.allocator.free(body);
    @memset(body, 'x');
    const Program = struct {
        fn run(p: relay.Peer, bytes: []const u8, reads: bool, got: *bool) void {
            defer net.close(p.fd);
            var head: [160]u8 = undefined;
            p.write(std.fmt.bufPrint(&head, "POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n", .{bytes.len}) catch return) catch return;
            p.write(bytes) catch return;
            if (!reads) return;
            var buf: [4096]u8 = undefined;
            const reply = readTo(p, &buf, "\r\n\r\nok") catch return;
            got.* = std.mem.endsWith(u8, reply, "\r\n\r\nok");
        }
    };
    // Read by the program or not. Its reply not read, the body was read whole for a rule, and its
    // program is gone before the service answers.
    const start = "{\"model\":\"m\",\"pad\":\"";
    @memcpy(body[0..start.len], start);
    @memcpy(body[body.len - 2 ..], "\"}");
    for ([_]bool{ true, false }) |reads| {
        var service: FakeService = .{ .early = .answers_first, .pause_ms = if (reads) 2_500 else 100, .thinks_ms = if (reads) 0 else 200 };
        try service.start();
        defer service.stop();
        var b: Bench = .{ .h = undefined };
        try b.openFor(&service, "limited", if (reads) all_rule else all_rule ++ no_x_rule);
        defer b.close();
        var got = false;
        const th = try std.Thread.spawn(.{}, Program.run, .{ try b.connect(service.port), body, reads, &got });
        th.join();
        try testing.expectEqual(reads, got);
        try waitFor(&service.calls, 1);
        try testing.expectEqual(body.len, service.taken.load(.acquire));
    }
}

test "a service that answers, says it closes, and neither reads nor closes holds a call only while its program stays" {
    var service: FakeService = .{ .early = .refuses_and_closes };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    b.h.shared.timeouts.idle_ms = 60_000;
    const p = try b.connect(service.port);
    try net.setNonBlocking(p.fd);
    try p.write("POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100000000\r\n\r\n");
    // As much of the body as every buffer on the way takes.
    const piece: [16 * 1024]u8 = @splat('x');
    var last = net.monotonicMs();
    while (net.monotonicMs() - last < 150) {
        if (c.send(p.fd, &piece, piece.len, 0) > 0) last = net.monotonicMs();
    }
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 413", statusOf(try readTo(p, &buf, "big")));
    try testing.expectEqual(@as(usize, 1), b.l.workers.active());
    net.close(p.fd);
    try waitEnded(&b);
}

test "a service that closes in the middle of a call's body, with no reply, is told as such" {
    var service: FakeService = .{ .early = .hangs_up };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write("POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1000000\r\n\r\nstart");
    var buf: [4096]u8 = undefined;
    const got = try readTo(p, &buf, "before it replied.\n");
    try testing.expectEqualStrings("HTTP/1.1 502", statusOf(got));
    try testing.expect(std.mem.find(u8, try b.lines(), "service-closed-before-reply") != null);
}

test "a program that leaves in the middle of its call's body ends the call at the service, though a reply is on its way" {
    var service: FakeService = .{ .early = .echoes };
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", all_rule);
    defer b.close();
    b.h.shared.timeouts.idle_ms = 60_000;
    const p = try b.connect(service.port);
    try p.write("POST /api/blobs HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nstart");
    var buf: [4096]u8 = undefined;
    _ = try readTo(p, &buf, "start\r\n");
    net.close(p.fd);
    try waitNoBodies(b.h.shared);
    // The service's side is closed with it: its thread ends, and no call was whole.
    for (service.conns[0..service.conns_n]) |t| t.join();
    service.conns_n = 0;
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
}

test "bodies read whole for their fields count against what a computer's calls may hold at once, and past it a body's fields are unclear" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    // A body longer than one read: what came with its head is not enough to read it whole.
    const pad_len = 300 * 1024;
    const body = try testing.allocator.alloc(u8, pad_len + 64);
    defer testing.allocator.free(body);
    const prefix = "{\"model\":\"x-cloud\",\"pad\":\"";
    @memcpy(body[0..prefix.len], prefix);
    @memset(body[prefix.len..][0..pad_len], 'a');
    @memcpy(body[prefix.len + pad_len ..][0..2], "\"}");
    const body_len = prefix.len + pad_len + 2;
    var head_buf: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "POST /api/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{body_len});
    const request = try std.mem.concat(testing.allocator, u8, &.{ head, body[0..body_len] });
    defer testing.allocator.free(request);
    var buf: [4096]u8 = undefined;
    // Within the bound: read whole, the model named, and denied by the rule that names it.
    try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(service.port, request, &buf)));
    try testing.expect(std.mem.find(u8, try b.lines(), "\"rule\":\"cloud\",\"rule_version\":1,\"field\":\"model\",\"value\":\"x-cloud\"") != null);
    // Past it: not read whole, the model unclear, and denied all the same.
    b.h.shared.service_bodies.max = 1024;
    try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(service.port, request, &buf)));
    try testing.expect(std.mem.find(u8, try b.lines(), "\"rule\":\"cloud\",\"rule_version\":1,\"field\":\"model\",\"value\":null") != null);
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    try waitNoBodies(b.h.shared);
}

const show_body = "{\"model\":\"llama\"}";
const show_call = "POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\n" ++ show_body;

/// The key of `show_call` held on `port` under grant `grant`.
fn showKey(port: u16, grant: u64) hold.Key {
    var begun = hold.Fingerprint.Begun.ofService(port, grant, "POST", "/api/show");
    return begun.finish(hold.bodyHash(show_body)).key;
}

/// Sends `show_call`, waits until it is held, answers it `given` on line `gen`, and returns
/// the status of what came back.
fn holdAndAnswer(b: *Bench, port: u16, key: hold.Key, gen: u32, given: hold.Answer, buf: []u8) ![]const u8 {
    const p = try b.connect(port);
    defer net.close(p.fd);
    try p.write(show_call);
    try waitParked(b.h, 1);
    _ = try b.h.shared.holds.answer(.{ .key = key, .gen = gen, .answer = given, .version = b.h.shared.policies.registry.ruleVersion() });
    return statusOf(try p.message(buf));
}

test "a held call's yes is kept for its next exact copy when its fact cannot be written, and spent only once the fact is written" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    var buf: [4096]u8 = undefined;
    // The record takes no line once the call is held.
    const unwritable = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c.mode_t, 0));
    try testing.expect(unwritable >= 0);
    defer _ = c.close(unwritable);
    const p = try b.connect(service.port);
    defer net.close(p.fd);
    try p.write(show_call);
    try waitParked(b.h, 1);
    const kept = b.h.record.fd;
    b.h.record.fd = unwritable;
    _ = try b.h.shared.holds.answer(.{ .key = showKey(service.port, 1), .gen = 1, .answer = .once, .version = 1 });
    const refused = try p.message(&buf);
    b.h.record.fd = kept;
    try testing.expectEqualStrings("HTTP/1.1 503", statusOf(refused));
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
    // The next exact copy goes on with that yes, without asking again.
    try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(service.port, show_call, &buf)));
    try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
    try testing.expectEqual(@as(usize, 0), b.h.shared.holds.counts().parked);
}

test "a yes kept for the next copy of a held call is a yes under its grant: once the port is revoked and granted again, that copy is held again" {
    const port = blk: {
        const free = try net.listenTcp(net.Address.loopback(0));
        defer net.close(free);
        break :blk net.boundPort(free);
    };
    var rules_buf: [2048]u8 = undefined;
    const rules_json = try withPort(&rules_buf, local_rules, port);
    var cfg_buf: [4096]u8 = undefined;
    var b: Bench = .{ .h = undefined };
    // Granted, and nothing listens yet: a call your yes let go goes nowhere, and its yes is kept.
    try b.open(try policyText(&cfg_buf, 1, "limited", port, 1, rules_json));
    defer b.close();
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 502", try holdAndAnswer(&b, port, showKey(port, 1), 1, .once, &buf));
    // Under the same grant, the next copy goes on with it.
    {
        var service: FakeService = .{ .port = port };
        try service.start();
        defer service.stop();
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try b.call(port, show_call, &buf)));
        try testing.expectEqual(@as(u32, 1), service.calls.load(.acquire));
    }
    // Another yes kept, then the port revoked and granted again.
    try testing.expectEqualStrings("HTTP/1.1 502", try holdAndAnswer(&b, port, showKey(port, 1), 2, .once, &buf));
    try b.h.apply(try policyText(&cfg_buf, 3, "limited", port, 3, rules_json), 3000);
    var service: FakeService = .{ .port = port };
    try service.start();
    defer service.stop();
    // The copy is held again, and goes nowhere on the yes given under the old grant.
    try testing.expectEqualStrings("HTTP/1.1 403", try holdAndAnswer(&b, port, showKey(port, 3), 3, .deny, &buf));
    try testing.expectEqual(@as(u32, 0), service.calls.load(.acquire));
}

test "a yes given after a restart is spent by the rule that decides its call, so taking the rule away asks again" {
    const tags = "GET /api/tags HTTP/1.1\r\nHost: localhost\r\n\r\n";
    for ([_]struct { rule: []const u8, call: []const u8, reaches: bool }{
        .{ .rule =
        \\{"id":"r","action":"allow","host":"","service":PORT,"path_prefix":"/api/tags"}
        , .call = tags, .reaches = true },
        .{ .rule =
        \\{"id":"r","action":"deny","host":"","service":PORT,"path_prefix":"/api/tags"}
        , .call = tags, .reaches = false },
        // Its body is read whole for the rule's field.
        .{ .rule =
        \\{"id":"r","action":"allow","host":"","service":PORT,"path_prefix":"/api/show","field":{"key":"model","op":"equals","values":["llama"]}}
        , .call = show_call, .reaches = true },
        .{ .rule =
        \\{"id":"a","action":"allow","host":"","service":PORT},{"id":"r","action":"deny","host":"","service":PORT,"path_prefix":"/api/show","field":{"key":"model","op":"equals","values":["llama"]}}
        , .call = show_call, .reaches = false },
    }) |k| {
        var service: FakeService = .{};
        try service.start();
        defer service.stop();
        var b: Bench = .{ .h = undefined };
        try b.openFor(&service, "limited", k.rule);
        defer b.close();
        var begun = hold.Fingerprint.Begun.ofService(service.port, 1, "GET", "/api/tags");
        const key = if (k.call.ptr == show_call.ptr) showKey(service.port, 1) else begun.finish(hold.bodyHash("")).key;
        _ = try b.h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
        var buf: [4096]u8 = undefined;
        try testing.expectEqualStrings(if (k.reaches) "HTTP/1.1 200" else "HTTP/1.1 403", statusOf(try b.call(service.port, k.call, &buf)));
        try testing.expect(b.h.shared.holds.spentYes(key, 1));
        var rules_buf: [512]u8 = undefined;
        var cfg_buf: [1024]u8 = undefined;
        const held = try withPort(&rules_buf,
            \\{"id":"all","action":"hold","host":"","service":PORT}
        , service.port);
        try b.h.apply(try policyText(&cfg_buf, 2, "limited", service.port, 1, held), 2000);
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(k.call);
        try waitParked(b.h, 1);
        b.h.shared.holds.endAll();
    }
}

test "a program that ends its side once its call is sent still gets the whole reply, held or not" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    var buf: [4096]u8 = undefined;
    {
        // The service answers only once the boundary has read the program's end.
        service.stall.store(true, .release);
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(tags_call);
        try testing.expectEqual(@as(c_int, 0), c.shutdown(p.fd, c.SHUT.WR));
        try waitFor(&service.calls, 1);
        service.stall.store(false, .release);
        const reply = try p.message(&buf);
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply));
        try testing.expect(std.mem.endsWith(u8, reply, "{\"ok\":true}"));
    }
    {
        // Held for your answer with the program's side ended: still held, and answered.
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(show_call);
        try testing.expectEqual(@as(c_int, 0), c.shutdown(p.fd, c.SHUT.WR));
        try waitParked(b.h, 1);
        _ = try b.h.shared.holds.answer(.{ .key = showKey(service.port, 1), .gen = 1, .answer = .once, .version = 1 });
        const reply = try p.message(&buf);
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(reply));
        try testing.expect(std.mem.endsWith(u8, reply, "{\"ok\":true}"));
    }
    try testing.expectEqual(@as(u32, 2), service.calls.load(.acquire));
}

test "service readBody refunds unused reservation across many small reads and bounds initial slice" {
    var service: FakeService = .{};
    try service.start();
    defer service.stop();
    var b: Bench = .{ .h = undefined };
    try b.openFor(&service, "limited", local_rules);
    defer b.close();
    // Tight service_bodies.max smaller than one 64 KiB read buffer: small reads must refund unused reservation.
    b.h.shared.service_bodies.max = 128;
    const body = "{\"model\":\"llama3:8b\"}";
    var head_buf: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "POST /api/chat HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n", .{ service.port, body.len });
    {
        const p = try b.connect(service.port);
        defer net.close(p.fd);
        try p.write(head);
        // Drip body 4 bytes at a time across multiple reads: without refunding unused reserved bytes,
        // read #2 would exhaust service_bodies.max=128.
        var at: usize = 0;
        while (at < body.len) {
            const end = @min(at + 4, body.len);
            try p.write(body[at..end]);
            var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
            _ = c.nanosleep(&ts, null);
            at = end;
        }
        var reply_buf: [4096]u8 = undefined;
        try testing.expectEqualStrings("HTTP/1.1 200", statusOf(try p.message(&reply_buf)));
    }
    // Initial slice larger than service_bodies.max is NOT read whole (field becomes unclear -> denied).
    b.h.shared.service_bodies.max = 8;
    var req_buf: [512]u8 = undefined;
    const full = try std.fmt.bufPrint(&req_buf, "{s}{s}", .{ head, body });
    var reply_buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 403", statusOf(try b.call(service.port, full, &reply_buf)));
    try waitNoBodies(b.h.shared);
}

/// A connection of the channel whose call's body is read on its own, the program's side held by
/// the test.
const BodyBench = struct {
    ch: Channel,
    program: net.Fd,

    fn open(shared: *relay.Shared) !BodyBench {
        var pair: [2]net.Fd = undefined;
        if (!net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair)) return error.NoSocket;
        try net.setNonBlocking(pair[0]);
        const bbuf = try testing.allocator.alloc(u8, read_max);
        return .{ .ch = .{ .shared = shared, .id = 1, .client = .{ .fd = pair[0] }, .cancel = -1, .port = 1, .bbuf = bbuf, .share = .{ .room = &shared.service_bodies } }, .program = pair[1] };
    }

    fn endProgram(b: *BodyBench) void {
        if (b.program >= 0) net.close(b.program);
        b.program = -1;
    }

    fn close(b: *BodyBench) void {
        b.endProgram();
        b.ch.leave();
    }

    /// `open`, with `len` bytes of a call's body come with its head.
    fn openWith(shared: *relay.Shared, len: usize) !BodyBench {
        var b = try open(shared);
        errdefer b.close();
        b.ch.cbuf = try testing.allocator.alloc(u8, len);
        @memset(b.ch.cbuf, 'a');
        b.ch.clen = len;
        return b;
    }

    /// A call that declares `len` bytes of body.
    fn requestOf(comptime len: usize) !http1.Request {
        const head = std.fmt.comptimePrint("POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{len});
        var request: http1.Request = undefined;
        try request.parseAnyHost(head);
        return request;
    }

    /// Reads the body of a call that declares `len` bytes of it, none of which came with its head.
    fn read(b: *BodyBench, comptime len: usize) !bool {
        const request = try requestOf(len);
        return b.ch.readBody(&request, 0, fields.read_max);
    }
};

test "a call whose body stopped coming holds no room another call's body needs, from its last read on" {
    const h = try relay.Harness.create("{\"computer\":\"c1\",\"mode\":\"open\",\"roots\":\"r\"}", null);
    defer h.destroy();
    h.shared.service_bodies.max = 128;
    const body: [100]u8 = @splat('a');
    for ([_]bool{ true, false }) |leaves| {
        // The program leaves, or sends nothing for as long as a read waits. Its call has not ended.
        var ended = try BodyBench.open(h.shared);
        defer ended.close();
        if (leaves) ended.endProgram();
        h.shared.timeouts.idle_ms = if (leaves) 5000 else 1;
        try testing.expectError(if (leaves) error.Closed else error.TimedOut, ended.read(body.len));
        try testing.expectEqual(@as(usize, 0), h.shared.service_bodies.held.load(.acquire));
        // Meanwhile another call's body is read whole, as one held for your answer must be.
        var other = try BodyBench.open(h.shared);
        defer other.close();
        const p: relay.Peer = .{ .fd = other.program };
        try p.write(&body);
        h.shared.timeouts.idle_ms = 5000;
        try testing.expect(try other.read(body.len));
    }
}

test "a body that does not fit takes no room, even for a moment, from one that does" {
    const h = try relay.Harness.create("{\"computer\":\"c1\",\"mode\":\"open\",\"roots\":\"r\"}", null);
    defer h.destroy();
    h.shared.service_bodies.max = 128;
    const TooLarge = struct {
        b: BodyBench,
        request: http1.Request,
        stop: std.atomic.Value(bool) = .init(false),
        fitted: bool = false,
        fn run(t: *@This()) void {
            while (!t.stop.load(.acquire)) if (t.b.ch.readBody(&t.request, 0, fields.read_max) catch true) {
                t.fitted = true;
            };
        }
    };
    var others: [2]TooLarge = undefined;
    for (&others) |*o| o.* = .{ .request = try BodyBench.requestOf(129), .b = try .openWith(h.shared, 129) };
    defer for (&others) |*o| o.b.close();
    var b: BodyBench = try .openWith(h.shared, 128);
    defer b.close();
    const request = try BodyBench.requestOf(128);
    var threads: [others.len]std.Thread = undefined;
    for (&threads, &others) |*t, *o| t.* = try std.Thread.spawn(.{}, TooLarge.run, .{o});
    var refused: usize = 0;
    for (0..200_000) |_| {
        if (!(b.ch.readBody(&request, 0, fields.read_max) catch false)) refused += 1;
        b.ch.dropBody();
    }
    for (&others) |*o| o.stop.store(true, .release);
    for (threads) |t| t.join();
    try testing.expectEqual(@as(usize, 0), refused);
    for (&others) |*o| try testing.expect(!o.fitted);
}

test "what a program that left sent past its call stays in its socket, for the next call to be read from" {
    const h = try relay.Harness.create("{\"computer\":\"c1\",\"mode\":\"open\",\"roots\":\"r\"}", null);
    defer h.destroy();
    var b = try BodyBench.open(h.shared);
    defer b.close();
    // As much as a Unix socket of Linux holds: one of a Mac holds 8 KiB unless it is told.
    const size: c_int = 212_992;
    for ([_]net.Fd{ b.program, b.ch.client.fd }) |fd| {
        for ([_]c_int{ c.SO.SNDBUF, c.SO.RCVBUF }) |which| {
            if (c.setsockopt(fd, c.SOL.SOCKET, @intCast(which), &size, @sizeOf(c_int)) != 0) return error.NoBuffer;
        }
    }
    b.ch.cbuf = try testing.allocator.alloc(u8, http1.head_max + read_max);
    const head = "POST /x HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\n";
    var request: http1.Request = undefined;
    try request.parseAnyHost(head);
    try testing.expect(!try b.ch.readBody(&request, 0, 0));
    // The last of the body and far more than the start of a next call, then it leaves.
    const sent = try testing.allocator.alloc(u8, 10 + 140_000);
    defer testing.allocator.free(sent);
    @memset(sent, 'x');
    try (relay.Peer{ .fd = b.program }).write(sent);
    b.endProgram();
    var last: std.ArrayList(u8) = .empty;
    defer last.deinit(testing.allocator);
    try b.ch.takeLast(&last);
    try testing.expectEqual(@as(usize, 10), last.items.len);
    // What came past it is copied to where the next call's head is read.
    try testing.expect(b.ch.left.items.len <= b.ch.cbuf.len);
    b.ch.startNext();
    try testing.expectEqual(b.ch.left.items.len, b.ch.clen);
}

test "a call whose body came with its head reaches a service slow to take it, though its program left meanwhile" {
    const h = try relay.Harness.create("{\"computer\":\"c1\",\"mode\":\"open\",\"roots\":\"r\"}", null);
    defer h.destroy();
    const head = "POST /api/show HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\n";
    const body = "0123456789";
    // How much of the body came with the head: the rest is in the program's socket as it leaves.
    for ([_]usize{ body.len, 4 }) |with_head| {
        var b = try BodyBench.open(h.shared);
        defer b.close();
        var pair: [2]net.Fd = undefined;
        if (!net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair)) return error.NoSocket;
        try net.setNonBlocking(pair[0]);
        b.ch.upstream = .{ .fd = pair[0] };
        var service: net.Stream = .{ .fd = pair[1] };
        defer net.close(service.fd);
        // The service still has bytes of the call before to take: its socket is full.
        const filler: [4096]u8 = @splat('-');
        var before: usize = 0;
        while (Channel.send(&b.ch.upstream, &filler)) |n| {
            if (n == 0) break;
            before += n;
        }
        b.ch.cbuf = try testing.allocator.alloc(u8, read_max);
        b.ch.ubuf = try testing.allocator.alloc(u8, read_max);
        @memcpy(b.ch.cbuf[0..with_head], body[0..with_head]);
        b.ch.clen = with_head;
        const p: relay.Peer = .{ .fd = b.program };
        try p.write(body[with_head..]);
        b.endProgram();
        var request: http1.Request = undefined;
        try request.parseAnyHost(head);
        try testing.expect(!try b.ch.readBody(&request, 0, 0));
        const Call = struct {
            fn run(ch: *Channel, passed: *?Channel.Passed) void {
                passed.* = ch.passCall(head, false) catch null;
                _ = c.shutdown(ch.upstream.fd, c.SHUT.WR);
            }
        };
        var passed: ?Channel.Passed = null;
        const th = try std.Thread.spawn(.{}, Call.run, .{ &b.ch, &passed });
        defer th.join();
        // Longer than the program goes unlooked at.
        var ts: c.timespec = .{ .sec = 0, .nsec = 4 * Channel.look_ms * std.time.ns_per_ms };
        _ = c.nanosleep(&ts, null);
        var buf: [4096]u8 = undefined;
        while (before > 0) before -= try service.read(buf[0..@min(buf.len, before)], 3000);
        var got: usize = 0;
        while (got < head.len + body.len) {
            const n = try service.read(buf[got..], 3000);
            if (n == 0) break;
            got += n;
        }
        try testing.expectEqualStrings(head ++ body, buf[0..got]);
        try service.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", 3000);
    }
}
