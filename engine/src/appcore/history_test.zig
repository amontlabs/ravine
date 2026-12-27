//! History, held to the cases the app's own copy of its rules was held to (`HistoryTests`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const receipts = @import("receipts");
const history = @import("history.zig");

const api = engine.api;
const testing = std.testing;
const Projection = engine.core.projection.Projection;
const Entry = history.Entry;
const Item = history.Item;

const now: api.HistoryId = @fromBackingInt(0xab);
const now_hex = "000000000000000000000000000000ab";
const before_hex = "000000000000000000000000000000aa";

fn id(comptime Id: type, n: u64) Id {
    return @fromBackingInt(n);
}

fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch @panic("too long a text for a test");
}

fn added(computer: u64, name: []const u8, state: api.ComputerState) api.Event {
    return .{ .computer_added = .{ .computer = id(api.ComputerId, computer), .name = text(api.ComputerName, name), .state = state, .network_mode = .open, .parent_computer = null, .parent_checkpoint = null, .op = null } };
}

fn stateOf(state: api.ComputerState) api.Event {
    return .{ .computer_state = .{ .computer = id(api.ComputerId, 1), .state = state } };
}

fn paused(cause: ?api.PauseCause) api.Event {
    return .{ .computer_state = .{ .computer = id(api.ComputerId, 1), .state = .paused, .pause_cause = cause } };
}

fn checkpoint(cp: u64, parent: ?u64, taken: bool, label: ?[]const u8) api.Event {
    return .{ .computer_checkpoint = .{
        .computer = id(api.ComputerId, 1),
        .checkpoint = id(api.CheckpointId, cp),
        .parent = if (parent) |p| id(api.CheckpointId, p) else null,
        .taken = taken,
        .label = if (label) |l| text(api.Label, l) else null,
    } };
}

fn dropped(computer: u64) api.Event {
    return .{ .computer_dropped = .{ .computer = id(api.ComputerId, computer) } };
}

fn finished() api.Event {
    return .{ .operation_finished = .{ .op = id(api.OperationId, 12), .outcome = .done, .computer = id(api.ComputerId, 1) } };
}

fn ask(line: u32, status: api.AskLineStatus, answer: ?api.AskAction, service: u16) api.Event {
    return .{ .ask_line = .{
        .computer = id(api.ComputerId, 1),
        .fingerprint = @splat(0),
        .line = line,
        .host = text(api.Host, if (service == 0) "api.example.com" else ""),
        .port = 0,
        .method = text(api.RuleMethod, "POST"),
        .path = text(api.RulePath, "/v1"),
        .body_sha256 = null,
        .rule_version = 0,
        .status = status,
        .answer = answer,
        .copies = 1,
        .revision = 1,
        .service = service,
    } };
}

fn opening(port: u64, guest: u16) api.Event {
    return .{ .port_opening = .{ .id = id(api.PortId, port), .computer = id(api.ComputerId, 1), .guest_port = guest, .host_port = 4000, .kind = .forward, .state = .opening, .expires_awake_ns = 0, .granted_by = .you } };
}

fn opened(port: u64) api.Event {
    return .{ .port_state = .{ .port = id(api.PortId, port), .state = .open, .computer = id(api.ComputerId, 1) } };
}

fn closed(port: u64) api.Event {
    return .{ .port_closed = .{ .port = id(api.PortId, port), .computer = id(api.ComputerId, 1) } };
}

