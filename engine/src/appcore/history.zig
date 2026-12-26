//! History: what happened to the computers of an engine, one entry for each of its events that a person
//! would look back for, from the lines of their records and, for what no line read yet holds, from the
//! events followed. An event whose meaning is not certain from what was read makes no entry.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const receipts = @import("receipts");
const line_places = @import("line_places.zig");
const wire = @import("wire.zig");

const api = engine.api;
const raw = engine.core.ids.raw;
const json = io.json;
const Projection = engine.core.projection.Projection;
const ObjectMap = std.json.ObjectMap;
const Text = []const u8;

/// What History reads of an event, each case and field named as `api.Event`'s own.
const Event = union(enum) {
    computer_added: struct { computer: u64, name: Text, state: api.ComputerState, network_mode: api.NetworkMode, parent_computer: ?u64, parent_checkpoint: ?u64 },
    computer_dropped: struct { computer: u64 },
    computer_state: struct { computer: u64, state: api.ComputerState, pause_cause: ?api.PauseCause },
    computer_checkpoint: struct { computer: u64, checkpoint: u64, parent: ?u64, taken: bool, label: ?Text },
    network_mode: struct { computer: u64, mode: api.NetworkMode },
    host_allowed: OfHost,
    host_revoked: OfHost,
    host_read: OfHost,
    host_unread: OfHost,
    secret_added: struct { secret: u64, name: Text },
    secret_deleted: struct { secret: u64 },
    secret_attached: struct { secret: u64, computer: u64, env_var: Text },
    secret_detached: struct { secret: u64, computer: u64 },
    link_resolved: struct { outcome: api.LinkOutcome, computer: u64 },
    port_opening: struct { id: u64, computer: u64, guest_port: u16 },
    port_state: struct { port: u64, state: api.PortState },
    port_closed: struct { port: u64, computer: u64 },
    service_granted: struct { computer: u64, grant: struct { port: u16, name: Text, grant: u64 } },
    service_revoked: struct { computer: u64, port: u16 },
    port_granted: Range,
    port_revoked: Range,
    rule_added: struct { computer: u64, rule: Rule },
    rule_removed: struct { computer: u64, id: Text },
    ask_unlisted: struct { computer: u64, on: bool },
    ask_line: Ask,
    files_imported: struct { computer: u64, spec: struct { dest: Text }, outcome: union(enum) { done, failed: api.ErrorCode } },
    /// Any other: it says nothing here, and that none is missing.
    other,

    const OfHost = struct { computer: u64, host: Text };
    const Range = struct {
        computer: u64,
        first: u16,
        last: u16,

        pub fn format(r: Range, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try if (r.first == r.last) w.print("port {d}", .{r.first}) else w.print("ports {d}\u{2013}{d}", .{ r.first, r.last });
        }
    };
    const Rule = struct {
        action: api.RuleAction,
        host: Text,
        method: Text,
        path: Text,
        tool: union(enum) { none, any, equals: Text, versioned_prefix: Text } = .none,
        service: u16 = 0,
        field: ?struct { key: Text, op: api.FieldOp, values: []const Text },
    };
    const Ask = struct {
        computer: u64,
        line: u32,
        host: Text,
        port: u16,
        method: Text,
        status: api.AskLineStatus,
        answer: ?api.AskAction,
        service: u16 = 0,

        /// Where the request goes: a connection held whole has no method, and its port is said on its own.
        pub fn format(ask: Ask, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(ask.host);
            if (ask.method.len > 0 and ask.port != 0 and ask.port != 443) try w.print(":{d}", .{ask.port});
        }
    };

    const Tag = std.meta.Tag(Event);

    /// The event that `kind` names, of the fields `data`; null when there is none of that name, or when it
    /// lacks what its entry says.
    fn read(arena: std.mem.Allocator, kind: []const u8, data: ObjectMap) error{OutOfMemory}!?Event {
        if (std.meta.stringToEnum(std.meta.Tag(api.Event), kind) == null) return null;
        const tag = std.meta.stringToEnum(Tag, kind) orelse return .other;
        const event = switch (tag) {
            .other => return .other,
            inline else => |t| @unionInit(Event, @tagName(t), wire.read(@FieldType(Event, @tagName(t)), arena, .{ .object = data }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Damaged => return null,
            }),
        };
        // A fork names both. A line written before forks named their parent names its checkpoint alone.
        switch (event) {
            .computer_added => |added| {
                if (added.parent_checkpoint == null and added.parent_computer != null) return null;
                if (added.parent_checkpoint != null and added.parent_computer == null and data.contains("parent_computer")) return null;
            },
            .computer_dropped, .computer_state, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .host_read, .host_unread, .secret_added, .secret_deleted, .secret_attached, .secret_detached, .link_resolved, .port_opening, .port_state, .port_closed, .service_granted, .service_revoked, .port_granted, .port_revoked, .rule_added, .rule_removed, .ask_unlisted, .ask_line, .files_imported, .other => {},
        }
        return event;
    }
};

