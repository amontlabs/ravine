//! Numbered events and the ring of recent ones (`numbered-events`). A client is the state at
//! number N plus every event after N. A read of the ring checks the number of every slot it hands
//! out, and a client whose next event has left the ring, or who follows another history, is told
//! to start again from the whole state.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const moves = @import("moves.zig");
const limits = @import("limits.zig");
const checked = @import("checked.zig");
const Planted = @import("planted.zig").Planted;

pub const capacity = limits.events;
/// The highest event number. It stays far enough below the top of `u64` that a walk over the
/// ring never overflows.
pub const seq_max: u64 = std.math.maxInt(u64) - capacity;

pub const Ring = struct {
    /// The number of the last event put out, 0 before the first.
    last: u64 = 0,
    /// A client whose last event is before this one starts from the whole state, as one left behind
    /// does: 0 until a saved state is read, then the last event read that shows a computer paused
    /// with no cause. The save may have left the cause out (`codec.formatOf`), and no client is shown
    /// a pause without what it said.
    clients_from: u64 = 0,
    slots: [capacity]api.EventRecord = undefined,

    pub const max_encoded_size = 8 + 2 + capacity * api.maxEncodedSize(api.EventRecord);

    /// The number of the oldest event still in the ring.
    pub fn oldest(self: *const Ring) u64 {
        if (self.last <= capacity) return 1;
        return self.last - capacity + 1;
    }

    /// Reserves the next slot in the ring, setting its sequence number and clearing `ends_input`,
    /// so the caller can initialize `slot.event` in place without copying a whole `api.Event`.
    pub fn nextSlot(self: *Ring) checked.Overflow!*api.EventRecord {
        const seq = try checked.add(u64, self.last, 1);
        if (seq > seq_max) return error.Overflow;
        const slot = &self.slots[checked.ringSlot(seq, capacity)];
        slot.seq = ids.make(ids.EventSeq, seq);
        slot.ends_input = false;
        self.last = seq;
        return slot;
    }

    pub fn append(self: *Ring, event: *const api.Event) checked.Overflow!u64 {
        const slot = try self.nextSlot();
        slot.event = event.*;
        return ids.raw(slot.seq);
    }

    /// Marks the last event as the end of its input.
    pub fn markEnd(self: *Ring) void {
        std.debug.assert(self.last > 0);
        self.slots[checked.ringSlot(self.last, capacity)].ends_input = true;
    }

    /// The event numbered `seq`, if the ring still holds it.
    pub fn get(self: *const Ring, seq: u64) ?*const api.EventRecord {
        if (seq == 0 or seq > self.last or seq < self.oldest()) return null;
        const slot = &self.slots[checked.ringSlot(seq, capacity)];
        if (ids.raw(slot.seq) != seq) return null;
        return slot;
    }

    /// Sets `clients_from` for the events just read.
    pub fn setClientsFrom(self: *Ring) void {
        self.clients_from = 0;
        if (self.last == 0) return;
        var seq = self.oldest();
        while (seq <= self.last) : (seq += 1) {
            const told = api.stateTold(&self.slots[checked.ringSlot(seq, capacity)].event) orelse continue;
            if (told.pause_cause == null and moves.keepsPauseCause(told.state)) self.clients_from = seq;
        }
    }

    pub fn encodeWire(self: *const Ring, w: anytype) api.EncodeError!void {
        return self.encodeWireWith(w, encodeSlot);
    }

    pub fn encodeWireWith(self: *const Ring, w: anytype, comptime encodeRecord: anytype) api.EncodeError!void {
        try api.encode(w, u64, &self.last);
        const count: u16 = if (self.last == 0) 0 else checked.narrow(u16, self.last - self.oldest() + 1) catch |err| switch (err) {
            error.Overflow => return error.NoSpace,
        };
        try api.encode(w, u16, &count);
        var seq = self.oldest();
        while (seq <= self.last) : (seq += 1) {
            try encodeRecord(w, &self.slots[checked.ringSlot(seq, capacity)]);
        }
    }

    fn encodeSlot(w: anytype, slot: *const api.EventRecord) api.EncodeError!void {
        return api.encode(w, api.EventRecord, slot);
    }

    pub fn decodeWire(out: *Ring, r: *api.Reader) api.DecodeError!void {
        return out.decodeWireWith(r, decodeSlot);
    }

    pub fn decodeWireWith(out: *Ring, r: *api.Reader, comptime decodeRecord: anytype) api.DecodeError!void {
        out.last = try r.int(u64);
        out.clients_from = 0;
        if (out.last > seq_max) return error.InvalidTag;
        const count = try r.int(u16);
        const expected: u64 = if (out.last == 0) 0 else out.last - out.oldest() + 1;
        if (count != expected) return error.InvalidTag;
        var seq = out.oldest();
        while (seq <= out.last) : (seq += 1) {
            const slot = &out.slots[checked.ringSlot(seq, capacity)];
            try decodeRecord(r, slot);
            if (ids.raw(slot.seq) != seq) return error.InvalidTag;
        }
        // A saved state is taken between inputs: its last event ends an input.
        if (out.last > 0 and !out.slots[checked.ringSlot(out.last, capacity)].ends_input) return error.InvalidTag;
    }

    fn decodeSlot(r: *api.Reader, slot: *api.EventRecord) api.DecodeError!void {
        return api.decodeInto(api.EventRecord, r, slot);
    }
};