/// What the entries of a test live in, and the state they are shown beside.
const Bench = struct {
    state: std.heap.ArenaAllocator = .init(testing.allocator),
    shown: *Projection = undefined,

    fn init(b: *Bench) !void {
        b.shown = try b.state.allocator().create(Projection);
        inline for (@typeInfo(Projection).@"struct".field_names) |name| switch (@TypeOf(@field(b.shown, name))) {
            api.HistoryId => @field(b.shown, name) = now,
            api.EventSeq => @field(b.shown, name) = id(api.EventSeq, 100),
            else => @field(b.shown, name).len = 0,
        };
    }

    fn deinit(b: *Bench) void {
        b.state.deinit();
    }

    /// Computer 1 as shown now.
    fn computer(b: *Bench) *api.ComputerRow {
        b.shown.computers.len = 1;
        b.shown.computers.items[0] = .{
            .id = id(api.ComputerId, 1),
            .name = text(api.ComputerName, "dev-box"),
            .state = .stopped,
            .network_mode = .open,
            .last_checkpoint = null,
            .parent_computer = null,
            .parent_checkpoint = null,
            .op = null,
            .hosts = .{},
            .read_hosts = .{},
            .helper_gen = 0,
            .policy_epoch = 0,
            .acked_epoch = 0,
        };
        return &b.shown.computers.items[0];
    }

    fn items(b: *Bench, events: []const api.Event, first: u64) ![]const Item {
        const out = try b.state.allocator().alloc(Item, events.len);
        for (out, events, first..) |*item, event, seq| {
            item.* = (try Item.ofEvent(b.state.allocator(), &.{ .seq = id(api.EventSeq, seq), .ends_input = true, .event = event }, now)).?;
        }
        return out;
    }

    /// The entries of `told`, oldest first.
    fn build(b: *Bench, told: history.Told) ![]const Entry {
        var of = told;
        of.shown = b.shown;
        const entries = (try history.build(b.state.allocator(), &of)).entries;
        const out = try b.state.allocator().dupe(Entry, entries);
        std.mem.reverse(Entry, out);
        return out;
    }

    fn follow(b: *Bench, events: []const api.Event) ![]const Entry {
        return b.build(.{ .records = &.{}, .live = try b.items(events, 1), .shown = null });
    }

    /// Fails unless `events`, numbered from 1, make entries that say `titles`, oldest first.
    fn expectTitles(b: *Bench, titles: []const []const u8, events: []const api.Event) !void {
        try expectSaid(titles, try b.follow(events));
    }

    /// The items of `lines`, stored lines of the record of `scope`.
    fn record(b: *Bench, scope: ?u64, lines: []const []const u8) ![]const Item {
        const arena = b.state.allocator();
        var out: std.ArrayList(Item) = .empty;
        for (lines) |stored| if (try Item.ofLine(arena, &(try receipts.parseLines(arena, stored))[0], scope)) |item| try out.append(arena, item);
        return out.items;
    }

    /// A stored line of an event of the engine's, numbered `seq` in the record and in `in`, its history.
    fn line(b: *Bench, seq: u64, in: ?[]const u8, time_ns: i64, kind: []const u8, rest: []const u8) ![]const u8 {
        const arena = b.state.allocator();
        var buf: [30]u8 = undefined;
        const source = if (in) |hex| try std.fmt.allocPrint(arena, "{{\"engine_event\":{d},\"history\":\"{s}\"}}", .{ seq, hex }) else try std.fmt.allocPrint(arena, "{{\"engine_event\":{d}}}", .{seq});
        return std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{s},\"is\":\"fact\",\"kind\":\"{s}\",{s}}}", .{
            seq, &@as([64]u8, @splat('0')), io.json.rfc3339(&buf, time_ns), source, kind, rest,
        });
    }
};

fn expectSaid(titles: []const []const u8, entries: []const Entry) !void {
    for (titles[0..@min(titles.len, entries.len)], entries[0..@min(titles.len, entries.len)]) |want, *e| try testing.expectEqualStrings(want, e.title);
    try testing.expectEqual(titles.len, entries.len);
}