/// One event, from a line of a record or as it was followed.
pub const Item = struct {
    /// What `event` points to.
    memory: std.heap.ArenaAllocator.State,
    event: Event,
    seq: u64,
    /// Null for a line of the first version, which names no history.
    history: ?api.HistoryId,
    /// Of a line: when it was written, its number, and the computer whose record it is of, null for the
    /// engine's own. None for an event followed.
    line: ?struct { time_ns: i64, seq: u64, scope: ?u64 },

    pub fn deinit(item: *Item, gpa: std.mem.Allocator) void {
        item.memory.promote(gpa).deinit();
    }

    /// The event the line `l` records, of the record of `scope`; null for a line that records none.
    pub fn ofLine(gpa: std.mem.Allocator, l: *const receipts.Line, scope: ?u64) error{OutOfMemory}!?Item {
        if (!receipts.fromEngine(l)) return null;
        const source = line_places.objectOf(l.object.get("source").?) catch return null;
        const history: ?api.HistoryId = if (receipts.strField(source, "history")) |hex| @fromBackingInt(std.fmt.parseInt(u128, hex, 16) catch return null) else null;
        return .of(gpa, l.kind, l.object, scope, json.reqInt(u64, source, "engine_event") catch return null, history, .{ .time_ns = l.time_ns, .seq = l.seq, .scope = scope });
    }

    /// The event `record`, followed in `history`.
    pub fn ofEvent(gpa: std.mem.Allocator, record: *const api.EventRecord, history: api.HistoryId) error{OutOfMemory}!?Item {
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        const text = try json.alloc(arena, api.Event, &record.event);
        const told = json.objectOf(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return null,
        };
        const data = line_places.objectOf(told.get("data") orelse return null) catch return null;
        return .of(gpa, @tagName(record.event), data, null, raw(record.seq), history, null);
    }

    fn of(gpa: std.mem.Allocator, kind: []const u8, fields: ObjectMap, scope: ?u64, seq: u64, history: ?api.HistoryId, line: @FieldType(Item, "line")) error{OutOfMemory}!?Item {
        var state: std.heap.ArenaAllocator = .init(gpa);
        var is_kept = false;
        defer if (!is_kept) state.deinit();
        const arena = state.allocator();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var data = fields;
        if (line != null) {
            data = try fields.clone(scratch.allocator());
            // In a line, `computer` names the record. One written before links and ports named their computer
            // is of the computer whose record it is in.
            const computer: ?std.json.Value = fields.get("computer_id") orelse if (scope) |id| switch (std.meta.stringToEnum(Event.Tag, kind) orelse .other) {
                // As a number past an `i64` is read from JSON.
                .link_resolved, .port_closed => if (std.math.cast(i64, id)) |n| .{ .integer = n } else .{ .number_string = try std.fmt.allocPrint(scratch.allocator(), "{d}", .{id}) },
                else => null,
            } else null;
            if (computer) |id| try data.put(scratch.allocator(), "computer", id) else _ = data.swapRemove("computer");
        }
        const event = try Event.read(arena, kind, data) orelse return null;
        is_kept = true;
        return .{ .memory = state.state, .event = event, .seq = seq, .history = history, .line = line };
    }

    fn noteAdded(item: *const Item, arena: std.mem.Allocator, secrets: *std.AutoHashMapUnmanaged(u64, void), computers: *std.AutoHashMapUnmanaged(u64, void)) error{OutOfMemory}!void {
        switch (item.event) {
            .secret_added => |e| try secrets.put(arena, e.secret, {}),
            .computer_added => |e| try computers.put(arena, e.computer, {}),
            else => {},
        }
    }

    /// Names one event: its number in its history, or else its line in its record.
    const Key = struct { history: ?api.HistoryId, scope: ?u64, seq: u64 };

    fn key(item: *const Item) Key {
        if (item.history == null) if (item.line) |line| return .{ .history = null, .scope = line.scope, .seq = line.seq };
        return .{ .history = item.history, .scope = null, .seq = item.seq };
    }
};

