//! The calls of one host of a presenter: each put under way as it is asked, carried out by the worker in its
//! turn, and ended as the state shown settles it (`presenter_actions`); the jobs, answered once; and the
//! stops of a quit.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const actions = @import("presenter_actions.zig");
const presenter = @import("presenter.zig");
const presenter_engine = @import("presenter_engine.zig");
const presenter_host = @import("presenter_host.zig");
const validate = @import("validate.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const json = io.json;
const write = presenter_engine.write;
const Action = actions.Action;
const Code = presenter_engine.Code;
const Failure = presenter_host.Failure;
const Host = presenter_host.Host;
const Now = presenter.Now;

/// Puts `a`, asked in the history `shown_in`, under way: 0, or why nothing is sent, and `a` is then the
/// caller's still. Room was reserved. With the lock held.
pub fn start(h: *Host, a: *Action, shown_in: api.HistoryId) i32 {
    if (!h.isLive()) return @backingInt(api.ErrorCode.engine_unreachable);
    const p = h.state().?;
    if (shown_in != p.history and actions.namesByNumber(&a.call)) return @backingInt(Code.history_changed);
    if (h.actions.on(&a.key) != null) return @backingInt(api.ErrorCode.operation_under_way);
    a.id = h.p.nextId();
    a.conn = h.conn;
    const was_setting_up = h.isSettingUp();
    h.actions.start(a, p);
    h.noteSetup(was_setting_up, if (h.p.options.clock.now()) |now| now.ns else |err| switch (err) {
        error.ClockFailed => null,
    });
    h.p.bump(.actions);
    h.kick.raise();
    return 0;
}

/// Ends `a`, and sends the step after it. With the lock held.
pub fn finish(h: *Host, a: *Action, end: actions.End) void {
    // What was read of an extension that is gone is never shown for one imported under its name.
    const is_done = switch (end) {
        .done => true,
        .refused, .failed, .unknown => false,
    };
    const is_extension = switch (a.key.what) {
        .extension => true,
        .computer, .new_computer, .network_mode, .host, .new_secret, .attachment, .secret, .link, .new_port, .port, .port_grant, .ask_unlisted, .ask_line, .extension_on, .service, .rule => false,
    };
    if (is_done and is_extension) {
        var i: usize = 0;
        while (i < h.kept.items.len) {
            const is_its = switch (h.kept.items[i].ask) {
                .extension => |*x| std.mem.eql(u8, x.id.slice(), a.key.name),
                .panel => |*x| std.mem.eql(u8, x.extension.slice(), a.key.name),
                else => false,
            };
            if (is_its) h.dropKept(i) else i += 1;
        }
        h.staleKept(.extensions, null);
        h.staleKept(.panels, null);
    }
    h.p.bump(.actions);
    const s = h.actions.finish(h.p.gpa, a, end, h.state()) orelse return;
    const next = s.rest.pop().?;
    s.at += 1;
    next.sequence = s.id;
    const code = h.start(next, s.history);
    if (code == 0) {
        s.action = next.id;
        return;
    }
    next.destroy(h.p.gpa);
    s.stop(h.p.gpa, code);
}

/// Carries out the call asked first, or the job, or a step of quitting. Whether there was one.
pub fn carryOut(h: *Host, now: Now) Failure!bool {
    const to = h.engine.?;
    const call = h.call.?;
    h.p.mu.lock();
    if (h.is_stopping) {
        h.p.mu.unlock();
        return false;
    }
    const a = for (h.actions.under_way.items) |a| {
        switch (a.phase) {
            .sending => break a,
            .accepted, .unknown_outcome => {},
        }
    } else {
        const job = if (h.jobs.items.len > 0) h.jobs.orderedRemove(0) else null;
        if (job) |x| {
            x.state = .under_way;
            h.p.bump(.jobs);
        }
        h.is_calling = job != null;
        h.p.mu.unlock();
        const x = job orelse return goOnQuitting(h);
        try doJob(h, x, now);
        return true;
    };
    call.* = a.call;
    const secret = a.secret;
    a.secret = &.{};
    a.conn = h.conn;
    h.is_calling = true;
    h.p.mu.unlock();
    if (secret.len > 0) {
        const value = &call.secrets.add.value;
        @memcpy(value.bytes[0..secret.len], secret);
        value.len = @intCast(secret.len);
        std.crypto.secureZero(u8, secret);
        h.p.gpa.free(secret);
    }
    const called = to.vtable.call(to.ctx, call);
    std.crypto.secureZero(u8, std.mem.asBytes(call));
    var accepted: api.Accepted = .unchanged;
    const answer: Answered = if (called) |x| switch (x) {
        .accepted => |got| took: {
            accepted = got.*;
            // A state at this event or later holds what the call did.
            break :took .{ .accepted = eventSeq(h) };
        },
        .refused => |code| if (mayBeCarriedOut(code)) .lost else .{ .refused = @backingInt(code) },
    } else |err| switch (err) {
        error.HistoryChanged => .{ .refused = @backingInt(Code.history_changed) },
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => .lost,
    };

    h.p.mu.lock();
    h.is_calling = false;
    switch (answer) {
        .accepted => |reaching| {
            a.accepted = accepted;
            a.phase = .{ .accepted = .{ .op = opOf(&accepted), .reaching = reaching } };
        },
        .lost => a.phase = .unknown_outcome,
        .refused => |code| h.finish(a, .{ .refused = code }),
    }
    while (h.actions.next(h.conn, h.shown.?)) |x| h.finish(x[0], x[1]);
    h.p.bump(.actions);
    const is_stopping = h.is_stopping;
    h.p.mu.unlock();
    if (is_stopping) return true;
    // Only the state of a connection made after this one says what became of a call whose outcome is not
    // known, or surely holds one accepted at no event known.
    switch (answer) {
        .accepted => |reaching| if (reaching == null) h.replace(.reconnected, now),
        .lost => h.replace(.outcome_unknown, now),
        .refused => |code| switch (code) {
            @backingInt(Code.history_changed) => h.replace(.history_changed, now),
            else => {},
        },
    }
    return true;
}

const Answered = union(enum) { accepted: ?u64, refused: i32, lost };

/// Whether a call answered with `code` may have been carried out.
fn mayBeCarriedOut(code: api.ErrorCode) bool {
    return switch (code) {
        .outcome_unknown, .engine_unreachable, .session_evicted, .version_unsupported, .unauthenticated => true,
        else => false,
    };
}

fn opOf(accepted: *const api.Accepted) ?u64 {
    return switch (accepted.*) {
        .op => |op| raw(op),
        .computer => |x| raw(x.op),
        .attachment => |*x| raw(x.op),
        .checkpoint => |x| raw(x.op),
        .link => |x| raw(x.op),
        .link_callback => |x| raw(x.op),
        .port => |x| raw(x.op),
        .unchanged, .secret, .link_denied, .ask_dismissed, .extension_removed, .ports_granted, .ports_revoked => null,
    };
}

/// The number of the engine's last event; null when it could not be read.
fn eventSeq(h: *Host) ?u64 {
    const to = h.engine.?;
    write(h.read.?, .engine, .status, &{});
    const answer = to.vtable.read(to.ctx, h.read.?) catch return null;
    defer answer.free(h.p.gpa);
    return if (answer.as("engine_status")) |status| raw(status.event_seq) else null;
}

/// Why a connection on which a job ended with `code` is to be replaced; null for one that is still good.
fn replacedFor(code: i32) ?presenter_host.Reason {
    return switch (code) {
        @backingInt(Code.history_changed) => .history_changed,
        @backingInt(api.ErrorCode.session_evicted) => .session_evicted,
        @backingInt(api.ErrorCode.engine_unreachable),
        @backingInt(api.ErrorCode.outcome_unknown),
        @backingInt(api.ErrorCode.version_unsupported),
        @backingInt(api.ErrorCode.unauthenticated),
        @backingInt(Code.socket_path_too_long),
        => .reconnected,
        else => null,
    };
}

/// The computer whose record `what` has the engine read; null for what reads the engine's own alone.
fn readBy(h: *const Host, what: *const presenter.Job.What) ?u64 {
    const receipt = switch (what.*) {
        .export_receipt => |x| &x.target,
        .preview_key, .import_extension, .stop_engine, .local => return null,
    };
    return switch (receipt.*) {
        .between => |x| raw(x.computer),
        // A receipt has the number of the checkpoint it ends at, which one computer took.
        .by_id => |id| for (h.records.keys(), h.records.values()) |computer, held| {
            if (computer > 0 and held.feed.took(raw(id))) break computer;
        } else null,
    };
}

/// Carries out `job`, which ends whatever fails.
fn doJob(h: *Host, job: *presenter.Job, now: Now) Failure!void {
    const gpa = h.p.gpa;
    defer {
        h.p.mu.lock();
        h.is_calling = false;
        h.p.mu.unlock();
    }
    // Long enough that a key is never moved, which would leave a copy of it behind.
    var out = std.Io.Writer.Allocating.initCapacity(gpa, 1024) catch return h.p.endJob(job, @backingInt(Code.out_of_memory), &.{}, false);
    defer out.deinit();
    defer std.crypto.secureZero(u8, out.writer.buffer);
    var is_text = false;
    const code = jobAnswer(h, job, &out.writer, &is_text) catch |err| switch (err) {
        // It writes into memory.
        error.WriteFailed => @backingInt(Code.out_of_memory),
    };
    const result: []u8 = switch (code) {
        @backingInt(Code.out_of_memory) => &.{},
        else => gpa.dupe(u8, out.written()) catch &.{},
    };
    // The job is the window's once it ended.
    const computer = readBy(h, &job.what);
    h.p.endJob(job, if (result.len < out.written().len) @backingInt(Code.out_of_memory) else code, result, is_text);
    if (h.isStopping()) return;
    if (replacedFor(code)) |reason| h.replace(reason, now);
    switch (code) {
        @backingInt(api.ErrorCode.log_damaged) => try h.noteDamage(computer orelse 0, false, computer != null),
        else => {},
    }
}

/// Asks the engine what `job` does, and writes its answer. The code of it.
fn jobAnswer(h: *Host, job: *const presenter.Job, w: *std.Io.Writer, is_text: *bool) json.Error!i32 {
    const to = h.engine.?;
    const call = h.read.?;
    switch (job.what) {
        .stop_engine => |x| {
            const refused = to.vtable.stop(to.ctx, x.force, x.app_managed_only) catch |err| return presenter_engine.codeOf(err);
            return if (refused) |code| @backingInt(code) else 0;
        },
        .preview_key => |x| write(call, .ports, .preview_key, &x),
        .export_receipt => |x| {
            if (x.dest_path) |*dest| {
                // The engine writes the file, on the disk of its own machine, and through no link.
                if (h.config.ssh != null) return @backingInt(api.ErrorCode.not_allowed);
                var buf: io.sys.PathBuf = undefined;
                dest.* = switch (validate.exportPath(&buf, dest.slice())) {
                    .path => |path| api.Path.init(path) catch return @backingInt(api.ErrorCode.invalid_input),
                    .refused => return @backingInt(api.ErrorCode.invalid_input),
                };
            }
            write(call, .receipts, .@"export", x);
        },
        .import_extension => |x| write(call, .extensions, .import, x),
        .local => return @backingInt(Code.invalid_argument),
    }
    const answer = to.vtable.read(to.ctx, call) catch |err| return presenter_engine.codeOf(err);
    defer answer.free(h.p.gpa);
    var jw: json.Stringify = .{ .writer = w };
    if (answer.as("refused")) |code| return @backingInt(code.*);
    // An answer to anything else is none to it.
    const violation = @backingInt(Code.protocol_violation);
    switch (job.what) {
        .preview_key => {
            const key = answer.as("ports_preview_key") orelse return violation;
            defer std.crypto.secureZero(u8, std.mem.asBytes(key));
            try json.writeVersioned(&jw, api.PreviewKey, key);
        },
        .export_receipt => switch (answer) {
            .text => |text| {
                is_text.* = true;
                try w.writeAll(text);
            },
            .reply => try json.writeVersioned(&jw, api.ExportResult, answer.as("receipts_export") orelse return violation),
        },
        .import_extension => {
            const x = answer.as("extensions_import") orelse return violation;
            try json.writeVersioned(&jw, api.ImportReply, x);
            switch (x.*) {
                .refused => |refused| return @backingInt(refused.code),
                .imported => {},
            }
            h.p.mu.lock();
            defer h.p.mu.unlock();
            h.staleKept(.extensions, null);
            h.staleKept(.panels, null);
        },
        // Neither is a read.
        .stop_engine, .local => unreachable,
    }
    return 0;
}

/// Stops the computers when asked to, then the engine once none runs. Whether it did something.
fn goOnQuitting(h: *Host) error{OutOfMemory}!bool {
    const to = h.engine.?;
    const is_idle = idle: {
        h.p.mu.lock();
        defer h.p.mu.unlock();
        if (h.is_quit_done) return false;
        const mode = h.quit orelse return false;
        const p = h.shown.?;
        const is_idle = for (p.computers.constSlice()) |*c| {
            switch (c.state) {
                .stopped => {},
                .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => break false,
            }
        } else p.operations.len == 0;
        switch (mode) {
            .stop_all => {
                // An engine rebuilt since has other computers, which nobody asked to stop.
                const history = h.quit_history orelse p.history;
                h.quit_history = history;
                if (history != p.history) return failQuit(h, @backingInt(Code.history_changed));
                if (!is_idle) return stopComputers(h, p);
            },
            .detach, .stop_idle => {},
        }
        break :idle is_idle;
    };
    const code: i32 = if (!is_idle) 0 else if (to.vtable.stop(to.ctx, false, true)) |refused| (if (refused) |code| @backingInt(code) else 0) else |err| presenter_engine.codeOf(err);
    h.p.mu.lock();
    defer h.p.mu.unlock();
    // An engine the app did not start is not its to stop.
    h.quit_code = switch (code) {
        @backingInt(api.ErrorCode.not_allowed) => 0,
        else => code,
    };
    h.is_quit_done = true;
    return true;
}

/// Ends a quit that cannot do what it was asked: nothing more is waited for. False: nothing was done.
fn failQuit(h: *Host, code: i32) bool {
    h.quit_code = code;
    h.is_quit_done = true;
    return false;
}

/// Asks every computer of `p` that can stop to, once each. Whether it asked one. With the lock held.
fn stopComputers(h: *Host, p: *const engine.core.projection.Projection) error{OutOfMemory}!bool {
    // One being set up stops for nobody, and how long that takes nobody knows.
    for (p.computers.constSlice()) |*c| switch (c.state) {
        .setting_up => return failQuit(h, @backingInt(api.ErrorCode.operation_under_way)),
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
    };
    const gpa = h.p.gpa;
    var is_asked = false;
    for (p.computers.constSlice()) |*c| {
        switch (c.state) {
            .running, .paused, .not_observed => {},
            // It is on its way to another state, which it is stopped from.
            .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => continue,
        }
        const call: api.MutationCall = .{ .computers = .{ .stop = .{ .computer = c.id } } };
        const key: actions.Key = .of(&call);
        if (c.op != null or h.actions.on(&key) != null) continue;
        if (lastStop(h, &key)) |last| switch (last.end.?) {
            .done => {},
            // Another moved it before this was heard of: it is asked again of a state that came since.
            .refused => |code| if (!isOfAnEarlierState(code)) return failQuit(h, code) else if (raw(p.seq) <= last.asked_at) continue,
            // It began to stop, and did not.
            .failed => |code| return failQuit(h, @backingInt(code)),
            .unknown => return failQuit(h, @backingInt(api.ErrorCode.outcome_unknown)),
        };
        try h.actions.reserve(gpa);
        const a: *Action = try .create(gpa, &call, "");
        if (h.start(a, p.history) != 0) {
            a.destroy(gpa);
            continue;
        }
        is_asked = true;
    }
    return is_asked;
}

/// Whether a stop refused with `code` was asked of a computer that is no longer as it was shown.
fn isOfAnEarlierState(code: i32) bool {
    return switch (code) {
        @backingInt(api.ErrorCode.operation_under_way), @backingInt(api.ErrorCode.invalid_state), @backingInt(api.ErrorCode.unknown_computer) => true,
        else => false,
    };
}

/// The last stop asked for while quitting of what `key` names that ended; null for none.
fn lastStop(h: *const Host, key: *const actions.Key) ?*const Action {
    var i = h.actions.ended.items.len;
    while (i > 0) {
        i -= 1;
        const a = h.actions.ended.items[i];
        if (a.id > h.quit_from and a.key.eql(key)) return a;
    }
    return null;
}