test "a rule on the tools a provider runs names them, and one on a service names its calls" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const any: api.Rule = .{ .id = text(api.RuleId, "r"), .action = .deny, .host = text(api.Host, "api.example.com"), .method = .{}, .path = .{}, .reason = .{} };
    var rules: [8]api.Rule = @splat(any);
    rules[0].tool = .any;
    rules[1].action = .hold;
    rules[1].tool = .{ .equals = text(api.ToolKind, "web_search") };
    rules[2].tool = .{ .versioned_prefix = text(api.ToolKind, "web_fetch_") };
    rules[4].action = .allow;
    rules[4].method = text(api.RuleMethod, "GET");
    rules[4].path = text(api.RulePath, "/v1");
    for (rules[5..]) |*rule| {
        rule.host = .{};
        rule.action = .allow;
        rule.service = 11434;
        rule.path = text(api.RulePath, "//");
    }
    rules[6].method = text(api.RuleMethod, "POST");
    rules[6].path = text(api.RulePath, "/api/chat");
    for (rules[6..], [_]api.FieldOp{ .prefix, .equals }) |*rule, op| {
        rule.field = .{ .key = text(api.FieldKey, "model"), .op = op, .values = .{} };
        try rule.field.?.values.append(text(api.FieldValue, "llama3:"));
        try rule.field.?.values.append(text(api.FieldValue, "mistral"));
    }
    const server = [_]?[]const u8{ null, null, null, null, null, "devbox", null, null };
    for (rules, server, [_][]const u8{
        "Added a rule that denies every tool api.example.com runs itself on web",
        "Added a rule that holds for your answer the tool web_search api.example.com runs itself on web",
        "Added a rule that denies the tool web_fetch_\u{2026} api.example.com runs itself on web",
        "Added a rule that denies api.example.com on web",
        "Added a rule that allows GET /v1 on api.example.com on web",
        "Added a rule that allows all calls of port 11434 on devbox for web",
        "Added a rule that allows POST /api/chat when model starts with llama3: or mistral of port 11434 on this Mac for web",
        "Added a rule that allows calls when model is llama3: or mistral of port 11434 on this Mac for web",
    }) |rule, of, want| {
        const live = try b.items(&.{ added(1, "web", .running), .{ .rule_added = .{ .computer = id(api.ComputerId, 1), .rule = rule } } }, 1);
        const entries = try b.build(.{ .records = &.{}, .live = live, .shown = null, .server = of });
        try testing.expectEqualStrings(want, entries[1].title);
    }
}

test "a checkpoint gone back to is a restore, whatever its number, and one taken is a checkpoint" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const entries = try b.follow(&.{
        added(1, "dev-box", .stopped),
        checkpoint(1, null, true, "before tests"),
        checkpoint(2, 1, true, ""),
        // The save taken before a restore is one taken.
        stateOf(.restoring),
        checkpoint(3, 2, true, null),
        checkpoint(1, 3, false, null),
        stateOf(.stopped),
        finished(),
        stateOf(.restoring),
        checkpoint(5, 1, false, null),
        stateOf(.stopped),
    });
    try expectSaid(&.{ "Set up dev-box", "Checkpoint #1 of dev-box (before tests)", "Checkpoint #2 of dev-box", "Checkpoint #3 of dev-box", "Restored dev-box to checkpoint #1", "Restored dev-box to checkpoint #5" }, entries);
    for ([_]history.Category{ .lifecycle, .checkpoint, .checkpoint, .checkpoint, .restore, .restore }, entries) |want, *e| try testing.expectEqual(want, e.category);
}

test "links and ports are told of their computer, though the port's opening was never read" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const approved: api.Event = .{ .link_resolved = .{ .link = id(api.LinkId, 9), .outcome = .approved, .computer = id(api.ComputerId, 1) } };
    for (try b.follow(&.{ added(1, "dev-box", .stopped), approved, closed(4) }), [_][]const u8{ "Set up dev-box", "Approved a browser sign-in link", "Closed a port of dev-box" }) |*e, want| {
        try testing.expectEqualStrings(want, e.title);
        try testing.expectEqual(1, e.computer);
    }
    // In the engine's own record, which names no computer; and written before they named theirs.
    const own = try b.record(null, &.{
        try b.line(1, now_hex, 1, "link_resolved", "\"link\":9,\"outcome\":\"denied\",\"computer_id\":2"),
        try b.line(2, now_hex, 2, "port_closed", "\"port\":4,\"computer_id\":2"),
        try b.line(3, now_hex, 3, "port_closed", "\"port\":4"),
    });
    const of_computer = try b.record(2, &.{try b.line(4, now_hex, 4, "port_closed", "\"port\":4")});
    const entries = try b.build(.{ .records = &.{ own, of_computer }, .live = &.{}, .shown = null });
    try testing.expectEqual(3, entries.len);
    for (entries) |*e| try testing.expectEqual(2, e.computer);
}