pub const Category = enum { checkpoint, fork, restore, boundary, lifecycle };

/// A call that undoes an entry or goes back past it, in the history of the state shown.
pub const Revert = union(enum) {
    restore_checkpoint: struct { computer: u64, checkpoint: u64 },
    revoke_host: Event.OfHost,
    read_host: Event.OfHost,
    unread_host: Event.OfHost,
    set_network_mode: struct { computer: u64, mode: api.NetworkMode },
    detach_secret: struct { secret: u64, computer: u64 },
    revoke_service: struct { computer: u64, port: u16 },

    /// The call itself; null for a host longer than any the engine takes.
    fn call(revert: *const Revert) ?api.MutationCall {
        return switch (revert.*) {
            .restore_checkpoint => |x| .{ .checkpoints = .{ .restore = .{ .computer = @fromBackingInt(x.computer), .checkpoint = @fromBackingInt(x.checkpoint) } } },
            .revoke_host => |x| .{ .network = .{ .revoke_host = hostChange(x) orelse return null } },
            .read_host => |x| .{ .network = .{ .read_host = hostChange(x) orelse return null } },
            .unread_host => |x| .{ .network = .{ .unread_host = hostChange(x) orelse return null } },
            .set_network_mode => |x| .{ .network = .{ .set_mode = .{ .computer = @fromBackingInt(x.computer), .mode = x.mode } } },
            .detach_secret => |x| .{ .secrets = .{ .detach = .{ .secret = @fromBackingInt(x.secret), .computer = @fromBackingInt(x.computer) } } },
            .revoke_service => |x| .{ .network = .{ .revoke_service = .{ .computer = @fromBackingInt(x.computer), .port = x.port } } },
        };
    }

    fn hostChange(x: Event.OfHost) ?api.HostChange {
        return .{ .computer = @fromBackingInt(x.computer), .host = api.Host.init(x.host) catch return null };
    }
};

pub const Entry = struct {
    item: *const Item,
    computer: ?u64,
    category: Category,
    title: []const u8,
    revert: ?Revert,

    pub fn jsonStringify(e: *const Entry, jw: *json.Stringify) json.Error!void {
        try jw.beginObject();
        try jw.objectField("seq");
        try jw.write(e.item.seq);
        try jw.objectField("history");
        if (e.item.history) |of| try json.writeHistory(jw, of) else try jw.write(null);
        if (e.item.line) |line| {
            try jw.objectField("time_ns");
            try jw.write(line.time_ns);
            try jw.objectField("line_seq");
            try jw.write(line.seq);
            try jw.objectField("record_of");
            try jw.write(line.scope);
        }
        try jw.objectField("computer");
        try jw.write(e.computer);
        try jw.objectField("category");
        try jw.write(e.category);
        try jw.objectField("title");
        try jw.write(e.title);
        try jw.objectField("revert");
        // As a window asks a presenter for it.
        const call = if (e.revert) |*revert| revert.call() else null;
        if (call) |*c| try json.write(jw, api.MutationCall, c) else try jw.write(null);
        try jw.endObject();
    }
};

/// What History is built from.
pub const Told = struct {
    /// The items of each record, in the order of its lines, and those of the events followed.
    records: []const []const Item,
    live: []const Item,
    /// The state shown.
    shown: ?*const Projection,
    /// The name of every computer seen in its history, dropped ones too.
    names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// The computers whose records were read whole: every event that names them is in `records`.
    whole: []const u64 = &.{},
    /// The server whose engine it is; null for the Mac of the window.
    server: ?[]const u8 = null,
};

pub const Built = struct {
    /// Newest first: those of the history shown in the engine's order, then what the records hold of earlier
    /// ones, by time.
    entries: []const Entry,
    /// The name of every computer of the history shown that `Told.names` or an event names. An earlier history
    /// gives the same numbers to other computers, so its names are in its entries alone.
    names: std.AutoHashMapUnmanaged(u64, []const u8),
};

