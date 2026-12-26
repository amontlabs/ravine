//! What a host of a presenter does when a read meets damage (`mac-app-design-v4`): it has the engine check
//! the record, and goes up the computers it was forked from until it finds which is damaged. By itself it
//! never checks a record nothing met damage in, and one once on a connection; a window can ask for a check of
//! any it follows (`askCheck`), which goes up nowhere.

const std = @import("std");
const engine = @import("engine");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const write = presenter_engine.write;
const Code = presenter_engine.Code;
const Failure = presenter_host.Failure;
const Held = presenter_host.Held;
const Host = presenter_host.Host;
const Now = presenter.Now;

/// The computer `computer` was forked from, by its row or by its record.
fn parentOf(h: *const Host, computer: u64) ?u64 {
    if (h.row(computer)) |c| if (c.parent_computer) |parent| return raw(parent);
    const held = h.records.get(computer) orelse return null;
    return switch (held.feed.log.origin() orelse return null) {
        .fork => |f| f.computer,
        .set_up => null,
    };
}

/// Whether the record of `computer` is held: the engine's own, one shown, or one a computer shown was
/// forked from, however far up.
pub fn keeps(h: *const Host, computer: u64) bool {
    if (computer == 0 or h.row(computer) != null) return true;
    for (h.shown.?.computers.constSlice()) |*c| {
        var at = raw(c.id);
        // A way up that is longer than there are records goes round.
        for (0..h.records.count() + 1) |_| {
            at = parentOf(h, at) orelse break;
            if (at == computer) return true;
        }
    }
    return false;
}

/// The nearest computer above `computer` whose record is damaged.
pub fn damagedAbove(h: *const Host, computer: u64) ?u64 {
    var at = computer;
    for (0..h.records.count() + 1) |_| {
        at = parentOf(h, at) orelse return null;
        if (h.records.get(at)) |held| if (held.isBad()) return at;
    }
    return null;
}

/// Asks for a check of the record of `computer`, 0 for the engine's own: false when it follows none of that
/// number. With the lock held. The worker alone changes the records held, so it takes it up (`takeAsked`).
pub fn askCheck(h: *Host, computer: u64) error{OutOfMemory}!bool {
    if (!h.keeps(computer)) return false;
    if (std.mem.indexOfScalar(u64, h.checks_asked.items, computer) == null) try h.checks_asked.append(h.p.gpa, computer);
    return true;
}

/// Has the records a window asked to have checked be the next ones to be, and all of it told.
fn takeAsked(h: *Host) error{OutOfMemory}!void {
    h.p.mu.lock();
    defer h.p.mu.unlock();
    while (h.checks_asked.getLastOrNull()) |computer| {
        // One may be gone since.
        if (h.keeps(computer)) {
            const probe = &(try h.hold(computer)).probe;
            probe.is_asked = true;
            probe.is_silent = false;
        }
        h.checks_asked.items.len -= 1;
    }
}

/// Checks again, on this connection, what was found damaged before, and goes on with a walk that was cut and
/// with a check a window asked for.
pub fn lookAgain(held: *Held) void {
    const before = held.probe;
    const is_known = held.feed.check != null;
    // One made by itself is silent until something is known against the record.
    const is_wanted = before.is_asked and !before.is_silent;
    held.probe = .{
        .walks = before.walks,
        .awaits_origin = before.awaits_origin,
        .is_tried = is_known or before.walks,
        .is_located = is_known,
        .is_silent = !is_known and !is_wanted,
        .is_asked = is_known or before.walks or is_wanted,
    };
}

/// A read met damage in what the engine holds of `computer`, or `walks` of one above. `is_direct`: it read
/// the record itself, so nothing is left to doubt but the line.
pub fn noteDamage(h: *Host, computer: u64, is_direct: bool, walks: bool) error{OutOfMemory}!void {
    h.p.mu.lock();
    defer h.p.mu.unlock();
    if (!h.keeps(computer)) return;
    const held = try h.hold(computer);
    const probe = &held.probe;
    if (is_direct) {
        held.feed.settleCheck(.{ .failed = .log_damaged });
        h.p.bump(.record);
        h.p.bump(.fleet);
        probe.is_silent = false;
    }
    if (held.isBad()) {
        if (held.feed.check.?.bad_seq != null or probe.is_located) return;
        probe.is_located = true;
        probe.is_tried = true;
        probe.is_silent = false;
        probe.is_asked = true;
        return;
    }
    probe.walks = probe.walks or walks;
    if (probe.is_asked) return;
    if (!probe.is_tried) {
        probe.is_tried = true;
        probe.is_silent = held.feed.check == null;
        probe.is_asked = true;
    } else if (walks) {
        probe.walks = false;
        try walkUp(h, computer);
    }
}

pub fn walkAbove(h: *Host, computer: u64) error{OutOfMemory}!void {
    h.p.mu.lock();
    defer h.p.mu.unlock();
    return walkUp(h, computer);
}

/// Goes on, from a record found whole, to that of the computer above, and past each found whole already.
/// With the lock held.
fn walkUp(h: *Host, computer: u64) error{OutOfMemory}!void {
    var at = computer;
    for (0..h.records.count() + 1) |_| {
        const parent = parentOf(h, at) orelse {
            // The record of one that is gone says where it came from, once it is read.
            const held = h.records.get(at) orelse return;
            if (h.row(at) == null and !held.feed.is_read) {
                held.probe.awaits_origin = true;
                held.is_stale = true;
            }
            return;
        };
        if (parent == computer) return;
        const held = try h.hold(parent);
        const probe = &held.probe;
        if (held.isBad()) return h.p.bump(.fleet);
        if (!probe.is_tried or probe.is_asked) {
            probe.walks = true;
            if (!probe.is_asked) probe.is_silent = held.feed.check == null;
            probe.is_tried = true;
            probe.is_asked = true;
            return;
        }
        // One that could not be checked says nothing of those above.
        if (!probe.is_whole) return;
        at = parent;
    }
}

/// Checks one record that a read gave cause to, or that a window asked to have checked.
pub fn checkRecord(h: *Host, now: Now) Failure!bool {
    try takeAsked(h);
    const computer = for (h.records.keys(), h.records.values()) |computer, held| {
        if (held.probe.is_asked) break computer;
    } else return false;
    write(h.read.?, .record, .verify, &.{ .computer = if (computer == 0) null else @fromBackingInt(computer) });
    const got = try h.fetch(now) orelse return true;
    const held = h.records.get(computer).?;
    const probe = &held.probe;
    h.p.mu.lock();
    defer h.p.mu.unlock();
    probe.is_asked = false;
    const code: i32 = switch (got) {
        .code => |code| code,
        .answer => |answer| code: {
            const verify = (h.reply(answer, "record_verify") orelse break :code @backingInt(Code.protocol_violation)).*;
            held.feed.settleCheck(.{ .checked = verify });
            probe.is_whole = verify.ok;
            if (verify.ok) probe.is_located = false;
            break :code 0;
        },
    };
    if (code != 0) {
        const failed = if (std.math.cast(u16, code)) |n| std.enums.fromInt(api.ErrorCode, n) orelse .invalid_input else .invalid_input;
        const is_log_damaged = switch (failed) {
            .log_damaged => true,
            else => false,
        };
        if (is_log_damaged or !probe.is_silent or held.feed.check != null) held.feed.settleCheck(.{ .failed = failed }) else probe.is_tried = false;
    }
    const walks = probe.walks;
    probe.walks = false;
    if (code == 0 and probe.is_whole and walks) try walkUp(h, computer);
    h.p.bump(.record);
    h.p.bump(.fleet);
    return true;
}