test "a line that leaves its computer to its record is told of it, whatever its number" {
    var b: Bench = .{};
    defer b.deinit();
    try b.init();
    const line = "{\"v\":1,\"seq\":4,\"prev\":\"" ++ @as([64]u8, @splat('0')) ++ "\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\"," ++
        "\"source\":{\"engine_event\":9,\"history\":\"" ++ now_hex ++ "\"},\"is\":\"fact\",\"kind\":\"link_resolved\",\"link\":1,\"outcome\":\"approved\"}";
    for ([_]u64{ 1, std.math.maxInt(i64), std.math.maxInt(i64) + 1, std.math.maxInt(u64) }) |scope| {
        const entries = try b.build(.{ .records = &.{try b.record(scope, &.{line})}, .live = &.{}, .shown = null });
        errdefer std.debug.print("computer {d}\n", .{scope});
        try testing.expectEqual(1, entries.len);
        try testing.expectEqual(scope, entries[0].computer);
    }
}

test "what is said of a computer's states" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const up = added(1, "web", .stopped);
    // A restore says nothing of the state it comes back in.
    try b.expectTitles(&.{ "Set up web", "Started web", "Paused web" }, &.{
        up,                stateOf(.starting), stateOf(.running),   stateOf(.restoring), stateOf(.running),
        stateOf(.pausing), stateOf(.paused),   stateOf(.restoring), stateOf(.paused),
    });
    // A pause nobody asked for says why, once.
    try b.expectTitles(&.{ "Set up web", "Started web", "Paused web: disk full", "Resumed web", "Paused web: disk error", "Resumed web", "Paused web" }, &.{
        up,                 stateOf(.starting), stateOf(.running),    paused(.disk_full),
        stateOf(.resuming), stateOf(.running),  paused(.disk_failed), stateOf(.resuming),
        stateOf(.running),  paused(null),       paused(.disk_full),
    });
    // Nothing is known of what came before.
    try b.expectTitles(&.{}, &.{stateOf(.running)});
    try b.expectTitles(&.{}, &.{stateOf(.stopped)});
    // A stop nobody asked for says that nobody did.
    const run = [_]api.Event{ up, stateOf(.starting), stateOf(.running) };
    for ([_]struct { []const api.Event, []const []const u8 }{
        .{ &.{stateOf(.stopped)}, &.{"web stopped"} },
        .{ &.{ stateOf(.pausing), stateOf(.paused), stateOf(.stopped) }, &.{ "Paused web", "web stopped" } },
        .{ &.{ stateOf(.not_observed), stateOf(.stopped) }, &.{ "Lost sight of web", "web stopped" } },
        .{ &.{ stateOf(.pausing), stateOf(.stopped) }, &.{"web stopped"} },
        .{ &.{ stateOf(.pausing), stateOf(.paused), stateOf(.resuming), stateOf(.stopped) }, &.{ "Paused web", "web stopped" } },
        .{ &.{ stateOf(.stopping), stateOf(.stopped) }, &.{"Stopped web"} },
    }) |case| {
        const entries = try b.follow(try std.mem.concat(b.state.allocator(), api.Event, &.{ &run, case[0] }));
        try expectSaid(case[1], entries[2..]);
    }
    // A start that failed ran nothing.
    try b.expectTitles(&.{"Set up web"}, &.{ up, stateOf(.starting), stateOf(.stopped) });
}

