//! Which ports a follower of protocol v8 is told nothing of: the `.preview` ports, which its
//! snapshots leave out. The state forgets a port once it is closed, while the ring still holds the
//! events that name it, so the ids are kept here: of the ports open, and of those closed since
//! the ring's oldest event.

const std = @import("std");
const engine = @import("engine");

const api = engine.api;
const core = engine.core;

pub const PreviewPorts = struct {
    const closed_cap = core.limits.ports * 2;

    const Closed = struct {
        port: api.PortId = @fromBackingInt(0),
        seq: u64 = 0,
    };

    active: [core.limits.ports]api.PortId = @splat(@fromBackingInt(0)),
    active_len: usize = 0,
    closed: [closed_cap]Closed = @splat(.{}),
    closed_len: usize = 0,
    /// The last event that closed a port this no longer knows, or never knew: any port named up
    /// to it may be a preview.
    evicted_seq: u64 = 0,
    /// The last event read, or null before the first `sync`.
    synced_seq: ?u64 = null,

    /// Reads the events of `st`'s ring not read yet, or the whole ring when it no longer holds
    /// them all.
    pub fn sync(self: *PreviewPorts, st: *const core.State) void {
        const oldest = st.ring.oldest();
        const reaches = if (self.synced_seq) |s| s <= st.ring.last and (s == st.ring.last or s + 1 >= oldest) else false;
        if (!reaches) self.* = .{};
        const from = if (self.synced_seq) |s| s + 1 else oldest;
        var seq = from;
        while (seq <= st.ring.last) : (seq += 1) {
            const rec = st.ring.get(seq) orelse continue;
            switch (rec.event) {
                .port_opening => |*p| if (isPreview(p.kind)) self.addActive(p.id),
                .port_closed => |e| if (self.removeActive(e.port)) {
                    self.addClosed(e.port, seq, oldest);
                } else if (!reaches and kindOf(st, e.port) == null) {
                    self.evicted_seq = @max(self.evicted_seq, seq);
                },
                else => {},
            }
        }
        if (from <= st.ring.last) self.pruneClosed(oldest);
        for (st.ports.constSlice()) |*p| {
            if (isPreview(p.kind)) self.addActive(p.id);
        }
        self.synced_seq = st.ring.last;
    }

    /// Whether event `seq`, which names `port`, is kept from a follower of protocol v8.
    pub fn hides(self: *const PreviewPorts, st: *const core.State, port: api.PortId, seq: u64) bool {
        if (kindOf(st, port)) |kind| if (isPreview(kind)) return true;
        for (self.active[0..self.active_len]) |p| if (p == port) return true;
        for (self.closed[0..self.closed_len]) |entry| if (entry.port == port) return true;
        return seq <= self.evicted_seq;
    }

    fn isPreview(kind: api.PortKind) bool {
        return switch (kind) {
            .preview => true,
            .forward, .oneshot_callback => false,
        };
    }

    /// The kind of `port`, null when the state holds no such port.
    fn kindOf(st: *const core.State, port: api.PortId) ?api.PortKind {
        for (st.ports.constSlice()) |*p| if (p.id == port) return p.kind;
        return null;
    }

    fn addActive(self: *PreviewPorts, port: api.PortId) void {
        for (self.active[0..self.active_len]) |p| if (p == port) return;
        if (self.active_len == self.active.len) return;
        self.active[self.active_len] = port;
        self.active_len += 1;
    }

    fn removeActive(self: *PreviewPorts, port: api.PortId) bool {
        for (self.active[0..self.active_len], 0..) |p, i| {
            if (p != port) continue;
            self.active_len -= 1;
            self.active[i] = self.active[self.active_len];
            return true;
        }
        return false;
    }

    /// Keeps `port`, closed by event `seq`. With no room left once the ports the ring no longer
    /// names are gone, the one closed longest ago gives its place, and `evicted_seq` covers it.
    fn addClosed(self: *PreviewPorts, port: api.PortId, seq: u64, oldest: u64) void {
        for (self.closed[0..self.closed_len]) |*entry| {
            if (entry.port != port) continue;
            entry.seq = @max(entry.seq, seq);
            return;
        }
        if (self.closed_len == self.closed.len) self.pruneClosed(oldest);
        var at = self.closed_len;
        if (at == self.closed.len) {
            at = 0;
            for (self.closed[1..], 1..) |entry, i| {
                if (entry.seq < self.closed[at].seq) at = i;
            }
            self.evicted_seq = @max(self.evicted_seq, self.closed[at].seq);
        } else self.closed_len += 1;
        self.closed[at] = .{ .port = port, .seq = seq };
    }

    fn pruneClosed(self: *PreviewPorts, oldest: u64) void {
        var i: usize = 0;
        while (i < self.closed_len) {
            if (self.closed[i].seq < oldest) {
                self.closed_len -= 1;
                self.closed[i] = self.closed[self.closed_len];
            } else {
                i += 1;
            }
        }
    }
};
