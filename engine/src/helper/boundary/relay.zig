//! The boundary: what is done with each connection a computer opens
//! (`ending-the-encrypted-connection`, `network-modes`, `secret-placeholder`, `secret-values`).
//!
//! A connection arrives with the address the computer asked for. The boundary reads the first
//! TLS message, which names the host, and decides: refuse, pass unread, or end the encrypted
//! connection. To end it, it first reaches the host itself, at the address it finds for the
//! name, and checks the host's certificate against its own roots. Only then does it answer the
//! program, with a certificate it makes for that name. Between the two it reads HTTP/1.1
//! strictly: each request must name the connection's host, a placeholder is swapped in its
//! declared places, the body passes as it came, and the reply is searched for the values that
//! were sent before any of it goes on.
//!
//! Everything it sees is a line of the record. No line holds a value.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const net = @import("net.zig");
const egress = @import("egress.zig");
const dns = @import("dns.zig");
const host_trust = @import("host_trust.zig");
const tls = @import("tls.zig");
const config = @import("config.zig");
const policy = @import("policy.zig");
const mint = @import("mint.zig");
const clienthello = @import("clienthello.zig");
const http1 = @import("http1.zig");
const swap = @import("swap.zig");
const match = @import("match.zig");
const redact = @import("redact.zig");
const guard = @import("guard.zig");
const decode = @import("decode.zig");
const stored = @import("stored.zig");
const model = @import("model.zig");
const ws = @import("ws.zig");
const rec = @import("record.zig");
const escaped = @import("escaped.zig");
const hold = @import("hold.zig");
const refusal = @import("refusal.zig");
const rules = @import("rules.zig");
const host_names = @import("names.zig");
const placeholders = @import("placeholders.zig");
const keys = @import("keys.zig");

/// Limits on each phase of a connection, in milliseconds on the monotonic clock.
pub const Timeouts = struct {
    handshake_ms: i32 = 10_000,
    connect_ms: i32 = 10_000,
    /// Total time for the program to finish sending one request head (after the handshake for
    /// the first request, or after the first byte arrives on a keep-alive connection).
    request_head_ms: i32 = 15_000,
    /// Total time for the host to finish sending its reply head after the request is sent.
    response_header_ms: i32 = 300_000,
    /// How long the program may take to send the body of a request read whole before it is sent,
    /// while the computer's connections keep more than half of what they may (`Shared.kept`).
    slow_body_ms: i32 = 30_000,
    /// Idle limit between keep-alive requests, during streaming bodies, and on a tunnel one side of
    /// which ended.
    idle_ms: i32 = 2 * std.time.ms_per_min,
    /// Idle limit of a WebSocket and of a connection passed unread while both its sides are open: a
    /// shell, a database's client or a chat may say nothing for long, and is not opened again by itself.
    tunnel_idle_ms: i32 = 2 * std.time.ms_per_hour,
};
const read_max = 64 * 1024;
/// What a request's body may decode to, for reading. Past it the body is forwarded unread.
const request_decode_max = 256 * 1024 * 1024;
/// What a reply's body may decode to, for searching. Past it the reply is cut.
const reply_decode_max = 1024 * 1024 * 1024;
/// How much of a compressed reply may be held while its end could start a value.
const held_max = 1024 * 1024;
/// What a reply held whole may decode to for a value in it to be replaced. Past it the reply is
/// cut.
const held_decode_max = 16 * 1024 * 1024;
/// What a limited computer's request to a model host may hold, read whole before it is sent.
const request_hold_max = 32 * 1024 * 1024;
/// Bounds for in-place `permessage-deflate` WebSocket message decoding (`ending-the-encrypted-connection-v2`).
const ws_decode_max = 16 * 1024 * 1024;
/// How much of a WebSocket may wait: of a compressed message until it is searched, and of what came
/// as it is behind the bytes a value could start in.
const ws_hold_max = 4 * 1024 * 1024;

/// What a computer's connections may keep at once of what they hold back before it goes on:
/// requests read whole before they are sent, compressed replies and WebSocket messages searched
/// before they are forwarded. It fits eight requests of the largest kind a provider takes, 32 MB,
/// at the same moment, or over a hundred of the size of a full context.
const kept_max_default = 256 * 1024 * 1024;

/// How many bytes a computer's connections hold at once, and the most they may.
pub const Room = struct {
    held: std.atomic.Value(usize) = .init(0),
    max: usize,
};

/// What one connection counts against a `Room`; with none, any count fits.
pub const Share = struct {
    room: ?*Room,
    n: usize = 0,

    /// Counts `n` more bytes. False, counting nothing, when they do not fit.
    pub fn add(s: *Share, n: usize) bool {
        if (n == 0) return true;
        const room = s.room orelse return true;
        // Never counted before it is known to fit: another connection would find room taken that
        // nothing holds.
        var held = room.held.load(.monotonic);
        while (n <= room.max -| held) {
            held = room.held.cmpxchgWeak(held, held + n, .monotonic, .monotonic) orelse {
                s.n += n;
                return true;
            };
        }
        return false;
    }

    /// Counts `n` bytes in all, whatever was counted before.
    fn set(s: *Share, n: usize) bool {
        if (n > s.n) return s.add(n - s.n);
        s.give(s.n - n);
        return true;
    }

    /// Gives back `n` of the bytes counted.
    pub fn give(s: *Share, n: usize) void {
        s.n -= n;
        if (s.room) |room| _ = room.held.fetchSub(n, .release);
    }

    pub fn drop(s: *Share) void {
        s.give(s.n);
    }
};

const HostSet = struct {
    host: []const u8,
    set: match.Set,
    /// The name of the secret each part searched for belongs to, in the set's order.
    names: []const []const u8,
    /// False once a newer policy detached a value of the set: the set is freed and its values
    /// wiped, and no connection reaches the host by this policy.
    live: bool = true,
};

const Leaf = struct { host: []u8, der: []u8, made: i64, used_seq: u64 };
/// Maximum DER length of a minted host leaf certificate (ECDSA P-256 + <=253B DNS SAN).
pub const leaf_der_max = 2048;
/// Maximum number of host leaf certificates kept in memory at once.
pub const leaves_max: usize = 1024;
/// How long a computer's authority (`ending-the-encrypted-connection-v3`, B19) and the certificates it
/// signs last. The authority is made anew at each start of the computer, and a program keeps the one
/// it read when it started, so it lasts longer than any computer stays up. A leaf is renewed a week
/// before it ends.
pub const authority_days: u32 = 3650;
const leaf_days = 14;
const leaf_used_days = leaf_days - 7;

/// Whether a cached host leaf minted at `made` is still valid at wall-clock time `now`:
/// not past its rotation window, and not future-dated after a wall-clock rollback (`mint.makeLeaf`
/// sets `NotBefore` at least 24 h before `made`, so requiring `now >= made - 12h` keeps a 12-hour
/// margin).
fn leafFresh(made: i64, now: i64) bool {
    return now >= made - 12 * 3600 and now - made < leaf_used_days * 86400;
}

/// One policy, with what the boundary works out of it: the search of each host a secret goes
/// to, every placeholder, every value. Each connection holds the one it was decided by, and
/// reads only it; it is freed, its values wiped, once a newer one is in force and the last
/// connection that holds it has left.
pub const Applied = struct {
    gpa: std.mem.Allocator,
    cfg: config.Config,
    host_sets: []HostSet = &.{},
    /// Every placeholder Ravine gave any computer, to note where one is seen.
    placeholders: ?match.Set = null,
    /// Every value of this policy, for the record's last search.
    values: ?match.Set = null,
    refs: std.atomic.Value(usize) = .init(1),
    /// Guards `host_sets` against `wipeDetached`, which may run while a connection this policy
    /// still decides looks up its host's search.
    sets_mutex: c.pthread_mutex_t = .{},

    pub const InitError = error{ OutOfMemory, BadSecrets };

    /// Takes `cfg` over, even when it fails: its values are then wiped and freed.
    pub fn create(gpa: std.mem.Allocator, cfg: config.Config) InitError!*Applied {
        var owned = cfg;
        swap.validate(owned.secrets) catch {
            owned.deinit();
            return error.BadSecrets;
        };
        const self = gpa.create(Applied) catch {
            owned.deinit();
            return error.OutOfMemory;
        };
        self.* = .{ .gpa = gpa, .cfg = owned };
        self.buildSets() catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    fn acquire(self: *Applied) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Applied) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    fn destroy(self: *Applied) void {
        const gpa = self.gpa;
        for (self.host_sets) |*hs| {
            if (!hs.live) continue;
            hs.set.deinit(gpa);
            gpa.free(hs.names);
        }
        gpa.free(self.host_sets);
        if (self.placeholders) |*s| s.deinit(gpa);
        if (self.values) |*s| s.deinit(gpa);
        self.cfg.deinit();
        gpa.destroy(self);
    }

    /// The policy `p` points into.
    fn of(p: *const config.Config) *Applied {
        return @constCast(@as(*const Applied, @fieldParentPtr("cfg", p)));
    }

    fn valuesSet(self: *const Applied) ?*const match.Set {
        return if (self.values) |*v| v else null;
    }

    /// What replaces a value in a reply: the placeholder when it has the value's length, so the
    /// program reads back what it holds; otherwise as many `*`.
    fn maskFor(a: std.mem.Allocator, secret: swap.Secret, from: usize) ![]const u8 {
        if (secret.placeholder.len == secret.value.len) return secret.placeholder[from..];
        const m = try a.alloc(u8, secret.value.len - from);
        @memset(m, '*');
        return m;
    }

    fn buildSets(self: *Applied) InitError!void {
        const cfg = &self.cfg;
        const gpa = self.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // One set per host a secret of this computer goes to.
        var sets: std.ArrayList(HostSet) = .empty;
        errdefer {
            for (sets.items) |*hs| {
                hs.set.deinit(gpa);
                gpa.free(hs.names);
            }
            sets.deinit(gpa);
        }
        var all: std.ArrayList(match.SecretIn) = .empty;
        var phs: std.ArrayList(match.SecretIn) = .empty;
        for (cfg.secrets) |secret| {
            if (secret.placeholder.len >= 8) try phs.append(a, .{ .value = secret.placeholder, .mask = secret.placeholder });
            if (!cfg.holds(secret)) continue;
            try all.append(a, .{ .value = secret.value, .mask = try maskFor(a, secret, 0) });
            for (secret.hosts) |host| {
                const known = for (sets.items) |hs| {
                    if (std.ascii.eqlIgnoreCase(hs.host, host)) break true;
                } else false;
                if (known) continue;
                var ins: std.ArrayList(match.SecretIn) = .empty;
                var names: std.ArrayList([]const u8) = .empty;
                errdefer names.deinit(gpa);
                for (cfg.secrets, 0..) |other, oi| {
                    if (!cfg.holds(other)) continue;
                    if (!config.Config.inList(other.hosts, host)) continue;
                    // The parts nothing in the computer knows. In `runs`, none of what the
                    // secret's kind makes public, nor of what its placeholder shares with it: a run
                    // that holds some of it answers guesses. In `whole` only the whole value
                    // matches, and no guess is answered.
                    var parts_buf: [keys.parts_max]keys.Part = undefined;
                    const parts = switch (cfg.removal) {
                        .runs => keys.parts(other.value, swap.knownPrefix(other, cfg.known_prefix[oi]), &parts_buf),
                        .whole => one: {
                            parts_buf[0] = .{ .start = @min(cfg.known_prefix[oi], other.value.len), .end = other.value.len };
                            break :one parts_buf[0..1];
                        },
                    };
                    for (parts, 0..) |part, pi| {
                        const mask = try maskFor(a, other, part.start);
                        try ins.append(a, .{
                            .value = other.value[part.start..part.end],
                            .mask = mask[0 .. part.end - part.start],
                            .public = if (pi == 0) other.value[0..part.start] else "",
                        });
                        try names.append(gpa, other.name);
                    }
                }
                var set = match.Set.init(gpa, ins.items, .{ .mode = cfg.removal, .window = cfg.window }) catch return error.BadSecrets;
                errdefer set.deinit(gpa);
                const owned_names = try names.toOwnedSlice(gpa);
                sets.append(gpa, .{ .host = host, .set = set, .names = owned_names }) catch {
                    gpa.free(owned_names);
                    return error.OutOfMemory;
                };
            }
        }
        self.host_sets = try sets.toOwnedSlice(gpa);
        if (all.items.len > 0) self.values = match.Set.init(gpa, all.items, .{ .mode = .runs }) catch return error.BadSecrets;
        // A placeholder is noted whole. One whose start comes again in it cannot be followed, and
        // is left out of the search of bodies.
        if (phs.items.len > 0) self.placeholders = match.Set.init(gpa, phs.items, .{ .mode = .whole }) catch null;
    }

    fn setFor(self: *Applied, host: []const u8) ?*const HostSet {
        _ = c.pthread_mutex_lock(&self.sets_mutex);
        defer _ = c.pthread_mutex_unlock(&self.sets_mutex);
        for (self.host_sets) |*hs| {
            if (hs.live and std.ascii.eqlIgnoreCase(hs.host, host)) return hs;
        }
        return null;
    }

    /// Once `next` is in force and every connection it cut has left: wipes each value of this
    /// older policy that `next` no longer gives to any host, and the searches that hold it. A
    /// connection still holding this policy holds only values `next` gives unchanged to its host
    /// (`policy.stillAllows`), so none of them reads what is wiped. Called again for each newer
    /// policy for as long as a connection holds this one.
    fn wipeDetached(self: *Applied, next: *const config.Config) void {
        const gpa = self.gpa;
        for (self.cfg.secrets) |s| {
            if (!self.cfg.holds(s)) continue;
            const held: policy.Held = .{ .name = s.name, .digest = policy.digestOf(s) };
            const kept = for (s.hosts) |host| {
                if (policy.gives(next, host, held)) break true;
            } else false;
            if (kept) continue;
            _ = c.pthread_mutex_lock(&self.sets_mutex);
            defer _ = c.pthread_mutex_unlock(&self.sets_mutex);
            for (self.host_sets) |*hs| {
                if (!hs.live) continue;
                const holds_it = for (hs.names) |n| {
                    if (std.mem.eql(u8, n, s.name)) break true;
                } else false;
                if (!holds_it) continue;
                hs.set.deinit(gpa);
                gpa.free(hs.names);
                hs.live = false;
            }
            std.crypto.secureZero(u8, @constCast(s.value));
        }
        // The record searches with `next`'s values from now on.
        if (self.values) |*v| v.deinit(gpa);
        self.values = null;
    }
};

/// The policies of one computer: the one in force, every connection decided by one, and how a
/// newer one is applied.
pub const Policies = struct {
    gpa: std.mem.Allocator,
    record: *rec.Record,
    registry: policy.Registry,
    /// The policy in force: the one `registry` decides by.
    current: *Applied,
    /// Older policies a connection still holds: those whose cut connections had not all left
    /// when an apply gave up, and the one being replaced while an apply waits. The record
    /// searches with their values until the last connection holding each has left.
    lingering: std.ArrayList(*Applied) = .empty,
    /// Older policies held only by connections every newer one allowed. The policy in force
    /// gives each value those connections hold, so the record searches with its values. Each
    /// value a newer policy detaches is wiped from these too, however long a connection lives.
    kept_on: std.ArrayList(*Applied) = .empty,
    /// The sets of values of `lingering`, as the record was last handed them.
    older: []*const match.Set = &.{},
    older_len: usize = 0,
    applying: c.pthread_mutex_t = .{},
    /// The held requests, decided again by each newer policy as soon as it is in force.
    holds: ?*hold.Table = null,

    pub fn init(gpa: std.mem.Allocator, record: *rec.Record, first: *Applied) Policies {
        record.setValues(first.valuesSet(), &.{});
        return .{ .gpa = gpa, .record = record, .registry = policy.Registry.init(&first.cfg), .current = first };
    }

    pub fn deinit(self: *Policies) void {
        self.record.setValues(null, &.{});
        self.gpa.free(self.older);
        for (self.lingering.items) |l| l.release();
        self.lingering.deinit(self.gpa);
        for (self.kept_on.items) |k| k.release();
        self.kept_on.deinit(self.gpa);
        self.current.release();
        self.registry.deinit();
        _ = c.pthread_mutex_destroy(&self.applying);
    }

    pub const ApplyError = policy.ApplyError || Applied.InitError;

    /// Fills `list` with `extra` and the values of the first `limit` of `lingering`; returns how
    /// many sets it holds.
    fn collectSets(self: *const Policies, list: []*const match.Set, extra: ?*const match.Set, limit: usize) usize {
        var n: usize = 0;
        if (extra) |v| {
            list[n] = v;
            n += 1;
        }
        for (self.lingering.items[0..limit]) |l| {
            if (l.valuesSet()) |v| {
                list[n] = v;
                n += 1;
            }
        }
        return n;
    }

    /// Applies `next`, which it takes over: every connection it no longer allows is cut, and it
    /// returns only once each of them has left, its sockets closed and its values wiped, and
    /// every value `next` detached is wiped. Only then may the helper acknowledge `next`'s
    /// epoch. `error.TimedOut`: `next` is in force, but connections it cut have not left in
    /// `timeout_ms`; the helper must not acknowledge it, and ends the computer's network.
    pub fn apply(self: *Policies, next_cfg: config.Config, timeout_ms: i64) ApplyError!void {
        _ = c.pthread_mutex_lock(&self.applying);
        defer _ = c.pthread_mutex_unlock(&self.applying);
        const next = try Applied.create(self.gpa, next_cfg);
        // Everything the apply needs is taken before anything changes: past `begin`, it cannot
        // fail but by its connections not leaving in time.
        const first_list = self.gpa.alloc(*const match.Set, self.lingering.items.len + 1) catch {
            next.release();
            return error.OutOfMemory;
        };
        const second_list = self.gpa.alloc(*const match.Set, self.lingering.items.len + 1) catch {
            self.gpa.free(first_list);
            next.release();
            return error.OutOfMemory;
        };
        self.makeRoom() catch {
            self.gpa.free(first_list);
            self.gpa.free(second_list);
            next.release();
            return error.OutOfMemory;
        };
        // Publish `next`'s values alongside `current` and live `lingering` sets BEFORE `begin`,
        // eliminating the race window where a new connection could log a newly attached secret
        // before the record learns its value.
        const n_first = self.collectSets(first_list, self.current.valuesSet(), self.lingering.items.len);
        self.record.setValues(next.valuesSet(), first_list[0..n_first]);
        _ = self.registry.begin(&next.cfg) catch |err| {
            self.record.setValues(self.current.valuesSet(), self.older[0..self.older_len]);
            self.gpa.free(first_list);
            self.gpa.free(second_list);
            next.release();
            return err;
        };
        const before = self.current;
        self.current = next;
        self.gpa.free(self.older);
        self.older = first_list;
        self.older_len = n_first;
        // Every held request is decided again by the new rules, and every answer that waited
        // for this rule version applied (`AnswerVersionFence`).
        if (self.holds) |h| h.applyVersion(next.cfg.rule_version);
        // Connections cut by `next` may still write lines while they end: searched with the
        // values they hold.
        self.lingering.appendAssumeCapacity(before);
        self.registry.wait(timeout_ms) catch |err| {
            self.gpa.free(second_list);
            return err;
        };
        // Every connection cut has left, by `next` or by an apply that gave up before: those that
        // still hold an older policy hold only values `next` gives them unchanged, which the
        // record searches with `next`'s.
        self.kept_on.appendSliceAssumeCapacity(self.lingering.items);
        self.lingering.clearRetainingCapacity();
        self.publish(second_list);
        for (self.kept_on.items) |k| k.wipeDetached(&next.cfg);
        self.dropUnheld();
    }

    /// Takes the room an apply needs in `lingering` and `kept_on`, so that it cannot fail for it
    /// once it began.
    fn makeRoom(self: *Policies) error{OutOfMemory}!void {
        try self.lingering.ensureUnusedCapacity(self.gpa, 1);
        try self.kept_on.ensureUnusedCapacity(self.gpa, self.lingering.items.len + 1);
    }

    /// Lets go of every older policy no connection holds any more, and once no cut connection
    /// remains, promotes still-referenced lingering policies to `kept_on` and wipes every secret
    /// value detached by `current` from them.
    pub fn sweep(self: *Policies) error{OutOfMemory}!void {
        _ = c.pthread_mutex_lock(&self.applying);
        defer _ = c.pthread_mutex_unlock(&self.applying);
        if (self.lingering.items.len == 0 and self.kept_on.items.len == 0) return;
        if (self.registry.counts().cut == 0) {
            if (self.lingering.items.len > 0) {
                try self.kept_on.ensureUnusedCapacity(self.gpa, self.lingering.items.len);
                self.kept_on.appendSliceAssumeCapacity(self.lingering.items);
                self.lingering.clearRetainingCapacity();
                self.publish(&.{});
            }
            self.dropUnheld();
            for (self.kept_on.items) |k| k.wipeDetached(&self.current.cfg);
            return;
        }
        self.publish(try self.gpa.alloc(*const match.Set, self.lingering.items.len));
        self.dropUnheld();
    }

    /// Lets go of each of `kept_on` only this holds: a policy no longer in force gains no
    /// connection.
    fn dropUnheld(self: *Policies) void {
        var i: usize = 0;
        while (i < self.kept_on.items.len) {
            if (self.kept_on.items[i].refs.load(.acquire) != 1) {
                i += 1;
                continue;
            }
            self.kept_on.swapRemove(i).release();
        }
    }

    /// Lets go of the older policies only this holds, and hands the record the values of the
    /// policy in force and of every older one still held, in `list`, which it takes over and
    /// which has room for one per older policy.
    fn publish(self: *Policies, list: []*const match.Set) void {
        // Decided once: those kept first, those only this holds after. A policy no longer in
        // force gains no connection, so once only this holds it, none ever will again.
        const items = self.lingering.items;
        var kept: usize = 0;
        for (items, 0..) |l, i| {
            if (l.refs.load(.acquire) == 1) continue;
            std.mem.swap(*Applied, &items[kept], &items[i]);
            kept += 1;
        }
        const n = self.collectSets(list, null, kept);
        self.record.setValues(self.current.valuesSet(), list[0..n]);
        self.gpa.free(self.older);
        self.older = list;
        self.older_len = n;
        // Only now that the record no longer reads them.
        for (items[kept..]) |l| l.release();
        self.lingering.shrinkRetainingCapacity(kept);
    }
};

/// A function a test has called at one point of a connection.
pub const TestHook = struct { ctx: *anyopaque, f: *const fn (*anyopaque) void };

pub const Shared = struct {
    gpa: std.mem.Allocator,
    record: *rec.Record,
    policies: Policies,
    authority: mint.Authority,
    leaf_key: mint.KeyPair,
    server_ctx: *tls.Ctx,
    /// What hosts are checked against. A connection that is not read never needs it.
    host_side: host_trust.HostSide,
    leaves: std.ArrayList(Leaf) = .empty,
    leaves_index: std.StringHashMapUnmanaged(usize) = .empty,
    leaves_mutex: c.pthread_mutex_t = .{},
    leaves_cap: usize = leaves_max,
    leaf_seq: u64 = 0,
    next_id: std.atomic.Value(u64) = .init(1),
    /// The format decoders of model calls, as the helper hands them over.
    decoders: ?model.Decoders = null,
    /// Every address Ravine's resolver gave, with the host it answered (`name-lookups`).
    resolved: dns.ResolvedCache = .{},
    /// Where Ravine's resolver, and the boundary's own lookups, ask.
    upstream: dns.Upstream = .{},
    /// How the boundary connects to hosts: always held to the deny list and the default route,
    /// but in tests that reach a fixture on loopback.
    dial: net.Dial = .{},
    /// Tests only: a limited computer's connection handed over to an address on loopback is not
    /// held to `resolved`, which no test fixture's address is in.
    test_any_resolved: bool = false,
    /// Tests only: called once a connection reached its host again, before anything is sent on
    /// it, so a test acts in that window.
    test_reconnected: ?TestHook = null,
    /// Tests only: called once the whole hello of a connection came, before the clock is read
    /// again.
    test_hello_came: ?TestHook = null,
    /// Tests only: called once a connection a hold let go has its address, before it is decided
    /// again and forwarded.
    test_resolved: ?TestHook = null,
    /// Tests only: called once a call to a service of your Mac is decided and in flight, before
    /// it is checked again and the service is dialed.
    test_service_dial: ?TestHook = null,
    /// The bytes of bodies the calls on the channel to the services of your Mac hold at once,
    /// read whole for the rules that name their fields or hold them, and the most they may hold:
    /// past it a body is not read whole, and only a rule that names no field lets it go on.
    service_bodies: Room = .{ .max = 64 * 1024 * 1024 },
    /// What the computer's connections keep now, and may at most.
    kept: Room = .{ .max = kept_max_default },
    /// Limits on each phase of a connection.
    timeouts: Timeouts = .{},
    /// The placeholder addresses Ravine's resolver gave names not on the list.
    placeholders: placeholders.Placeholders = .{},
    /// Requests held for your answer, and your answers (`hold.zig`).
    holds: hold.Table = undefined,
    /// Told of each request held and each yes spent, for the engine; none in a test that does
    /// not listen.
    hold_events: ?HoldEvents = null,
    /// How often a held connection is looked at, to see whether its program left.
    hold_slice_ms: i64 = 200,

    /// Where the boundary tells the helper what the engine must know of held requests.
    pub const HoldEvents = struct {
        ctx: *anyopaque,
        held: *const fn (ctx: *anyopaque, fp: *const hold.Fingerprint, version: u64, copies: u16) void,
        spent: *const fn (ctx: *anyopaque, key: hold.Key, gen: u32) void,
        ended: *const fn (ctx: *anyopaque, key: hold.Key, why: hold.Ended) void,
    };

    pub const InitError = error{ OutOfMemory, TlsSetupFailed, BadSecrets, KeyFailed, TooLong, BadHost };

    /// The number of the last connection begun; 0 before the first.
    pub fn lastNumber(self: *const Shared) u64 {
        return self.next_id.load(.monotonic) - 1;
    }

    /// Takes `cfg`, the first policy, over. Its roots and its TLS settings are the boundary's
    /// for as long as it runs; a newer policy changes what is allowed and the secrets, not them.
    /// With no roots in it, `host_side` awaits them.
    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, record: *rec.Record, authority_seed: [32]u8) InitError!*Shared {
        const first = try Applied.create(gpa, cfg);
        errdefer first.release();
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, @intFromBool(first.cfg.tls13_only_inside), &err, err.len) orelse return error.TlsSetupFailed;
        errdefer tls.stls_ctx_free(server_ctx);
        var host_side: host_trust.HostSide = if (first.cfg.roots.len == 0)
            host_trust.HostSide.awaited() catch return error.TlsSetupFailed
        else
            .ready(host_trust.clientCtx(first.cfg.roots, &err) orelse return error.TlsSetupFailed);
        errdefer host_side.deinit();

        var leaf_seed: [32]u8 = undefined;
        net.entropy(&leaf_seed);
        defer std.crypto.secureZero(u8, &leaf_seed);
        const now = @divTrunc(net.nowMs(), 1000);
        var authority = try mint.Authority.create(gpa, authority_seed, "Ravine authority", now, authority_days);
        errdefer authority.deinit(gpa);
        const leaf_key = mint.KeyPair.generateDeterministic(leaf_seed) catch return error.KeyFailed;
        var leaf_key_der: [160]u8 = undefined;
        defer std.crypto.secureZero(u8, &leaf_key_der);
        const leaf_key_slice = mint.privateKeyDer(leaf_key, &leaf_key_der) catch return error.KeyFailed;
        if (tls.stls_ctx_set_server_creds(server_ctx, authority.cert.ptr, authority.cert.len, leaf_key_slice.ptr, leaf_key_slice.len) == 0) {
            return error.TlsSetupFailed;
        }
        const self = try gpa.create(Shared);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .record = record,
            .policies = .{ .gpa = gpa, .record = record, .registry = policy.Registry.init(&first.cfg), .current = first },
            .authority = authority,
            .leaf_key = leaf_key,
            .server_ctx = server_ctx,
            .host_side = host_side,
        };
        self.policies.registry.initInPlace(&first.cfg);
        errdefer self.policies.registry.deinit();
        self.startHolds() catch return error.OutOfMemory;
        // Published only once every fallible init step succeeded (never leaves dangling pointers).
        record.setValues(first.valuesSet(), &.{});
        return self;
    }

    /// Starts the held-request table, keeping nothing on disk until the helper names its folder
    /// (`useHoldLog`). `self` stays where it is from here on: the table's hooks point at it.
    fn startHolds(self: *Shared) hold.Error!void {
        try hold.Table.initInPlace(&self.holds, self.gpa, self.holdHooks(), self.policies.registry.ruleVersion(), null);
        self.policies.holds = &self.holds;
    }

    /// Keeps the held requests' answers in `dir/answers.log`, read back first: the helper's own
    /// folder, outside every checkpoint. Called before any connection is served.
    pub fn useHoldLog(self: *Shared, dir: [:0]const u8) hold.Error!void {
        self.holds.deinit();
        hold.Table.initInPlace(&self.holds, self.gpa, self.holdHooks(), self.policies.registry.ruleVersion(), dir) catch |err| {
            hold.Table.initInPlace(&self.holds, self.gpa, self.holdHooks(), self.policies.registry.ruleVersion(), null) catch |e| switch (e) {
                error.Full, error.LogFailed => {},
            };
            return err;
        };
    }

    /// Frees the held-request table and lazy placeholder table. Called once no connection is served.
    pub fn deinitHolds(self: *Shared) void {
        self.holds.deinit();
        self.placeholders.deinit();
    }

    fn holdHooks(self: *Shared) hold.Hooks {
        return .{ .ctx = self, .held = heldHook, .spent = spentHook, .used_up = usedUpHook, .spent_again = spentAgainHook, .decide = decideHook, .ended = endedHook, .let_go = letGoHook };
    }

    /// Writes into `f` what an ask shows of a held request, or of a held call to a service, and
    /// what the answers log keeps of it: its method, whole target and the path the rules match,
    /// with every value of a secret of the computer in them written `*`, in any form a reply is
    /// searched for, before they are cut to what an ask shows. The rules still match the path as
    /// sent, kept in memory only: a value with a slash in it, cleared, would change what the path
    /// names.
    pub fn clearShown(self: *Shared, f: *hold.Fingerprint, method: []const u8, target: []const u8) error{OutOfMemory}!void {
        const shown = try self.gpa.alloc(u8, target.len + method.len);
        defer {
            std.crypto.secureZero(u8, shown);
            self.gpa.free(shown);
        }
        const t = shown[0..target.len];
        const m = shown[target.len..];
        @memcpy(t, target);
        @memcpy(m, method);
        if (try self.record.scrubAll(t, .{ .lines = false })) {
            f.show(t);
            f.logRulePath(t[0 .. std.mem.findScalar(u8, t, '?') orelse t.len]);
        }
        if (try self.record.scrubAll(m, .{ .lines = false })) f.showMethod(m);
    }

    /// Writes into `f` what its ask says the request asks for besides its method and target: that it
    /// opens a WebSocket, and the method or path its headers or query ask its server to take instead.
    /// The value is named when one header alone gives it.
    pub fn sayAsks(self: *Shared, f: *hold.Fingerprint, request: *const http1.Request, head: []const u8) error{OutOfMemory}!void {
        var w: std.Io.Writer = .fixed(&f.asks_buf);
        if (f.opens_websocket) w.writeAll("opens a WebSocket") catch return;
        const in_query = if (request.query) |q| http1.queryOverridesMethod(q.of(head)) else false;
        for ([_]struct { asked: bool, many: bool, what: []const u8 }{
            .{ .asked = f.overridden.method, .many = in_query, .what = "method" },
            .{ .asked = f.overridden.path, .many = false, .what = "path" },
        }) |k| {
            if (!k.asked) continue;
            var value: ?[]const u8 = null;
            var many = k.many;
            for (request.headers()) |h| {
                const what = http1.overrideOf(h.name.of(head)) orelse continue;
                if (!std.mem.eql(u8, @tagName(what), k.what)) continue;
                if (value != null) many = true;
                value = h.value.of(head);
            }
            if (w.end > 0) w.writeAll(", ") catch return;
            const one = if (many) "" else value orelse "";
            if (one.len == 0) {
                w.print("asks for another {s}", .{k.what}) catch return;
            } else {
                w.writeAll("asks for ") catch return;
                try self.writeAsked(&w, one);
            }
        }
        f.asks_len = @intCast(w.end);
    }

    /// The longest value of a header an ask names, before it is cut.
    const asked_max = 40;

    /// Writes `value` with secrets taken out, cut to `asked_max`, each byte that could end the words
    /// around it as `?`.
    fn writeAsked(self: *Shared, w: *std.Io.Writer, value: []const u8) error{OutOfMemory}!void {
        const text = try self.gpa.dupe(u8, value);
        defer {
            std.crypto.secureZero(u8, text);
            self.gpa.free(text);
        }
        _ = try self.record.scrubAll(text, .{ .lines = false });
        for (text[0..@min(text.len, asked_max)]) |ch| {
            const plain = ch > 0x20 and ch < 0x7f and ch != '(' and ch != ')' and ch != ',';
            w.writeByte(if (plain) ch else '?') catch return;
        }
        if (text.len > asked_max) w.writeAll("...") catch return;
    }

    fn heldHook(ctx: *anyopaque, fp: *const hold.Fingerprint, copies: u16) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        const version = self.holds.version;
        var esc_buf: [300]u8 = undefined;
        var path_buf: [600]u8 = undefined;
        // The rule that holds it, when one does, and the tool a tool rule holds it for.
        var by_buf: [200 + 2 * rules.tool_kind_max * 6]u8 = undefined;
        var tool_buf: [rules.tool_kind_max * 6]u8 = undefined;
        const by: []const u8 = if (fp.heldRule().len == 0)
            ""
        else if (fp.by_tool)
            std.fmt.bufPrint(&by_buf, ",\"rule\":\"{s}\",\"tool\":\"{s}\"", .{ fp.heldRule(), rec.esc(&tool_buf, fp.heldTool()) }) catch ""
        else
            std.fmt.bufPrint(&by_buf, ",\"rule\":\"{s}\"", .{fp.heldRule()}) catch "";
        // A held call to a service of your Mac names its port, and no host.
        var service_buf: [24]u8 = undefined;
        const service: []const u8 = if (fp.service == 0) "" else std.fmt.bufPrint(&service_buf, ",\"service\":{d}", .{fp.service}) catch "";
        // A request that asks its server for another method or path says which.
        var override_buf: [40]u8 = undefined;
        const override: []const u8 = if (!fp.overridden.any()) "" else std.fmt.bufPrint(&override_buf, ",\"override\":\"{s}\"", .{fp.overridden.word()}) catch "";
        // A path the ask does not show whole says so, as a file's name cut to fit a line does
        // (`managed_record.jwName`).
        var cut_buf: [100]u8 = undefined;
        const cut: []const u8 = if (fp.path_cut) |whole| std.fmt.bufPrint(&cut_buf, ",\"path_cut\":true,\"path_bytes\":{d},\"path_digest\":\"{x}\"", .{ whole.bytes, whole.digest }) catch "" else "";
        self.record.write("\"kind\":\"held\",\"host\":\"{s}\",\"port\":{d},\"method\":\"{s}\",\"path\":\"{s}\"{s},\"body_sha256\":\"{x}\",\"fingerprint\":\"{x}\",\"rule_version\":{d}{s}{s}{s}", .{
            rec.esc(&esc_buf, fp.host()), fp.port, fp.method(), rec.esc(&path_buf, fp.path()), cut, fp.body, fp.key, version, by, service, override,
        });
        if (self.hold_events) |e| e.held(e.ctx, fp, version, copies);
    }

    fn spentHook(ctx: *anyopaque, key: hold.Key, gen: u32) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        self.record.write("\"kind\":\"yes-spent\",\"fingerprint\":\"{x}\",\"line\":{d}", .{ key, gen });
        if (self.hold_events) |e| e.spent(e.ctx, key, gen);
    }

    /// The record says why no request went on by the yes. A Deny on a line with no yes is told
    /// to the engine alone: the end of the request it refuses is on the record already.
    fn usedUpHook(ctx: *anyopaque, key: hold.Key, gen: u32, why: hold.UsedUp) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        switch (why) {
            .denied => {},
            .withdrawn, .rule, .older => self.record.write("\"kind\":\"yes-spent\",\"fingerprint\":\"{x}\",\"line\":{d},\"how\":\"{t}\"", .{ key, gen, why }),
        }
        if (self.hold_events) |e| e.spent(e.ctx, key, gen);
    }

    /// The engine is told; the record holds the line of when it was spent.
    fn spentAgainHook(ctx: *anyopaque, key: hold.Key, gen: u32) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        if (self.hold_events) |e| e.spent(e.ctx, key, gen);
    }

    fn endedHook(ctx: *anyopaque, fp: *const hold.Fingerprint, why: hold.Ended) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        if (self.hold_events) |e| e.ended(e.ctx, fp.key, why);
    }

    fn letGoHook(ctx: *anyopaque, key: hold.Key, gen: u32) void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        self.record.write("\"kind\":\"yes-not-kept\",\"fingerprint\":\"{x}\",\"line\":{d}", .{ key, gen });
    }

    fn decideHook(ctx: *anyopaque, fp: *const hold.Fingerprint) ?hold.Action {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        var rule_text: policy.RuleText = undefined;
        // A call to a service is decided by its service's rules alone, on the fields it kept:
        // one not kept is unclear, which never lets more through.
        if (fp.service != 0) {
            var kept: [hold.fields_kept]rules.FieldFact = undefined;
            const facts: rules.ServiceFacts = .{ .method = fp.method(), .path = fp.rulePath() orelse return .hold, .fields = fp.keptFields(&kept), .overridden = fp.overridden };
            return switch (self.policies.registry.serviceVerdict(fp.service, facts, &rule_text).v.action) {
                .allow => .allow,
                .hold => .hold,
                .deny => .deny,
            };
        }
        // A path too long to keep is not decided here: the request stays held, and the relay
        // decides it on its whole path when it is let go.
        const facts: rules.Facts = if (fp.read) .{ .host = fp.host(), .method = fp.method(), .path = fp.rulePath() orelse return .hold, .overridden = fp.overridden } else .{ .host = fp.host() };
        const got = self.policies.registry.verdict(facts, false, &rule_text);
        const a = got.v.action orelse return null;
        // A model call the tool rules decide is decided by the stricter of the two verdicts: a
        // request that goes on by its host may still be held or denied by its tools.
        const strictest = if (fp.tools_ruled) blk: {
            var buf: [model.tools_max]rules.Tool = undefined;
            var tool_text: policy.RuleText = undefined;
            const t = self.policies.registry.toolVerdict(fp.host(), fp.ruledTools(&buf), fp.tools_overflow, &tool_text);
            break :blk if (t.v.action.rank() > a.rank()) t.v.action else a;
        } else a;
        return switch (strictest) {
            .allow => .allow,
            .hold => .hold,
            .deny => .deny,
        };
    }

    /// Ravine's resolver for this computer, answering by the policy in force and writing what it
    /// answered to the record. It holds `self`, which must outlive it.
    pub fn resolver(self: *Shared) dns.Resolver {
        return .{
            .policy = .{ .ptr = self, .lookupFn = lookupName },
            .upstream = self.upstream,
            .cache = &self.resolved,
            .placeholders = &self.placeholders,
            .facts = .{ .ptr = self, .lookupFn = lookupFact, .deniedFn = deniedLookupFact, .firstSeenFn = firstSeenFact, .notAskedFn = notAskedFact },
        };
    }

    fn lookupName(ptr: *anyopaque, name: []const u8, text: *policy.RuleText) policy.LookupAndRule {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        return self.policies.registry.lookup(name, text);
    }

    fn deniedLookupFact(ptr: *anyopaque, name: []const u8, qtype: u16, rule: []const u8, reason: []const u8, version: u64) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        var reason_buf: [400]u8 = undefined;
        self.record.write("\"kind\":\"lookup\",\"name\":\"{s}\",\"type\":{d},\"answer\":\"denied\",\"rule\":\"{s}\",\"reason\":\"{s}\",\"rule_version\":{d}", .{
            rec.esc(&esc_buf, name), qtype, rule, rec.esc(&reason_buf, reason), version,
        });
    }

    fn notAskedFact(ptr: *anyopaque, name: []const u8, qtype: u16, why: net.NotDialed) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        self.record.write("\"kind\":\"lookup\",\"name\":\"{s}\",\"type\":{d},\"answer\":\"{t}\",\"why\":\"{s}\"", .{ rec.esc(&esc_buf, name), qtype, dns.Outcome.failed, why.word() });
    }

    fn lookupFact(ptr: *anyopaque, name: []const u8, qtype: u16, outcome: dns.Outcome) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        self.record.write("\"kind\":\"lookup\",\"name\":\"{s}\",\"type\":{d},\"answer\":\"{s}\"", .{ rec.esc(&esc_buf, name), qtype, @tagName(outcome) });
    }

    fn firstSeenFact(ptr: *anyopaque, name: []const u8) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        self.record.write("\"kind\":\"first-seen-host\",\"host\":\"{s}\"", .{rec.esc(&esc_buf, name)});
    }

    /// Whether a limited computer may connect to `a` for `host`: Ravine's resolver gave it.
    fn resolvedFor(self: *Shared, a: net.Address, host: []const u8) bool {
        if (builtin.is_test and self.test_any_resolved) return true;
        return self.resolved.allows(a, host);
    }

    /// Frees every cached host certificate. Called once no connection is served.
    pub fn deinitLeaves(self: *Shared) void {
        self.leaves_index.deinit(self.gpa);
        for (self.leaves.items) |leaf| {
            self.gpa.free(leaf.der);
            self.gpa.free(leaf.host);
        }
        self.leaves.deinit(self.gpa);
        _ = c.pthread_mutex_destroy(&self.leaves_mutex);
    }

    /// The certificate cached for `host`, copied into `out`, while it is fresh. Called with
    /// `leaves_mutex` held.
    fn cachedLeaf(self: *Shared, host: []const u8, now: i64, out: *[leaf_der_max]u8) ?[]const u8 {
        const leaf = &self.leaves.items[self.leaves_index.get(host) orelse return null];
        if (!leafFresh(leaf.made, now) or leaf.der.len > out.len) return null;
        self.leaf_seq += 1;
        leaf.used_seq = self.leaf_seq;
        @memcpy(out[0..leaf.der.len], leaf.der);
        return out[0..leaf.der.len];
    }

    /// The certificate for `host`: made at the first connection to it, copied into `out`, and
    /// cached up to `leaves_cap` entries (evicting expired entries first, then least recently
    /// used). Signing runs outside `leaves_mutex` so one host never stalls another.
    fn leafFor(self: *Shared, host: []const u8, out: *[leaf_der_max]u8) ![]const u8 {
        const now = @divTrunc(net.nowMs(), 1000);
        {
            _ = c.pthread_mutex_lock(&self.leaves_mutex);
            defer _ = c.pthread_mutex_unlock(&self.leaves_mutex);
            if (self.cachedLeaf(host, now, out)) |der| return der;
        }

        var serial: [16]u8 = undefined;
        net.entropy(&serial);
        const der = try mint.leafCertificate(self.gpa, &self.authority, self.leaf_key.public_key, host, serial, now, leaf_days);
        if (der.len > out.len) {
            self.gpa.free(der);
            return error.TooLong;
        }
        errdefer self.gpa.free(der);

        _ = c.pthread_mutex_lock(&self.leaves_mutex);
        defer _ = c.pthread_mutex_unlock(&self.leaves_mutex);
        // Another connection to the host may have made one meanwhile.
        if (self.cachedLeaf(host, now, out)) |cached| {
            self.gpa.free(der);
            return cached;
        }
        self.leaf_seq += 1;
        const seq = self.leaf_seq;
        if (self.leaves_index.get(host)) |idx| {
            const leaf = &self.leaves.items[idx];
            self.gpa.free(leaf.der);
            leaf.der = der;
            leaf.made = now;
            leaf.used_seq = seq;
            @memcpy(out[0..der.len], der);
            return out[0..der.len];
        }

        const cap = @max(self.leaves_cap, 1);
        const host_copy = try self.gpa.dupe(u8, host);
        errdefer self.gpa.free(host_copy);
        try self.leaves_index.ensureUnusedCapacity(self.gpa, 1);
        if (self.leaves.items.len >= cap) {
            var victim: usize = 0;
            for (self.leaves.items, 0..) |leaf, i| {
                if (!leafFresh(leaf.made, now)) {
                    victim = i;
                    break;
                }
                if (leaf.used_seq < self.leaves.items[victim].used_seq) {
                    victim = i;
                }
            }
            _ = self.leaves_index.remove(self.leaves.items[victim].host);
            self.gpa.free(self.leaves.items[victim].host);
            self.gpa.free(self.leaves.items[victim].der);
            self.leaves.items[victim] = .{ .host = host_copy, .der = der, .made = now, .used_seq = seq };
            self.leaves_index.putAssumeCapacityNoClobber(host_copy, victim);
        } else {
            try self.leaves.ensureUnusedCapacity(self.gpa, 1);
            const idx = self.leaves.items.len;
            self.leaves.appendAssumeCapacity(.{ .host = host_copy, .der = der, .made = now, .used_seq = seq });
            self.leaves_index.putAssumeCapacityNoClobber(host_copy, idx);
        }
        @memcpy(out[0..der.len], der);
        return out[0..der.len];
    }
};

/// How a connection reached the boundary.
pub const Way = enum {
    /// Handed over by the network stack, with the address the computer asked for.
    handoff,
    /// Through a proxy the program was told about, which names the host.
    connect,
};

const HandoffKind = enum { tcp, tcp_denied, udp, icmp };
/// `from_port`: the computer's port. `isn`: the sequence number the connection's first packet
/// began with, when the network stack gives it.
const Handoff = struct { kind: HandoffKind, address: net.Address, from_port: u16, isn: ?u32 = null };

/// What the network stack adds after a handoff's addresses: the connection's first sequence number,
/// four bytes, of a type the PROXY protocol leaves to its users.
const tlv_isn = 0xe1;

fn readExact(s: *net.Stream, buf: []u8, deadline: i64) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = s.readUntil(buf[got..], deadline) catch return false;
        if (n == 0) return false;
        got += n;
    }
    return true;
}

fn handoffAddress(fam: u8, body: []const u8) ?net.Address {
    return switch (fam) {
        0x10 => if (body.len >= 12) .{ .ip = @bitCast(body[4..8].*), .port = std.mem.readInt(u16, body[10..12], .big) } else null,
        0x20 => if (body.len >= 36) .{ .ip6 = body[16..32].*, .port = std.mem.readInt(u16, body[34..36], .big) } else null,
        else => null,
    };
}

/// The first sequence number in `more`, what stands after a handoff's addresses: values each with
/// its type and its length. One of a type not known here is passed over, and one cut short ends
/// them: the connection is served all the same, and its line names no number.
fn isnIn(more: []const u8) ?u32 {
    var rest = more;
    while (rest.len >= 3) {
        const len = std.mem.readInt(u16, rest[1..3], .big);
        if (len > rest.len - 3) return null;
        const value = rest[3..][0..len];
        if (rest[0] == tlv_isn and len == 4) return std.mem.readInt(u32, value[0..4], .big);
        rest = rest[3 + len ..];
    }
    return null;
}

/// Reads the PROXY protocol header the network stack puts before a connection it hands over,
/// and returns the address and protocol kind the computer asked for, bounded by one monotonic deadline.
fn readHandoff(fd: net.Fd, cancel: net.Fd, timeout_ms: i32) ?Handoff {
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
    const deadline = net.deadlineIn(timeout_ms);
    var head: [16]u8 = undefined;
    if (!readExact(&s, &head, deadline)) return null;
    if (!std.mem.eql(u8, head[0..12], "\r\n\r\n\x00\r\nQUIT\n")) return null;
    if (head[12] != 0x21 and head[12] != 0x20) return null;
    const len = std.mem.readInt(u16, head[14..16], .big);
    var body: [216]u8 = undefined;
    if (len > body.len or !readExact(&s, body[0..len], deadline)) return null;
    const fam = head[13] & 0xf0;
    const address = handoffAddress(fam, body[0..len]) orelse return null;
    // The two addresses, then the two ports.
    const addresses: usize = if (fam == 0x10) 8 else 32;
    const from_port = std.mem.readInt(u16, body[addresses..][0..2], .big);
    const proto = head[13] & 0x0f;
    const kind: HandoffKind = if (head[12] == 0x20)
        (if (proto == 0x01) .tcp_denied else return null)
    else switch (proto) {
        0x01 => .tcp,
        0x02 => .udp,
        0x00 => .icmp,
        else => return null,
    };
    return .{ .kind = kind, .address = address, .from_port = from_port, .isn = isnIn(body[addresses + 4 .. len]) };
}

/// Reads what a socket holds and leaves it there. Bytes left unread keep the socket readable, so
/// a wait for more of them is a sleep, twice as long each time none came and never past the
/// deadline.
const Peeker = struct {
    fd: net.Fd,
    cancel: net.Fd,
    deadline: i64,
    have: usize = 0,
    sleep_ns: c_long = shortest_ns,

    const shortest_ns = 1_000_000;
    const longest_ns = 50_000_000;

    /// All the socket holds, once more came than the last time. `error.Closed` when the peer
    /// left before that, `error.TimedOut` past the deadline.
    fn more(p: *Peeker, buf: []u8) net.Error![]const u8 {
        while (true) {
            const n = try net.peekUntil(p.fd, buf, p.deadline, p.cancel);
            if (n == 0) return error.Closed;
            if (n != p.have) {
                p.have = n;
                p.sleep_ns = shortest_ns;
                return buf[0..n];
            }
            if (peerGone(p.fd, true)) return error.Closed;
            // -1 is no deadline.
            const left_ms = try net.leftMs(p.deadline);
            const sleep_ns = if (left_ms < 0) p.sleep_ns else @min(p.sleep_ns, @as(i64, left_ms) * std.time.ns_per_ms);
            var ts: c.timespec = .{ .sec = 0, .nsec = @intCast(sleep_ns) };
            _ = c.nanosleep(&ts, null);
            p.sleep_ns = @min(p.sleep_ns * 2, longest_ns);
        }
    }
};

/// Reads `CONNECT host:port`, answers it, and returns the name and the port it gave, bounded by
/// one monotonic deadline across the whole request and reply.
fn readConnect(fd: net.Fd, name_buf: []u8, port: *u16, cancel: net.Fd, timeout_ms: i32) ?[]const u8 {
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
    var buf: [4096]u8 = undefined;
    const deadline = net.deadlineIn(timeout_ms);
    var scanned: usize = 0;
    var peeker: Peeker = .{ .fd = fd, .cancel = cancel, .deadline = deadline };
    const end = while (true) {
        const got = peeker.more(&buf) catch return null;
        if (http1.headEndFrom(got, &scanned) catch return null) |e| break e;
        if (got.len == buf.len) return null;
    };
    // Drain exactly `end` bytes so nothing after the CONNECT head is taken from the socket.
    if (!readExact(&s, buf[0..end], deadline)) return null;
    var it = std.mem.tokenizeScalar(u8, buf[0..end], ' ');
    const method = it.next() orelse return null;
    const target = it.next() orelse return null;
    if (!std.mem.eql(u8, method, "CONNECT")) return null;
    const colon = std.mem.findScalarLast(u8, target, ':') orelse return null;
    if (colon > name_buf.len) return null;
    port.* = std.fmt.parseInt(u16, target[colon + 1 ..], 10) catch return null;
    if (port.* == 0) return null;
    s.writeAllUntil("HTTP/1.1 200 Connection established\r\n\r\n", deadline) catch return null;
    @memcpy(name_buf[0..colon], target[0..colon]);
    return name_buf[0..colon];
}

pub fn serve(shared: *Shared, fd: net.Fd, way: Way) void {
    serveOr(shared, fd, way, -1);
}

/// `serve`, every wait of which ends as soon as `cancel` is readable (`net.waitOr`): on the
/// program's side and the host's, while it connects, shakes hands or relays.
pub fn serveOr(shared: *Shared, fd: net.Fd, way: Way, cancel: net.Fd) void {
    var name_buf: [256]u8 = undefined;
    var asked: ?net.Address = null;
    var from_port: u16 = 0;
    var isn: ?u32 = null;
    var named: ?[]const u8 = null;
    var port: u16 = 443;
    switch (way) {
        .handoff => {
            const h = readHandoff(fd, cancel, shared.timeouts.handshake_ms) orelse {
                net.close(fd);
                return;
            };
            switch (h.kind) {
                .tcp => {
                    asked = h.address;
                    from_port = h.from_port;
                    isn = h.isn;
                },
                .tcp_denied, .udp, .icmp => {
                    var addr_buf: [64]u8 = undefined;
                    const id = shared.next_id.fetchAdd(1, .monotonic);
                    const why = switch (h.kind) {
                        .tcp_denied => if (egress.isDeniedIp(h.address)) "destination-is-a-private-address" else "outbound-denied",
                        .udp => "udp-refused",
                        .icmp => "icmp-refused",
                        .tcp => "",
                    };
                    shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"\",\"address\":\"{s}\",\"way\":\"refused\",\"why\":\"{s}\",\"ech\":false", .{ id, h.address.written(&addr_buf), why });
                    net.close(fd);
                    return;
                },
            }
        },
        .connect => named = readConnect(fd, &name_buf, &port, cancel, shared.timeouts.handshake_ms) orelse {
            net.close(fd);
            return;
        },
    }
    if (asked) |a| port = a.port;
    var conn: Connection = .{ .shared = shared, .id = shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = fd, .cancel = cancel }, .asked = asked, .from_port = from_port, .isn = isn, .named = named, .port = port, .cancel = cancel };
    conn.run();
    conn.leave();
}

/// The network stack's handoffs, on a Unix socket only this user may open: each connection
/// starts with the PROXY protocol header that says the address the computer asked for, and is
/// served on its own thread (`serve(.handoff)`), at most `max_workers` at once. `stop` shuts
/// down every connection still served, and returns once each has ended.
pub const HandoffListener = struct {
    shared: *Shared,
    listener: net.UnixListener,
    stopping: std.atomic.Value(bool) = .init(false),
    workers: net.Workers(max_workers) = .{},
    limit: usize = max_workers,
    serve_fn: Serve = serveHandoff,
    recorded: bool = true,
    thread: ?std.Thread = null,
    /// Its write end is closed when the listener stops: every connection's waits end at once.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },
    path_buf: [net.unix_path_max]u8 = undefined,
    path_len: usize = 0,
    /// Tests only: how many times the loop took no connection from a socket that had one.
    test_failed_accepts: std.atomic.Value(u32) = .init(0),

    pub const max_workers = 1024;
    const poll_ms = 100;
    /// How long the loop waits after a connection it could not take.
    const accept_pause_ms = 50;

    pub const Options = struct {
        /// Connections served at once; past it one is closed as soon as it is taken.
        max_workers: usize = max_workers,
        /// What serves each connection: the network stack's handoffs, or another channel of the
        /// computer's that is served the same way, such as a service's (`service.zig`).
        serve: Serve = serveHandoff,
        /// Whether what serves a connection writes a line of it: one closed unserved is then said
        /// to be missing.
        recorded: bool = true,
        /// Tests only: called before the loop starts.
        test_before_thread: ?*const fn (l: *HandoffListener) void = null,
    };

    /// Serves one connection taken on the socket, every wait of which ends once `cancel` is
    /// readable, and closes it.
    pub const Serve = *const fn (shared: *Shared, fd: net.Fd, cancel: net.Fd) void;

    fn serveHandoff(shared: *Shared, fd: net.Fd, cancel: net.Fd) void {
        // As much as one read of a host brings then goes to the computer in one write. The network
        // stack gives its own end this much or more, without which this one would be writable only
        // once nearly all of it was read.
        net.sendRoom(fd, read_max);
        serveOr(shared, fd, .handoff, cancel);
    }

    /// Listens at `path`, and serves every connection there until `stop`.
    pub fn start(l: *HandoffListener, shared: *Shared, path: []const u8, options: Options) !void {
        var pipe: [2]net.Fd = undefined;
        if (!net.pipeCloexec(&pipe)) return error.NoPipe;
        errdefer for (pipe) |fd| net.close(fd);
        const listener = try net.listenUnix(path);
        l.* = .{ .shared = shared, .listener = listener, .limit = options.max_workers, .serve_fn = options.serve, .recorded = options.recorded, .cancel_pipe = pipe };
        @memcpy(l.path_buf[0..path.len], path);
        l.path_len = path.len;
        if (builtin.is_test) if (options.test_before_thread) |hook| hook(l);
        // The pipe is closed by the `errdefer` above, once.
        l.thread = std.Thread.spawn(.{}, loop, .{l}) catch |err| {
            l.listener.close(l.socketPath());
            return err;
        };
    }

    fn socketPath(l: *const HandoffListener) []const u8 {
        return l.path_buf[0..l.path_len];
    }

    /// Stops taking connections, cuts those under way, waits for them to end, and removes the
    /// socket if it is still this one.
    pub fn stop(l: *HandoffListener) void {
        // Every wait ends at once, the accept loop's and every connection's, whatever it waits
        // for; the program's side of each is shut down besides.
        l.stopping.store(true, .release);
        net.close(l.cancel_pipe[1]);
        if (l.thread) |t| t.join();
        l.thread = null;
        l.workers.cancel();
        l.workers.wait();
        net.close(l.cancel_pipe[0]);
        l.listener.close(l.socketPath());
    }

    fn loop(l: *HandoffListener) void {
        while (!l.stopping.load(.acquire)) {
            net.waitOr(l.listener.fd, true, poll_ms, l.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(l.listener.fd) orelse {
                if (builtin.is_test) _ = l.test_failed_accepts.fetchAdd(1, .acq_rel);
                // With no descriptor left, Linux keeps the connection waiting and the socket
                // readable: without a pause the loop would take a whole core until one is freed.
                net.waitOr(-1, true, accept_pause_ms, l.cancel_pipe[0]) catch |err| switch (err) {
                    error.TimedOut => {},
                    error.Closed => return,
                };
                continue;
            };
            const slot = l.workers.take(fd, l.limit) orelse {
                l.notServed();
                net.close(fd);
                continue;
            };
            const t = std.Thread.spawn(.{}, serveOne, .{ l, fd, slot }) catch {
                l.notServed();
                net.close(fd);
                l.workers.release(slot);
                continue;
            };
            t.detach();
        }
    }

    /// A connection is closed with no word of it read, perhaps the notice of a try the network
    /// stack refused: the record says that a line is missing (`denied-attempts-are-recorded`).
    fn notServed(l: *HandoffListener) void {
        if (l.recorded) l.shared.record.missed("connection-not-served");
    }

    fn serveOne(l: *HandoffListener, fd: net.Fd, slot: usize) void {
        defer l.workers.release(slot);
        l.serve_fn(l.shared, fd, l.cancel_pipe[0]);
    }
};

/// The two sockets of a connection, as the registry knows them.
const client_slot: u1 = 0;
const upstream_slot: u1 = 1;

const Connection = struct {
    shared: *Shared,
    id: u64,
    client: net.Stream,
    upstream: net.Stream = .{ .fd = -1 },
    /// Ends every wait of the connection when readable (`serveOr`); -1 for none.
    cancel: net.Fd = -1,
    asked: ?net.Address,
    /// The computer's own port, and the sequence number its first packet began with, when the network
    /// stack gave them: with `asked`, they name the connection as a report of the kernel's does.
    from_port: u16 = 0,
    isn: ?u32 = null,
    named: ?[]const u8,
    /// The port the computer asked for, by the network stack or by `CONNECT`: the port reached.
    port: u16,
    host_buf: [host_names.name_max]u8 = undefined,
    host: []const u8 = "",
    /// The connection in the registry of its computer's policies.
    entry: policy.Entry = .{},
    /// The policy it was decided by, held until it leaves.
    applied: ?*Applied = null,
    /// The address it reaches the host at, once chosen: in an open computer, the one the
    /// computer asked for, a fact; the name in its hello is only what the program claims
    /// (`network-modes-v2`).
    dialed: ?net.Address = null,
    /// The record the program's hello came in: the names `peekClientHello` returns lie in it.
    hello_buf: [5 + clienthello.record_max]u8 = undefined,
    /// How much of `hello_buf` was taken from the socket, and is to be read before what it holds.
    hello_taken: usize = 0,
    /// Whether nothing of its host was looked up or reached yet: a read host its computer may reach
    /// only once you let a request to it go (`reachHost`).
    unreached: bool = false,
    /// Whether the program's hello hides a name (ECH), for the record.
    ech: bool = false,
    /// Whether to write a TLS alert record on refusal (false for plain non-TLS TCP in open mode).
    send_tls_alert: bool = true,

    /// The dialed address as the record writes it, empty before one is chosen. A connection to the
    /// placeholder range that names no host is written with the address it asked for: nothing else
    /// says what it tried to reach.
    fn dialedText(self: *const Connection, buf: *[64]u8) []const u8 {
        if (self.dialed) |a| return a.written(buf);
        const a = self.asked orelse return "";
        return if (self.host.len == 0 and placeholders.isPlaceholder(a)) a.written(buf) else "";
    }

    /// What names the connection among the computer's own, as the fields that end its line: the address
    /// it asked for, which is not the one reached when that was a placeholder, its port, and its first
    /// sequence number. Empty for one the network stack did not hand over.
    fn keyFields(self: *const Connection, buf: *[128]u8) []const u8 {
        const asked = self.asked orelse return "";
        var addr_buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(buf);
        w.print(",\"asked\":\"{s}\",\"sport\":{d}", .{ asked.written(&addr_buf), self.from_port }) catch return "";
        if (self.isn) |isn| w.print(",\"isn\":{d}", .{isn}) catch return "";
        return w.buffered();
    }

    /// What the registry hands a connection it lets through: the policy it was decided by.
    const Take = struct {
        conn: *Connection,
        pub fn take(t: Take, p: *const config.Config, _: policy.Decision) void {
            const a = Applied.of(p);
            a.acquire();
            t.conn.applied = a;
        }
    };

    fn registry(self: *Connection) *policy.Registry {
        return &self.shared.policies.registry;
    }

    /// Ends the program's side. Its socket is taken back from the registry first.
    fn endClient(self: *Connection, clean: bool) void {
        self.registry().detach(&self.entry, client_slot);
        self.client.end(clean);
    }

    fn endUpstream(self: *Connection, clean: bool) void {
        if (self.upstream.fd < 0) return;
        self.registry().detach(&self.entry, upstream_slot);
        self.upstream.end(clean);
    }

    /// Takes the connection out of the registry, once its sockets are closed and every value it
    /// held wiped, and lets go of its policy.
    fn leave(self: *Connection) void {
        self.registry().leave(&self.entry);
        if (self.applied) |a| a.release();
        self.applied = null;
    }

    fn refuse(self: *Connection, why: []const u8, alert: u8, hello: ?*const clienthello.Hello) void {
        self.refuseWithRule(why, alert, hello, "", self.registry().ruleVersion());
    }

    fn refuseWithRule(self: *Connection, why: []const u8, alert: u8, hello: ?*const clienthello.Hello, rule_id: []const u8, version: u64) void {
        var esc_buf: [300]u8 = undefined;
        const ech = if (hello) |h| h.has_ech else false;
        var addr_buf: [64]u8 = undefined;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"refused\",\"why\":\"{s}\",\"ech\":{},\"rule\":\"{s}\",\"rule_version\":{d}", .{ self.id, rec.esc(&esc_buf, self.host), self.dialedText(&addr_buf), why, ech, rule_id, version });
        // Refused at once and in TLS's own words, never left to time out. A connection a
        // narrowing cut may have its socket shut down already: nothing more can be said then.
        if (self.send_tls_alert) {
            const bytes = clienthello.alert(alert);
            self.client.writeAll(&bytes, 1000) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
        }
        self.endClient(false);
    }

    /// The program's hello, left unread for whoever takes the connection next. Null once the
    /// connection was refused for want of one. With `allow_plain_tcp`, what is no hello is an
    /// empty one, of a program that does not speak TLS.
    fn peekClientHello(self: *Connection, allow_plain_tcp: bool) ?clienthello.Hello {
        return self.readHello() catch |err| {
            switch (err) {
                error.NotTls, error.NotAClientHello => if (allow_plain_tcp) {
                    self.send_tls_alert = false;
                    return .{};
                },
                error.TimedOut, error.Closed, error.SplitAcrossRecords, error.Malformed => {},
            }
            self.refuse(switch (err) {
                error.TimedOut => "no-hello-in-time",
                error.Closed => "closed-before-hello",
                error.NotTls, error.NotAClientHello => "no-tls-hello",
                error.SplitAcrossRecords => "hello-in-several-records",
                error.Malformed => "hello-malformed",
            }, clienthello.alert_handshake_failure, null);
            return null;
        };
    }

    fn readHello(self: *Connection) (net.Error || clienthello.Error)!clienthello.Hello {
        var peeker: Peeker = .{ .fd = self.client.fd, .cancel = self.cancel, .deadline = net.deadlineIn(self.shared.timeouts.handshake_ms) };
        while (true) {
            const got = try peeker.more(&self.hello_buf);
            const len = try clienthello.recordLength(got) orelse continue;
            if (got.len < len) {
                // More than a socket is sure to hold: it is never there whole to look at, and
                // what sends it waits for room.
                if (len > hello_peek_max) return self.takeHello(len, peeker.deadline);
                continue;
            }
            if (builtin.is_test) if (self.shared.test_hello_came) |hook| hook.f(hook.ctx);
            // Past the deadline a hello is refused though it is whole: nothing is decided or
            // dialed for it.
            _ = try net.leftMs(peeker.deadline);
            return clienthello.parse(got[0..len]);
        }
    }

    /// The largest hello left in the socket. A Unix socket of macOS holds 8 KiB.
    const hello_peek_max = 4096;

    /// Takes the hello, `len` bytes, from the socket as it comes, by `deadline`.
    fn takeHello(self: *Connection, len: usize, deadline: i64) (net.Error || clienthello.Error)!clienthello.Hello {
        while (self.hello_taken < len) {
            const n = try self.client.readUntil(self.hello_buf[self.hello_taken..len], deadline);
            if (n == 0) return error.Closed;
            self.hello_taken += n;
        }
        return clienthello.parse(self.hello_buf[0..len]);
    }

    fn run(self: *Connection) void {
        const initial_mode = self.registry().mode();
        switch (initial_mode) {
            .closed => {
                self.refuse("network-closed", clienthello.alert_access_denied, null);
                return;
            },
            // The network stack hands over every connection to the placeholder range. An open
            // computer is given no placeholder, and may still hold one from before it was opened.
            // Any other address of the range is only what a proxy or VPN on this Mac answers with:
            // out of reach, and refused without waiting for a hello.
            .open => if (self.asked) |a| if (placeholders.isPlaceholder(a) and !self.shared.placeholders.given(a)) {
                self.dialed = a;
                self.send_tls_alert = false;
                self.refuse("destination-is-a-private-address", clienthello.alert_access_denied, null);
                return;
            },
            .limited => {},
        }
        const allow_plain_tcp = self.named == null and switch (initial_mode) {
            .open => true,
            .limited, .closed => false,
        };
        const hello = self.peekClientHello(allow_plain_tcp) orelse return;

        const name = hello.server_name orelse "";
        const seen: ?[]const u8 = if (hello.name_is_address) null else host_names.asRulesSee(name, &self.host_buf);
        const valid_name = seen != null;
        if (seen) |host| self.host = host;
        self.ech = hello.has_ech;
        if (self.named) |n| {
            if (!valid_name or !host_names.same(n, self.host)) {
                self.refuse("name-differs-from-proxy-request", clienthello.alert_access_denied, &hello);
                return;
            }
        }
        // Decided by the policy in force, and registered with it, in one step: a newer policy
        // applied after cuts it if it no longer allows it.
        const decision = self.registry().enter(&self.entry, .{
            .host = self.host,
            .no_name = name.len == 0,
            .name_is_address = name.len != 0 and !valid_name,
            .ech = hello.has_ech,
        }, Take{ .conn = self });
        switch (decision) {
            .refuse => |why| {
                if (self.entry.refusedRule().len > 0) self.shared.holds.decidedByRules(hold.Fingerprint.ofConnection(self.host, self.port).key);
                self.refuseWithRule(why, clienthello.alert_access_denied, &hello, self.entry.refusedRule(), self.entry.refused_version);
                return;
            },
            .pass => if (self.host.len > 0) self.shared.holds.decidedByRules(hold.Fingerprint.ofConnection(self.host, self.port).key),
            // Its requests are held one by one, also while a rule holds the whole host: a yes for the
            // connection is spent only by rules that let the host through.
            .read => {
                const fp = hold.Fingerprint.ofConnection(self.host, self.port);
                const lets_through = if (Shared.decideHook(self.shared, &fp)) |a| switch (a) {
                    .allow => true,
                    .hold, .deny => false,
                } else false;
                if (lets_through) self.shared.holds.decidedByRules(fp.key);
            },
            .hold => {},
        }
        var applied = self.applied orelse {
            self.refuse("no-policy", clienthello.alert_internal_error, &hello);
            return;
        };
        if (!self.registry().attach(&self.entry, client_slot, self.client.fd)) {
            self.refuse("policy-narrowed", clienthello.alert_access_denied, &hello);
            return;
        }
        var cfg = &applied.cfg;

        // A read host is held by its first request, which your ask then shows, not by a connection
        // that says nothing of it: the program's TLS ends here, and nothing of the host is looked
        // up or reached before a request is let go.
        switch (decision) {
            .hold => |after| switch (after) {
                .read => {
                    if (!self.givenAddress(&hello)) return;
                    self.unreached = true;
                    return self.endTls(applied, &hello);
                },
                .pass => {},
            },
            .refuse, .pass, .read => {},
        }

        // A held connection waits here for your answer, before anything of it goes anywhere
        // (`held-requests-and-asks`): no address is looked up upstream, no byte is sent.
        var yes: ?hold.Yes = null;
        const then: policy.Decision = switch (decision) {
            .hold => then: {
                const released = self.holdConnection(&hello) orelse return;
                yes = released;
                if (released == null) {
                    // A newer policy let it go, not your yes: it goes on as that policy decides
                    // it, with the secrets it attaches for the host.
                    if (self.applied) |a| a.release();
                    self.applied = null;
                    const again = self.registry().redecide(&self.entry, Take{ .conn = self });
                    applied = self.applied orelse {
                        self.refuse("policy-narrowed", clienthello.alert_access_denied, &hello);
                        return;
                    };
                    cfg = &applied.cfg;
                    break :then switch (again) {
                        .pass, .read => again,
                        .refuse, .hold => {
                            self.refuse("policy-narrowed", clienthello.alert_access_denied, &hello);
                            return;
                        },
                    };
                }
                break :then .pass;
            },
            .refuse, .pass, .read => decision,
        };
        const held = switch (decision) {
            .hold => true,
            .refuse, .pass, .read => false,
        };
        const address = self.addressOfHost(cfg, held, &hello) orelse return self.giveBack(yes);
        self.dialed = address;
        if (self.shared.dial.checked() and egress.isDeniedIp(address)) {
            self.giveBack(yes);
            self.refuse("destination-is-a-private-address", clienthello.alert_access_denied, &hello);
            return;
        }
        if (builtin.is_test and held) if (self.shared.test_resolved) |hook| hook.f(hook.ctx);
        // Decided again before it is forwarded: a deny in force now uses the yes up
        // (`DenyAlwaysWins`).
        if (yes) |y| {
            var rule_text: policy.RuleText = undefined;
            const now = self.registry().verdict(.{ .host = self.host }, false, &rule_text);
            if (now.v.denies() and !self.listedOrAllowed(now.v)) {
                self.shared.holds.useUp(y);
                self.refuseWithRule(policy.refusalOf(now.v), clienthello.alert_access_denied, &hello, now.rule, now.version);
                return;
            }
        }
        if (!self.connectHost(address, yes, &hello)) return;
        switch (then) {
            .pass => {
                // The yes is written spent before any byte of the connection goes on
                // (`YesSpentOnce`). One already spent, or used up by a deny meanwhile, lets
                // nothing through.
                if (yes) |y| {
                    // A connection whose program left while its host was reached goes no further,
                    // and its yes is there for the next one.
                    if (self.gone()) {
                        self.giveBack(yes);
                        self.endUpstream(false);
                        self.refuse(self.goneWhy(), clienthello.alert_access_denied, &hello);
                        return;
                    }
                    const fresh = self.shared.holds.spend(y) catch |err| switch (err) {
                        error.LogFailed => {
                            self.giveBack(yes);
                            self.endUpstream(false);
                            self.refuse("yes-not-written", clienthello.alert_internal_error, &hello);
                            return;
                        },
                    };
                    if (!fresh) {
                        self.endUpstream(false);
                        self.refuse("yes-already-used", clienthello.alert_access_denied, &hello);
                        return;
                    }
                }
                self.pass(&hello);
            },
            .read => self.endTls(applied, &hello),
            .refuse, .hold => {
                self.endUpstream(false);
                self.refuse("held", clienthello.alert_access_denied, &hello);
            },
        }
    }

    /// Where the host is reached. An open computer's, at the address it asked for: a fact. A
    /// limited computer's, at an address Ravine's resolver gave for the host its hello names, and
    /// no other (`name-lookups`). A host the configuration places is reached there. A
    /// placeholder Ravine gave for the host is never dialed: the host is looked up now, which
    /// only a host listed or let go by your yes reaches. Null once the connection was refused.
    fn addressOfHost(self: *Connection, cfg: *const config.Config, held: bool, hello: *const clienthello.Hello) ?net.Address {
        // A host a hold let go, or one a placeholder stands for, is looked up within Ravine's
        // limit on that wait: past it, the yes goes back for the next copy.
        const limit = self.registry().limits().resolve_ms;
        if (held) return cfg.addressOf(self.host) orelse self.lookUp(hello, limit);
        switch (cfg.mode) {
            .open => {
                // One given before you opened the computer, which it still holds, is no address.
                const kept = if (self.asked) |a| placeholders.isPlaceholder(a) and self.shared.placeholders.standsFor(a, self.host) else false;
                if (!kept) if (self.asked) |a| return a;
                return cfg.addressOf(self.host) orelse self.lookUp(hello, if (kept) limit else null);
            },
            .limited, .closed => {
                if (cfg.addressOf(self.host)) |a| return a;
                const asked = self.asked orelse return self.lookUp(hello, null);
                if (placeholders.isPlaceholder(asked) and self.shared.placeholders.standsFor(asked, self.host)) {
                    return self.lookUp(hello, limit);
                }
                if (self.shared.resolvedFor(asked, self.host)) return asked;
                self.dialed = asked;
                self.refuse("address-not-resolved-for-host", clienthello.alert_access_denied, hello);
                return null;
            },
        }
    }

    /// Why a host was not reached, as the record says it, and the TLS alert that says it to a
    /// program whose TLS did not end here.
    const Unreached = struct {
        why: []const u8,
        alert: u8 = clienthello.alert_internal_error,

        const narrowed: Unreached = .{ .why = "policy-narrowed", .alert = clienthello.alert_access_denied };

        fn ofDial(err: net.DialError) Unreached {
            return switch (err) {
                error.Denied => .{ .why = "destination-is-a-private-address", .alert = clienthello.alert_access_denied },
                error.TunnelDefault => .{ .why = net.NotDialed.tunnel_default.word() },
                error.NoRoute => .{ .why = net.NotDialed.no_route.word() },
                error.Closed, error.TimedOut => .{ .why = "host-out-of-reach" },
            };
        }
    };

    /// Reaches the host for the first time, once a request to it was let go: looks it up, dials it
    /// and shakes hands with it, each within its limit. Returns why it could not, or null once it
    /// is ready.
    fn reachHost(self: *Connection) ?[]const u8 {
        const applied = self.applied orelse return "policy-narrowed";
        const address = applied.cfg.addressOf(self.host) orelse switch (self.find(self.registry().limits().resolve_ms)) {
            .address => |a| a,
            .none => |not| return not.why,
        };
        self.dialed = address;
        if (self.shared.dial.checked() and egress.isDeniedIp(address)) return Unreached.ofDial(error.Denied).why;
        if (builtin.is_test) if (self.shared.test_resolved) |hook| hook.f(hook.ctx);
        self.upstream.fd = self.dialHost(address) catch |err| return self.notReached(err).why;
        self.upstream.cancel = self.cancel;
        if (!self.registry().attach(&self.entry, upstream_slot, self.upstream.fd)) {
            self.endUpstream(false);
            return "policy-narrowed";
        }
        const conn = self.startHostTls() catch |err| {
            const why = self.whyNoHostTls(err);
            self.noteHostHandshake();
            self.endUpstream(false);
            return why;
        };
        self.unreached = false;
        self.noteEnded(conn);
        return null;
    }

    /// Why `startHostTls` failed. A handshake that began failed, which `noteHostHandshake` records in
    /// full; before one, the policy cut the connection, the host closed it while roots were awaited,
    /// or there was nothing to check the host against.
    fn whyNoHostTls(self: *const Connection, err: (net.Error || error{NotSetUp})) []const u8 {
        if (self.upstream.conn != null) return "host-handshake-failed";
        if (self.entry.isCut()) return "policy-narrowed";
        return switch (err) {
            error.Closed => "host-out-of-reach",
            else => "tls-setup-failed",
        };
    }

    /// Records why the host's TLS handshake failed.
    fn noteHostHandshake(self: *Connection) void {
        const failed = self.upstream.conn orelse return;
        var f: tls.Fail = undefined;
        tls.stls_failure(failed, &f);
        var detail: [260]u8 = undefined;
        var esc_buf: [300]u8 = undefined;
        self.shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"host\",\"why\":\"{s}\",\"check\":\"{s}\",\"alert_received\":\"{s}\",\"detail\":\"{s}\"", .{
            self.id,                                                                 rec.esc(&esc_buf, self.host),                                       tls.whyHostSide(&f),
            if (f.verify != 0) std.mem.span(tls.stls_verify_text(f.verify)) else "", if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", rec.esc(&detail, f.text()),
        });
    }

    /// Records a connection whose TLS ends here on both sides, once both are ready.
    fn noteEnded(self: *Connection, up_conn: *tls.Conn) void {
        const client_conn = self.client.conn orelse return;
        var esc_buf: [300]u8 = undefined;
        var addr_buf: [64]u8 = undefined;
        var key_buf: [128]u8 = undefined;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"ended\",\"ech\":{},\"inside\":\"{s} {s}\",\"outside\":\"{s} {s}\"{s}", .{
            self.id,                                     rec.esc(&esc_buf, self.host),               self.dialedText(&addr_buf),              self.ech,
            std.mem.span(tls.stls_version(client_conn)), std.mem.span(tls.stls_cipher(client_conn)), std.mem.span(tls.stls_version(up_conn)), std.mem.span(tls.stls_cipher(up_conn)),
            self.keyFields(&key_buf),
        });
    }

    /// Opens the host's side at `address`. When it cannot, gives `yes` back, refuses the
    /// connection and returns false.
    fn connectHost(self: *Connection, address: net.Address, yes: ?hold.Yes, hello: *const clienthello.Hello) bool {
        self.upstream.fd = self.dialHost(address) catch |err| {
            self.giveBack(yes);
            const not = self.notReached(err);
            self.refuse(not.why, not.alert, hello);
            return false;
        };
        self.upstream.cancel = self.cancel;
        if (self.registry().attach(&self.entry, upstream_slot, self.upstream.fd)) return true;
        self.giveBack(yes);
        self.endUpstream(false);
        self.refuse("policy-narrowed", clienthello.alert_access_denied, hello);
        return false;
    }

    /// Dials the host. A cut ends the dial at once.
    fn dialHost(self: *Connection, address: net.Address) net.DialError!net.Fd {
        var wake = policy.Wake.start(self.registry(), &self.entry, upstream_slot) orelse return error.Closed;
        defer wake.end();
        var dial = self.shared.dial;
        dial.cancel = self.cancel;
        dial.also = wake.fd();
        return net.connectTcpWith(address, self.shared.timeouts.connect_ms, dial);
    }

    /// Why a dial failed: a newer policy that cut the connection ended it, or what `err` says.
    fn notReached(self: *Connection, err: net.DialError) Unreached {
        return if (self.entry.isCut()) Unreached.narrowed else Unreached.ofDial(err);
    }

    /// Shakes hands with the host as the one the hello names, its certificate checked for that
    /// name. HTTP/1.1 is the one protocol offered: the one the boundary reads.
    fn startHostTls(self: *Connection) (net.Error || error{NotSetUp})!*tls.Conn {
        const deadline = net.deadlineIn(self.shared.timeouts.handshake_ms);
        // A policy that cuts the connection meanwhile shuts its host's socket, which ends the wait.
        const ctx = try self.shared.host_side.getUntil(deadline, self.cancel, self.upstream.fd);
        var host_z: [255:0]u8 = undefined;
        @memcpy(host_z[0..self.host.len], self.host);
        host_z[self.host.len] = 0;
        const alpn_wire = "\x08http/1.1";
        const conn = tls.stls_client_new(ctx, self.upstream.fd, &host_z, alpn_wire.ptr, alpn_wire.len) orelse return error.NotSetUp;
        self.upstream.conn = conn;
        try self.upstream.handshake(try net.leftMs(deadline));
        return conn;
    }

    /// Whether a verdict that denies is only a host no rule allows, on a connection your yes let
    /// go: the yes allows it. A deny rule, or a closed computer, still refuses.
    fn listedOrAllowed(self: *Connection, v: rules.Verdict) bool {
        _ = self;
        return switch (v.by) {
            .none, .list, .open, .ask_unlisted => v.action == null,
            .rule, .closed => false,
        };
    }

    /// Gives back the yes a released connection carries: it ended without being forwarded
    /// (`YesNeverLost`).
    fn giveBack(self: *Connection, yes: ?hold.Yes) void {
        const y = yes orelse return;
        const fp = hold.Fingerprint.ofConnection(self.host, self.port);
        self.shared.holds.giveBack(y, &fp);
    }

    /// Whether a connection about to be held came by a name, or by an address Ravine gave for this
    /// host. One that did not is refused.
    fn givenAddress(self: *Connection, hello: *const clienthello.Hello) bool {
        const a = self.asked orelse return true;
        if (if (placeholders.isPlaceholder(a)) self.shared.placeholders.standsFor(a, self.host) else self.shared.resolvedFor(a, self.host)) return true;
        self.dialed = a;
        self.refuse("address-not-resolved-for-host", clienthello.alert_access_denied, hello);
        return false;
    }

    /// Holds the connection for your answer. Returns the yes that let it go, or null once it
    /// was refused here: by Ravine's limit, because the program left, by a rule or by you. Only
    /// a connection that reached Ravine by its address may be held: a placeholder Ravine gave for
    /// this host, or an address it resolved for it.
    fn holdConnection(self: *Connection, hello: *const clienthello.Hello) ??hold.Yes {
        if (!self.givenAddress(hello)) return null;
        var w: hold.Waiter = .{ .fp = hold.Fingerprint.ofConnection(self.host, self.port) };
        const outcome = self.shared.holds.admitAndWait(&w, .hold, net.monotonicMs() + self.registry().limits().hold_ms, self, Connection.gone, self.shared.hold_slice_ms) catch |err| switch (err) {
            error.Full, error.LogFailed => {
                self.refuse("hold-not-written", clienthello.alert_internal_error, hello);
                return null;
            },
        };
        switch (outcome) {
            .go => |y| {
                if (!self.registry().release(&self.entry, y != null)) {
                    self.giveBack(y);
                    self.refuse("policy-narrowed", clienthello.alert_access_denied, hello);
                    return null;
                }
                self.shared.record.write("\"kind\":\"hold-ended\",\"id\":{d},\"how\":\"{s}\",\"fingerprint\":\"{x}\"", .{ self.id, if (y) |_| "allowed-by-you" else "allowed-by-rule", w.fp.key });
                return y;
            },
            .refuse => |why| {
                self.shared.record.write("\"kind\":\"hold-ended\",\"id\":{d},\"how\":\"{t}\",\"fingerprint\":\"{x}\"", .{ self.id, why, w.fp.key });
                // A connection Ravine does not read carries no words: it is refused in TLS's own
                // terms. One whose program left is told nothing.
                switch (why) {
                    .closed => if (self.entry.isCut())
                        self.refuse("policy-narrowed", clienthello.alert_access_denied, hello)
                    else
                        self.endClient(false),
                    .rule => {
                        var rt: policy.RuleText = undefined;
                        const now = self.registry().verdict(.{ .host = self.host }, false, &rt);
                        self.refuseWithRule(policy.refusalOf(now.v), clienthello.alert_access_denied, hello, now.rule, now.version);
                    },
                    .you => self.refuse("denied-by-you", clienthello.alert_access_denied, hello),
                    .other_copy => self.refuse("another-copy-went-on", clienthello.alert_access_denied, hello),
                    .full => self.refuse("too-many-held", clienthello.alert_access_denied, hello),
                    .limit, .stopped => self.refuse("held-and-not-answered", clienthello.alert_access_denied, hello),
                }
                return null;
            },
        }
    }

    /// Whether the program of a held connection left: it closed its side, or a newer policy cut
    /// the connection.
    fn gone(self: *Connection) bool {
        if (self.entry.isCut()) return true;
        return peerGone(self.client.fd, true);
    }

    /// Why a connection that is `gone` is, for the record.
    fn goneWhy(self: *const Connection) []const u8 {
        return if (self.entry.isCut()) "policy-narrowed" else "program-left";
    }

    /// Whether the program of a held request left. A program on a plain connection may close
    /// its writing side once its request is sent and still read the reply: only a reset says it
    /// left. One on TLS says it is done with a TLS goodbye first, and never half-closes the
    /// socket under a request it waits on.
    fn requestGone(self: *Connection) bool {
        if (self.entry.isCut()) return true;
        return peerGone(self.client.fd, self.client.conn != null);
    }

    /// Opens the host's side again, at the address it was decided for, decided again by the
    /// policy in force first: the host closed it while a request on it was held. Returns
    /// whether it is open.
    fn reopenUpstream(self: *Connection) bool {
        const address = self.dialed orelse return false;
        const was_tls = self.upstream.conn != null;
        const read_total = self.upstream.read_total;
        const written_total = self.upstream.written_total;
        self.endUpstream(false);
        if (self.registry().gate(&self.entry) == null) return false;
        const fd = self.dialHost(address) catch |err| switch (err) {
            error.Denied, error.TunnelDefault, error.NoRoute, error.Closed, error.TimedOut => return false,
        };
        self.upstream = .{ .fd = fd, .cancel = self.cancel, .read_total = read_total, .written_total = written_total };
        if (!self.registry().attach(&self.entry, upstream_slot, fd)) {
            self.endUpstream(false);
            return false;
        }
        if (was_tls) _ = self.startHostTls() catch {
            self.endUpstream(false);
            return false;
        };
        var esc_buf: [300]u8 = undefined;
        self.shared.record.write("\"kind\":\"host-reconnected\",\"id\":{d},\"host\":\"{s}\"", .{ self.id, rec.esc(&esc_buf, self.host) });
        if (builtin.is_test) if (self.shared.test_reconnected) |hook| hook.f(hook.ctx);
        return true;
    }

    /// `find`, which refuses the connection and returns null when there is no address.
    fn lookUp(self: *Connection, hello: *const clienthello.Hello, limit_ms: ?u32) ?net.Address {
        switch (self.find(limit_ms)) {
            .address => |a| return a,
            .none => |not| {
                self.refuse(not.why, not.alert, hello);
                return null;
            },
        }
    }

    /// Looks the host up with Ravine's resolver, its waits upstream ending within `limit_ms` in
    /// all when given: an address a connection may reach, or why there is none.
    fn find(self: *Connection, limit_ms: ?u32) union(enum) { address: net.Address, none: Unreached } {
        var up = self.shared.upstream;
        if (limit_ms) |ms| up = up.within(ms);
        up.cancel = self.cancel;
        const resolved = resolved: {
            // A cut ends the lookup at once.
            var wake = policy.Wake.start(self.registry(), &self.entry, upstream_slot) orelse return .{ .none = Unreached.narrowed };
            defer wake.end();
            up.cut = wake.fd();
            break :resolved dns.resolveHost(up, self.host, self.port);
        };
        if (!self.registry().check(&self.entry)) return .{ .none = Unreached.narrowed };
        return switch (resolved) {
            .found => |a| .{ .address = a },
            .refused => .{ .none = .{ .why = "name-is-a-private-address", .alert = clienthello.alert_access_denied } },
            .not_found => .{ .none = .{ .why = "name-not-found", .alert = clienthello.alert_unrecognized_name } },
            .no_answer => .{ .none = .{ .why = "host-out-of-reach" } },
            .not_dialed => |why| .{ .none = .{ .why = why.word() } },
        };
    }

    /// Passes the connection unread: the bytes go both ways as they come.
    fn pass(self: *Connection, hello: *const clienthello.Hello) void {
        var esc_buf: [300]u8 = undefined;
        tunnel(&self.client, &self.upstream, self.hello_buf[0..self.hello_taken], self.shared.timeouts);
        var addr_buf: [64]u8 = undefined;
        var key_buf: [128]u8 = undefined;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"passed\",\"ech\":{},\"sent\":{d},\"received\":{d}{s}", .{
            self.id,                  rec.esc(&esc_buf, self.host), self.dialedText(&addr_buf), hello.has_ech, self.upstream.written_total, self.client.written_total,
            self.keyFields(&key_buf),
        });
        self.endClient(false);
        self.endUpstream(false);
    }

    /// Why the TLS with the program failed. A program refuses a certificate whose authority ended with
    /// one of several alerts, each library its own, and only a restart makes a new authority.
    fn computerHandshakeWhy(self: *const Connection, failure: *const tls.Fail) []const u8 {
        const why = tls.whyComputerSide(failure);
        if (!std.mem.eql(u8, why, "certificate-refused")) return why;
        const authority = std.crypto.Certificate.parse(.{ .buffer = self.shared.authority.cert, .index = 0 }) catch return why;
        const ended = @divTrunc(net.nowMs(), 1000) > authority.validity.not_after;
        return if (ended) "authority-ended-restart-the-computer" else why;
    }

    /// Ends the TLS of both sides here and relays the requests inside. The host of an `unreached`
    /// connection is reached once a request to it is let go.
    fn endTls(self: *Connection, applied: *Applied, hello: *const clienthello.Hello) void {
        const shared = self.shared;
        var esc_buf: [300]u8 = undefined;
        const host_esc = rec.esc(&esc_buf, self.host);

        // The host first: the program gets no answer until the host is known to be the real one.
        const up_conn: ?*tls.Conn = if (self.unreached) null else self.startHostTls() catch {
            if (self.upstream.conn == null) {
                self.endUpstream(false);
                if (self.entry.isCut())
                    self.refuse("policy-narrowed", clienthello.alert_access_denied, hello)
                else
                    self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
                return;
            }
            self.noteHostHandshake();
            self.endUpstream(false);
            const bytes = clienthello.alert(clienthello.alert_handshake_failure);
            self.client.writeAll(&bytes, 1000) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
            self.endClient(false);
            return;
        };

        var leaf_buf: [leaf_der_max]u8 = undefined;
        const leaf = shared.leafFor(self.host, &leaf_buf) catch {
            self.endUpstream(true);
            self.refuse("certificate-not-made", clienthello.alert_internal_error, hello);
            return;
        };
        // The one protocol selected for the program, when it offers any: the one the boundary reads.
        const offers_any = hello.alpn_len > 0;
        const client_conn = tls.stls_server_new(shared.server_ctx, self.client.fd, leaf.ptr, leaf.len, if (offers_any) "http/1.1" else null) orelse {
            self.endUpstream(true);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        };
        self.client.conn = client_conn;
        if (self.hello_taken > 0 and tls.stls_read_first(client_conn, &self.hello_buf, self.hello_taken) == 0) {
            self.endUpstream(true);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        }
        self.client.handshake(shared.timeouts.handshake_ms) catch {
            var f: tls.Fail = undefined;
            tls.stls_failure(client_conn, &f);
            var detail: [260]u8 = undefined;
            shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"computer\",\"why\":\"{s}\",\"alert_received\":\"{s}\",\"alert_sent\":\"{s}\",\"certificate_sent\":{},\"detail\":\"{s}\"", .{
                self.id,                                                            host_esc,                                                   self.computerHandshakeWhy(&f),
                if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", if (f.alert_sent >= 0) tls.alertName(f.alert_sent) else "", f.cert_sent != 0,
                rec.esc(&detail, f.text()),
            });
            self.endClient(false);
            self.endUpstream(true);
            return;
        };
        // The library read the same name this boundary decided by.
        const same_name = if (tls.stls_server_name(client_conn)) |lib_name| host_names.same(std.mem.span(lib_name), self.host) else false;
        if (!same_name) {
            shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"refused\",\"why\":\"name-read-differently\"", .{ self.id, host_esc });
            self.endClient(false);
            self.endUpstream(true);
            return;
        }
        if (up_conn) |conn| self.noteEnded(conn);
        self.exchange(applied);
    }

    /// Reads the connection's requests and replies until it ends, then ends both sides.
    fn exchange(self: *Connection, applied: *Applied) void {
        var esc_buf: [300]u8 = undefined;
        const host_esc = rec.esc(&esc_buf, self.host);
        var ex = Exchange.create(self, applied) catch {
            self.endClient(false);
            self.endUpstream(true);
            return;
        };
        const clean = ex.run();
        const requests = ex.requests;
        // Its buffers wiped before the connection may leave.
        ex.destroy();
        self.shared.record.write("\"kind\":\"closed\",\"id\":{d},\"host\":\"{s}\",\"requests\":{d},\"sent\":{d},\"received\":{d}", .{ self.id, host_esc, requests, self.upstream.written_total, self.client.written_total });
        self.endClient(clean);
        self.endUpstream(true);
    }
};

/// Whether the peer of `fd` left, even with bytes of it still unread: a held connection's hello
/// stays in the socket while it waits. A reset or an error always says so; the end of what the
/// peer sends only when `end_is_gone`. Uses `EV_EOF` of kqueue on macOS, and `poll` on Linux.
pub fn peerGone(fd: net.Fd, end_is_gone: bool) bool {
    if (builtin.os.tag.isDarwin()) {
        const kq = c.kqueue();
        if (kq < 0) return false;
        defer _ = c.close(kq);
        var change: c.Kevent = .{ .ident = @intCast(fd), .filter = c.EVFILT.READ, .flags = c.EV.ADD | c.EV.ONESHOT, .fflags = 0, .data = 0, .udata = 0 };
        var got: [1]c.Kevent = undefined;
        const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
        const n = c.kevent(kq, @ptrCast(&change), 1, &got, 1, &zero);
        if (n <= 0) return false;
        if (got[0].flags & c.EV.EOF == 0) return false;
        // `fflags` holds the socket's error on a reset.
        return end_is_gone or got[0].fflags != 0;
    }
    // `POLLRDHUP`, which Zig's `std` does not name: `HUP` comes only once both sides ended.
    const rdhup: i16 = 0x2000;
    const ended: i16 = if (end_is_gone) rdhup else 0;
    var p = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN | ended, .revents = 0 }};
    if (c.poll(&p, 1, 0) <= 0) return false;
    return p[0].revents & (c.POLL.HUP | c.POLL.ERR | ended) != 0;
}

/// Copies bytes both ways, unread. A side that ends is told to the other by a half-close, so a
/// program that closes its writing side after its request still reads the reply, and the
/// connection ends once both sides did. A side that is reset ends both at once.
///
/// A program that is gone and one that only finished sending look alike until something is
/// written to it, so one that left keeps its connection until its host speaks, which shows it
/// gone, or ends, or nothing moved for `Timeouts.idle_ms`.
/// `first` was already taken from the program, and goes before the rest.
fn tunnel(client: *net.Stream, upstream: *net.Stream, first: []const u8, timeouts: Timeouts) void {
    var up_buf: [read_max]u8 = undefined;
    @memcpy(up_buf[0..first.len], first);
    var down_buf: [read_max]u8 = undefined;
    var t: Tunnel = .{
        .up = .{ .from = client, .to = upstream, .buf = &up_buf, .end = first.len },
        .down = .{ .from = upstream, .to = client, .buf = &down_buf },
        .half_close = true,
        .idle_ms = timeouts.tunnel_idle_ms,
        .ended_idle_ms = timeouts.idle_ms,
    };
    // Only a host's frames are refused, and none are read here.
    _ = t.run();
}

/// One way of a tunnel. It reads only once all it read before was written, so it holds at most
/// one piece, and each way waits for its own two sockets: a side that does not read never keeps
/// the tunnel from reading what that side sends.
const Flow = struct {
    from: *net.Stream,
    to: *net.Stream,
    buf: []u8,
    /// What of `buf` waits to be written, when no `frames` hold it.
    start: usize = 0,
    end: usize = 0,
    /// Told the bytes that go this way.
    tap: ?*Tap = null,
    /// Inspects what comes from a host, and holds what may go on of it.
    frames: ?*HostFrames = null,
    state: enum {
        /// Reads and writes.
        open,
        /// The side it reads takes nothing more: what that side already sent is read without
        /// waiting for more, then it is `ending`.
        draining,
        /// Nothing more is read: what is held is still written.
        ending,
        /// Nothing more goes this way.
        done,
    } = .open,
    /// Which side is known to be gone, by a reset or because it takes nothing more.
    lost: enum { none, from, to } = .none,
    /// The last try to read or to write waits for the other thing than its own, as TLS may.
    crossed: bool = false,

    fn pending(w: *const Flow) []const u8 {
        return if (w.frames) |f| f.outgoing() else w.buf[w.start..w.end];
    }

    fn took(w: *Flow, n: usize) HostFrames.FeedError!void {
        if (w.frames) |f| return f.feed(w.buf[0..n], net.monotonicMs());
        if (w.tap) |t| t.bytes(w.buf[0..n]);
        w.start = 0;
        w.end = n;
    }

    fn wrote(w: *Flow, n: usize) void {
        if (w.frames) |f| f.wrote(n) else w.start += n;
    }

    /// Reads, or writes what is held, as far as the sockets let it without waiting, one piece at
    /// most. Returns whether anything moved.
    fn step(w: *Flow, half_close: bool) HostFrames.FeedError!bool {
        w.crossed = false;
        var moved = false;
        while (true) {
            const held = w.pending();
            if (held.len > 0) {
                if (w.frames) |f| if (w.tap) |t| f.tell(t);
                switch (w.to.tryWrite(held) catch return w.lose(.to, moved)) {
                    .moved => |n| {
                        w.wrote(n);
                        moved = true;
                        if (w.pending().len > 0) return true;
                    },
                    .want_read => {
                        w.crossed = true;
                        return moved;
                    },
                    .want_write => return moved,
                    .ended => return w.lose(.to, moved),
                }
            }
            switch (w.state) {
                .open, .draining => {
                    // One piece at a time, so that neither way keeps the other waiting.
                    if (moved) return true;
                    switch (w.from.tryRead(w.buf) catch return w.lose(.from, moved)) {
                        .moved => |n| {
                            try w.took(n);
                            moved = true;
                            if (w.pending().len == 0) return true;
                        },
                        .want_read => {
                            if (w.isOpen()) return moved;
                            w.lost = .from;
                            w.state = .ending;
                        },
                        .want_write => {
                            w.crossed = true;
                            return moved;
                        },
                        .ended => w.state = .ending,
                    }
                },
                .ending => {
                    if (w.frames) |f| {
                        try f.finish();
                        if (w.pending().len > 0) continue;
                    }
                    if (half_close) _ = c.shutdown(w.to.fd, c.SHUT.WR);
                    w.state = .done;
                    return true;
                },
                .done => return moved,
            }
        }
    }

    fn lose(w: *Flow, side: @FieldType(Flow, "lost"), moved: bool) bool {
        w.lost = side;
        w.state = .done;
        return moved;
    }

    fn isDone(w: *const Flow) bool {
        return switch (w.state) {
            .done => true,
            .open, .draining, .ending => false,
        };
    }

    fn isOpen(w: *const Flow) bool {
        return switch (w.state) {
            .open => true,
            .draining, .ending, .done => false,
        };
    }
};

/// The bytes of a connection going both ways at once.
const Tunnel = struct {
    /// From the program to its host.
    up: Flow,
    /// From the host to the program.
    down: Flow,
    /// Whether the end of one side is told to the other, and the other way goes on. Else the end
    /// of one side ends both, once what was read is written.
    half_close: bool,
    /// How long nothing may move, either way, while both sides are open.
    idle_ms: i32,
    /// How long nothing may move once a side ended.
    ended_idle_ms: i32,

    fn bothOpen(t: *const Tunnel) bool {
        return t.up.isOpen() and t.down.isOpen();
    }

    /// Runs until both ways are done, nothing moved for as long as it may, or the connection is
    /// cancelled. Returns why the host's frames could not be read or searched, if that ended it.
    fn run(t: *Tunnel) ?HostFrames.FeedError {
        var deadline = net.deadlineIn(t.idle_ms);
        while (true) {
            var moved = false;
            const were_open = t.bothOpen();
            for ([_]*Flow{ &t.up, &t.down }, [_]*Flow{ &t.down, &t.up }) |w, other| {
                if (w.isDone()) continue;
                if (w.step(t.half_close) catch |err| return err) moved = true;
                switch (w.lost) {
                    .none => if (!t.half_close and !w.isOpen() and other.isOpen()) {
                        other.state = .ending;
                    },
                    // Nothing can be written to the side that is gone.
                    .from => other.state = .done,
                    // It may have said why before it left.
                    .to => if (other.isOpen()) {
                        other.state = .draining;
                    },
                }
            }
            if (t.up.isDone() and t.down.isDone()) return null;
            const open = t.bothOpen();
            if (moved or open != were_open) deadline = net.deadlineIn(if (open) t.idle_ms else t.ended_idle_ms);
            // After what came was read: what waits of a message is searched with it first.
            if (t.down.frames) |f| if (f.letGo(net.monotonicMs())) continue;
            t.wait(deadline) catch return null;
        }
    }

    /// Whether the host was reset, or left without saying so in TLS: what the program got may be
    /// cut short.
    fn wasCut(t: *const Tunnel) bool {
        return switch (t.down.lost) {
            .from => true,
            .none, .to => t.down.from.cut_short,
        };
    }

    /// Waits until one of the ways may go on.
    fn wait(t: *const Tunnel, deadline: i64) net.Error!void {
        const program = t.up.from;
        const host = t.up.to;
        var fds = [3]c.pollfd{
            .{ .fd = -1, .events = 0, .revents = 0 },
            .{ .fd = -1, .events = 0, .revents = 0 },
            .{ .fd = if (program.cancel >= 0) program.cancel else host.cancel, .events = c.POLL.IN, .revents = 0 },
        };
        var now = false;
        for ([_]*const Flow{ &t.up, &t.down }) |w| {
            if (w.isDone()) continue;
            const writes = w.pending().len > 0;
            const s = if (writes) w.to else w.from;
            // A way that has nothing to write and reads no more goes on at once.
            if (!writes and (!w.isOpen() or s.buffered())) now = true;
            const p = &fds[if (s == program) 0 else 1];
            p.fd = s.fd;
            p.events |= if (writes != w.crossed) c.POLL.OUT else c.POLL.IN;
        }
        const due = if (t.down.frames) |f| f.due() orelse deadline else deadline;
        net.pollUntil(&fds, if (now) net.monotonicMs() else @min(due, deadline)) catch |err| switch (err) {
            error.TimedOut => if (!now and due >= deadline) return err,
            error.Closed => return err,
        };
    }
};

/// The frames a host sends after `101`, inspected frame by frame (`ending-the-encrypted-connection-v2`):
/// the text of all messages is one text to the search when secrets are attached, however each came,
/// as a value may be cut over several. What came as it is is changed in place. A
/// `permessage-deflate` message is held whole, decoded (bounded against decompression bombs) and
/// searched before a single byte is forwarded, and one with a value in it is refused: it cannot be
/// changed. Control frames are searched whole.
const HostFrames = struct {
    r: ?*redact.Redactor,
    set: ?*const match.Set,
    gpa: std.mem.Allocator,
    split: ws.Splitter = .{},
    server_no_context_takeover: bool = false,
    control: [14 + 125]u8 = undefined,
    control_len: usize = 0,
    control_removals: redact.Removals = .{},
    /// With no search: the bytes to forward, how many were, and how many may be. A compressed
    /// message goes on once the whole of it was decoded.
    out: std.ArrayList(u8) = .empty,
    out_sent: usize = 0,
    out_ready: usize = 0,
    /// With a search, the redactor holds them, in a buffer that grows: what it takes past its first
    /// size, `buf_first`.
    share: Share = .{ .room = null },
    buf_first: usize = 0,
    comp_active: bool = false,
    /// How many bytes the compressed message under way took so far, or came as they are since the
    /// last one.
    taken: usize = 0,
    comp_dec: ?decode.Decoder = null,
    comp_scratch: ?[]u8 = null,
    /// The search of compressed messages as they came: what the decoder steps over reaches the
    /// program too.
    raw: ?*guard.StreamDetectors = null,
    /// When the bytes being read came.
    now: i64 = 0,
    /// How many bytes of `outgoing` the reading map was handed.
    told: usize = 0,

    const FeedError = ws.Splitter.SplitError || redact.Redactor.Error || decode.Error || error{ OutOfMemory, ValueInCompressedFrame };

    const CompSink = struct {
        f: *HostFrames,
        failed: ?FeedError = null,
        pub fn plain(s: *CompSink, bytes: []const u8) void {
            if (s.failed != null) return;
            const r = s.f.r orelse return;
            r.coded(bytes) catch |err| {
                s.failed = err;
            };
        }
    };

    fn deinit(f: *HostFrames) void {
        if (f.comp_scratch) |sc| {
            std.crypto.secureZero(u8, sc);
            f.gpa.free(sc);
            f.comp_scratch = null;
        }
        f.out.deinit(f.gpa);
        f.share.drop();
        if (f.comp_dec) |*d| d.deinit();
        f.comp_dec = null;
        if (f.raw) |d| d.destroy(f.gpa);
        f.raw = null;
    }

    fn ensureComp(f: *HostFrames) (decode.Error || error{OutOfMemory})!void {
        if (f.comp_scratch == null) f.comp_scratch = try f.gpa.alloc(u8, 16 * 1024);
        if (f.comp_dec == null) f.comp_dec = try decode.Decoder.initRaw(ws_decode_max);
        if (f.set) |set| {
            if (f.raw == null) f.raw = try guard.StreamDetectors.create(f.gpa, set);
        }
    }

    /// Ends the connection once a value was found in a compressed message that waits: none of the
    /// bytes held for it go on.
    fn refuseFound(f: *const HostFrames) error{ValueInCompressedFrame}!void {
        const in_text = if (f.r) |r| r.in_coded else false;
        const as_sent = if (f.raw) |d| d.found() else false;
        if (in_text or as_sent) return error.ValueInCompressedFrame;
    }

    /// Makes room in the redactor for `n` more bytes.
    fn makeRoom(f: *HostFrames, r: *redact.Redactor, n: usize) FeedError!void {
        if (n <= r.buf.len - r.len) return;
        if (f.buf_first == 0) f.buf_first = r.buf.len;
        const needed = r.len + n;
        // Twice as large, so that a large message is not moved each time more of it comes.
        const size = if (f.share.set(@max(2 * r.buf.len, needed) - f.buf_first)) @max(2 * r.buf.len, needed) else size: {
            if (!f.share.set(needed - f.buf_first)) return error.HeldTooMuch;
            break :size needed;
        };
        try r.grow(f.gpa, size);
    }

    /// Gives back what a large message took.
    fn giveBack(f: *HostFrames, r: *redact.Redactor) void {
        if (f.buf_first == 0 or r.buf.len == f.buf_first or r.len > f.buf_first / 2) return;
        // With no memory for the smaller one, the larger one stays, and is still counted.
        r.grow(f.gpa, f.buf_first) catch return;
        f.share.drop();
    }

    /// Takes bytes that go on as they are, once those before them do.
    fn emitFraming(f: *HostFrames, bytes: []const u8) FeedError!void {
        f.taken += bytes.len;
        if (f.comp_active and f.taken > ws_hold_max) return error.HeldTooMuch;
        if (f.r) |r| {
            // A host can send without end what adds nothing to the text, so that nothing before it
            // goes on. A compressed message that still waits before it was counted by itself.
            const waits = r.waiting();
            if (waits > 0 and @min(f.taken, waits + bytes.len) > ws_hold_max) return error.HeldTooMuch;
            try f.makeRoom(r, bytes.len);
            return r.framing(bytes);
        }
        if (f.comp_active and !f.share.add(bytes.len)) return error.HeldTooMuch;
        try f.out.appendSlice(f.gpa, bytes);
        if (!f.comp_active) f.out_ready = f.out.items.len;
    }

    fn startCompressed(f: *HostFrames) FeedError!void {
        try f.ensureComp();
        f.comp_active = true;
        f.taken = 0;
        if (f.r) |r| try r.startCoded();
    }

    fn finishCompressed(f: *HostFrames) FeedError!void {
        const sc = f.comp_scratch orelse return error.BadCoding;
        var sink: CompSink = .{ .f = f };
        if (f.comp_dec) |*d| {
            try d.endMessage(sc, &sink);
        }
        if (f.raw) |d| d.finish();
        try f.refuseFound();
        if (sink.failed) |err| return err;
        if (f.raw) |d| d.reset();
        f.comp_active = false;
        f.taken = 0;
        if (f.r) |r| {
            r.endCoded();
        } else {
            f.out_ready = f.out.items.len;
            f.share.drop();
        }
        f.endMessage();
        if (f.server_no_context_takeover) {
            if (f.comp_dec) |*d| d.deinit();
            f.comp_dec = null;
        }
    }

    /// Takes the next bytes the host sent, which came at `now`.
    fn feed(f: *HostFrames, bytes: []const u8, now: i64) FeedError!void {
        f.now = now;
        var rest = bytes;
        while (rest.len > 0) {
            const seg = try f.split.next(rest);
            const b = rest[0..seg.len];
            rest = rest[seg.len..];
            switch (seg.kind) {
                .partial => {},
                .header => {
                    const h = f.split.headerBytes();
                    if (f.split.hdr.control) {
                        @memcpy(f.control[0..h.len], h);
                        f.control_len = h.len;
                        if (seg.end) try f.controlDone();
                    } else {
                        if (seg.compressed and !f.comp_active) try f.startCompressed();
                        try f.emitFraming(h);
                        if (seg.message_end) try f.messageDone(seg.compressed);
                    }
                },
                .data => {
                    if (seg.compressed) {
                        try f.emitFraming(b);
                        if (f.raw) |d| d.feed(b);
                        const sc = f.comp_scratch orelse return error.BadCoding;
                        var sink: CompSink = .{ .f = f };
                        if (f.comp_dec) |*d| try d.feed(b, sc, &sink);
                        try f.refuseFound();
                        if (sink.failed) |err| return err;
                    } else if (f.r) |r| {
                        f.taken += b.len;
                        try f.makeRoom(r, b.len);
                        try r.content(b);
                        // The value starts in a compressed message that waits: neither goes on.
                        try f.refuseFound();
                    } else {
                        try f.emitFraming(b);
                    }
                    if (seg.message_end) try f.messageDone(seg.compressed);
                },
                .control => {
                    @memcpy(f.control[f.control_len..][0..b.len], b);
                    f.control_len += b.len;
                    if (seg.end) try f.controlDone();
                },
            }
        }
    }

    fn messageDone(f: *HostFrames, compressed: bool) FeedError!void {
        if (compressed) try f.finishCompressed() else f.endMessage();
    }

    /// The program may have to answer what came before its host says more: what waits of it goes on
    /// at `letGo` at the latest.
    fn endMessage(f: *HostFrames) void {
        if (f.r) |r| r.endMessage(f.now + redact.end_wait_ms);
    }

    /// A control frame is whole: its payload is searched whole, then the frame goes on.
    fn controlDone(f: *HostFrames) FeedError!void {
        const payload = f.control[f.split.headerBytes().len..f.control_len];
        if (f.set) |set| {
            try escaped.redactAll(f.gpa, set, payload, &f.control_removals, .{});
        }
        try f.emitFraming(f.control[0..f.control_len]);
        f.control_len = 0;
        // A ping between two frames of a message is answered too.
        f.endMessage();
    }

    /// When `letGo` has something to let go of.
    fn due(f: *const HostFrames) ?i64 {
        return if (f.r) |r| r.due() else null;
    }

    /// Lets go of what waited long enough. Returns whether anything did.
    fn letGo(f: *HostFrames, now: i64) bool {
        const at = f.due() orelse return false;
        if (at > now) return false;
        if (f.r) |r| r.letGo(now);
        return true;
    }

    /// What may go to the program now, or its first part. The same bytes until `wrote`, as long
    /// as nothing is fed.
    fn outgoing(f: *const HostFrames) []const u8 {
        return if (f.r) |r| r.ready() else f.out.items[f.out_sent..f.out_ready];
    }

    /// Hands `tap` what of `outgoing` it was not handed yet, before any of it is sent: a reply's
    /// reading map reads its messages as the program receives them, every value of a secret in them
    /// replaced (`reading-maps-and-provider-extensions`), and the record has a tool call before the
    /// program can act on it.
    fn tell(f: *HostFrames, tap: *Tap) void {
        const out = f.outgoing();
        if (f.told < out.len) tap.bytes(out[f.told..]);
        f.told = out.len;
    }

    /// The first `n` bytes of `outgoing` were sent.
    fn wrote(f: *HostFrames, n: usize) void {
        f.told -|= n;
        if (f.r) |r| {
            r.consume(n);
            return f.giveBack(r);
        }
        f.out_sent += n;
        if (f.out_sent < f.out_ready) return;
        f.out.replaceRangeAssumeCapacity(0, f.out_ready, &.{});
        f.out_sent = 0;
        f.out_ready = 0;
        if (f.out.items.len == 0 and f.out.capacity > 256 * 1024) f.out.clearAndFree(f.gpa);
    }

    /// Nothing more comes from the host: what the search held back goes too, but for a message in a
    /// coding that did not end.
    fn finish(f: *HostFrames) FeedError!void {
        if (f.raw) |d| d.finish();
        if (f.r) |r| r.finish();
        try f.refuseFound();
    }
};

fn hexByte(hi_ch: u8, lo_ch: u8) ?u8 {
    const hi = std.fmt.charToDigit(hi_ch, 16) catch return null;
    const lo = std.fmt.charToDigit(lo_ch, 16) catch return null;
    return hi * 16 + lo;
}

/// Decodes a query parameter's name (`%XX` escapes and `+` as space) and trims ASCII whitespace
/// around it, skipping leading and trailing whitespace so padding cannot overflow `buf`.
fn queryParamName(text: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var trimmed: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var b: u8 = undefined;
        if (text[i] == '%' and i + 2 < text.len) {
            if (hexByte(text[i + 1], text[i + 2])) |decoded| {
                b = decoded;
                i += 3;
            } else {
                b = text[i];
                i += 1;
            }
        } else if (text[i] == '+') {
            b = ' ';
            i += 1;
        } else {
            b = text[i];
            i += 1;
        }
        if (n == 0 and std.ascii.isWhitespace(b)) continue;
        if (std.ascii.isWhitespace(b)) {
            if (n < buf.len) {
                buf[n] = b;
                n += 1;
            }
            continue;
        }
        if (n >= buf.len) return null;
        buf[n] = b;
        n += 1;
        trimmed = n;
    }
    return buf[0..trimmed];
}

/// `text` with its `%XX` escapes decoded, in `buf`. Null when it does not fit.
fn percentDecoded(text: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (n == buf.len) return null;
        if (text[i] == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                buf[n] = text[i];
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                buf[n] = text[i];
                i += 1;
                continue;
            };
            buf[n] = hi * 16 + lo;
            i += 3;
        } else {
            buf[n] = text[i];
            i += 1;
        }
    }
    return buf[0..n];
}

const Basic = struct { user: []const u8, password: []const u8 };

/// The user and password of `Authorization: Basic <base64 of user:password>`, in `buf`.
fn basicOf(token: []const u8, buf: []u8) ?Basic {
    const dec = std.base64.standard.Decoder;
    const len = dec.calcSizeForSlice(token) catch return null;
    if (len > buf.len) return null;
    dec.decode(buf[0..len], token) catch return null;
    const colon = std.mem.findScalar(u8, buf[0..len], ':') orelse return null;
    return .{ .user = buf[0..colon], .password = buf[colon + 1 .. len] };
}

fn sameBody(a: http1.BodyKind, b: http1.BodyKind) bool {
    return switch (a) {
        .none => switch (b) {
            .none => true,
            .length, .chunked, .until_close => false,
        },
        .length => |la| switch (b) {
            .length => |lb| la == lb,
            .none, .chunked, .until_close => false,
        },
        .chunked => switch (b) {
            .chunked => true,
            .none, .length, .until_close => false,
        },
        .until_close => switch (b) {
            .until_close => true,
            .none, .length, .chunked => false,
        },
    };
}

/// A write whose failure changes nothing: the connection ends right after, either way.
fn bestEffort(result: net.Error!void) void {
    const sent = if (result) |_| true else |_| false;
    std.mem.doNotOptimizeAway(sent);
}

/// Writes the facts a decoder reads of a model call to the record, one line each, whole: escaped
/// for JSON, a line of `model.line_max` bytes takes at most twice as many.
pub const RecordSink = struct {
    record: *rec.Record,
    conn: u64,
    request: u64,
    /// The lines are of a WebSocket, which carries one call after another, each a request of its
    /// own in the record: once the reply of one said its outcome, the next begins with what the
    /// program sends or with the reply's new id. The connection has no other request after the one
    /// that opened it, so the numbers that follow are free.
    turns: bool = false,
    /// The reply of the call under way said its outcome.
    ended: bool = false,

    fn line(ctx: *anyopaque, side: model.Side, text: []const u8) void {
        const s: *RecordSink = @ptrCast(@alignCast(ctx));
        if (s.turns) s.turn(side, text);
        var esc_buf: [2 * model.line_max]u8 = undefined;
        s.record.write("\"kind\":\"model\",\"id\":{d},\"request\":{d},\"side\":\"{t}\",\"fact\":\"{s}\"", .{ s.conn, s.request, side, rec.esc(&esc_buf, text) });
    }

    fn turn(s: *RecordSink, side: model.Side, text: []const u8) void {
        const begins, const ends = switch (side) {
            .request => .{ true, false },
            .reply => .{ std.mem.startsWith(u8, text, "reply_id="), std.mem.startsWith(u8, text, "stop=") or std.mem.startsWith(u8, text, "failure=") },
        };
        if (s.ended and begins) {
            s.request += 1;
            s.ended = false;
        }
        if (ends) s.ended = true;
    }

    pub fn sink(s: *RecordSink) model.Sink {
        return .{ .ctx = s, .line = line };
    }
};

/// Reads the WebSocket frames of one direction and gives each text message to a parser, decoding
/// `permessage-deflate` in place when negotiated (`ending-the-encrypted-connection-v2`).
const Tap = struct {
    frames: ws.Reader = .{},
    body: *model.MaybeReader,
    deflate: bool = false,
    no_context_takeover: bool = false,
    dec: ?decode.Decoder = null,
    scratch: []u8,
    msg_failed: bool = false,
    /// Bytes of the message under way were given to the parser.
    given: bool = false,
    /// The parser itself counts a document cut short.
    reader_counts: bool = false,
    /// Messages that could not be read: bad deflate, unnegotiated compression, or bad framing.
    unread: u64 = 0,

    fn deinit(t: *Tap) void {
        if (t.dec) |*d| d.deinit();
        t.dec = null;
    }

    fn bytes(t: *Tap, b: []const u8) void {
        // Said once: nothing after frames that broke the format is read.
        if (t.frames.failed) |_| return;
        t.frames.feed(b, t) catch {
            t.unread += 1;
        };
    }

    const Unwanted = struct {
        pub fn plain(_: Unwanted, _: []const u8) void {}
    };

    pub fn message(t: *Tap, b: []const u8, info: ws.Reader.Info) void {
        if (!info.compressed) {
            if (info.text) t.give(b);
            return;
        }
        if (t.msg_failed) return;
        const d = t.decoder() orelse {
            t.msg_failed = true;
            return;
        };
        // A message that is not read is decoded all the same: those after it may refer to it.
        const fed = if (info.text) d.feed(b, t.scratch, TextSink{ .t = t }) else d.feed(b, t.scratch, Unwanted{});
        fed catch {
            t.msg_failed = true;
        };
    }

    pub fn messageEnd(t: *Tap, info: ws.Reader.Info) void {
        if (info.compressed) {
            if (!t.msg_failed) {
                if (t.decoder()) |d| {
                    const ended = if (info.text) d.endMessage(t.scratch, TextSink{ .t = t }) else d.endMessage(t.scratch, Unwanted{});
                    ended catch {
                        t.msg_failed = true;
                    };
                } else t.msg_failed = true;
            }
            if (t.msg_failed or t.no_context_takeover) t.deinit();
        }
        const failed = t.msg_failed;
        const given = t.given;
        t.msg_failed = false;
        t.given = false;
        if (!info.text) return;
        // What was read of a message that could not be read whole is a document of its own, cut
        // short: no part of the next one. A reader that counts those counts it.
        if (failed and !(given and t.reader_counts)) t.unread += 1;
        if (!failed or given) t.body.endDocument();
    }

    const TextSink = struct {
        t: *Tap,
        pub fn plain(s: TextSink, b: []const u8) void {
            s.t.give(b);
        }
    };

    fn give(t: *Tap, b: []const u8) void {
        if (b.len > 0) t.given = true;
        t.body.plain(b);
    }

    /// What decodes the messages, or null when the two sides did not agree to compress them.
    fn decoder(t: *Tap) ?*decode.Decoder {
        if (!t.deflate) return null;
        if (t.dec == null) t.dec = decode.Decoder.initRaw(ws_decode_max) catch return null;
        return if (t.dec) |*d| d else null;
    }
};

/// Parses every `Sec-WebSocket-Extensions` header in `headers` strictly (`ending-the-encrypted-connection-v2`).
fn parseWsExtensions(head: []const u8, headers: []const http1.Header) ws.ExtensionError!ws.Extensions {
    var out: ws.Extensions = .{};
    for (headers) |h| {
        if (!http1.headerNameIs(h.name.of(head), "sec-websocket-extensions")) continue;
        const parsed = try ws.parseExtensions(h.value.of(head));
        out.merge(parsed);
    }
    return out;
}

/// Gives a reply's decoded content to its parser only once every value of a secret in it is
/// replaced, as the program receives it: a reading map never reads a value a host sent back
/// (`reading-maps-and-provider-extensions`). With no search, nothing is read. Content the
/// search cannot hold is not read, and the parser says the reply was not read whole.
const RedactedBody = struct {
    r: ?*redact.Redactor,
    body: *model.MaybeReader,
    failed: bool = false,

    /// The most content handed to the search at once: what it holds back of a value that may
    /// continue, and this, always fit what it keeps.
    const piece_max = read_max / 2;

    fn of(r: ?*redact.Redactor, body: *model.MaybeReader) RedactedBody {
        if (r) |x| x.reset();
        return .{ .r = r, .body = body };
    }

    pub fn plain(t: *RedactedBody, bytes: []const u8) void {
        const r = t.r orelse return;
        if (t.failed or t.body.reader == null) return;
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, piece_max);
            r.content(rest[0..n]) catch |err| switch (err) {
                error.HeldTooMuch => {
                    t.failed = true;
                    t.body.not_given += 1;
                    return;
                },
            };
            rest = rest[n..];
            t.give(r);
        }
    }

    /// The end of the content: what the search held back goes too.
    fn finish(t: *RedactedBody) void {
        const r = t.r orelse return;
        if (t.failed or t.body.reader == null) return;
        r.finish();
        t.give(r);
    }

    fn give(t: *RedactedBody, r: *redact.Redactor) void {
        const ready = r.ready();
        t.body.plain(ready);
        r.consume(ready.len);
    }
};

/// Gives decoded bytes of a request to the search for placeholders and to the parser.
const RequestTee = struct {
    detector: ?*redact.Detector,
    body: *model.MaybeReader,
    pub fn plain(t: *RequestTee, bytes: []const u8) void {
        if (t.detector) |d| d.feed(bytes);
        t.body.plain(bytes);
    }
};

/// The requests and replies of one connection whose encryption the boundary ended.
const Exchange = struct {
    conn: *Connection,
    gpa: std.mem.Allocator,
    /// Bytes read from the program and not used yet.
    cbuf: []u8,
    clen: usize = 0,
    /// Bytes read from the host and not used yet.
    ubuf: []u8,
    ulen: usize = 0,
    out: []u8,
    scratch: []u8,
    dscratch: []u8,
    requests: u64 = 0,
    host_set: ?*const HostSet,
    redactor: ?redact.Redactor = null,
    /// The search a reply's decoded content passes before its reading map reads it, so that the
    /// map reads what the program receives (`reading-maps-and-provider-extensions`).
    reader_redactor: ?redact.Redactor = null,
    detector: ?redact.Detector = null,
    request_body: model.MaybeReader = .{},
    reply_body: model.MaybeReader = .{},
    sink: RecordSink = undefined,
    /// The policy that decided the connection: its secrets are the ones swapped and searched
    /// for. A newer policy that changes what this connection holds cuts it.
    applied: *Applied,
    secrets: []const swap.Secret,
    /// What is still to be sent of the request's body. It goes on while the reply is waited for,
    /// read and forwarded: a host may answer before it has all of it, and may need the rest to go
    /// on answering.
    upload: ?Upload = null,
    /// A request read whole before it is sent, as it came, until it is.
    held: std.ArrayList(u8) = .empty,
    held_share: Share,
    /// The program ended what it sends while its reply was waited for.
    program_ended: bool = false,
    /// Whether the host was told so: once no whole request is left to send it.
    host_told: bool = false,
    /// The host ended a reply that lasts until it closes without saying so in TLS.
    cut_short: bool = false,
    /// The last request got a whole reply.
    reply_whole: bool = false,
    /// The host's reply ended with what it sends: nothing more is read of it.
    host_ended: bool = false,
    /// The program takes nothing more of its reply.
    program_lost: bool = false,
    /// The path `routeOf` reads as a host does. The model a route names may be a part of it.
    route_path: [rules.request_path_max]u8 = undefined,

    fn create(conn: *Connection, applied: *Applied) !*Exchange {
        const gpa = conn.shared.gpa;
        const self = try gpa.create(Exchange);
        errdefer gpa.destroy(self);
        const cbuf = try gpa.alloc(u8, http1.head_max + read_max);
        errdefer gpa.free(cbuf);
        const ubuf = try gpa.alloc(u8, http1.head_max + read_max);
        errdefer gpa.free(ubuf);
        const out = try gpa.alloc(u8, http1.head_max + 16 * 4096);
        errdefer gpa.free(out);
        const scratch = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(scratch);
        const dscratch = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(dscratch);
        self.* = .{ .conn = conn, .gpa = gpa, .cbuf = cbuf, .ubuf = ubuf, .out = out, .scratch = scratch, .dscratch = dscratch, .host_set = applied.setFor(conn.host), .applied = applied, .secrets = applied.cfg.secrets, .held_share = .{ .room = &conn.shared.kept } };
        errdefer if (self.redactor) |*red| red.deinit(gpa);
        if (self.host_set) |hs| self.redactor = try redact.Redactor.init(gpa, &hs.set, read_max);
        errdefer if (self.reader_redactor) |*red| red.deinit(gpa);
        if (self.host_set) |hs| if (conn.shared.decoders != null and self.isModelHost()) {
            self.reader_redactor = try redact.Redactor.init(gpa, &hs.set, read_max);
        };
        if (applied.placeholders) |*set| self.detector = try redact.Detector.init(gpa, set);
        return self;
    }

    fn destroy(self: *Exchange) void {
        const gpa = self.gpa;
        if (self.redactor) |*r| r.deinit(gpa);
        if (self.reader_redactor) |*r| r.deinit(gpa);
        if (self.detector) |*d| d.deinit(gpa);
        self.dropUpload();
        self.dropHeld();
        // These held requests with the real values in them.
        std.crypto.secureZero(u8, self.out);
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, self.cbuf);
        std.crypto.secureZero(u8, &self.route_path);
        // And these held what hosts sent back, and its decoded copy: a value among it.
        std.crypto.secureZero(u8, self.ubuf);
        std.crypto.secureZero(u8, self.dscratch);
        gpa.free(self.cbuf);
        gpa.free(self.ubuf);
        gpa.free(self.out);
        gpa.free(self.scratch);
        gpa.free(self.dscratch);
        gpa.destroy(self);
    }

    /// The search a reply's content passes before its reading map reads it, when the host gets
    /// a secret and a decoder may read it.
    fn readerRedactor(self: *Exchange) ?*redact.Redactor {
        return if (self.reader_redactor) |*r| r else null;
    }

    /// Whether the connection's host is a model host: one the policy names so, or one the
    /// decoders read calls to. Asked only on a host the policy allows and marks read: it never
    /// makes a host reachable or read (`explicit-hosts-and-reading`).
    fn isModelHost(self: *Exchange) bool {
        if (config.Config.inList(self.applied.cfg.model_hosts, self.conn.host)) return true;
        const d = self.conn.shared.decoders orelse return false;
        return d.isModelHost(self.conn.host);
    }

    /// The model format of a request on a model host, when a decoder reads its path. A path on
    /// another read host, such as `/v1/messages` on a general API, is not a model call.
    ///
    /// Evaluates every triggered `rules.Reading` normalization of `path` (mirroring `rules.zig`)
    /// instead of matching raw `path` directly, so percent-encoded segments normalize before
    /// extracting model names and `keep_empty_for_dots` / semicolon-stripping paths cannot slip past
    /// model inspection. Refuses with `error.AmbiguousRoute` on path-override headers, if any
    /// triggered reading fails to normalize, or if two readings match different formats or
    /// incompatible model names (including null vs non-null).
    fn routeOf(self: *Exchange, path: []const u8, path_overridden: bool) error{AmbiguousRoute}!?model.Route {
        if (!self.isModelHost()) return null;
        const d = self.conn.shared.decoders orelse return null;
        if (path_overridden) return error.AmbiguousRoute;
        const differing: rules.Reading.Flags = @bitCast(rules.Reading.triggeredBy(path));
        var norm_buf: [rules.request_path_max]u8 = undefined;
        var matched: ?model.Route = null;
        var saw_unmatched = false;
        for (0..rules.readings_max) |i| {
            const flags: rules.Reading.Flags = @intCast(i);
            if (flags & ~differing != 0) continue;
            const reading: rules.Reading = @bitCast(flags);
            const read = rules.normalizePath(path, &norm_buf, reading) orelse return error.AmbiguousRoute;
            const r = d.route(std.mem.trimEnd(u8, read, "/")) orelse {
                // `leading_name` treats `//v1/messages` as scheme-relative host `v1` + `/messages`;
                // an SDK with a trailing-slash base URL legitimately sends `//v1/messages`, and
                // stripping a leading segment cannot turn a suffix-matched model route into an
                // unmapped API endpoint like `/v1/batches` or `/v1/threads/runs`.
                if (!reading.leading_name) saw_unmatched = true;
                continue;
            };
            if (saw_unmatched) return error.AmbiguousRoute;
            if (matched) |*prev| {
                if (prev.format != r.format or !std.mem.eql(u8, prev.name, r.name)) {
                    return error.AmbiguousRoute;
                }
                if ((prev.model == null) != (r.model == null)) {
                    return error.AmbiguousRoute;
                }
                if (r.model) |m| {
                    if (prev.model) |pm| {
                        if (!std.mem.eql(u8, pm, m)) return error.AmbiguousRoute;
                    }
                }
            } else {
                var copy = r;
                if (r.model) |m| {
                    if (m.len > self.route_path.len) return error.AmbiguousRoute;
                    @memcpy(self.route_path[0..m.len], m);
                    copy.model = self.route_path[0..m.len];
                }
                matched = copy;
            }
        }
        if (matched != null and saw_unmatched) return error.AmbiguousRoute;
        return matched;
    }

    fn note(self: *Exchange, comptime fmt: []const u8, args: anytype) void {
        var esc_buf: [300]u8 = undefined;
        self.conn.shared.record.write("\"kind\":" ++ fmt ++ ",\"id\":{d},\"request\":{d},\"host\":\"{s}\"", args ++ .{ self.conn.id, self.requests, rec.esc(&esc_buf, self.conn.host) });
    }

    fn idleMs(self: *const Exchange) i32 {
        return self.conn.shared.timeouts.idle_ms;
    }

    /// Refuses the request in the terms its connection carries (`how-a-hold-ends`): to a model
    /// provider, the status 400 in its error format; to any other host Ravine reads, 403.
    fn refuseRequest(self: *Exchange, route: ?model.Route, why: refusal.Why) void {
        var buf: [refusal.reply_max]u8 = undefined;
        const reply = if (route) |r| refusal.model(refusal.Provider.ofRoute(r.name), why, &buf) else refusal.plain(why, &buf);
        bestEffort(self.conn.client.writeAll(reply, self.idleMs()));
    }

    /// What a refusal by rule `rule_id` says: the rule's own words, or the host it refused; with
    /// no rule, that the host is not on the list.
    fn whyOf(self: *Exchange, rule_id: []const u8, reason: []const u8) refusal.Why {
        if (rule_id.len == 0) return .{ .unlisted = self.conn.host };
        return .{ .rule = .{ .id = rule_id, .host = self.conn.host, .reason = reason } };
    }

    /// The action the rules give a request on this connection: one your yes let go as a whole
    /// is allowed by it, and only a deny rule refuses its requests.
    fn actionOf(self: *Exchange, v: rules.Verdict) ?rules.Action {
        if (!self.conn.entry.released) return v.action;
        return switch (v.by) {
            .rule => v.action,
            .list, .open, .ask_unlisted, .closed, .none => .allow,
        };
    }

    /// What became of a request held for your answer.
    const Released = union(enum) {
        /// It was refused, and the program told so.
        stop,
        /// It goes on, with the yes that let it go, if any: spent once the host's side is ready
        /// (`readyAfterHold`).
        go: ?hold.Yes,
    };

    /// Holds a request read whole for your answer. It goes on when let go by your yes or by a
    /// newer rule, and not denied when decided again then (`DenyAlwaysWins`): a deny, or no rule
    /// that lets it through any more, uses the yes up.
    /// `facts` is what the rules decide it by: its whole path, which `fp` keeps only up to
    /// `hold.rule_path_max`.
    fn holdRequest(self: *Exchange, fp: *const hold.Fingerprint, route: ?model.Route, facts: rules.Facts) OneError!Released {
        const shared = self.conn.shared;
        var w: hold.Waiter = .{ .fp = fp.* };
        const outcome = shared.holds.admitAndWait(&w, .hold, net.monotonicMs() + self.conn.registry().limits().hold_ms, self.conn, Connection.requestGone, shared.hold_slice_ms) catch |err| switch (err) {
            error.Full, error.LogFailed => {
                self.note("\"request-refused\",\"why\":\"hold-not-written\"", .{});
                self.refuseRequest(route, .held_not_answered);
                return .stop;
            },
        };
        switch (outcome) {
            .refuse => |why| {
                self.note("\"hold-ended\",\"how\":\"{t}\",\"fingerprint\":\"{x}\"", .{ why, fp.key });
                switch (why) {
                    // Nobody listens: nothing comes back (`program-gives-up-first`). A newer policy
                    // may have cut the connection instead: the record says which.
                    .closed => {
                        if (self.conn.entry.isCut()) self.note("\"request-refused\",\"why\":\"policy-narrowed\"", .{});
                        return error.Closed;
                    },
                    .rule => {
                        var http_text: policy.RuleText = undefined;
                        var tool_text: policy.RuleText = undefined;
                        const now = self.decidedNow(fp, facts, &http_text, &tool_text);
                        self.noteNoRule(&now);
                        self.refuseNow(&now, route);
                    },
                    .you => self.refuseRequest(route, .{ .you_denied = self.conn.host }),
                    .other_copy => self.refuseRequest(route, .other_copy),
                    .full => self.refuseRequest(route, .too_many_held),
                    .limit, .stopped => self.refuseRequest(route, .held_not_answered),
                }
                return .stop;
            },
            .go => |yes| {
                const version = self.deniedNow(fp, yes, route, facts, .release) orelse return .stop;
                self.note("\"hold-ended\",\"how\":\"{s}\",\"fingerprint\":\"{x}\",\"rule_version\":{d}", .{ if (yes) |_| "allowed-by-you" else "allowed-by-rule", fp.key, version });
                return .{ .go = yes };
            },
        }
    }

    /// Where a rule is checked again on a request let through: when an answer releases it, or
    /// right before it goes on to its host.
    const DeniedAt = enum { release, forward };

    /// Decides again, by the rules in force now, a request a hold let go. Returns the rule
    /// version it still goes on under, or null when a deny, or no rule that lets it through any
    /// more, stops it: its yes is then used up, the record says so as `at` names, and the program
    /// is told why (`DenyAlwaysWins`).
    fn deniedNow(self: *Exchange, fp: *const hold.Fingerprint, yes: ?hold.Yes, route: ?model.Route, facts: rules.Facts, at: DeniedAt) ?u64 {
        var http_text: policy.RuleText = undefined;
        var tool_text: policy.RuleText = undefined;
        const now = self.decidedNow(fp, facts, &http_text, &tool_text);
        if (!now.denied()) return now.version;
        if (yes) |y| self.conn.shared.holds.useUp(y);
        if (now.byTools()) |t| {
            var kind_buf: [rules.tool_kind_max * 6]u8 = undefined;
            const kind = rec.esc(&kind_buf, t.kind orelse "");
            switch (at) {
                .release => self.note("\"hold-ended\",\"how\":\"rule\",\"fingerprint\":\"{x}\",\"rule\":\"{s}\",\"tool\":\"{s}\",\"rule_version\":{d}", .{ fp.key, t.rule, kind, t.version }),
                .forward => if (t.rule.len > 0)
                    self.note("\"request-refused\",\"why\":\"denied-by-rule\",\"fingerprint\":\"{x}\",\"rule\":\"{s}\",\"tool\":\"{s}\",\"rule_version\":{d}", .{ fp.key, t.rule, kind, t.version })
                else
                    self.note("\"request-refused\",\"why\":\"tool-the-provider-runs\",\"fingerprint\":\"{x}\",\"rule_version\":{d}", .{ fp.key, t.version }),
            }
        } else switch (at) {
            .release => {
                self.note("\"hold-ended\",\"how\":\"rule\",\"fingerprint\":\"{x}\",\"rule\":\"{s}\",\"rule_version\":{d}", .{ fp.key, now.http.rule, now.version });
                self.noteNoRule(&now);
            },
            .forward => self.note("\"request-refused\",\"why\":\"{s}\",\"fingerprint\":\"{x}\",\"rule\":\"{s}\",\"rule_version\":{d}", .{ now.http.why, fp.key, now.http.rule, now.version }),
        }
        self.refuseNow(&now, route);
        return null;
    }

    /// The verdict of the tool rules on a model call's tools, and what names it.
    const ToolsNow = struct {
        v: rules.ToolVerdict,
        version: u64,
        /// The id of the rule that gave it; empty when none did.
        rule: []const u8,
        reason: []const u8,
        /// The kind of the tool it names; null when the call turns on more tools than are read.
        kind: ?[]const u8,
    };

    /// What the rules in force say of a request a hold let go or ended: the verdict on its host,
    /// method and path, and, on a model call the tool rules decide, the verdict on its tools.
    const Now = struct {
        /// `why` is what a refusal by it says in the record.
        http: struct { action: ?rules.Action, rule: []const u8, reason: []const u8, why: []const u8 },
        version: u64,
        tools: ?ToolsNow,

        /// Whether either verdict refuses it.
        fn denied(n: *const Now) bool {
            if (if (n.http.action) |a| a.denies() else true) return true;
            const t = n.tools orelse return false;
            return t.v.action.denies();
        }

        /// The verdict on its tools, when they alone refuse it.
        fn byTools(n: *const Now) ?ToolsNow {
            if (if (n.http.action) |a| a.denies() else true) return null;
            const t = n.tools orelse return null;
            return if (t.v.action.denies()) t else null;
        }
    };

    /// Decides `fp` again by the rules in force, copying what names the verdicts into `http_text`
    /// and `tool_text`.
    fn decidedNow(self: *Exchange, fp: *const hold.Fingerprint, facts: rules.Facts, http_text: *policy.RuleText, tool_text: *policy.RuleText) Now {
        const got = self.conn.registry().verdict(facts, false, http_text);
        return .{
            .http = .{ .action = self.actionOf(got.v), .rule = got.rule, .reason = http_text.reasonText(), .why = policy.refusalOf(got.v) },
            .version = got.version,
            .tools = if (fp.tools_ruled) self.toolsNow(fp.tools[0..fp.tools_len], fp.tools_overflow, tool_text) else null,
        };
    }

    /// Says why a held request ended, when it is that no rule or list lets its host through any more:
    /// the record holds the end of a hold as a rule's.
    fn noteNoRule(self: *Exchange, now: *const Now) void {
        if (now.http.rule.len > 0 or now.byTools() != null) return;
        self.note("\"request-refused\",\"why\":\"{s}\",\"rule\":\"\",\"rule_version\":{d}", .{ now.http.why, now.version });
    }

    /// The verdict of the tool rules in force on a model call that turns on `tools` past the
    /// boundary, or more than are read.
    fn toolsNow(self: *Exchange, tools: []const model.DeclaredTool, overflow: bool, text: *policy.RuleText) ToolsNow {
        var buf: [model.tools_max]rules.Tool = undefined;
        const got = self.conn.registry().toolVerdict(self.conn.host, model.ruledTools(tools, &buf), overflow, text);
        return .{
            .v = got.v,
            .version = got.version,
            .rule = got.rule,
            .reason = text.reasonText(),
            .kind = if (got.v.tool) |i| tools[i].kind() else null,
        };
    }

    /// Refuses a request as `now` says: by the rules on requests when they refuse it, else by the
    /// tool rules when they do.
    fn refuseNow(self: *Exchange, now: *const Now, route: ?model.Route) void {
        if (now.byTools()) |t| return self.refuseTools(route, &t);
        self.refuseRequest(route, self.whyOf(now.http.rule, now.http.reason));
    }

    /// Refuses a model call the tool rules deny: by a rule, as a refusal by a rule says it,
    /// naming the tool; by none, in the words a limited computer always said it in
    /// (`tools-the-provider-runs`).
    fn refuseTools(self: *Exchange, route: ?model.Route, t: *const ToolsNow) void {
        if (t.rule.len == 0) {
            self.answer("403 Forbidden", "a limited computer's model call turns on no tool the model provider runs");
            return;
        }
        self.refuseRequest(route, .{ .rule = .{ .id = t.rule, .host = self.conn.host, .reason = t.reason, .tool = t.kind orelse "" } });
    }

    /// Readies a request let go after its hold to be sent. The host may have closed its side
    /// while the request waited: it is opened again first, under the policy in force. Only then
    /// is the yes it carries written spent (`YesSpentOnce`); a request that cannot be sent gives
    /// its yes back for the next exact copy (`YesNeverLost`). Returns whether it is sent.
    fn readyAfterHold(self: *Exchange, fp: *const hold.Fingerprint, yes: ?hold.Yes, route: ?model.Route, facts: rules.Facts) bool {
        const shared = self.conn.shared;
        if (!self.upstreamOpen()) {
            if (yes) |y| shared.holds.giveBack(y, fp);
            self.note("\"request-refused\",\"why\":\"host-out-of-reach\"", .{});
            self.answer("502 Bad Gateway", "its host could not be reached once it was let go");
            return false;
        }
        // Decided again once the host's side is ready: a deny put in force while it was
        // reached again uses the yes up.
        _ = self.deniedNow(fp, yes, route, facts, .forward) orelse return false;
        const y = yes orelse return true;
        // Reaching the host may take seconds. A request nobody waits for any more is not sent, and
        // its yes is there for the copy the program sends next.
        if (self.conn.requestGone()) {
            shared.holds.giveBack(y, fp);
            self.note("\"request-refused\",\"why\":\"{s}\"", .{self.conn.goneWhy()});
            return false;
        }
        const fresh = shared.holds.spend(y) catch |err| switch (err) {
            error.LogFailed => {
                shared.holds.giveBack(y, fp);
                self.note("\"request-refused\",\"why\":\"yes-not-written\"", .{});
                self.refuseRequest(route, .held_not_answered);
                return false;
            },
        };
        // A yes already spent, or used up by a deny meanwhile, lets nothing through.
        if (!fresh) {
            self.note("\"request-refused\",\"why\":\"yes-already-used\"", .{});
            self.refuseRequest(route, .yes_used);
            return false;
        }
        // Writing the yes spent waits on the disk: a deny put in force meanwhile still wins.
        _ = self.deniedNow(fp, null, route, facts, .forward) orelse return false;
        return true;
    }

    /// Whether the host was reached, now if it was not before (`Connection.reachHost`). Records why
    /// it could not be.
    fn hostReached(self: *Exchange) bool {
        if (!self.conn.unreached) return true;
        const why = self.conn.reachHost() orelse return true;
        self.note("\"host-not-reached\",\"why\":\"{s}\"", .{why});
        return false;
    }

    /// The network setting the request read now is held to: a connection a newer policy no longer
    /// allows is cut here, and its request goes nowhere (`NoPostRevocationTraffic`).
    fn modeNow(self: *Exchange) OneError!config.NetworkMode {
        return self.conn.registry().gate(&self.conn.entry) orelse {
            self.note("\"request-refused\",\"why\":\"policy-narrowed\"", .{});
            return error.Cut;
        };
    }

    /// `hostReached` for a request no rule holds. One whose host cannot be is refused.
    fn hostReady(self: *Exchange) bool {
        if (self.hostReached()) return true;
        self.note("\"request-refused\",\"why\":\"host-out-of-reach\"", .{});
        self.answer("502 Bad Gateway", "its host could not be reached");
        return false;
    }

    /// Whether the host's side is open and quiet, as an idle connection is, or was opened again.
    fn upstreamOpen(self: *Exchange) bool {
        const up = &self.conn.upstream;
        if (self.conn.unreached) return self.hostReached();
        if (up.fd >= 0 and self.ulen == 0 and !up.buffered() and !peerGone(up.fd, true)) return true;
        self.ulen = 0;
        return self.conn.reopenUpstream();
    }

    /// `kind`, a tool's kind as the request sent it, with every value of a secret of the
    /// computer in it written `*`, in any form a reply is searched for, in `out`.
    fn clearKind(self: *Exchange, kind: []const u8, out: *[rules.tool_kind_max]u8) error{OutOfMemory}![]const u8 {
        const n = @min(kind.len, out.len);
        @memcpy(out[0..n], kind[0..n]);
        _ = try self.conn.shared.record.scrubAll(out[0..n], .{ .lines = false });
        return out[0..n];
    }

    /// What an ask says of the tools the rules hold a call for: `first`, the one its verdict
    /// names, then every other kind of `tools` they hold, with commas between, or how many more
    /// there are when they do not fit. A yes lets all of them go. Two or more are no kind a rule can
    /// name, so that Always deny denies any tool of the host.
    fn heldKinds(self: *Exchange, first: []const u8, tools: []const model.DeclaredTool, out: *[rules.tool_kind_max]u8) error{OutOfMemory}![]const u8 {
        var n = (try self.clearKind(first, out)).len;
        const first_len = n;
        var more: usize = 0;
        var left_out = false;
        next: for (tools, 0..) |*t, i| {
            if (std.mem.eql(u8, t.kind(), first)) continue;
            for (tools[0..i]) |*before| if (std.mem.eql(u8, before.kind(), t.kind())) continue :next;
            var text: policy.RuleText = undefined;
            switch (self.toolsNow(tools[i..][0..1], false, &text).v.action) {
                .hold => {},
                .allow, .deny => continue,
            }
            more += 1;
            var buf: [rules.tool_kind_max]u8 = undefined;
            const kind = try self.clearKind(t.kind(), &buf);
            if (left_out or out.len - n < 2 + kind.len) {
                left_out = true;
                continue;
            }
            out[n..][0..2].* = ", ".*;
            @memcpy(out[n + 2 ..][0..kind.len], kind);
            n += 2 + kind.len;
        }
        if (!left_out) return out[0..n];
        var count_buf: [24]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, " and {d} more", .{more}) catch return out[0..first_len];
        const at = @min(first_len, out.len - count.len);
        @memcpy(out[at..][0..count.len], count);
        return out[0 .. at + count.len];
    }

    /// Marks each tool of `f` whose kind holds a value of a secret of the computer, so that the
    /// answers log keeps it as a tool whose kind could not be read (`Fingerprint.hideTool`).
    fn clearTools(self: *Exchange, f: *hold.Fingerprint) error{OutOfMemory}!void {
        for (f.tools[0..f.tools_len], 0..) |*t, i| {
            var buf: [rules.tool_kind_max]u8 = undefined;
            const cleared = try self.clearKind(t.kind(), &buf);
            defer std.crypto.secureZero(u8, &buf);
            if (!std.mem.eql(u8, cleared, t.kind())) f.hideTool(i);
        }
    }

    /// Answers the program itself, in place of the host, and ends the connection.
    fn answer(self: *Exchange, status: []const u8, why: []const u8) void {
        self.answerWith(status, "", why);
    }

    /// `answer`, with `lines`, whole header lines, in its head.
    fn answerWith(self: *Exchange, status: []const u8, lines: []const u8, why: []const u8) void {
        var body_buf: [200]u8 = undefined;
        self.say(status, lines, std.fmt.bufPrint(&body_buf, "Ravine did not forward this: {s}.\n", .{why}) catch return);
    }

    /// Answers the program itself with `body`.
    fn say(self: *Exchange, status: []const u8, lines: []const u8, body: []const u8) void {
        var buf: [512]u8 = undefined;
        const text = http1.formatPlainReplyWith(&buf, status, lines, body) orelse return;
        bestEffort(self.conn.client.writeAll(text, self.idleMs()));
    }

    /// Runs requests until the connection ends. Returns whether it ended as HTTP says it may:
    /// when not, the program's side is closed without a TLS goodbye, so that a cut reply reads
    /// as cut.
    fn run(self: *Exchange) bool {
        while (true) {
            const more = self.one() catch |err| switch (err) {
                error.Closed, error.TimedOut => return !self.cut_short,
                error.Cut => return false,
            };
            if (!more) return !self.cut_short;
        }
    }

    const OneError = net.Error || error{Cut};

    /// One request and its reply. Returns whether the connection can carry another.
    fn one(self: *Exchange) OneError!bool {
        const shared = self.conn.shared;
        const timeouts = shared.timeouts;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;

        // Between keep-alive requests (after the first, with nothing buffered yet), wait up to
        // `idle_ms` for the next request to begin. Once bytes of a request head start arriving
        // (or on the first request), finish reading the head within one monotonic `request_head_ms`.
        if (self.requests > 0 and !try self.nextRequest()) return false;
        const head_deadline = net.deadlineIn(timeouts.request_head_ms);
        const head_len = (http1.readHead(client, self.cbuf, &self.clen, head_deadline) catch |err| switch (err) {
            error.Closed => return error.Closed,
            error.TimedOut => return error.TimedOut,
            else => {
                self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                self.answer("431 Request Header Fields Too Large", http1.refusalName(err));
                return false;
            },
        }) orelse return false;
        self.requests += 1;
        const head = self.cbuf[0..head_len];
        var request: http1.Request = undefined;
        request.parse(head, self.conn.host, self.conn.port) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
            self.answer("400 Bad Request", http1.refusalName(err));
            return false;
        };
        var mode = try self.modeNow();
        const is_head = std.mem.eql(u8, request.method.of(head), "HEAD");
        const path = request.path.of(head);
        const route_res = self.routeOf(path, request.overrides(head).path);
        const route_for_refusal: ?model.Route = route_res catch |err| switch (err) {
            error.AmbiguousRoute => null,
        };
        var rule_text: policy.RuleText = undefined;
        var allowed = self.askRules(head, &request, route_for_refusal, &rule_text) orelse return false;
        const route: ?model.Route = route_res catch |err| switch (err) {
            error.AmbiguousRoute => {
                self.note("\"request-refused\",\"why\":\"ambiguous-model-route\"", .{});
                self.answer("400 Bad Request", "request path is invalid or matches more than one model route");
                return false;
            },
        };
        // A request the rules let go now, whose host was never reached: reaching it takes as long as
        // its resolver and the host do, so it is decided again after. One held is reached once your
        // yes lets it go, and decided again there (`readyAfterHold`).
        if (!allowed.held and self.conn.unreached) {
            if (!self.hostReady()) return false;
            mode = try self.modeNow();
            allowed = self.askRules(head, &request, route, &rule_text) orelse return false;
        }
        const held_by_rule = allowed.held;
        // What the rules decide it by, kept for as long as it is on its way: the head's bytes make
        // way for its body.
        const method_of = request.method.of(head);
        const words = self.gpa.alloc(u8, method_of.len + path.len) catch return error.Cut;
        defer self.gpa.free(words);
        defer std.crypto.secureZero(u8, words);
        @memcpy(words[0..method_of.len], method_of);
        @memcpy(words[method_of.len..], path);
        var on_way: policy.Request = .{ .facts = .{
            .host = self.conn.host,
            .method = words[0..method_of.len],
            .path = words[method_of.len..],
            .overridden = rules.Overridden.of(request.overrides(head)),
        } };
        var tools_buf: [model.tools_max]rules.Tool = undefined;
        defer self.conn.registry().requestOff(&self.conn.entry);
        // A limited computer reaches what its list says and nothing past it
        // (`tools-the-provider-runs`, `foreign-credential-on-a-secret-host`): a request to a model
        // host (one the policy names so or the decoders read calls to), on a matched model route
        // or not, is read whole before any of it is sent, and refused when it cannot be read, or
        // when it carries a credential that is not this computer's; one that turns on a tool the
        // provider runs goes on only as the computer's tool rules decide it (`rules.decideTools`). In
        // every mode, a request on a matched model route is held and parsed before it goes on,
        // so an unparseable model request fails closed (`model-calls-in-the-record`, B20h). One
        // that opens a WebSocket has no content, and nothing of it is waited for.
        // Other requests on a read host, such as a POST to `api.github.com` with the program's
        // own sign-in, go on as they are read.
        const is_model_host = self.isModelHost();
        const limited_model = switch (mode) {
            .limited => is_model_host or route != null,
            .open, .closed => false,
        };
        const hold_whole_host = switch (mode) {
            .limited => is_model_host,
            .open, .closed => false,
        };
        const hold_to_parse = hold_whole_host or route != null;
        // What the fingerprint of a held request needs of its head, kept before the head's
        // bytes make way for its body: its whole target, query included, for the request it
        // is, and what its ask shows, cleared of secrets. A limited computer's model call may be
        // held by its tools, which are known only once its body is read.
        var begun: ?hold.Fingerprint.Begun = null;
        if (held_by_rule or limited_model or (hold_to_parse and shared.holds.keepsLate())) {
            var b = hold.Fingerprint.Begun.of(self.conn.host, self.conn.port, request.method.of(head), request.target.of(head));
            b.overridesOf(&request, head);
            b.upgradeOf(&request);
            shared.clearShown(&b.f, request.method.of(head), request.target.of(head)) catch |err| switch (err) {
                error.OutOfMemory => return error.Cut,
            };
            shared.sayAsks(&b.f, &request, head) catch |err| switch (err) {
                error.OutOfMemory => return error.Cut,
            };
            begun = b;
        }
        // A credential of the program's own is noted on every host Ravine reads
        // (`foreign-credential-on-a-secret-host`), and refused only on a limited computer's
        // model host.
        if (self.foreignCredential(head, &request)) |place| {
            var place_buf: [80]u8 = undefined;
            if (limited_model) {
                self.note("\"request-refused\",\"why\":\"foreign-credential\",\"place\":\"{s}\"", .{rec.esc(&place_buf, place)});
                self.answer("403 Forbidden", "a limited computer sends a model host no credential but its own");
                return false;
            }
            self.note("\"foreign-credential\",\"place\":\"{s}\"", .{rec.esc(&place_buf, place)});
        }
        var upgrade: Upgrade = .{};
        defer upgrade.deinit(self.gpa);
        if (!try self.readUpgrade(head, &request, limited_model, &upgrade)) return false;

        // The swap, and the placeholders left where they were.
        const swapped = swap.swap(head, &request, .{ .computer = self.applied.cfg.computer, .host = self.conn.host }, self.secrets, self.out, self.scratch) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{@errorName(err)});
            self.answer("400 Bad Request", "its head could not be rewritten");
            return false;
        };
        self.noteSwaps(head, &swapped);
        {
            var path_buf: [300]u8 = undefined;
            // The path as the program wrote it. A value swapped into it is not in this copy.
            // Its length too: what is past the first 300 bytes is not in the record, and the
            // record says how much there was.
            self.note("\"request\",\"method\":\"{s}\",\"path\":\"{s}\",\"path_bytes\":{d},\"swaps\":{d},\"format\":\"{s}\",\"decision\":\"{s}\",\"rule\":\"{s}\",\"rule_version\":{d}", .{ request.method.of(head), shared.record.shown(&path_buf, path, path_buf.len) orelse "", path.len, swapped.swaps().len, if (route) |r| r.name else "", if (held_by_rule) "hold" else "allow", allowed.rule, allowed.version });
        }
        // `Sec-WebSocket-Extensions` is preserved rather than stripped; `permessage-deflate` is
        // decoded in place (`ending-the-encrypted-connection-v2`, B19).
        const out_head = swapped.head;
        // What held the values swapped in is wiped as soon as the head is sent, and when it is
        // not sent at all.
        const swapped_len = swapped.head.len;
        const scratch_used = swapped.scratch_used;
        defer self.wipeHead(swapped_len, scratch_used);
        // A request read whole before any of it is sent: one a model provider's rules hold to be
        // parsed, and one a rule holds for your answer, whose body is part of what you answer.
        const whole = hold_to_parse or held_by_rule;
        if (!held_by_rule) self.noteDecided(head, &request);
        if (!whole) {
            try self.goesOn(&on_way);
            const sent = upstream.writeAll(out_head, timeouts.idle_ms);
            self.wipeHead(swapped_len, scratch_used);
            try sent;
        }

        // The request's body, as it came.
        self.sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests };
        defer self.request_body.release();
        if (route) |r| {
            if (shared.decoders) |d| self.request_body.reader = d.open(r, .request, .json, self.sink.sink());
            if (r.model) |m| {
                var model_buf: [300]u8 = undefined;
                self.note("\"model\",\"side\":\"request\",\"model_asked\":\"{s}\"", .{shared.record.shown(&model_buf, m, model_buf.len) orelse ""});
            }
        }
        const request_coding = decode.codingOf(if (request.fields.content_encoding) |s| s.of(head) else null);
        var rest = self.cbuf[head_len..self.clen];
        const body = http1.Body.init(request.body);
        // Sent or not, nothing of a request read whole is kept past it.
        defer self.dropHeld();
        if (whole and request.fields.expect_continue and !body.done()) {
            // The program waits to be told to send its body, which the host cannot tell it
            // before it has the head: the boundary tells it. The host's own `100` follows, and
            // HTTP lets a program read several.
            try client.writeAll("HTTP/1.1 100 Continue\r\n\r\n", timeouts.idle_ms);
        }
        var early_reply = false;
        var sent_body: BodyEnd = .{};
        if (whole) {
            sent_body = try self.holdRequestBody(body, &rest, request_coding, &self.request_body, hold_to_parse);
            // What is left belongs to the next request.
            std.mem.copyForwards(u8, self.cbuf[0..rest.len], rest);
            self.clen = rest.len;
        } else {
            self.upload = .of(body, rest, request_coding);
            early_reply = self.sendBody() catch |err| return self.notSent(err);
        }
        var tools_past = false;
        var call_read = sent_body.read_whole;
        // What was read of the request: the tools it turns on, for the tool rules.
        var request_read: ?model.RequestRead = null;
        if (self.request_body.reader) |rd| {
            // What could not be read of the request is said, as it is for a reply, and so are
            // the UTF-16 halves read as U+FFFD: a call shaped to be read differently.
            if (rd.finishRequest()) |read| {
                request_read = read;
                if (read.lone_halves > 0) self.note("\"model\",\"side\":\"request\",\"documents\":{d},\"lone_utf16_halves\":{d}", .{ read.documents, read.lone_halves });
                if (read.tools_past_boundary) {
                    tools_past = true;
                    if (!limited_model) self.note("\"model\",\"side\":\"request\",\"tools\":\"run-at-the-provider\"", .{});
                }
            } else |err| switch (err) {
                error.Unreadable => {
                    call_read = false;
                    // A request with no content, as one that opens a WebSocket, had nothing to read.
                    if (sent_body.content != 0) self.note("\"model\",\"side\":\"request\",\"not_read\":true", .{});
                },
            }
        } else call_read = false;

        if (whole) {
            // A request with no content turns nothing on. One with content goes on only when it
            // was read whole (in both open and limited modes, `model-calls-in-the-record`), and
            // in limited mode turns on no tool the provider runs (`tools-the-provider-runs`).
            const refused: ?[]const u8 = if (!hold_to_parse or sent_body.content == 0) null else if (!call_read) "model-call-not-read" else null;
            if (refused) |why| {
                self.note("\"request-refused\",\"why\":\"{s}\"", .{why});
                if (limited_model) {
                    self.answer("403 Forbidden", if (tools_past) "a limited computer's model call turns on no tool the model provider runs" else "a limited computer's model call is read before it is sent, and this one could not be");
                } else {
                    self.answer("400 Bad Request", "a model call request could not be parsed at the boundary");
                }
                return false;
            }
            // A limited computer's model call that turns on a tool the provider runs goes on
            // only as its tool rules decide it: a tool no rule allows is refused, and one a rule
            // holds waits for your answer, as one a rule on requests holds does, on the same ask.
            var tool_text: policy.RuleText = undefined;
            const read_tools: ?model.RequestRead = if (limited_model and tools_past and hold_to_parse and sent_body.content != 0) request_read else null;
            const tools_now: ?ToolsNow = if (read_tools) |*r| self.toolsNow(r.tools(), r.toolsOverflow(), &tool_text) else null;
            // From what was read of it, which lasts as long as the request does.
            if (read_tools) |_| if (request_read) |*t| {
                on_way.tools = .{ .list = model.ruledTools(t.tools(), &tools_buf), .overflow = t.toolsOverflow() };
            };
            const tools_hold = if (tools_now) |*t| switch (t.v.action) {
                .deny => {
                    var kind_buf: [rules.tool_kind_max * 6]u8 = undefined;
                    if (t.rule.len > 0) {
                        self.noteWholeDecided(&begun);
                        self.note("\"request-refused\",\"why\":\"denied-by-rule\",\"rule\":\"{s}\",\"tool\":\"{s}\",\"rule_version\":{d}", .{ t.rule, rec.esc(&kind_buf, t.kind orelse ""), t.version });
                    } else self.note("\"request-refused\",\"why\":\"tool-the-provider-runs\"", .{});
                    self.refuseTools(route, t);
                    return false;
                },
                .hold => true,
                .allow => false,
            } else false;
            if (held_by_rule or tools_hold) {
                const b = if (begun) |*x| x else {
                    self.note("\"request-refused\",\"why\":\"hold-not-written\"", .{});
                    self.refuseRequest(route, .held_not_answered);
                    return false;
                };
                switch (try @call(.never_inline, settleHeldRequest, .{ self, b, self.held.items, read_tools, allowed.rule, if (tools_hold) tools_now else null, route, on_way.facts })) {
                    .refused => return false,
                    .by_rule => {},
                    .by_you => on_way.by_you = true,
                }
            } else self.noteWholeDecided(&begun);
            try self.goesOn(&on_way);
            const sent = upstream.writeAll(out_head, timeouts.idle_ms);
            self.wipeHead(swapped_len, scratch_used);
            try sent;
            self.upload = .ofHeld(self.held.items, self.cbuf[0..self.clen]);
            early_reply = self.sendBody() catch |err| return self.notSent(err);
        }
        // What it sends may be `held`, let go on return.
        defer self.dropUpload();
        // What is still sent is not read for the record: its reader was asked for what it read.
        if (early_reply) self.request_body.release();

        const keep = self.relayReplies(is_head, early_reply, route, &upgrade) catch |err| {
            // A program that sent its whole request and left without its reply: what it sent still
            // goes to a host that answered before it had read it.
            if (self.upload) |*u| if (early_reply and self.program_lost) {
                if (!u.isDone() and !u.body.done()) try self.takeLast(u);
                try self.sendRest(false);
            };
            return err;
        };
        if (early_reply) {
            // Never used again: a host that answers a request it has not read may take the rest
            // of it for another one.
            // A host that gave no whole reply is not sent the rest: its program is told of it now.
            if (self.reply_whole) try self.sendRest(request.fields.expect_continue);
            if (self.upload) |*u| if (!u.was_held) self.noteBody(u);
            return false;
        }
        return keep and !request.fields.connection_close;
    }

    /// Waits for the next request to begin on a connection kept open. False when none comes, or
    /// none can go on: the program then finds the connection closed before it sends one, as it
    /// would without Ravine, and opens another.
    fn nextRequest(self: *Exchange) OneError!bool {
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        const deadline = net.deadlineIn(self.idleMs());
        while (true) {
            // No request waits for a reply: the host has nothing to say but that it leaves.
            if (self.ulen == 0) switch (try upstream.tryRead(self.ubuf)) {
                .moved => |n| self.ulen = n,
                .ended => return false,
                .want_read, .want_write => {},
            };
            if (self.ulen > 0) {
                // Taken for the reply to the next request, it would answer something else.
                self.note("\"reply-refused\",\"why\":\"answers-no-request\"", .{});
                return false;
            }
            if (self.clen > 0) return true;
            switch (try client.tryRead(self.cbuf)) {
                .moved => |n| {
                    self.clen = n;
                    return true;
                },
                .ended => return false,
                .want_read, .want_write => {},
            }
            var fds = [3]c.pollfd{
                .{ .fd = client.fd, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = upstream.fd, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = self.conn.cancel, .events = c.POLL.IN, .revents = 0 },
            };
            try net.pollUntil(&fds, deadline);
        }
    }

    /// What the rules let through: `held` waits for your answer first.
    const Allowed = struct { held: bool, rule: []const u8, version: u64 };

    /// The computer's rules decide each request Ravine reads, by what it is
    /// (`allow-hold-or-deny`). A connection your yes let go as a whole is allowed by it: only a
    /// deny rule refuses its requests. Null once the request was refused. `text` holds the words
    /// of the rule that decided.
    fn askRules(self: *Exchange, head: []const u8, request: *const http1.Request, route: ?model.Route, text: *policy.RuleText) ?Allowed {
        // A request that asks its host to take another method or path (`http1.Overrides`) is
        // matched as one whose method or path is not known.
        const overridden = rules.Overridden.of(request.overrides(head));
        const ruled = self.conn.registry().verdict(.{ .host = self.conn.host, .method = request.method.of(head), .path = request.path.of(head), .overridden = overridden }, false, text);
        const rule_action = self.actionOf(ruled.v);
        // Whether the override is why the request is not let through as it would be without it:
        // the record and the refusal then say so.
        const by_override: rules.Overridden = if (!overridden.any() or (if (rule_action) |a| a.allows() else false)) .{} else blk: {
            var plain_text: policy.RuleText = undefined;
            const plain = self.conn.registry().verdict(.{ .host = self.conn.host, .method = request.method.of(head), .path = request.path.of(head) }, false, &plain_text);
            const plain_rank: u8 = if (self.actionOf(plain.v)) |a| a.rank() else 3;
            const rank: u8 = if (rule_action) |a| a.rank() else 3;
            break :blk if (rank > plain_rank) overridden else .{};
        };
        var override_buf: [40]u8 = undefined;
        const override_note: []const u8 = if (by_override.any()) std.fmt.bufPrint(&override_buf, ",\"override\":\"{s}\"", .{by_override.word()}) catch "" else "";
        if (if (rule_action) |a| a.denies() else true) {
            if (ruled.rule.len > 0) self.noteDecided(head, request);
            self.note("\"request-refused\",\"why\":\"{s}\",\"rule\":\"{s}\",\"rule_version\":{d}{s}", .{ if (ruled.rule.len > 0) "denied-by-rule" else "host-not-on-the-list", ruled.rule, ruled.version, override_note });
            const why: refusal.Why = if (!by_override.any())
                self.whyOf(ruled.rule, text.reasonText())
            else if (ruled.rule.len > 0)
                .{ .rule = .{ .id = ruled.rule, .host = self.conn.host, .reason = text.reasonText(), .overridden = by_override.words() } }
            else
                .{ .overridden = .{ .host = self.conn.host, .what = by_override.words() } };
            self.refuseRequest(route, why);
            return null;
        }
        const held = if (rule_action) |a| switch (a) {
            .hold => true,
            .allow, .deny => false,
        } else false;
        return .{ .held = held, .rule = ruled.rule, .version = ruled.version };
    }

    /// Says a request the rules let through or refused at once was decided by them, when a yes is
    /// kept that may be for this one. One with a body is told only when it was read whole (`noteWholeDecided`): its key is not known before.
    fn noteDecided(self: *Exchange, head: []const u8, request: *const http1.Request) void {
        const shared = self.conn.shared;
        if (request.body.hasBody() or !shared.holds.keepsLate()) return;
        var b = hold.Fingerprint.Begun.of(self.conn.host, self.conn.port, request.method.of(head), request.target.of(head));
        b.overridesOf(request, head);
        b.upgradeOf(request);
        shared.holds.decidedByRules(b.finish(hold.bodyHash("")).key);
    }

    /// `noteDecided` for a model call, once its body was read whole and the rules on its request and
    /// on its tools let it through or refused it.
    fn noteWholeDecided(self: *Exchange, begun: *const ?hold.Fingerprint.Begun) void {
        const holds = &self.conn.shared.holds;
        var b = begun.* orelse return;
        if (holds.keepsLate()) holds.decidedByRules(b.finish(hold.bodyHash(self.held.items)).key);
    }

    /// The WebSocket a request asks for, kept for the reply that confirms it.
    const Upgrade = struct {
        /// Set when the request is a whole WebSocket handshake: no other is confirmed.
        key: ?[24]u8 = null,
        protocols: ?http1.Request.OfferedProtocols = null,
        extensions: ws.Extensions = .{},

        fn deinit(u: *Upgrade, gpa: std.mem.Allocator) void {
            if (u.protocols) |*p| p.deinit(gpa);
            u.protocols = null;
        }
    };

    /// Reads into `u` what the request asks of a WebSocket, if anything. False once it was
    /// refused.
    fn readUpgrade(self: *Exchange, head: []const u8, request: *const http1.Request, limited_model: bool, u: *Upgrade) OneError!bool {
        const whole = request.isWebSocketUpgrade(head);
        if (whole) {
            if (request.fields.sec_websocket_key) |k| {
                const key = k.of(head);
                if (key.len == 24) u.key = key[0..24].*;
            }
            u.protocols = request.copyOfferedWebSocketProtocols(self.gpa, head) catch |err| switch (err) {
                error.Invalid => {
                    self.note("\"request-refused\",\"why\":\"bad-websocket-protocol\"", .{});
                    self.answer("400 Bad Request", "bad-websocket-protocol");
                    return false;
                },
                error.OutOfMemory => return error.Cut,
            };
        }
        // Refuse any WebSocket upgrade attempt on a limited model host, even an incomplete one,
        // before it reaches the provider.
        if (limited_model and (whole or request.fields.upgrade_websocket)) {
            // Its messages would go on before they are read.
            self.note("\"request-refused\",\"why\":\"websocket-not-read-before-sending\"", .{});
            self.answer("403 Forbidden", "a limited computer's messages to a model host are read before they are sent, which a WebSocket does not allow");
            return false;
        }
        if (request.fields.upgrade_websocket) u.extensions = parseWsExtensions(head, request.headers()) catch {
            self.note("\"request-refused\",\"why\":\"unknown-websocket-extension\"", .{});
            self.answer("400 Bad Request", "an unknown WebSocket extension is not allowed");
            return false;
        };
        return true;
    }

    /// Reads the host's reply and those before it (`1xx`), and forwards them. Returns whether the
    /// host goes on reading after it. `early_reply`: the reply came before the request's body
    /// ended.
    fn relayReplies(self: *Exchange, is_head: bool, early_reply: bool, route: ?model.Route, upgrade: *Upgrade) OneError!bool {
        // The reply: one monotonic `response_header_ms` limit across interim 1xx and final head.
        self.reply_whole = false;
        const reply_deadline = net.deadlineIn(self.conn.shared.timeouts.response_header_ms);
        while (true) {
            const reply_head_len = (http1.readHead(HostHead{ .ex = self }, self.ubuf, &self.ulen, reply_deadline) catch |err| switch (err) {
                error.Closed => return error.Closed,
                error.Cut => return error.Cut,
                error.TimedOut => {
                    self.note("\"reply-cut\",\"why\":\"no-reply-in-time\"", .{});
                    var words: [160]u8 = undefined;
                    const seconds = @divTrunc(self.conn.shared.timeouts.response_header_ms, 1000);
                    self.say("504 Gateway Timeout", "", std.fmt.bufPrint(&words, "Ravine forwarded this, and its host did not begin to reply within {d} seconds.\n", .{seconds}) catch return false);
                    return false;
                },
                else => {
                    self.note("\"reply-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                    self.answer("502 Bad Gateway", "the host's reply could not be read");
                    return false;
                },
            }) orelse {
                self.note("\"reply-refused\",\"why\":\"host-closed-before-reply\"", .{});
                return false;
            };
            var response: http1.Response = undefined;
            response.parse(self.ubuf[0..reply_head_len]) catch |err| {
                self.note("\"reply-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                self.answer("502 Bad Gateway", "the host's reply could not be read");
                return false;
            };
            if (response.status == 101) {
                const key = if (upgrade.key) |*k| k else return self.cut("upgrade-not-read");
                const offered = upgrade.protocols orelse return self.cut("upgrade-not-read");
                const reply_head = self.ubuf[0..reply_head_len];
                if (early_reply or !response.isWebSocketUpgrade() or
                    !response.matchesWebSocketKey(reply_head, key) or
                    !response.matchesWebSocketProtocol(reply_head, offered.items()))
                {
                    // A switch the boundary did not ask for, an early 101 before the request body
                    // finished, or a 101 that does not confirm the WebSocket handshake: what
                    // follows is not read.
                    return self.cut("upgrade-not-read");
                }
                try self.searchHead(self.ubuf[0..reply_head_len], &response);
                const resp_ws_ext = parseWsExtensions(self.ubuf[0..reply_head_len], response.headers()) catch {
                    return self.cut("unknown-websocket-extension");
                };
                if (resp_ws_ext.permessage_deflate and !upgrade.extensions.permessage_deflate) {
                    return self.cut("unknown-websocket-extension");
                }
                upgrade.deinit(self.gpa);
                try self.sendProgram(self.ubuf[0..reply_head_len]);
                try self.relayUpgraded(route, reply_head_len, resp_ws_ext);
                return false;
            }
            if (response.status < 200) {
                try self.forwardInterim(reply_head_len, &response);
                continue;
            }
            const keep = self.relayReply(&response, reply_head_len, is_head, route) catch |err| switch (err) {
                // Begun and not ended: the program must not take it for whole.
                error.Closed, error.TimedOut, error.Cut => return error.Cut,
            };
            self.reply_whole = true;
            return keep;
        }
    }

    /// Forwards a reply that comes before the reply, such as `100 Continue`, once searched.
    fn forwardInterim(self: *Exchange, head_len: usize, response: *const http1.Response) OneError!void {
        try self.searchHead(self.ubuf[0..head_len], response);
        try self.sendProgram(self.ubuf[0..head_len]);
        if (response.status == 100) if (self.upload) |*u| {
            u.told = true;
        };
        std.mem.copyForwards(u8, self.ubuf[0 .. self.ulen - head_len], self.ubuf[head_len..self.ulen]);
        self.ulen -= head_len;
    }

    fn noteSwaps(self: *Exchange, head: []const u8, swapped: *const swap.Result) void {
        for (swapped.swaps()) |e| {
            self.note("\"secret-swapped\",\"secret\":\"{s}\",\"place\":\"{t}\"", .{ self.secrets[e.secret].name, e.place });
        }
        for (swapped.notes()) |s| {
            var name_buf: [80]u8 = undefined;
            self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"of\":\"{s}\",\"where\":\"{t}\",\"header\":\"{s}\",\"why\":\"{t}\"", .{
                self.secrets[s.secret].name,                                                                            self.secrets[s.secret].computer, s.where,
                if (s.header) |h| self.conn.shared.record.shown(&name_buf, h.of(head), name_buf.len) orelse "" else "", s.why,
            });
        }
        if (swapped.seen_more > 0) self.note("\"placeholder-seen\",\"where\":\"head\",\"more\":{d}", .{swapped.seen_more});
    }

    /// Registers a request about to be sent, so that a newer policy whose rules refuse it cuts it
    /// whatever it still carries. One that came into force since it was decided cuts it here.
    fn goesOn(self: *Exchange, request: *const policy.Request) OneError!void {
        if (self.conn.registry().requestOn(&self.conn.entry, request)) return;
        self.note("\"request-refused\",\"why\":\"policy-narrowed\"", .{});
        return error.Cut;
    }

    /// What became of a request held for your answer, once it is ready to be sent.
    const Settled = enum { refused, by_rule, by_you };

    /// Holds the request for your answer, and readies it to be sent once let go.
    fn settleHeldRequest(
        self: *Exchange,
        b: *hold.Fingerprint.Begun,
        held_body: []const u8,
        read_tools: ?model.RequestRead,
        http_rule: []const u8,
        tools_hold_now: ?ToolsNow,
        route: ?model.Route,
        facts: rules.Facts,
    ) OneError!Settled {
        var fp = b.finish(hold.bodyHash(held_body));
        if (read_tools) |*r| fp.ruleTools(r.tools(), r.toolsOverflow());
        fp.heldBy(http_rule, null);
        if (tools_hold_now) |*t| {
            var shown_buf: [rules.tool_kind_max]u8 = undefined;
            const shown = self.heldKinds(t.kind orelse "", if (read_tools) |*r| r.tools() else &.{}, &shown_buf) catch |err| switch (err) {
                error.OutOfMemory => return error.Cut,
            };
            fp.heldBy(t.rule, shown);
        }
        self.clearTools(&fp) catch |err| switch (err) {
            error.OutOfMemory => return error.Cut,
        };
        const yes = switch (try self.holdRequest(&fp, route, facts)) {
            .stop => return .refused,
            .go => |y| y,
        };
        if (!self.readyAfterHold(&fp, yes, route, facts)) return .refused;
        return if (yes == null) .by_rule else .by_you;
    }

    fn wipeHead(self: *Exchange, len: usize, scratch_used: usize) void {
        std.crypto.secureZero(u8, self.out[0..len]);
        std.crypto.secureZero(u8, self.scratch[0..scratch_used]);
    }

    /// How a request's body went.
    const BodyEnd = struct {
        /// Every byte of its content was decoded and handed to the reader.
        read_whole: bool = true,
        /// Bytes of content, as they came.
        content: u64 = 0,
    };

    /// The body of a request on its way to the host.
    const Upload = struct {
        body: http1.Body,
        /// Read from the program and not taken apart yet, in `cbuf`.
        rest: []u8,
        /// Taken apart, and to be written to the host as it came.
        out: []const u8 = &.{},
        coding: decode.Coding,
        /// Reads what the coding hides, for as long as it can.
        decoder: ?decode.Decoder = null,
        /// First content bytes before decoding, to reject ambiguous zlib/raw-DEFLATE polyglots on
        /// held model requests even when chunked transfer encoding wraps the body.
        deflate_head: [5]u8 = undefined,
        deflate_head_len: u8 = 0,
        unread: ?[]const u8 = null,
        content: u64 = 0,
        /// The body was read before it is sent: nothing of it is read again.
        was_held: bool = false,
        /// The host takes no more of it.
        refused: bool = false,
        /// The program was told to send it (`100 Continue`).
        told: bool = false,
        /// What a step that could not go on waits for.
        waits: enum { program_in, program_out, host_in, host_out } = .host_out,
        /// The last of the body, of a program that is gone (`takeLast`). `rest` lies in it then.
        last: std.ArrayList(u8) = .empty,

        fn of(body: http1.Body, rest: []u8, coding: decode.Coding) Upload {
            var u: Upload = .{ .body = body, .rest = rest, .coding = coding };
            switch (coding) {
                .identity => {},
                else => {
                    u.decoder = decode.Decoder.init(coding, request_decode_max) catch null;
                    if (u.decoder == null) u.unread = "coding-not-read";
                },
            }
            return u;
        }

        /// A body read whole before it is sent. `rest` is what came after it.
        fn ofHeld(bytes: []const u8, rest: []u8) Upload {
            return .{ .body = .init(.none), .rest = rest, .out = bytes, .coding = .identity, .was_held = true };
        }

        fn deinit(u: *Upload, gpa: std.mem.Allocator) void {
            if (u.decoder) |*d| d.deinit();
            u.decoder = null;
            u.last.clearAndFree(gpa);
        }

        fn isDone(u: *const Upload) bool {
            return u.out.len == 0 and u.body.done();
        }
    };

    /// Takes apart what of `rest` belongs to the body: its content is looked through for
    /// placeholders and given to `reader`. Returns how many bytes that is.
    fn takeBody(self: *Exchange, u: *Upload, reader: *model.MaybeReader) struct { used: usize, broken: ?anyerror } {
        var tee: RequestTee = .{ .detector = if (self.detector) |*d| d else null, .body = reader };
        var used: usize = 0;
        while (used < u.rest.len and !u.body.done()) {
            const seg = u.body.next(u.rest[used..]) catch |err| return .{ .used = used, .broken = err };
            const bytes = u.rest[used..][0..seg.len];
            switch (seg.kind) {
                // A placeholder in a request's trailer is noted as anywhere else.
                .trailer => if (self.detector) |*d| d.feed(bytes),
                .content => {
                    u.content += bytes.len;
                    if (u.deflate_head_len < u.deflate_head.len) {
                        const take = @min(bytes.len, u.deflate_head.len - @as(usize, u.deflate_head_len));
                        @memcpy(u.deflate_head[u.deflate_head_len..][0..take], bytes[0..take]);
                        u.deflate_head_len += @intCast(take);
                    }
                    if (u.unread) |_| {} else if (u.decoder) |*d| {
                        d.feed(bytes, self.dscratch, &tee) catch |err| {
                            u.unread = switch (err) {
                                error.TooLarge => "unpacks-past-the-limit",
                                else => "not-what-its-coding-says",
                            };
                        };
                    } else tee.plain(bytes);
                },
                .framing, .end => {},
            }
            used += seg.len;
        }
        return .{ .used = used, .broken = null };
    }

    /// Says what could not be read of a body, and which placeholders it held.
    fn noteBody(self: *Exchange, u: *Upload) void {
        if (u.decoder) |*d| {
            // Flush any buffered 1-byte deflate prefix before checking stream completion.
            if (u.unread == null) {
                var tee: RequestTee = .{ .detector = if (self.detector) |*det| det else null, .body = &self.request_body };
                d.finish(self.dscratch, &tee) catch |err| {
                    u.unread = switch (err) {
                        error.TooLarge => "unpacks-past-the-limit",
                        else => "not-what-its-coding-says",
                    };
                };
            }
            // A coding that stops before the body does leaves bytes nobody read.
            if (u.unread == null and !d.atEnd()) u.unread = "not-what-its-coding-says";
        }
        if (u.unread) |why| self.note("\"request-body-not-read\",\"why\":\"{s}\",\"coding\":\"{s}\"", .{ why, u.coding.name() });
        const d = if (self.detector) |*d| d else return;
        for (d.found.slice()) |r| {
            self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"where\":\"body\",\"form\":\"{s}\",\"at\":{d}", .{ self.placeholderName(r.secret), r.kind.name(), r.at });
        }
        if (d.found.more > 0) self.note("\"placeholder-seen\",\"where\":\"body\",\"more\":{d}", .{d.found.more});
    }

    /// Lets go of a request read whole: the memory, and what it counted.
    fn dropHeld(self: *Exchange) void {
        std.crypto.secureZero(u8, self.held.items);
        self.held.clearAndFree(self.gpa);
        self.held_share.drop();
    }

    /// Reads more of a body kept whole. Null once it has to give its room back: it came slowly,
    /// and the computer's connections keep more than half of what they may, so that programs
    /// that send a byte now and then never keep the others out.
    fn readKept(self: *Exchange, began_ms: i64) net.Error!?usize {
        const client = &self.conn.client;
        const shared = self.conn.shared;
        const slow_ms = shared.timeouts.slow_body_ms;
        const deadline = net.deadlineIn(self.idleMs());
        while (true) {
            _ = try net.leftMs(deadline);
            const for_read = switch (try client.tryRead(self.cbuf[0..read_max])) {
                .moved => |n| return n,
                .ended => return 0,
                .want_read => true,
                .want_write => false,
            };
            if (net.monotonicMs() - began_ms > slow_ms and shared.kept.held.load(.monotonic) > shared.kept.max / 2) return null;
            const slice = @min(deadline, net.monotonicMs() + @max(@divTrunc(slow_ms, 4), 1));
            net.waitUntil(client.fd, for_read, slice, self.conn.cancel) catch |err| switch (err) {
                error.TimedOut => {},
                error.Closed => return err,
            };
        }
    }

    /// Reads the request's body whole into `held`, as it came, for the caller to send once it has
    /// read it.
    fn holdRequestBody(self: *Exchange, body: http1.Body, rest: *[]u8, coding: decode.Coding, reader: *model.MaybeReader, hold_to_parse: bool) OneError!BodyEnd {
        if (self.detector) |*d| d.reset();
        var u: Upload = .of(body, rest.*, coding);
        defer u.deinit(self.gpa);
        const began_ms = net.monotonicMs();
        while (!u.body.done()) {
            if (u.rest.len == 0) {
                const n = try self.readKept(began_ms) orelse {
                    self.note("\"request-refused\",\"why\":\"too-slow-to-read-before-sending\"", .{});
                    self.answer("408 Request Timeout", "it is read whole before it is sent, and it came too slowly while other requests waited for room");
                    return error.Cut;
                };
                if (n == 0) return error.Closed;
                u.rest = self.cbuf[0..n];
            }
            const took = self.takeBody(&u, reader);
            // A request that breaks its framing is not sent at all.
            if (took.broken) |err| {
                self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                return error.Cut;
            }
            if (self.held.items.len + took.used > request_hold_max) {
                self.note("\"request-refused\",\"why\":\"too-large-to-read-before-sending\"", .{});
                self.answer("413 Content Too Large", if (hold_to_parse)
                    "a limited computer's model call is read before it is sent, and this one is too large"
                else
                    "a request held for your answer is read whole first, and this one is too large");
                return error.Cut;
            }
            if (!self.held_share.add(took.used)) {
                self.note("\"request-refused\",\"why\":\"too-many-read-before-sending\"", .{});
                // Nothing is wrong with this one: the same request passes once there is room.
                self.answerWith("503 Service Unavailable", "Retry-After: 1\r\n", "it is read whole before it is sent, and other requests of this computer that are fill the room for that");
                return error.Cut;
            }
            self.held.appendSlice(self.gpa, u.rest[0..took.used]) catch return error.Cut;
            u.rest = u.rest[took.used..];
        }
        rest.* = u.rest;
        if (hold_to_parse and u.content > 0) switch (coding) {
            .deflate => if (u.unread == null) {
                const head_bytes = u.deflate_head[0..u.deflate_head_len];
                if (head_bytes.len < 2 or !decode.isZlibHeader(head_bytes[0], head_bytes[1]) or decode.isRawDeflateStoredHeader(head_bytes)) {
                    u.unread = "ambiguous-deflate";
                }
            },
            .identity, .gzip, .zstd, .br, .unknown => {},
        };
        self.noteBody(&u);
        return .{ .read_whole = u.unread == null, .content = u.content };
    }

    /// Sends the request's body. Returns true when the host answered before it had all of it, or
    /// takes no more of it: its reply is then forwarded while what can be sent still is, and the
    /// connection is not used again.
    fn sendBody(self: *Exchange) OneError!bool {
        if (self.detector) |*d| {
            if (self.upload) |*u| if (!u.was_held) d.reset();
        }
        var limit: Limit = .idle(self);
        while (self.upload) |*u| {
            if (u.refused) return true;
            if (u.isDone()) {
                self.endUpload(u);
                return false;
            }
            // The host may answer before the body ends, with `100 Continue` or with a refusal.
            if (try self.interimOrEarly()) return true;
            try self.waitWith(&self.conn.upstream, c.POLL.IN, &limit);
        }
        return false;
    }

    /// Says in the record that a request's body stopped on its way: its program sent no more of it,
    /// or its host took no more, for as long as either may.
    fn notSent(self: *Exchange, err: OneError) OneError {
        switch (err) {
            error.TimedOut => {
                self.note("\"request-cut\",\"why\":\"nothing-moved-in-time\"", .{});
                return error.Cut;
            },
            error.Closed, error.Cut => return err,
        }
    }

    /// How long a wait for the host goes before the program's side is looked at.
    const look_ms = 50;

    /// Sends what is left of the body once the host's reply ended, for as long as the host takes
    /// it: it may still read what it was told it would get, slowly, also after a reply that says
    /// close, which says only that no further request is taken. It ends once the host refuses
    /// bytes, or once the body can never be whole, its program gone. With `waits_to_send`, a
    /// program that has sent none of it was told by the reply not to, unless it was told to send
    /// it before: a host may say both at once.
    fn sendRest(self: *Exchange, waits_to_send: bool) OneError!void {
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        var limit: Limit = .idle(self);
        // A reply that ends with its connection ends for the program at once.
        if (self.host_ended) client.endWriting(!self.cut_short);
        while (self.upload) |*u| {
            // What is left of a reply no one takes goes nowhere.
            if (self.program_lost) self.ulen = 0;
            if (u.refused or self.ulen > 0) return;
            if (waits_to_send and !u.told and !u.was_held and u.content == 0 and u.rest.len == 0) return;
            if (u.isDone()) return self.endUpload(u);
            if (!self.host_ended) switch (try upstream.tryRead(self.ubuf)) {
                // A second reply answers nothing.
                .moved => if (self.program_lost) continue else return,
                // It closed, or only finished sending, with a goodbye in TLS or without: what it
                // takes tells.
                .ended => self.host_ended = true,
                .want_read, .want_write => {},
            };
            // While bytes wait for the host nothing is read of the program, which may be gone.
            const looks = u.out.len > 0 and !u.body.done() and u.last.items.len == 0;
            var next = limit;
            if (looks) next.at = @min(limit.at, net.deadlineIn(look_ms));
            const before = .{ .sent = upstream.written_total, .came = client.read_total };
            // The end of what a host sends would end every wait for more of it at once.
            self.waitWith(upstream, if (self.host_ended) 0 else c.POLL.IN, &next) catch |err| switch (err) {
                error.TimedOut => {
                    if (!looks or net.monotonicMs() >= limit.at) return err;
                    if (peerGone(client.fd, true)) try self.takeLast(u);
                },
                error.Closed, error.Cut => return err,
            };
            if (upstream.written_total != before.sent or client.read_total != before.came) limit.moved();
        }
    }

    /// Takes what a program that ended its side left in its socket, which is the last of the
    /// request's body. Ends the exchange when that is not the whole of it: it never can be.
    fn takeLast(self: *Exchange, u: *Upload) OneError!void {
        // Not `cbuf`, whose bytes are still on their way to the host.
        u.last.appendSlice(self.gpa, u.rest) catch return error.Closed;
        var buf: [16 * 1024]u8 = undefined;
        while (true) switch (self.conn.client.tryRead(&buf) catch break) {
            .moved => |n| u.last.appendSlice(self.gpa, buf[0..n]) catch return error.Closed,
            .want_read, .want_write, .ended => break,
        };
        u.rest = u.last.items;
        // Looked at in a copy: `takeBody` reads it as it goes on.
        var body = u.body;
        var at: usize = 0;
        while (at < u.rest.len and !body.done()) {
            const seg = body.next(u.rest[at..]) catch return error.Closed;
            at += seg.len;
        }
        if (!body.done()) return error.Closed;
    }

    /// Sends what can be of the body without waiting, one piece at most. Returns whether anything
    /// moved.
    fn stepUpload(self: *Exchange, u: *Upload) OneError!bool {
        const upstream = &self.conn.upstream;
        var moved = false;
        while (!u.refused) {
            if (u.out.len > 0) {
                switch (upstream.tryWrite(u.out) catch net.Stream.Step.ended) {
                    .moved => |n| {
                        u.out = u.out[n..];
                        return true;
                    },
                    .want_read => u.waits = .host_in,
                    .want_write => u.waits = .host_out,
                    // It may have said why first.
                    .ended => u.refused = true,
                }
                return moved;
            }
            if (u.body.done()) return moved;
            if (u.rest.len == 0) {
                switch (try self.conn.client.tryRead(self.cbuf[0..read_max])) {
                    .moved => |n| u.rest = self.cbuf[0..n],
                    .want_read => {
                        u.waits = .program_in;
                        return moved;
                    },
                    .want_write => {
                        u.waits = .program_out;
                        return moved;
                    },
                    .ended => return error.Closed,
                }
                moved = true;
            }
            // Everything of this piece that belongs to the body goes on as it came.
            const took = self.takeBody(u, &self.request_body);
            if (took.broken) |err| {
                // What was well-formed before the break was the program's to send.
                try upstream.writeAll(u.rest[0..took.used], self.idleMs());
                self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                return error.Cut;
            }
            u.out = u.rest[0..took.used];
            u.rest = u.rest[took.used..];
        }
        return moved;
    }

    /// The whole body was sent: what came after it belongs to the next request.
    fn endUpload(self: *Exchange, u: *Upload) void {
        if (!u.was_held) {
            self.noteBody(u);
            // What a program that is gone sent after it is no request: there is no one to answer.
            const after = if (u.last.items.len > 0) u.rest[0..0] else u.rest;
            std.mem.copyForwards(u8, self.cbuf[0..after.len], after);
            self.clen = after.len;
        }
        const was_held = u.was_held;
        self.dropUpload();
        // Its reply may last for minutes: what was sent is not kept meanwhile.
        if (was_held) self.dropHeld();
    }

    fn dropUpload(self: *Exchange) void {
        if (self.upload) |*u| u.deinit(self.gpa);
        self.upload = null;
    }

    /// How long a wait of the exchange may last.
    const Limit = struct {
        at: i64,
        /// Starts again each time something moves; null for a limit on the whole.
        idle_ms: ?i32 = null,

        fn idle(self: *const Exchange) Limit {
            return .{ .at = net.deadlineIn(self.idleMs()), .idle_ms = self.idleMs() };
        }

        fn moved(l: *Limit) void {
            if (l.idle_ms) |ms| l.at = net.deadlineIn(ms);
        }
    };

    /// Whether the head of another request came whole. One that did not, from a program that ended
    /// its side, never will.
    fn holdsRequest(self: *const Exchange) bool {
        return (http1.headEnd(self.cbuf[0..self.clen]) catch null) != null;
    }

    /// Waits until `s` is ready for `event`, or something else moved meanwhile: what is left of
    /// the request's body goes on, whatever the exchange waits for, and once none is, the host is
    /// told when the program ends. The caller tries again.
    fn waitWith(self: *Exchange, s: *const net.Stream, event: i16, limit: *Limit) OneError!void {
        const sends: ?*Upload = if (self.upload) |*u| (if (u.refused) null else u) else null;
        if (sends) |u| {
            if (try self.stepUpload(u)) {
                limit.moved();
                return;
            }
            // The host takes no more of it, and may have ended its own side: there may be nothing left
            // to wait for, which the caller tells.
            if (u.refused) return;
        }
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        var fds = [3]c.pollfd{
            .{ .fd = client.fd, .events = 0, .revents = 0 },
            .{ .fd = upstream.fd, .events = 0, .revents = 0 },
            .{ .fd = self.conn.cancel, .events = c.POLL.IN, .revents = 0 },
        };
        const program = &fds[0];
        const host = &fds[1];
        (if (s == client) program else host).events |= event;
        if (sends) |u| if (!u.refused and !u.isDone()) switch (u.waits) {
            .program_in => program.events |= c.POLL.IN,
            .program_out => program.events |= c.POLL.OUT,
            .host_in => host.events |= c.POLL.IN,
            .host_out => host.events |= c.POLL.OUT,
        };
        const watches = self.upload == null and !self.program_ended and self.clen < self.cbuf.len;
        if (watches) {
            // What it sends meanwhile is the start of its next request.
            switch (try client.tryRead(self.cbuf[self.clen..])) {
                .moved => |n| self.clen += n,
                .ended => self.program_ended = true,
                .want_read, .want_write => {},
            }
            if (!self.program_ended) program.events |= c.POLL.IN;
        }
        if (self.program_ended and !self.host_told and self.upload == null and !self.holdsRequest()) {
            // It left, or is only done sending: the host is told what Ravine was told, and stops
            // its work or answers, as it would without Ravine. A request that is already here is
            // sent first.
            self.host_told = true;
            upstream.endWriting(!client.cut_short);
            return;
        }
        // A socket nothing is asked of would still say that its other side is gone, and end every
        // wait at once.
        for (fds[0..2]) |*p| {
            if (p.events == 0) p.fd = -1;
        }
        try net.pollUntil(&fds, limit.at);
    }

    /// Reads what the host sends into `buf`. 0 at its end.
    fn readHost(self: *Exchange, buf: []u8, limit: *Limit) OneError!usize {
        const upstream = &self.conn.upstream;
        while (true) {
            _ = try net.leftMs(limit.at);
            switch (try upstream.tryRead(buf)) {
                .moved => |n| return n,
                .ended => return 0,
                .want_read => try self.waitWith(upstream, c.POLL.IN, limit),
                .want_write => try self.waitWith(upstream, c.POLL.OUT, limit),
            }
        }
    }

    /// The host's side, for `http1.readHead`.
    const HostHead = struct {
        ex: *Exchange,

        pub fn readUntil(h: HostHead, buf: []u8, deadline: i64) OneError!usize {
            var limit: Limit = .{ .at = deadline };
            return h.ex.readHost(buf, &limit);
        }
    };

    fn sendProgram(self: *Exchange, bytes: []const u8) OneError!void {
        const client = &self.conn.client;
        var limit: Limit = .idle(self);
        var done: usize = 0;
        while (done < bytes.len) {
            _ = try net.leftMs(limit.at);
            switch (client.tryWrite(bytes[done..]) catch |err| {
                self.program_lost = true;
                return err;
            }) {
                .moved => |n| {
                    done += n;
                    limit.moved();
                },
                .ended => return error.Closed,
                .want_read => try self.waitWith(client, c.POLL.IN, &limit),
                .want_write => try self.waitWith(client, c.POLL.OUT, &limit),
            }
        }
    }

    /// The headers and query parameters a credential sits in, whatever its format. A header's
    /// name is compared with `_` read as `-`, as some servers read it.
    const credential_headers = [_][]const u8{ "authorization", "proxy-authorization", "x-api-key", "api-key", "x-goog-api-key" };
    /// `$key`, `$access_token`, `$oauth_token`, `oauth_token`, `bearer_token` and `auth_token`
    /// cover Google's and common gateway query parameter names for credentials.
    const credential_params = [_][]const u8{
        "key",
        "$key",
        "api_key",
        "apikey",
        "access_token",
        "$access_token",
        "oauth_token",
        "$oauth_token",
        "bearer_token",
        "auth_token",
        "token",
    };
    /// Cookies a host behind Cloudflare sets for bot management, which every program sends back:
    /// they sign nobody in.
    const benign_cookies = [_][]const u8{ "__cf_bm", "cf_clearance" };

    /// Where the request carries a credential that is not this computer's: not exactly a
    /// placeholder of a secret this connection may swap here, and not a token of a subscription
    /// sign-in of this computer on this host, which is known by its account since its token is
    /// renewed. Null when it carries none.
    fn foreignCredential(self: *Exchange, head: []const u8, request: *const http1.Request) ?[]const u8 {
        for (request.headers()) |h| {
            const name = h.name.of(head);
            for (credential_headers) |c_name| {
                if (!http1.headerNameIs(name, c_name)) continue;
                const where: CredentialAt = if (std.mem.endsWith(u8, c_name, "authorization")) .authorization else .whole;
                if (!self.ownCredential(h.value.of(head), where)) return c_name;
            }
            if (http1.headerNameIs(name, "cookie")) {
                // Some readers split cookies on `,` as well as `;`: each piece is one.
                var cookies = std.mem.tokenizeAny(u8, h.value.of(head), ";,");
                while (cookies.next()) |pair| {
                    const cookie = std.mem.trim(u8, pair, " \t");
                    if (cookie.len == 0) continue;
                    const eq = std.mem.findScalar(u8, cookie, '=') orelse cookie.len;
                    const benign = for (benign_cookies) |b| {
                        if (std.mem.eql(u8, std.mem.trim(u8, cookie[0..eq], " \t"), b)) break true;
                    } else false;
                    if (benign) continue;
                    if (!self.ownCredential(cookie[@min(eq + 1, cookie.len)..], .whole)) return "cookie";
                }
            }
        }
        const query = if (request.query) |q| q.of(head) else return null;
        var params = std.mem.tokenizeAny(u8, query, "&;");
        while (params.next()) |param| {
            const eq = std.mem.findScalar(u8, param, '=') orelse param.len;
            var name_buf: [64]u8 = undefined;
            // A name written with escapes, `+` spaces or ASCII whitespace padding is normalized
            // before matching; one too long to be a credential's is none of them.
            const name = queryParamName(param[0..eq], &name_buf) orelse continue;
            for (credential_params) |p_name| {
                if (!std.ascii.eqlIgnoreCase(name, p_name)) continue;
                var value_buf: [512]u8 = undefined;
                const value = percentDecoded(param[@min(eq + 1, param.len)..], &value_buf) orelse return "query";
                if (!self.ownCredential(value, .whole)) return "query";
            }
        }
        return null;
    }

    /// Where a credential sits: in `Authorization`, after a scheme, or alone, as a whole value.
    const CredentialAt = enum { authorization, whole };

    /// Schemes of `Authorization` that name no one: what follows is the whole credential.
    const bare_schemes = [_][]const u8{ "bearer", "token", "apikey", "api-key", "bot", "oauth" };
    /// Users of Basic that are no secret: a credential in the password goes with them.
    const basic_users = [_][]const u8{ "", "x-access-token", "oauth2", "token", "api", "user" };

    /// Whether `value` is exactly this computer's: a placeholder of a secret this connection may
    /// swap here, alone, or in `Authorization` after a scheme that names no one, or as Basic's
    /// password with a user that is no secret; or a token of one of its subscription sign-ins.
    fn ownCredential(self: *Exchange, value: []const u8, where: CredentialAt) bool {
        const host = self.conn.host;
        const trimmed = std.mem.trim(u8, value, " \t");
        var token: ?[]const u8 = null;
        var basic_buf: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &basic_buf);
        var basic: ?Basic = null;
        switch (where) {
            .whole => {},
            .authorization => if (std.mem.findScalar(u8, trimmed, ' ')) |sp| {
                const scheme = trimmed[0..sp];
                const rest = trimmed[sp + 1 ..];
                // One token after one space: anything more is not a credential of one piece.
                if (std.mem.findAny(u8, rest, " \t") == null) {
                    for (bare_schemes) |b| {
                        if (std.ascii.eqlIgnoreCase(scheme, b)) token = rest;
                    }
                    if (std.ascii.eqlIgnoreCase(scheme, "basic")) basic = basicOf(rest, &basic_buf);
                }
            },
        }
        for (self.secrets) |s| {
            if (!self.applied.cfg.holds(s) or !config.Config.inList(s.hosts, host)) continue;
            if (std.mem.eql(u8, trimmed, s.placeholder)) return true;
            if (token) |t| {
                if (std.mem.eql(u8, t, s.placeholder)) return true;
            }
            if (basic) |b| {
                if (!std.mem.eql(u8, b.password, s.placeholder)) continue;
                for (basic_users) |u| {
                    if (std.mem.eql(u8, b.user, u)) return true;
                }
                if (std.mem.eql(u8, b.user, s.placeholder)) return true;
            }
        }
        const d = self.conn.shared.decoders orelse return false;
        const account = d.accountOf(host, trimmed) orelse return false;
        for (self.applied.cfg.subscriptions) |sub| {
            if (std.ascii.eqlIgnoreCase(sub.host, host) and std.mem.eql(u8, sub.account, account)) return true;
        }
        return false;
    }

    /// The name of the secret whose placeholder has index `index` in the placeholders' set.
    fn placeholderName(self: *Exchange, index: u32) []const u8 {
        var n: u32 = 0;
        for (self.secrets) |s| {
            if (s.placeholder.len < 8) continue;
            if (n == index) return s.name;
            n += 1;
        }
        return "";
    }

    /// Reads what the host sent while the request's body is still sent, if anything. An interim
    /// reply is forwarded; anything else is a reply ahead of time, left for the caller.
    fn interimOrEarly(self: *Exchange) OneError!bool {
        // A side that ended or was reset may have said why first: the caller finds out.
        switch (self.conn.upstream.tryRead(self.ubuf[self.ulen..]) catch return true) {
            .moved => |n| self.ulen += n,
            .ended => return true,
            .want_read, .want_write => return false,
        }
        while (http1.headEnd(self.ubuf[0..self.ulen]) catch return true) |end| {
            var response: http1.Response = undefined;
            response.parse(self.ubuf[0..end]) catch return true;
            if (response.status >= 200 or response.status == 101) return true;
            try self.forwardInterim(end, &response);
        }
        return false;
    }

    /// Searches a head the host sent before its reply (`1xx`, `101`) as the final head is: a
    /// value is replaced in place, and a value in what frames the reply cuts it.
    fn searchHead(self: *Exchange, head: []u8, response: *const http1.Response) OneError!void {
        const hs = self.host_set orelse return;
        const before = handshakeOf(response, head);
        var removals: redact.Removals = .{};
        escaped.redactAll(self.gpa, &hs.set, head, &removals, .{ .lines = false }) catch return self.cut("out-of-memory");
        if (removals.count() == 0) return;
        self.noteRemovals(&removals, "header");
        var again: http1.Response = undefined;
        again.parse(head) catch return self.cut("value-in-the-framing");
        if (again.status != response.status or
            again.isWebSocketUpgrade() != response.isWebSocketUpgrade() or
            !before.same(handshakeOf(&again, head))) return self.cut("value-in-the-framing");
    }

    /// What a program checks of a WebSocket handshake, hashed: the search writes over the head.
    const Handshake = struct {
        accept: ?u64,
        protocol: ?u64,

        fn same(a: Handshake, b: Handshake) bool {
            return a.accept == b.accept and a.protocol == b.protocol;
        }
    };

    fn handshakeOf(r: *const http1.Response, head: []const u8) Handshake {
        return .{
            .accept = if (r.fields.sec_websocket_accept) |s| std.hash.Wyhash.hash(0, s.of(head)) else null,
            .protocol = if (r.fields.sec_websocket_protocol) |s| std.hash.Wyhash.hash(0, s.of(head)) else null,
        };
    }

    fn cut(self: *Exchange, why: []const u8) OneError {
        self.note("\"reply-cut\",\"why\":\"{s}\"", .{why});
        return error.Cut;
    }

    fn noteRemovals(self: *Exchange, removals: *const redact.Removals, where: []const u8) void {
        const hs = self.host_set orelse return;
        for (removals.slice()) |r| {
            self.note("\"secret-removed\",\"secret\":\"{s}\",\"from\":\"{s}\",\"form\":\"{s}\",\"at\":{d},\"bytes\":{d}", .{ hs.names[r.secret], where, r.kind.name(), r.at, r.len });
        }
        if (removals.more > 0) self.note("\"secret-removed\",\"from\":\"{s}\",\"more\":{d}", .{ where, removals.more });
    }

    /// Forwards one reply. Returns whether the connection can carry another request.
    fn relayReply(self: *Exchange, response: *const http1.Response, head_len: usize, is_head: bool, route: ?model.Route) OneError!bool {
        const shared = self.conn.shared;
        const head = self.ubuf[0..head_len];
        const kind = response.body(is_head);
        const coding = decode.codingOf(if (response.fields.content_encoding) |s| s.of(head) else null);

        const reader = &self.reply_body;
        if (route) |r| {
            const content_type = if (response.fields.content_type) |s| s.of(head) else "";
            const framing: model.Framing = if (isEventStream(content_type)) .events else .json;
            if (shared.decoders) |d| self.reply_body.reader = d.open(r, .reply, framing, self.sink.sink());
            // What the provider says of its limits travels in headers, under each provider's own
            // names: they are recorded as they are.
            for (response.headers()) |h| {
                const name = h.name.of(head);
                const lower = std.ascii.startsWithIgnoreCase;
                if (lower(name, "anthropic-ratelimit-") or lower(name, "x-ratelimit-") or lower(name, "x-codex-") or lower(name, "retry-after") or lower(name, "request-id") or lower(name, "x-request-id")) {
                    var n_buf: [80]u8 = undefined;
                    var v_buf: [200]u8 = undefined;
                    self.note("\"model\",\"side\":\"reply\",\"header\":\"{s}\",\"value\":\"{s}\"", .{ shared.record.shown(&n_buf, name, n_buf.len) orelse "", shared.record.shown(&v_buf, h.value.of(head), v_buf.len) orelse "" });
                }
            }
        }
        self.note("\"reply\",\"status\":{d},\"coding\":\"{s}\",\"body\":\"{t}\"", .{ response.status, coding.name(), kind });

        var rest = self.ubuf[head_len..self.ulen];
        defer {
            std.mem.copyForwards(u8, self.ubuf[0..rest.len], rest);
            self.ulen = rest.len;
        }
        const keep = !kind.isUntilClose() and !response.fields.connection_close;
        defer if (reader.reader) |rd| {
            const read = rd.finishReply();
            const unread = read.unread + reader.not_given;
            reader.release();
            if (unread > 0 or read.lone_halves > 0) self.note("\"model\",\"side\":\"reply\",\"documents\":{d},\"not_read\":{d},\"lone_utf16_halves\":{d}", .{ read.documents, unread, read.lone_halves });
        };

        const hs = self.host_set orelse {
            // No secret goes to this host: nothing to search for, the reply passes as it came.
            try self.sendProgram(head);
            try self.relayUnsearched(kind, coding, &rest, reader);
            return keep;
        };

        // The head: a value in a header is replaced in place. If that changed how the reply is
        // framed, the reply cannot be forwarded as the host meant it.
        var removals: redact.Removals = .{};
        escaped.redactAll(self.gpa, &hs.set, head, &removals, .{ .lines = false }) catch return self.cut("out-of-memory");
        if (removals.count() > 0) {
            self.noteRemovals(&removals, "header");
            var again: http1.Response = undefined;
            again.parse(head) catch return self.cut("value-in-the-framing");
            if (again.status != response.status or !sameBody(again.body(is_head), kind) or
                !decode.codingOf(if (again.fields.content_encoding) |s| s.of(head) else null).same(coding)) return self.cut("value-in-the-framing");
        }

        if (!kind.hasBody()) {
            // No body follows, whatever coding the head names: a reply to HEAD, or a 304.
            try self.sendProgram(head);
            return keep;
        }
        if (coding.isIdentity()) {
            try self.sendProgram(head);
            const content_type = if (response.fields.content_type) |s| s.of(head) else "";
            try self.relayIdentity(kind, isEventStream(content_type), &rest, reader);
            return keep;
        }
        switch (coding) {
            .unknown => return self.cut("coding-not-read"),
            else => {},
        }
        // A compressed reply short enough to hold whole: searched before any of it goes on. When
        // there is no room to keep it, it goes on as one too long is.
        var share: Share = .{ .room = &self.conn.shared.kept };
        defer share.drop();
        switch (kind) {
            .length => |length| if (length <= self.applied.cfg.hold_whole_max and share.add(@intCast(length))) {
                try self.relayHeldWhole(&share, hs, response, head, length, coding, &rest, reader);
                return keep;
            },
            .none, .chunked, .until_close => {},
        }
        try self.sendProgram(head);
        try self.relayCompressed(hs, kind, coding, &rest, reader);
        return keep;
    }

    /// Reads more of a reply's body into `buf`. 0 at the end of what the host sends.
    fn readReply(self: *Exchange, buf: []u8) OneError!usize {
        var limit: Limit = .idle(self);
        return self.readHost(buf, &limit) catch |err| switch (err) {
            error.TimedOut => self.cut("host-fell-silent"),
            error.Closed, error.Cut => error.Cut,
        };
    }

    /// Whether more of a reply is in `rest`: none in time while the search holds something that is
    /// to go on by then (`redact.end_wait_ms`), and none at the end of one that lasts until its host
    /// closes.
    const More = enum { more, not_in_time, ended };

    /// `moreOfReply`, waiting until `due` at most when there is one.
    fn moreOfReplyBy(self: *Exchange, kind: http1.BodyKind, rest: *[]u8, due: ?i64) OneError!More {
        const at = due orelse return if (try self.moreOfReply(kind, rest)) .more else .ended;
        if (rest.len > 0) return .more;
        const buf = self.ubuf[0..read_max];
        var limit: Limit = .{ .at = at };
        const n = n: {
            // What came already is read first, however late it is.
            switch (self.conn.upstream.tryRead(buf) catch return error.Cut) {
                .moved => |n| break :n n,
                .ended => break :n 0,
                .want_read, .want_write => {},
            }
            break :n self.readHost(buf, &limit) catch |err| return switch (err) {
                error.TimedOut => .not_in_time,
                error.Closed, error.Cut => error.Cut,
            };
        };
        return if (try self.tookOfReply(kind, rest, n)) .more else .ended;
    }

    /// Reads more of a reply into `rest` once nothing is left in it. False at the end of a reply
    /// that lasts until its host closes.
    fn moreOfReply(self: *Exchange, kind: http1.BodyKind, rest: *[]u8) OneError!bool {
        if (rest.len > 0) return true;
        return self.tookOfReply(kind, rest, try self.readReply(self.ubuf[0..read_max]));
    }

    /// `n` bytes of a reply were read into `ubuf`, 0 at the end of what its host sends.
    fn tookOfReply(self: *Exchange, kind: http1.BodyKind, rest: *[]u8, n: usize) OneError!bool {
        if (n == 0) {
            if (!kind.isUntilClose()) return self.cut("host-closed-before-the-end");
            // As much as Ravine knows: the program is told the same.
            self.cut_short = self.conn.upstream.cut_short;
            self.host_ended = true;
            return false;
        }
        rest.* = self.ubuf[0..n];
        return true;
    }

    const Told = struct {
        reader: *model.MaybeReader,
        any: bool = false,
        pub fn plain(t: *Told, bytes: []const u8) void {
            t.any = true;
            t.reader.plain(bytes);
        }
    };

    /// Forwards a reply's body as it comes, and gives what it decodes to to `reader`, for as long
    /// as it can be decoded.
    fn relayUnsearched(self: *Exchange, kind: http1.BodyKind, coding: decode.Coding, rest: *[]u8, reader: *model.MaybeReader) OneError!void {
        var body = http1.Body.init(kind);
        var decoder: ?decode.Decoder = null;
        defer if (decoder) |*d| d.deinit();
        var read = reader.reader != null and kind.hasBody();
        // Whether some of it was given to the reader, which then says itself what is missing.
        var told: Told = .{ .reader = reader };
        if (read and !coding.isIdentity()) {
            decoder = decode.Decoder.init(coding, reply_decode_max) catch null;
            read = decoder != null;
            if (!read) reader.not_given += 1;
        }
        while (!body.done()) {
            if (!try self.moreOfReply(kind, rest)) break;
            // Everything of this piece that belongs to the reply goes on in one write.
            var used: usize = 0;
            while (used < rest.len and !body.done()) {
                const seg = body.next(rest.*[used..]) catch |err| {
                    try self.sendProgram(rest.*[0..used]);
                    return self.cut(http1.refusalName(err));
                };
                const bytes = rest.*[used..][0..seg.len];
                if (read and seg.kind.isContent()) {
                    if (decoder) |*d| {
                        d.feed(bytes, self.dscratch, &told) catch {
                            read = false;
                            if (!told.any) reader.not_given += 1;
                        };
                    } else reader.plain(bytes);
                }
                used += seg.len;
            }
            try self.sendProgram(rest.*[0..used]);
            rest.* = rest.*[used..];
        }
        if (read) if (decoder) |*d| {
            d.finish(self.dscratch, &told) catch {
                if (!told.any) reader.not_given += 1;
            };
        };
    }

    fn isEventStream(content_type: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(content_type, "text/event-stream");
    }

    /// Forwards the body of a reply in no coding, every value of a secret in it replaced.
    /// `events`: it is a stream of events, the end of each of which waits for the next one no longer
    /// than `redact.end_wait_ms`.
    fn relayIdentity(self: *Exchange, kind: http1.BodyKind, events: bool, rest: *[]u8, reader: *model.MaybeReader) OneError!void {
        const r = if (self.redactor) |*red| red else return self.cut("not-searched");
        r.reset();
        var body = http1.Body.init(kind);
        // With no chunks, what goes on is content alone: the reader gets it as it goes. Else the
        // content is searched for it apart.
        const chunked = kind.isChunked();
        const as_sent = if (chunked) null else reader;
        var red_body: RedactedBody = .of(if (chunked) self.readerRedactor() else null, reader);
        while (!body.done()) {
            switch (try self.moreOfReplyBy(kind, rest, r.due())) {
                .more => {},
                .ended => break,
                .not_in_time => r.letGo(net.monotonicMs()),
            }
            const now = net.monotonicMs();
            // What this piece lets go goes on in one write, unless the search has no room left.
            while (rest.len > 0 and !body.done()) {
                const seg = body.next(rest.*) catch |err| return self.cut(http1.refusalName(err));
                const bytes = rest.*[0..seg.len];
                if (r.buf.len - r.len < bytes.len or r.n_ext + 2 >= r.extents.len) try self.sendReady(r, as_sent);
                switch (seg.kind) {
                    .content, .trailer => {
                        (if (events) r.events(bytes, now) else r.content(bytes)) catch return self.cut("held-too-much");
                        if (chunked and seg.kind.isContent()) red_body.plain(bytes);
                    },
                    .framing => r.framing(bytes) catch return self.cut("held-too-much"),
                    .end => {},
                }
                rest.* = rest.*[seg.len..];
            }
            // At its end all of it goes, in one write.
            if (!body.done()) try self.sendReady(r, as_sent);
        }
        r.finish();
        red_body.finish();
        try self.sendReady(r, as_sent);
        self.noteRemovals(&r.removals, "body");
    }

    /// Sends the program what `r` may let go, and gives it to `reader` when there is one.
    fn sendReady(self: *Exchange, r: *redact.Redactor, reader: ?*model.MaybeReader) OneError!void {
        const ready = r.ready();
        if (ready.len == 0) return;
        if (reader) |rd| rd.plain(ready);
        try self.sendProgram(ready);
        r.consume(ready.len);
    }

    /// Forwards the body of a compressed reply that streams: its bytes go on as they came, behind
    /// a decoded copy that is searched, `redact.end_wait_ms` late at most. A value found cuts it.
    fn relayCompressed(self: *Exchange, hs: *const HostSet, kind: http1.BodyKind, coding: decode.Coding, rest: *[]u8, reader: *model.MaybeReader) OneError!void {
        var relay = guard.Relay.init(self.gpa, &hs.set, coding, reply_decode_max, held_max) catch return self.cut("out-of-memory");
        defer relay.deinit(self.gpa);
        var share: Share = .{ .room = &self.conn.shared.kept };
        defer share.drop();
        var red_body: RedactedBody = .of(self.readerRedactor(), reader);
        // The trailer, and the framing after it: no coding applies to it. Held, and searched
        // whole as a head is, before it goes.
        var tail: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, tail.items);
            tail.deinit(self.gpa);
        }
        var body = http1.Body.init(kind);
        var ended = false;
        while (!ended) {
            if (!body.done()) switch (try self.moreOfReplyBy(kind, rest, relay.g.due())) {
                .more => {},
                .ended => ended = true,
                .not_in_time => {},
            };
            const now = net.monotonicMs();
            // One piece as it came from the host, framing and content.
            while (rest.len > 0 and !body.done()) {
                const seg = body.next(rest.*) catch |err| return self.cut(http1.refusalName(err));
                const is_trailer = switch (seg.kind) {
                    .trailer => true,
                    .framing, .content, .end => false,
                };
                if (is_trailer or tail.items.len > 0) {
                    tail.appendSlice(self.gpa, rest.*[0..seg.len]) catch return self.cut("out-of-memory");
                } else {
                    relay.take(self.gpa, rest.*[0..seg.len], seg.kind.isContent(), now, &red_body) catch return self.cut("out-of-memory");
                }
                rest.* = rest.*[seg.len..];
            }
            // After what came was read: what waits is searched with it first.
            relay.g.letGo(now);
            ended = ended or body.done();
            if (ended and relay.content_total == 0) {
                // A body of no bytes at all: no coding begins in it, and there is nothing to
                // search.
                try self.sendProgram(relay.heldBytes());
                break;
            }
            try self.applyGuardDecision(&relay, ended);
            if (!share.set(relay.heldBytes().len)) return self.cut("held-too-much");
        }
        red_body.finish();
        if (tail.items.len > 0) {
            var tail_removals: redact.Removals = .{};
            escaped.redactAll(self.gpa, &hs.set, tail.items, &tail_removals, .{ .lines = false }) catch return self.cut("out-of-memory");
            self.noteRemovals(&tail_removals, "trailer");
            try self.sendProgram(tail.items);
        }
    }

    fn applyGuardDecision(self: *Exchange, r: *guard.Relay, ended: bool) OneError!void {
        switch (r.decide(ended)) {
            .send => |n| {
                if (n > 0) {
                    try self.sendProgram(r.heldBytes()[0..n]);
                    r.sent(n);
                }
            },
            .held_too_much => return self.cut("held-too-much"),
            .cut => |why| {
                return switch (why) {
                    .value_found => self.cutFound(&r.g.detectors),
                    .not_decodable => self.cut("not-what-its-coding-says"),
                    .too_large => self.cut("unpacks-past-the-limit"),
                    .none => self.cut("cut-for-no-reason"),
                };
            },
        }
    }

    /// Searches what a reply held whole decodes to, and gives it to its reading map, every value
    /// in it replaced.
    const HeldSearch = struct {
        detectors: *guard.SecretDetectors,
        body: *RedactedBody,
        pub fn plain(t: *HeldSearch, bytes: []const u8) void {
            t.detectors.feedPlain(bytes);
            t.body.plain(bytes);
        }
    };

    /// Keeps what a reply decodes to, every value in it replaced, in `list`, which has room for it.
    const Rewritten = struct {
        r: *redact.Redactor,
        list: *std.ArrayList(u8),
        failed: bool = false,

        pub fn plain(t: *Rewritten, bytes: []const u8) void {
            if (t.failed) return;
            t.r.content(bytes) catch {
                t.failed = true;
                return;
            };
            t.take();
        }

        fn take(t: *Rewritten) void {
            const ready = t.r.ready();
            if (ready.len > t.list.capacity - t.list.items.len) {
                t.failed = true;
                return;
            }
            t.list.appendSliceAssumeCapacity(ready);
            t.r.consume(ready.len);
        }
    };

    fn cutFound(self: *Exchange, d: *const guard.SecretDetectors) OneError {
        self.noteRemovals(&d.plain.det.found, "body");
        self.noteRemovals(&d.raw.det.found, "body-as-sent");
        return self.cut("value-in-a-compressed-reply");
    }

    /// Holds a compressed reply of a known, small length whole. With no value in it, it goes on
    /// as it came. With one, the value is replaced in the decoded body, which is written again
    /// in the same coding, uncompressed, with its new length: the one change this boundary makes
    /// to a reply's framing, and it is recorded.
    fn relayHeldWhole(self: *Exchange, share: *Share, hs: *const HostSet, response: *const http1.Response, head: []u8, length: u64, coding: decode.Coding, rest: *[]u8, reader: *model.MaybeReader) OneError!void {
        const gpa = self.gpa;
        const wire = gpa.alloc(u8, @intCast(length)) catch return self.cut("out-of-memory");
        defer {
            // The host's bytes as they came: they may hold a value it sent back.
            std.crypto.secureZero(u8, wire);
            gpa.free(wire);
        }
        var have = @min(rest.len, wire.len);
        @memcpy(wire[0..have], rest.*[0..have]);
        rest.* = rest.*[have..];
        // Read where it is kept: `head` still lies in `ubuf`, and goes on only once the body was
        // searched.
        while (have < wire.len) {
            const n = try self.readReply(wire[have..]);
            if (n == 0) return self.cut("host-closed-before-the-end");
            have += n;
        }
        // Searched as it is decoded, 64 KiB at a time: a few kilobytes decode to gigabytes. The
        // bytes as they came are searched too: what the decoder steps over reaches the program.
        var detectors = guard.SecretDetectors.init(gpa, &hs.set) catch return self.cut("out-of-memory");
        defer detectors.deinit(gpa);
        var red_body: RedactedBody = .of(self.readerRedactor(), reader);
        var search: HeldSearch = .{ .detectors = &detectors, .body = &red_body };
        var dec = decode.Decoder.init(coding, reply_decode_max) catch return self.cut("out-of-memory");
        defer dec.deinit();
        dec.feed(wire, self.dscratch, &search) catch |err| return self.cut(switch (err) {
            error.TooLarge => "unpacks-past-the-limit",
            error.BadCoding, error.OutOfMemory => "not-what-its-coding-says",
        });
        dec.finish(self.dscratch, &search) catch |err| return self.cut(switch (err) {
            error.TooLarge => "unpacks-past-the-limit",
            error.BadCoding, error.OutOfMemory => "not-what-its-coding-says",
        });
        if (!dec.atEnd()) return self.cut("not-what-its-coding-says");
        detectors.feedRaw(wire);
        detectors.finish();
        red_body.finish();
        if (!detectors.found()) {
            try self.sendProgram(head);
            try self.sendProgram(wire);
            return;
        }

        // Decoded again, every value replaced. One too large to keep, twice as it is written
        // again, is cut as a reply that streams is.
        const decoded: usize = if (dec.decoded <= held_decode_max) @intCast(dec.decoded) else return self.cutFound(&detectors);
        if (!share.add(2 * decoded)) return self.cutFound(&detectors);
        var plain_list: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, plain_list.items);
            plain_list.deinit(gpa);
        }
        plain_list.ensureTotalCapacityPrecise(gpa, decoded) catch return self.cut("out-of-memory");
        const red = if (self.redactor) |*x| x else return self.cut("not-searched");
        red.reset();
        var rewritten: Rewritten = .{ .r = red, .list = &plain_list };
        var again_dec = decode.Decoder.init(coding, held_decode_max) catch return self.cut("out-of-memory");
        defer again_dec.deinit();
        again_dec.feed(wire, self.dscratch, &rewritten) catch return self.cut("not-what-its-coding-says");
        again_dec.finish(self.dscratch, &rewritten) catch return self.cut("not-what-its-coding-says");
        red.finish();
        rewritten.take();
        if (rewritten.failed or plain_list.items.len != decoded) return self.cut("held-too-much");
        self.noteRemovals(&red.removals, "body");
        self.noteRemovals(&detectors.raw.det.found, "body-as-sent");
        const again = stored.encode(gpa, coding, plain_list.items) catch return self.cut("out-of-memory");
        defer gpa.free(again);
        // The head, with the new length in place of the old.
        const cl = for (response.headers()) |h| {
            if (http1.eqlIgnoreCase(h.name.of(head), "content-length")) break h.value;
        } else return self.cut("value-in-the-framing");
        var len_buf: [24]u8 = undefined;
        const len_text = std.fmt.bufPrint(&len_buf, "{d}", .{again.len}) catch return self.cut("value-in-the-framing");
        self.note("\"reply-rewritten\",\"why\":\"value-in-a-compressed-reply\",\"length_was\":{d},\"length_is\":{d}", .{ length, again.len });
        try self.sendProgram(head[0..cl.start]);
        try self.sendProgram(len_text);
        try self.sendProgram(head[cl.end..]);
        try self.sendProgram(again);
    }

    fn cutFrames(self: *Exchange, f: *HostFrames, err: HostFrames.FeedError) OneError {
        if (f.r) |r| self.noteRemovals(&r.removals, "websocket");
        if (f.raw) |d| self.noteRemovals(&d.det.found, "websocket-as-sent");
        self.noteRemovals(&f.control_removals, "websocket-control");
        return self.cut(switch (err) {
            error.MaskedByHost => "websocket-frame-masked-by-host",
            error.CompressedNotRead => "websocket-message-compressed",
            error.BadFrame, error.BadControlFrame, error.BadSequence => "websocket-frame-malformed",
            error.HeldTooMuch => "held-too-much",
            error.ValueInCompressedFrame => "value-in-a-compressed-websocket",
            error.TooLarge => "unpacks-past-the-limit",
            error.BadCoding => "not-what-its-coding-says",
            error.OutOfMemory => "out-of-memory",
        });
    }

    /// Ends the reader of one direction's messages, and says how many it could not read.
    fn finishMessages(body: *model.MaybeReader) u64 {
        return if (body.reader) |reader| reader.finishReply().unread else 0;
    }

    /// After `101 Switching Protocols`: the connection is a WebSocket. Every read host's frames
    /// are validated frame by frame, `permessage-deflate` is decoded in place, and when secrets
    /// are attached every payload is searched before forwarding (`ending-the-encrypted-connection-v2`).
    fn relayUpgraded(self: *Exchange, route: ?model.Route, head_len: usize, ws_ext: ws.Extensions) OneError!void {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        var up_tap: ?Tap = null;
        var down_tap: ?Tap = null;
        defer if (up_tap) |*t| t.deinit();
        defer if (down_tap) |*t| t.deinit();
        defer self.reply_body.release();
        defer self.request_body.release();
        if (route) |r| {
            if (shared.decoders) |d| {
                // The upgrade's own request opened a reader of its body: it is freed before the
                // messages' readers take its place.
                self.request_body.release();
                self.reply_body.release();
                self.sink.turns = true;
                self.request_body.reader = d.open(r, .request, .messages, self.sink.sink());
                self.reply_body.reader = d.open(r, .reply, .messages, self.sink.sink());
            }
            up_tap = .{ .body = &self.request_body, .deflate = ws_ext.permessage_deflate, .no_context_takeover = ws_ext.client_no_context_takeover, .reader_counts = true, .scratch = self.dscratch };
            down_tap = .{ .body = &self.reply_body, .deflate = ws_ext.permessage_deflate, .no_context_takeover = ws_ext.server_no_context_takeover, .reader_counts = true, .scratch = self.dscratch };
        }
        // Every read host inspects host frames (validating framing/RSV bits/unmasked server frames
        // and decoding `permessage-deflate` in place); when a secret is attached, payloads are also
        // searched and redacted/cut before reaching the computer.
        var r_ptr: ?*redact.Redactor = null;
        var set_ptr: ?*const match.Set = null;
        if (self.redactor) |*r| {
            if (self.host_set) |hs| {
                r.reset();
                r_ptr = r;
                set_ptr = &hs.set;
            }
        }
        var frames: HostFrames = .{
            .r = r_ptr,
            .set = set_ptr,
            .gpa = self.gpa,
            .split = .{ .allow_deflate = ws_ext.permessage_deflate },
            .server_no_context_takeover = ws_ext.server_no_context_takeover,
            .share = .{ .room = &shared.kept },
        };
        defer frames.deinit();
        // What already came after the two heads goes first.
        if (self.ulen > head_len) {
            frames.feed(self.ubuf[head_len..self.ulen], net.monotonicMs()) catch |err| return self.cutFrames(&frames, err);
        }
        self.ulen = 0;
        if (up_tap) |*t| t.bytes(self.cbuf[0..self.clen]);
        var t: Tunnel = .{
            .up = .{ .from = client, .to = upstream, .buf = self.cbuf, .end = self.clen, .tap = if (up_tap) |*x| x else null },
            .down = .{ .from = upstream, .to = client, .buf = self.ubuf, .tap = if (down_tap) |*x| x else null, .frames = &frames },
            .half_close = false,
            .idle_ms = shared.timeouts.tunnel_idle_ms,
            .ended_idle_ms = shared.timeouts.idle_ms,
        };
        self.clen = 0;
        if (t.run()) |err| return self.cutFrames(&frames, err);
        self.cut_short = t.wasCut();
        if (frames.r) |r| self.noteRemovals(&r.removals, "websocket");
        self.noteRemovals(&frames.control_removals, "websocket-control");
        if (up_tap) |up| if (down_tap) |down| {
            // A message a reader could not read was sent on all the same: each side counts its own.
            const sent = finishMessages(&self.request_body);
            const received = finishMessages(&self.reply_body);
            self.note("\"websocket\",\"sent_not_read\":{d},\"received_not_read\":{d}", .{ up.unread + sent, down.unread + received });
        };
    }
};

// Tests: connections driven end to end over socket pairs, the encryption left out.

const testing = std.testing;

/// The program's or the host's end of a test connection.
pub const Peer = struct {
    fd: c.fd_t,

    /// Reads what is there, waiting at most 5 s. 0 at the end.
    pub fn readSome(p: Peer, buf: []u8) !usize {
        var pfd = [1]c.pollfd{.{ .fd = p.fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&pfd, 1, 5000) <= 0) return error.TimedOut;
        const n = c.read(p.fd, buf.ptr, buf.len);
        // A reset ends the stream as a close does.
        if (n <= 0) return 0;
        return @intCast(n);
    }

    pub fn write(p: Peer, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c.write(p.fd, bytes[done..].ptr, bytes.len - done);
            if (n <= 0) return error.WriteFailed;
            done += @intCast(n);
        }
    }

    /// One HTTP message, its body framed by `Content-Length`. What came before the end when the
    /// stream ends first: empty when nothing did.
    pub fn message(p: Peer, buf: []u8) ![]u8 {
        var have: usize = 0;
        while (true) {
            if (std.mem.find(u8, buf[0..have], "\r\n\r\n")) |e| {
                if (have >= e + 4 + try contentLength(buf[0 .. e + 4])) return buf[0..have];
            }
            const n = try p.readSome(buf[have..]);
            if (n == 0) return buf[0..have];
            have += n;
        }
    }

    pub fn ended(p: Peer) !bool {
        var b: [64]u8 = undefined;
        return try p.readSome(&b) == 0;
    }
};

fn contentLength(head: []const u8) !usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const prefix = "content-length:";
        if (line.len > prefix.len and std.ascii.startsWithIgnoreCase(line, prefix)) {
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " "), 10);
        }
    }
    return 0;
}

/// Decoders that read a request as JSON text: a tool whose type starts `web_search` runs at the
/// provider. A credential `Bearer acct-<id>.<anything>` is a sign-in of the account `<id>`,
/// whatever its token, as a renewed subscription token is.
const FakeDecoders = struct {
    const Reader = struct {
        text: std.ArrayList(u8) = .empty,
    };

    fn route(_: *anyopaque, path: []const u8) ?model.Route {
        if (std.mem.startsWith(u8, path, "/v1/messages")) return .{ .format = 1, .name = "messages" };
        return null;
    }
    fn open(_: *anyopaque, _: model.Route, side: model.Side, _: model.Framing, _: model.Sink) ?model.Reader {
        switch (side) {
            .reply => return null,
            .request => {},
        }
        const r = testing.allocator.create(Reader) catch return null;
        r.* = .{};
        return .{ .ptr = r, .vtable = &reader_vtable };
    }
    fn accountOf(_: *anyopaque, _: []const u8, credential: []const u8) ?[]const u8 {
        const prefix = "Bearer acct-";
        if (!std.mem.startsWith(u8, credential, prefix)) return null;
        const rest = credential[prefix.len..];
        return rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len];
    }
    fn plain(ptr: *anyopaque, bytes: []const u8) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        r.text.appendSlice(testing.allocator, bytes) catch return;
    }
    fn endDocument(_: *anyopaque) void {}
    fn finishRequest(ptr: *anyopaque) model.Unreadable!model.RequestRead {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        const trimmed = std.mem.trim(u8, r.text.items, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return error.Unreadable;
        // Each `"type":"web_..."` is a tool the provider runs, and `"type":"unclear"` one whose
        // kind could not be read.
        var read: model.RequestRead = .{ .documents = 1, .lone_halves = 0, .tools_past_boundary = false };
        const marker = "\"type\":\"";
        var at: usize = 0;
        while (std.mem.findPos(u8, r.text.items, at, marker)) |i| {
            const start = i + marker.len;
            const end = std.mem.findScalarPos(u8, r.text.items, start, '"') orelse break;
            at = end;
            const kind = r.text.items[start..end];
            const tool: model.DeclaredTool = if (std.mem.eql(u8, kind, "unclear"))
                .of(.unknown, "")
            else if (std.mem.startsWith(u8, kind, "web_"))
                .of(.provider, kind)
            else
                continue;
            read.tools_past_boundary = true;
            if (read.declared_tools_len == model.tools_max) {
                read.declared_tools_overflow = true;
                continue;
            }
            read.declared_tools[read.declared_tools_len] = tool;
            read.declared_tools_len += 1;
        }
        return read;
    }
    fn finishReply(_: *anyopaque) model.ReplyRead {
        return .{ .documents = 0, .unread = 0, .lone_halves = 0 };
    }
    fn release(ptr: *anyopaque) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        r.text.deinit(testing.allocator);
        testing.allocator.destroy(r);
    }
    const reader_vtable: model.Reader.VTable = .{ .plain = plain, .endDocument = endDocument, .finishRequest = finishRequest, .finishReply = finishReply, .release = release };
    /// No host is a model host by the decoders' word here: these tests name theirs in
    /// `model_hosts`.
    fn isModelHost(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    const vtable: model.Decoders.VTable = .{ .route = route, .open = open, .accountOf = accountOf, .isModelHost = isModelHost };
    var unused: u8 = 0;
    fn decoders() model.Decoders {
        return .{ .ptr = &unused, .vtable = &vtable };
    }
};

/// Two connected sockets: Ravine's end, which never waits, then the other side's. Over TCP when
/// `tcp`, else of the Unix kind.
fn connectedPair(tcp: bool) ![2]net.Fd {
    var pair: [2]net.Fd = undefined;
    if (tcp) {
        const listener = try net.listenTcp(net.Address.loopback(0));
        defer net.close(listener);
        pair[1] = try net.connectLoopback(net.boundPort(listener), 5000, -1);
        errdefer net.close(pair[1]);
        try net.wait(listener, true, 5000);
        pair[0] = net.accept(listener) orelse return error.NoSocket;
        // The other side of a test waits for what it reads and writes.
        const flags = c.fcntl(pair[1], c.F.GETFL);
        const nonblocking: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(pair[1], c.F.SETFL, flags & ~nonblocking);
    } else if (!net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair)) return error.NoSocket;
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        for (pair) |fd| _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    try net.setNonBlocking(pair[0]);
    return pair;
}

/// Closes a TCP connection as a crash or something on its way does: the other side is told of a
/// reset, not of an end.
fn reset(p: *Peer) void {
    const at_once: c.linger = .{ .onoff = 1, .linger = 0 };
    _ = c.setsockopt(p.fd, c.SOL.SOCKET, c.SO.LINGER, &at_once, @sizeOf(c.linger));
    net.close(p.fd);
    p.fd = -1;
}

/// A boundary with no TLS: its connections are handed over already decided, as `run` does.
pub const Harness = struct {
    record: rec.Record,
    log: [2]c.fd_t,
    shared: *Shared,
    text: std.ArrayList(u8) = .empty,
    /// Its test connections are TCP connections, which can be reset.
    tcp: bool = false,

    pub fn create(cfg_text: []const u8, decoders: ?model.Decoders) !*Harness {
        return createWith(try config.parse(testing.allocator, cfg_text), decoders);
    }

    /// Takes `cfg` over, as `Applied.create` does.
    fn createWith(cfg: config.Config, decoders: ?model.Decoders) !*Harness {
        const gpa = testing.allocator;
        const h = gpa.create(Harness) catch |err| {
            var owned = cfg;
            owned.deinit();
            return err;
        };
        errdefer gpa.destroy(h);
        if (!net.pipeCloexec(&h.log)) {
            var owned = cfg;
            owned.deinit();
            return error.NoPipe;
        }
        try net.setNonBlocking(h.log[0]);
        h.record = .{ .fd = h.log[1], .gpa = gpa, .computer = "c1" };
        h.text = .empty;
        const first = try Applied.create(gpa, cfg);
        h.shared = try gpa.create(Shared);
        h.shared.* = .{
            .gpa = gpa,
            .record = &h.record,
            .policies = Policies.init(gpa, &h.record, first),
            .authority = undefined,
            .leaf_key = undefined,
            .server_ctx = undefined,
            .host_side = .{},
            .decoders = decoders,
        };
        try h.shared.startHolds();
        return h;
    }

    pub fn destroy(h: *Harness) void {
        const gpa = testing.allocator;
        h.shared.policies.deinit();
        h.shared.deinitLeaves();
        h.shared.deinitHolds();
        gpa.destroy(h.shared);
        _ = c.close(h.log[0]);
        _ = c.close(h.log[1]);
        h.text.deinit(gpa);
        gpa.destroy(h);
    }

    pub fn apply(h: *Harness, cfg_text: []const u8, timeout_ms: i64) !void {
        try h.shared.policies.apply(try config.parse(testing.allocator, cfg_text), timeout_ms);
    }

    /// Everything recorded so far.
    pub fn lines(h: *Harness) ![]const u8 {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(h.log[0], &buf, buf.len);
            if (n <= 0) break;
            try h.text.appendSlice(testing.allocator, buf[0..@intCast(n)]);
        }
        return h.text.items;
    }
};

/// One connection to `host`, decided by the policy in force and run on its own thread.
pub const TestConn = struct {
    conn: Connection,
    program: Peer,
    host: Peer,
    thread: std.Thread = undefined,

    pub fn open(h: *Harness, host: []const u8) !*TestConn {
        const t = try make(h, host);
        t.thread = try std.Thread.spawn(.{}, run, .{t});
        return t;
    }

    /// The connection decided, and not run yet.
    fn make(h: *Harness, host: []const u8) !*TestConn {
        const gpa = testing.allocator;
        const a = try connectedPair(h.tcp);
        const b = try connectedPair(h.tcp);
        const t = try gpa.create(TestConn);
        t.* = .{
            .conn = .{ .shared = h.shared, .id = h.shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = a[0] }, .upstream = .{ .fd = b[0] }, .asked = null, .named = null, .port = 443 },
            .program = .{ .fd = a[1] },
            .host = .{ .fd = b[1] },
        };
        t.conn.host = std.ascii.lowerString(&t.conn.host_buf, host);
        const decision = t.conn.registry().enter(&t.conn.entry, .{ .host = t.conn.host }, Connection.Take{ .conn = &t.conn });
        try testing.expect(decision.same(.read));
        try testing.expect(t.conn.registry().attach(&t.conn.entry, client_slot, a[0]));
        try testing.expect(t.conn.registry().attach(&t.conn.entry, upstream_slot, b[0]));
        return t;
    }

    fn run(t: *TestConn) void {
        if (t.conn.applied) |applied| t.conn.exchange(applied);
        t.conn.leave();
    }

    pub fn close(t: *TestConn) void {
        _ = c.close(t.program.fd);
        _ = c.close(t.host.fd);
        t.thread.join();
        testing.allocator.destroy(t);
    }

    /// Sends `request`; the host, if it gets anything, answers `200 ok`. Returns what the host
    /// got, empty when nothing, and what the program got back.
    fn once(t: *TestConn, request: []const u8, host_buf: []u8, program_buf: []u8) !struct { host: []u8, program: []u8 } {
        try t.program.write(request);
        const at_host = try t.host.message(host_buf);
        if (at_host.len > 0) try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        return .{ .host = at_host, .program = try t.program.message(program_buf) };
    }
};

/// For the tests of the modules that hand the boundary its configuration and decoders, such as
/// the helper's: one request on one connection to `host`, with no TLS, the host answering
/// `200 ok` to whatever reaches it. Only in test builds.
pub const testing_probe = if (builtin.is_test) struct {
    pub const Got = struct {
        /// What reached the host: empty when nothing did.
        host: []u8,
        /// What the program got back.
        program: []u8,
        /// What the record holds, as much of it as `record_buf` takes.
        record: []u8,
    };

    /// Takes `cfg` over, as `Applied.create` does.
    pub fn once(cfg: config.Config, decoders: ?model.Decoders, host: []const u8, request: []const u8, host_buf: []u8, program_buf: []u8, record_buf: []u8) !Got {
        const h = try Harness.createWith(cfg, decoders);
        defer h.destroy();
        const got = got: {
            const t = try TestConn.open(h, host);
            defer t.close();
            break :got try t.once(request, host_buf, program_buf);
        };
        const lines = try h.lines();
        const n = @min(lines.len, record_buf.len);
        @memcpy(record_buf[0..n], lines[0..n]);
        return .{ .host = got.host, .program = got.program, .record = record_buf[0..n] };
    }
} else struct {};

const secret_k =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["header:x-api-key"]}
;
const secret_k_query_only =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["query:key"]}
;
const secret_k_rotated =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-rotated-0123456","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["header:x-api-key"]}
;
const secret_k_elsewhere =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["other.example.com"],"places":["header:x-api-key"]}
;
const request_k = "GET /a HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\n\r\n";

test "a narrowing cuts every live connection it no longer allows before it is acknowledged" {
    // The host revoked, its reading turned off, the network narrowed, the secret the
    // connection holds detached.
    const nexts = [_][]const u8{
        \\{"computer":"c1","epoch":2,"mode":"limited","roots":"r","secrets":[
        ++ secret_k_elsewhere ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"closed","read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[]}
        ,
        // The place it swaps in taken away; its placeholder rotated.
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k_query_only ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k_rotated ++ "]}",
    };
    for (nexts) |next| {
        const h = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}", null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        // A keep-alive request goes on, its placeholder swapped.
        const got = try t.once(request_k, &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "x-api-key: VAL-k-0123456789abcdef") != null);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));

        // Applied: returns once the connection is cut and gone, and only then.
        try h.apply(next, 2000);
        try testing.expectEqual(@as(u64, 2), h.shared.policies.registry.epoch());
        try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
        // Both sides read the end: nothing more of it goes anywhere.
        try testing.expect(try t.program.ended());
        try testing.expect(try t.host.ended());
        try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
    }
}

test "a request read on a connection a narrowing cut goes nowhere" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try t.once(request_k, &hb, &pb);

    // Its sockets taken from the registry, as when the narrowing lands between two reads: the
    // narrowing cannot shut them, and the next request must be stopped by its own check.
    const reg = &h.shared.policies.registry;
    reg.detach(&t.conn.entry, client_slot);
    reg.detach(&t.conn.entry, upstream_slot);
    const Apply = struct {
        fn f(hh: *Harness, result: *?anyerror) void {
            hh.apply(
                \\{"computer":"c1","epoch":2,"mode":"limited","roots":"r","secrets":[]}
            , 5000) catch |err| {
                result.* = err;
            };
        }
    };
    var result: ?anyerror = null;
    const applier = try std.Thread.spawn(.{}, Apply.f, .{ h, &result });
    while (reg.counts().cut == 0) {
        var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try t.program.write(request_k);
    applier.join();
    try testing.expectEqual(@as(?anyerror, null), result);
    // The host got nothing of the second request, and the connection ended.
    try testing.expectEqual(@as(usize, 0), (try t.host.message(&hb)).len);
    try testing.expect(try t.program.ended());
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"policy-narrowed\"") != null);
}

test "a secret attached after the boundary started is swapped on the connections it decides" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    const before = try TestConn.open(h, "api.example.com");
    defer before.close();
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", 2000);
    // A connection that holds no value of the new secret's is not searched for it: it is cut.
    try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
    try testing.expect(try before.program.ended());
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    // A connection opened after is decided by the new policy, and swaps it.
    const after = try TestConn.open(h, "api.example.com");
    defer after.close();
    const new = try after.once(request_k, &hb, &pb);
    try testing.expect(std.mem.find(u8, new.host, "x-api-key: VAL-k-0123456789abcdef") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
}

test "a connection opened before a secret was attached to its host is not sent the value" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    const before = try TestConn.open(h, "api.example.com");
    defer before.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try before.once(request_k, &hb, &pb);
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", 2000);
    // The host learns the value on a connection opened since, and shows it on both.
    const after = try TestConn.open(h, "api.example.com");
    defer after.close();
    const shows = "HTTP/1.1 200 OK\r\nContent-Length: 22\r\n\r\nVAL-k-0123456789abcdef";
    try after.program.write(request_k);
    try testing.expect(std.mem.find(u8, try after.host.message(&hb), "x-api-key: VAL-k-0123456789abcdef") != null);
    try after.host.write(shows);
    try testing.expect(std.mem.find(u8, try after.program.message(&pb), "VAL-k") == null);
    // The older one was cut, or is searched too.
    before.program.write(request_k) catch return;
    if ((try before.host.message(&hb)).len == 0) return;
    try before.host.write(shows);
    try testing.expect(std.mem.find(u8, try before.program.message(&pb), "VAL-k") == null);
}

/// Two read hosts, of which `api.example.com` gets a secret when one is attached.
const two_hosts = "\"mode\":\"limited\",\"allow\":[\"api.example.com\",\"other.example.com\"],\"read\":[\"api.example.com\",\"other.example.com\"],\"roots\":\"r\"";

test "a value detached is wiped from every older policy a connection holds" {
    const h = try Harness.create("{\"computer\":\"c1\",\"epoch\":1," ++ two_hosts ++ ",\"secrets\":[" ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "other.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try t.once("GET /a HTTP/1.1\r\nHost: other.example.com\r\n\r\n", &hb, &pb);
    const first = h.shared.policies.current;
    // A change that has nothing to do with the secret, then the secret detached.
    try h.apply("{\"computer\":\"c1\",\"epoch\":2," ++ two_hosts ++ ",\"rules\":[{\"id\":\"r\",\"action\":\"deny\",\"host\":\"third.example.com\"}],\"secrets\":[" ++ secret_k ++ "]}", 2000);
    try h.apply("{\"computer\":\"c1\",\"epoch\":3," ++ two_hosts ++ ",\"secrets\":[]}", 2000);
    // The connection is still there, so what it holds is.
    try testing.expectEqual(@as(usize, 1), h.shared.policies.registry.counts().live);
    try testing.expect(t.conn.applied.? == first);
    try testing.expect(std.mem.allEqual(u8, first.cfg.secrets[0].value, 0));
}

test "a value a late detach could not wipe is wiped by the detach tried again" {
    const h = try Harness.create("{\"computer\":\"c1\",\"epoch\":1," ++ two_hosts ++ ",\"secrets\":[" ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "other.example.com");
    defer t.close();
    const first = h.shared.policies.current;
    // A connection the detach cuts, whose sockets it cannot end: it stays past the limit.
    const s = try TestConn.open(h, "api.example.com");
    h.shared.policies.registry.detach(&s.conn.entry, client_slot);
    h.shared.policies.registry.detach(&s.conn.entry, upstream_slot);
    const timed_out = h.apply("{\"computer\":\"c1\",\"epoch\":2," ++ two_hosts ++ ",\"secrets\":[]}", 50);
    s.close();
    try testing.expectError(error.TimedOut, timed_out);
    try h.apply("{\"computer\":\"c1\",\"epoch\":3," ++ two_hosts ++ ",\"secrets\":[]}", 2000);
    try testing.expectEqual(@as(usize, 1), h.shared.policies.registry.counts().live);
    try testing.expect(t.conn.applied.? == first);
    try testing.expect(std.mem.allEqual(u8, first.cfg.secrets[0].value, 0));
}

test "Policies.sweep wipes detached secret in lingering policy when cutting is zero while unrelated connection holds it" {
    const secret_other =
        \\{"name":"other","computer":"c1","placeholder":"PH-other-0123456789ab","value":"VAL-other-keep-0123456789","hosts":["other.example.com"],"places":["header:x-api-key"]}
    ;
    const h = try Harness.create("{\"computer\":\"c1\",\"epoch\":1," ++ two_hosts ++ ",\"secrets\":[" ++ secret_k ++ "," ++ secret_other ++ "]}", null);
    defer h.destroy();
    // Unrelated connection on other.example.com holds secret_other and keeps first.refs > 1.
    const t = try TestConn.open(h, "other.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const initial = try t.once("GET /a HTTP/1.1\r\nHost: other.example.com\r\nx-api-key: PH-other-0123456789ab\r\n\r\n", &hb, &pb);
    try testing.expect(std.mem.find(u8, initial.host, "VAL-other-keep-0123456789") != null);

    const first = h.shared.policies.current;
    // Cut connection on api.example.com holds secret_k; detach its sockets so apply times out.
    const s = try TestConn.open(h, "api.example.com");
    var s_closed = false;
    defer if (!s_closed) s.close();
    h.shared.policies.registry.detach(&s.conn.entry, client_slot);
    h.shared.policies.registry.detach(&s.conn.entry, upstream_slot);
    const timed_out = h.apply("{\"computer\":\"c1\",\"epoch\":2," ++ two_hosts ++ ",\"secrets\":[" ++ secret_other ++ "]}", 50);
    try testing.expectError(error.TimedOut, timed_out);

    // While cut connection s has not left (cutting > 0), sweep must NOT wipe secret_k yet.
    try testing.expectEqual(@as(usize, 1), h.shared.policies.registry.counts().cut);
    try h.shared.policies.sweep();
    try testing.expect(!std.mem.allEqual(u8, first.cfg.secrets[0].value, 0));

    // Cut connection leaves (cutting == 0), while unrelated connection t still holds first (refs > 1).
    s.close();
    s_closed = true;
    try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().cut);
    try testing.expectEqual(@as(usize, 1), h.shared.policies.registry.counts().live);
    try testing.expect(first.refs.load(.acquire) > 1);
    try testing.expect(t.conn.applied.? == first);

    // Sweep alone (without another apply) must wipe detached secret_k while preserving secret_other.
    try h.shared.policies.sweep();
    try testing.expectEqual(@as(usize, 0), h.shared.policies.lingering.items.len);
    try testing.expect(std.mem.allEqual(u8, first.cfg.secrets[0].value, 0));
    try testing.expect(first.setFor("api.example.com") == null);
    try testing.expectEqualStrings("VAL-other-keep-0123456789", first.cfg.secrets[1].value);
    try testing.expect(first.setFor("other.example.com") != null);

    // Unrelated connection t must continue swapping secret_other cleanly.
    const after = try t.once("GET /b HTTP/1.1\r\nHost: other.example.com\r\nx-api-key: PH-other-0123456789ab\r\n\r\n", &hb, &pb);
    try testing.expect(std.mem.find(u8, after.host, "VAL-other-keep-0123456789") != null);
}

/// A computer's policy with `value` attached to `host`, as the helper writes it: a placeholder that
/// shares nothing with the value but by chance, and no known prefix.
fn attachedAs(gpa: std.mem.Allocator, host: []const u8, value: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"open\",\"read\":[\"{s}\"],\"roots\":\"r\",\"secrets\":[{{\"name\":\"k\",\"computer\":\"c1\",\"placeholder\":\"ravine-secret-0000000000000001\",\"value\":\"{s}\",\"hosts\":[\"{s}\"],\"places\":[\"authorization:Bearer\",\"header:x-api-key\",\"query:key\"]}}]}}", .{ host, value, host });
}

/// Searches `text` for `value`, attached to a host as the helper attaches it, and replaces what it
/// finds. Returns how many removals.
fn searchedFor(gpa: std.mem.Allocator, value: []const u8, text: []u8) !u64 {
    const cfg = try attachedAs(gpa, "api.example.com", value);
    defer gpa.free(cfg);
    const applied = try Applied.create(gpa, try config.parse(gpa, cfg));
    defer applied.release();
    var removals: redact.Removals = .{};
    const attached = applied.setFor("api.example.com") orelse return error.TestUnexpectedResult;
    try escaped.redactAll(gpa, &attached.set, text, &removals, .{});
    return removals.count();
}

test "a short value that begins as its placeholder does is attached, and searched for" {
    for ([_][]const u8{ "r3dst0rm", "rabbitmq", "raspberry", "ravioli-42", "ravine-pass" }) |value| {
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "it is {s}, he said", .{value});
        errdefer std.debug.print("{s}\n", .{value});
        try testing.expectEqual(@as(u64, 1), try searchedFor(testing.allocator, value, text));
        try testing.expect(std.mem.find(u8, text, value) == null);
    }
}

/// Characters a key is made of, past what is public of it.
const key_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

test "a host that gives back what it is sent never tells a guess at a key next to what everyone knows of it" {
    const gpa = testing.allocator;
    const mark = "T3Blbk" ++ "FJ";
    // Each kind of key, a `?` for each character only its owner knows.
    const q20 = "????????????????????";
    const q43 = q20 ++ q20 ++ "???";
    const shapes = [_][]const u8{
        "sk-ant-" ++ "api03-" ++ q43 ++ q43,
        "sk-proj-" ++ q43 ++ mark ++ q43,
        "sk-" ++ q20 ++ mark ++ q20,
        "sk-or-v1-" ++ q43 ++ q20,
        "sk_live_" ++ "51BTUDGJAJfZb9HEB" ++ q43 ++ q20,
        "github_pat_" ++ "11ABCDEFG0123456789abc_" ++ q43,
        "ghp_" ++ q20 ++ "????????????????",
        "glpat-" ++ q20,
        "AIzaSy" ++ q20 ++ "?????????????",
        "xoxb-" ++ "012345678901-0123456789012-" ++ q20 ++ "????",
        "pypi-AgEIcHlwaS5vcmcCJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMAACKlszLCJ1c2VyIl0AAAYg" ++ q20 ++ q20 ++ "??",
        "7123456789:AA" ++ q20 ++ "?????????????",
        "MTA5NjU0MzIxMDk4NzY1NDMyMQ.GaBcDe." ++ q20 ++ "??????????????????",
        "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJvbGUiOiJzZXJ2aWNlX3JvbGUifQ." ++ q43,
    };
    var prng = std.Random.DefaultPrng.init(21);
    for (shapes) |shape| {
        errdefer std.debug.print("{s}\n", .{shape});
        const value = try gpa.dupe(u8, shape);
        defer gpa.free(value);
        for (value) |*b| if (b.* == '?') {
            b.* = key_chars[prng.random().uintLessThan(usize, key_chars.len)];
        };
        const cfg = try attachedAs(gpa, "api.example.com", value);
        defer gpa.free(cfg);
        const applied = try Applied.create(gpa, try config.parse(gpa, cfg));
        defer applied.release();
        const set = &applied.setFor("api.example.com").?.set;
        // Every piece of it with three characters to guess, as it is and in base64 at each of the
        // places it can start in a group of three: 250,000 guesses, and no more, would tell them.
        for (0..value.len) |from| {
            var to = from;
            var guessed: usize = 0;
            while (to < value.len and (guessed < 3 or shape[to] != '?')) : (to += 1) guessed += @intFromBool(shape[to] == '?');
            var removals: redact.Removals = .{};
            var piece_buf: [256]u8 = undefined;
            const piece = piece_buf[0 .. to - from];
            @memcpy(piece, value[from..to]);
            try escaped.redactAll(gpa, set, piece, &removals, .{});
            for ([_][]const u8{ "", "x", "xy" }) |before| {
                var plain_buf: [256]u8 = undefined;
                var enc_buf: [400]u8 = undefined;
                const plain = try std.fmt.bufPrint(&plain_buf, "{s}{s}", .{ before, value[from..to] });
                const enc = std.base64.standard.Encoder.encode(&enc_buf, plain);
                try escaped.redactAll(gpa, set, enc_buf[0..enc.len], &removals, .{});
            }
            errdefer std.debug.print("told by {s}\n", .{shape[from..to]});
            try testing.expectEqual(@as(u64, 0), removals.count());
        }
        // The whole of it, sent back, loses every character only its owner knows, and no other.
        const whole = try gpa.dupe(u8, value);
        defer gpa.free(whole);
        var removals: redact.Removals = .{};
        try escaped.redactAll(gpa, set, whole, &removals, .{});
        for (whole, value, shape) |got, was, kind| try testing.expectEqual(if (kind == '?') '*' else was, got);
    }
}

test "a program never reads a key out of a host that gives back what it is sent" {
    const gpa = testing.allocator;
    const prefix = "sk-ant-" ++ "api03-";
    var value: [48]u8 = undefined;
    @memcpy(value[0..prefix.len], prefix);
    var prng = std.Random.DefaultPrng.init(7);
    for (value[prefix.len..]) |*b| b.* = key_chars[prng.random().uintLessThan(usize, key_chars.len)];
    const text = try attachedAs(gpa, "api.anthropic.com", &value);
    defer gpa.free(text);
    const h = try Harness.create(text, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    var hb: [8192]u8 = undefined;
    var pb: [8192]u8 = undefined;
    // What it knows of the key, one character more with each request: it sends the last 11 with
    // each character that may follow, and looks which came back masked.
    var known: [value.len]u8 = @splat('?');
    @memcpy(known[0..prefix.len], prefix);
    var k: usize = prefix.len;
    next: while (k < value.len) : (k += 1) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        for (key_chars) |ch| try body.print(gpa, "{s}{c}\n", .{ known[k - 11 .. k], ch });
        const request = try std.fmt.allocPrint(gpa, "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: ravine-secret-0000000000000001\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.items.len, body.items });
        defer gpa.free(request);
        try t.program.write(request);
        const at_host = try t.host.message(&hb);
        const said = at_host[std.mem.find(u8, at_host, "\r\n\r\n").? + 4 ..];
        const reply = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ said.len, said });
        defer gpa.free(reply);
        try t.host.write(reply);
        const back = try t.program.message(&pb);
        // The pipe the record is read from is emptied: the relay waits on a full one.
        _ = try h.lines();
        var lines = std.mem.splitScalar(u8, back[std.mem.find(u8, back, "\r\n\r\n").? + 4 ..], '\n');
        var i: usize = 0;
        while (lines.next()) |line| : (i += 1) {
            if (!std.mem.eql(u8, line, "************")) continue;
            known[k] = key_chars[i];
            continue :next;
        }
        break;
    }
    try testing.expectEqual(prefix.len, k);
}

test "a value with two dots that is no signed token is searched for whole" {
    const gpa = testing.allocator;
    // The parts only its owner knows are the whole of each.
    const values = [_][]const u8{
        // An access token of Zoho.
        "1000." ++ "8cb99d3f5e7a1b2c4d6e8f9012349be9." ++ "0a1b2c3d4e5f60718293a4b5c6d7e8f9",
        // A session of Salesforce.
        "00DB0000000TfcR!AQQAQFhoK8vTMgXrKA8esrJ2bCsqOOIj." ++ "JglX9Cx6O.KqjZmHMLOyVbtU61BU9tm4Yp7Lr2Ws8Dv3",
        // An address with a password in it, and a password.
        "https://ci:Zq7b4Fk0aN2uVxR9@git.example.com/acme-org/deploy-configuration",
        "kJ4+mQ9vXr2LpZ7wTn.B8sYd3FhGc6R.0a1B2c3D4e5F6g7H8i9J0k1L2m3N",
    };
    for (values) |value| {
        const text = try attachedAs(gpa, "api.example.com", value);
        defer gpa.free(text);
        const h = try Harness.create(text, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [8192]u8 = undefined;
        var pb: [8192]u8 = undefined;
        try t.program.write("GET /me HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer ravine-secret-0000000000000001\r\n\r\n");
        const at_host = try t.host.message(&hb);
        try testing.expect(std.mem.find(u8, at_host, value) != null);
        const reply = try std.fmt.allocPrint(gpa, "HTTP/1.1 401 Unauthorized\r\nContent-Length: {d}\r\n\r\nnot known: {s}", .{ value.len + 11, value });
        defer gpa.free(reply);
        try t.host.write(reply);
        const back = try t.program.message(&pb);
        const body = back[std.mem.find(u8, back, "\r\n\r\n").? + 4 ..];
        errdefer std.debug.print("the program reads: {s}\n", .{body});
        try testing.expect(std.mem.allEqual(u8, body["not known: ".len..], '*'));
        // The pipe the record is read from is emptied: the relay waits on a full one.
        _ = try h.lines();
    }
}

test "a reply that says how a key starts, or holds another token of its kind, passes as it came" {
    const header = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJvbGUi";
    const cases = [_]struct { value: []const u8, reply: []const u8 }{
        .{
            .value = "sk-ant-" ++ "api03-0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T",
            .reply = "An API key starts with sk-ant-" ++ "api03-, keep it out of git.",
        },
        .{
            .value = header ++ "OiJzZXJ2aWNlX3JvbGUifQ.0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9TaBc",
            .reply = "{\"access_token\":\"" ++ header ++ "OiJhdXRoZW50aWNhdGVkIn0.Z9y8X7w6V5u4T3s2R1q0P9o8N7m6L5k4J3i2H1g0ZyX\"}",
        },
    };
    for (cases) |case| {
        const text = try testing.allocator.dupe(u8, case.reply);
        defer testing.allocator.free(text);
        try testing.expectEqual(@as(u64, 0), try searchedFor(testing.allocator, case.value, text));
        try testing.expectEqualStrings(case.reply, text);
    }
}

test "a value with a percent sign and two digits in it is found once a host percent-encodes it" {
    const value = "Zq7!b%4Fk0aN2uVx";
    for ([_][]const u8{
        "https://api.example.com/v2/?key=Zq7%21b%254Fk0aN2uVx",
        "https://api.example.com/v2/?key=Zq7!b%254Fk0aN2uVx&more=%2F",
        // Percent-encoded again by a second writer, as any other value is.
        "https://api.example.com/v2/?key=q7Yb%252F3kZ%252BRf0aN2u",
    }, [_][]const u8{ value, value, "q7Yb/3kZ+Rf0aN2u" }) |sent, was| {
        errdefer std.debug.print("{s}\n", .{sent});
        const text = try testing.allocator.dupe(u8, sent);
        defer testing.allocator.free(text);
        try testing.expect(try searchedFor(testing.allocator, was, text) > 0);
    }
}

test "a policy applied while no connection holds the one before frees it once, after wiping what it detached" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    // No connection is open: only the policies hold the one in force.
    try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r"}
    , 2000);
    try h.apply(
        \\{"computer":"c1","epoch":3,"mode":"closed","roots":"r"}
    , 2000);
    try testing.expectEqual(@as(usize, 0), h.shared.policies.lingering.items.len);
    try testing.expectEqual(@as(u64, 3), h.shared.policies.current.cfg.epoch);
}

const model_secret =
    \\{"name":"anthropic","computer":"c1","placeholder":"PH-ant-0123456789abcd","value":"VAL-ant-0123456789abc","hosts":["api.anthropic.com"],"places":["header:x-api-key"]}
;

fn modelPolicy(comptime mode: []const u8) []const u8 {
    return "{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"" ++ mode ++ "\",\"allow\":[\"api.anthropic.com\"],\"read\":[\"api.anthropic.com\"],\"model_hosts\":[\"api.anthropic.com\"],\"roots\":\"r\"," ++
        "\"subscriptions\":[{\"host\":\"api.anthropic.com\",\"account\":\"42\"}],\"secrets\":[" ++ model_secret ++ "]}";
}

fn modelCall(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
}

const call_with_tool = modelCall("{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}],\"messages\":[]}");
const call_plain = modelCall("{\"model\":\"m\",\"tools\":[{\"name\":\"read_file\",\"input_schema\":{}}],\"messages\":[]}");

test "a limited computer's model call that turns on a tool the provider runs is never sent" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_with_tool, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"tool-the-provider-runs\"") != null);
    {
        // A tool the program runs: read, then sent as it came, the value swapped in its head.
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_plain, &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "x-api-key: VAL-ant-0123456789abc") != null);
        try testing.expect(std.mem.endsWith(u8, got.host, "\"read_file\",\"input_schema\":{}}],\"messages\":[]}"));
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-ant") == null);
}

fn ruledPolicy(comptime epoch: []const u8, comptime extra: []const u8) []const u8 {
    return "{\"computer\":\"c1\",\"epoch\":" ++ epoch ++ ",\"mode\":\"limited\",\"allow\":[\"api.example.com\"],\"read\":[\"api.example.com\"],\"roots\":\"r\",\"secrets\":[" ++ secret_k ++ "]" ++ extra ++ "}";
}

const charge_body = "{\"amount\":100}";
const charge = std.fmt.comptimePrint("POST /v1/charges HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\nContent-Length: {d}\r\n\r\n", .{charge_body.len}) ++ charge_body;
const hold_charges = ",\"rules\":[{\"id\":\"charges\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\",\"path_prefix\":\"/v1/charges\",\"reason\":\"money moves\"}]";

/// Applies a policy on its own thread from inside a connection, and returns once it is in force.
pub const ApplyMeanwhile = struct {
    h: *Harness,
    cfg: []const u8,
    version: u64,
    thread: ?std.Thread = null,
    failed: ?anyerror = null,

    pub fn hook(self: *ApplyMeanwhile) TestHook {
        return .{ .ctx = self, .f = fire };
    }
    fn fire(ctx: *anyopaque) void {
        const self: *ApplyMeanwhile = @ptrCast(@alignCast(ctx));
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return;
        const deadline = net.monotonicMs() + 2000;
        var step_ns: isize = 100 * std.time.ns_per_us;
        while (self.h.shared.policies.registry.ruleVersion() != self.version and net.monotonicMs() < deadline) {
            var ts: c.timespec = .{ .sec = 0, .nsec = step_ns };
            _ = c.nanosleep(&ts, null);
            step_ns = @min(step_ns * 2, 2 * std.time.ns_per_ms);
        }
    }
    fn run(self: *ApplyMeanwhile) void {
        self.h.apply(self.cfg, 3000) catch |err| {
            self.failed = err;
        };
    }
    pub fn join(self: *ApplyMeanwhile) !void {
        if (self.thread) |t| t.join();
        if (self.failed) |err| return err;
    }
};

/// Waits until `n` requests are parked in `h`'s held-request table.
fn waitParked(h: *Harness, n: usize) !void {
    const deadline = net.monotonicMs() + 2000;
    var step_ns: isize = 100 * std.time.ns_per_us;
    while (h.shared.holds.counts().parked != n) {
        if (net.monotonicMs() >= deadline) return error.TimedOut;
        var ts: c.timespec = .{ .sec = 0, .nsec = step_ns };
        _ = c.nanosleep(&ts, null);
        step_ns = @min(step_ns * 2, 2 * std.time.ns_per_ms);
    }
}

test "a request a rule denies is refused in plain words naming the rule, and a model call in its provider's format" {
    const h = try Harness.create(ruledPolicy("1",
        \\,"rules":[{"id":"no-deletes","action":"deny","host":"api.example.com","method":"DELETE","reason":"nothing is deleted from here"}]
    ), null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        const got = try t.once("DELETE /a HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\n\r\n", &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
        try testing.expect(std.mem.find(u8, got.program, "no-deletes") != null);
        try testing.expect(std.mem.find(u8, got.program, "nothing is deleted from here") != null);
    }
    {
        // The same host, another method: no rule refuses it.
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        const got = try t.once(request_k, &hb, &pb);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"denied-by-rule\",\"rule\":\"no-deletes\",\"rule_version\":1") != null);

    const m = try Harness.create("{\"computer\":\"c1\",\"epoch\":3,\"mode\":\"limited\",\"allow\":[\"api.anthropic.com\"],\"read\":[\"api.anthropic.com\"],\"model_hosts\":[\"api.anthropic.com\"],\"roots\":\"r\",\"secrets\":[" ++ model_secret ++ "]," ++
        \\"rules":[{"id":"no-models","action":"deny","host":"api.anthropic.com","path_prefix":"/v1/messages"}]}
    , FakeDecoders.decoders());
    defer m.destroy();
    const t = try TestConn.open(m, "api.anthropic.com");
    defer t.close();
    const got = try t.once(call_plain, &hb, &pb);
    try testing.expectEqual(@as(usize, 0), got.host.len);
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
    try testing.expect(std.mem.find(u8, got.program, "Ravine: denied by a rule of this computer (no-models)") != null);
}

/// Requests that ask the host to take another method or path than their request line says: each
/// header a server framework reads so, in any case and spelled with `_`, and the query key
/// `_method` in the spellings a framework reads as it (escaped, PHP's `.` and leading `+`).
const method_overrides = [_][]const u8{
    "GET /a HTTP/1.1\r\nHost: api.example.com\r\nX-HTTP-Method-Override: DELETE\r\n\r\n",
    "GET /a HTTP/1.1\r\nHost: api.example.com\r\nx-http-method: DELETE\r\n\r\n",
    "GET /a HTTP/1.1\r\nHost: api.example.com\r\nX-Method-Override: DELETE\r\n\r\n",
    "GET /a HTTP/1.1\r\nHost: api.example.com\r\nX_HTTP_Method_Override: DELETE\r\n\r\n",
    "GET /a?_method=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?_METHOD=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?%5fmethod=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?%2emethod=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?_m%65thod=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?+.method=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?a=1&_method=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?a=1;_method=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /a?_method%00x=DELETE HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
};
const path_overrides = [_][]const u8{
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Original-URL: /admin\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nx-rewrite-url: /admin\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX_Original_URL: /admin\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Original-URI: /admin\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Forwarded-Uri: /admin\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Forwarded-Prefix: /admin\r\n\r\n",
};
/// Requests that only look like overrides: each goes on.
const not_overrides = [_][]const u8{
    "GET /public/x?method=card HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /public/x?payment_method=1 HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /public/x?x=foo_method HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /public/x?_methods=1 HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Method: DELETE\r\n\r\n",
    "GET /public/x HTTP/1.1\r\nHost: api.example.com\r\nX-Original-Host: other\r\n\r\n",
};

fn expectRefusedNaming(h: *Harness, request: []const u8, words: []const u8) !void {
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    const got = try t.once(request, &hb, &pb);
    try testing.expectEqual(@as(usize, 0), got.host.len);
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, got.program, words) != null);
}

fn expectGoesOn(h: *Harness, request: []const u8) !void {
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    const got = try t.once(request, &hb, &pb);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
}

test "a request that asks its host to take another method or path is refused by a deny that names a method or a path" {
    {
        const h = try Harness.create(ruledPolicy("1",
            \\,"rules":[{"id":"no-deletes","action":"deny","host":"api.example.com","method":"DELETE"},
            \\{"id":"no-admin","action":"deny","host":"api.example.com","path_prefix":"/admin"}]
        ), null);
        defer h.destroy();
        for (method_overrides) |r| try expectRefusedNaming(h, r, "no-deletes");
        for (path_overrides) |r| try expectRefusedNaming(h, r, "no-admin");
        for (not_overrides) |r| try expectGoesOn(h, r);
        try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"denied-by-rule\",\"rule\":\"no-deletes\",\"rule_version\":1,\"override\":\"method\"") != null);
        try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"denied-by-rule\",\"rule\":\"no-admin\",\"rule_version\":1,\"override\":\"path\"") != null);
    }
}

test "a request that asks its host to take another method or path goes on to a host no rule narrows" {
    {
        const h = try Harness.create(ruledPolicy("1", ""), null);
        defer h.destroy();
        for (method_overrides) |r| try expectGoesOn(h, r);
        for (path_overrides) |r| try expectGoesOn(h, r);
    }
}

test "a request that asks its host to take another method is held by a hold rule on that method" {
    const h = try Harness.create(ruledPolicy("1",
        \\,"hold_limit_ms":60,"rules":[{"id":"ask-deletes","action":"hold","host":"api.example.com","method":"DELETE"}]
    ), null);
    defer h.destroy();
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(method_overrides[0]);
    const got = try t.program.message(&pb);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, got, refusal.held_sentence) != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"held\",\"host\":\"api.example.com\",\"port\":0,\"method\":\"GET\",\"path\":\"/a\"") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), ",\"override\":\"method\"") != null);
}

test "a request a rule holds waits alone for your yes, and goes on with the exact body it was given for" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    // A request no rule holds goes on at once.
    const first = try t.once(request_k, &hb, &pb);
    try testing.expect(std.mem.endsWith(u8, first.program, "ok"));

    try t.program.write(charge);
    try waitParked(h, 1);
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash(charge_body)).key;
    // A yes for another body lets nothing go (`ApprovalBindsExactBody`).
    const other = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash("{\"amount\":999}")).key;
    _ = try h.shared.holds.answer(.{ .key = other, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    const at_host = try t.host.message(&hb);
    try testing.expect(std.mem.endsWith(u8, at_host, charge_body));
    try testing.expect(std.mem.find(u8, at_host, "x-api-key: VAL-k-0123456789abcdef") != null);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
    // Spent once, and written so before it went on (`YesSpentOnce`).
    try testing.expect(h.shared.holds.spentYes(key, 1));
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"held\",\"host\":\"api.example.com\",\"port\":0,\"method\":\"POST\",\"path\":\"/v1/charges\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"yes-spent\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"how\":\"allowed-by-you\"") != null);

    // The same request again is held anew: a yes allows one request.
    try t.program.write(charge);
    try waitParked(h, 1);
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 2, .answer = .deny, .version = 1 });
    const refused = try t.program.message(&pb);
    try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, refused, "was refused in Ravine") != null);
}

test "a held request ends at Ravine's limit, saying it was held and not answered, and a deny made meanwhile wins" {
    const h = try Harness.create(ruledPolicy("1", hold_charges ++ ",\"hold_limit_ms\":200"), null);
    defer h.destroy();
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(charge);
        const got = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
        try testing.expect(std.mem.find(u8, got, refusal.held_sentence) != null);
        try testing.expect(try t.host.ended());
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "\"hold-ended\",\"how\":\"limit\"") != null);
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(charge);
        try waitParked(h, 1);
        // A newer rule version denies it: the hold ends on it, naming the rule (`DenyAlwaysWins`).
        try h.apply(ruledPolicy("2", ",\"hold_limit_ms\":200,\"rules\":[{\"id\":\"stop-charges\",\"action\":\"deny\",\"host\":\"api.example.com\",\"method\":\"POST\",\"reason\":\"frozen\"}]"), 2000);
        const got = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
        try testing.expect(std.mem.find(u8, got, "stop-charges") != null);
    }
}

/// What the engine was told of held requests, in a test.
const HeldSeen = struct {
    key: hold.Key = @splat(0),
    port: u16 = 0,
    path_buf: [hold.path_shown_max]u8 = undefined,
    path_len: usize = 0,
    rule_buf: [rules.id_max]u8 = undefined,
    rule_len: usize = 0,
    tool_buf: [rules.tool_kind_max]u8 = undefined,
    tool_len: usize = 0,
    /// How many times the engine was told a yes was spent.
    spent_n: usize = 0,
    fn events(self: *HeldSeen) Shared.HoldEvents {
        return .{ .ctx = self, .held = held, .spent = spent, .ended = ended };
    }
    fn held(ctx: *anyopaque, fp: *const hold.Fingerprint, _: u64, _: u16) void {
        const self: *HeldSeen = @ptrCast(@alignCast(ctx));
        self.key = fp.key;
        self.port = fp.port;
        self.path_len = fp.shownTarget(&self.path_buf).len;
        if (fp.asks_len == 0) @memcpy(self.path_buf[0..self.path_len], fp.path());
        self.rule_len = fp.heldRule().len;
        @memcpy(self.rule_buf[0..self.rule_len], fp.heldRule());
        self.tool_len = fp.heldTool().len;
        @memcpy(self.tool_buf[0..self.tool_len], fp.heldTool());
    }
    fn spent(ctx: *anyopaque, _: hold.Key, _: u32) void {
        const self: *HeldSeen = @ptrCast(@alignCast(ctx));
        self.spent_n += 1;
    }
    fn ended(_: *anyopaque, _: hold.Key, _: hold.Ended) void {}
};

fn chargeTo(comptime target: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST " ++ target ++ " HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\nContent-Length: {d}\r\n\r\n", .{charge_body.len}) ++ charge_body;
}

fn toolPolicy(comptime epoch: []const u8, comptime rules_json: []const u8) []const u8 {
    return "{\"computer\":\"c1\",\"epoch\":" ++ epoch ++ ",\"mode\":\"limited\",\"allow\":[\"api.anthropic.com\"],\"read\":[\"api.anthropic.com\"],\"model_hosts\":[\"api.anthropic.com\"],\"roots\":\"r\"," ++
        "\"subscriptions\":[{\"host\":\"api.anthropic.com\",\"account\":\"42\"}],\"secrets\":[" ++ model_secret ++ "],\"rules\":[" ++ rules_json ++ "]}";
}

const allow_search_rule = "{\"id\":\"allow-search\",\"action\":\"allow\",\"host\":\"api.anthropic.com\",\"tool\":\"versioned_prefix\",\"tool_kind\":\"web_search_\"}";
const hold_fetch_rule = "{\"id\":\"hold-fetch\",\"action\":\"hold\",\"host\":\"api.anthropic.com\",\"tool\":\"versioned_prefix\",\"tool_kind\":\"web_fetch_\",\"reason\":\"Let Anthropic fetch pages?\"}";
const deny_fetch_rule = "{\"id\":\"deny-fetch\",\"action\":\"deny\",\"host\":\"api.anthropic.com\",\"tool\":\"versioned_prefix\",\"tool_kind\":\"web_fetch_\"}";
const fetch_body = "{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"s\"},{\"type\":\"web_fetch_20250910\",\"name\":\"f\"}],\"messages\":[]}";
const call_with_fetch = modelCall(fetch_body);

test "a limited computer's model call goes on when tool rules allow every tool it turns on, and a deny tool rule refuses it naming the rule and the tool" {
    const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ deny_fetch_rule), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    {
        // Allowed by the rule that names the tool: sent, the value swapped in.
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_with_tool, &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "x-api-key: VAL-ant-0123456789abc") != null);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    }
    {
        // Denied by a tool rule: in the provider's format, naming the rule and the tool.
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_with_fetch, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, got.program, "denied by a rule of this computer (deny-fetch): the tool web_fetch_20250910 that the provider at api.anthropic.com runs") != null);
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"denied-by-rule\",\"rule\":\"deny-fetch\",\"tool\":\"web_fetch_20250910\",\"rule_version\":1") != null);
    const call_unclear = modelCall("{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\"},{\"type\":\"unclear\"}],\"messages\":[]}");
    {
        // A tool whose kind could not be read may be the one a deny rule names: denied by it.
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_unclear, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.find(u8, got.program, "(deny-fetch): a tool the provider at api.anthropic.com runs, whose kind could not be read") != null);
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-ant") == null);
    // It meets no allow: with the allow alone, refused as no rule allows it, in the words a
    // limited computer always used.
    const a = try Harness.create(toolPolicy("1", allow_search_rule), FakeDecoders.decoders());
    defer a.destroy();
    const t = try TestConn.open(a, "api.anthropic.com");
    defer t.close();
    const got = try t.once(call_unclear, &hb, &pb);
    try testing.expectEqual(@as(usize, 0), got.host.len);
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, got.program, "a limited computer's model call turns on no tool the model provider runs") != null);
    try testing.expect(std.mem.find(u8, try a.lines(), "\"why\":\"tool-the-provider-runs\"") != null);
}

test "a model call a tool rule holds waits for your yes on an ask naming the rule and the tool, and a new rule version that leaves it held does not let it go" {
    const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ hold_fetch_rule), FakeDecoders.decoders());
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    try t.program.write(call_with_fetch);
    try waitParked(h, 1);
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"held\",\"host\":\"api.anthropic.com\",\"port\":0,\"method\":\"POST\",\"path\":\"/v1/messages\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"rule_version\":1,\"rule\":\"hold-fetch\",\"tool\":\"web_fetch_20250910\"") != null);
    try testing.expectEqualStrings("hold-fetch", seen.rule_buf[0..seen.rule_len]);
    try testing.expectEqualStrings("web_fetch_20250910", seen.tool_buf[0..seen.tool_len]);
    // A newer rule version whose rules on requests let the host through, and whose tool rules
    // still hold the tool, leaves it held.
    try h.apply(toolPolicy("2", allow_search_rule ++ "," ++ hold_fetch_rule), 2000);
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
    const key = hold.Fingerprint.ofRequest("api.anthropic.com", 443, "POST", "/v1/messages", hold.bodyHash(fetch_body)).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 2 });
    const at_host = try t.host.message(&hb);
    try testing.expect(std.mem.endsWith(u8, at_host, fetch_body));
    try testing.expect(std.mem.find(u8, at_host, "x-api-key: VAL-ant-0123456789abc") != null);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
    try testing.expect(h.shared.holds.spentYes(key, 1));
}

test "a held tool whose kind carries a value of a secret shows it cleared on the ask and the record, and the answers log keeps no byte of it" {
    const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ hold_fetch_rule), FakeDecoders.decoders());
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var rnd: [6]u8 = undefined;
    net.entropy(&rnd);
    var dir_buf: [128]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "/tmp/ravine-relay-tool-{x}", .{rnd}, 0);
    if (std.c.mkdir(dir.ptr, 0o700) != 0) return error.MkdirFailed;
    var log_buf: [192]u8 = undefined;
    const log_path = try std.mem.printSentinel(&log_buf, "{s}/{s}", .{ dir, hold.log_name }, 0);
    defer {
        _ = std.c.unlink(log_path.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    try h.shared.useHoldLog(dir);
    const value = "VAL-ant-0123456789abc";
    const body = "{\"model\":\"m\",\"tools\":[{\"type\":\"web_fetch_" ++ value ++ "\",\"name\":\"f\"}],\"messages\":[]}";
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(modelCall(body));
        try waitParked(h, 1);
        // Held by the rule that names the tool: its ask shows the kind with the value cleared.
        const shown = seen.tool_buf[0..seen.tool_len];
        try testing.expectEqualStrings("hold-fetch", seen.rule_buf[0..seen.rule_len]);
        try testing.expect(std.mem.startsWith(u8, shown, "web_fetch_"));
        try testing.expect(std.mem.find(u8, shown, "VAL-ant") == null);
        h.shared.holds.endAll();
        _ = try t.program.message(&pb);
    }
    // A yes given once the hold ended is written down with the tools, and keeps no byte of the
    // value, as it is or in hex.
    const key = hold.Fingerprint.ofRequest("api.anthropic.com", 443, "POST", "/v1/messages", hold.bodyHash(body)).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    var file_buf: [8192]u8 = undefined;
    const fd = std.c.open(log_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &file_buf, file_buf.len);
    if (got < 0) return error.ReadFailed;
    const file = file_buf[0..@intCast(got)];
    try testing.expect(std.mem.find(u8, file, " T") != null);
    var hex_buf: [64]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{value}) catch unreachable;
    try testing.expect(std.mem.find(u8, file, value) == null);
    try testing.expect(std.mem.find(u8, file, hex) == null);
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-ant") == null);
}

test "a deny tool rule put in force while a model call is held wins over your yes, and so does taking away the rule that held it" {
    // The deny added: it ends the hold, naming the rule and the tool.
    {
        const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ hold_fetch_rule), FakeDecoders.decoders());
        defer h.destroy();
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(call_with_fetch);
        try waitParked(h, 1);
        try h.apply(toolPolicy("2", allow_search_rule ++ "," ++ hold_fetch_rule ++ "," ++ deny_fetch_rule), 2000);
        const got = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, got, "(deny-fetch): the tool web_fetch_20250910") != null);
        try testing.expect(try t.host.ended());
    }
    // The hold rule taken away: no rule allows the tool any more, and a yes given then is used up.
    {
        const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ hold_fetch_rule), FakeDecoders.decoders());
        defer h.destroy();
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(call_with_fetch);
        try waitParked(h, 1);
        try h.apply(toolPolicy("2", allow_search_rule), 2000);
        const got = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
        try testing.expect(std.mem.find(u8, got, "a limited computer's model call turns on no tool the model provider runs") != null);
        try testing.expect(try t.host.ended());
    }
}

test "a model call held by both a rule on its path and a tool rule waits on one ask, which names the tool rule, and one yes lets it go once" {
    const hold_messages = "{\"id\":\"hold-messages\",\"action\":\"hold\",\"host\":\"api.anthropic.com\",\"path_prefix\":\"/v1/messages\"}";
    const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ hold_fetch_rule ++ "," ++ hold_messages), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    try t.program.write(call_with_fetch);
    try waitParked(h, 1);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"rule\":\"hold-fetch\",\"tool\":\"web_fetch_20250910\"") != null);
    const key = hold.Fingerprint.ofRequest("api.anthropic.com", 443, "POST", "/v1/messages", hold.bodyHash(fetch_body)).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(std.mem.endsWith(u8, try t.host.message(&hb), fetch_body));
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
    // Held by the rule on its path alone, a call whose tools are allowed names that rule.
    try t.program.write(call_with_tool);
    try waitParked(h, 1);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"rule_version\":1,\"rule\":\"hold-messages\"}") != null);
    h.shared.holds.endAll();
}

/// Decoders that keep every byte each side's reader is handed, and write it to the record as a
/// line, to show what a reading map sees (`reading-maps-and-provider-extensions`, check 2).
const SeenDecoders = struct {
    var request_seen: std.ArrayList(u8) = .empty;
    var reply_seen: std.ArrayList(u8) = .empty;

    const Reader = struct { side: model.Side, sink: model.Sink };

    fn reset() void {
        request_seen.deinit(testing.allocator);
        reply_seen.deinit(testing.allocator);
        request_seen = .empty;
        reply_seen = .empty;
    }
    fn route(_: *anyopaque, path: []const u8) ?model.Route {
        if (std.mem.startsWith(u8, path, "/v1/messages")) return .{ .format = 1, .name = "anthropic-messages" };
        return null;
    }
    fn open(_: *anyopaque, _: model.Route, side: model.Side, _: model.Framing, sink: model.Sink) ?model.Reader {
        const r = testing.allocator.create(Reader) catch return null;
        r.* = .{ .side = side, .sink = sink };
        return .{ .ptr = r, .vtable = &reader_vtable };
    }
    fn accountOf(_: *anyopaque, _: []const u8, _: []const u8) ?[]const u8 {
        return null;
    }
    fn plain(ptr: *anyopaque, bytes: []const u8) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        const seen = switch (r.side) {
            .request => &request_seen,
            .reply => &reply_seen,
        };
        seen.appendSlice(testing.allocator, bytes) catch return;
        // What a map read is written to the record, as a map's facts are.
        r.sink.line(r.sink.ctx, r.side, bytes[0..@min(bytes.len, model.line_max)]);
    }
    fn endDocument(ptr: *anyopaque) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        const seen = switch (r.side) {
            .request => &request_seen,
            .reply => &reply_seen,
        };
        seen.append(testing.allocator, '\n') catch return;
    }
    fn finishRequest(_: *anyopaque) model.Unreadable!model.RequestRead {
        return .{ .documents = 1, .lone_halves = 0, .tools_past_boundary = false };
    }
    fn finishReply(_: *anyopaque) model.ReplyRead {
        return .{ .documents = 1, .unread = 0, .lone_halves = 0 };
    }
    fn release(ptr: *anyopaque) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        testing.allocator.destroy(r);
    }
    const reader_vtable: model.Reader.VTable = .{ .plain = plain, .endDocument = endDocument, .finishRequest = finishRequest, .finishReply = finishReply, .release = release };
    fn isModelHost(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    const vtable: model.Decoders.VTable = .{ .route = route, .open = open, .accountOf = accountOf, .isModelHost = isModelHost };
    var unused: u8 = 0;
    fn decoders() model.Decoders {
        return .{ .ptr = &unused, .vtable = &vtable };
    }
};

test "a request's reading map sees its placeholders, never the value swapped in, and a reply's only what the program receives once an echoed value is replaced" {
    SeenDecoders.reset();
    defer SeenDecoders.reset();
    const h = try Harness.create(modelPolicy("open"), SeenDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const request_body = "{\"model\":\"m\",\"note\":\"PH-ant-0123456789abcd\",\"messages\":[]}";
    // The value echoed as it is, JSON-escaped, and split across a chunk's end.
    const replies = [_][]const u8{
        std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{reply_echo.len}) ++ reply_echo,
        "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "10\r\ndata: {\"a\":\"VAL-\r\n" ++ "23\r\nant-0123456789abc\",\"b\":\"VAL\\u002dan\r\n" ++ "18\r\nt\\u002d0123456789abc\"}\n\n\r\n" ++ "0\r\n\r\n",
    };
    for (replies) |reply| {
        SeenDecoders.reset();
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(modelCall(request_body));
        const at_host = try t.host.message(&hb);
        // The host gets the value in the head, and the body as the program wrote it.
        try testing.expect(std.mem.find(u8, at_host, "x-api-key: VAL-ant-0123456789abc") != null);
        try testing.expect(std.mem.endsWith(u8, at_host, request_body));
        try t.host.write(reply);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        while (true) {
            const n = try t.program.readSome(&pb);
            if (n == 0) break;
            try got.appendSlice(testing.allocator, pb[0..n]);
        }
        try testing.expect(std.mem.find(u8, got.items, "VAL") == null);
        try testing.expect(std.mem.find(u8, SeenDecoders.request_seen.items, "PH-ant-0123456789abcd") != null);
        try testing.expect(std.mem.find(u8, SeenDecoders.request_seen.items, "VAL") == null);
        try testing.expect(SeenDecoders.reply_seen.items.len > 0);
        try testing.expect(std.mem.find(u8, SeenDecoders.reply_seen.items, "VAL") == null);
    }
    // Every line written passes the record's search: no value, in any form.
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL") == null);
}

const reply_echo = "{\"echo\":\"VAL-ant-0123456789abc\",\"escaped\":\"VAL\\u002dant\\u002d0123456789abc\"}";

test "a WebSocket reply's reading map sees a message only once a value echoed in it is replaced" {
    SeenDecoders.reset();
    defer SeenDecoders.reset();
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    const h = try Harness.create(modelPolicy("open"), SeenDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    try t.program.write("GET /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n");
    _ = try t.host.message(&hb);
    try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, try t.program.message(&pb), "HTTP/1.1 101 "));
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    try ws.writeFrame(&frame, testing.allocator, .text, true, false, null, reply_echo);
    try t.host.write(frame.items);
    _ = c.shutdown(t.host.fd, c.SHUT.WR);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (true) {
        const n = try t.program.readSome(&pb);
        if (n == 0) break;
        try got.appendSlice(testing.allocator, pb[0..n]);
    }
    try testing.expect(std.mem.find(u8, got.items, "echo") != null);
    try testing.expect(std.mem.find(u8, got.items, "VAL") == null);
    try testing.expect(std.mem.find(u8, SeenDecoders.reply_seen.items, "echo") != null);
    try testing.expect(std.mem.find(u8, SeenDecoders.reply_seen.items, "VAL") == null);
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL") == null);
}

test "a held request's fingerprint covers its query: a yes for ?id=1 never lets ?id=2 go, and its ask shows no value" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const body = hold.bodyHash(charge_body);
    const one = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges?id=1", body).key;
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo("/v1/charges?id=2"));
        try waitParked(h, 1);
        try testing.expectEqualStrings("/v1/charges?id=2", seen.path_buf[0..seen.path_len]);
        // A yes for ?id=1 is not this request's.
        _ = try h.shared.holds.answer(.{ .key = one, .gen = 1, .answer = .once, .version = 1 });
        try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
        h.shared.holds.endAll();
        try testing.expect(std.mem.find(u8, try t.program.message(&pb), refusal.held_sentence) != null);
    }
    {
        // The late yes for ?id=1 lets ?id=1 through, once.
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo("/v1/charges?id=1"));
        const at_host = try t.host.message(&hb);
        try testing.expect(std.mem.startsWith(u8, at_host, "POST /v1/charges?id=1 "));
        try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
        try testing.expect(h.shared.holds.spentYes(one, 1));
    }
    {
        // A value of the computer's secrets in the target never reaches the ask.
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo("/v1/charges/VAL-k-0123456789abcdef?x=VAL-k-0123456789abcdef"));
        try waitParked(h, 1);
        const shown = seen.path_buf[0..seen.path_len];
        try testing.expect(std.mem.startsWith(u8, shown, "/v1/charges/"));
        try testing.expect(std.mem.find(u8, shown, "VAL-k") == null);
        h.shared.holds.endAll();
        _ = try t.program.message(&pb);
    }
}

/// The value `ruledPolicy`'s secret `k` has, and what is written in its place.
const k_value = "VAL-k-0123456789abcdef";
const k_cleared: [k_value.len]u8 = @splat('*');

test "a held request's line says its path was cut, how long it was and which it is, and is the same whatever a secret's value in it" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var pb: [4096]u8 = undefined;
    const start = "/v1/charges/";
    const fill: [hold.path_shown_max - start.len]u8 = comptime @splat('a');
    // As long as an ask shows, whole; one byte longer, cut; the value across the cut, whole after it.
    const targets = [_]struct { sent: []const u8, cleared: []const u8 }{
        .{ .sent = chargeTo(start ++ fill), .cleared = start ++ fill },
        .{ .sent = chargeTo(start ++ fill ++ "b"), .cleared = start ++ fill ++ "b" },
        .{ .sent = chargeTo(start ++ fill ++ "c"), .cleared = start ++ fill ++ "c" },
        .{ .sent = chargeTo(start ++ fill[4..] ++ k_value ++ "/d"), .cleared = start ++ fill[4..] ++ k_cleared ++ "/d" },
        .{ .sent = chargeTo(start ++ fill ++ "/" ++ k_value), .cleared = start ++ fill ++ "/" ++ k_cleared },
    };
    for (targets) |target| {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        h.text.clearRetainingCapacity();
        try t.program.write(target.sent);
        try waitParked(h, 1);
        const lines = try h.lines();
        try testing.expect(std.mem.find(u8, lines, "VAL-k") == null);
        var want_buf: [512]u8 = undefined;
        const whole = target.cleared.len <= hold.path_shown_max;
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(target.cleared, &sum, .{});
        const shown = target.cleared[0..@min(target.cleared.len, hold.path_shown_max)];
        const want = if (whole)
            try std.fmt.bufPrint(&want_buf, "\"path\":\"{s}\",\"body_sha256\":", .{shown})
        else
            try std.fmt.bufPrint(&want_buf, "\"path\":\"{s}\",\"path_cut\":true,\"path_bytes\":{d},\"path_digest\":\"{x}\",\"body_sha256\":", .{ shown, target.cleared.len, sum[0..8] });
        try testing.expect(std.mem.find(u8, lines, want) != null);
        h.shared.holds.endAll();
        _ = try t.program.message(&pb);
    }
}

test "a request's line shows no part of a secret's value its cut goes through" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    // The line holds the first 300 bytes of a path: the value begins before and ends after.
    const start = "/v1/models/" ++ comptime @as([280]u8, @splat('a'));
    _ = try t.once("GET " ++ start ++ k_value ++ "/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n", &hb, &pb);
    const lines = try h.lines();
    var want_buf: [400]u8 = undefined;
    try testing.expect(std.mem.find(u8, lines, try std.fmt.bufPrint(&want_buf, "\"path\":\"{s}{s}\",\"path_bytes\":{d},", .{ start, k_cleared[0 .. 300 - start.len], start.len + k_value.len + 2 })) != null);
    try testing.expect(std.mem.find(u8, lines, "VAL-k") == null);
}

test "a held request's path keeps no value of a secret in the answers log: a late yes is written with it cleared" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var rnd: [6]u8 = undefined;
    net.entropy(&rnd);
    var dir_buf: [128]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "/tmp/ravine-relay-log-{x}", .{rnd}, 0);
    if (std.c.mkdir(dir.ptr, 0o700) != 0) return error.MkdirFailed;
    var log_buf: [192]u8 = undefined;
    const log_path = try std.mem.printSentinel(&log_buf, "{s}/{s}", .{ dir, hold.log_name }, 0);
    defer {
        _ = std.c.unlink(log_path.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    try h.shared.useHoldLog(dir);
    const target = "/v1/charges/VAL-k-0123456789abcdef/refund";
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo(target));
        try waitParked(h, 1);
        h.shared.holds.endAll();
        _ = try t.program.message(&pb);
    }
    // Answered once the hold ended: the yes is kept for the next copy, written down with what
    // the rules match of the request.
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", target, hold.bodyHash(charge_body)).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    var file_buf: [8192]u8 = undefined;
    const fd = std.c.open(log_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &file_buf, file_buf.len);
    if (got < 0) return error.ReadFailed;
    const file = file_buf[0..@intCast(got)];
    try testing.expect(std.mem.find(u8, file, "\nL ") != null or std.mem.startsWith(u8, file, "L "));
    var hex_buf: [64]u8 = undefined;
    const value = "VAL-k-0123456789abcdef";
    const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{value}) catch unreachable;
    try testing.expect(std.mem.find(u8, file, value) == null);
    try testing.expect(std.mem.find(u8, file, hex) == null);
}

test "a rule put in force during a hold matches the held path as sent, though a secret with a slash is cleared from what the answers log keeps" {
    const slashed = "{\"name\":\"k\",\"computer\":\"c1\",\"placeholder\":\"PH-k-0123456789abcdef\",\"value\":\"VAL-k/0123456789abcdef\",\"hosts\":[\"api.example.com\"],\"places\":[\"header:x-api-key\"]}";
    const head = "{\"computer\":\"c1\",\"mode\":\"limited\",\"allow\":[\"api.example.com\"],\"read\":[\"api.example.com\"],\"roots\":\"r\",\"secrets\":[" ++ slashed ++ "]";
    const hold_posts = "{\"id\":\"posts\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\",\"reason\":\"money moves\"}";
    const h = try Harness.create(head ++ ",\"epoch\":1,\"rules\":[" ++ hold_posts ++ "]}", null);
    defer h.destroy();
    var rnd: [6]u8 = undefined;
    net.entropy(&rnd);
    var dir_buf: [128]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "/tmp/ravine-relay-log-{x}", .{rnd}, 0);
    if (std.c.mkdir(dir.ptr, 0o700) != 0) return error.MkdirFailed;
    var log_buf: [192]u8 = undefined;
    const log_path = try std.mem.printSentinel(&log_buf, "{s}/{s}", .{ dir, hold.log_name }, 0);
    defer {
        _ = std.c.unlink(log_path.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    try h.shared.useHoldLog(dir);
    // As sent, the path is /v1/admin; with the value cleared, it would read as /admin.
    const target = "/v1/charges/VAL-k/0123456789abcdef/../../../admin";
    var pb: [4096]u8 = undefined;
    {
        // Held, then answered once it ended: the late yes is written to the answers log.
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo(target));
        try waitParked(h, 1);
        h.shared.holds.endAll();
        _ = try t.program.message(&pb);
    }
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", target, hold.bodyHash(charge_body)).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    {
        // Held again under another body; a deny of /v1/admin comes into force during the hold.
        const other = std.fmt.comptimePrint("POST " ++ target ++ " HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\nContent-Length: 2\r\n\r\n{{}}", .{});
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(other);
        try waitParked(h, 1);
        const deny_admin = "{\"id\":\"no-admin\",\"action\":\"deny\",\"host\":\"api.example.com\",\"path_prefix\":\"/v1/admin\",\"reason\":\"admin\"}";
        try h.apply(head ++ ",\"epoch\":2,\"rules\":[" ++ hold_posts ++ "," ++ deny_admin ++ "]}", 2000);
        const got = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 403 "));
        try testing.expect(std.mem.find(u8, got, "no-admin") != null);
    }
    // The same rule uses the late yes up: the copy it was kept for never passes.
    try testing.expect(h.shared.holds.spentYes(key, 1));
    var file_buf: [8192]u8 = undefined;
    const fd = std.c.open(log_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &file_buf, file_buf.len);
    if (got < 0) return error.ReadFailed;
    const file = file_buf[0..@intCast(got)];
    try testing.expect(std.mem.find(u8, file, "L ") != null);
    var hex_buf: [64]u8 = undefined;
    for ([_][]const u8{ "VAL-k/0123456789abcdef", "VAL-k", "0123456789abcdef" }) |value| {
        const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{value}) catch unreachable;
        try testing.expect(std.mem.find(u8, file, value) == null);
        try testing.expect(std.mem.find(u8, file, hex) == null);
    }
}

test "a request let go after its host closed the idle connection reaches it on a new one, or gives its yes back" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash(charge_body)).key;
    const listener = try net.listenTcp(net.Address.loopback(0));
    defer net.close(listener);
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        t.conn.dialed = net.Address.loopback(net.boundPort(listener));
        try t.program.write(charge);
        try waitParked(h, 1);
        // The host closes its side while the request waits.
        _ = c.shutdown(t.host.fd, c.SHUT.RDWR);
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
        var pfd = [1]c.pollfd{.{ .fd = listener, .events = c.POLL.IN, .revents = 0 }};
        try testing.expect(c.poll(&pfd, 1, 5000) == 1);
        const fresh = net.accept(listener) orelse return error.NoAccept;
        defer net.close(fresh);
        const again: Peer = .{ .fd = fresh };
        try testing.expect(std.mem.endsWith(u8, try again.message(&hb), charge_body));
        try again.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
        try testing.expect(h.shared.holds.spentYes(key, 1));
    }
    {
        // No new connection can be made: the yes goes back for the next exact copy.
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        t.conn.dialed = null;
        try t.program.write(charge);
        try waitParked(h, 1);
        _ = c.shutdown(t.host.fd, c.SHUT.RDWR);
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 2, .answer = .once, .version = 1 });
        try testing.expect(std.mem.startsWith(u8, try t.program.message(&pb), "HTTP/1.1 502 "));
        try testing.expect(!h.shared.holds.spentYes(key, 2));
        try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    }
}

test "a peer that ended its side is told from one that is there, whether what it sent was read or not" {
    for ([_]bool{ false, true }) |tcp| {
        for ([_]bool{ false, true }) |unread| {
            const pair = try connectedPair(tcp);
            defer net.close(pair[0]);
            var peer = pair[1];
            defer if (peer >= 0) net.close(peer);
            if (unread) try (Peer{ .fd = peer }).write("x");
            try testing.expect(!peerGone(pair[0], true));
            // It ends only what it sends: it may still read.
            _ = c.shutdown(peer, c.SHUT.WR);
            const deadline = net.deadlineIn(2000);
            while (!peerGone(pair[0], true)) {
                _ = net.leftMs(deadline) catch return error.NotSeen;
                pauseMs(1);
            }
            try testing.expect(!peerGone(pair[0], false));
            net.close(peer);
            peer = -1;
            try testing.expect(peerGone(pair[0], true));
        }
    }
}

test "a request let go after its host only closed its TCP connection reaches it on a new one" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    h.tcp = true;
    h.shared.dial = .{ .test_unchecked = true };
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const listener = try net.listenTcp(net.Address.loopback(0));
    defer net.close(listener);
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    t.conn.dialed = net.Address.loopback(net.boundPort(listener));
    try t.program.write(charge);
    try waitParked(h, 1);
    // Closed as a host closes an idle connection, the other side still open.
    net.close(t.host.fd);
    t.host.fd = -1;
    const deadline = net.deadlineIn(2000);
    while (!peerGone(t.conn.upstream.fd, true)) {
        _ = net.leftMs(deadline) catch return error.NotSeen;
        pauseMs(1);
    }
    _ = try h.shared.holds.answer(.{ .key = heldKey(h), .gen = 1, .answer = .once, .version = 1 });
    var pfd = [1]c.pollfd{.{ .fd = listener, .events = c.POLL.IN, .revents = 0 }};
    try testing.expect(c.poll(&pfd, 1, 2000) == 1);
    const fresh: Peer = .{ .fd = net.accept(listener) orelse return error.NoAccept };
    defer net.close(fresh.fd);
    try testing.expect(std.mem.endsWith(u8, try fresh.message(&hb), charge_body));
    try fresh.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
}

test "a request let go is decided again on its path once its host is reached again: a deny put in force meanwhile wins" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var pb: [4096]u8 = undefined;
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash(charge_body)).key;
    const listener = try net.listenTcp(net.Address.loopback(0));
    defer net.close(listener);
    var meanwhile: ApplyMeanwhile = .{
        .h = h,
        .version = 2,
        .cfg = ruledPolicy("2", ",\"rules\":[{\"id\":\"charges\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\",\"path_prefix\":\"/v1/charges\",\"reason\":\"money moves\"},{\"id\":\"freeze\",\"action\":\"deny\",\"host\":\"api.example.com\",\"method\":\"POST\",\"path_prefix\":\"/v1/charges\",\"reason\":\"frozen\"}]"),
    };
    h.shared.test_reconnected = meanwhile.hook();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    t.conn.dialed = net.Address.loopback(net.boundPort(listener));
    try t.program.write(charge);
    try waitParked(h, 1);
    // The host closes its side while the request waits; the deny comes while it is reached again.
    _ = c.shutdown(t.host.fd, c.SHUT.RDWR);
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    var pfd = [1]c.pollfd{.{ .fd = listener, .events = c.POLL.IN, .revents = 0 }};
    try testing.expect(c.poll(&pfd, 1, 5000) == 1);
    const fresh = net.accept(listener) orelse return error.NoAccept;
    defer net.close(fresh);
    const refused = try t.program.message(&pb);
    try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, refused, "frozen") != null);
    // Nothing reached the host, and the deny used the yes up.
    var got: [64]u8 = undefined;
    var dfd = [1]c.pollfd{.{ .fd = fresh, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&dfd, 1, 200) == 1) try testing.expect(c.read(fresh, &got, got.len) <= 0);
    try testing.expect(h.shared.holds.spentYes(key, 1));
    try meanwhile.join();
}

test "a computer opened after it asked on unlisted hosts reaches a host whose placeholder it still holds" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "opened");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    // The computer keeps it for a minute (`dns.placeholder_ttl_s`), whatever you set meanwhile.
    const at = placeholders.address(h.shared.placeholders.give("new.example") orelse return error.NoPlaceholder, 443);
    var open_buf: [256]u8 = undefined;
    const open = try std.fmt.bufPrint(&open_buf, "{{\"computer\":\"c1\",\"epoch\":2,\"mode\":\"open\",\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    try h.apply(open, 2000);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try handOff(path, at, "new.example", &buf), "\r\n\r\nok"));
    // It is the address of no other host.
    h.shared.dial = .{};
    _ = try handOff(path, at, "other.example", &buf);
    try waitRecorded(h, "\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"");
    try testing.expectEqual(@as(u32, 1), host.connects.load(.acquire));
}

test "an Allow & add on a held unlisted host keeps its connection: the rule that lists it lets it go on" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    var first_buf: [512]u8 = undefined;
    const first = try std.fmt.bufPrint(&first_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    const h = try Harness.create(first, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "allowadd");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const Program = struct {
        fn run(p: []const u8, dst: net.Address, out: *[4096]u8, got: *[]const u8) void {
            got.* = handOff(p, dst, "new.example", out) catch "";
        }
    };
    var buf: [4096]u8 = undefined;
    var got: []const u8 = "";
    const th = try std.Thread.spawn(.{}, Program.run, .{ path, net.Address.loopback(host.port), &buf, &got });
    try waitParked(h, 1);
    const key = hold.Fingerprint.ofConnection("new.example", host.port).key;
    try testing.expectEqual(hold.Table.Applied.waiting, try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .add, .version = 2 }));
    var second_buf: [512]u8 = undefined;
    const second = try std.fmt.bufPrint(&second_buf, "{{\"computer\":\"c1\",\"epoch\":2,\"mode\":\"limited\",\"ask_unlisted\":true,\"allow\":[\"new.example\"],\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    try h.apply(second, 2000);
    th.join();
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    try testing.expect(h.shared.holds.spentYes(key, 1));
}

test "a yes for a plain request is no yes for a WebSocket on the same path: that one asks, and its own yes opens it" {
    const h = try Harness.create(ruledPolicy("1", ",\"rules\":[{\"id\":\"all\",\"action\":\"hold\",\"host\":\"api.example.com\"}]"), null);
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const plain = hold.Fingerprint.ofRequest("api.example.com", 443, "GET", "/live", hold.bodyHash("")).key;
    // Your yes for the plain request, kept for its next copy.
    _ = try h.shared.holds.answer(.{ .key = plain, .gen = 1, .answer = .once, .version = 1 });
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    const ws_key = "dGhlIHNhbXBsZSBub25jZQ==";
    const ws_accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    try t.program.write("GET /live HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ ws_key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n");
    try waitParked(h, 1);
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    try testing.expect(!std.mem.eql(u8, &plain, &seen.key));
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(std.mem.find(u8, try t.host.message(&hb), "Upgrade: websocket") != null);
    try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ ws_accept ++ "\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, try t.program.message(&pb), "HTTP/1.1 101"));
}

test "a yes is recorded as used when it is, once, and only the engine hears it again" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(charge);
    try waitParked(h, 1);
    const yes: hold.Given = .{ .key = seen.key, .gen = 1, .answer = .once, .version = 1 };
    _ = try h.shared.holds.answer(yes);
    _ = try t.host.message(&hb);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    _ = try t.program.message(&pb);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.lines(), "\"kind\":\"yes-spent\""));
    try testing.expectEqual(@as(usize, 1), seen.spent_n);
    // The engine connects again twice, then sends the answer once more.
    h.shared.holds.reraise();
    h.shared.holds.reraise();
    try testing.expectEqual(hold.Table.Applied.spent, try h.shared.holds.answer(yes));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.lines(), "\"kind\":\"yes-spent\""));
    try testing.expectEqual(@as(usize, 4), seen.spent_n);
}

test "the record calls a yes used only by the request it let go: a Deny is none, and one used up says by what" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(charge);
    try waitParked(h, 1);
    // No yes was ever given: the engine closes the line, and the record holds the refusal.
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .deny, .version = 1 });
    try testing.expect(std.mem.startsWith(u8, try t.program.message(&pb), "HTTP/1.1 403 "));
    try testing.expectEqual(@as(usize, 1), seen.spent_n);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"hold-ended\",\"how\":\"you\"") != null);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, try h.lines(), "\"kind\":\"yes-spent\""));
    // A yes kept for the next copy, taken back: the engine sends a Deny of its line.
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 2, .answer = .once, .version = 1 });
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 2, .answer = .deny, .version = 1 });
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.lines(), "\"line\":2,\"how\":\"withdrawn\""));
    // Another, whose request a new rule denies.
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 3, .answer = .once, .version = 1 });
    try h.apply(ruledPolicy("2", ",\"rules\":[{\"id\":\"stop-charges\",\"action\":\"deny\",\"host\":\"api.example.com\",\"method\":\"POST\"}]"), 2000);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.lines(), "\"line\":3,\"how\":\"rule\""));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, try h.lines(), "\"kind\":\"yes-spent\""));
    try testing.expectEqual(@as(usize, 3), seen.spent_n);
}

test "your yes lets a request with a path longer than is kept go on beside a deny on another path, and never one the deny names" {
    const h = try Harness.create(ruledPolicy("1", ",\"rules\":[{\"id\":\"charges\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\"},{\"id\":\"no-admin\",\"action\":\"deny\",\"host\":\"api.example.com\",\"path_prefix\":\"/admin\"}]"), null);
    defer h.destroy();
    var seen: HeldSeen = .{};
    h.shared.hold_events = seen.events();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const tail = comptime @as([hold.rule_path_max + 80]u8, @splat('a'));
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(chargeTo("/verify/" ++ tail));
        try waitParked(h, 1);
        _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .once, .version = 1 });
        try testing.expect(std.mem.startsWith(u8, try t.host.message(&hb), "POST /verify/aaa"));
        try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
        try testing.expect(h.shared.holds.spentYes(seen.key, 1));
    }
    // A deny put in force while such a request waits still refuses it, and its yes is used up.
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(chargeTo("/later/" ++ tail));
    try waitParked(h, 1);
    try h.apply(ruledPolicy("2", ",\"rules\":[{\"id\":\"charges\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\"},{\"id\":\"no-later\",\"action\":\"deny\",\"host\":\"api.example.com\",\"path_prefix\":\"/later\"}]"), 2000);
    _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(std.mem.find(u8, try t.program.message(&pb), "no-later") != null);
    try testing.expect(h.shared.holds.spentYes(seen.key, 1));
}

test "an ask for a model call names every kind of tool the rules hold it for, since your yes lets them all go" {
    const hold_any = "{\"id\":\"hold-any\",\"action\":\"hold\",\"host\":\"api.anthropic.com\",\"tool\":\"any\"}";
    const search = "{\"type\":\"web_search_20250305\",\"name\":\"s\"}";
    const fetch = "{\"type\":\"web_fetch_20250910\",\"name\":\"f\"}";
    const third = "{\"type\":\"web_maps_20250522_and_more\",\"name\":\"c\"}";
    const Case = struct { rules: []const u8, tools: []const u8, want: []const u8 };
    inline for ([_]Case{
        .{ .rules = hold_any, .tools = search, .want = "web_search_20250305" },
        .{ .rules = hold_any, .tools = search ++ "," ++ search, .want = "web_search_20250305" },
        .{ .rules = hold_any, .tools = search ++ "," ++ fetch, .want = "web_search_20250305, web_fetch_20250910" },
        .{ .rules = hold_any, .tools = search ++ "," ++ fetch ++ "," ++ third, .want = "web_search_20250305 and 2 more" },
        // A tool a rule allows is not one it is held for.
        .{ .rules = allow_search_rule ++ "," ++ hold_fetch_rule, .tools = search ++ "," ++ fetch, .want = "web_fetch_20250910" },
    }) |k| {
        const h = try Harness.create(toolPolicy("1", k.rules), FakeDecoders.decoders());
        defer h.destroy();
        var seen: HeldSeen = .{};
        h.shared.hold_events = seen.events();
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(comptime modelCall("{\"model\":\"m\",\"tools\":[" ++ k.tools ++ "],\"messages\":[]}"));
        try waitParked(h, 1);
        try testing.expectEqualStrings(k.want, seen.tool_buf[0..seen.tool_len]);
        try testing.expect(std.mem.find(u8, try h.lines(), "\"tool\":\"" ++ k.want ++ "\"") != null);
        _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .deny, .version = 1 });
        _ = try t.program.message(&pb);
    }
}

/// The policy of a limited computer that asks on unlisted hosts, at epoch `epoch`, with `more`, its
/// host `new.example` on this Mac at `port`.
fn asksPolicy(buf: []u8, epoch: u64, port: u16, more: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"limited\",\"ask_unlisted\":true,\"hold_limit_ms\":300,\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]{s}}}", .{ epoch, port, more });
}

test "a yes given after a restart is spent by the rule that decides its connection, so taking the rule away asks again" {
    const listed = ",\"rules\":[{\"id\":\"ask-1\",\"action\":\"allow\",\"host\":\"new.example\"}]";
    const denied = ",\"rules\":[{\"id\":\"no-new\",\"action\":\"deny\",\"host\":\"new.example\"}]";
    const Case = struct { answer: hold.Answer, rule: []const u8, connects: bool, served: u32 };
    for ([_]Case{
        // Allow & add: its own rule decides the host, whether or not the program came back meanwhile.
        .{ .answer = .add, .rule = listed, .connects = true, .served = 1 },
        .{ .answer = .add, .rule = listed, .connects = false, .served = 0 },
        // Allow once, then a rule that lets the host through, or refuses it.
        .{ .answer = .once, .rule = listed, .connects = true, .served = 1 },
        .{ .answer = .once, .rule = denied, .connects = true, .served = 0 },
    }) |k| {
        var host: MockHost = .{};
        try host.start();
        defer host.stop();
        // A helper just started, which has seen nothing of the request the yes is for.
        var pol: [512]u8 = undefined;
        const h = try Harness.create(try asksPolicy(&pol, 1, host.port, k.rule), null);
        defer h.destroy();
        h.shared.dial = .{ .test_unchecked = true };
        h.shared.test_any_resolved = true;
        var path_buf: [128]u8 = undefined;
        const path = try testSocketPath(&path_buf, "yesrule");
        var l: HandoffListener = undefined;
        try l.start(h.shared, path, .{});
        defer l.stop();
        const key = hold.Fingerprint.ofConnection("new.example", host.port).key;
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = k.answer, .version = 1 });
        var buf: [4096]u8 = undefined;
        if (k.connects) _ = handOff(path, net.Address.loopback(host.port), "new.example", &buf) catch "";
        try testing.expectEqual(k.served, host.served.load(.acquire));
        try testing.expect(h.shared.holds.spentYes(key, 1));
        // The rule is taken away: the next connection waits for a new answer.
        try h.apply(try asksPolicy(&pol, 2, host.port, ""), 2000);
        _ = handOff(path, net.Address.loopback(host.port), "new.example", &buf) catch "";
        try testing.expectEqual(k.served, host.served.load(.acquire));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.lines(), "\"kind\":\"held\""));
    }
}

test "a yes given after a restart is spent by the rule that decides its request, so taking the rule away asks again" {
    const get = "GET /v1/models HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    const key = hold.Fingerprint.ofRequest("api.example.com", 443, "GET", "/v1/models", hold.bodyHash("")).key;
    for ([_]struct { rule: []const u8, reaches: bool }{
        .{ .rule = "", .reaches = true },
        .{ .rule = "{\"id\":\"no\",\"action\":\"deny\",\"host\":\"api.example.com\",\"method\":\"GET\"}", .reaches = false },
    }) |k| {
        var pol: [2048]u8 = undefined;
        const base = ruledPolicy("1", "");
        const h = try Harness.create(try std.fmt.bufPrint(&pol, "{s},\"rules\":[{s}]}}", .{ base[0 .. base.len - 1], k.rule }), null);
        defer h.destroy();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
        {
            const t = try TestConn.open(h, "api.example.com");
            defer t.close();
            const got = try t.once(get, &hb, &pb);
            try testing.expectEqual(k.reaches, got.host.len > 0);
        }
        try testing.expect(h.shared.holds.spentYes(key, 1));
        try h.apply(ruledPolicy("2", ",\"rules\":[{\"id\":\"all\",\"action\":\"hold\",\"host\":\"api.example.com\"}]"), 2000);
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(get);
        try waitParked(h, 1);
        h.shared.holds.endAll();
    }
}

test "a yes given after a restart is spent by the tool rule that decides its model call, so taking the rule away asks again" {
    const key = hold.Fingerprint.ofRequest("api.anthropic.com", 443, "POST", "/v1/messages", hold.bodyHash(fetch_body)).key;
    const allow_fetch = "{\"id\":\"allow-fetch\",\"action\":\"allow\",\"host\":\"api.anthropic.com\",\"tool\":\"versioned_prefix\",\"tool_kind\":\"web_fetch_\"}";
    inline for ([_]struct { rule: []const u8, reaches: bool }{
        .{ .rule = deny_fetch_rule, .reaches = false },
        .{ .rule = allow_fetch, .reaches = true },
    }) |k| {
        const h = try Harness.create(toolPolicy("1", allow_search_rule ++ "," ++ k.rule), FakeDecoders.decoders());
        defer h.destroy();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
        {
            const t = try TestConn.open(h, "api.anthropic.com");
            defer t.close();
            const got = try t.once(call_with_fetch, &hb, &pb);
            try testing.expectEqual(k.reaches, got.host.len > 0);
        }
        try testing.expect(h.shared.holds.spentYes(key, 1));
        try h.apply(toolPolicy("2", allow_search_rule ++ "," ++ hold_fetch_rule), 2000);
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        try t.program.write(call_with_fetch);
        try waitParked(h, 1);
        h.shared.holds.endAll();
    }
}

test "an ask says that its request opens a WebSocket, or asks its server for another method or path" {
    const upgrade = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n";
    const long = "/" ++ comptime @as([60]u8, @splat('p'));
    const Case = struct { line: []const u8, headers: []const u8, want: []const u8 };
    inline for ([_]Case{
        .{ .line = "GET /live", .headers = "", .want = "/live" },
        .{ .line = "GET /live", .headers = upgrade, .want = "(opens a WebSocket) /live" },
        .{ .line = "POST /v1/projects/42", .headers = "X-HTTP-Method-Override: DELETE\r\n", .want = "(asks for DELETE) /v1/projects/42" },
        .{ .line = "GET /public/x", .headers = "X-Original-URL: /admin\r\n", .want = "(asks for /admin) /public/x" },
        .{ .line = "GET /public/x", .headers = "X-Original-URL: " ++ long ++ "\r\n", .want = "(asks for " ++ long[0..40] ++ "...) /public/x" },
        .{ .line = "POST /x", .headers = "X-HTTP-Method: PUT\r\nX-Method-Override: DELETE\r\nX-Rewrite-URL: /b\r\n", .want = "(asks for another method, asks for /b) /x" },
        .{ .line = "POST /x?_method=DELETE", .headers = "", .want = "(asks for another method) /x?_method=DELETE" },
        // A value written to look like the end of the words, or that holds a secret of the computer.
        .{ .line = "POST /x", .headers = "X-HTTP-Method-Override: GET) /safe\r\n", .want = "(asks for GET??/safe) /x" },
        .{ .line = "POST /x", .headers = "X-Original-URL: /k/VAL-k-0123456789abcdef\r\n", .want = "(asks for /k/**********************) /x" },
    }) |k| {
        const h = try Harness.create(ruledPolicy("1", ",\"rules\":[{\"id\":\"all\",\"action\":\"hold\",\"host\":\"api.example.com\"}]"), null);
        defer h.destroy();
        var seen: HeldSeen = .{};
        h.shared.hold_events = seen.events();
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(k.line ++ " HTTP/1.1\r\nHost: api.example.com\r\n" ++ k.headers ++ "\r\n");
        try waitParked(h, 1);
        try testing.expectEqualStrings(k.want, seen.path_buf[0..seen.path_len]);
        _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .deny, .version = 1 });
        _ = try t.program.message(&pb);
    }
}

/// The address Ravine's own resolver answers a computer's lookup of `name`, on `port`.
fn lookedUp(h: *Harness, comptime name: []const u8, port: u16) !net.Address {
    comptime var wire: []const u8 = "";
    comptime {
        var labels = std.mem.splitScalar(u8, name, '.');
        while (labels.next()) |label| wire = wire ++ [_]u8{label.len} ++ label;
    }
    const query = "\x00\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++ wire ++ "\x00\x00\x01\x00\x01";
    var resolver = h.shared.resolver();
    var out: [dns.message_max]u8 = undefined;
    const got = resolver.answer(query, false, &out) orelse return error.NoAnswer;
    if (got[3] & 15 != 0 or got[7] != 1) return error.NoAddress;
    return .{ .ip = @bitCast(got[got.len - 4 ..][0..4].*), .port = port };
}

test "a lookup and a connection your yes let go say that this Mac's default route is a VPN's, or that there is none" {
    const Route = struct {
        fn tunnel(_: bool) egress.Error!egress.Interface {
            var i: egress.Interface = .{ .index = 1, .flags = egress.iff_pointopoint };
            @memcpy(i.name_buf[0..5], "utun4");
            i.name_len = 5;
            return i;
        }
        fn none(_: bool) egress.Error!egress.Interface {
            return error.NoRoute;
        }
    };
    defer egress.test_default_interface = null;
    for ([_]struct { *const fn (bool) egress.Error!egress.Interface, []const u8 }{ .{ Route.tunnel, "default-route-is-a-tunnel" }, .{ Route.none, "no-default-route" } }) |k| {
        egress.test_default_interface = k[0];
        const h = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","allow":["github.com"],"ask_unlisted":true,"roots":"r"}
        , null);
        defer h.destroy();
        try testing.expectError(error.NoAddress, lookedUp(h, "github.com", 443));
        var want: [120]u8 = undefined;
        try testing.expect(std.mem.find(u8, try h.lines(), try std.fmt.bufPrint(&want, "\"answer\":\"failed\",\"why\":\"{s}\"", .{k[1]})) != null);
        var path_buf: [128]u8 = undefined;
        const path = try testSocketPath(&path_buf, "vpnroute");
        var l: HandoffListener = undefined;
        try l.start(h.shared, path, .{});
        defer l.stop();
        const fd = try handOffAndHold(path, try lookedUp(h, "new.example", 443), "new.example");
        defer net.close(fd);
        try waitParked(h, 1);
        _ = try h.shared.holds.answer(.{ .key = hold.Fingerprint.ofConnection("new.example", 443).key, .gen = 1, .answer = .once, .version = 1 });
        try waitRecorded(h, try std.fmt.bufPrint(&want, "\"way\":\"refused\",\"why\":\"{s}\"", .{k[1]}));
    }
}

test "a connection to the address the resolver gave an unlisted host is held, and your yes lets it reach the host" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    var cfg_buf: [512]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\",\"resolve\":[{{\"host\":\"cdn.playwright.dev\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    const h = try Harness.create(cfg, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "placeheld");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const at = try lookedUp(h, "cdn.playwright.dev", 443);
    // The same address with another host's name is refused, and asks nothing.
    var buf: [4096]u8 = undefined;
    _ = try handOff(path, at, "other.example", &buf);
    try waitRecorded(h, "address-not-resolved-for-host");
    try testing.expectEqual(@as(usize, 0), h.shared.holds.counts().parked);
    const fd = try handOffAndHold(path, at, "cdn.playwright.dev");
    defer net.close(fd);
    try waitParked(h, 1);
    const key = hold.Fingerprint.ofConnection("cdn.playwright.dev", 443).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(std.mem.endsWith(u8, try requestAfterHello(.{ .fd = fd }, &buf), "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

/// A resolver on loopback that keeps its first address answer until the test lets it go, so the
/// test acts while a lookup is under way.
const GatedResolver = struct {
    fd: net.Fd,
    /// The address it answers.
    address: [4]u8,
    asked: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(false),

    fn run(g: *GatedResolver) void {
        var buf: [512]u8 = undefined;
        while (true) {
            const d = net.recvFrom(g.fd, &buf, 3000) catch return;
            if (d.n < 12) continue;
            g.asked.store(true, .release);
            var tries: usize = 0;
            while (!g.go.load(.acquire) and tries < 600) : (tries += 1) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
                _ = c.nanosleep(&ts, null);
            }
            // The question: its labels, then its type and class.
            var end: usize = 12;
            while (end < d.n and buf[end] != 0) end += 1 + buf[end];
            end += 5;
            if (end > d.n) continue;
            const is_a = buf[end - 4] == 0 and buf[end - 3] == 1;
            var out: [512]u8 = undefined;
            @memcpy(out[0..end], buf[0..end]);
            // An answer, with one record for an address query and none for any other.
            out[2] = 0x81;
            out[3] = 0x80;
            @memcpy(out[4..12], &[_]u8{ 0, 1, 0, @intFromBool(is_a), 0, 0, 0, 0 });
            var n = end;
            if (is_a) {
                @memcpy(out[n..][0..12], &[_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 1, 44, 0, 4 });
                @memcpy(out[n + 12 ..][0..4], &g.address);
                n += 16;
            }
            net.sendTo(g.fd, out[0..n], d.from) catch return;
            if (is_a) return;
        }
    }
};

test "a held connection a yes let go is decided again once its address is found: a deny put in force then wins" {
    const dns_fd = try net.listenUdp(net.Address.loopback(0));
    defer net.close(dns_fd);
    // A public address: the boundary would dial it if nothing stopped it first.
    var resolver: GatedResolver = .{ .fd = dns_fd, .address = .{ 93, 184, 216, 34 } };
    resolver.go.store(true, .release);
    const rt = try std.Thread.spawn(.{}, GatedResolver.run, .{&resolver});
    defer rt.join();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    h.shared.upstream = .{ .address = net.Address.loopback(net.boundPort(dns_fd)), .dial = .{ .test_unchecked = true }, .timeout_ms = 2000, .tries = 1 };
    h.shared.timeouts.connect_ms = 200;
    // The deny comes once the address is found, before the connection goes on.
    var meanwhile: ApplyMeanwhile = .{
        .h = h,
        .version = 2,
        .cfg = "{\"computer\":\"c1\",\"epoch\":2,\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\",\"rules\":[{\"id\":\"no-new\",\"action\":\"deny\",\"host\":\"new.example\",\"reason\":\"not this one\"}]}",
    };
    h.shared.test_resolved = meanwhile.hook();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "denyresolved");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const Program = struct {
        fn run(p: []const u8, out: *[4096]u8) void {
            _ = handOff(p, net.Address.loopback(9), "new.example", out) catch "";
        }
    };
    var buf: [4096]u8 = undefined;
    const th = try std.Thread.spawn(.{}, Program.run, .{ path, &buf });
    try waitParked(h, 1);
    const key = hold.Fingerprint.ofConnection("new.example", 9).key;
    try testing.expectEqual(hold.Table.Applied.applied, try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 }));
    th.join();
    try meanwhile.join();
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"denied-by-rule\"") != null);
    try testing.expect(std.mem.find(u8, lines, "no-new") != null);
    try testing.expect(std.mem.find(u8, lines, "host-out-of-reach") == null);
    // The deny used the yes up: it lets no later copy through.
    try testing.expect(h.shared.holds.spentYes(key, 1));
    try testing.expect(h.shared.holds.findLate(key, 1) == null);
}

/// An address that neither takes a connection nor refuses it, as with a host that is gone or a
/// firewall that drops. On Linux, a port of loopback whose queue is full. macOS resets a connection
/// to one, and says nothing of one to an address of loopback no interface has.
pub const SilentPort = struct {
    fd: net.Fd,
    address: net.Address,
    waiting: [16]net.Fd = @splat(-1),

    pub fn open() !SilentPort {
        const fd = try net.listenTcp(net.Address.loopback(0));
        var s: SilentPort = .{ .fd = fd, .address = net.Address.loopback(net.boundPort(fd)) };
        errdefer s.close();
        if (builtin.os.tag.isDarwin()) {
            s.address.ip = @bitCast([4]u8{ 127, 0, 0, 2 });
            return s;
        }
        if (c.listen(fd, 1) != 0) return error.ListenFailed;
        for (&s.waiting) |*w| {
            w.* = net.connectLoopback(s.address.port, 100, -1) catch return s;
        }
        return error.NeverFull;
    }

    pub fn close(s: *SilentPort) void {
        for (s.waiting) |w| if (w >= 0) net.close(w);
        net.close(s.fd);
    }
};

/// Waits until a connection is decided and registered.
pub fn waitLive(h: *Harness) !void {
    const deadline = net.deadlineIn(5000);
    while (h.shared.policies.registry.counts().live == 0) {
        _ = net.leftMs(deadline) catch return error.NotServed;
        pauseMs(1);
    }
}

test "a newer policy ends the dial of a connection it no longer allows, and is acknowledged at once" {
    var silent = try SilentPort.open();
    defer silent.close();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "dialcut");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const fd = try handOffAndHold(path, silent.address, "api.example.com");
    defer net.close(fd);
    try waitLive(h);
    // Far less than a dial may take: past it the helper would end the computer's network.
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"open","roots":"r","rules":[{"id":"no","action":"deny","host":"api.example.com","reason":"no"}]}
    , 3000);
    try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"way\":\"refused\",\"why\":\"policy-narrowed\"") != null);
    try testing.expect(std.mem.find(u8, lines, "host-out-of-reach") == null);
}

test "a deny put in force while a connection a yes let go waits on a silent resolver ends that lookup at once" {
    // A resolver that never answers: each try waits its whole time.
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    h.shared.upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 2000, .tries = 2 };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "silentcut");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const Program = struct {
        fn run(p: []const u8, out: *[4096]u8) void {
            _ = handOff(p, net.Address.loopback(9), "new.example", out) catch "";
        }
    };
    var buf: [4096]u8 = undefined;
    const th = try std.Thread.spawn(.{}, Program.run, .{ path, &buf });
    try waitParked(h, 1);
    const key = hold.Fingerprint.ofConnection("new.example", 9).key;
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    // The lookup has asked the resolver.
    var pfd = [1]c.pollfd{.{ .fd = silent, .events = c.POLL.IN, .revents = 0 }};
    try testing.expect(c.poll(&pfd, 1, 3000) == 1);
    const started = net.monotonicMs();
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","ask_unlisted":true,"roots":"r","rules":[{"id":"no-new","action":"deny","host":"new.example","reason":"not this one"}]}
    , 1500);
    try testing.expect(net.monotonicMs() - started < 1000);
    th.join();
    // The deny used the yes up: it lets no later copy through.
    try testing.expect(h.shared.holds.spentYes(key, 1));
    try testing.expect(std.mem.find(u8, try h.lines(), "host-out-of-reach") == null);
}

/// The key of the request held last.
fn heldKey(h: *Harness) hold.Key {
    const seen = h.shared.holds.seen.items;
    return seen[seen.len - 1].key;
}

/// What a test needs to end real TLS on both sides of the boundary: one authority, which signs
/// for the boundary and for the test's hosts, and which the boundary and the test's programs
/// trust.
const TlsRig = struct {
    server_ctx: *tls.Ctx,
    client_ctx: *tls.Ctx,
    shared: *Shared,

    fn start(h: *Harness) !TlsRig {
        return startAfter(h, 0);
    }

    /// `start`, of a computer that has run for `days_up` days.
    fn startAfter(h: *Harness, days_up: i64) !TlsRig {
        const gpa = testing.allocator;
        const now = @divTrunc(net.nowMs(), 1000);
        h.shared.leaf_key = try mint.KeyPair.generateDeterministic(@splat(5));
        h.shared.authority = try mint.Authority.create(gpa, @splat(6), "Test authority", now - days_up * 86400, authority_days);
        errdefer h.shared.authority.deinit(gpa);
        const text = try mint.pem(gpa, "CERTIFICATE", h.shared.authority.cert);
        defer gpa.free(text);
        var path_buf: [160]u8 = undefined;
        const sock = try testSocketPath(&path_buf, "roots");
        var z_buf: [170]u8 = undefined;
        const path = try std.mem.printSentinel(&z_buf, "{s}.pem", .{sock}, 0);
        const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        defer _ = c.unlink(path.ptr);
        const wrote = c.write(fd, text.ptr, text.len);
        net.close(fd);
        if (wrote != text.len) return error.WriteFailed;
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, 0, &err, err.len) orelse return error.TlsSetupFailed;
        errdefer tls.stls_ctx_free(server_ctx);
        const client_ctx = tls.stls_ctx_new(0, path.ptr, 0, &err, err.len) orelse return error.TlsSetupFailed;
        errdefer tls.stls_ctx_free(client_ctx);
        var key_buf: [160]u8 = undefined;
        const key = try mint.privateKeyDer(h.shared.leaf_key, &key_buf);
        const cert = h.shared.authority.cert;
        if (tls.stls_ctx_set_server_creds(server_ctx, cert.ptr, cert.len, key.ptr, key.len) == 0) return error.TlsSetupFailed;
        h.shared.server_ctx = server_ctx;
        h.shared.host_side = .ready(client_ctx);
        return .{ .server_ctx = server_ctx, .client_ctx = client_ctx, .shared = h.shared };
    }

    fn stop(rig: *TlsRig) void {
        tls.stls_ctx_free(rig.server_ctx);
        tls.stls_ctx_free(rig.client_ctx);
        rig.shared.authority.deinit(testing.allocator);
    }

    /// Ends the TLS of a connection `s` to the host `name`, as that host.
    fn asHost(rig: *TlsRig, s: *net.Stream, name: []const u8) !void {
        var leaf_buf: [leaf_der_max]u8 = undefined;
        const leaf = try rig.shared.leafFor(name, &leaf_buf);
        s.conn = tls.stls_server_new(rig.server_ctx, s.fd, leaf.ptr, leaf.len, "http/1.1") orelse return error.TlsSetupFailed;
        try s.handshake(3000);
    }

    /// A program's connection through the handoff at `path` to `new.example`, its TLS ended by the
    /// boundary.
    fn program(rig: *TlsRig, path: []const u8, port: u16) !net.Stream {
        const fd = try connectUnix(path);
        errdefer net.close(fd);
        try (Peer{ .fd = fd }).write(&proxyHeader(net.Address.loopback(port)));
        try net.setNonBlocking(fd);
        const alpn = "\x08http/1.1";
        var s: net.Stream = .{ .fd = fd };
        s.conn = tls.stls_client_new(rig.client_ctx, fd, "new.example", alpn, alpn.len) orelse return error.TlsSetupFailed;
        errdefer tls.stls_free(s.conn);
        try s.handshake(3000);
        return s;
    }
};

/// One reply a program reads: its head and the body its length declares.
fn replyOf(s: *net.Stream, buf: []u8) ![]const u8 {
    var have: usize = 0;
    while (true) {
        if (std.mem.find(u8, buf[0..have], "\r\n\r\n")) |e| {
            if (have >= e + 4 + try contentLength(buf[0 .. e + 4])) return buf[0..have];
        }
        const n = try s.read(buf[have..], 5000);
        if (n == 0) return buf[0..have];
        have += n;
    }
}

/// A boundary that asks on unlisted hosts and reads `new.example`, with real TLS on both sides.
const ReadRig = struct {
    h: *Harness,
    tls: TlsRig,
    host: MockHost,
    l: HandoffListener,
    seen: HeldSeen,
    path_buf: [128]u8,
    path: []const u8,

    /// The policy at `epoch`: `new.example` is at `port` unless it is 0, and `more` ends it.
    fn policyText(buf: []u8, epoch: u64, port: u16, more: []const u8) ![]const u8 {
        var at_buf: [128]u8 = undefined;
        const at = if (port == 0) "" else try std.fmt.bufPrint(&at_buf, ",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]", .{port});
        return std.fmt.bufPrint(buf, "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\"{s}{s}}}", .{ epoch, at, more });
    }

    /// `resolved` says whether the policy places the host, which is otherwise looked up at
    /// `upstream`.
    fn start(r: *ReadRig, more: []const u8, resolved: bool) !void {
        return r.startAfter(more, resolved, 0);
    }

    /// `start`, of a computer that has run for `days_up` days.
    fn startAfter(r: *ReadRig, more: []const u8, resolved: bool, days_up: i64) !void {
        r.host = .{};
        try r.host.start();
        errdefer r.host.stop();
        var buf: [1024]u8 = undefined;
        r.h = try Harness.create(try policyText(&buf, 1, if (resolved) r.host.port else 0, more), null);
        errdefer r.h.destroy();
        r.tls = try TlsRig.startAfter(r.h, days_up);
        errdefer r.tls.stop();
        r.host.tls = &r.tls;
        r.h.shared.dial = .{ .test_unchecked = true };
        r.h.shared.test_any_resolved = true;
        r.seen = .{};
        r.h.shared.hold_events = r.seen.events();
        r.path = try testSocketPath(&r.path_buf, "readhost");
        try r.l.start(r.h.shared, r.path, .{});
    }

    fn stop(r: *ReadRig) void {
        r.l.stop();
        r.host.stop();
        r.tls.stop();
        r.h.destroy();
    }

    fn give(r: *ReadRig, gen: u32, a: hold.Answer) !hold.Key {
        const key = heldKey(r.h);
        _ = try r.h.shared.holds.answer(.{ .key = key, .gen = gen, .answer = a, .version = r.h.shared.holds.version });
        return key;
    }

    fn reached(r: *ReadRig) u32 {
        return r.host.connects.load(.acquire);
    }
};

const read_new = ",\"read\":[\"new.example\"]";
const post_x = "POST /v1/x?a=1 HTTP/1.1\r\nHost: new.example\r\nContent-Length: 4\r\n\r\nbody";

/// Waits until no connection is served.
fn waitNoneLive(h: *Harness) !void {
    const deadline = net.deadlineIn(5000);
    while (h.shared.policies.registry.counts().live != 0) {
        _ = net.leftMs(deadline) catch return error.StillServed;
        pauseMs(2);
    }
}

/// The `why` of the first `kind` line of the record that has one, empty when none does.
fn whyIn(lines: []const u8, comptime kind: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (std.mem.find(u8, line, "\"kind\":\"" ++ kind ++ "\"") == null) continue;
        const start = "\"why\":\"";
        const at = (std.mem.find(u8, line, start) orelse continue) + start.len;
        return line[at .. std.mem.findScalarPos(u8, line, at, '"') orelse line.len];
    }
    return "";
}

test "a connection that is read waits for what its host is checked against, unless it is cut, and never goes on without" {
    const get = "GET /v1/models HTTP/1.1\r\nHost: new.example\r\n\r\n";
    const Program = struct {
        r: *ReadRig,
        buf: [4096]u8 = undefined,
        reply: []const u8 = "",
        done: std.atomic.Value(bool) = .init(false),

        fn run(p: *@This()) void {
            defer p.done.store(true, .release);
            var s = p.r.tls.program(p.r.path, p.r.host.port) catch return;
            defer s.end(false);
            s.writeAll(get, 3000) catch return;
            p.reply = replyOf(&s, &p.buf) catch "";
        }
    };
    // Its host is reached at once, or once you let a request go.
    for ([_][]const u8{ ",\"allow\":[\"new.example\"]" ++ read_new, read_new }, [_]bool{ false, true }) |more, asks| for ([_]enum { given, none, cut }{ .given, .none, .cut }) |how| {
        errdefer std.debug.print("{t}, asks: {}\n", .{ how, asks });
        var r: ReadRig = undefined;
        try r.start(more, true);
        defer r.stop();
        r.h.shared.host_side = try .awaited();
        defer {
            // The rig frees the context.
            r.h.shared.host_side.ctx.store(null, .release);
            r.h.shared.host_side.deinit();
        }
        var p: Program = .{ .r = &r };
        const t = try std.Thread.spawn(.{}, Program.run, .{&p});
        var key: ?hold.Key = null;
        {
            defer t.join();
            // Whatever fails below, nothing waits for ever.
            var given = false;
            defer if (!given) r.h.shared.host_side.give(null);
            if (asks) {
                try waitParked(r.h, 1);
                key = try r.give(1, .once);
            }
            const deadline = net.deadlineIn(3000);
            while (r.reached() == 0) {
                _ = try net.leftMs(deadline);
                pauseMs(1);
            }
            pauseMs(50);
            try testing.expect(!p.done.load(.acquire));
            switch (how) {
                .given, .none => {
                    given = true;
                    r.h.shared.host_side.give(if (how == .given) r.tls.client_ctx else null);
                },
                // Taken once every connection it cuts ended, long before a wait for the host does.
                .cut => try r.h.apply("{\"computer\":\"c1\",\"epoch\":2,\"rule_version\":2,\"mode\":\"closed\",\"roots\":\"r\"}", 3000),
            }
        }
        if (how == .given) {
            try testing.expect(std.mem.endsWith(u8, p.reply, "\r\n\r\nok"));
            continue;
        }
        try testing.expect(std.mem.find(u8, p.reply, "200 OK") == null);
        try waitNoneLive(r.h);
        const why = if (how == .none) "tls-setup-failed" else "policy-narrowed";
        const lines = try r.h.lines();
        try testing.expectEqualStrings(why, if (asks) whyIn(lines, "host-not-reached") else whyIn(lines, "connection"));
        // Your yes is there for the next try, unless the network was closed, which uses it up.
        if (key) |k| try testing.expectEqual(how == .cut, r.h.shared.holds.spentYes(k, 1));
    };
}

test "a yes given after a restart is spent by the list, also when Ravine reads the host" {
    const get = "GET /v1/models HTTP/1.1\r\nHost: new.example\r\n\r\n";
    const limit = ",\"hold_limit_ms\":300";
    const listed = limit ++ ",\"allow\":[\"new.example\"]";
    for ([_][]const u8{ listed, listed ++ read_new }) |more| {
        errdefer std.debug.print("{s}\n", .{more});
        var r: ReadRig = undefined;
        try r.start(more, true);
        defer r.stop();
        // A helper just started, which has seen nothing of the connection the yes is for.
        const key = hold.Fingerprint.ofConnection("new.example", r.host.port).key;
        _ = try r.h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = r.h.shared.holds.version });
        var buf: [4096]u8 = undefined;
        {
            var p = try r.tls.program(r.path, r.host.port);
            defer p.end(false);
            try p.writeAll(get, 3000);
            try testing.expect(std.mem.endsWith(u8, try replyOf(&p, &buf), "ok"));
        }
        try testing.expect(r.h.shared.holds.spentYes(key, 1));
        // The host is taken off the list, and read no more: the next connection waits for a new answer.
        var pol: [512]u8 = undefined;
        try r.h.apply(try ReadRig.policyText(&pol, 2, r.host.port, limit), 3000);
        const before = r.reached();
        if (r.tls.program(r.path, r.host.port)) |s| {
            var p = s;
            p.end(false);
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectEqual(before, r.reached());
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try r.h.lines(), "\"kind\":\"held\""));
    }
}

test "a yes for a connection stays while a rule holds its host, read or not, seen or not" {
    const limit = ",\"hold_limit_ms\":300";
    const held_host = limit ++ ",\"rules\":[{\"id\":\"ask-new\",\"action\":\"hold\",\"host\":\"new.example\"}]";
    for ([_]bool{ true, false }) |seen_before| {
        errdefer std.debug.print("seen before: {}\n", .{seen_before});
        var r: ReadRig = undefined;
        try r.start(held_host, true);
        defer r.stop();
        const key = hold.Fingerprint.ofConnection("new.example", r.host.port).key;
        // The program is held and gives up, so that the helper knows what the yes is for.
        if (seen_before) if (r.tls.program(r.path, r.host.port)) |s| {
            var p = s;
            p.end(false);
        } else |_| {};
        try waitNoneLive(r.h);
        _ = try r.h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = r.h.shared.holds.version });
        var pol: [512]u8 = undefined;
        try r.h.apply(try ReadRig.policyText(&pol, 2, r.host.port, read_new ++ ",\"allow\":[\"new.example\"]" ++ held_host), 3000);
        {
            var p = try r.tls.program(r.path, r.host.port);
            p.end(false);
            try waitNoneLive(r.h);
        }
        try testing.expectEqual(@as(usize, 1), r.h.shared.holds.counts().late);
        // Read no more, the host still held by the rule: the yes is for this connection.
        try r.h.apply(try ReadRig.policyText(&pol, 3, r.host.port, held_host), 3000);
        var p = try r.tls.program(r.path, r.host.port);
        p.end(false);
        try testing.expect(r.h.shared.holds.spentYes(key, 1));
    }
}

test "a yes is spent by a rule that decides its request, however long its path" {
    const hold_all = ",\"rules\":[{\"id\":\"all\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"GET\"}]";
    const deny_all = ",\"rules\":[{\"id\":\"no\",\"action\":\"deny\",\"host\":\"api.example.com\",\"method\":\"GET\"}]";
    const short: [80]u8 = @splat('a');
    const long: [hold.rule_path_max + 80]u8 = @splat('a');
    inline for (.{ short, long }) |tail| {
        errdefer std.debug.print("a path of {d} bytes\n", .{tail.len + 8});
        const get = "GET /verify/" ++ tail ++ " HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
        const h = try Harness.create(ruledPolicy("1", hold_all), null);
        defer h.destroy();
        var seen: HeldSeen = .{};
        h.shared.hold_events = seen.events();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        {
            const t = try TestConn.open(h, "api.example.com");
            defer t.close();
            try t.program.write(get);
            try waitParked(h, 1);
            h.shared.holds.endAll();
            _ = try t.program.message(&pb);
        }
        _ = try h.shared.holds.answer(.{ .key = seen.key, .gen = 1, .answer = .once, .version = 1 });
        try h.apply(ruledPolicy("2", deny_all), 2000);
        {
            const t = try TestConn.open(h, "api.example.com");
            defer t.close();
            const got = try t.once(get, &hb, &pb);
            try testing.expectEqual(@as(usize, 0), got.host.len);
        }
        try testing.expect(h.shared.holds.spentYes(seen.key, 1));
        // The deny is gone: the next copy asks.
        try h.apply(ruledPolicy("3", hold_all), 2000);
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(get);
        try waitParked(h, 1);
        h.shared.holds.endAll();
    }
}

test "a held connection that a setting ended is recorded with that reason, and with a rule only when one denies it" {
    const asks = "\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\"";
    const holds = "\"rules\":[{\"id\":\"ask\",\"action\":\"hold\",\"host\":\"new.example\"}],\"roots\":\"r\"";
    const cases = [_]struct { first: []const u8, next: []const u8, why: []const u8 }{
        .{ .first = asks, .next = "\"mode\":\"closed\",\"roots\":\"r\"", .why = "network-closed" },
        .{ .first = asks, .next = "\"mode\":\"limited\",\"roots\":\"r\"", .why = "host-not-on-the-list" },
        .{ .first = asks, .next = asks ++ ",\"rules\":[{\"id\":\"no\",\"action\":\"deny\",\"host\":\"new.example\"}]", .why = "denied-by-rule" },
        // Held still by the same rule: only the network's setting ends it.
        .{ .first = "\"mode\":\"open\"," ++ holds, .next = "\"mode\":\"limited\",\"allow\":[\"new.example\"]," ++ holds, .why = "policy-narrowed" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.next});
        var buf: [512]u8 = undefined;
        const h = try Harness.create(try std.fmt.bufPrint(&buf, "{{\"computer\":\"c1\",\"epoch\":1,{s}}}", .{case.first}), null);
        defer h.destroy();
        h.shared.test_any_resolved = true;
        var path_buf: [128]u8 = undefined;
        const path = try testSocketPath(&path_buf, "heldwhy");
        var l: HandoffListener = undefined;
        try l.start(h.shared, path, .{});
        defer l.stop();
        const fd = try handOffAndHold(path, net.Address.loopback(9), "new.example");
        defer net.close(fd);
        try waitParked(h, 1);
        try h.apply(try std.fmt.bufPrint(&buf, "{{\"computer\":\"c1\",\"epoch\":2,\"rule_version\":2,{s}}}", .{case.next}), 3000);
        const why = whyIn(try h.lines(), "connection");
        errdefer std.debug.print("said: {s}\n", .{why});
        // Cut by the setting before the hold was decided again, or decided again first.
        if (!std.mem.eql(u8, why, "policy-narrowed")) try testing.expectEqualStrings(case.why, why);
    }
}

test "a held request that a setting ended is recorded with that reason" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    var p = try r.tls.program(r.path, r.host.port);
    defer p.end(false);
    try p.writeAll(post_x, 3000);
    try waitParked(r.h, 1);
    try r.h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["new.example"],"roots":"r"}
    , 3000);
    const why = whyIn(try r.h.lines(), "request-refused");
    errdefer std.debug.print("said: {s}\n", .{why});
    if (!std.mem.eql(u8, why, "policy-narrowed")) try testing.expectEqualStrings("host-not-on-the-list", why);
}

test "a request whose program left while its host was reached is not sent, and its yes lets the next copy go" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    var p = try r.tls.program(r.path, r.host.port);
    const Leaves = struct {
        fn f(ctx: *anyopaque) void {
            const s: *net.Stream = @ptrCast(@alignCast(ctx));
            if (s.fd >= 0) s.end(false);
        }
    };
    r.h.shared.test_resolved = .{ .ctx = &p, .f = Leaves.f };
    try p.writeAll(post_x, 3000);
    try waitParked(r.h, 1);
    const key = try r.give(1, .once);
    try waitNoneLive(r.h);
    try testing.expect(!r.h.shared.holds.spentYes(key, 1));
    try testing.expectEqual(@as(usize, 0), r.host.got_len);
    try testing.expect(std.mem.find(u8, try r.h.lines(), "\"kind\":\"request-refused\",\"why\":\"program-left\"") != null);
    // The next exact copy goes on with the yes, unasked.
    r.h.shared.test_resolved = null;
    var again = try r.tls.program(r.path, r.host.port);
    defer again.end(false);
    var buf: [4096]u8 = undefined;
    try again.writeAll(post_x, 3000);
    try testing.expect(std.mem.endsWith(u8, try replyOf(&again, &buf), "\r\n\r\nok"));
}

test "a connection whose program left while its host was reached is not passed on, and its yes lets the next one go" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    var cfg_buf: [512]u8 = undefined;
    const h = try Harness.create(try ReadRig.policyText(&cfg_buf, 1, host.port, ""), null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "programleft");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    var fd = try handOffAndHold(path, net.Address.loopback(host.port), "new.example");
    const Leaves = struct {
        fn f(ctx: *anyopaque) void {
            const at: *net.Fd = @ptrCast(@alignCast(ctx));
            if (at.* >= 0) net.close(at.*);
            at.* = -1;
        }
    };
    h.shared.test_resolved = .{ .ctx = &fd, .f = Leaves.f };
    try waitParked(h, 1);
    const key = heldKey(h);
    _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
    try waitNoneLive(h);
    try testing.expectEqual(@as(net.Fd, -1), fd);
    try testing.expect(!h.shared.holds.spentYes(key, 1));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"way\":\"refused\",\"why\":\"program-left\"") != null);
    // The next one goes on with the yes, unasked.
    h.shared.test_resolved = null;
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try handOff(path, net.Address.loopback(host.port), "new.example", &buf), "\r\n\r\nok"));
}

test "a read host off the list is asked about once, by its request, and is reached only after your yes, which lets one request go" {
    // Held by asking on unlisted hosts, then by a rule on the whole host.
    for ([_][]const u8{ read_new, read_new ++ ",\"rules\":[{\"id\":\"ask-new\",\"action\":\"hold\",\"host\":\"new.example\"}]" }) |more| {
        var r: ReadRig = undefined;
        try r.start(more, true);
        defer r.stop();
        // It keeps the connection for the second request.
        r.host.keeps = true;
        var p = try r.tls.program(r.path, r.host.port);
        defer p.end(false);
        var buf: [4096]u8 = undefined;
        try p.writeAll(post_x, 3000);
        try waitParked(r.h, 1);
        try testing.expectEqualStrings("/v1/x?a=1", r.seen.path_buf[0..r.seen.path_len]);
        try testing.expectEqual(@as(u32, 0), r.reached());
        const key = try r.give(1, .once);
        try testing.expect(std.mem.endsWith(u8, try replyOf(&p, &buf), "\r\n\r\nok"));
        try testing.expect(std.mem.startsWith(u8, r.host.got[0..r.host.got_len], "POST /v1/x?a=1 "));
        try testing.expectEqual(@as(u32, 1), r.reached());
        try testing.expect(r.h.shared.holds.spentYes(key, 1));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try r.h.lines(), "\"kind\":\"held\""));
        // The next request on the connection is another ask.
        try p.writeAll("GET /two HTTP/1.1\r\nHost: new.example\r\n\r\n", 3000);
        try waitParked(r.h, 1);
        _ = try r.give(1, .deny);
        try testing.expect(std.mem.startsWith(u8, try replyOf(&p, &buf), "HTTP/1.1 403 "));
        try testing.expectEqual(@as(u32, 1), r.reached());
    }
}

test "a yes for a request on one port lets no request go on another, and its ask names a port that is not the usual one" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    // The program asks on 443 and leaves; you say yes to the ask that stays.
    {
        var p = try r.tls.program(r.path, 443);
        defer p.end(false);
        try p.writeAll(post_x, 3000);
        try waitParked(r.h, 1);
        try testing.expectEqual(@as(u16, 0), r.seen.port);
    }
    try waitParked(r.h, 0);
    const key = try r.give(1, .once);
    // The same request to another port of the host is another request.
    var other = try r.tls.program(r.path, 8443);
    defer other.end(false);
    var buf: [4096]u8 = undefined;
    try other.writeAll("POST /v1/x?a=1 HTTP/1.1\r\nHost: new.example:8443\r\nContent-Length: 4\r\n\r\nbody", 3000);
    try waitParked(r.h, 1);
    try testing.expectEqual(@as(u16, 8443), r.seen.port);
    try testing.expect(!std.mem.eql(u8, &key, &heldKey(r.h)));
    try testing.expect(std.mem.find(u8, try r.h.lines(), "\"host\":\"new.example\",\"port\":8443,\"method\":\"POST\"") != null);
    try testing.expectEqual(@as(u32, 0), r.reached());
    // The first one goes with the yes given for it.
    var same = try r.tls.program(r.path, 443);
    defer same.end(false);
    try same.writeAll(post_x, 3000);
    try testing.expect(std.mem.endsWith(u8, try replyOf(&same, &buf), "\r\n\r\nok"));
}

test "a held request to a read host that gets no yes, or a deny, leaves its host not looked up and not reached" {
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    var r: ReadRig = undefined;
    try r.start(read_new ++ ",\"hold_limit_ms\":150,\"rules\":[{\"id\":\"no-delete\",\"action\":\"deny\",\"host\":\"new.example\",\"method\":\"DELETE\"}]", false);
    defer r.stop();
    r.h.shared.upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 200, .tries = 1 };
    var p = try r.tls.program(r.path, r.host.port);
    defer p.end(false);
    var buf: [4096]u8 = undefined;
    // No answer within the limit.
    try p.writeAll(post_x, 3000);
    try testing.expect(std.mem.find(u8, try replyOf(&p, &buf), refusal.held_sentence) != null);
    // A request a rule denies asks nothing.
    var denied = try r.tls.program(r.path, r.host.port);
    defer denied.end(false);
    try denied.writeAll("DELETE /v1/x HTTP/1.1\r\nHost: new.example\r\n\r\n", 3000);
    try testing.expect(std.mem.find(u8, try replyOf(&denied, &buf), "no-delete") != null);
    // What is not HTTP asks nothing either.
    var other = try r.tls.program(r.path, r.host.port);
    defer other.end(false);
    try other.writeAll("\x00\x01 not HTTP\r\n\r\n", 3000);
    try testing.expect(std.mem.startsWith(u8, try replyOf(&other, &buf), "HTTP/1.1 400 "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try r.h.lines(), "\"kind\":\"held\""));
    // Nothing asked the resolver, and nothing reached the host.
    var pfd = [1]c.pollfd{.{ .fd = silent, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
    try testing.expectEqual(@as(u32, 0), r.reached());
}

test "a deny rule put in force while a request to a read host waits refuses it, its host never reached" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    var p = try r.tls.program(r.path, r.host.port);
    defer p.end(false);
    try p.writeAll(post_x, 3000);
    try waitParked(r.h, 1);
    var next: [1024]u8 = undefined;
    // On POST alone: one on the whole host cuts the connection.
    try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, read_new ++ ",\"rules\":[{\"id\":\"no-post\",\"action\":\"deny\",\"host\":\"new.example\",\"method\":\"POST\"}]"), 2000);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.find(u8, try replyOf(&p, &buf), "no-post") != null);
    try testing.expectEqual(@as(u32, 0), r.reached());
}

test "a yes for a request to a read host that cannot be reached goes back, and lets the next copy go once" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    // A port nothing listens on.
    var next: [1024]u8 = undefined;
    try r.h.apply(try ReadRig.policyText(&next, 2, 1, read_new), 2000);
    var buf: [4096]u8 = undefined;
    const key = key: {
        var p = try r.tls.program(r.path, r.host.port);
        defer p.end(false);
        try p.writeAll(post_x, 3000);
        try waitParked(r.h, 1);
        const key = try r.give(1, .once);
        try testing.expect(std.mem.startsWith(u8, try replyOf(&p, &buf), "HTTP/1.1 502 "));
        break :key key;
    };
    try testing.expect(!r.h.shared.holds.spentYes(key, 1));
    try testing.expectEqual(@as(usize, 1), r.h.shared.holds.counts().late);
    try testing.expect(std.mem.find(u8, try r.h.lines(), "\"host-not-reached\",\"why\":\"host-out-of-reach\"") != null);
    // The host is there now: the same request goes on with the yes, once.
    try r.h.apply(try ReadRig.policyText(&next, 3, r.host.port, read_new), 2000);
    var p = try r.tls.program(r.path, r.host.port);
    defer p.end(false);
    try p.writeAll(post_x, 3000);
    try testing.expect(std.mem.endsWith(u8, try replyOf(&p, &buf), "\r\n\r\nok"));
    try testing.expect(r.h.shared.holds.spentYes(key, 1));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try r.h.lines(), "\"kind\":\"held\""));
}

test "an Allow & add on a request to a read host lets it go by the rule that lists its host, and the next one with it" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    var p = try r.tls.program(r.path, r.host.port);
    defer p.end(false);
    try p.writeAll(post_x, 3000);
    try waitParked(r.h, 1);
    _ = try r.h.shared.holds.answer(.{ .key = heldKey(r.h), .gen = 1, .answer = .add, .version = 2 });
    var next: [1024]u8 = undefined;
    try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, read_new ++ ",\"allow\":[\"new.example\"]"), 2000);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try replyOf(&p, &buf), "\r\n\r\nok"));
    var again = try r.tls.program(r.path, r.host.port);
    defer again.end(false);
    try again.writeAll(post_x, 3000);
    try testing.expect(std.mem.endsWith(u8, try replyOf(&again, &buf), "\r\n\r\nok"));
}

const endless = "HTTP/1.1 200 OK\r\n\r\n";

/// Whether `s` still gives bytes, more than what may have been on their way: false once it ended.
fn stillGoes(s: *net.Stream) bool {
    var buf: [64 * 1024]u8 = undefined;
    const until = net.monotonicMs() + 300;
    while (net.monotonicMs() < until) {
        const n = s.read(&buf, 1000) catch return false;
        if (n == 0) return false;
    }
    return true;
}

test "a host taken off the list is cut whatever it carries, however its connection was let go, and one never listed goes on by your yes" {
    const listed = read_new ++ ",\"allow\":[\"new.example\"]";
    const Case = enum { opened_once_listed, allowed_and_added, allowed_once_then_listed, allowed_once };
    for (std.enums.values(Case)) |case| {
        var r: ReadRig = undefined;
        try r.start(switch (case) {
            .opened_once_listed => listed,
            .allowed_and_added, .allowed_once_then_listed, .allowed_once => read_new,
        }, true);
        defer r.stop();
        r.host.says = endless;
        r.host.stream = true;
        var next: [1024]u8 = undefined;
        var p = try r.tls.program(r.path, r.host.port);
        defer p.end(false);
        try p.writeAll(post_x, 3000);
        switch (case) {
            .opened_once_listed => {},
            .allowed_and_added => {
                try waitParked(r.h, 1);
                _ = try r.h.shared.holds.answer(.{ .key = heldKey(r.h), .gen = 1, .answer = .add, .version = 2 });
                try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, listed), 2000);
            },
            .allowed_once_then_listed, .allowed_once => {
                try waitParked(r.h, 1);
                _ = try r.give(1, .once);
            },
        }
        // The reply has begun.
        var buf: [64]u8 = undefined;
        try testing.expect(try p.read(&buf, 3000) > 0);
        switch (case) {
            .allowed_once_then_listed => try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, listed), 2000),
            .opened_once_listed, .allowed_and_added, .allowed_once => {},
        }
        try testing.expect(stillGoes(&p));
        // Off the list, or never on it: a newer policy without the host.
        try r.h.apply(try ReadRig.policyText(&next, 3, r.host.port, read_new), 2000);
        const goes = switch (case) {
            .allowed_once => true,
            .opened_once_listed, .allowed_and_added, .allowed_once_then_listed => false,
        };
        try testing.expectEqual(goes, stillGoes(&p));
    }
}

test "a rule put in force stops the request it refuses or holds while its reply streams or its body goes, and no other" {
    const listed = read_new ++ ",\"allow\":[\"new.example\"]";
    const Case = struct { action: []const u8, path: []const u8, goes: bool, upload: bool = false };
    for ([_]Case{
        .{ .action = "deny", .path = "/v1", .goes = false },
        .{ .action = "hold", .path = "/v1", .goes = false },
        .{ .action = "deny", .path = "/v1", .goes = false, .upload = true },
        .{ .action = "deny", .path = "/other", .goes = true },
        .{ .action = "allow", .path = "/v1", .goes = true },
    }) |case| {
        var r: ReadRig = undefined;
        try r.start(listed, true);
        defer r.stop();
        r.host.says = endless;
        r.host.stream = true;
        var p = try r.tls.program(r.path, r.host.port);
        defer p.end(false);
        // An upload whose end has not come, or a whole request.
        try p.writeAll(if (case.upload) "POST /v1/x HTTP/1.1\r\nHost: new.example\r\nContent-Length: 1000\r\n\r\nbody" else post_x, 3000);
        var buf: [64]u8 = undefined;
        try testing.expect(try p.read(&buf, 3000) > 0);
        var next: [1024]u8 = undefined;
        var more: [512]u8 = undefined;
        try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, try std.fmt.bufPrint(&more, "{s},\"rules\":[{{\"id\":\"later\",\"action\":\"{s}\",\"host\":\"new.example\",\"method\":\"POST\",\"path_prefix\":\"{s}\"}}]", .{ listed, case.action, case.path })), 2000);
        try testing.expectEqual(case.goes, stillGoes(&p));
    }
}

test "a request no rule holds is decided again once its host was reached for the first time" {
    const listed = read_new ++ ",\"allow\":[\"new.example\"]";
    const Case = struct { rule: []const u8, says: []const u8 };
    for ([_]Case{
        .{ .rule = listed ++ ",\"rules\":[{\"id\":\"no-secrets\",\"action\":\"deny\",\"host\":\"new.example\",\"path_prefix\":\"/secret\"}]", .says = "no-secrets" },
        // Held then: refused at the limit, for nobody answers.
        .{ .rule = listed ++ ",\"hold_limit_ms\":100,\"rules\":[{\"id\":\"ask-secrets\",\"action\":\"hold\",\"host\":\"new.example\",\"path_prefix\":\"/secret\"}]", .says = refusal.held_sentence },
    }) |case| {
        var r: ReadRig = undefined;
        try r.start(read_new, true);
        defer r.stop();
        // Opened while its host is off the list, it says nothing until the host is on it.
        var p = try r.tls.program(r.path, r.host.port);
        defer p.end(false);
        var next: [1024]u8 = undefined;
        try r.h.apply(try ReadRig.policyText(&next, 2, r.host.port, listed), 2000);
        // The rule comes while the host is being reached.
        const Meanwhile = struct {
            r: *ReadRig,
            rule: []const u8,
            fn run(ctx: *anyopaque) void {
                const m: *@This() = @ptrCast(@alignCast(ctx));
                var buf: [1024]u8 = undefined;
                m.r.h.apply(ReadRig.policyText(&buf, 3, m.r.host.port, m.rule) catch return, 2000) catch return;
            }
        };
        var meanwhile: Meanwhile = .{ .r = &r, .rule = case.rule };
        r.h.shared.test_resolved = .{ .ctx = &meanwhile, .f = Meanwhile.run };
        try p.writeAll("GET /secret/x HTTP/1.1\r\nHost: new.example\r\n\r\n", 3000);
        var buf: [4096]u8 = undefined;
        try testing.expect(std.mem.find(u8, try replyOf(&p, &buf), case.says) != null);
        try testing.expectEqual(@as(usize, 0), r.host.got_len);
    }
}

test "a program that leaves while its request to a read host waits ends the hold, its host never reached" {
    var r: ReadRig = undefined;
    try r.start(read_new, true);
    defer r.stop();
    var p = try r.tls.program(r.path, r.host.port);
    try p.writeAll(post_x, 3000);
    try waitParked(r.h, 1);
    p.end(false);
    try waitParked(r.h, 0);
    try testing.expectEqual(@as(u32, 0), r.reached());
}

test "a yes given while a host was read lets no unread connection to it go, nor the other way round" {
    for ([_][2][]const u8{ .{ read_new, "" }, .{ "", read_new } }, 0..) |change, i| {
        // A resolver that never answers: what a yes let go waits on it.
        const silent = try net.listenUdp(net.Address.loopback(0));
        defer net.close(silent);
        var r: ReadRig = undefined;
        try r.start(change[0], false);
        defer r.stop();
        r.h.shared.upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 2000, .tries = 2 };
        // What the program opens to a host that is read, or is not.
        const Opened = union(enum) {
            read: net.Stream,
            unread: net.Fd,
            fn open(rig: *ReadRig, reads: bool) !@This() {
                if (!reads) return .{ .unread = try handOffAndHold(rig.path, net.Address.loopback(rig.host.port), "new.example") };
                var s = try rig.tls.program(rig.path, rig.host.port);
                errdefer s.end(false);
                try s.writeAll(post_x, 3000);
                return .{ .read = s };
            }
            fn close(o: *@This()) void {
                switch (o.*) {
                    .read => |*s| s.end(false),
                    .unread => |fd| net.close(fd),
                }
            }
        };
        var first = try Opened.open(&r, i == 0);
        defer first.close();
        try waitParked(r.h, 1);
        const key = try r.give(1, .once);
        var pfd = [1]c.pollfd{.{ .fd = silent, .events = c.POLL.IN, .revents = 0 }};
        try testing.expect(c.poll(&pfd, 1, 3000) == 1);
        // Reading is turned on, or off, before the host was reached: the connection is cut, and
        // its yes comes back.
        var next: [1024]u8 = undefined;
        try r.h.apply(try ReadRig.policyText(&next, 2, 0, change[1]), 2000);
        try testing.expect(!r.h.shared.holds.spentYes(key, 1));
        // The program connects again: you are asked again.
        var again = try Opened.open(&r, i == 1);
        defer again.close();
        try waitParked(r.h, 1);
        try testing.expect(!std.mem.eql(u8, &key, &heldKey(r.h)));
        r.h.shared.holds.endAll();
    }
}

test "a connection a yes let go whose lookup passes Ravine's limit gives the yes back, and the next copy goes on with it once the host is reached" {
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r","resolve_limit_ms":120}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.test_any_resolved = true;
    h.shared.upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true }, .timeout_ms = 2000, .tries = 2 };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "resolvelimit");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const Program = struct {
        fn run(p: []const u8, port: u16, out: *[4096]u8, got: *[]const u8) void {
            got.* = handOff(p, net.Address.loopback(port), "new.example", out) catch "";
        }
    };
    const key = hold.Fingerprint.ofConnection("new.example", host.port).key;
    {
        var buf: [4096]u8 = undefined;
        var got: []const u8 = "";
        const th = try std.Thread.spawn(.{}, Program.run, .{ path, host.port, &buf, &got });
        try waitParked(h, 1);
        const started = net.monotonicMs();
        _ = try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 });
        th.join();
        // The resolver said nothing within the limit: the yes went back for the next copy.
        try testing.expect(net.monotonicMs() - started < 1500);
        try testing.expect(std.mem.find(u8, try h.lines(), "host-out-of-reach") != null);
        try testing.expect(!h.shared.holds.spentYes(key, 1));
        try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().late);
    }
    // The host can be reached now: the next copy goes on with the yes, once.
    var second_buf: [512]u8 = undefined;
    const second = try std.fmt.bufPrint(&second_buf, "{{\"computer\":\"c1\",\"epoch\":2,\"mode\":\"limited\",\"ask_unlisted\":true,\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    try h.apply(second, 2000);
    var buf: [4096]u8 = undefined;
    var got: []const u8 = "";
    const th = try std.Thread.spawn(.{}, Program.run, .{ path, host.port, &buf, &got });
    th.join();
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    try testing.expect(h.shared.holds.spentYes(key, 1));
}

fn chargeWithId(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST /v1/charges HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\namz-sdk-invocation-id: 3f1c2a9e-0d4b-4c55-9a77-1b2c3d4e5f60\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
}

test "a request held with a long path is refused by no rule on another path, and by one on its own" {
    const long = "/v1/" ++ @as([1100]u8, @splat('a'));
    const holds = "{\"id\":\"ask-posts\",\"action\":\"hold\",\"host\":\"api.example.com\",\"method\":\"POST\"}";
    const no_admin = "{\"id\":\"no-admin\",\"action\":\"deny\",\"host\":\"api.example.com\",\"path_prefix\":\"/admin\"}";
    const no_v1 = "{\"id\":\"no-v1\",\"action\":\"deny\",\"host\":\"api.example.com\",\"path_prefix\":\"/v1/aaaa\"}";
    for ([_]bool{ false, true }) |denied| {
        const h = try Harness.create(ruledPolicy("1", ",\"rules\":[" ++ holds ++ "," ++ no_admin ++ "]"), null);
        defer h.destroy();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write("POST " ++ long ++ " HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 2\r\n\r\nhi");
        try waitParked(h, 1);
        // A path too long to keep is not decided while the request waits: it is once it is let go.
        if (denied) try h.apply(ruledPolicy("2", ",\"rule_version\":2,\"rules\":[" ++ holds ++ "," ++ no_v1 ++ "]"), 2000);
        _ = try h.shared.holds.answer(.{ .key = heldKey(h), .gen = 1, .answer = .once, .version = h.shared.holds.version });
        if (denied) {
            const refused = try t.program.message(&pb);
            try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403 "));
            try testing.expect(std.mem.find(u8, refused, "no-v1") != null);
            try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"secret-swapped\"") == null);
            continue;
        }
        try testing.expect(std.mem.endsWith(u8, try t.host.message(&hb), "\r\n\r\nhi"));
        try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "ok"));
    }
}

test "a host that does not begin its reply in time is told to the program and to the record" {
    const h = try Harness.create(ruledPolicy("1", ""), null);
    defer h.destroy();
    h.shared.timeouts.response_header_ms = 200;
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(request_k);
    try testing.expect((try t.host.message(&hb)).len > 0);
    const told = try t.program.message(&pb);
    try testing.expect(std.mem.startsWith(u8, told, "HTTP/1.1 504 "));
    try testing.expect(std.mem.find(u8, told, "Ravine forwarded this") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"reply-cut\",\"why\":\"no-reply-in-time\"") != null);
}

test "a request whose body stops half way is told to the record" {
    const h = try Harness.create(ruledPolicy("1", ""), null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 200;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write("POST /x HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 10\r\n\r\n01234");
    try testing.expect(try t.program.ended());
    try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"request-cut\",\"why\":\"nothing-moved-in-time\"") != null);
}

test "two requests with the same amz-sdk-invocation-id and other bodies are two asks: a yes for one never lets the other through" {
    const h = try Harness.create(ruledPolicy("1", hold_charges), null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const other_body = "{\"amount\":999}";
    const a = try TestConn.open(h, "api.example.com");
    defer a.close();
    const b = try TestConn.open(h, "api.example.com");
    defer b.close();
    try a.program.write(chargeWithId(charge_body));
    try waitParked(h, 1);
    try b.program.write(chargeWithId(other_body));
    try waitParked(h, 2);
    const key_a = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash(charge_body)).key;
    const key_b = hold.Fingerprint.ofRequest("api.example.com", 443, "POST", "/v1/charges", hold.bodyHash(other_body)).key;
    _ = try h.shared.holds.answer(.{ .key = key_a, .gen = 1, .answer = .once, .version = 1 });
    try testing.expect(std.mem.endsWith(u8, try a.host.message(&hb), charge_body));
    try a.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expect(std.mem.endsWith(u8, try a.program.message(&pb), "ok"));
    // The other body is still held on its own line: the request id joins nothing.
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
    try testing.expect(!h.shared.holds.spentYes(key_b, 1));
    _ = try h.shared.holds.answer(.{ .key = key_b, .gen = 1, .answer = .deny, .version = 1 });
    const refused = try b.program.message(&pb);
    try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403 "));
}

test "placeholders past those listed are counted in the record" {
    const secret_b =
        \\{"name":"b","computer":"c1","placeholder":"PH-b-0123456789abcdef","value":"VAL-b-0123456789abcdef","hosts":["api.example.com"],"places":["header:x-api-key"]}
    ;
    const h = try Harness.create("{\"computer\":\"c1\",\"epoch\":1," ++ two_hosts ++ ",\"secrets\":[" ++ secret_k ++ "," ++ secret_b ++ "]}", null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "other.example.com");
    defer t.close();
    const many = comptime many: {
        var text: []const u8 = "";
        for (0..swap.seen_max) |_| text = text ++ "PH-k-0123456789abcdef ";
        break :many text;
    };
    const got = try t.once("GET /a HTTP/1.1\r\nHost: other.example.com\r\nx-a: " ++ many ++ "\r\nx-b: PH-b-0123456789abcdef\r\n\r\n", &hb, &pb);
    try testing.expect(std.mem.find(u8, got.host, "PH-b-0123456789abcdef") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"placeholder-seen\",\"where\":\"head\",\"more\":1,") != null);
}

test "a lookup of a host a deny rule names is recorded with that rule and its words" {
    const h = try Harness.create(ruledPolicy("3", ",\"rules\":[{\"id\":\"no-noise\",\"action\":\"deny\",\"host\":\"noisy.example\",\"reason\":\"too chatty\"}]"), null);
    defer h.destroy();
    // The header, the question's name, its type A and its class.
    const query = "\x00\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" ++ "\x05noisy\x07example\x00" ++ "\x00\x01\x00\x01";
    var resolver = h.shared.resolver();
    var out: [dns.message_max]u8 = undefined;
    _ = resolver.answer(query, false, &out) orelse return error.NoAnswer;
    try testing.expect(std.mem.find(u8, try h.lines(), "\"answer\":\"denied\",\"rule\":\"no-noise\",\"reason\":\"too chatty\",\"rule_version\":3") != null);
}

test "an open computer's model call with a tool the provider runs goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once(call_with_tool, &hb, &pb);
    try testing.expect(std.mem.find(u8, got.host, "web_search_20250305") != null);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"tools\":\"run-at-the-provider\"") != null);
}

test "a model call that cannot be read is not sent, though it names a WebSocket" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nUpgrade: websocket\r\nContent-Length: 15\r\n\r\n{not valid json", &hb, &pb);
    try testing.expectEqual(@as(usize, 0), got.host.len);
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
}

fn modelGet(comptime headers: []const u8) []const u8 {
    return "GET /v1/models HTTP/1.1\r\nHost: api.anthropic.com\r\n" ++ headers ++ "\r\n";
}

test "a limited computer sends a model host no credential but its own" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const cases = [_]struct { request: []const u8, sent: bool }{
        .{ .request = modelGet("authorization: Bearer foreign-token-xyz\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer acct-7.renewed\r\n"), .sent = false },
        .{ .request = modelGet("cookie: session=foreign-cookie-xyz\r\n"), .sent = false },
        // A key in the query, as Gemini takes one, and the forms that would hide one.
        .{ .request = "GET /v1beta/models/gemini-x:generateContent?alt=sse&key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = "GET /v1/models?%6Bey=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = "GET /v1/models?$key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = "GET /v1/models?%24key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = "GET /v1/models?oauth_token=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = modelGet("cookie: __cf_bm=abc, sessionKey=foreign-cookie-xyz\r\n"), .sent = false },
        .{ .request = modelGet("cookie: a=PH-ant-0123456789abcd, sessionKey=foreign-cookie-xyz\r\n"), .sent = false },
        .{ .request = modelGet("x_api_key: foreign-token-xyz\r\n"), .sent = false },
        // A placeholder after other bytes is only the program's own on Authorization, after a
        // scheme that names no one.
        .{ .request = modelGet("x-api-key: sk-ant-api03-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("cookie: sessionKey=sk-ant-sid01-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Basic c2stQVRUQUNLRVI6UEgtYW50LTAxMjM0NTY3ODlhYmNk\r\n"), .sent = false },
        .{ .request = modelGet("authorization: sk-ant-api03-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer  extra PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer PH-ant-0123456789abcd\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Basic OlBILWFudC0wMTIzNDU2Nzg5YWJjZA==\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Basic eC1hY2Nlc3MtdG9rZW46UEgtYW50LTAxMjM0NTY3ODlhYmNk\r\n"), .sent = true },
        // A placeholder among other bytes is not the placeholder.
        .{ .request = modelGet("authorization: Bearer foreign-PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("x-api-key: PH-ant-0123456789abcd\r\n"), .sent = true },
        // The subscription of this computer, known by its account through each renewal.
        .{ .request = modelGet("authorization: Bearer acct-42.first\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Bearer acct-42.renewed\r\n"), .sent = true },
        // Cloudflare's bot-management cookies sign nobody in.
        .{ .request = modelGet("x-api-key: PH-ant-0123456789abcd\r\ncookie: __cf_bm=abc; cf_clearance=xyz\r\n"), .sent = true },
    };
    for (cases) |case| {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(case.request, &hb, &pb);
        try testing.expectEqual(case.sent, got.host.len > 0);
        try testing.expect(std.mem.startsWith(u8, got.program, if (case.sent) "HTTP/1.1 200 " else "HTTP/1.1 403 "));
    }
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"authorization\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"cookie\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"query\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"x-api-key\"") != null);
    // The record names where a credential was, never its bytes.
    for ([_][]const u8{ "foreign-token-xyz", "foreign-cookie-xyz", "acct-7", "acct-42", "VAL-ant", "AIzaFOREIGN" }) |bytes| {
        try testing.expect(std.mem.find(u8, lines, bytes) == null);
    }
}

test "an open computer's foreign credential on a model host goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once(modelGet("authorization: Bearer foreign-token-xyz\r\n"), &hb, &pb);
    try testing.expect(std.mem.find(u8, got.host, "Bearer foreign-token-xyz") != null);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"authorization\"") != null);
    try testing.expect(std.mem.find(u8, lines, "foreign-token-xyz") == null);
}

test "an open computer's key in the query of a model call goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once("GET /v1beta/models/gemini-x:generateContent?key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", &hb, &pb);
    try testing.expect(got.host.len > 0);
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"query\"") != null);
    try testing.expect(std.mem.find(u8, lines, "AIzaFOREIGN") == null);
}

test "a credential of the program's own on a host that is no model host goes on, and is recorded" {
    for ([_][]const u8{ "limited", "open" }) |mode| {
        const text = try std.fmt.allocPrint(testing.allocator, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"{s}\",\"allow\":[\"api.github.com\"],\"read\":[\"api.github.com\"],\"roots\":\"r\"}}", .{mode});
        defer testing.allocator.free(text);
        const h = try Harness.create(text, null);
        defer h.destroy();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.github.com");
        defer t.close();
        const got = try t.once("GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Bearer ghp_FOREIGN\r\n\r\n", &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "Bearer ghp_FOREIGN") != null);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
        const lines = try h.lines();
        try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"authorization\"") != null);
        try testing.expect(std.mem.find(u8, lines, "ghp_FOREIGN") == null);
    }
}

test "every older policy a connection still holds is searched in the record until it leaves" {
    // A, then B and C each applied while A's cut connection has not left: both give up, and a
    // line that connection writes is still searched for A's values.
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try t.once(request_k, &hb, &pb);
    // Its sockets out of the registry's reach, so a cut does not end it.
    const reg = &h.shared.policies.registry;
    reg.detach(&t.conn.entry, client_slot);
    reg.detach(&t.conn.entry, upstream_slot);
    try testing.expectError(error.TimedOut, h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[]}
    , 50));
    try testing.expectError(error.TimedOut, h.apply(
        \\{"computer":"c1","epoch":3,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[]}
    , 50));
    h.record.write("\"kind\":\"test\",\"echo\":\"{s}\"", .{"VAL-k-0123456789abcdef"});
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
    // Once it has left, A is let go.
    t.close();
    try h.shared.policies.sweep();
    try testing.expectEqual(@as(usize, 0), h.shared.policies.lingering.items.len);
}

test "an open computer records the address it dials as a fact, apart from the name claimed" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    // A name, none, and an address in place of one: the address dialed is the one the computer
    // asked for, whatever the hello says. A private one is refused, after it is recorded.
    const names = [_]?[]const u8{ "example.com", null, "10.1.2.3" };
    const wants = [_][]const u8{
        "\"host\":\"example.com\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
        "\"host\":\"\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
        "\"host\":\"\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
    };
    for (names, wants) |name, want| {
        var pair: [2]c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        defer _ = c.close(pair[1]);
        var hello: std.ArrayList(u8) = .empty;
        defer hello.deinit(testing.allocator);
        try clienthello.build(testing.allocator, &hello, .{ .server_name = name });
        try (Peer{ .fd = pair[1] }).write(hello.items);
        var conn: Connection = .{ .shared = h.shared, .id = 1, .client = .{ .fd = pair[0] }, .asked = net.Address.loopback(8443), .named = null, .port = 8443 };
        conn.run();
        conn.leave();
        try testing.expect(std.mem.find(u8, try h.lines(), want) != null);
    }
}

// ---- Handoffs over a Unix socket, end to end ---------------------------------------------------

/// A host on loopback: reads one request, its head ended by an empty line, and answers `ok`.
const MockHost = struct {
    fd: net.Fd = -1,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    connects: std.atomic.Value(u32) = .init(0),
    served: std.atomic.Value(u32) = .init(0),
    /// Whether it speaks TLS, as `new.example`.
    tls: ?*TlsRig = null,
    /// After its answer, it sends more for as long as the connection lasts.
    stream: bool = false,
    /// Its answer.
    says: []const u8 = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    /// Whether it answers the next request on the same connection, or closes after one.
    keeps: bool = false,
    /// What the last connection sent, up to the end of its request.
    got: [8192]u8 = undefined,
    got_len: usize = 0,
    thread: ?std.Thread = null,
    /// Its write end is closed on stop so accept and stream waits end immediately.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },

    fn start(m: *MockHost) !void {
        var pipe: [2]net.Fd = undefined;
        if (c.pipe(&pipe) != 0) return error.NoPipe;
        for (pipe) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        m.cancel_pipe = pipe;
        errdefer {
            for (&m.cancel_pipe) |*fd| {
                if (fd.* >= 0) {
                    net.close(fd.*);
                    fd.* = -1;
                }
            }
        }
        const listen_fd = try net.listenTcp(net.Address.loopback(0));
        m.fd = listen_fd;
        errdefer {
            if (m.fd >= 0) {
                net.close(m.fd);
                m.fd = -1;
            }
        }
        m.port = net.boundPort(m.fd);
        m.thread = try std.Thread.spawn(.{}, loop, .{m});
    }

    fn stop(m: *MockHost) void {
        m.stopping.store(true, .release);
        if (m.cancel_pipe[1] >= 0) {
            net.close(m.cancel_pipe[1]);
            m.cancel_pipe[1] = -1;
        }
        if (m.thread) |t| {
            t.join();
            m.thread = null;
        }
        if (m.cancel_pipe[0] >= 0) {
            net.close(m.cancel_pipe[0]);
            m.cancel_pipe[0] = -1;
        }
        if (m.fd >= 0) {
            net.close(m.fd);
            m.fd = -1;
        }
    }

    /// Reads one request up to the end of its head, or of its body when it keeps the connection, and
    /// answers it. False once the connection ends.
    fn answerOne(m: *MockHost, s: *net.Stream) bool {
        var n: usize = 0;
        while (n < m.got.len and std.mem.find(u8, m.got[0..n], "\r\n\r\n") == null) {
            const k = s.read(m.got[n..], 2000) catch break;
            if (k == 0) break;
            n += k;
        }
        if (m.keeps) {
            const e = std.mem.find(u8, m.got[0..n], "\r\n\r\n") orelse return false;
            const whole = e + 4 + (contentLength(m.got[0 .. e + 4]) catch return false);
            while (n < whole) {
                const k = s.read(m.got[n..], 2000) catch return false;
                if (k == 0) return false;
                n += k;
            }
        }
        m.got_len = n;
        s.writeAll(m.says, 2000) catch |err| switch (err) {
            error.Closed, error.TimedOut => return false,
        };
        return true;
    }

    fn loop(m: *MockHost) void {
        while (!m.stopping.load(.acquire)) {
            net.waitOr(m.fd, true, 50, m.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(m.fd) orelse continue;
            _ = m.connects.fetchAdd(1, .acq_rel);
            var s: net.Stream = .{ .fd = fd, .cancel = m.cancel_pipe[0] };
            if (m.tls) |rig| rig.asHost(&s, "new.example") catch {
                s.end(false);
                continue;
            };
            while (m.answerOne(&s) and m.keeps) {}
            // A reply that never ends, until the other side is gone.
            while (m.stream and !m.stopping.load(.acquire)) {
                s.writeAll("more", 2000) catch break;
                var pfd = [1]c.pollfd{.{ .fd = m.cancel_pipe[0], .events = c.POLL.IN, .revents = 0 }};
                if (c.poll(&pfd, 1, 5) > 0) break;
            }
            _ = m.served.fetchAdd(1, .acq_rel);
            s.end(false);
        }
    }
};

/// A path for a test's Unix socket, under the temporary directory.
pub fn testSocketPath(buf: []u8, tag: []const u8) ![]const u8 {
    const dir = if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp";
    var rnd: [4]u8 = undefined;
    net.entropy(&rnd);
    return std.fmt.bufPrint(buf, "{s}/ravine-{s}-{x}.sock", .{ dir, tag, std.mem.readInt(u32, &rnd, .little) });
}

/// Connects to the Unix socket at `path`.
pub fn connectUnix(path: []const u8) !net.Fd {
    var sa = std.mem.zeroes(c.sockaddr.un);
    sa.family = c.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.NoSocket;
    // A write after the other end closed returns an error and raises no signal.
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    if (c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.un)) != 0) {
        net.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

/// The network stack's handoff of a connection to `dst`: a PROXY v2 header, a TLS hello naming
/// `name`, and an HTTP request after it. Returns what came back, until the end.
fn handOff(path: []const u8, dst: net.Address, name: []const u8, buf: []u8) ![]const u8 {
    const fd = try handOffAndHold(path, dst, name);
    defer net.close(fd);
    return requestAfterHello(.{ .fd = fd }, buf);
}

/// Sends an HTTP request after a handoff's hello. Returns what came back, until the end.
fn requestAfterHello(p: Peer, buf: []u8) ![]const u8 {
    // The boundary can refuse on the hello alone and close before this write, which then fails.
    // Its answer is still there to read, and is what the caller judges.
    p.write("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n") catch |err| switch (err) {
        error.WriteFailed => {},
    };
    var n: usize = 0;
    while (n < buf.len) {
        const k = try p.readSome(buf[n..]);
        if (k == 0) break;
        n += k;
    }
    return buf[0..n];
}

/// Waits until the record holds `want`: a connection is recorded by its own thread as it ends.
fn waitRecorded(h: *Harness, want: []const u8) !void {
    const deadline = net.deadlineIn(5000);
    while (std.mem.find(u8, try h.lines(), want) == null) {
        _ = net.leftMs(deadline) catch return error.NotRecorded;
        var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
        _ = c.nanosleep(&ts, null);
    }
}

test "a handoff refused and closed before its request is sent still reads the refusal" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "early-close");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    var stopped = false;
    defer if (!stopped) l.stop();
    const fd = try handOffAndHold(path, net.Address.loopback(443), "example.com");
    defer net.close(fd);
    const denied = clienthello.alert(clienthello.alert_access_denied);
    // The alert has arrived, and is left to be read.
    var pfd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 5000));
    var peeked: [denied.len]u8 = undefined;
    try testing.expectEqual(@as(isize, denied.len), c.recv(fd, &peeked, peeked.len, c.MSG.PEEK));
    // `stop` returns once every connection has ended: the boundary's end is closed.
    l.stop();
    stopped = true;
    var buf: [64]u8 = undefined;
    try testing.expectEqualSlices(u8, &denied, try requestAfterHello(.{ .fd = fd }, &buf));
}

test "a connection handed over on the Unix socket reaches the host the computer asked for" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "handoff");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    // Only this user may connect.
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const st = net.statOf(@ptrCast(&path_z)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);

    // The hello and the request pass unread to the host, and its answer comes back.
    var buf: [4096]u8 = undefined;
    const back = try handOff(path, net.Address.loopback(host.port), "example.com", &buf);
    try testing.expect(std.mem.endsWith(u8, back, "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    try testing.expect(std.mem.endsWith(u8, host.got[0..host.got_len], "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"));
    try testing.expectEqual(@as(u8, 0x16), host.got[0]); // The hello came first, as sent.
    var want_buf: [128]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "\"host\":\"example.com\",\"address\":\"127.0.0.1:{d}\",\"way\":\"passed\"", .{host.port});
    try waitRecorded(h, want);

    // Without the test's way to reach loopback, the same handoff is refused before any dial.
    h.shared.dial = .{};
    const refused = try handOff(path, net.Address.loopback(host.port), "example.com", &buf);
    try testing.expectEqualSlices(u8, &clienthello.alert(clienthello.alert_access_denied), refused);
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

test "a limited computer's handoff reaches only an address Ravine resolved for the host its hello names" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["example.com","pypi.org"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "limited");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const dst = net.Address.loopback(host.port);
    var buf: [4096]u8 = undefined;
    const denied = clienthello.alert(clienthello.alert_access_denied);

    // An address Ravine never gave: refused, nothing dialed.
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "example.com", &buf));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"way\":\"refused\",\"why\":\"address-not-resolved-for-host\"") != null);
    // Ravine gave it for example.com: example.com reaches it, pypi.org, listed too, does not.
    h.shared.resolved.put(dst, "example.com", 60);
    try testing.expect(std.mem.endsWith(u8, try handOff(path, dst, "example.com", &buf), "\r\n\r\nok"));
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "pypi.org", &buf));
    // A host on no list: refused by the policy, whatever was resolved.
    h.shared.resolved.put(dst, "other.example", 60);
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "other.example", &buf));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

test "the Unix socket's path is bounded, a live socket and a file are left alone, a stale socket replaced" {
    var long: [net.unix_path_max + 1]u8 = @splat('a');
    long[0] = '/';
    try testing.expectError(error.PathTooLong, net.listenUnix(&long));
    try testing.expectError(error.PathTooLong, net.listenUnix(""));

    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "stale");
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&path_z);
    defer _ = c.unlink(pz);
    // A live socket: refused.
    const first = try net.listenUnix(path);
    try testing.expectError(error.InUse, net.listenUnix(path));
    // Closed, its file left behind: taken over.
    net.close(first.fd);
    const second = try net.listenUnix(path);
    second.close(path);
    try testing.expect(net.statOf(pz) == null);
    // A file that is no socket: left as it is.
    const f = c.open(pz, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
    try testing.expect(f >= 0);
    _ = c.write(f, "keep", 4);
    net.close(f);
    try testing.expectError(error.NotASocket, net.listenUnix(path));
    const st = net.statOf(pz) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 4), st.size);
}

test "what a host sends waits for its computer 64 KiB at a time, more than the 8 a Mac's Unix socket holds" {
    var host: MockHost = .{ .says = &@as([2 * read_max]u8, @splat('a')) };
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "room");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const fd = try handOffAndHold(path, net.Address.loopback(host.port), "example.com");
    defer net.close(fd);
    // As the network stack's end.
    const room: c_int = read_max;
    try testing.expectEqual(@as(c_int, 0), c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVBUF, &room, @sizeOf(c_int)));
    try (Peer{ .fd = fd }).write("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    const buf = try testing.allocator.alloc(u8, 2 * read_max);
    defer testing.allocator.free(buf);
    const deadline = net.deadlineIn(5000);
    var waits: usize = 0;
    while (waits < read_max / 2) {
        _ = net.leftMs(deadline) catch break;
        // Nothing is taken: what is there is what the boundary could write.
        waits = @intCast(@max(0, c.recv(fd, buf.ptr, buf.len, c.MSG.PEEK)));
        pauseMs(1);
    }
    try testing.expect(waits >= read_max / 2);
}

test "stopping the listener removes its own socket only, never one put in its place" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "replaced");
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&path_z);
    defer _ = c.unlink(pz);
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    // Another server's file now stands at the path.
    try testing.expectEqual(@as(c_int, 0), c.unlink(pz));
    const f = c.open(pz, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
    try testing.expect(f >= 0);
    net.close(f);
    l.stop();
    try testing.expect(net.statOf(pz) != null);
    // And a listener stopped while its own socket is still there removes it.
    try testing.expectEqual(@as(c_int, 0), c.unlink(pz));
    var l2: HandoffListener = undefined;
    try l2.start(h.shared, path, .{});
    l2.stop();
    try testing.expect(net.statOf(pz) == null);
}

/// The PROXY v2 header of a handoff to `dst`.
fn proxyHeader(dst: net.Address) [28]u8 {
    var head: [28]u8 = undefined;
    @memcpy(head[0..12], "\r\n\r\n\x00\r\nQUIT\n");
    head[12] = 0x21;
    head[13] = 0x11;
    std.mem.writeInt(u16, head[14..16], 12, .big);
    head[16..20].* = .{ 10, 0, 2, 15 };
    head[20..24].* = @bitCast(dst.ip);
    std.mem.writeInt(u16, head[24..26], 50000, .big);
    std.mem.writeInt(u16, head[26..28], dst.port, .big);
    return head;
}

test "stopping the listener cuts a connection that is still relaying, and returns at once" {
    var host: MockHost = .{ .stream = true };
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "cut");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    var stopped = false;
    defer if (!stopped) l.stop();

    const fd = try connectUnix(path);
    defer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(net.Address.loopback(host.port)));
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = "example.com" });
    try p.write(hello.items);
    try p.write("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    // The reply streams through the boundary.
    var buf: [4096]u8 = undefined;
    var got: usize = 0;
    while (std.mem.find(u8, buf[0..got], "moremore") == null) {
        const k = try p.readSome(buf[got..]);
        try testing.expect(k > 0);
        got = @min(got + k, buf.len - 64);
    }
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    const t0 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 2000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
    // The program's side has ended.
    while (true) {
        const k = try p.readSome(&buf);
        if (k == 0) break;
    }
}

test "past the listener's limit a connection is closed at once, and those served are cut on stop" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "cap");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{ .max_workers = 1 });
    var stopped = false;
    defer if (!stopped) l.stop();
    // The first says nothing: it holds the one worker, waiting for its header.
    const first = try connectUnix(path);
    defer net.close(first);
    const deadline = net.monotonicMs() + 2000;
    while (l.workers.active() < 1 and net.monotonicMs() < deadline) {
        var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    // The second is closed without a word, long before the first's header could time out.
    const second = try connectUnix(path);
    defer net.close(second);
    var buf: [64]u8 = undefined;
    const t0 = net.monotonicMs();
    try testing.expectEqual(@as(usize, 0), try (Peer{ .fd = second }).readSome(&buf));
    try testing.expect(net.monotonicMs() - t0 < 2000);
    // Stopping cuts the first, waiting for its header, at once.
    const t1 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t1 < 2000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
}

/// Roots for a test's real TLS client: this system's bundle.
fn testRoots() ?[:0]const u8 {
    for ([_][:0]const u8{ "/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt" }) |p| {
        if (net.statOf(p.ptr) != null) return p;
    }
    return null;
}

/// A handoff to `dst` naming `name`, left open: the program then says nothing more.
fn handOffAndHold(path: []const u8, dst: net.Address, name: []const u8) !net.Fd {
    const fd = try connectUnix(path);
    errdefer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(dst));
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = name });
    try p.write(hello.items);
    return fd;
}

test "stopping the listener cuts a connection waiting on its host's TLS handshake, at once" {
    // A host that takes the connection and never answers: the boundary waits in its handshake, or
    // for what it checks the host against.
    for ([_]bool{ true, false }) |has_roots| {
        errdefer std.debug.print("has its roots: {}\n", .{has_roots});
        try stopWhileInHandshake(has_roots);
    }
}

fn stopWhileInHandshake(has_roots: bool) !void {
    const silent = try net.listenTcp(net.Address.loopback(0));
    defer net.close(silent);
    const roots = testRoots() orelse return error.TestUnexpectedResult;
    var cfg_buf: [256]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"open\",\"read\":[\"example.com\"],\"roots\":\"{s}\"}}", .{roots});
    const h = try Harness.create(cfg, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var err: [200]u8 = undefined;
    h.shared.host_side = if (has_roots) .ready(tls.stls_ctx_new(0, roots.ptr, 0, &err, err.len) orelse return error.TestUnexpectedResult) else try .awaited();
    defer h.shared.host_side.deinit();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "tls");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    var stopped = false;
    defer if (!stopped) l.stop();
    const fd = try handOffAndHold(path, net.Address.loopback(net.boundPort(silent)), "example.com");
    defer net.close(fd);
    // Let it reach the host's handshake.
    for (0..250) |_| {
        if (l.workers.active() >= 1) break;
        var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    var settle: c.timespec = .{ .sec = 0, .nsec = 10_000_000 };
    _ = c.nanosleep(&settle, null);
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    const t0 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 1000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
}

test "listeners started together on one path: one wins, and no other takes its place" {
    const Racer = struct {
        path: []const u8,
        got: ?net.UnixListener = null,
        fn run(r: *@This()) void {
            r.got = net.listenUnix(r.path) catch null;
        }
    };
    const Batch = struct {
        rounds: usize,
        err: ?anyerror = null,

        fn run(b: *@This()) void {
            b.runInner() catch |err| {
                b.err = err;
            };
        }

        fn runInner(b: *@This()) !void {
            // Each batch uses its own directory so directory-level `flock` never contends across
            // batches while each round still races 8 listeners on one exact path.
            var rnd: [4]u8 = undefined;
            net.entropy(&rnd);
            const raw_base = if (c.getenv("ATELIER_TMP")) |d|
                std.mem.trimEnd(u8, std.mem.span(d), "/")
            else if (c.getenv("TMPDIR")) |d|
                std.mem.trimEnd(u8, std.mem.span(d), "/")
            else
                "/tmp";
            const base = if (raw_base.len > 0 and raw_base.len + "/ravine-race-00000000/s.sock".len < 104)
                raw_base
            else
                "/tmp";
            var dir_buf: [96]u8 = undefined;
            const dir = try std.mem.printSentinel(&dir_buf, "{s}/ravine-race-{x}", .{ base, std.mem.readInt(u32, &rnd, .little) }, 0);
            if (c.mkdir(dir.ptr, 0o700) != 0) return error.MkdirFailed;
            defer _ = c.rmdir(dir.ptr);
            var path_z: [129]u8 = undefined;
            const pz = try std.mem.printSentinel(&path_z, "{s}/s.sock", .{dir}, 0);
            const path: []const u8 = pz;
            defer _ = c.unlink(pz.ptr);

            for (0..b.rounds) |_| {
                var racers: [8]Racer = undefined;
                for (&racers) |*r| r.* = .{ .path = path };
                var threads: [8]std.Thread = undefined;
                var spawned: usize = 0;
                var closed = false;
                defer {
                    for (0..spawned) |i| threads[i].join();
                    if (!closed) {
                        for (racers) |r| if (r.got) |l| l.close(path);
                    }
                }
                for (&racers, &threads) |*r, *t| {
                    t.* = try std.Thread.spawn(.{}, Racer.run, .{r});
                    spawned += 1;
                }
                for (0..spawned) |i| threads[i].join();
                spawned = 0;
                var winners: usize = 0;
                const st = net.statOf(pz.ptr) orelse return error.TestUnexpectedResult;
                for (racers) |r| {
                    const l = r.got orelse continue;
                    winners += 1;
                    // The one that won is the socket at the path.
                    try testing.expect(l.dev == st.dev and l.ino == st.ino);
                }
                try testing.expectEqual(@as(usize, 1), winners);
                closed = true;
                for (racers) |r| if (r.got) |l| l.close(path);
                try testing.expect(net.statOf(pz.ptr) == null);
            }
        }
    };

    const batch_count = 6;
    var batches: [batch_count]Batch = undefined;
    var threads: [batch_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (0..spawned) |i| threads[i].join();
    for (0..batch_count) |i| {
        batches[i] = .{ .rounds = @as(usize, 30 / batch_count) };
        threads[i] = try std.Thread.spawn(.{}, Batch.run, .{&batches[i]});
        spawned += 1;
    }
    for (0..spawned) |i| threads[i].join();
    spawned = 0;
    for (batches) |b| {
        if (b.err) |err| return err;
    }
}

extern fn ravine_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

test "B4: open mode passes non-TLS TCP connections unread while limited mode refuses them" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "plain-open");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    const fd = try connectUnix(path);
    defer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(net.Address.loopback(host.port)));
    try p.write("GET /plain HTTP/1.1\r\nHost: example.com\r\n\r\n");
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const k = try p.readSome(buf[n..]);
        if (k == 0) break;
        n += k;
    }
    try testing.expect(std.mem.endsWith(u8, buf[0..n], "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    // The program is done too: the connection ends, and is recorded with what went each way.
    try testing.expectEqual(@as(c_int, 0), c.shutdown(fd, c.SHUT.WR));
    try waitRecorded(h, "\"way\":\"passed\"");

    // Narrow to limited: plain non-TLS TCP is refused.
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["example.com"],"roots":"r"}
    , 2000);
    const fd2 = try connectUnix(path);
    defer net.close(fd2);
    const p2: Peer = .{ .fd = fd2 };
    try p2.write(&proxyHeader(net.Address.loopback(host.port)));
    try p2.write("GET /plain HTTP/1.1\r\nHost: example.com\r\n\r\n");
    var buf2: [256]u8 = undefined;
    _ = try p2.readSome(&buf2);
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"no-tls-hello\"") != null);
}

/// `proxyHeader`, with `more` after the addresses, as the network stack adds what else it knows.
fn proxyHeaderWith(buf: []u8, dst: net.Address, more: []const u8) []const u8 {
    const head = proxyHeader(dst);
    @memcpy(buf[0..head.len], &head);
    @memcpy(buf[head.len..][0..more.len], more);
    std.mem.writeInt(u16, buf[14..16], @intCast(12 + more.len), .big);
    return buf[0 .. head.len + more.len];
}

test "a connection's line says the address it asked for, its port there and the number it began with" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "key");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    const asked = net.Address.loopback(host.port);
    // One of a kind nobody knows stands before the number, and one without it says no number.
    const unknown = "\x05\x00\x02ab";
    for ([_]struct { more: []const u8, says: []const u8 }{
        .{ .more = unknown ++ "\xe1\x00\x04\xfe\xdc\xba\x98", .says = "\"asked\":\"127.0.0.1:{d}\",\"sport\":50000,\"isn\":4275878552}" },
        .{ .more = unknown, .says = "\"asked\":\"127.0.0.1:{d}\",\"sport\":50000}" },
    }, 1..) |case, n| {
        const fd = try connectUnix(path);
        defer net.close(fd);
        const p: Peer = .{ .fd = fd };
        var head: [64]u8 = undefined;
        try p.write(proxyHeaderWith(&head, asked, case.more));
        try p.write("GET /plain HTTP/1.1\r\nHost: example.com\r\n\r\n");
        var buf: [4096]u8 = undefined;
        while (try p.readSome(&buf) != 0) {}
        _ = c.shutdown(fd, c.SHUT.WR);
        const ends = std.mem.find(u8, case.says, "{d}").?;
        var want: [128]u8 = undefined;
        try waitRecorded(h, try std.fmt.bufPrint(&want, "{s}{d}{s}", .{ case.says[0..ends], host.port, case.says[ends + 3 ..] }));
        try testing.expectEqual(@as(u32, @intCast(n)), host.served.load(.acquire));
    }
}

test "what the network stack adds to a handoff gives the number, or none, and never ends the connection" {
    const number = "\xe1\x00\x04\x00\x00\x00\x07";
    for ([_]struct { []const u8, ?u32 }{
        .{ "", null },
        .{ number, 7 },
        .{ "\x04\x00\x00" ++ number, 7 },
        // Of another length, cut short, or after one that is: no number.
        .{ "\xe1\x00\x03abc", null },
        .{ number[0..6], null },
        .{ "\xe1", null },
        .{ "\x05\xff\xffab" ++ number, null },
    }) |case| for ([_]bool{ false, true }) |six| {
        var pair: [2]net.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        defer for (pair) |fd| net.close(fd);
        var buf: [96]u8 = undefined;
        const head = if (six) six_head: {
            const four = proxyHeader(net.Address.loopback(443));
            @memcpy(buf[0..16], four[0..16]);
            buf[13] = 0x21;
            std.mem.writeInt(u16, buf[14..16], @intCast(36 + case[0].len), .big);
            @memset(buf[16..48], 0x20);
            @memcpy(buf[48..52], four[24..28]);
            @memcpy(buf[52..][0..case[0].len], case[0]);
            break :six_head buf[0 .. 52 + case[0].len];
        } else proxyHeaderWith(&buf, net.Address.loopback(443), case[0]);
        try (Peer{ .fd = pair[1] }).write(head);
        const got = readHandoff(pair[0], -1, 1000) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(case[1], got.isn);
        try testing.expectEqual(@as(u16, 50000), got.from_port);
        try testing.expectEqual(@as(u16, 443), got.address.port);
    };
}

test "B4: UDP and ICMP handoff notifications record denied-attempt facts" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "udp-icmp");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    for ([_]u8{ 0x12, 0x10 }) |proto| {
        const fd = try connectUnix(path);
        defer net.close(fd);
        var head = proxyHeader(.{ .ip = @bitCast([4]u8{ 93, 184, 216, 34 }), .port = if (proto == 0x12) 443 else 0 });
        head[13] = proto;
        try (Peer{ .fd = fd }).write(&head);
        var buf: [64]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try (Peer{ .fd = fd }).readSome(&buf));
    }
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"address\":\"93.184.216.34:443\",\"way\":\"refused\",\"why\":\"udp-refused\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"address\":\"93.184.216.34:0\",\"way\":\"refused\",\"why\":\"icmp-refused\"") != null);
}

test "denied TCP handoff notifications record refused private and outbound attempts" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.anthropic.com"],"roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "tcp-denied");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    const cases = [_]net.Address{
        .{ .ip = @bitCast([4]u8{ 169, 254, 169, 254 }), .port = 80 },
        .{ .ip = @bitCast([4]u8{ 192, 168, 1, 1 }), .port = 80 },
        .{ .ip = @bitCast([4]u8{ 93, 184, 216, 34 }), .port = 443 },
    };
    for (cases) |addr| {
        const fd = try connectUnix(path);
        defer net.close(fd);
        var head = proxyHeader(addr);
        head[12] = 0x20; // PROXY v2 LOCAL: header-only denied TCP notification
        try (Peer{ .fd = fd }).write(&head);
        var buf: [64]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try (Peer{ .fd = fd }).readSome(&buf));
    }
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"address\":\"169.254.169.254:80\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"address\":\"192.168.1.1:80\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"address\":\"93.184.216.34:443\",\"way\":\"refused\",\"why\":\"outbound-denied\"") != null);
}

/// The lines, one of a refusal or of a gap, that a denied try at 192.168.1.1 leaves while a program
/// holds `held` connections of a listener that serves 8.
fn linesOfDeniedWhile(held: usize) !usize {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.anthropic.com"],"roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "tcp-full");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{ .max_workers = 8 });
    defer l.stop();
    var fds: [8]net.Fd = @splat(-1);
    defer for (fds) |fd| if (fd >= 0) net.close(fd);
    // Connections to a public address that say nothing yet: they need no host of the list.
    for (fds[0..held]) |*fd| {
        fd.* = try connectUnix(path);
        const head = proxyHeader(.{ .ip = @bitCast([4]u8{ 1, 1, 1, 1 }), .port = 443 });
        try (Peer{ .fd = fd.* }).write(&head);
    }
    const deadline = net.deadlineIn(5000);
    while (l.workers.active() < held) {
        _ = try net.leftMs(deadline);
        var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    const fd = try connectUnix(path);
    defer net.close(fd);
    var head = proxyHeader(.{ .ip = @bitCast([4]u8{ 192, 168, 1, 1 }), .port = 80 });
    head[12] = 0x20; // PROXY v2 LOCAL: header-only denied TCP notification
    // One not served is closed, perhaps before it is written: its end is waited for either way.
    var buf: [64]u8 = undefined;
    if ((Peer{ .fd = fd }).write(&head)) |_| {
        if ((Peer{ .fd = fd }).readSome(&buf)) |n| try testing.expectEqual(@as(usize, 0), n) else |_| try testing.expectEqual(@as(usize, 8), held);
    } else |_| try testing.expectEqual(@as(usize, 8), held);
    const lines = try h.lines();
    return std.mem.count(u8, lines, "\"address\":\"192.168.1.1:80\",\"way\":\"refused\"") + std.mem.count(u8, lines, "\"kind\":\"gap\"");
}

test "a denied try leaves a line, or a gap when a program holds every connection served at once" {
    try testing.expectEqual(@as(usize, 1), try linesOfDeniedWhile(7));
    try testing.expectEqual(@as(usize, 1), try linesOfDeniedWhile(8));
}

test "a connection handed over to a placeholder waits for your answer, and only the name it was given for may use it" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    var cfg_buf: [512]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"limited\",\"ask_unlisted\":true,\"allow\":[\"listed.example\"],\"roots\":\"r\",\"resolve\":[{{\"host\":\"new.example\",\"address\":\"127.0.0.1:{d}\"}}]}}", .{host.port});
    const h = try Harness.create(cfg, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "placeholder");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const dst = placeholders.address(h.shared.placeholders.give("new.example").?, 443);
    var buf: [4096]u8 = undefined;

    // Another name on it, listed or not, is refused at once: nothing is held, nothing dialed.
    const denied = clienthello.alert(clienthello.alert_access_denied);
    for ([_][]const u8{ "other.example", "listed.example" }) |name| {
        try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, name, &buf));
    }
    var addr_buf: [64]u8 = undefined;
    var want_buf: [256]u8 = undefined;
    for ([_][]const u8{ "other.example", "listed.example" }) |name| {
        const want = try std.fmt.bufPrint(&want_buf, "\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"refused\",\"why\":\"address-not-resolved-for-host\"", .{ name, dst.written(&addr_buf) });
        try testing.expect(std.mem.find(u8, try h.lines(), want) != null);
    }
    try testing.expectEqual(@as(usize, 0), h.shared.holds.counts().parked);

    const Program = struct {
        fn run(p: []const u8, a: net.Address, out: *[4096]u8, got: *[]const u8) void {
            got.* = handOff(p, a, "new.example", out) catch "";
        }
    };
    var got: []const u8 = "";
    const th = try std.Thread.spawn(.{}, Program.run, .{ path, dst, &buf, &got });
    try waitParked(h, 1);
    try testing.expectEqual(@as(u32, 0), host.served.load(.acquire));
    const key = hold.Fingerprint.ofConnection("new.example", 443).key;
    try testing.expectEqual(hold.Table.Applied.applied, try h.shared.holds.answer(.{ .key = key, .gen = 1, .answer = .once, .version = 1 }));
    th.join();
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

test "an address of the placeholder range is refused before any hello in an open computer, and recorded with no name in a limited one" {
    const dst: net.Address = .{ .ip = @bitCast([4]u8{ 198, 18, 0, 1 }), .port = 443 };
    var buf: [64]u8 = undefined;
    var path_buf: [128]u8 = undefined;
    {
        const h = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
        , null);
        defer h.destroy();
        const path = try testSocketPath(&path_buf, "range-open");
        var l: HandoffListener = undefined;
        try l.start(h.shared, path, .{});
        defer l.stop();
        const fd = try connectUnix(path);
        defer net.close(fd);
        const p: Peer = .{ .fd = fd };
        // Its header alone, no byte after it: the end comes without waiting for one.
        try p.write(&proxyHeader(dst));
        try testing.expectEqual(@as(usize, 0), try p.readSome(&buf));
        try testing.expect(std.mem.find(u8, try h.lines(), "\"host\":\"\",\"address\":\"198.18.0.1:443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"") != null);
    }
    {
        const h = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","ask_unlisted":true,"roots":"r"}
        , null);
        defer h.destroy();
        const path = try testSocketPath(&path_buf, "range-limited");
        var l: HandoffListener = undefined;
        try l.start(h.shared, path, .{});
        defer l.stop();
        const fd = try connectUnix(path);
        defer net.close(fd);
        const p: Peer = .{ .fd = fd };
        try p.write(&proxyHeader(dst));
        try p.write("GET / HTTP/1.1\r\nHost: new.example\r\n\r\n");
        _ = try p.readSome(&buf);
        try testing.expect(std.mem.find(u8, try h.lines(), "\"host\":\"\",\"address\":\"198.18.0.1:443\",\"way\":\"refused\",\"why\":\"no-tls-hello\"") != null);
        try testing.expectEqual(@as(usize, 0), h.shared.holds.counts().parked);
    }
}

test "B20h: an open computer's unparseable model request fails closed before reaching the host" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const bad = modelCall("{not valid json");
    const got = try t.once(bad, &hb, &pb);
    try testing.expectEqual(@as(usize, 0), got.host.len);
    try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 ") or std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"model-call-not-read\"") != null);
}

test "a program that refuses a computer's authority once it ended is recorded with that reason and the way out" {
    for ([_]i64{ authority_days - 1, authority_days + 1 }) |days_up| {
        errdefer std.debug.print("day {d}\n", .{days_up});
        var r: ReadRig = undefined;
        try r.startAfter(read_new, true, days_up);
        defer r.stop();
        const shaken = r.tls.program(r.path, r.host.port);
        if (days_up < authority_days) {
            var p = try shaken;
            p.end(false);
            continue;
        }
        try testing.expectError(error.Closed, shaken);
        try waitRecorded(r.h, "\"kind\":\"handshake-failed\"");
        try testing.expectEqualStrings("authority-ended-restart-the-computer", whyIn(try r.h.lines(), "handshake-failed"));
    }
}

test "B19: a computer's authority lasts ten years from its start, and a host's certificate two weeks" {
    const roots = testRoots() orelse return error.TestUnexpectedResult;
    var cfg_buf: [256]u8 = undefined;
    const cfg_text = try std.fmt.bufPrint(&cfg_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"open\",\"roots\":\"{s}\"}}", .{roots});
    const cfg = try config.parse(testing.allocator, cfg_text);
    var log: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&log));
    defer _ = c.close(log[0]);
    defer _ = c.close(log[1]);
    var record: rec.Record = .{ .fd = log[1], .gpa = testing.allocator, .computer = "c1" };
    const shared = try Shared.init(testing.allocator, cfg, &record, @splat(7));
    defer {
        tls.stls_ctx_free(shared.server_ctx);
        shared.host_side.deinit();
        shared.authority.deinit(testing.allocator);
        shared.policies.deinit();
        testing.allocator.destroy(shared);
    }
    const parsed = try std.crypto.Certificate.parse(.{ .buffer = shared.authority.cert, .index = 0 });
    const span_days = @divTrunc(parsed.validity.not_after - parsed.validity.not_before, 24 * 60 * 60);
    // From the day before the computer started.
    try testing.expectEqual(3650 + 1, span_days);
    try testing.expectEqual(14, leaf_days);
}

test "B19: WebSocket permessage-deflate is decoded in place, never stripped, secret leaks cut, unknown extensions refused" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;

    // 1. Unknown WebSocket extension is refused before reaching the host.
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        const req =
            "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Extensions: x-unknown-ext\r\n\r\n";
        const got = try t.once(req, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"unknown-websocket-extension\"") != null);
    }

    // 2. permessage-deflate is NOT stripped; clean compressed frames pass intact; compressed secret leaks are cut before reaching the client.
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        const req =
            "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n";
        try t.program.write(req);
        const at_host = try t.host.message(&hb);
        // Header preserved, NOT stripped!
        try testing.expect(std.mem.find(u8, at_host, "Sec-WebSocket-Extensions: permessage-deflate") != null);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n");
        const upgrade_reply = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, upgrade_reply, "HTTP/1.1 101 "));

        // Clean compressed message passes intact.
        var comp_clean: [256]u8 = undefined;
        const clean_plain = "hello hello hello clean websocket payload";
        const clean_len = ravine_bench_compress(3, clean_plain.ptr, clean_plain.len, &comp_clean, comp_clean.len, 0);
        try testing.expect(clean_len > 0);
        var clean_frame: std.ArrayList(u8) = .empty;
        defer clean_frame.deinit(testing.allocator);
        try ws.writeFrame(&clean_frame, testing.allocator, .text, true, true, null, comp_clean[0..clean_len]);
        try t.host.write(clean_frame.items);
        const got_clean = try t.program.readSome(&pb);
        try testing.expectEqualSlices(u8, clean_frame.items, pb[0..got_clean]);

        // Compressed message carrying the secret value (Huffman-compressed so raw bytes do not contain plaintext) is cut before any byte reaches the program.
        var comp_leak: [256]u8 = undefined;
        const leak_plain = "echo: VAL-k-0123456789abcdef VAL-k-0123456789abcdef";
        const leak_len = ravine_bench_compress(3, leak_plain.ptr, leak_plain.len, &comp_leak, comp_leak.len, 0);
        try testing.expect(leak_len > 0);
        try testing.expect(std.mem.find(u8, comp_leak[0..leak_len], "VAL-k-0123456789abcdef") == null);
        var leak_frame: std.ArrayList(u8) = .empty;
        defer leak_frame.deinit(testing.allocator);
        try ws.writeFrame(&leak_frame, testing.allocator, .text, true, true, null, comp_leak[0..leak_len]);
        try t.host.write(leak_frame.items);
        const got_after = try t.program.readSome(&pb);
        try testing.expectEqual(@as(usize, 0), got_after);
        try testing.expect(std.mem.find(u8, try h.lines(), "value-in-a-compressed-websocket") != null);
        try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
    }
}

test "a 101 reply that does not confirm WebSocket upgrade is cut instead of relayed" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();

    const valid_req = "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n";

    // Case 1: 101 confirming a different protocol (h2c) is cut.
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        try t.program.write(valid_req);
        try testing.expect((try t.host.message(&hb)).len > 0);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n");
        try testing.expectEqual(@as(usize, 0), (try t.program.message(&pb)).len);
        try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"upgrade-not-read\"") != null);
    }

    // Case 2: 101 missing Connection: upgrade, wrong Sec-WebSocket-Accept, carrying Content-Length,
    // or selecting an empty/malformed/unoffered Sec-WebSocket-Protocol is cut.
    const bad_101s = [_][]const u8{
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: unoffered\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: \r\n\r\n",
    };
    for (bad_101s) |bad_101| {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        try t.program.write(valid_req);
        try testing.expect((try t.host.message(&hb)).len > 0);
        try t.host.write(bad_101);
        try testing.expectEqual(@as(usize, 0), (try t.program.message(&pb)).len);
    }

    // Case 3: POST with Upgrade: websocket is not a WebSocket upgrade; a 101 reply is cut.
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        try t.program.write("POST /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n");
        try testing.expect((try t.host.message(&hb)).len > 0);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n");
        try testing.expectEqual(@as(usize, 0), (try t.program.message(&pb)).len);
    }

    // Case 4: An early 101 while the request body is still uploading is cut (never switches mid-body).
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nContent-Length: 10\r\n\r\n12345");
        try testing.expect((try t.host.readSome(&hb)) > 0);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n");
        try testing.expectEqual(@as(usize, 0), (try t.program.message(&pb)).len);
    }

    // Case 5: If redaction mutates an offered Sec-WebSocket-Protocol on a 101 reply, searchHead cuts it.
    {
        const hs = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}",
            null,
        );
        defer hs.destroy();
        const t = try TestConn.open(hs, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat, VAL-k-0123456789abcdef\r\n\r\n");
        try testing.expect((try t.host.message(&hb)).len > 0);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: VAL-k-0123456789abcdef\r\n\r\n");
        try testing.expectEqual(@as(usize, 0), (try t.program.message(&pb)).len);
        try testing.expect(std.mem.find(u8, try hs.lines(), "\"why\":\"value-in-the-framing\"") != null);
    }

    // Case 6: On a limited model host, even an incomplete WebSocket upgrade attempt is refused 403 before forwarding.
    {
        const hm = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"model_hosts":["api.example.com"],"roots":"r"}
        , null);
        defer hm.destroy();
        const t = try TestConn.open(hm, "api.example.com");
        defer t.close();
        var pb: [4096]u8 = undefined;
        try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n");
        const reply = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 403 Forbidden\r\n"));
        try testing.expect(std.mem.find(u8, try hm.lines(), "\"why\":\"websocket-not-read-before-sending\"") != null);
    }

    // Case 7: Valid RFC 6455 handshake with >512B subprotocol offer confirmed by matching 101 relays frames.
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const long_offer: [600]u8 = @splat('p');
        try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: " ++ long_offer ++ ", realtime\r\n\r\n");
        try testing.expect((try t.host.message(&hb)).len > 0);
        try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: realtime\r\n\r\n");
        const reply = try t.program.readSome(&pb);
        try testing.expect(std.mem.startsWith(u8, pb[0..reply], "HTTP/1.1 101 Switching Protocols\r\n"));
        // Unmasked text frame from host ("hi"): 0x81, 0x02, 'h', 'i'.
        try t.host.write(&.{ 0x81, 0x02, 'h', 'i' });
        const frame = try t.program.readSome(&pb);
        try testing.expectEqualStrings(&[_]u8{ 0x81, 0x02, 'h', 'i' }, pb[0..frame]);
    }

    // Case 8: Duplicate Sec-WebSocket-Protocol offers in request are refused 400 before forwarding (RFC 6455 section 4.1).
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var pb: [4096]u8 = undefined;
        try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat, chat\r\n\r\n");
        const reply = try t.program.message(&pb);
        try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 400 Bad Request\r\n"));
        try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"bad-websocket-protocol\"") != null);
    }
}

test "leaf certificate cache stays bounded and frees rotated certificates in place" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    const seed: [32]u8 = @splat(0x42);
    const now = @divTrunc(net.nowMs(), 1000);
    h.shared.authority = try mint.Authority.create(testing.allocator, seed, "Ravine test CA", now, 3650);
    defer h.shared.authority.deinit(testing.allocator);
    h.shared.leaf_key = try mint.KeyPair.generateDeterministic(@splat(0x24));
    h.shared.leaves_cap = 3;

    var buf1: [leaf_der_max]u8 = undefined;
    var buf2: [leaf_der_max]u8 = undefined;

    // Rotating an expired certificate replaces it in place without growing the list.
    const first = try h.shared.leafFor("rotate.example.com", &buf1);
    try testing.expect(first.len > 0);
    try testing.expectEqual(@as(usize, 1), h.shared.leaves.items.len);
    h.shared.leaves.items[0].made = now - (leaf_used_days + 1) * 86400;
    const rotated = try h.shared.leafFor("rotate.example.com", &buf2);
    try testing.expect(rotated.len > 0);
    try testing.expect(!std.mem.eql(u8, first, rotated));
    try testing.expectEqual(@as(usize, 1), h.shared.leaves.items.len);

    // Wall-clock rollback past the NotBefore safety margin also re-mints in place.
    h.shared.leaves.items[0].made = now + 2 * 86400;
    const rolled_back = try h.shared.leafFor("rotate.example.com", &buf1);
    try testing.expect(rolled_back.len > 0);
    try testing.expect(!std.mem.eql(u8, rotated, rolled_back));
    try testing.expectEqual(@as(usize, 1), h.shared.leaves.items.len);

    // LRU eviction past leaves_cap keeps recently used hosts and evicts the oldest.
    _ = try h.shared.leafFor("b.example.com", &buf1);
    _ = try h.shared.leafFor("c.example.com", &buf1);
    try testing.expectEqual(@as(usize, 3), h.shared.leaves.items.len);
    // Touch rotate.example.com so b.example.com becomes least recently used.
    _ = try h.shared.leafFor("rotate.example.com", &buf1);
    _ = try h.shared.leafFor("d.example.com", &buf1);
    try testing.expectEqual(@as(usize, 3), h.shared.leaves.items.len);
    var saw_b = false;
    var saw_rotate = false;
    var saw_d = false;
    for (h.shared.leaves.items) |leaf| {
        if (std.mem.eql(u8, leaf.host, "b.example.com")) saw_b = true;
        if (std.mem.eql(u8, leaf.host, "rotate.example.com")) saw_rotate = true;
        if (std.mem.eql(u8, leaf.host, "d.example.com")) saw_d = true;
    }
    try testing.expect(!saw_b);
    try testing.expect(saw_rotate);
    try testing.expect(saw_d);

    // Concurrent lookups and evictions across threads never leak or exceed leaves_cap.
    const Worker = struct {
        shared: *Shared,
        id: usize,
        ok: bool = false,
        fn run(w: *@This()) void {
            var der_buf: [leaf_der_max]u8 = undefined;
            var name_buf: [64]u8 = undefined;
            for (0..8) |i| {
                const name = std.fmt.bufPrint(&name_buf, "h{d}.example.com", .{(w.id + i) % 6}) catch return;
                const der = w.shared.leafFor(name, &der_buf) catch return;
                if (der.len == 0) return;
            }
            w.ok = true;
        }
    };
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, &threads, 0..) |*w, *th, idx| {
        w.* = .{ .shared = h.shared, .id = idx };
        th.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |th| th.join();
    for (workers) |w| try testing.expect(w.ok);
    try testing.expect(h.shared.leaves.items.len <= h.shared.leaves_cap);
}

test "handoff header enforces one monotonic total deadline across slow trickle" {
    var pair: [2]net.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    try net.setNonBlocking(pair[0]);
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = c.setsockopt(pair[1], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const hdr = proxyHeader(net.Address.loopback(443));
    const Trickle = struct {
        fd: net.Fd,
        bytes: [28]u8,
        stop: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            defer net.close(self.fd);
            for (self.bytes) |b| {
                if (self.stop.load(.acquire)) return;
                var ts: c.timespec = .{ .sec = 0, .nsec = 8_000_000 };
                _ = c.nanosleep(&ts, null);
                if (self.stop.load(.acquire)) return;
                const rc = c.send(self.fd, &b, 1, if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0);
                if (rc <= 0) return;
            }
        }
    };
    var trick: Trickle = .{ .bytes = hdr, .fd = pair[1] };
    const th = try std.Thread.spawn(.{}, Trickle.run, .{&trick});
    var fd0_open = true;
    defer {
        trick.stop.store(true, .release);
        if (fd0_open) net.close(pair[0]);
        th.join();
    }
    const t0 = net.monotonicMs();
    const got = readHandoff(pair[0], -1, 70);
    const elapsed = net.monotonicMs() - t0;
    trick.stop.store(true, .release);
    net.close(pair[0]);
    fd0_open = false;
    try testing.expect(got == null);
    try testing.expect(elapsed < 450);
}

test "CONNECT handshake enforces one monotonic total deadline across slow trickle" {
    var pair: [2]net.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    try net.setNonBlocking(pair[0]);
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = c.setsockopt(pair[1], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n";
    const Trickle = struct {
        fd: net.Fd,
        bytes: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            defer net.close(self.fd);
            for (self.bytes) |b| {
                if (self.stop.load(.acquire)) return;
                var ts: c.timespec = .{ .sec = 0, .nsec = 6_000_000 };
                _ = c.nanosleep(&ts, null);
                if (self.stop.load(.acquire)) return;
                const rc = c.send(self.fd, &b, 1, if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0);
                if (rc <= 0) return;
            }
        }
    };
    var trick: Trickle = .{ .fd = pair[1], .bytes = req };
    const th = try std.Thread.spawn(.{}, Trickle.run, .{&trick});
    var fd0_open = true;
    defer {
        trick.stop.store(true, .release);
        if (fd0_open) net.close(pair[0]);
        th.join();
    }
    var name_buf: [256]u8 = undefined;
    var port: u16 = 0;
    const t0 = net.monotonicMs();
    const got = readConnect(pair[0], &name_buf, &port, -1, 70);
    const elapsed = net.monotonicMs() - t0;
    trick.stop.store(true, .release);
    net.close(pair[0]);
    fd0_open = false;
    try testing.expect(got == null);
    try testing.expect(elapsed < 450);
}

test "client hello peek enforces one monotonic total deadline across slow trickle" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts.handshake_ms = 70;
    var pair: [2]net.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    try net.setNonBlocking(pair[0]);
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = c.setsockopt(pair[1], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = "slow.example.com" });

    const Server = struct {
        shared: *Shared,
        fd: net.Fd,
        fn run(s: *@This()) void {
            var conn: Connection = .{ .shared = s.shared, .id = s.shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = s.fd }, .asked = null, .named = null, .port = 443 };
            conn.run();
            conn.leave();
        }
    };
    var srv: Server = .{ .shared = h.shared, .fd = pair[0] };
    const t0 = net.monotonicMs();
    const th = try std.Thread.spawn(.{}, Server.run, .{&srv});
    var joined = false;
    defer {
        net.close(pair[1]);
        if (!joined) th.join();
    }
    for (hello.items) |b| {
        var ts: c.timespec = .{ .sec = 0, .nsec = 6_000_000 };
        _ = c.nanosleep(&ts, null);
        const rc = c.send(pair[1], &b, 1, if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0);
        if (rc <= 0) break;
    }
    var pb: [64]u8 = undefined;
    _ = (Peer{ .fd = pair[1] }).readSome(&pb) catch 0;
    th.join();
    joined = true;
    const elapsed = net.monotonicMs() - t0;
    try testing.expect(elapsed < 450);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"no-hello-in-time\"") != null);
}

test "request head times out under request_head_ms even when idle_ms is longer and bytes trickle" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts = .{ .request_head_ms = 70, .idle_ms = 500, .response_header_ms = 500 };
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();

    const t0 = net.monotonicMs();
    try t.program.write("GET /slowloris HTTP/1.1\r\nHost: api.example.com\r\n");
    var sent_all = true;
    for (0..12) |_| {
        var ts: c.timespec = .{ .sec = 0, .nsec = 15_000_000 };
        _ = c.nanosleep(&ts, null);
        const line = "X-Pad: a\r\n";
        const flags: c_int = if (@hasDecl(c.MSG, "NOSIGPIPE")) 0 else if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
        const rc = c.send(t.program.fd, line.ptr, line.len, flags);
        if (rc <= 0) {
            sent_all = false;
            break;
        }
    }
    var pb: [64]u8 = undefined;
    const got = try t.program.readSome(&pb);
    const elapsed = net.monotonicMs() - t0;
    try testing.expectEqual(@as(usize, 0), got);
    try testing.expect(!sent_all or elapsed < 450);
}

test "keep-alive connection waits up to idle_ms between requests even when request_head_ms is shorter" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts = .{ .request_head_ms = 120, .idle_ms = 600, .response_header_ms = 600 };
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();

    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    try t.program.write("GET /first HTTP/1.1\r\nHost: api.example.com\r\n\r\n");
    _ = try t.host.message(&hb);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n1");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "\r\n\r\n1"));

    // Pause longer than request_head_ms (120ms) but well within idle_ms (600ms).
    var ts: c.timespec = .{ .sec = 0, .nsec = 200_000_000 };
    _ = c.nanosleep(&ts, null);

    try t.program.write("GET /second HTTP/1.1\r\nHost: api.example.com\r\n\r\n");
    _ = try t.host.message(&hb);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n2");
    try testing.expect(std.mem.endsWith(u8, try t.program.message(&pb), "\r\n\r\n2"));
}

test "slow upstream reply header succeeds within response_header_ms even when it exceeds idle_ms" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts = .{ .request_head_ms = 200, .idle_ms = 40, .response_header_ms = 400 };
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();

    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    try t.program.write("GET /slow-llm HTTP/1.1\r\nHost: api.example.com\r\n\r\n");
    _ = try t.host.message(&hb);
    // Delay longer than idle_ms (40ms) but well within response_header_ms (400ms).
    var ts: c.timespec = .{ .sec = 0, .nsec = 90_000_000 };
    _ = c.nanosleep(&ts, null);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const got = try t.program.message(&pb);
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\nok"));
}

test "a reply's content the search cannot hold is not read, and is said not read" {
    const value = "0123456789abcdefghijklmnopqrstuvwxyz";
    const mask_: [value.len]u8 = @splat('-');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try redact.Set.init(testing.allocator, &secrets, .{ .mode = .runs, .window = 8 });
    defer set.deinit(testing.allocator);
    // A search that holds less than one piece the body hands it.
    var r = try redact.Redactor.init(testing.allocator, &set, 64);
    defer r.deinit(testing.allocator);
    var reader: model.MaybeReader = .{ .reader = FakeDecoders.open(undefined, .{ .format = 1, .name = "messages" }, .request, .json, undefined) orelse return error.OutOfMemory };
    defer reader.release();
    var body: RedactedBody = .of(&r, &reader);
    const content: [RedactedBody.piece_max]u8 = @splat('a');
    body.plain(&content);
    body.finish();
    try testing.expectEqual(@as(u64, 1), reader.not_given);
}

test "keep-alive connection scrubs held asks with newly attached secrets after reload detaches old secret" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com","other.example.com"],"read":["api.example.com"],"roots":"r","rules":[{"id":"hold-post","action":"hold","host":"api.example.com","method":"POST"}],"secrets":[
    ++ secret_k_elsewhere ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const first = try t.once("GET /ping HTTP/1.1\r\nHost: api.example.com\r\n\r\n", &hb, &pb);
    try testing.expect(std.mem.endsWith(u8, first.program, "ok"));

    // Reload detaches secret_k_elsewhere (triggering wipeDetached on epoch 1's Applied) and attaches
    // a new secret on another host, while the keep-alive connection to api.example.com stays live!
    const new_secret =
        \\{"name":"fresh","computer":"c1","placeholder":"PH-fresh-0123456789ab","value":"VAL-fresh-secret-99999","hosts":["third.example.com"],"places":["header:x-api-key"]}
    ;
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","allow":["api.example.com","third.example.com"],"read":["api.example.com"],"roots":"r","rules":[{"id":"hold-post","action":"hold","host":"api.example.com","method":"POST"}],"secrets":[
    ++ new_secret ++ "]}", 2000);

    // Send a held POST whose query carries the newly attached secret value on the existing keep-alive conn.
    try t.program.write("POST /leak?q=VAL-fresh-secret-99999 HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 0\r\n\r\n");
    var waited: usize = 0;
    while (h.shared.holds.counts().parked == 0 and waited < 200) : (waited += 1) {
        var ts: c.timespec = .{ .sec = 0, .nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expectEqual(@as(usize, 1), h.shared.holds.counts().parked);
    h.shared.holds.endAll();
    _ = try t.program.message(&pb);
    const log_lines = try h.lines();
    try testing.expect(std.mem.find(u8, log_lines, "\"kind\":\"held\"") != null);
    try testing.expect(std.mem.find(u8, log_lines, "VAL-fresh-secret") == null);
}

test "HostFrames passes >128 KiB compressed WebSocket frame with attached secret and preserves mixed order" {
    const gpa = testing.allocator;
    const val = "VAL-ws-big-0123456789abcdef";
    const mask_: [val.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = val, .mask = &mask_ }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    var red = try redact.Redactor.init(gpa, &set, read_max);
    defer red.deinit(gpa);

    // Build 220 KiB of pseudo-random ASCII so the compressed frame itself (~135 KiB) exceeds r.buf (~90 KiB).
    const plain = try gpa.alloc(u8, 220 * 1024);
    defer gpa.free(plain);
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    for (plain) |*b| b.* = 'a' + prng.random().uintLessThan(u8, 26);
    const comp_buf = try gpa.alloc(u8, plain.len + 1024);
    defer gpa.free(comp_buf);
    const comp_len = ravine_bench_compress(3, plain.ptr, plain.len, comp_buf.ptr, comp_buf.len, 0);
    try testing.expect(comp_len > red.buf.len);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    // Uncompressed frame followed immediately by >90 KiB compressed frame in the same feed() call.
    try ws.writeFrame(&wire, gpa, .text, true, false, null, "first-plain-msg");
    const after_first = wire.items.len;
    try ws.writeFrame(&wire, gpa, .text, true, true, null, comp_buf[0..comp_len]);
    try expected.appendSlice(gpa, wire.items);
    _ = after_first;

    var frames: HostFrames = .{
        .r = &red,
        .set = &set,
        .gpa = gpa,
        .split = .{ .allow_deflate = true },
    };
    defer frames.deinit();
    var pair: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| net.close(fd);
    try net.setNonBlocking(pair[0]);
    var client_s: net.Stream = .{ .fd = pair[0] };

    // Feed and flush on a writer thread while reading from pair[1] so socket buffer never blocks.
    const Writer = struct {
        frames: *HostFrames,
        wire: []const u8,
        client: *net.Stream,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            w.frames.feed(w.wire, 0) catch |e| {
                w.err = e;
                return;
            };
            for (0..2) |_| {
                while (w.frames.outgoing().len > 0) {
                    const ready = w.frames.outgoing();
                    w.client.writeAll(ready, 2000) catch |e| {
                        w.err = e;
                        return;
                    };
                    w.frames.wrote(ready.len);
                }
                w.frames.finish() catch |e| {
                    w.err = e;
                    return;
                };
            }
            _ = c.shutdown(w.client.fd, c.SHUT.WR);
        }
    };
    var wr: Writer = .{ .frames = &frames, .wire = wire.items, .client = &client_s };
    const th = try std.Thread.spawn(.{}, Writer.run, .{&wr});
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var rbuf: [16384]u8 = undefined;
    const peer: Peer = .{ .fd = pair[1] };
    while (true) {
        const n = try peer.readSome(&rbuf);
        if (n == 0) break;
        try got.appendSlice(gpa, rbuf[0..n]);
    }
    th.join();
    if (wr.err) |e| return e;
    try testing.expectEqualSlices(u8, expected.items, got.items);
}

test "a wait for more of a hello ends at the deadline, however long the next sleep would be" {
    var pair: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| net.close(fd);
    try net.setNonBlocking(pair[0]);
    try testing.expectEqual(@as(isize, 1), c.write(pair[1], "\x16", 1));
    const t0 = net.monotonicMs();
    var peeker: Peeker = .{ .fd = pair[0], .cancel = -1, .deadline = t0 + 20, .have = 1, .sleep_ns = 900_000_000 };
    var buf: [16]u8 = undefined;
    try testing.expectError(error.TimedOut, peeker.more(&buf));
    try testing.expect(net.monotonicMs() - t0 < 700);
}

test "a hello whose last byte came as the deadline passed is refused, and nothing is decided on it" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts.handshake_ms = 300;
    // The clock passes the deadline between the last look at the socket and the next step.
    const Late = struct {
        called: bool = false,
        ms: i32,
        fn f(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called = true;
            const until = net.deadlineIn(self.ms);
            while (net.monotonicMs() < until) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 5_000_000 };
                _ = c.nanosleep(&ts, null);
            }
        }
    };
    var late: Late = .{ .ms = h.shared.timeouts.handshake_ms };
    h.shared.test_hello_came = .{ .ctx = &late, .f = Late.f };
    var pair: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer net.close(pair[1]);
    try net.setNonBlocking(pair[0]);
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    // A host not on the list: decided on, it would be refused for that instead.
    try clienthello.build(testing.allocator, &hello, .{ .server_name = "other.example.com" });
    try testing.expectEqual(@as(isize, @intCast(hello.items.len)), c.write(pair[1], hello.items.ptr, hello.items.len));

    var conn: Connection = .{ .shared = h.shared, .id = 1, .client = .{ .fd = pair[0] }, .asked = null, .named = null, .port = 443 };
    conn.run();
    conn.leave();
    try testing.expect(late.called);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"no-hello-in-time\"") != null);
}

test "partial ClientHello followed by peer FIN exits immediately as closed-before-hello" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.timeouts.handshake_ms = 5_000;
    var pair: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    try net.setNonBlocking(pair[0]);
    // Send 3 bytes of a TLS ClientHello record header (incomplete) and close the peer write side.
    const partial = [_]u8{ 0x16, 0x03, 0x01 };
    try testing.expectEqual(@as(isize, 3), c.write(pair[1], &partial, partial.len));
    net.close(pair[1]);

    const t0 = net.monotonicMs();
    var conn: Connection = .{ .shared = h.shared, .id = 99, .client = .{ .fd = pair[0] }, .asked = null, .named = null, .port = 443 };
    conn.run();
    conn.leave();
    const elapsed = net.monotonicMs() - t0;
    try testing.expect(elapsed < 500);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"closed-before-hello\"") != null);
}

test "the host a connection names is still what its hello says once other code ran on the stack" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    var pair: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| net.close(fd);
    try net.setNonBlocking(pair[0]);
    var hello_bytes: std.ArrayList(u8) = .empty;
    defer hello_bytes.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello_bytes, .{ .server_name = "api.example.com" });
    try testing.expectEqual(@as(isize, @intCast(hello_bytes.items.len)), c.write(pair[1], hello_bytes.items.ptr, hello_bytes.items.len));

    var conn: Connection = .{ .shared = h.shared, .id = 1, .client = .{ .fd = pair[0] }, .asked = null, .named = null, .port = 443 };
    // Never inlined: inlined, what it keeps on its own stack would be on this one.
    const hello = @call(.never_inline, Connection.peekClientHello, .{ &conn, false }) orelse return error.Refused;
    const Below = struct {
        noinline fn overwrite() void {
            var bytes: [4 * clienthello.record_max]u8 = undefined;
            @memset(&bytes, 'x');
            std.mem.doNotOptimizeAway(&bytes);
        }
    };
    Below.overwrite();
    try testing.expectEqualStrings("api.example.com", hello.server_name.?);
}

/// A policy that reads `api.example.com` and gives it the secret `k`.
const reads_with_secret =
    \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
++ secret_k ++ "]}";

test "a compressed reply whose body comes after its head reaches the program with its head whole" {
    const gpa = testing.allocator;
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    // More than one read of the boundary takes, so the body is read more than once.
    const plain = try gpa.alloc(u8, 3 * read_max);
    defer gpa.free(plain);
    var prng = std.Random.DefaultPrng.init(0x4ead);
    for (plain) |*b| b.* = 'a' + prng.random().uintLessThan(u8, 26);
    const with_value = try std.mem.concat(gpa, u8, &.{ plain, " VAL-k-0123456789abcdef" });
    defer gpa.free(with_value);
    const head_fmt = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: gzip\r\nX-Kept: as-it-was\r\nContent-Length: {d}\r\n\r\n";
    for ([_][]const u8{ plain, with_value }, [_]bool{ false, true }) |content, holds| {
        const coded = try stored.encode(gpa, .gzip, content);
        defer gpa.free(coded);
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        try t.program.write(request_k);
        _ = try t.host.message(&hb);
        var head_buf: [256]u8 = undefined;
        const head = try std.fmt.bufPrint(&head_buf, head_fmt, .{coded.len});
        try t.host.write(head);
        try t.host.write(coded);
        const back = try gpa.alloc(u8, coded.len + 1024);
        defer gpa.free(back);
        const got = try t.program.message(back);
        try testing.expect(std.mem.startsWith(u8, got, head[0 .. head.len - 4]));
        if (holds) {
            try testing.expect(std.mem.find(u8, got, "VAL-k-0123456789abcdef") == null);
        } else try testing.expectEqualSlices(u8, coded, got[head.len..]);
    }
}

/// A connection passed unread between two socket pairs, on its own thread.
const Passed = struct {
    client: net.Stream,
    upstream: net.Stream,
    program: Peer,
    host: Peer,
    idle_ms: i32,
    tunnel_idle_ms: i32,
    thread: std.Thread = undefined,

    fn open(idle_ms: i32) !*Passed {
        return openOver(false, idle_ms, idle_ms);
    }

    fn openOver(tcp: bool, idle_ms: i32, tunnel_idle_ms: i32) !*Passed {
        const a = try connectedPair(tcp);
        const b = try connectedPair(tcp);
        const p = try testing.allocator.create(Passed);
        p.* = .{ .client = .{ .fd = a[0] }, .upstream = .{ .fd = b[0] }, .program = .{ .fd = a[1] }, .host = .{ .fd = b[1] }, .idle_ms = idle_ms, .tunnel_idle_ms = tunnel_idle_ms };
        p.thread = try std.Thread.spawn(.{}, run, .{p});
        return p;
    }

    fn run(p: *Passed) void {
        tunnel(&p.client, &p.upstream, "", .{ .idle_ms = p.idle_ms, .tunnel_idle_ms = p.tunnel_idle_ms });
        p.client.end(false);
        p.upstream.end(false);
    }

    fn close(p: *Passed) void {
        _ = c.close(p.program.fd);
        _ = c.close(p.host.fd);
        p.thread.join();
        testing.allocator.destroy(p);
    }
};

test "a program that closes its writing side after its request still reads the whole reply on a connection passed unread" {
    const p = try Passed.open(5000);
    defer p.close();
    var buf: [256]u8 = undefined;
    try p.program.write("what is the time?");
    try testing.expectEqual(@as(c_int, 0), c.shutdown(p.program.fd, c.SHUT.WR));
    // The host reads the request to its end, as a server of a one-shot protocol does, then
    // answers.
    var n: usize = 0;
    while (true) {
        const k = try p.host.readSome(buf[n..]);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualStrings("what is the time?", buf[0..n]);
    try p.host.write("noon");
    try testing.expectEqual(@as(c_int, 0), c.shutdown(p.host.fd, c.SHUT.WR));
    n = 0;
    while (true) {
        const k = try p.program.readSome(buf[n..]);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualStrings("noon", buf[0..n]);
}

test "a reset by either side of a connection passed unread is told to the other at once" {
    const Case = struct { by_host: bool, program_done: bool = false, answers: []const u8 = "" };
    for ([_]Case{
        .{ .by_host = true },
        .{ .by_host = false },
        // A program that said it sends no more, and waits.
        .{ .by_host = true, .program_done = true },
        .{ .by_host = true, .answers = "sorry" },
    }) |case| {
        // Longer than the 5 s the other side waits here.
        const p = try Passed.openOver(true, 60_000, 60_000);
        defer p.close();
        try p.program.write("hello");
        try expectNext(p.host, "hello");
        if (case.program_done) {
            try testing.expectEqual(@as(c_int, 0), c.shutdown(p.program.fd, c.SHUT.WR));
            try testing.expect(try p.host.ended());
        }
        if (case.answers.len > 0) {
            try p.host.write(case.answers);
            try expectNext(p.program, case.answers);
        }
        reset(if (case.by_host) &p.host else &p.program);
        try testing.expect(try (if (case.by_host) p.program else p.host).ended());
    }
}

test "a program that is gone is known gone once its host sends, and both sides then end" {
    const p = try Passed.open(60_000);
    defer p.close();
    try p.program.write("hello");
    try expectNext(p.host, "hello");
    _ = c.close(p.program.fd);
    p.program.fd = -1;
    try testing.expect(try p.host.ended());
    try p.host.write("still there?");
    // Its sending side, which only the end of both ways closes.
    var pfd = [1]c.pollfd{.{ .fd = p.host.fd, .events = c.POLL.OUT, .revents = 0 }};
    const until = net.deadlineIn(5000);
    while (pfd[0].revents & c.POLL.HUP == 0) {
        _ = try net.leftMs(until);
        _ = c.poll(&pfd, 1, 10);
    }
}

test "a host's last words reach a program that still sends when the host is gone" {
    for ([_]bool{ false, true }) |tcp| {
        const p = try Passed.openOver(tcp, 60_000, 60_000);
        defer p.close();
        try p.program.write("a first piece");
        try expectNext(p.host, "a first piece");
        try p.host.write("no more, thank you");
        _ = c.close(p.host.fd);
        p.host.fd = -1;
        const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = p.program, .total = both_ways_total }});
        defer sender.join();
        defer _ = c.shutdown(p.program.fd, c.SHUT.RDWR);
        try expectNext(p.program, "no more, thank you");
        try testing.expect(try p.program.ended());
    }
}

/// Sends `total` bytes of `x` from its own thread, whatever comes back meanwhile.
const Sender = struct {
    peer: Peer,
    total: usize,
    fn run(s: Sender) void {
        const piece: [32 * 1024]u8 = @splat('x');
        var left = s.total;
        while (left > 0) {
            const n = @min(left, piece.len);
            s.peer.write(piece[0..n]) catch return;
            left -= n;
        }
    }
};

/// A host that answers each piece before it reads the next, in WebSocket frames when `framed`.
const Echo = struct {
    peer: Peer,
    framed: bool,
    fn run(e: Echo) void {
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = e.peer.readSome(&buf) catch return;
            if (n == 0) return;
            if (e.framed) {
                var head: [4]u8 = .{ 0x82, 126, 0, 0 };
                std.mem.writeInt(u16, head[2..4], @intCast(n), .big);
                e.peer.write(&head) catch return;
            }
            e.peer.write(buf[0..n]) catch return;
        }
    }
};

/// Has a program send `total` bytes while it reads, to a host that answers as it reads, and
/// returns how many bytes of the answers came back.
fn echoed(program: Peer, host: Peer, framed: bool, total: usize) !usize {
    const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = program, .total = total }});
    defer sender.join();
    const echo = try std.Thread.spawn(.{}, Echo.run, .{Echo{ .peer = host, .framed = framed }});
    defer echo.join();
    // Whatever stands still is cut, so that both threads end.
    defer _ = c.shutdown(program.fd, c.SHUT.RDWR);
    defer _ = c.shutdown(host.fd, c.SHUT.RDWR);
    var got: usize = 0;
    var buf: [64 * 1024]u8 = undefined;
    while (got < total) {
        const n = program.readSome(&buf) catch break;
        if (n == 0) break;
        for (buf[0..n]) |b| got += @intFromBool(b == 'x');
    }
    return got;
}

const both_ways_total = 8 * 1024 * 1024;

test "both sides sending a lot at once never stand still on a connection passed unread" {
    const p = try Passed.open(1000);
    defer p.close();
    try testing.expectEqual(@as(usize, both_ways_total), try echoed(p.program, p.host, false, both_ways_total));
}

/// A policy that reads `api.example.com`, which gets no secret.
const reads_without_secret =
    \\{"computer":"c1","epoch":1,"mode":"open","read":["api.example.com"],"roots":"r"}
;
const ws_key_line = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n";
const ws_accept_line = "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";

/// Opens a WebSocket on `t`, with `extensions` (whole header lines, or empty) on both heads.
fn openWebSocket(t: *TestConn, comptime extensions: []const u8) !void {
    var buf: [4096]u8 = undefined;
    try t.program.write("GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_key_line ++ extensions ++ "\r\n");
    _ = try t.host.message(&buf);
    try t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_accept_line ++ extensions ++ "\r\n");
    try testing.expect(std.mem.startsWith(u8, try t.program.message(&buf), "HTTP/1.1 101 "));
}

test "both sides sending a lot at once never stand still on a WebSocket" {
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        h.shared.timeouts.idle_ms = 1000;
        h.shared.timeouts.tunnel_idle_ms = 1000;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try openWebSocket(t, "");
        try testing.expectEqual(@as(usize, both_ways_total), try echoed(t.program, t.host, true, both_ways_total));
    }
}

fn quietFor(ms: u32) void {
    const ts: c.timespec = .{ .sec = 0, .nsec = @as(c_long, ms) * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

test "a WebSocket quiet for longer than the pause between two requests stays open" {
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        h.shared.timeouts.idle_ms = 100;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try openWebSocket(t, "");
        quietFor(400);
        // Two frames of text, the program's masked with zeros.
        const from_program = "\x81\x85\x00\x00\x00\x00hello";
        const from_host = "\x81\x05world";
        try t.program.write(from_program);
        try expectNext(t.host, from_program);
        try t.host.write(from_host);
        try expectNext(t.program, from_host);
    }
}

test "a connection passed unread stays open while it is quiet for longer than the pause between two requests" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.timeouts.idle_ms = 100;
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "plain-quiet");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const fd = try connectUnix(path);
    defer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(net.Address.loopback(host.port)));
    try p.write("GET /plain HTTP/1.1\r\n");
    quietFor(400);
    try p.write("Host: example.com\r\n\r\n");
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try p.message(&buf), "\r\n\r\nok"));
}

test "a connection passed unread ends after the ordinary pause once its program finished sending and its host says nothing" {
    const p = try Passed.openOver(false, 100, 60_000);
    defer p.close();
    quietFor(300);
    try p.program.write("bye");
    try testing.expectEqual(@as(c_int, 0), c.shutdown(p.program.fd, c.SHUT.WR));
    try expectNext(p.host, "bye");
    // Its host heard the end, and holds the connection open.
    try testing.expect(try p.host.ended());
    try testing.expect(try p.program.ended());
}

test "a connection that is quiet may be so for two hours while both its sides are open, and an ordinary request for two minutes" {
    const timeouts: Timeouts = .{};
    try testing.expectEqual(@as(i32, 2 * 60 * 60 * 1000), timeouts.tunnel_idle_ms);
    try testing.expectEqual(@as(i32, 2 * 60 * 1000), timeouts.idle_ms);
}

test "a WebSocket message and an event of a stream reach the program whole, though nothing comes next" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    var buf: [4096]u8 = undefined;
    // Each ends with letters of the value, which could be its start.
    const texts = [_][]const u8{ "{\"type\":\"done\"}", "all good so far VAL-", "0123" };
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try openWebSocket(t, "");
        for (texts) |text| {
            var frame: std.ArrayList(u8) = .empty;
            defer frame.deinit(testing.allocator);
            try ws.writeFrame(&frame, testing.allocator, .text, true, false, null, text);
            try t.host.write(frame.items);
            try expectNext(t.program, frame.items);
        }
        // The value cut over two messages, more than the wait apart: what is left of it in the
        // second is replaced.
        try t.host.write("\x81\x05VAL-k");
        try expectNext(t.program, "\x81\x05VAL-k");
        try t.host.write("\x81\x12-0123456789abcdef.");
        try expectNext(t.program, "\x81\x12" ++ "*****************.");
    }
    {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(request_k);
        _ = try t.host.message(&buf);
        const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n";
        try t.host.write(head);
        try expectNext(t.program, head);
        for (texts) |text| {
            var chunk_buf: [128]u8 = undefined;
            const chunk = try std.fmt.bufPrint(&chunk_buf, "{x}\r\ndata: {s}\n\n\r\n", .{ text.len + 8, text });
            try t.host.write(chunk);
            try expectNext(t.program, chunk);
        }
    }
}

/// How what a host sends in pieces goes on: how many bytes after each piece, just before what
/// waits of it is due, and when it is.
fn heldCuts(red: *redact.Redactor, set: *const match.Set, kind: CutKind, texts: []const []const u8, out: *std.ArrayList(usize)) !void {
    const gpa = testing.allocator;
    red.reset();
    var now: i64 = 1000;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    if (kind.isSocket()) {
        var frames: HostFrames = .{ .r = red, .set = set, .gpa = gpa, .split = .{ .allow_deflate = true } };
        defer frames.deinit();
        for (texts, 0..) |text, i| {
            wire.clearRetainingCapacity();
            switch (kind) {
                .compressed_messages => try compressedMessage(&wire, text, .text, true, null),
                .fragments => try ws.writeFrame(&wire, gpa, if (i == 0) .text else .continuation, i + 1 == texts.len, false, null, text),
                else => try ws.writeFrame(&wire, gpa, .text, true, false, null, text),
            }
            try frames.feed(wire.items, now);
            for ([_]i64{ 0, redact.end_wait_ms - 1, redact.end_wait_ms }) |after| {
                _ = frames.letGo(now + after);
                const n = frames.outgoing().len;
                try out.append(gpa, n);
                frames.wrote(n);
            }
            now += redact.end_wait_ms;
        }
        return;
    }
    if (kind.isCoded()) {
        var g = try guard.Guard.init(gpa, set, .deflate, 1 << 20);
        defer g.deinit(gpa);
        var sink: struct {
            pub fn plain(_: *@This(), _: []const u8) void {}
        } = .{};
        g.content("\x78\x01", now, &sink);
        for (texts) |text| {
            wire.clearRetainingCapacity();
            var block: [5]u8 = @splat(0);
            std.mem.writeInt(u16, block[1..3], @intCast(text.len), .little);
            std.mem.writeInt(u16, block[3..5], ~@as(u16, @intCast(text.len)), .little);
            try wire.appendSlice(gpa, &block);
            try wire.appendSlice(gpa, text);
            g.content(wire.items, now, &sink);
            for ([_]i64{ 0, redact.end_wait_ms - 1, redact.end_wait_ms }) |after| {
                g.letGo(now + after);
                try out.append(gpa, @intCast(g.cleared));
            }
            now += redact.end_wait_ms;
        }
        return;
    }
    for (texts) |text| {
        if (!kind.isEvents()) try red.framing("10\r\n");
        if (kind.isEvents()) try red.events(text, now) else try red.content(text);
        for ([_]i64{ 0, redact.end_wait_ms - 1, redact.end_wait_ms }) |after| {
            red.letGo(now + after);
            const n = red.ready().len;
            try out.append(gpa, n);
            red.consume(n);
        }
        now += redact.end_wait_ms;
    }
}

test "what waits is the same for every start of a value, and for a host that gets another" {
    const gpa = testing.allocator;
    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/-_";
    const value_len = 20;
    const mask: [value_len]u8 = @splat('*');
    var prng = std.Random.DefaultPrng.init(0x10053);
    const rnd = prng.random();
    var values: [2][value_len]u8 = undefined;
    for (&values) |*v| for (v) |*b| {
        b.* = letters[rnd.uintLessThan(usize, letters.len)];
    };
    var sets: [2]match.Set = undefined;
    var reds: [2]redact.Redactor = undefined;
    for (&sets, &reds, &values) |*set, *red, *v| {
        set.* = try match.Set.init(gpa, &.{.{ .value = v, .mask = &mask }}, .{ .mode = .runs });
        red.* = try redact.Redactor.init(gpa, set, 4096);
    }
    defer for (&sets, &reds) |*set, *red| {
        red.deinit(gpa);
        set.deinit(gpa);
    };
    var cuts: [2]std.ArrayList(usize) = @splat(.empty);
    defer for (&cuts) |*list| list.deinit(gpa);
    for (std.enums.values(CutKind)) |kind| for (0..11) |known| for (letters) |next| for ([_]enum { as_is, percent, hex, wide, wide_percent }{ .as_is, .percent, .hex, .wide, .wide_percent }) |form| {
        // What the program knows of the value, and a guess of its next character.
        var guess: [value_len]u8 = values[0];
        guess[known] = next;
        var buf: [256]u8 = undefined;
        var text: std.ArrayList(u8) = .initBuffer(&buf);
        // In UTF-16 with what comes before it, as a whole reply is.
        switch (form) {
            .as_is, .percent, .hex => text.appendSliceAssumeCapacity("given back: "),
            .wide, .wide_percent => for ("given back: ") |b| text.appendSliceAssumeCapacity(&.{ b, 0 }),
        }
        for (guess[0 .. known + 1]) |b| switch (form) {
            .as_is => text.appendAssumeCapacity(b),
            .percent => text.printAssumeCapacity("%{X:0>2}", .{b}),
            .hex => text.printAssumeCapacity("{x:0>2}", .{b}),
            .wide => text.appendSliceAssumeCapacity(&.{ b, 0 }),
            .wide_percent => for ("%" ++ std.fmt.bytesToHex([_]u8{b}, .upper)) |x| text.appendSliceAssumeCapacity(&.{ x, 0 }),
        };
        if (kind.isEvents()) text.appendSliceAssumeCapacity("\n\n");
        for (&cuts, &reds, &sets) |*list, *red, *set| {
            list.clearRetainingCapacity();
            try heldCuts(red, set, kind, &.{ text.items, "ok\n\n", " and no more of it at all, as it is.\n\n" }, list);
        }
        testing.expectEqualSlices(usize, cuts[1].items, cuts[0].items) catch |err| {
            std.debug.print("{t}, {t}, {d} characters known\n", .{ kind, form, known });
            return err;
        };
    };
}

test "the start of a value waits at the end of a message or an event for what comes next" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    var red = try redact.Redactor.init(gpa, &set, 4096);
    defer red.deinit(gpa);
    for (1..value.len) |n| for ([_]i64{ redact.end_wait_ms - 1, redact.end_wait_ms }) |apart| {
        red.reset();
        var frames: HostFrames = .{ .r = &red, .set = &set, .gpa = gpa };
        defer frames.deinit();
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        for ([_][]const u8{ value[0..n], value[n..] }, 0..) |part, i| {
            var wire: std.ArrayList(u8) = .empty;
            defer wire.deinit(gpa);
            try ws.writeFrame(&wire, gpa, .text, true, false, null, part);
            try frames.feed(wire.items, 1000);
            _ = frames.letGo(1000 + if (i == 0) apart else redact.end_wait_ms);
            try got.appendSlice(gpa, frames.outgoing()[0..]);
            frames.wrote(frames.outgoing().len);
        }
        const let_go: usize = if (apart < redact.end_wait_ms or n > 11) 0 else n;
        // Two heads of two bytes each, and the value in the two messages.
        try testing.expectEqual(value.len + 4, got.items.len);
        try testing.expectEqualStrings(value[0..let_go], got.items[2..][0..let_go]);
        for (got.items[2..], 0..) |b, k| {
            if (k < let_go or k == n or k == n + 1) continue;
            try testing.expectEqual('*', b);
        }
    };
}

/// Takes all that may go on now.
fn takeOutgoing(frames: *HostFrames, got: *std.ArrayList(u8)) !void {
    while (frames.outgoing().len > 0) {
        const out = frames.outgoing();
        try got.appendSlice(testing.allocator, out);
        frames.wrote(out.len);
    }
}

test "a value cut over messages, compressed and not, never reaches the program" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask: [value.len]u8 = @splat('*');
    var prng = std.Random.DefaultPrng.init(0x8e55a6e);
    const rnd = prng.random();
    var cut_short: usize = 0;
    var replaced: usize = 0;
    for ([_]match.Mode{ .runs, .whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        var red = try redact.Redactor.init(gpa, &set, read_max);
        defer red.deinit(gpa);
        // A value whose start went on is replaced from its 12th character on, or from where it
        // went on when only whole values count.
        const most: usize = switch (mode) {
            .runs => 11,
            .whole => value.len - 1,
        };
        for (0..3000) |_| {
            red.reset();
            var frames: HostFrames = .{ .r = &red, .set = &set, .gpa = gpa, .split = .{ .allow_deflate = true } };
            defer frames.deinit();
            // The text of all messages, and where each byte of it is in what the host sends.
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (0..rnd.uintLessThan(usize, 30)) |_| try text.append(gpa, "VAL-k0123 xyz"[rnd.uintLessThan(usize, 13)]);
            const at = text.items.len;
            try text.appendSlice(gpa, value);
            const planted = rnd.uintLessThan(u8, 4) != 0;
            // Without its last characters it is no value, and all of it goes on.
            if (!planted) text.shrinkRetainingCapacity(at + 11);
            const after = rnd.uintLessThan(usize, 40);
            for (0..after) |_| try text.append(gpa, "xyz .,\n"[rnd.uintLessThan(usize, 7)]);
            const places = try gpa.alloc(usize, text.items.len);
            defer gpa.free(places);
            var wire: std.ArrayList(u8) = .empty;
            defer wire.deinit(gpa);
            var got: std.ArrayList(u8) = .empty;
            defer got.deinit(gpa);
            var from: usize = 0;
            var failed = false;
            var now: i64 = 1000;
            // Whether something of the value went on before the rest of it came.
            var let_go = false;
            while (from < text.items.len) {
                const n = @min(text.items.len - from, if (rnd.uintLessThan(u8, 9) == 0) 1 + rnd.uintLessThan(usize, 60) else 1 + rnd.uintLessThan(usize, 14));
                const start = wire.items.len;
                const compressed = rnd.boolean();
                if (compressed) try compressedMessage(&wire, text.items[from..][0..n], .text, true, null) else try ws.writeFrame(&wire, gpa, .text, true, false, null, text.items[from..][0..n]);
                const first = wire.items.len - n - @as(usize, @intFromBool(compressed));
                for (0..n) |i| places[from + i] = first + i;
                from += n;
                if (rnd.uintLessThan(u8, 6) == 0) try ws.writeFrame(&wire, gpa, .ping, true, false, null, "p");
                now += if (rnd.uintLessThan(u8, 6) == 0) 30 else rnd.uintLessThan(u8, 5);
                if (frames.letGo(now) and from > at) let_go = true;
                try takeOutgoing(&frames, &got);
                frames.feed(wire.items[start..], now) catch |err| {
                    try testing.expectEqual(error.ValueInCompressedFrame, err);
                    failed = true;
                    break;
                };
                try takeOutgoing(&frames, &got);
                // What the program has of the value at any moment: nothing, or what a pause of its
                // host longer than the wait gave.
                if (!planted) continue;
                var known: usize = 0;
                for (places[at..@max(at, @min(from, at + value.len))], 0..) |p, i| {
                    if (p < got.items.len and got.items[p] == value[i]) known += 1;
                }
                try testing.expect(known <= if (let_go) most else 0);
            }
            if (!failed) {
                frames.finish() catch |err| {
                    try testing.expectEqual(error.ValueInCompressedFrame, err);
                    failed = true;
                };
            }
            if (failed) {
                try testing.expect(planted);
                cut_short += 1;
                continue;
            }
            try takeOutgoing(&frames, &got);
            try testing.expectEqual(wire.items.len, got.items.len);
            if (planted) {
                replaced += 1;
                for (places[at..][0..value.len], value, 0..) |p, ch, i| try testing.expect((let_go and i < most) or got.items[p] != ch);
            } else {
                try testing.expectEqualStrings(wire.items, got.items);
            }
        }
    }
    try testing.expect(cut_short > 500 and replaced > 100);
}

test "a long value cut between a compressed message and a plain one never goes on, wherever it is cut" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x10a6);
    const rnd = prng.random();
    var value: [3000]u8 = undefined;
    for (&value) |*b| b.* = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"[rnd.uintLessThan(usize, 62)];
    const mask: [value.len]u8 = @splat('*');
    for ([_]match.Mode{ .runs, .whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = &value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        var red = try redact.Redactor.init(gpa, &set, read_max);
        defer red.deinit(gpa);
        // With runs, more of it in the first message would refuse that one by itself.
        const cuts: []const usize = switch (mode) {
            .runs => &.{ 1, 5, 11 },
            .whole => &.{ 5, 100, 400, 1500, 2990 },
        };
        for (cuts) |cut| {
            red.reset();
            var frames: HostFrames = .{ .r = &red, .set = &set, .gpa = gpa, .split = .{ .allow_deflate = true } };
            defer frames.deinit();
            var first: std.ArrayList(u8) = .empty;
            defer first.deinit(gpa);
            var second: std.ArrayList(u8) = .empty;
            defer second.deinit(gpa);
            try compressedMessage(&first, value[0..cut], .text, true, null);
            try ws.writeFrame(&second, gpa, .text, true, false, null, value[cut..]);
            try frames.feed(first.items, 1000);
            try testing.expectEqual(@as(usize, 0), frames.outgoing().len);
            try testing.expectError(error.ValueInCompressedFrame, frames.feed(second.items, 1000));
        }
    }
}

/// A frame of a text message that says nothing and does not end it.
const empty_frame = "\x00\x00";

test "a host cannot have a WebSocket keep more than the bound behind a few held bytes" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try openWebSocket(t, "");
    // The end of these characters waits for the next ones, which never come.
    try t.host.write("\x01\x0c" ++ "twelve chars");
    const frames: [32 * 1024]u8 = @bitCast(@as([16 * 1024][2]u8, @splat(empty_frame.*)));
    var sent: usize = 0;
    while (sent < ws_hold_max + 4 * read_max) : (sent += frames.len) t.host.write(&frames) catch break;
    try waitRecorded(h, "\"why\":\"held-too-much\"");
}

test "what waits behind held bytes of a WebSocket is bounded, and an honest message of any length is not" {
    const gpa = testing.allocator;
    const value = "VAL-k-0123456789abcdef";
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    var red = try redact.Redactor.init(gpa, &set, read_max);
    defer red.deinit(gpa);
    const piece = 32 * 1024;
    // Behind the first bytes of a message: frames of it that say nothing, pings, and whole messages
    // that say nothing.
    for ([_][]const u8{ empty_frame, "\x89\x00", "\x80\x00\x01\x00" }) |unit| {
        red.reset();
        var frames: HostFrames = .{ .r = &red, .set = &set, .gpa = gpa };
        defer frames.deinit();
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        try frames.feed("\x01\x0c" ++ "twelve chars", 1000);
        var many: [piece]u8 = undefined;
        for (&many, 0..) |*b, i| b.* = unit[i % unit.len];
        var sent: usize = 0;
        const err = while (sent < 2 * ws_hold_max) : (sent += piece) {
            frames.feed(&many, 1000) catch |err| break err;
            try takeOutgoing(&frames, &got);
        } else return error.NotBounded;
        try testing.expectEqual(error.HeldTooMuch, err);
        // As much as a compressed message may take, and no less.
        try testing.expect(sent > ws_hold_max - 2 * piece and sent <= ws_hold_max);
        try testing.expect(got.items.len < 14);
    }
    // One message three times as long as the bound, in frames of a few characters and stretches of
    // frames that say nothing, after a compressed one near the bound that still waits.
    red.reset();
    var frames: HostFrames = .{ .r = &red, .set = &set, .gpa = gpa, .split = .{ .allow_deflate = true } };
    defer frames.deinit();
    var prng = std.Random.DefaultPrng.init(0x4e57);
    const rnd = prng.random();
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    {
        // Blocks as they are, the last marked so and followed by the empty byte the RFC asks for.
        var blocks: std.ArrayList(u8) = .empty;
        defer blocks.deinit(gpa);
        const text: [60_000]u8 = @splat(' ');
        while (blocks.items.len + 2 * text.len < ws_hold_max) {
            const last = blocks.items.len + 3 * text.len >= ws_hold_max;
            try blocks.appendSlice(gpa, if (last) "\x01\x60\xea\x9f\x15" else "\x00\x60\xea\x9f\x15");
            try blocks.appendSlice(gpa, &text);
        }
        try blocks.append(gpa, 0);
        try ws.writeFrame(&wire, gpa, .text, true, true, null, blocks.items);
    }
    const compressed = wire.items.len;
    try ws.writeFrame(&wire, gpa, .ping, true, false, null, "p");
    try ws.writeFrame(&wire, gpa, .text, false, false, null, "so");
    while (wire.items.len < compressed + 3 * ws_hold_max) {
        const words = "nothing to see here, and no part of a value";
        for (0..rnd.uintLessThan(usize, 8)) |_| try ws.writeFrame(&wire, gpa, .continuation, false, false, null, words[0..rnd.uintLessThan(usize, words.len)]);
        if (rnd.uintLessThan(u8, 8) == 0) for (0..rnd.uintLessThan(usize, 2000)) |_| try wire.appendSlice(gpa, empty_frame);
    }
    try ws.writeFrame(&wire, gpa, .continuation, true, false, null, "that is all");
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    try got.ensureTotalCapacity(gpa, wire.items.len);
    var at: usize = 0;
    while (at < wire.items.len) {
        const n = @min(wire.items.len - at, 1 + rnd.uintLessThan(usize, read_max));
        try frames.feed(wire.items[at..][0..n], 1000);
        try takeOutgoing(&frames, &got);
        at += n;
    }
    try frames.finish();
    try takeOutgoing(&frames, &got);
    try testing.expect(std.mem.eql(u8, wire.items, got.items));
}

/// Reads exactly `want` from `p`, which has to come within 5 s, without more being sent.
fn expectNext(p: Peer, want: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < want.len) {
        const k = p.readSome(buf[n..want.len]) catch break;
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualStrings(want, buf[0..n]);
}

/// `python3 -m http.server`, as a person starts it to serve a folder. It answers in `HTTP/1.0`.
pub const PythonServer = struct {
    pid: c.pid_t,
    port: u16,
    dir: std.testing.TmpDir,

    pub const page = "<p>a page of a folder on this computer</p>\n";

    pub fn start() !PythonServer {
        var dir = std.testing.tmpDir(.{});
        errdefer dir.cleanup();
        try dir.dir.writeFile(testing.io, .{ .sub_path = "page.html", .data = page });
        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}", .{&dir.sub_path}, 0);
        const free = try net.listenTcp(net.Address.loopback(0));
        const port = net.boundPort(free);
        net.close(free);
        var port_buf: [8]u8 = undefined;
        const port_text = try std.fmt.bufPrintSentinel(&port_buf, "{d}", .{port}, 0);
        const argv = [_:null]?[*:0]const u8{ "/usr/bin/env", "python3", "-m", "http.server", port_text, "--bind", "127.0.0.1", "--directory", path };
        const pid = c.fork();
        if (pid < 0) return error.NoFork;
        if (pid == 0) {
            const nowhere = c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c.mode_t, 0));
            for (0..3) |fd| _ = c.dup2(nowhere, @intCast(fd));
            _ = c.execve("/usr/bin/env", &argv, c.environ);
            c._exit(127);
        }
        const server: PythonServer = .{ .pid = pid, .port = port, .dir = dir };
        for (0..200) |_| {
            const fd = net.connectLoopback(port, 1000, -1) catch {
                pauseMs(50);
                continue;
            };
            net.close(fd);
            return server;
        }
        _ = c.kill(pid, .KILL);
        return error.NoServer;
    }

    pub fn stop(p: *PythonServer) void {
        _ = c.kill(p.pid, .KILL);
        var status: c_int = 0;
        _ = c.waitpid(p.pid, &status, 0);
        p.dir.cleanup();
    }
};

test "a small server that answers in HTTP/1.0 is read as any other host, for one request a connection" {
    var server = try PythonServer.start();
    defer server.stop();
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| for ([_][2][]const u8{
        .{ "/page.html", PythonServer.page },
        .{ "/", "Directory listing for /" },
        .{ "/none", "Error code: 404" },
    }) |ask| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        const t = try TestConn.make(h, "api.example.com");
        defer t.close();
        const to_server = try net.connectLoopback(server.port, 5000, -1);
        const same = c.dup2(to_server, t.conn.upstream.fd);
        net.close(to_server);
        try testing.expectEqual(t.conn.upstream.fd, same);
        t.thread = try std.Thread.spawn(.{}, TestConn.run, .{t});
        var buf: [4096]u8 = undefined;
        const request = try std.fmt.bufPrint(&buf, "GET {s} HTTP/1.1\r\nHost: api.example.com\r\n\r\n", .{ask[0]});
        try t.program.write(request);
        const reply = try t.program.message(&buf);
        try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.0 "));
        try testing.expect(std.mem.find(u8, reply, ask[1]) != null);
        try testing.expect(try t.program.ended());
    };
}

test "a reply in HTTP/1.0 ends by its length or with its connection, which is not used again" {
    const Case = struct { reply: []const u8, closes: bool = false, taken: bool = true };
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| for ([_]Case{
        .{ .reply = "HTTP/1.0 200 OK\r\nContent-Length: 14\r\nConnection: keep-alive\r\n\r\nthe whole body" },
        .{ .reply = "HTTP/1.0 200 OK\r\n\r\nall of it until the end", .closes = true },
        // Read by its chunks, or as they stand: two readers would take it for two replies.
        .{ .reply = "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", .taken = false },
    }) |case| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        const request = "GET /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
        try t.program.write(request ++ request);
        try expectNext(t.host, request);
        try t.host.write(case.reply);
        if (case.closes) _ = c.shutdown(t.host.fd, c.SHUT.WR);
        if (case.taken) {
            try expectNext(t.program, case.reply);
        } else {
            var buf: [1024]u8 = undefined;
            try testing.expect(std.mem.startsWith(u8, try t.program.message(&buf), "HTTP/1.1 502 "));
        }
        try testing.expect(try t.program.ended());
        // The second request is not sent on it.
        try testing.expect(try t.host.ended());
        try testing.expectEqual(!case.taken, std.mem.find(u8, try h.lines(), "bad-transfer-encoding") != null);
    };
}

/// The head of a request that uploads `n` bytes.
fn uploadHead(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("PUT /upload HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: {d}\r\n\r\n", .{n});
}

test "a host's refusal of an upload reaches the program though the host stops reading and closes" {
    for ([_]bool{ false, true }) |closes| {
        const h = try Harness.create(reads_without_secret, null);
        defer h.destroy();
        h.shared.timeouts.idle_ms = 2000;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        // Room for much more than the host takes: the program's bytes are always there to read.
        const room: c_int = 1024 * 1024;
        try testing.expectEqual(@as(c_int, 0), c.setsockopt(t.conn.client.fd, c.SOL.SOCKET, c.SO.RCVBUF, &room, @sizeOf(c_int)));
        try t.program.write(uploadHead(both_ways_total));
        const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = t.program, .total = both_ways_total }});
        defer sender.join();
        defer _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
        // The host reads some of it, says no, and reads no more.
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (got < 2 * read_max) got += try t.host.readSome(&buf);
        const no = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno";
        try t.host.write(no);
        if (closes) _ = c.shutdown(t.host.fd, c.SHUT.RDWR);
        try expectNext(t.program, no);
    }
}

test "a host that answers an upload as it reads it gets the whole of it" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 2000;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    try t.program.write(uploadHead(both_ways_total));
    var buf: [4096]u8 = undefined;
    const at_host = try t.host.readSome(&buf);
    try testing.expect(std.mem.endsWith(u8, buf[0..at_host], "\r\n\r\n"));
    const head = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{both_ways_total});
    try t.host.write(head);
    try testing.expectEqual(@as(usize, both_ways_total), try echoed(t.program, t.host, false, both_ways_total));
}

test "a final reply that comes with an interim one while the program still waits to send reaches it" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 2000;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    // The program waits to be told to send its body.
    try t.program.write("PUT /upload HTTP/1.1\r\nHost: api.example.com\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n");
    _ = try t.host.readSome(&buf);
    const both = "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\nHTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\nno";
    try t.host.write(both);
    try expectNext(t.program, both);
}

test "a model provider's refusal of a call too large for it reaches the program though the provider stops reading" {
    const gpa = testing.allocator;
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    h.shared.timeouts.idle_ms = 2000;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    // The call is read whole before any of it is sent.
    const words = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(words);
    @memset(words, 'x');
    const call = try std.fmt.allocPrint(gpa, "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nContent-Length: {d}\r\n\r\n{{\"messages\":\"{s}\"}}", .{ words.len + 15, words });
    defer gpa.free(call);
    try t.program.write(call);
    var buf: [4096]u8 = undefined;
    _ = try t.host.readSome(&buf);
    const no = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 2\r\n\r\nno";
    try t.host.write(no);
    try expectNext(t.program, no);
}

test "a program is told at once when its host closes a connection kept for another request" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const got = try t.once("GET /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n", &hb, &pb);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    try testing.expectEqual(@as(c_int, 0), c.shutdown(t.host.fd, c.SHUT.RDWR));
    try testing.expect(try t.program.ended());
}

extern fn SSL_CTX_set_num_tickets(ctx: *anyopaque, count: usize) c_int;

/// What both sides of a test in TLS need: one authority, trusted by the clients, which signed the
/// certificate the servers show for a name.
const TlsSides = struct {
    server_ctx: *tls.Ctx,
    client_ctx: *tls.Ctx,
    leaf: []u8,

    fn create(name: [:0]const u8) !TlsSides {
        const gpa = testing.allocator;
        const now = @divTrunc(net.nowMs(), 1000);
        var seed: [32]u8 = undefined;
        net.entropy(&seed);
        var authority = try mint.Authority.create(gpa, seed, "test authority", now, 1);
        defer authority.deinit(gpa);
        net.entropy(&seed);
        const key = try mint.KeyPair.generateDeterministic(seed);
        var key_der: [160]u8 = undefined;
        const key_slice = try mint.privateKeyDer(key, &key_der);
        const leaf = try mint.leafCertificate(gpa, &authority, key.public_key, name, seed[0..16].*, now, 1);
        errdefer gpa.free(leaf);
        const roots = try mint.pem(gpa, "CERTIFICATE", authority.cert);
        defer gpa.free(roots);
        // The library reads the authority from a file.
        var path_buf: [128]u8 = undefined;
        const path = try testSocketPath(path_buf[0..127], "roots");
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&path_buf);
        const file = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try testing.expect(file >= 0);
        defer _ = c.unlink(path_z);
        try testing.expectEqual(@as(isize, @intCast(roots.len)), c.write(file, roots.ptr, roots.len));
        net.close(file);
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, 0, &err, err.len) orelse return error.NoTls;
        errdefer tls.stls_ctx_free(server_ctx);
        // As most hosts do. The boundary's own side sends none.
        const inner: *const *anyopaque = @ptrCast(@alignCast(server_ctx));
        try testing.expectEqual(@as(c_int, 1), SSL_CTX_set_num_tickets(inner.*, 1));
        const client_ctx = tls.stls_ctx_new(0, path_z, 0, &err, err.len) orelse return error.NoTls;
        errdefer tls.stls_ctx_free(client_ctx);
        try testing.expect(tls.stls_ctx_set_server_creds(server_ctx, authority.cert.ptr, authority.cert.len, key_slice.ptr, key_slice.len) != 0);
        return .{ .server_ctx = server_ctx, .client_ctx = client_ctx, .leaf = leaf };
    }
};

test "a hello taken from the socket that offers no protocol Ravine reads is refused for that" {
    const name = "api.example.com";
    const sides = try TlsSides.create(name);
    defer testing.allocator.free(sides.leaf);
    defer tls.stls_ctx_free(sides.server_ctx);
    defer tls.stls_ctx_free(sides.client_ctx);
    for ([_]bool{ false, true }) |taken| {
        const pair = try connectedPair(false);
        defer net.close(pair[1]);
        var server: net.Stream = .{ .fd = pair[0] };
        defer server.end(false);
        try net.setNonBlocking(pair[1]);
        const offers = "\x02h2";
        const client = tls.stls_client_new(sides.client_ctx, pair[1], name, offers, offers.len) orelse return error.NoTls;
        defer tls.stls_free(client);
        // Its hello is sent, and it waits for the answer.
        try testing.expectEqual(tls.want_read, tls.stls_handshake(client));
        var hello: [8192]u8 = undefined;
        const n = if (taken) try server.read(&hello, 5000) else 0;
        const conn = tls.stls_server_new(sides.server_ctx, server.fd, sides.leaf.ptr, sides.leaf.len, "http/1.1") orelse return error.NoTls;
        server.conn = conn;
        if (taken) try testing.expect(tls.stls_read_first(conn, &hello, n) != 0);
        try testing.expectError(error.Closed, server.handshake(5000));
        var f: tls.Fail = undefined;
        tls.stls_failure(conn, &f);
        try testing.expectEqualStrings("no-common-protocol", tls.whyComputerSide(&f));
        try testing.expect(!std.mem.eql(u8, f.text(), "no library error"));
    }
}

/// A connection of the boundary with TLS on both sides, as `endTls` leaves it: one authority
/// signs what the boundary shows the program and what the host shows the boundary.
const TlsConn = struct {
    server_ctx: *tls.Ctx,
    client_ctx: *tls.Ctx,
    t: *TestConn,
    program: net.Stream,
    host: net.Stream,

    fn open(h: *Harness, name: [:0]const u8) !*TlsConn {
        return openWith(h, name, "\x08http/1.1");
    }

    /// `open`, the program offering the protocols `alpn`, as a hello lists them.
    fn openWith(h: *Harness, name: [:0]const u8, alpn: []const u8) !*TlsConn {
        const gpa = testing.allocator;
        const sides = try TlsSides.create(name);
        defer gpa.free(sides.leaf);
        const server_ctx = sides.server_ctx;
        const client_ctx = sides.client_ctx;
        const leaf = sides.leaf;
        errdefer tls.stls_ctx_free(server_ctx);
        errdefer tls.stls_ctx_free(client_ctx);

        const t = try TestConn.make(h, name);
        // The program's socket holds 8 KiB, as one of macOS does: Linux gives it 200 KiB, and doubles
        // what is asked for.
        if (!builtin.os.tag.isDarwin()) {
            const room: c_int = 4096;
            try testing.expectEqual(@as(c_int, 0), c.setsockopt(t.program.fd, c.SOL.SOCKET, @intCast(c.SO.SNDBUF), &room, @sizeOf(c_int)));
        }
        const self = try gpa.create(TlsConn);
        self.* = .{ .server_ctx = server_ctx, .client_ctx = client_ctx, .t = t, .program = .{ .fd = t.program.fd }, .host = .{ .fd = t.host.fd } };
        try net.setNonBlocking(t.program.fd);
        try net.setNonBlocking(t.host.fd);
        for ([_]*net.Stream{ &t.conn.upstream, &self.program }, [_]*net.Stream{ &self.host, &t.conn.client }, [_][]const u8{ "\x08http/1.1", alpn }) |client, server, offers| {
            client.conn = tls.stls_client_new(client_ctx, client.fd, name.ptr, offers.ptr, offers.len) orelse return error.NoTls;
            var shaken: net.Error!void = {};
            const other = try std.Thread.spawn(.{}, struct {
                fn run(s: *net.Stream, result: *net.Error!void) void {
                    result.* = s.handshake(5000);
                }
            }.run, .{ client, &shaken });
            defer other.join();
            errdefer _ = c.shutdown(client.fd, c.SHUT.RDWR);
            // The boundary looks at the hello first, as `run` does.
            if (server == &t.conn.client) _ = t.conn.peekClientHello(false) orelse return error.NoHello;
            const server_conn = tls.stls_server_new(server_ctx, server.fd, leaf.ptr, leaf.len, "http/1.1") orelse return error.NoTls;
            server.conn = server_conn;
            if (server == &t.conn.client and t.conn.hello_taken > 0) {
                try testing.expect(tls.stls_read_first(server_conn, &t.conn.hello_buf, t.conn.hello_taken) != 0);
            }
            try server.handshake(5000);
        }
        t.thread = try std.Thread.spawn(.{}, TestConn.run, .{t});
        return self;
    }

    /// What `s` receives until `want` bytes came, or its end.
    fn read(s: *net.Stream, buf: []u8, want: usize) ![]u8 {
        var n: usize = 0;
        while (n < want) {
            const k = try s.read(buf[n..], 5000);
            if (k == 0) break;
            n += k;
        }
        return buf[0..n];
    }

    fn close(self: *TlsConn) void {
        for ([_]*net.Stream{ &self.program, &self.host }) |s| if (s.conn) |conn| {
            tls.stls_free(conn);
            s.conn = null;
        };
        self.t.close();
        tls.stls_ctx_free(self.server_ctx);
        tls.stls_ctx_free(self.client_ctx);
        testing.allocator.destroy(self);
    }
};

/// `reads_with_secret`, with another value of the same length.
const reads_with_other_secret =
    \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.example.com"],"read":["api.example.com"],"roots":"r","secrets":[
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"QZW.y.GHIJKLMNOPQRSTUV","hosts":["api.example.com"],"places":["header:x-api-key"]}
    \\]}
;

/// The sizes of the program's reads, in order: each is a record of TLS as Ravine wrote it, so a
/// program sees exactly these cuts, however late it reads.
const Cuts = struct {
    sizes: [64]usize = undefined,
    n: usize = 0,

    fn take(cuts: *Cuts, from: *net.Stream, want: usize) !void {
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (got < want) : (cuts.n += 1) {
            const k = try from.read(&buf, 5000);
            if (k == 0) return error.Ended;
            cuts.sizes[cuts.n] = k;
            got += k;
        }
        try testing.expectEqual(want, got);
    }

    fn slice(cuts: *const Cuts) []const usize {
        return cuts.sizes[0..cuts.n];
    }
};

const CutKind = enum {
    length,
    chunks,
    events,
    gzip,
    gzip_events,
    messages,
    fragments,
    compressed_messages,

    fn isSocket(kind: CutKind) bool {
        return switch (kind) {
            .messages, .fragments, .compressed_messages => true,
            .length, .chunks, .events, .gzip, .gzip_events => false,
        };
    }

    /// Whether it is a reply in a coding, and one that is a stream of events.
    fn isCoded(kind: CutKind) bool {
        return switch (kind) {
            .gzip, .gzip_events => true,
            else => false,
        };
    }

    fn isEvents(kind: CutKind) bool {
        return switch (kind) {
            .events, .gzip_events => true,
            else => false,
        };
    }

    /// Whether the program is given the whole of `text` before its host sends more.
    fn endsText(kind: CutKind) bool {
        return switch (kind) {
            .events, .gzip, .gzip_events, .messages, .compressed_messages => true,
            .length, .chunks, .fragments => false,
        };
    }
};

/// How a reply of `kind` that says `text`, and then more, is cut on its way to the program.
fn cutsOf(h: *Harness, kind: CutKind, text: []const u8) !Cuts {
    const gpa = testing.allocator;
    const b = try TlsConn.open(h, "api.example.com");
    defer b.close();
    const more = "and the rest of what it says, which is no part of a value.";
    var parts: [3]std.ArrayList(u8) = @splat(.empty);
    defer for (&parts) |*p| p.deinit(gpa);
    const head = &parts[0];
    switch (kind) {
        .length => try head.print(gpa, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{text.len + more.len}),
        .chunks => try head.appendSlice(gpa, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"),
        .events => try head.appendSlice(gpa, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"),
        .gzip => try head.appendSlice(gpa, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\na\r\n\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\r\n"),
        .gzip_events => try head.appendSlice(gpa, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\na\r\n\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\r\n"),
        .messages, .fragments, .compressed_messages => try head.appendSlice(gpa, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_accept_line ++ deflate_line ++ "\r\n"),
    }
    var crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init();
    var said: u32 = 0;
    for (parts[1..], [_][]const u8{ text, more }, 0..) |*out, words, i| switch (kind) {
        .length => try out.appendSlice(gpa, words),
        .chunks => try out.print(gpa, "{x}\r\n{s}\r\n{s}", .{ words.len, words, if (i == 1) "0\r\n\r\n" else "" }),
        .events => try out.print(gpa, "{x}\r\n{s}\n\n\r\n{s}", .{ words.len + 2, words, if (i == 1) "0\r\n\r\n" else "" }),
        .gzip, .gzip_events => {
            // A block as it is, the last one marked so and followed by what ends the stream.
            const end = if (kind.isEvents()) "\n\n" else "";
            const n: u16 = @intCast(words.len + end.len);
            crc.update(words);
            crc.update(end);
            said += n;
            var block: [5]u8 = undefined;
            block[0] = @intCast(i);
            std.mem.writeInt(u16, block[1..3], n, .little);
            std.mem.writeInt(u16, block[3..5], ~n, .little);
            var sums: [8]u8 = undefined;
            std.mem.writeInt(u32, sums[0..4], crc.final(), .little);
            std.mem.writeInt(u32, sums[4..8], said, .little);
            const last: []const u8 = if (i == 1) &sums else "";
            try out.print(gpa, "{x}\r\n{s}{s}{s}{s}\r\n{s}", .{ block.len + n + last.len, &block, words, end, last, if (i == 1) "0\r\n\r\n" else "" });
        },
        .messages => try ws.writeFrame(out, gpa, .text, true, false, null, words),
        .fragments => try ws.writeFrame(out, gpa, if (i == 0) .text else .continuation, i == 1, false, null, words),
        .compressed_messages => try compressedMessage(out, words, .text, true, null),
    };
    const request = if (kind.isSocket()) "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_key_line ++ deflate_line ++ "\r\n" else request_k;
    try b.program.writeAll(request, 5000);
    var asked: [1024]u8 = undefined;
    _ = try TlsConn.read(&b.host, &asked, request.len);
    var cuts: Cuts = .{};
    var owed: usize = 0;
    for (&parts, 0..) |*p, i| {
        try b.host.writeAll(p.items, 5000);
        owed += p.items.len;
        if (i == 0 or (i == 1 and !kind.endsText())) continue;
        try cuts.take(&b.program, owed);
        owed = 0;
    }
    return cuts;
}

test "a program sees the same cuts whether what it guesses starts a value or not" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const other = try Harness.create(reads_with_other_secret, null);
    defer other.destroy();
    const before = "what the program sent, given back: ";
    // The start of the value, and the same with its last character another of the same sort.
    const right = "VAL-k-01234";
    const wrong = "WBM_m.12345";
    for (std.enums.values(CutKind)) |kind| for ([_]usize{ 1, 3, 8, 11 }) |known| {
        var text: [before.len + right.len]u8 = undefined;
        const n = before.len + known;
        @memcpy(text[0..before.len], before);
        @memcpy(text[before.len..n], right[0..known]);
        const seen = try cutsOf(h, kind, text[0..n]);
        const elsewhere = try cutsOf(other, kind, text[0..n]);
        text[n - 1] = wrong[known - 1];
        const guessed = try cutsOf(h, kind, text[0..n]);
        for ([_]*const Cuts{ &elsewhere, &guessed }) |same| {
            testing.expectEqualSlices(usize, same.slice(), seen.slice()) catch |err| {
                std.debug.print("{t}, {d} characters right\n", .{ kind, known });
                return err;
            };
        }
    };
}

test "a reset by either side of a WebSocket in TLS is told to the other at once, and is no goodbye" {
    for ([_]bool{ true, false }) |by_host| {
        const h = try Harness.create(reads_with_secret, null);
        defer h.destroy();
        h.tcp = true;
        h.shared.timeouts.idle_ms = 60_000;
        h.shared.timeouts.tunnel_idle_ms = 60_000;
        const b = try TlsConn.open(h, "api.example.com");
        defer b.close();
        var buf: [4096]u8 = undefined;
        const ask = "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_key_line ++ "\r\n";
        try b.program.writeAll(ask, 5000);
        _ = try TlsConn.read(&b.host, &buf, ask.len);
        const yes = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++ ws_accept_line ++ "\r\n";
        try b.host.writeAll(yes, 5000);
        try testing.expectEqual(yes.len, (try TlsConn.read(&b.program, &buf, yes.len)).len);
        const told = if (by_host) &b.program else &b.host;
        reset(if (by_host) &b.t.host else &b.t.program);
        const n = told.read(&buf, 5000) catch |err| switch (err) {
            // Ravine may close on what it was sent and did not read.
            error.Closed => 0,
            error.TimedOut => return err,
        };
        try testing.expectEqual(@as(usize, 0), n);
        if (by_host) try testing.expect(told.cut_short);
    }
}

test "a host that sends a session ticket before the request's body came still gets the body" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 2000;
    const b = try TlsConn.open(h, "api.example.com");
    defer b.close();
    var buf: [4096]u8 = undefined;
    const head = uploadHead(5);
    try b.program.writeAll(head, 5000);
    try testing.expectEqualStrings(head, try TlsConn.read(&b.host, &buf, head.len));
    // The ticket, which holds no byte of a reply, was all there was to read from the host.
    var ts: c.timespec = .{ .sec = 0, .nsec = 50_000_000 };
    _ = c.nanosleep(&ts, null);
    try b.program.writeAll("body!", 5000);
    try testing.expectEqualStrings("body!", try TlsConn.read(&b.host, &buf, 5));
}

test "what a host sends that answers no request is never given to the next one" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    const request = "HEAD /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    try t.program.write(request);
    _ = try t.host.message(&buf);
    // A body after a reply to HEAD, which has none.
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 46\r\n\r\n";
    try t.host.write(head ++ "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nforged");
    try expectNext(t.program, head);
    // The connection may be closed already: the request then goes nowhere.
    t.program.write("GET /b HTTP/1.1\r\nHost: api.example.com\r\n\r\n") catch |err| switch (err) {
        error.WriteFailed => {},
    };
    try testing.expect(try t.program.ended());
}

test "a reply that lasts until its host closes ends for the program as the host ended it" {
    const reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nthe first half";
    const Way_ = enum { says_so, cuts, falls_silent };
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| {
        for ([_]Way_{ .says_so, .cuts, .falls_silent }) |way| {
            const h = try Harness.create(policy_text, null);
            defer h.destroy();
            h.shared.timeouts.idle_ms = 300;
            const b = try TlsConn.open(h, "api.example.com");
            defer b.close();
            var buf: [4096]u8 = undefined;
            const request = "GET /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
            try b.program.writeAll(request, 5000);
            _ = try TlsConn.read(&b.host, &buf, request.len);
            try b.host.writeAll(reply, 5000);
            switch (way) {
                .says_so => {
                    _ = tls.stls_shutdown(b.host.conn.?);
                    _ = c.shutdown(b.host.fd, c.SHUT.RDWR);
                },
                .cuts => _ = c.shutdown(b.host.fd, c.SHUT.RDWR),
                .falls_silent => {},
            }
            const got = try TlsConn.read(&b.program, &buf, buf.len);
            // The last bytes of a text wait for more, whatever they say, and are not sent when it
            // never comes.
            const whole = if (way == .falls_silent) reply.len - "the first half".len else reply.len;
            try testing.expect(got.len >= whole and std.mem.startsWith(u8, reply, got));
            // Only an end the host said is one for the program: a cut reply reads as cut.
            try testing.expectEqual(way != .says_so, b.program.cut_short);
        }
    }
}

test "a host is told when the program leaves before its reply came" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const b = try TlsConn.open(h, "api.example.com");
    defer b.close();
    var buf: [4096]u8 = undefined;
    const request = "GET /slow HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    try b.program.writeAll(request, 5000);
    _ = try TlsConn.read(&b.host, &buf, request.len);
    _ = tls.stls_shutdown(b.program.conn.?);
    _ = c.shutdown(b.program.fd, c.SHUT.WR);
    try testing.expectEqual(@as(usize, 0), try b.host.read(&buf, 5000));
    // It may still answer, as it could without Ravine: the program may only be done sending.
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    try b.host.writeAll(reply, 5000);
    try testing.expectEqualStrings(reply, try TlsConn.read(&b.program, &buf, reply.len));
}

test "a listener that cannot take the connection waiting for it pauses before it tries again, and stops at once" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "stuck");
    const Stuck = struct {
        var peer: net.Fd = -1;
        /// Puts a socket that is always readable and never gives a connection in the listener's
        /// place: what a listener is on Linux once no descriptor is left.
        fn put(l: *HandoffListener) void {
            var pair: [2]net.Fd = undefined;
            if (!net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair)) return;
            if (c.write(pair[1], "x", 1) != 1) return;
            net.close(l.listener.fd);
            l.listener.fd = pair[0];
            peer = pair[1];
        }
    };
    defer if (Stuck.peer >= 0) net.close(Stuck.peer);
    var l: HandoffListener = undefined;
    const t0 = net.monotonicMs();
    try l.start(h.shared, path, .{ .test_before_thread = Stuck.put });
    var stopped = false;
    defer if (!stopped) l.stop();
    while (l.test_failed_accepts.load(.acquire) < 4) {
        if (net.monotonicMs() - t0 > 10_000) return error.TestUnexpectedResult;
        var nap: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&nap, null);
    }
    // Three whole pauses lie between four tries.
    try testing.expect(net.monotonicMs() - t0 >= 3 * HandoffListener.accept_pause_ms);
    l.stop();
    stopped = true;
}

test "a host named with a final dot is held to the rules of its name, whichever way it is named" {
    const policies = [_]struct { cfg: []const u8, want: []const u8 }{
        .{ .want = "\"host\":\"evil.example\",\"address\":\"\",\"way\":\"refused\",\"why\":\"denied-by-rule\"", .cfg =
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r","rules":[{"id":"no-evil","action":"deny","host":"evil.example"}]}
        },
        // On the list: refused only for the address, which Ravine did not give for it.
        .{ .want = "\"host\":\"evil.example\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"address-not-resolved-for-host\"", .cfg =
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["evil.example"],"roots":"r"}
        },
    };
    const Given = struct { sni: []const u8, proxy: ?[]const u8 = null };
    for (policies, 0..) |p, i| for ([_]Given{
        .{ .sni = "evil.example." },
        .{ .sni = "EVIL.example." },
        // A program told of a proxy names the host there too.
        .{ .sni = "evil.example", .proxy = "evil.example." },
    }) |given| {
        // Named by a proxy request, a limited computer's connection is looked up, not dialed.
        if (i == 1 and given.proxy != null) continue;
        const h = try Harness.create(p.cfg, null);
        defer h.destroy();
        var pair: [2]c.fd_t = undefined;
        try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        defer _ = c.close(pair[1]);
        var hello: std.ArrayList(u8) = .empty;
        defer hello.deinit(testing.allocator);
        try clienthello.build(testing.allocator, &hello, .{ .server_name = given.sni });
        try (Peer{ .fd = pair[1] }).write(hello.items);
        var conn: Connection = .{ .shared = h.shared, .id = 1, .client = .{ .fd = pair[0] }, .asked = if (given.proxy == null) net.Address.loopback(8443) else null, .named = given.proxy, .port = 8443 };
        conn.run();
        conn.leave();
        const lines = try h.lines();
        if (std.mem.find(u8, lines, p.want) == null) {
            std.debug.print("{s}\n", .{lines});
            return error.TestUnexpectedResult;
        }
    };
}

test "a reply with no body passes whatever coding its head names, on a host that gets a secret" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const Case = struct { method: []const u8, reply: []const u8 };
    const cases = [_]Case{
        .{ .method = "HEAD", .reply = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 500\r\n\r\n" },
        .{ .method = "HEAD", .reply = "HTTP/1.1 200 OK\r\nContent-Encoding: compress\r\n\r\n" },
        .{ .method = "GET", .reply = "HTTP/1.1 304 Not Modified\r\nContent-Encoding: br\r\nETag: \"1\"\r\n\r\n" },
        .{ .method = "GET", .reply = "HTTP/1.1 304 Not Modified\r\nContent-Encoding: zstd\r\n\r\n" },
        .{ .method = "GET", .reply = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\n\r\n" },
        .{ .method = "GET", .reply = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" },
        .{ .method = "GET", .reply = "HTTP/1.1 204 No Content\r\nContent-Encoding: gzip\r\n\r\n" },
    };
    var buf: [4096]u8 = undefined;
    for (cases) |case| {
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var request_buf: [128]u8 = undefined;
        try t.program.write(try std.fmt.bufPrint(&request_buf, "{s} /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n", .{case.method}));
        _ = try t.host.message(&buf);
        try t.host.write(case.reply);
        try expectNext(t.program, case.reply);
        // The connection carries another request.
        const again = try t.once("GET /b HTTP/1.1\r\nHost: api.example.com\r\n\r\n", &buf, buf[2048..]);
        try testing.expect(std.mem.endsWith(u8, again.program, "ok"));
    }
}

const deflate_line = "Sec-WebSocket-Extensions: permessage-deflate\r\n";

/// A text or binary message of `plain`, compressed. With `last_block`, its deflate stream ends
/// with a block marked last, as RFC 7692 (7.2.3.4) lets a sender end it.
fn compressedMessage(out: *std.ArrayList(u8), plain: []const u8, opcode: ws.Opcode, last_block: bool, mask: ?[4]u8) !void {
    const gpa = testing.allocator;
    if (last_block) {
        // One stored block, marked last, then the empty byte the RFC asks for.
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        var head: [5]u8 = undefined;
        head[0] = 1;
        std.mem.writeInt(u16, head[1..3], @intCast(plain.len), .little);
        std.mem.writeInt(u16, head[3..5], ~@as(u16, @intCast(plain.len)), .little);
        try bytes.appendSlice(gpa, &head);
        try bytes.appendSlice(gpa, plain);
        try bytes.append(gpa, 0);
        try ws.writeFrame(out, gpa, opcode, true, true, mask, bytes.items);
        return;
    }
    var comp: [1024]u8 = undefined;
    const n = ravine_bench_compress(3, plain.ptr, plain.len, &comp, comp.len, 0);
    try testing.expect(n > 0);
    try ws.writeFrame(out, gpa, opcode, true, true, mask, comp[0..n]);
}

test "a compressed WebSocket message that ends its stream with a last block passes, and so do those after it" {
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try openWebSocket(t, deflate_line);
        for ([_]bool{ true, false, true, true }) |last_block| {
            var frame: std.ArrayList(u8) = .empty;
            defer frame.deinit(testing.allocator);
            try compressedMessage(&frame, "hello from the host", .text, last_block, null);
            try t.host.write(frame.items);
            try expectNext(t.program, frame.items);
        }
        // One that is nothing but a reference to the message before it, twice: the bytes before
        // the stream ended are still there to refer to.
        try t.host.write("\xc1\x05" ++ "\xca\xc0\x14\x02\x00");
        try expectNext(t.program, "\xc1\x05" ++ "\xca\xc0\x14\x02\x00");
        // A value in one is still found.
        if (policy_text.ptr == reads_without_secret.ptr) continue;
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(testing.allocator);
        try compressedMessage(&frame, "echo VAL-k-0123456789abcdef", .text, true, null);
        try t.host.write(frame.items);
        try testing.expect(try t.program.ended());
    }
}

test "a WebSocket's messages are each read apart, whatever came between them could not be" {
    const gpa = testing.allocator;
    SeenDecoders.reset();
    defer SeenDecoders.reset();
    var scratch: [4096]u8 = undefined;
    const Ignore = struct {
        fn line(_: *anyopaque, _: model.Side, _: []const u8) void {}
    };
    var nothing: u8 = 0;
    var body: model.MaybeReader = .{ .reader = SeenDecoders.open(undefined, .{ .format = 1, .name = "messages" }, .request, .messages, .{ .ctx = &nothing, .line = Ignore.line }) };
    defer body.release();
    var tap: Tap = .{ .body = &body, .deflate = true, .scratch = &scratch };
    defer tap.deinit();
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    // A binary message, which is not read, and a text one that is only a reference to its bytes.
    try compressedMessage(&wire, "hello from the host", .binary, false, null);
    try ws.writeFrame(&wire, gpa, .text, true, true, null, "\xca\xc0\x14\x02\x00");
    tap.bytes(wire.items);
    try testing.expectEqualStrings("hello from the host\n", SeenDecoders.request_seen.items);
    // One damaged after its first bytes: what was read of it is no part of the next.
    wire.clearRetainingCapacity();
    try ws.writeFrame(&wire, gpa, .text, true, true, null, "\x00\x04\x00\xfb\xffhalf\xff\xff");
    try ws.writeFrame(&wire, gpa, .text, true, false, null, "next");
    const first = 2 + 5 + "half".len;
    tap.bytes(wire.items[0..first]);
    tap.bytes(wire.items[first..]);
    try testing.expectEqualStrings("hello from the host\nhalf\nnext\n", SeenDecoders.request_seen.items);
    try testing.expectEqual(@as(u64, 1), tap.unread);
    // Frames that break the format stop the reading, which is said once.
    for (0..5) |_| tap.bytes("\xf3\x00");
    try testing.expectEqual(@as(u64, 2), tap.unread);
}

test "what a host says over a WebSocket is read for the record before the program can act on it, in as many pieces as it goes" {
    const gpa = testing.allocator;
    // Reads a reply's text, and looks whether the program has any of what it is told.
    const Early = struct {
        program: net.Fd,
        text: std.ArrayList(u8) = .empty,
        late: usize = 0,

        fn plain(ptr: *anyopaque, bytes: []const u8) void {
            const e: *@This() = @ptrCast(@alignCast(ptr));
            var pfd = [1]c.pollfd{.{ .fd = e.program, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&pfd, 1, 0) > 0) e.late += 1;
            e.text.appendSlice(testing.allocator, bytes) catch return;
        }
        fn endDocument(_: *anyopaque) void {}
        fn finishRequest(_: *anyopaque) model.Unreadable!model.RequestRead {
            return error.Unreadable;
        }
        fn finishReply(_: *anyopaque) model.ReplyRead {
            return .{ .documents = 0, .unread = 0, .lone_halves = 0 };
        }
        fn release(_: *anyopaque) void {}
        const vtable: model.Reader.VTable = .{ .plain = plain, .endDocument = endDocument, .finishRequest = finishRequest, .finishReply = finishReply, .release = release };
    };
    var host: [2]net.Fd = undefined;
    var program: [2]net.Fd = undefined;
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &host));
    defer for (host) |fd| net.close(fd);
    try testing.expect(net.socketpairCloexec(c.AF.UNIX, c.SOCK.STREAM, 0, &program));
    defer for (program) |fd| net.close(fd);
    try net.setNonBlocking(host[0]);
    try net.setNonBlocking(program[0]);
    var from: net.Stream = .{ .fd = host[0] };
    var to: net.Stream = .{ .fd = program[0] };
    var early: Early = .{ .program = program[1] };
    defer early.text.deinit(gpa);
    var body: model.MaybeReader = .{ .reader = .{ .ptr = &early, .vtable = &Early.vtable } };
    var scratch: [4096]u8 = undefined;
    var tap: Tap = .{ .body = &body, .scratch = &scratch };
    defer tap.deinit();
    var frames: HostFrames = .{ .r = null, .set = null, .gpa = gpa };
    defer frames.deinit();
    const buf = try gpa.alloc(u8, read_max);
    defer gpa.free(buf);
    var down: Flow = .{ .from = &from, .to = &to, .buf = buf, .tap = &tap, .frames = &frames };

    // One message, then one larger than the program's socket holds at once.
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(gpa);
    const large = try gpa.alloc(u8, 12 * 1024);
    defer gpa.free(large);
    @memset(large, 'x');
    // The host's end takes either whole.
    for ([_]net.Fd{ host[1], host[0], program[0], program[1] }, [_]c_int{ 64 * 1024, 64 * 1024, 4096, 4096 }) |fd, size| {
        for ([_]c_int{ c.SO.SNDBUF, c.SO.RCVBUF }) |which| try testing.expectEqual(@as(c_int, 0), c.setsockopt(fd, c.SOL.SOCKET, @intCast(which), &size, @sizeOf(c_int)));
    }
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    for ([_][]const u8{ "{\"tool\":\"rm\"}", large }) |text| {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(gpa);
        try ws.writeFrame(&wire, gpa, .text, true, false, null, text);
        try said.appendSlice(gpa, text);
        const peer: Peer = .{ .fd = host[1] };
        try peer.write(wire.items);
        const until = got.items.len + wire.items.len;
        var steps: usize = 0;
        while (got.items.len < until) : (steps += 1) {
            try testing.expect(steps < 1000);
            _ = try down.step(false);
            // The program reads what it has before the next step.
            var piece: [32 * 1024]u8 = undefined;
            while (got.items.len < until) {
                const n = c.recv(program[1], &piece, piece.len, c.MSG.DONTWAIT);
                if (n <= 0) break;
                try got.appendSlice(gpa, piece[0..@intCast(n)]);
            }
        }
        // All of it, once, and none after the program had it.
        try testing.expectEqualStrings(said.items, early.text.items);
        try testing.expectEqual(@as(usize, 0), early.late);
    }
}

test "a host whose whole reply came before the upload ended still gets the rest of the upload" {
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        h.shared.timeouts.idle_ms = 2000;
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var buf: [64 * 1024]u8 = undefined;
        const head = uploadHead(both_ways_total);
        try t.program.write(head);
        try expectNext(t.host, head);
        const reply = "HTTP/1.1 202 Accepted\r\nContent-Length: 2\r\n\r\nok";
        try t.host.write(reply);
        try expectNext(t.program, reply);
        const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = t.program, .total = both_ways_total }});
        defer sender.join();
        defer _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
        var got: usize = 0;
        while (true) {
            const n = try t.host.readSome(&buf);
            if (n == 0) break;
            got += n;
        }
        try testing.expectEqual(@as(usize, both_ways_total), got);
    }
}

test "a host that answers whole, says it closes and reads on gets the whole upload, as Node answers" {
    const Case = struct { body: usize, reply: []const u8 };
    const with_body = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    const without = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const until_close = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nok";
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| for ([_]Case{
        .{ .body = 1_000, .reply = with_body },
        .{ .body = 3_000_000, .reply = with_body },
        .{ .body = 1_000, .reply = without },
        .{ .body = 3_000_000, .reply = without },
        // The end of the reply is the end of what the host says: it only finished sending.
        .{ .body = 1_000, .reply = until_close },
        .{ .body = 3_000_000, .reply = until_close },
    }) |case| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var buf: [64 * 1024]u8 = undefined;
        var head_buf: [128]u8 = undefined;
        const head = try std.fmt.bufPrint(&head_buf, "PUT /upload HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: {d}\r\n\r\n", .{case.body});
        try t.program.write(head);
        try expectNext(t.host, head);
        try t.host.write(case.reply);
        if (case.reply.ptr == until_close.ptr) _ = c.shutdown(t.host.fd, c.SHUT.WR);
        // The body comes in two parts, the first once the whole reply came.
        try expectNext(t.program, case.reply);
        var got: usize = 0;
        for ([_]usize{ case.body / 2, case.body - case.body / 2 }) |part| {
            const until = got + part;
            const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = t.program, .total = part }});
            defer sender.join();
            while (got < until) {
                const n = try t.host.readSome(&buf);
                if (n == 0) break;
                got += n;
            }
            if (got < until) _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
        }
        try testing.expectEqual(case.body, got);
        // No further request is taken on it.
        try testing.expect(try t.program.ended());
    };
}

/// Waits `ms`, as a side of a test that is slow.
fn pauseMs(ms: i64) void {
    var ts: c.timespec = .{ .sec = @divTrunc(ms, 1000), .nsec = @rem(ms, 1000) * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

/// Reads what comes at the host until `want` bytes did, or its end.
fn takenBy(host: Peer, want: usize) !usize {
    var buf: [64 * 1024]u8 = undefined;
    var got: usize = 0;
    while (got < want) {
        const n = try host.readSome(&buf);
        if (n == 0) break;
        got += n;
    }
    return got;
}

test "a host that answers whole, says it closes and is slow to read on gets the whole upload, though its program left once it was sent" {
    const size = 3_000_000;
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    var ts: [3]*TestConn = undefined;
    var senders: [3]std.Thread = undefined;
    const Program = struct {
        fn run(t: *TestConn, leaves: bool) void {
            Sender.run(.{ .peer = t.program, .total = size });
            if (leaves) _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
        }
    };
    for (&ts, &senders, 0..) |*t, *s, i| {
        t.* = try TestConn.open(h, "api.example.com");
        try t.*.program.write(uploadHead(size));
        try expectNext(t.*.host, uploadHead(size));
        const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        // The last one leaves without reading it.
        if (i < 2) {
            try t.*.host.write(reply);
            try expectNext(t.*.program, reply);
        }
        s.* = try std.Thread.spawn(.{}, Program.run, .{ t.*, i > 0 });
        if (i == 2) {
            pauseMs(100);
            try t.*.host.write(reply);
        }
    }
    pauseMs(2500);
    var got: [3]usize = undefined;
    for (ts, &got) |t, *n| n.* = try takenBy(t.host, size);
    for (senders) |s| s.join();
    for (ts) |t| t.close();
    try testing.expectEqual([_]usize{ size, size, size }, got);
}

test "a program that sent its whole upload and left before the reply came has it delivered" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    // More than the host's socket holds, and no more than all the sockets on the way do.
    const size = 14_000;
    try t.program.write(uploadHead(size));
    try expectNext(t.host, uploadHead(size));
    Sender.run(.{ .peer = t.program, .total = size });
    net.close(t.program.fd);
    t.program.fd = -1;
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    pauseMs(200);
    try testing.expectEqual(@as(usize, size), try takenBy(t.host, size));
}

test "an upload to a host that says it closes, and neither reads nor closes, ends when its program leaves" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 60_000;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    const head = uploadHead(100_000_000);
    try t.program.write(head);
    try expectNext(t.host, head);
    const no = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno";
    try t.host.write(no);
    try expectNext(t.program, no);
    // As much of the body as every buffer on the way takes.
    try net.setNonBlocking(t.program.fd);
    const piece: [16 * 1024]u8 = @splat('x');
    var last = net.monotonicMs();
    while (net.monotonicMs() - last < 150) {
        if (c.send(t.program.fd, &piece, piece.len, 0) > 0) last = net.monotonicMs();
    }
    _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
    try waitRecorded(h, "\"kind\":\"closed\"");
}

test "an upload ends when its host closes or its program leaves in the middle, and the other side is told" {
    for ([_]bool{ true, false }) |host_leaves| {
        const h = try Harness.create(reads_with_secret, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(uploadHead(both_ways_total));
        var buf: [4096]u8 = undefined;
        if (host_leaves) {
            const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = t.program, .total = both_ways_total }});
            defer sender.join();
            defer _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
            var got: usize = 0;
            while (got < read_max) got += try t.host.readSome(&buf);
            _ = c.shutdown(t.host.fd, c.SHUT.RDWR);
            try testing.expect(try t.program.ended());
            try waitRecorded(h, "\"why\":\"host-closed-before-reply\"");
        } else {
            // The host has begun to answer, and reads on.
            try t.program.write("some of it");
            try t.host.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nmore\r\n");
            const begun = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n";
            try expectNext(t.program, begun);
            _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
            while (true) {
                if (try t.host.readSome(&buf) == 0) break;
            }
        }
    }
}

test "a program told to send its body sends the whole of it, though the reply came with the word to go on" {
    // As a plain Node server answers: both in one write, before it reads.
    const go_on = "HTTP/1.1 100 Continue\r\n\r\n";
    const size = 3_000_000;
    const head = std.fmt.comptimePrint("PUT /upload HTTP/1.1\r\nHost: api.example.com\r\nExpect: 100-continue\r\nContent-Length: {d}\r\n\r\n", .{size});
    for ([_][]const u8{ reads_without_secret, reads_with_secret }) |policy_text| for ([_][]const u8{ "", "Connection: close\r\n" }) |line| {
        const h = try Harness.create(policy_text, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        try t.program.write(head);
        try expectNext(t.host, head);
        var buf: [64 * 1024]u8 = undefined;
        const answer = try std.fmt.bufPrint(&buf, "{s}HTTP/1.1 200 OK\r\nContent-Length: 2\r\n{s}\r\nok", .{ go_on, line });
        try t.host.write(answer);
        try expectNext(t.program, answer);
        const sender = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = t.program, .total = size }});
        defer sender.join();
        defer _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
        var got: usize = 0;
        while (got < size) {
            const n = try t.host.readSome(&buf);
            if (n == 0) break;
            got += n;
        }
        try testing.expectEqual(size, got);
    };
}

test "a request sent ahead reaches its host though the program then ends its side, and the host is told after it" {
    const first = "GET /1 HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    const second = "GET /2 HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    // What comes after them can never be a whole request.
    for ([_][]const u8{ "", "GET /3 HTTP/1.1\r\nHost: api" }) |half| {
        const h = try Harness.create(reads_with_secret, null);
        defer h.destroy();
        const b = try TlsConn.open(h, "api.example.com");
        defer b.close();
        var buf: [4096]u8 = undefined;
        try b.program.writeAll(try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ first, second, half }), 5000);
        b.program.endWriting(true);
        try testing.expectEqualStrings(first, try TlsConn.read(&b.host, &buf, first.len));
        // Long enough for Ravine to see that the program ended its side.
        pauseMs(100);
        const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
        try b.host.writeAll(reply, 5000);
        try testing.expectEqualStrings(second, try TlsConn.read(&b.host, &buf, second.len));
        // Nothing more comes: the host is told so while it works on the last one.
        try testing.expectEqual(@as(usize, 0), try b.host.read(&buf, 5000));
        try testing.expect(!b.host.cut_short);
        try b.host.writeAll(reply, 5000);
        try testing.expectEqualStrings(reply ++ reply, try TlsConn.read(&b.program, &buf, 2 * reply.len));
    }
}

test "a host that ends its sending side without a goodbye in TLS, and reads on, gets the whole upload" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const b = try TlsConn.open(h, "api.example.com");
    defer b.close();
    const size = 1_000_000;
    var buf: [16 * 1024]u8 = undefined;
    try b.program.writeAll(comptime uploadHead(size), 5000);
    _ = try TlsConn.read(&b.host, &buf, comptime uploadHead(size).len);
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    try b.host.writeAll(reply, 5000);
    _ = c.shutdown(b.host.fd, c.SHUT.WR);
    try testing.expectEqualStrings(reply, try TlsConn.read(&b.program, &buf, reply.len));
    const Upload = struct {
        fn run(s: *net.Stream) void {
            const piece: [10_000]u8 = @splat('x');
            for (0..size / piece.len) |_| s.writeAll(&piece, 5000) catch return;
        }
    };
    const sender = try std.Thread.spawn(.{}, Upload.run, .{&b.program});
    defer sender.join();
    defer _ = c.shutdown(b.t.program.fd, c.SHUT.RDWR);
    var got: usize = 0;
    while (got < size) {
        const n = b.host.read(&buf, 5000) catch break;
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqual(size, got);
}

test "what is left of a body ends at once when its host refuses it, and does not hold up a rule" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 4000;
    const t = try TestConn.make(h, "api.example.com");
    // Run by hand below, in place of its thread.
    t.thread = try std.Thread.spawn(.{}, struct {
        fn none() void {}
    }.none, .{});
    defer t.close();
    defer t.conn.leave();
    const ex = try Exchange.create(&t.conn, t.conn.applied.?);
    defer ex.destroy();
    // The host answered before it was sent the body, and the reply ended as a rule cut the
    // connection: neither side takes or gives anything any more.
    const piece = "body";
    @memcpy(ex.cbuf[0..piece.len], piece);
    ex.upload = .of(.init(.{ .length = 1000 }), ex.cbuf[0..piece.len], .identity);
    ex.program_lost = true;
    for ([_]net.Fd{ t.conn.client.fd, t.conn.upstream.fd }) |fd| try testing.expectEqual(@as(c_int, 0), c.shutdown(fd, c.SHUT.RDWR));
    try ex.sendRest(false);
    try testing.expect(ex.upload.?.refused);
    ex.dropUpload();
}

test "a reply to a request that waits to send its body ends the connection, and no request is taken for the body" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    const head = "PUT /upload HTTP/1.1\r\nHost: api.example.com\r\nExpect: 100-continue\r\nContent-Length: 40\r\n\r\n";
    try t.program.write(head);
    try expectNext(t.host, head);
    const no = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\nno";
    try t.host.write(no);
    try expectNext(t.program, no);
    try testing.expect(try t.program.ended());
    try testing.expectEqual(@as(usize, 0), try t.host.readSome(&buf));
}

test "nothing reaches a host before the program's hello was decided on" {
    const host_fd = try net.listenTcp(net.Address.loopback(0));
    defer net.close(host_fd);
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    h.shared.timeouts.handshake_ms = 700;
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "silent");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const fd = try connectUnix(path);
    defer net.close(fd);
    try (Peer{ .fd = fd }).write(&proxyHeader(net.Address.loopback(net.boundPort(host_fd))));
    try waitRecorded(h, "\"way\":\"refused\",\"why\":\"no-hello-in-time\"");
    // A connection made in all that time would be there to take.
    var pfd = [1]c.pollfd{.{ .fd = host_fd, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
}

test "a hello larger than what the socket holds by default is read whole" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.timeouts.handshake_ms = 1500;
    h.shared.dial = .{ .test_unchecked = true };
    const host_fd = try net.listenTcp(net.Address.loopback(0));
    defer net.close(host_fd);
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "large-hello");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    // A name on every list there is, and a session ticket as large as one is.
    const alpn: [900][]const u8 = @splat("a-protocol-of-16");
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = "example.com", .alpn = &alpn });
    try testing.expect(hello.items.len > 14_000);
    const fd = try connectUnix(path);
    defer net.close(fd);
    const Write = struct {
        fn run(p: Peer, bytes: []const u8) void {
            p.write(bytes) catch return;
        }
    };
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(net.Address.loopback(net.boundPort(host_fd))));
    const writer = try std.Thread.spawn(.{}, Write.run, .{ p, hello.items });
    defer writer.join();
    defer _ = c.shutdown(fd, c.SHUT.RDWR);
    // It reaches the host whole, before what comes after it.
    var pfd = [1]c.pollfd{.{ .fd = host_fd, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 5000));
    const at_host = net.accept(host_fd) orelse return error.TestUnexpectedResult;
    defer net.close(at_host);
    const got = try testing.allocator.alloc(u8, hello.items.len);
    defer testing.allocator.free(got);
    var n: usize = 0;
    while (n < got.len) {
        const k = try (Peer{ .fd = at_host }).readSome(got[n..]);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualSlices(u8, hello.items, got[0..n]);
}

test "a hello larger than what the socket holds by default is answered in TLS on a host that is read" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const offers = comptime blk: {
        @setEvalBranchQuota(20_000);
        const other = "\x10a-protocol-of-16";
        var all: [600 * other.len + 9]u8 = undefined;
        for (0..600) |i| @memcpy(all[i * other.len ..][0..other.len], other);
        @memcpy(all[600 * other.len ..], "\x08http/1.1");
        break :blk all;
    };
    const b = try TlsConn.openWith(h, "api.example.com", &offers);
    defer b.close();
    try testing.expect(b.t.conn.hello_taken > 10_000);
    var buf: [4096]u8 = undefined;
    try b.program.writeAll(request_k, 5000);
    const at_host = try TlsConn.read(&b.host, &buf, request_k.len + 1);
    try testing.expect(std.mem.find(u8, at_host, "x-api-key: VAL-k-0123456789abcdef") != null);
}

test "a program that reads slowly is still told in TLS that its reply ended" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    const b = try TlsConn.open(h, "api.example.com");
    defer b.close();
    var buf: [4096]u8 = undefined;
    const request = "GET /a HTTP/1.1\r\nHost: api.example.com\r\nConnection: close\r\n\r\n";
    try b.program.writeAll(request, 5000);
    _ = try TlsConn.read(&b.host, &buf, request.len);
    // What came with the handshake is out of the way.
    try testing.expectEqual(net.Stream.Step.want_read, try b.program.tryRead(&buf));
    // The reply fills what the program's socket holds, but for less than a goodbye takes: a
    // record is 22 bytes longer than what it carries.
    var room: c_int = 0;
    var room_len: c.socklen_t = @sizeOf(c_int);
    try testing.expectEqual(@as(c_int, 0), c.getsockopt(b.t.conn.client.fd, c.SOL.SOCKET, c.SO.SNDBUF, &room, &room_len));
    const head = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n";
    // Elsewhere than on macOS a socket counts more than the bytes it holds: it is not filled.
    const fills = @as(usize, @intCast(room)) - head.len - 2 * 22 - 10;
    const body = try testing.allocator.alloc(u8, if (builtin.os.tag.isDarwin()) fills else 1024);
    defer testing.allocator.free(body);
    @memset(body, 'x');
    try b.host.writeAll(head, 5000);
    try expectWithin(&b.t.conn.client.written_total, head.len);
    try b.host.writeAll(body, 5000);
    try expectWithin(&b.t.conn.client.written_total, head.len + body.len);
    b.host.endWriting(true);
    // Long enough for the boundary to be done with the reply.
    var ts: c.timespec = .{ .sec = 0, .nsec = 100_000_000 };
    _ = c.nanosleep(&ts, null);
    var n: usize = 0;
    while (true) {
        const k = try b.program.read(&buf, 5000);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqual(head.len + body.len, n);
    try testing.expect(!b.program.cut_short);
}

/// Waits until the other thread's count at `count` is `want`.
fn expectWithin(count: *const u64, want: u64) !void {
    const deadline = net.deadlineIn(5000);
    while (@atomicLoad(u64, count, .acquire) != want) {
        _ = try net.leftMs(deadline);
        var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&ts, null);
    }
}

test "a model reply in a coding that is not read is said not read" {
    SeenDecoders.reset();
    defer SeenDecoders.reset();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["api.anthropic.com"],"model_hosts":["api.anthropic.com"],"roots":"r"}
    , SeenDecoders.decoders());
    defer h.destroy();
    for ([_][]const u8{ "compress", "gzip" }) |coding| {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        var buf: [4096]u8 = undefined;
        try t.program.write("GET /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n");
        _ = try t.host.message(&buf);
        var reply_buf: [256]u8 = undefined;
        const reply = try std.fmt.bufPrint(&reply_buf, "HTTP/1.1 200 OK\r\nContent-Encoding: {s}\r\nContent-Length: 9\r\n\r\nnot gzip!", .{coding});
        try t.host.write(reply);
        try expectNext(t.program, reply);
    }
    var at: usize = 0;
    for (0..2) |_| {
        const deadline = net.deadlineIn(5000);
        while (std.mem.findPos(u8, try h.lines(), at, "\"not_read\":1") == null) _ = net.leftMs(deadline) catch return error.NotRecorded;
        at = std.mem.findPos(u8, try h.lines(), at, "\"not_read\":1").? + 1;
    }
}

/// Counts what is allocated through it, now and at most.
const Counting = struct {
    child: std.mem.Allocator,
    now: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn add(self: *Counting, n: usize) void {
        const v = self.now.fetchAdd(n, .monotonic) + n;
        var p = self.peak.load(.monotonic);
        while (v > p) p = self.peak.cmpxchgWeak(p, v, .monotonic, .monotonic) orelse break;
    }
    fn sub(self: *Counting, n: usize) void {
        _ = self.now.fetchSub(n, .monotonic);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.add(len);
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        if (new_len > memory.len) self.add(new_len - memory.len) else self.sub(memory.len - new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        if (new_len > memory.len) self.add(new_len - memory.len) else self.sub(memory.len - new_len);
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.sub(memory.len);
    }
};

/// Writes a deflate stream bit by bit.
const Bits = struct {
    out: *std.ArrayList(u8),
    acc: u32 = 0,
    n: u6 = 0,

    /// `count` bits of `value`, the low one first.
    fn put(b: *Bits, value: u32, count: u6) !void {
        b.acc |= value << @intCast(b.n);
        b.n += count;
        while (b.n >= 8) {
            try b.out.append(testing.allocator, @truncate(b.acc));
            b.acc >>= 8;
            b.n -= 8;
        }
    }
    /// A Huffman code of `len` bits, its high bit first.
    fn code(b: *Bits, value: u32, len: u6) !void {
        var i: u6 = len;
        while (i > 0) {
            i -= 1;
            try b.put((value >> @intCast(i)) & 1, 1);
        }
    }
};

/// `a\n` and `copies` copies of 258 bytes from two bytes back, in one deflate block of fixed
/// codes: a long list, about 650 times smaller than what it decodes to.
fn longList(out: *std.ArrayList(u8), copies: usize) !usize {
    var bits: Bits = .{ .out = out };
    try bits.put(1, 1);
    try bits.put(1, 2);
    try bits.code(0x30 + 'a', 8);
    try bits.code(0x30 + '\n', 8);
    for (0..copies) |_| {
        try bits.code(0b11000101, 8);
        try bits.code(1, 5);
    }
    try bits.code(0, 7);
    try bits.put(0, 7);
    return 2 + 258 * copies;
}

test "requests read whole before they are sent share one bound, past which one is refused" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    const piece: [1024 * 1024]u8 = @splat(' ');
    const head = std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nContent-Length: {d}\r\n\r\n", .{piece.len + 2});
    h.shared.kept.max = 2 * piece.len + 64 * 1024;
    var ts: [3]*TestConn = undefined;
    var opened: usize = 0;
    var closed: usize = 0;
    defer for (ts[closed..opened]) |t| t.close();
    // Two that send all but the end, and are waited for.
    for (ts[0..2]) |*t| {
        t.* = try TestConn.open(h, "api.anthropic.com");
        opened += 1;
        try t.*.program.write(head);
        try t.*.program.write(&piece);
    }
    try expectKept(h, 2 * piece.len);
    // A third does not fit: it is told so, and what it held is free again.
    ts[2] = try TestConn.open(h, "api.anthropic.com");
    opened += 1;
    try ts[2].program.write(head);
    const more = try std.Thread.spawn(.{}, Sender.run, .{Sender{ .peer = ts[2].program, .total = piece.len + 2 }});
    var buf: [4096]u8 = undefined;
    const refused = try ts[2].program.message(&buf);
    _ = c.shutdown(ts[2].program.fd, c.SHUT.RDWR);
    more.join();
    try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 503 "));
    try testing.expect(std.mem.find(u8, refused, "\r\nRetry-After: 1\r\n") != null);
    try testing.expect(std.mem.find(u8, refused, "other requests of this computer") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"too-many-read-before-sending\"") != null);
    try expectKept(h, 2 * piece.len);
    // One of the first ends: it goes to its host, and what it held is free before the reply came.
    try ts[0].program.write("{}");
    var got: usize = 0;
    while (got < head.len + piece.len + 2) {
        const n = try ts[0].host.readSome(&buf);
        if (n == 0) break;
        got += n;
    }
    try expectKept(h, piece.len);
    // One whose program leaves gives back what it held.
    ts[0].close();
    closed += 1;
    ts[1].close();
    closed += 1;
    try expectKept(h, 0);
}

/// Waits until the computer's connections keep `want` bytes.
fn expectKept(h: *Harness, want: usize) !void {
    const deadline = net.deadlineIn(5000);
    while (h.shared.kept.held.load(.acquire) != want) {
        _ = net.leftMs(deadline) catch return testing.expectEqual(want, h.shared.kept.held.load(.acquire));
        var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&ts, null);
    }
}

test "what fits the shared bound is counted, whatever does not fit is tried at the same moment" {
    const h = try Harness.create(reads_without_secret, null);
    defer h.destroy();
    h.shared.kept.max = 2;
    const TooLarge = struct {
        shared: *Shared,
        stop: std.atomic.Value(bool) = .init(false),
        fitted: bool = false,
        fn run(t: *@This()) void {
            var share: Share = .{ .room = &t.shared.kept };
            defer share.drop();
            while (!t.stop.load(.acquire)) if (share.add(3)) {
                t.fitted = true;
            };
        }
    };
    var other: TooLarge = .{ .shared = h.shared };
    const thread = try std.Thread.spawn(.{}, TooLarge.run, .{&other});
    var refused: usize = 0;
    var share: Share = .{ .room = &h.shared.kept };
    for (0..200_000) |_| {
        if (!share.add(2)) refused += 1;
        share.drop();
    }
    other.stop.store(true, .release);
    thread.join();
    try testing.expectEqual(@as(usize, 0), refused);
    try testing.expect(!other.fitted);
}

test "a request that comes slowly gives its room back once others need it, and not before" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    h.shared.kept.max = 200 * 1024;
    h.shared.timeouts.slow_body_ms = 100;
    const slow = try TestConn.open(h, "api.anthropic.com");
    defer slow.close();
    const head = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nContent-Length: 90000\r\n\r\n";
    const part: [80_000]u8 = @splat(' ');
    try slow.program.write(head);
    try slow.program.write(&part);
    try expectKept(h, part.len);
    var ts: c.timespec = .{ .sec = 0, .nsec = 300_000_000 };
    _ = c.nanosleep(&ts, null);
    try testing.expectEqual(part.len, h.shared.kept.held.load(.acquire));
    // Another takes the rest of what may be kept past half.
    const other = try TestConn.open(h, "api.anthropic.com");
    defer other.close();
    try other.program.write(head);
    try other.program.write(part[0..40_000]);
    var buf: [4096]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, try slow.program.message(&buf), "HTTP/1.1 408 "));
    try expectKept(h, 40_000);
}

test "a compressed reply held whole takes no more memory than a few reads, however much it decodes to" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    var counting: Counting = .{ .child = std.heap.page_allocator };
    h.shared.gpa = counting.allocator();
    defer h.shared.gpa = testing.allocator;
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(testing.allocator);
    const decoded = try longList(&coded, 65_000);
    try testing.expect(decoded > 15 * 1024 * 1024 and coded.items.len <= 1024 * 1024);
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    try t.program.write(request_k);
    _ = try t.host.message(&buf);
    const before = counting.now.load(.monotonic);
    counting.peak.store(before, .monotonic);
    var head_buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Encoding: deflate\r\nContent-Length: {d}\r\n\r\n", .{coded.items.len});
    try t.host.write(head);
    try t.host.write(coded.items);
    const back = try testing.allocator.alloc(u8, head.len + coded.items.len);
    defer testing.allocator.free(back);
    var n: usize = 0;
    while (n < back.len) {
        const k = try t.program.readSome(back[n..]);
        if (k == 0) break;
        n += k;
    }
    // No value in it: it goes on as it came.
    try testing.expect(std.mem.endsWith(u8, back[0..n], coded.items));
    const peak = counting.peak.load(.monotonic) - before;
    if (peak > 1024 * 1024) std.debug.print("took {d} KiB\n", .{peak >> 10});
    try testing.expect(peak <= 1024 * 1024);
    try expectKept(h, 0);
}

test "an event of a compressed stream reaches the program, though nothing comes next" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    try t.program.write(request_k);
    _ = try t.host.message(&buf);
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n";
    try t.host.write(head);
    try expectNext(t.program, head);
    const gzip_head = "a\r\n\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\r\n";
    try t.host.write(gzip_head);
    var owed: []const u8 = gzip_head;
    // Each ends with letters of the value, which could be its start.
    for ([_][]const u8{ "data: all good so far VAL-\n\n", "data: 0123\r\n\r\n" }) |event| {
        var chunk_buf: [128]u8 = undefined;
        var len: [2]u8 = undefined;
        var not: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(event.len), .little);
        std.mem.writeInt(u16, &not, ~@as(u16, @intCast(event.len)), .little);
        const chunk = try std.fmt.bufPrint(&chunk_buf, "{x}\r\n\x00{s}{s}{s}\r\n", .{ event.len + 5, &len, &not, event });
        try t.host.write(chunk);
        // What the gzip stream starts with waits for its first text.
        try expectNext(t.program, owed);
        owed = "";
        try expectNext(t.program, chunk);
    }
    // A value still ends the reply.
    var chunk_buf: [128]u8 = undefined;
    try t.host.write(try std.fmt.bufPrint(&chunk_buf, "{x}\r\n\x00\x16\x00\xe9\xffVAL-k-0123456789abcdef\r\n", .{22 + 5}));
    try testing.expect(try t.program.ended());
}

test "each part of a compressed reply that streams reaches the program, though nothing comes next" {
    const gpa = testing.allocator;
    const part_len = 23;
    // Lines of JSON, and an array sent bit by bit. Two parts end with letters of the value, which
    // could be its start.
    const lines = "{\"n\":1,\"s\":\"all good\"}\n" ++ "{\"n\":2,\"s\":\"so VAL-k\"}\n" ++ "{\"n\":3,\"s\":\"the last\"}\n";
    const array = "[{\"n\":1,\"s\":\"all good\"}" ++ ",{\"n\":2,\"s\":\"so far VAL" ++ "-k-0\"},{\"n\":3,\"s\":\"to\"}";
    comptime std.debug.assert(lines.len == 3 * part_len and array.len == 3 * part_len);
    const Reply = struct { content_type: []const u8, text: []const u8 };
    const Coded = struct { name: []const u8, coding: decode.Coding, kind: c_int };
    for ([_]Reply{
        .{ .content_type = "application/x-ndjson", .text = lines },
        .{ .content_type = "application/json", .text = array },
    }) |reply| for ([_]Coded{
        .{ .name = "gzip", .coding = .gzip, .kind = 1 },
        .{ .name = "deflate", .coding = .deflate, .kind = 2 },
        .{ .name = "zstd", .coding = .zstd, .kind = 4 },
        .{ .name = "br", .coding = .br, .kind = 5 },
    }) |coded| {
        errdefer std.debug.print("{s} in {s}\n", .{ reply.content_type, coded.name });
        const h = try Harness.create(reads_with_secret, null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var buf: [4096]u8 = undefined;
        try t.program.write(request_k);
        _ = try t.host.message(&buf);
        var head_buf: [256]u8 = undefined;
        const head = try std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Encoding: {s}\r\nTransfer-Encoding: chunked\r\n\r\n", .{ reply.content_type, coded.name });
        try t.host.write(head);
        try expectNext(t.program, head);
        var comp: [1024]u8 = undefined;
        const comp_len = ravine_bench_compress(coded.kind, reply.text.ptr, reply.text.len, &comp, comp.len, part_len);
        try testing.expect(comp_len > 0);
        // Each part goes with all it takes to decode it.
        var dec = try decode.Decoder.init(coded.coding, 1024);
        defer dec.deinit();
        var decoded: struct {
            n: usize = 0,
            pub fn plain(d: *@This(), bytes: []const u8) void {
                d.n += bytes.len;
            }
        } = .{};
        var scratch: [1024]u8 = undefined;
        var at: usize = 0;
        for (1..4) |part| {
            const from = at;
            while (decoded.n < part * part_len) : (at += 1) try dec.feed(comp[at..][0..1], &scratch, &decoded);
            var chunk: std.ArrayList(u8) = .empty;
            defer chunk.deinit(gpa);
            try chunk.print(gpa, "{x}\r\n{s}\r\n", .{ at - from, comp[from..at] });
            try t.host.write(chunk.items);
            try expectNext(t.program, chunk.items);
        }
    };
}

test "requests sent before the reply to the first came are each answered, a large one included" {
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    const size = 1024 * 1024;
    const first = "GET /1 HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    const third = "GET /3 HTTP/1.1\r\nHost: api.example.com\r\n\r\n";
    const All = struct {
        fn run(p: Peer) void {
            p.write(first ++ comptime uploadHead(size)) catch return;
            Sender.run(.{ .peer = p, .total = size });
            p.write(third) catch return;
        }
    };
    const sender = try std.Thread.spawn(.{}, All.run, .{t.program});
    defer sender.join();
    defer _ = c.shutdown(t.program.fd, c.SHUT.RDWR);
    try expectNext(t.host, first);
    // Long enough for what comes after it to be there.
    var ts: c.timespec = .{ .sec = 0, .nsec = 50_000_000 };
    _ = c.nanosleep(&ts, null);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n1");
    try expectNext(t.program, "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n1");
    try expectNext(t.host, uploadHead(size));
    var buf: [16 * 1024]u8 = undefined;
    var got: usize = 0;
    while (got < size) {
        const n = try t.host.readSome(buf[0..@min(buf.len, size - got)]);
        try testing.expect(n > 0 and std.mem.allEqual(u8, buf[0..n], 'x'));
        got += n;
    }
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n2");
    try expectNext(t.program, "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n2");
    try expectNext(t.host, third);
    try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n3");
    try expectNext(t.program, "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n3");
}

test "a program that reads a large reply slowly gets the whole of it, as long as it reads" {
    const gpa = testing.allocator;
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    h.shared.timeouts.idle_ms = 400;
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [64 * 1024]u8 = undefined;
    try t.program.write(request_k);
    _ = try t.host.message(&buf);
    const plain = try gpa.alloc(u8, 900 * 1024);
    defer gpa.free(plain);
    var prng = std.Random.DefaultPrng.init(7);
    for (plain) |*b| b.* = 'a' + prng.random().uintLessThan(u8, 26);
    // Kept whole while it is searched, then sent.
    const coded = try stored.encode(gpa, .gzip, plain);
    defer gpa.free(coded);
    var head_buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{coded.len});
    try t.host.write(head);
    try t.host.write(coded);
    var got: usize = 0;
    while (got < head.len + coded.len) {
        // A tenth of the reply each time: all of it takes more than twice the idle limit.
        var ts: c.timespec = .{ .sec = 0, .nsec = 100_000_000 };
        _ = c.nanosleep(&ts, null);
        const until = got + coded.len / 10;
        while (got < @min(until, head.len + coded.len)) {
            const n = try t.program.readSome(&buf);
            if (n == 0) return testing.expectEqual(head.len + coded.len, got);
            got += n;
        }
    }
}

test "a certificate is taken by a computer whose clock stood still through sleeps and pauses, however long" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    const now = @divTrunc(net.nowMs(), 1000);
    // The computer started a week ago: its own clock reads no less than that.
    const started = now - 7 * 86400;
    h.shared.authority = try mint.Authority.create(testing.allocator, @splat(0x42), "Ravine test CA", started, authority_days);
    defer h.shared.authority.deinit(testing.allocator);
    h.shared.leaf_key = try mint.KeyPair.generateDeterministic(@splat(0x24));
    const issuer = try std.crypto.Certificate.parse(.{ .buffer = h.shared.authority.cert, .index = 0 });

    // A host used all week, whose certificate is due.
    var buf: [leaf_der_max]u8 = undefined;
    _ = try h.shared.leafFor("api.anthropic.com", &buf);
    h.shared.leaves.items[0].made = now - leaf_used_days * 86400;

    for ([_]i64{ 0, 23, 25, 62, 7 * 24 }) |hours| {
        for ([_][]const u8{ "api.anthropic.com", "new.example" }) |host| {
            errdefer std.debug.print("{d} h behind: {s}\n", .{ hours, host });
            const leaf = try std.crypto.Certificate.parse(.{ .buffer = try h.shared.leafFor(host, &buf), .index = 0 });
            // What a program inside checks, by the computer's clock.
            try leaf.verify(issuer, now - hours * 3600);
        }
    }
}

test "HIGH-2: compressed WebSocket raw-wire guard catches hex, escaped, and UTF-16 secrets" {
    const gpa = testing.allocator;
    const secret = "VAL-k-0123456789abcdef";
    const mask: [secret.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = secret, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(gpa);

    var hex_enc: std.ArrayList(u8) = .empty;
    defer hex_enc.deinit(gpa);
    var url_enc: std.ArrayList(u8) = .empty;
    defer url_enc.deinit(gpa);
    var json_enc: std.ArrayList(u8) = .empty;
    defer json_enc.deinit(gpa);
    var utf16le: std.ArrayList(u8) = .empty;
    defer utf16le.deinit(gpa);
    var utf16be: std.ArrayList(u8) = .empty;
    defer utf16be.deinit(gpa);
    for (secret) |b| {
        try hex_enc.print(gpa, "{x:0>2}", .{b});
        try url_enc.print(gpa, "%{X:0>2}", .{b});
        try json_enc.print(gpa, "\\u00{x:0>2}", .{b});
        try utf16le.appendSlice(gpa, &.{ b, 0 });
        try utf16be.appendSlice(gpa, &.{ 0, b });
    }

    // With `r = null, set = &set`, ONLY `HostFrames.raw` searches compressed frame wire bytes.
    for ([_][]const u8{ hex_enc.items, url_enc.items, json_enc.items, utf16le.items, utf16be.items }) |payload| {
        var frames: HostFrames = .{ .r = null, .set = &set, .gpa = gpa, .split = .{ .allow_deflate = true } };
        defer frames.deinit();
        // Stored raw-deflate block (keeps `payload` verbatim on the wire) inside a permessage-deflate WS frame.
        var blocks: std.ArrayList(u8) = .empty;
        defer blocks.deinit(gpa);
        var hdr: [5]u8 = .{ 0x00, 0, 0, 0, 0 };
        std.mem.writeInt(u16, hdr[1..3], @intCast(payload.len), .little);
        std.mem.writeInt(u16, hdr[3..5], ~@as(u16, @intCast(payload.len)), .little);
        try blocks.appendSlice(gpa, &hdr);
        try blocks.appendSlice(gpa, payload);
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(gpa);
        try ws.writeFrame(&wire, gpa, .binary, true, true, null, blocks.items);
        const got = frames.feed(wire.items, 1000);
        if (got) |_| {
            try testing.expectError(error.ValueInCompressedFrame, frames.finish());
        } else |err| {
            try testing.expectEqual(error.ValueInCompressedFrame, err);
        }
    }
}

test "MEDIUM-2: foreignCredential catches bearer_token, $access_token, $oauth_token, auth_token, and whitespace-padded query params" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const cases = [_][]const u8{
        "GET /v1/models?bearer_token=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?$access_token=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?$oauth_token=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?auth_token=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?%20api_key=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?+key=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
        "GET /v1/models?%20%20key+=xyz HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n",
    };
    for (cases) |req| {
        errdefer std.debug.print("MEDIUM-2 failed for: {s}\n", .{req});
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(req, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    }
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"query\"") != null);
}

test "HIGH-2: relayHeldWhole strips hex secret hidden in gzip FCOMMENT" {
    const gpa = testing.allocator;
    const h = try Harness.create(reads_with_secret, null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var buf: [4096]u8 = undefined;
    try t.program.write(request_k);
    _ = try t.host.message(&buf);

    const secret = "VAL-k-0123456789abcdef";
    var hex_secret: [secret.len * 2]u8 = undefined;
    for (secret, 0..) |b, i| {
        _ = std.fmt.bufPrint(hex_secret[2 * i ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    }
    const clean_gz = try stored.encode(gpa, .gzip, "{\"ok\":true}");
    defer gpa.free(clean_gz);
    var gz_comment: std.ArrayList(u8) = .empty;
    defer gz_comment.deinit(gpa);
    try gz_comment.appendSlice(gpa, clean_gz[0..10]);
    gz_comment.items[3] |= 0x10; // FCOMMENT
    try gz_comment.appendSlice(gpa, &hex_secret);
    try gz_comment.append(gpa, 0);
    try gz_comment.appendSlice(gpa, clean_gz[10..]);

    var head_buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz_comment.items.len});
    try t.host.write(head);
    try t.host.write(gz_comment.items);
    const got = try t.program.message(&buf);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK\r\n"));
    // The rewritten gzip body must NOT contain the hex secret from FCOMMENT.
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, got, &hex_secret));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"kind\":\"reply-rewritten\",\"why\":\"value-in-a-compressed-reply\"") != null);
}

test "JUDGE LOW-4: HostFrames.finishCompressed flushes pending escaped raw bytes before releasing a live message" {
    const gpa = testing.allocator;
    const secret = "VAL-k-0123456789abcdef";
    const mask: [secret.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = secret, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(gpa);
    // Trailing semicolon-less HTML numeric entity `&#102` ('f') completes `secret` only when flushed.
    const payload = "VAL-k-0123456789abcde&#102";
    var blocks: std.ArrayList(u8) = .empty;
    defer blocks.deinit(gpa);
    var hdr: [5]u8 = .{ 0x00, 0, 0, 0, 0 };
    std.mem.writeInt(u16, hdr[1..3], @intCast(payload.len), .little);
    std.mem.writeInt(u16, hdr[3..5], ~@as(u16, @intCast(payload.len)), .little);
    try blocks.appendSlice(gpa, &hdr);
    try blocks.appendSlice(gpa, payload);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try ws.writeFrame(&wire, gpa, .binary, true, true, null, blocks.items);

    // Must fail on `feed` (during `finishCompressed`), BEFORE connection close / `frames.finish()`!
    var frames: HostFrames = .{ .r = null, .set = &set, .gpa = gpa, .split = .{ .allow_deflate = true } };
    defer frames.deinit();
    try testing.expectError(error.ValueInCompressedFrame, frames.feed(wire.items, 1000));
    try testing.expectEqual(@as(usize, 0), frames.outgoing().len);
}