test "a burst of one request is told held once, and a yes taken back is no denial" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    for ([_]u16{ 0, 11434 }) |service| {
        const entries = try b.follow(&.{
            added(1, "web", .running),            ask(1, .held, null, service), ask(1, .held, null, service),
            ask(1, .not_answered, null, service), ask(2, .held, null, service), ask(2, .held, null, service),
        });
        try testing.expectEqual(3, entries.len);
        for (entries[1..], [_]u64{ 2, 5 }) |*e, seq| {
            try testing.expectEqual(seq, e.item.seq);
            try testing.expectEqualStrings(if (service == 0) "Held a request to api.example.com on web for your answer" else "Held a call to port 11434 on this Mac for web for your answer", e.title);
        }
    }
    const held = "Held a request to api.example.com on web for your answer";
    const up = added(1, "web", .running);
    const once = ask(1, .answered, .allow_once, 0);
    const deny = ask(1, .answered, .deny, 0);
    try b.expectTitles(&.{ "Set up web", held, "Allow once for api.example.com on web", "Took back Allow once for api.example.com on web" }, &.{ up, ask(1, .held, null, 0), once, deny });
    try b.expectTitles(&.{ "Set up web", held, "Allow & add for api.example.com on web", "Took back Allow & add for api.example.com on web" }, &.{ up, ask(1, .held, null, 0), ask(1, .answered, .allow_and_add, 0), deny });
    // Asked again after the yes, and denied: that is an answer.
    try b.expectTitles(&.{ "Set up web", held, "Allow once for api.example.com on web", "Deny for api.example.com on web" }, &.{ up, ask(1, .held, null, 0), once, ask(1, .held, null, 0), deny });
    try b.expectTitles(&.{ "Set up web", held, "Deny for api.example.com on web" }, &.{ up, ask(1, .held, null, 0), deny });
    try b.expectTitles(&.{ "Set up web", "Allow once for api.example.com on web", "Deny for api.example.com on web" }, &.{ up, once, ask(2, .answered, .deny, 0) });
    try b.expectTitles(&.{ "Set up web", "Allow once for a call to port 11434 on this Mac for web", "Took back Allow once for a call to port 11434 on this Mac for web" }, &.{ up, ask(1, .answered, .allow_once, 11434), ask(1, .answered, .deny, 11434) });
    // A port is said of a request alone, and an answer that adds a rule is about the host.
    var ported = [_]api.Event{ once, once, ask(1, .answered, .always_deny, 0) };
    for (&ported) |*event| event.ask_line.port = 8443;
    ported[1].ask_line.method = .{};
    for (&ported, [_][]const u8{ "Allow once for api.example.com:8443 on web", "Allow once for api.example.com on web", "Always deny for api.example.com on web" }) |event, want| {
        try b.expectTitles(&.{ "Set up web", want }, &.{ up, event });
    }
}

test "a port is said opened once it is, and one that never was is said so" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const entries = try b.follow(&.{
        added(1, "web", .running), opening(4, 1455), closed(4), opening(5, 3000), opened(5), closed(5),
        opening(6, 0),             opened(6),        closed(6), opening(7, 0),    closed(7), opening(8, 8080),
    });
    try expectSaid(&.{ "Set up web", "Port 1455 of web did not open", "Opened port 3000 of web", "Closed port 3000 of web", "Opened the preview of web", "Closed the preview of web", "The preview of web did not open" }, entries);
    for ([_]u64{ 1, 3, 5, 6, 8, 9, 11 }, entries) |seq, *e| try testing.expectEqual(seq, e.item.seq);
    // Events are missing between the two: whether it opened is not known.
    const live = try std.mem.concat(b.state.allocator(), Item, &.{ try b.items(&.{ added(1, "web", .running), opening(4, 1455) }, 1), try b.items(&.{closed(4)}, 9) });
    try expectSaid(&.{ "Set up web", "Closed port 1455 of web" }, try b.build(.{ .records = &.{}, .live = live, .shown = null }));
}

test "a computer that goes before its setup ended failed to be set up" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    var fork = added(2, "try-bun", .setting_up);
    fork.computer_added.parent_computer = id(api.ComputerId, 1);
    fork.computer_added.parent_checkpoint = id(api.CheckpointId, 7);
    const expired: api.Event = .{ .link_resolved = .{ .link = id(api.LinkId, 9), .outcome = .expired, .computer = id(api.ComputerId, 3) } };
    try b.expectTitles(&.{ "Set up dev-box", "Setup failed for dev-box", "Forked try-bun from checkpoint #7", "Setup failed for try-bun", "Set up keep", "Dropped keep" }, &.{
        added(1, "dev-box", .setting_up), dropped(1), fork, dropped(2), added(3, "keep", .stopped), dropped(3), expired,
    });
}