pub fn build(arena: std.mem.Allocator, told: *const Told) error{OutOfMemory}!Built {
    var seen: std.AutoHashMapUnmanaged(Item.Key, void) = .empty;
    var mine: std.ArrayList(*const Item) = .empty;
    // The history of each earlier one is walked on its own, those of no named history as one.
    var older: std.AutoArrayHashMapUnmanaged(?api.HistoryId, std.ArrayList(*const Item)) = .empty;
    var earlier: std.ArrayList(*const Item) = .empty;
    for (told.records) |items| for (items) |*item| {
        if ((try seen.getOrPut(arena, item.key())).found_existing) continue;
        const is_mine = if (told.shown) |p| item.history == p.history else false;
        try (if (is_mine) &mine else &earlier).append(arena, item);
    };
    if (told.shown) |p| for (told.live) |*item| {
        if (item.history != p.history or (try seen.getOrPut(arena, item.key())).found_existing) continue;
        try mine.append(arena, item);
    };
    // The engine's order is its numbers; a clock may step, so it comes second.
    std.mem.sort(*const Item, mine.items, {}, bySeq);
    std.mem.sort(*const Item, earlier.items, {}, byTime);
    for (earlier.items) |item| {
        const group = try older.getOrPut(arena, item.history);
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(arena, item);
    }

    const this_mac = told.server orelse "this Mac";
    const your_mac = told.server orelse "your Mac";
    var entries: std.ArrayList(Entry) = .empty;
    for (older.values()) |items| {
        var walk: Walk = .{ .arena = arena, .this_mac = this_mac, .your_mac = your_mac };
        for (items.items) |item| if (try walk.entry(item)) |e| try entries.append(arena, e);
    }
    var walk: Walk = .{ .arena = arena, .this_mac = this_mac, .your_mac = your_mac, .shown = told.shown, .names = try told.names.clone(arena) };
    if (told.shown) |p| for (p.secrets.constSlice()) |*s| try walk.secrets.put(arena, raw(s.id), s.name.slice());
    var before: ?u64 = null;
    for (mine.items) |item| {
        // Events are missing: what was known of a computer whose record is not read whole may have changed.
        if (before) |seq| if (item.seq - seq > 1) walk.forget(told.whole);
        before = item.seq;
        if (try walk.entry(item)) |e| try entries.append(arena, e);
    }
    std.mem.reverse(Entry, entries.items);
    return .{ .entries = entries.items, .names = walk.names };
}

/// Whether `told` lacks an event that the state shown surely had: of a secret held, or of a computer gone
/// whose setup is in none.
pub fn lacksEvents(arena: std.mem.Allocator, told: *const Told) error{OutOfMemory}!bool {
    const p = told.shown orelse return false;
    var secrets: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var computers: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (told.records) |items| for (items) |*item| try item.noteAdded(arena, &secrets, &computers);
    for (told.live) |*item| try item.noteAdded(arena, &secrets, &computers);
    for (p.secrets.constSlice()) |*s| if (!secrets.contains(raw(s.id))) return true;
    for (p.computers.constSlice()) |*c| try computers.put(arena, raw(c.id), {});
    var names = told.names.keyIterator();
    while (names.next()) |computer| if (!computers.contains(computer.*)) return true;
    return false;
}

fn bySeq(_: void, a: *const Item, b: *const Item) bool {
    if (a.seq != b.seq) return a.seq < b.seq;
    return (if (a.line) |l| l.time_ns else std.math.maxInt(i64)) < (if (b.line) |l| l.time_ns else std.math.maxInt(i64));
}

fn byTime(_: void, a: *const Item, b: *const Item) bool {
    const x = if (a.line) |l| l.time_ns else 0;
    const y = if (b.line) |l| l.time_ns else 0;
    return if (x != y) x < y else a.seq < b.seq;
}