pub const Batch = api.List(api.EventRecord, limits.read_events_max);

pub const Read = enum {
    /// `out` holds the events after the asked number, ending at the end of an input; it may be
    /// empty when there is nothing new.
    events,
    /// Start again from the whole state.
    resync,
};

/// Reads the events after `after` in `history` into `out`.
pub fn read(
    comptime planted: Planted,
    ring: *const Ring,
    current: ids.HistoryId,
    history: ids.HistoryId,
    after: ids.EventSeq,
    out: *Batch,
) Read {
    out.len = 0;
    const check_history = switch (planted) {
        .history_not_checked => false,
        .none, .realise_uncovered, .repeat_runs_again, .content_differs_ignored, .ring_skips_seq_check, .replay_drops_last_slot => true,
    };
    if (check_history and history != current) return .resync;
    if (ids.raw(after) > ring.last) return .resync;
    // A client holds a state between two inputs: the event it holds must end an input, and be
    // in the ring so that can be checked.
    const check_held = switch (planted) {
        .ring_skips_seq_check => false,
        .none, .realise_uncovered, .repeat_runs_again, .content_differs_ignored, .history_not_checked, .replay_drops_last_slot => true,
    };
    if (check_held and ids.raw(after) > 0) {
        const held = ring.get(ids.raw(after)) orelse return .resync;
        if (!held.ends_input) return .resync;
    }
    if (ids.raw(after) == ring.last) return .events;
    if (check_held and ids.raw(after) < ring.clients_from) return .resync;
    var last_end: u16 = 0;
    var seq = ids.raw(after) + 1;
    while (seq <= ring.last and out.len < limits.read_events_max) : (seq += 1) {
        const dst = &out.items[out.len];
        switch (planted) {
            // The fault `ring_skips_seq_check`: the slot at the position of `seq`, stamped with `seq` whatever it holds.
            .ring_skips_seq_check => {
                dst.* = ring.slots[checked.ringSlot(seq, capacity)];
                dst.seq = ids.make(ids.EventSeq, seq);
            },
            .none, .realise_uncovered, .repeat_runs_again, .content_differs_ignored, .history_not_checked, .replay_drops_last_slot => {
                const slot = ring.get(seq) orelse {
                    out.len = 0;
                    return .resync;
                };
                dst.* = slot.*;
            },
        }
        out.len += 1;
        if (dst.ends_input) last_end = out.len;
    }
    out.len = last_end;
    return .events;
}