test "a fork that names no parent computer is one when its line was written before forks did" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const rest = "\"computer_id\":4,\"name\":\"old\",\"role\":\"fork\",\"state\":\"setting_up\",\"network_mode\":\"open\",\"parent_checkpoint\":11,\"op\":null";
    try expectSaid(&.{"Forked old from checkpoint #11"}, try b.build(.{ .records = &.{try b.record(4, &.{try b.line(1, now_hex, 1, "computer_added", rest)})}, .live = &.{}, .shown = null }));
    // One that says it has none names no fork, and neither does a line that lacks what it says, or is of no
    // event, or no fact of the engine's.
    const good = try b.line(1, now_hex, 1, "host_allowed", "\"computer_id\":1,\"host\":\"a.example\"");
    try testing.expectEqual(1, (try b.record(1, &.{good})).len);
    for ([_][]const u8{
        try b.line(1, now_hex, 1, "computer_added", rest ++ ",\"parent_computer\":null"),
        try b.line(1, now_hex, 1, "computer_added", "\"computer_id\":4,\"name\":\"old\",\"state\":\"stopped\",\"network_mode\":\"open\",\"parent_computer\":2"),
        try b.line(1, now_hex, 1, "host_allowed", "\"host\":\"a.example\""),
        try b.line(1, now_hex, 1, "host_allowed", "\"computer_id\":1,\"host\":7"),
        try b.line(1, now_hex, 1, "host_allowed", "\"computer_id\":-1,\"host\":\"a.example\""),
        try b.line(1, now_hex, 1, "network_mode", "\"computer_id\":1,\"mode\":\"ajar\""),
        try b.line(1, now_hex, 1, "control", "\"computer_id\":1"),
        try std.mem.replaceOwned(u8, b.state.allocator(), good, "\"fact\"", "\"report\""),
        try std.mem.replaceOwned(u8, b.state.allocator(), good, "{\"engine_event\":1,\"history\":\"" ++ now_hex ++ "\"}", "{\"outside\":\"x\"}"),
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try testing.expectEqual(0, (try b.record(1, &.{bad})).len);
    }
}

test "the records of several computers follow the engine's order, whatever their clocks say" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const base = 1_764_000_000_000_000_000;
    const rest = "\"state\":\"stopped\",\"network_mode\":\"open\",\"parent_computer\":null,\"parent_checkpoint\":null,\"op\":null";
    const records = [_][]const Item{
        try b.record(1, &.{
            try b.line(1, now_hex, base + 10, "computer_added", "\"computer_id\":1,\"name\":\"a\"," ++ rest),
            try b.line(3, now_hex, base + 20, "network_mode", "\"computer_id\":1,\"mode\":\"closed\""),
        }),
        // Its clock is behind.
        try b.record(2, &.{
            try b.line(2, now_hex, base + 1, "computer_added", "\"computer_id\":2,\"name\":\"b\"," ++ rest),
            try b.line(4, now_hex, base + 2, "network_mode", "\"computer_id\":2,\"mode\":\"limited\""),
        }),
    };
    // An event followed is the line's, once the line is read.
    const live = try b.items(&.{ .{ .network_mode = .{ .computer = id(api.ComputerId, 2), .mode = .limited } }, dropped(2) }, 4);
    const entries = try b.build(.{ .records = &records, .live = live, .shown = null });
    try expectSaid(&.{ "Set up a", "Set up b", "Set the network of a to closed", "Set the network of b to limited", "Dropped b" }, entries);
    for (entries[0..4]) |*e| try testing.expect(e.item.line != null);
    try testing.expectEqual(null, entries[4].item.line);
}

test "lines that name no history are told apart by their computer, and come before those shown" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    _ = b.computer();
    const old = "\"computer_id\":1,\"host\":\"a.example\"";
    const one = try b.record(1, &.{ try b.line(1, null, 1, "host_allowed", old), try b.line(9, before_hex, 3, "host_allowed", old) });
    const two = try b.record(2, &.{try b.line(1, null, 2, "host_allowed", "\"computer_id\":2,\"host\":\"b.example\"")});
    try b.shown.computers.items[0].hosts.append(text(api.Host, "a.example"));
    const entries = try b.build(.{ .records = &.{ one, two, one }, .live = try b.items(&.{dropped(2)}, 1), .shown = null });
    try expectSaid(&.{ "Allowed a.example on computer #1", "Allowed b.example on computer #2", "Allowed a.example on computer #1", "Dropped computer #2" }, entries);
    // One of an earlier history offers nothing to undo.
    for (entries) |*e| try testing.expectEqual(null, e.revert);
}