/// A walk of one history's events, oldest first, which keeps what an entry's words and its revert need.
const Walk = struct {
    arena: std.mem.Allocator,
    /// The machine the computers run on, as a sentence names it.
    this_mac: []const u8,
    your_mac: []const u8,
    shown: ?*const Projection = null,
    names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    secrets: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// What each computer's mode and state were last told to be, while no event is missing since.
    modes: std.AutoArrayHashMapUnmanaged(u64, api.NetworkMode) = .empty,
    states: std.AutoArrayHashMapUnmanaged(u64, api.ComputerState) = .empty,
    /// The ports asked for. `is_open` is null when events are missing since.
    ports: std.AutoArrayHashMapUnmanaged(u64, struct { computer: u64, guest: u16, is_open: ?bool }) = .empty,
    /// The yes each line of an ask was given last, until a request is held on it again or it ends.
    yeses: std.AutoArrayHashMapUnmanaged(u32, struct { computer: u64, answer: api.AskAction }) = .empty,
    /// The lines of asks told held: no other gets the number of one, on any computer.
    held: std.AutoHashMapUnmanaged(u32, void) = .empty,

    /// Forgets what was known of each computer but those of `keep`. A request may have been held in between.
    fn forget(w: *Walk, keep: []const u64) void {
        inline for (.{ &w.modes, &w.states }) |map| {
            var i = map.count();
            while (i > 0) {
                i -= 1;
                if (std.mem.indexOfScalar(u64, keep, map.keys()[i]) == null) map.swapRemoveAt(i);
            }
        }
        var i = w.yeses.count();
        while (i > 0) {
            i -= 1;
            if (std.mem.indexOfScalar(u64, keep, w.yeses.values()[i].computer) == null) w.yeses.swapRemoveAt(i);
        }
        for (w.ports.values()) |*port| if (port.is_open == false and std.mem.indexOfScalar(u64, keep, port.computer) == null) {
            port.is_open = null;
        };
    }

    fn print(w: *Walk, comptime form: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(w.arena, form, args);
    }

    fn name(w: *Walk, computer: u64) error{OutOfMemory}![]const u8 {
        return w.names.get(computer) orelse w.print("computer #{d}", .{computer});
    }

    fn secretName(w: *Walk, secret: u64) error{OutOfMemory}![]const u8 {
        return w.secrets.get(secret) orelse w.print("secret {d}", .{secret});
    }

    /// What a port of the computer is called, where it `starts` a sentence and within one.
    fn portName(w: *Walk, guest: u16, starts: bool) error{OutOfMemory}![]const u8 {
        if (guest == 0) return if (starts) "The preview" else "the preview";
        return w.print("{s} {d}", .{ if (starts) "Port" else "port", guest });
    }

    fn row(w: *const Walk, computer: u64) ?*const api.ComputerRow {
        const p = w.shown orelse return null;
        for (p.computers.constSlice()) |*c| if (raw(c.id) == computer) return c;
        return null;
    }

    /// The computer as shown now, when it can take a call: nothing is under way on it, and it is at rest.
    fn settled(w: *const Walk, computer: u64) ?*const api.ComputerRow {
        const c = w.row(computer) orelse return null;
        if (c.op != null) return null;
        return switch (c.state) {
            .stopped, .running, .paused => c,
            .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => null,
        };
    }

    /// The call that takes `computer` back to `checkpoint`, when it is not there.
    fn restore(w: *const Walk, computer: u64, checkpoint: u64) ?Revert {
        const c = w.settled(computer) orelse return null;
        if (c.last_checkpoint) |at| if (raw(at) == checkpoint) return null;
        return .{ .restore_checkpoint = .{ .computer = computer, .checkpoint = checkpoint } };
    }

    /// Whether `host` is among the hosts the computer is shown to have in `list`; null when it is not shown.
    fn lists(w: *const Walk, of: Event.OfHost, comptime list: []const u8) ?bool {
        const c = w.row(of.computer) orelse return null;
        for (@field(c, list).constSlice()) |*host| if (std.mem.eql(u8, host.slice(), of.host)) return true;
        return false;
    }

    /// The yes that a Deny takes back, noting what `ask` says of its line. To use up a yes no request came
    /// for, the engine puts a Deny in the line of its own; it takes no second answer of a person's on one line
    /// unless a request was held on it in between.
    fn takenBack(w: *Walk, ask: *const Event.Ask) error{OutOfMemory}!?api.AskAction {
        const yes = if (w.yeses.fetchSwapRemove(ask.line)) |kv| kv.value.answer else null;
        switch (ask.status) {
            .answered => {},
            .held, .not_answered => return null,
        }
        return switch (ask.answer orelse return null) {
            .allow_once, .allow_and_add => |answer| {
                try w.yeses.put(w.arena, ask.line, .{ .computer = ask.computer, .answer = answer });
                return null;
            },
            .deny => yes,
            .always_deny => null,
        };
    }

    fn entry(w: *Walk, item: *const Item) error{OutOfMemory}!?Entry {
        var out: Entry = .{ .item = item, .computer = null, .category = .boundary, .title = "", .revert = null };
        switch (item.event) {
            .computer_added => |e| {
                try w.names.put(w.arena, e.computer, e.name);
                try w.modes.put(w.arena, e.computer, e.network_mode);
                try w.states.put(w.arena, e.computer, e.state);
                out.computer = e.computer;
                out.category = if (e.parent_checkpoint == null) .lifecycle else .fork;
                out.title = if (e.parent_checkpoint) |cp| try w.print("Forked {s} from checkpoint #{d}", .{ e.name, cp }) else try w.print("Set up {s}", .{e.name});
            },
            .computer_dropped => |e| {
                const before = if (w.states.fetchSwapRemove(e.computer)) |kv| kv.value else null;
                out.computer = e.computer;
                out.category = .lifecycle;
                const was_setting_up = if (before) |s| switch (s) {
                    .setting_up => true,
                    .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
                } else false;
                out.title = if (was_setting_up) try w.print("Setup failed for {s}", .{try w.name(e.computer)}) else try w.print("Dropped {s}", .{try w.name(e.computer)});
            },
            .computer_state => |e| {
                const of = try w.states.getOrPut(w.arena, e.computer);
                defer of.value_ptr.* = e.state;
                // Nothing is said of a state whose state before is not known.
                if (!of.found_existing) return null;
                out.computer = e.computer;
                out.category = .lifecycle;
                out.title = try w.stateTitle(try w.name(e.computer), of.value_ptr.*, e.state, e.pause_cause) orelse return null;
            },
            .computer_checkpoint => |e| {
                out.computer = e.computer;
                const of = try w.name(e.computer);
                if (e.taken) {
                    const label = e.label orelse "";
                    out.category = .checkpoint;
                    out.title = try if (label.len == 0) w.print("Checkpoint #{d} of {s}", .{ e.checkpoint, of }) else w.print("Checkpoint #{d} of {s} ({s})", .{ e.checkpoint, of, label });
                    out.revert = w.restore(e.computer, e.checkpoint);
                } else {
                    out.category = .restore;
                    out.title = try w.print("Restored {s} to checkpoint #{d}", .{ of, e.checkpoint });
                    if (e.parent) |parent| if (parent != e.checkpoint) {
                        out.revert = w.restore(e.computer, parent);
                    };
                }
            },
            .network_mode => |e| {
                const before = if (try w.modes.fetchPut(w.arena, e.computer, e.mode)) |kv| kv.value else e.mode;
                out.computer = e.computer;
                out.title = try w.print("Set the network of {s} to {t}", .{ try w.name(e.computer), e.mode });
                if (before != e.mode) if (w.settled(e.computer)) |c| if (c.network_mode != before) {
                    out.revert = .{ .set_network_mode = .{ .computer = e.computer, .mode = before } };
                };
            },
            .host_allowed => |e| {
                out.computer = e.computer;
                out.title = try w.print("Allowed {s} on {s}", .{ e.host, try w.name(e.computer) });
                if (w.lists(e, "hosts") orelse false) out.revert = .{ .revoke_host = e };
            },
            .host_revoked => |e| {
                out.computer = e.computer;
                out.title = try w.print("Revoked {s} on {s}", .{ e.host, try w.name(e.computer) });
            },
            .host_read => |e| {
                out.computer = e.computer;
                out.title = try w.print("Turned reading on for {s} on {s}", .{ e.host, try w.name(e.computer) });
                if (w.lists(e, "read_hosts") orelse false) out.revert = .{ .unread_host = e };
            },
            .host_unread => |e| {
                out.computer = e.computer;
                out.title = try w.print("Turned reading off for {s} on {s}", .{ e.host, try w.name(e.computer) });
                if (!(w.lists(e, "read_hosts") orelse true)) out.revert = .{ .read_host = e };
            },
            .secret_added => |e| {
                try w.secrets.put(w.arena, e.secret, e.name);
                out.title = try w.print("Added secret {s}", .{e.name});
            },
            .secret_deleted => |e| out.title = try w.print("Deleted secret {s}", .{try w.secretName(e.secret)}),
            .secret_attached => |e| {
                out.computer = e.computer;
                out.title = try w.print("Gave secret {s} to {s} as {s}", .{ try w.secretName(e.secret), try w.name(e.computer), e.env_var });
                if (w.row(e.computer) != null) for (w.shown.?.attachments.constSlice()) |*a| {
                    if (raw(a.secret) != e.secret or raw(a.computer) != e.computer or !std.mem.eql(u8, a.env_var.slice(), e.env_var)) continue;
                    out.revert = .{ .detach_secret = .{ .secret = e.secret, .computer = e.computer } };
                };
            },
            .secret_detached => |e| {
                out.computer = e.computer;
                out.title = try w.print("Took secret {s} back from {s}", .{ try w.secretName(e.secret), try w.name(e.computer) });
            },
            .link_resolved => |e| {
                out.computer = e.computer;
                out.title = switch (e.outcome) {
                    .approved => "Approved a browser sign-in link",
                    .denied => "Denied a browser sign-in link",
                    .expired, .cancelled => return null,
                };
            },
            .port_opening => |e| {
                // Only asked for: another program can hold the port.
                try w.ports.put(w.arena, e.id, .{ .computer = e.computer, .guest = e.guest_port, .is_open = false });
                return null;
            },
            .port_state => |e| {
                const port = w.ports.getPtr(e.port) orelse return null;
                const is_open = switch (e.state) {
                    .open => true,
                    .opening, .closing => false,
                };
                if (!is_open or port.is_open == true) return null;
                port.is_open = true;
                out.computer = port.computer;
                out.title = try w.print("Opened {s} of {s}", .{ try w.portName(port.guest, false), try w.name(port.computer) });
            },
            .port_closed => |e| {
                const port = if (w.ports.fetchSwapRemove(e.port)) |kv| kv.value else {
                    out.computer = e.computer;
                    out.title = try w.print("Closed a port of {s}", .{try w.name(e.computer)});
                    return out;
                };
                out.computer = port.computer;
                out.title = try if (port.is_open == false)
                    w.print("{s} of {s} did not open", .{ try w.portName(port.guest, true), try w.name(port.computer) })
                else
                    w.print("Closed {s} of {s}", .{ try w.portName(port.guest, false), try w.name(port.computer) });
            },
            .service_granted => |e| {
                out.computer = e.computer;
                out.title = try w.print("Let {s} reach port {d} on {s}, as {s}", .{ try w.name(e.computer), e.grant.port, w.this_mac, e.grant.name });
                if (w.row(e.computer)) |c| for (c.services.constSlice()) |*s| {
                    if (s.port != e.grant.port or s.grant != e.grant.grant or !std.mem.eql(u8, s.name.slice(), e.grant.name)) continue;
                    out.revert = .{ .revoke_service = .{ .computer = e.computer, .port = s.port } };
                };
            },
            .service_revoked => |e| {
                out.computer = e.computer;
                out.title = try w.print("Took back port {d} of {s} from {s}", .{ e.port, w.this_mac, try w.name(e.computer) });
            },
            .port_granted => |e| {
                out.computer = e.computer;
                out.title = try w.print("Pre-granted {f} of {s}", .{ e, try w.name(e.computer) });
            },
            .port_revoked => |e| {
                out.computer = e.computer;
                out.title = try w.print("Removed the pre-grant of {f} of {s}", .{ e, try w.name(e.computer) });
            },
            .rule_added => |*e| {
                out.computer = e.computer;
                const does = switch (e.rule.action) {
                    .allow => "allows",
                    .hold => "holds for your answer",
                    .deny => "denies",
                };
                // The port of a service is not on the computer, but on its host.
                const on = if (e.rule.service != 0) "for" else "on";
                out.title = try w.print("Added a rule that {s} {s} {s} {s}", .{ does, try w.matched(&e.rule), on, try w.name(e.computer) });
            },
            .rule_removed => |e| {
                out.computer = e.computer;
                out.title = try w.print("Removed rule {s} of {s}", .{ e.id, try w.name(e.computer) });
            },
            .ask_unlisted => |e| {
                out.computer = e.computer;
                out.title = try w.print("Turned asking on unlisted hosts {s} for {s}", .{ if (e.on) "on" else "off", try w.name(e.computer) });
            },
            .ask_line => |*e| {
                const taken_back = try w.takenBack(e);
                out.computer = e.computer;
                out.title = try w.askTitle(e, taken_back) orelse return null;
            },
            .files_imported => |e| {
                out.computer = e.computer;
                out.category = .lifecycle;
                const of = try w.name(e.computer);
                out.title = try switch (e.outcome) {
                    .done => w.print("Copied from {s} into {s} at ~/{s}", .{ w.your_mac, of, e.spec.dest }),
                    .failed => |why| switch (why) {
                        .outcome_unknown => w.print("Copy into {s} at ~/{s} not known to be in place", .{ of, e.spec.dest }),
                        else => w.print("Copy into {s} at ~/{s} placed nothing", .{ of, e.spec.dest }),
                    },
                };
            },
            .other => return null,
        }
        if (out.computer == null) if (item.line) |line| {
            out.computer = line.scope;
        };
        return out;
    }

    /// What is said of the computer `of`, which was in state `before` and is now in state `after`; null for a
    /// step on the way, and for the state a restore ends in, which its own entry covers.
    fn stateTitle(w: *Walk, of: []const u8, before: api.ComputerState, after: api.ComputerState, cause: ?api.PauseCause) error{OutOfMemory}!?[]const u8 {
        switch (before) {
            .restoring => return null,
            .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .not_observed => {},
        }
        switch (after) {
            .running => return switch (before) {
                .starting => try w.print("Started {s}", .{of}),
                .resuming => try w.print("Resumed {s}", .{of}),
                .setting_up, .stopped, .running, .stopping, .pausing, .paused, .dropping, .restoring, .not_observed => null,
            },
            .paused => switch (before) {
                .pausing => {},
                // Nobody asked for it: its disk was full or failed, or a pause came too late for its answer.
                .running => if (cause) |why| return try w.print("Paused {s}: {s}", .{ of, switch (why) {
                    .disk_full => "disk full",
                    .disk_failed => "disk error",
                } }),
                .setting_up, .stopped, .starting, .stopping, .paused, .resuming, .dropping, .restoring, .not_observed => return null,
            },
            .stopped => return switch (before) {
                .stopping => try w.print("Stopped {s}", .{of}),
                // Nobody asked for it, and why is not known: a crash, a power-off inside it, the machine under
                // it started again.
                .running, .paused, .pausing, .resuming, .not_observed => try w.print("{s} stopped", .{of}),
                .setting_up, .stopped, .starting, .dropping, .restoring => null,
            },
            .not_observed => return try w.print("Lost sight of {s}", .{of}),
            .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => return null,
        }
        return try w.print("Paused {s}", .{of});
    }

    /// A line is told once when it is first held, with all the copies that came by then, and once when it is
    /// answered: the copies that come later and the steps between are not.
    fn askTitle(w: *Walk, ask: *const Event.Ask, taken_back: ?api.AskAction) error{OutOfMemory}!?[]const u8 {
        const of = try w.name(ask.computer);
        const is_call = ask.service != 0;
        switch (ask.status) {
            .held => {
                if ((try w.held.getOrPut(w.arena, ask.line)).found_existing) return null;
                if (is_call) return try w.print("Held a call to port {d} on {s} for {s} for your answer", .{ ask.service, w.this_mac, of });
                return try w.print("Held a request to {f} on {s} for your answer", .{ ask.*, of });
            },
            .not_answered => return null,
            .answered => {},
        }
        const answer = taken_back orelse ask.answer orelse return null;
        const took_back = if (taken_back != null) "Took back " else "";
        const said = switch (answer) {
            .allow_once => "Allow once",
            .allow_and_add => "Allow & add",
            .deny => "Deny",
            .always_deny => "Always deny",
        };
        if (is_call) return try w.print("{s}{s} for a call to port {d} on {s} for {s}", .{ took_back, said, ask.service, w.this_mac, of });
        return switch (answer) {
            // An answer that adds a rule is about the host, whatever port was asked for.
            .allow_and_add, .always_deny => try w.print("{s}{s} for {s} on {s}", .{ took_back, said, ask.host, of }),
            .allow_once, .deny => try w.print("{s}{s} for {f} on {s}", .{ took_back, said, ask.*, of }),
        };
    }

    /// What a rule matches: requests to a host, tools that a provider runs, or calls to a service.
    fn matched(w: *Walk, rule: *const Event.Rule) error{OutOfMemory}![]const u8 {
        // A path is how one starts, so slashes alone name every path.
        const path = if (rule.service != 0 and std.mem.trim(u8, rule.path, "/").len == 0) "" else rule.path;
        const between = if (rule.method.len > 0 and path.len > 0) " " else "";
        const what = try w.print("{s}{s}{s}", .{ rule.method, between, path });
        if (rule.service != 0) {
            const field = rule.field orelse
                return w.print("{s} of port {d} on {s}", .{ if (what.len > 0) what else "all calls", rule.service, w.this_mac });
            const does = switch (field.op) {
                .equals => "is",
                .prefix => "starts with",
                .suffix => "ends with",
            };
            const values = try std.mem.join(w.arena, " or ", field.values);
            return w.print("{s} when {s} {s} {s} of port {d} on {s}", .{ if (what.len > 0) what else "calls", field.key, does, values, rule.service, w.this_mac });
        }
        return switch (rule.tool) {
            .none => if (what.len == 0) rule.host else w.print("{s} on {s}", .{ what, rule.host }),
            .any => w.print("every tool {s} runs itself", .{rule.host}),
            .equals => |tool| w.print("the tool {s} {s} runs itself", .{ tool, rule.host }),
            .versioned_prefix => |tool| w.print("the tool {s}\u{2026} {s} runs itself", .{ tool, rule.host }),
        };
    }
};