test "what was known of a computer is forgotten when events are missing, unless its record was read whole" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const live = try std.mem.concat(b.state.allocator(), Item, &.{ try b.items(&.{added(1, "dev-box", .setting_up)}, 1), try b.items(&.{dropped(1)}, 5) });
    try expectSaid(&.{ "Set up dev-box", "Dropped dev-box" }, try b.build(.{ .records = &.{}, .live = live, .shown = null }));
    try expectSaid(&.{ "Set up dev-box", "Setup failed for dev-box" }, try b.build(.{ .records = &.{}, .live = live, .shown = null, .whole = &.{1} }));
    // A yes may have been used, and a mode set, in between.
    const more = try std.mem.concat(b.state.allocator(), Item, &.{
        try b.items(&.{ added(1, "web", .running), ask(1, .answered, .allow_once, 0) }, 1), try b.items(&.{ask(1, .answered, .deny, 0)}, 9),
    });
    const entries = try b.build(.{ .records = &.{}, .live = more, .shown = null });
    try testing.expectEqualStrings("Deny for api.example.com on web", entries[2].title);
}

test "a revert is offered only where the state shown would take it and change" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const events = [_]api.Event{
        added(1, "dev-box", .stopped),                                                checkpoint(1, null, true, null), checkpoint(2, 1, true, null),
        .{ .network_mode = .{ .computer = id(api.ComputerId, 1), .mode = .closed } }, checkpoint(2, 1, false, null),
    };
    const row = b.computer();
    row.network_mode = .closed;
    row.last_checkpoint = id(api.CheckpointId, 2);
    const entries = try b.follow(&events);
    const back: history.Revert = .{ .restore_checkpoint = .{ .computer = 1, .checkpoint = 1 } };
    for ([_]?history.Revert{ null, back, null, .{ .set_network_mode = .{ .computer = 1, .mode = .open } }, back }, entries) |want, *e| try testing.expectEqualDeep(want, e.revert);

    // An operation holds it, it is not at rest, or it is gone.
    row.op = id(api.OperationId, 9);
    for (try b.follow(&events)) |*e| try testing.expectEqual(null, e.revert);
    row.op = null;
    row.state = .starting;
    for (try b.follow(&events)) |*e| try testing.expectEqual(null, e.revert);
    b.shown.computers.len = 0;
    for (try b.follow(&events)) |*e| try testing.expectEqual(null, e.revert);
}

test "a host, a secret and a service are taken back while the state shown has them" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const computer = id(api.ComputerId, 1);
    const secret = id(api.SecretId, 3);
    const host: api.HostChange = .{ .computer = computer, .host = text(api.Host, "a.example") };
    const env = text(api.EnvVar, "TOKEN");
    const grant: api.ServiceGrant = .{ .port = 11434, .name = text(api.ServiceName, "ollama"), .grant = 5 };
    const events = [_]api.Event{
        .{ .host_allowed = host },
        .{ .host_read = host },
        .{ .host_unread = host },
        .{ .host_revoked = host },
        .{ .secret_attached = .{ .secret = secret, .computer = computer, .env_var = env } },
        .{ .secret_detached = .{ .secret = secret, .computer = computer } },
        .{ .service_granted = .{ .computer = computer, .grant = grant } },
        .{ .service_revoked = .{ .computer = computer, .port = 11434 } },
        .{ .secret_added = .{ .secret = secret, .name = text(api.SecretName, "github") } },
        .{ .secret_deleted = .{ .secret = secret } },
        .{ .port_granted = .{ .computer = computer, .first = 3000, .last = 3000 } },
        .{ .port_revoked = .{ .computer = computer, .first = 5170, .last = 5180 } },
        .{ .rule_removed = .{ .computer = computer, .id = text(api.RuleId, "r1") } },
        .{ .ask_unlisted = .{ .computer = computer, .on = true } },
        .{ .files_imported = .{ .computer = computer, .op = id(api.OperationId, 1), .spec = .{ .source = text(@FieldType(api.ImportSpec, "source"), "/a"), .dest = text(api.GuestPath, "work"), .include_ignored = false, .include_env = false, .https_remotes = false }, .outcome = .done, .summary = null } },
        .{ .session_evicted = .{ .session = @fromBackingInt(1) } },
    };
    const titles = [_][]const u8{
        "Allowed a.example on computer #1",                        "Turned reading on for a.example on computer #1",     "Turned reading off for a.example on computer #1",
        "Revoked a.example on computer #1",                        "Gave secret github to computer #1 as TOKEN",         "Took secret github back from computer #1",
        "Let computer #1 reach port 11434 on this Mac, as ollama", "Took back port 11434 of this Mac from computer #1",  "Added secret github",
        "Deleted secret github",                                   "Pre-granted port 3000 of computer #1",               "Removed the pre-grant of ports 5170\u{2013}5180 of computer #1",
        "Removed rule r1 of computer #1",                          "Turned asking on unlisted hosts on for computer #1", "Copied from your Mac into computer #1 at ~/work",
    };
    b.shown.secrets.len = 1;
    b.shown.secrets.items[0] = .{ .id = secret, .name = text(api.SecretName, "github"), .hosts = .{} };
    // Not shown, nothing is offered: turning reading on again is not either.
    const gone = try b.follow(&events);
    try expectSaid(&titles, gone);
    for (gone) |*e| try testing.expectEqual(null, e.revert);

    const row = b.computer();
    try row.hosts.append(host.host);
    try row.services.append(grant);
    try b.shown.attachments.append(.{ .secret = secret, .computer = computer, .env_var = env });
    const of_host: @FieldType(history.Revert, "revoke_host") = .{ .computer = 1, .host = "a.example" };
    for ([_]?history.Revert{ .{ .revoke_host = of_host }, null, .{ .read_host = of_host }, null, .{ .detach_secret = .{ .secret = 3, .computer = 1 } }, null, .{ .revoke_service = .{ .computer = 1, .port = 11434 } } }, (try b.follow(&events))[0..7]) |want, *e| {
        try testing.expectEqualDeep(want, e.revert);
    }
    // Reading is on, and the grant is another of the same port.
    try row.read_hosts.append(host.host);
    row.services.items[0].grant = 6;
    for ([_]?history.Revert{ .{ .revoke_host = of_host }, .{ .unread_host = of_host }, null, null, .{ .detach_secret = .{ .secret = 3, .computer = 1 } }, null, null }, (try b.follow(&events))[0..7]) |want, *e| {
        try testing.expectEqualDeep(want, e.revert);
    }
    // An import that placed nothing, and one whose end is not known.
    var failed = [_]api.Event{ events[14], events[14] };
    failed[0].files_imported.outcome = .{ .failed = .source_changed };
    failed[1].files_imported.outcome = .{ .failed = .outcome_unknown };
    try b.expectTitles(&.{ "Copy into computer #1 at ~/work placed nothing", "Copy into computer #1 at ~/work not known to be in place" }, &failed);
}

/// Items made and entries built, in memory of `gpa`.
fn madeAndBuilt(gpa: std.mem.Allocator, stored: []const u8, shown: *const Projection) !void {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var of_line = (try Item.ofLine(gpa, &(try receipts.parseLines(scratch.allocator(), stored))[0], 1)).?;
    defer of_line.deinit(gpa);
    var followed = (try Item.ofEvent(gpa, &.{ .seq = id(api.EventSeq, 2), .ends_input = true, .event = checkpoint(4, null, true, "label") }, now)).?;
    defer followed.deinit(gpa);
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const built = try history.build(state.allocator(), &.{ .records = &.{(&of_line)[0..1]}, .live = (&followed)[0..1], .shown = shown });
    try testing.expectEqual(2, built.entries.len);
}

test "History, every allocation failed" {
    var b: Bench = .{};
    try b.init();
    defer b.deinit();
    const stored = try b.line(1, now_hex, 1, "secret_attached", "\"secret\":3,\"computer_id\":1,\"env_var\":\"TOKEN\"");
    try testing.checkAllAllocationFailures(testing.allocator, madeAndBuilt, .{ stored, b.shown });
}
