//! The files the shipped extensions name beside their manifests: each one a file it ships and no
//! other, every reading map compiled and verified and the very text the decoders read, and every
//! panel checked and shown over the record lines its own extension's reading maps write of a call.

const std = @import("std");
const decoders = @import("decoders");
const panels = @import("panels");
const manifest = @import("manifest.zig");
const registry = @import("registry.zig");

const rmap = decoders.rmap;
const facts = decoders.facts;
const testing = std.testing;
const gpa = testing.allocator;

fn hasFile(s: registry.Shipped, name: []const u8) bool {
    for (s.files) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

test "every decoder and panel a shipped manifest names is a file it ships, and it ships no other" {
    for (registry.shipped) |s| {
        var m = try manifest.parseAndValidate(gpa, s.bytes, null);
        defer m.deinit();
        for (m.decoders) |d| try testing.expect(hasFile(s, d));
        for (m.panels) |p| switch (p) {
            .file => |f| try testing.expect(hasFile(s, f)),
            // A shipped panel is a file a person can read on its own.
            .spec => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(m.decoders.len + m.panels.len, s.files.len);
        for (s.files, 0..) |f, i| {
            for (s.files[0..i]) |other| try testing.expect(!std.mem.eql(u8, other.name, f.name));
            try testing.expect(registry.shippedFile(s.id, f.name).?.ptr == f.bytes.ptr);
        }
    }
    try testing.expectEqual(@as(?[]const u8, null), registry.shippedFile("anthropic", "manifest.json"));
    try testing.expectEqual(@as(?[]const u8, null), registry.shippedFile("github", "traffic.json"));
}

/// The reading maps the extensions ship, compiled, with the extension of each.
const Maps = struct {
    programs: [8]rmap.Program,
    ext: [8][]const u8,
    n: usize,

    fn load() !*Maps {
        const maps = try gpa.create(Maps);
        errdefer gpa.destroy(maps);
        maps.n = 0;
        for (registry.shipped) |s| {
            for (s.files) |f| {
                if (!std.mem.endsWith(u8, f.name, ".rvn")) continue;
                var diag: rmap.compiler.Diag = .{};
                rmap.compile(f.bytes, &maps.programs[maps.n], &diag) catch |err| {
                    std.debug.print("{s}/{s}:{d}: {t}\n", .{ s.id, f.name, diag.line, err });
                    return err;
                };
                try rmap.verify(&maps.programs[maps.n]);
                maps.ext[maps.n] = s.id;
                maps.n += 1;
            }
        }
        return maps;
    }

    fn of(maps: *const Maps, format: []const u8) ?*const rmap.Program {
        for (maps.programs[0..maps.n]) |*p| {
            if (std.mem.eql(u8, p.formatName(), format)) return p;
        }
        return null;
    }
};

test "every shipped reading map compiles, verifies, and is the one text the decoders read" {
    const maps = try Maps.load();
    defer gpa.destroy(maps);
    // Each format the decoders read is one shipped file, byte for byte, and each file is one.
    try testing.expectEqual(rmap.providers.texts.len, maps.n);
    for (rmap.providers.texts) |t| {
        var found: usize = 0;
        for (registry.shipped) |s| {
            for (s.files) |f| {
                if (std.mem.eql(u8, f.bytes, t[1])) found += 1;
            }
        }
        try testing.expectEqual(@as(usize, 1), found);
        const p = maps.of(t[0].name()) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(t[0].name(), p.formatName());
    }
    // Each map belongs to the extension of its provider.
    for (maps.programs[0..maps.n], maps.ext[0..maps.n]) |*p, ext| {
        const want: []const u8 = if (std.mem.startsWith(u8, p.formatName(), "anthropic-")) "anthropic" else if (std.mem.startsWith(u8, p.formatName(), "openai-")) "openai" else "google";
        try testing.expectEqualStrings(want, ext);
    }
}

/// The record's lines of what a reading map read, as `helper/runner/managed_record.zig` writes
/// them (`boundaryLine`): a fact about a tool (`tool_call`, `tool_use`, `tool_input`,
/// `tool_result`) is a `tool_call` line, any other a `model_call` line, and the program's account
/// is no line of the call.
const Lines = struct {
    out: std.ArrayList(u8) = .empty,
    id: u64,
    side: facts.Side = .request,
    failed: bool = false,

    pub fn fact(l: *Lines, f: facts.Fact) void {
        var buf: [2048]u8 = undefined;
        const text = facts.asText(&buf, f) orelse return;
        l.write(text) catch {
            l.failed = true;
        };
    }

    pub fn account(_: *Lines, _: facts.Account) void {}

    fn write(l: *Lines, text: []const u8) !void {
        const tool = for ([_][]const u8{ "tool_call", "tool_use", "tool_input", "tool_result" }) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) break true;
        } else false;
        var w: std.Io.Writer.Allocating = .fromArrayList(gpa, &l.out);
        defer l.out = w.toArrayList();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write(if (tool) "tool_call" else "model_call");
        try jw.objectField("id");
        try jw.write(l.id);
        try jw.objectField("request");
        try jw.write(1);
        try jw.objectField("side");
        try jw.write(@tagName(l.side));
        try jw.objectField("fact");
        try jw.write(text);
        try jw.endObject();
        try w.writer.writeByte('\n');
    }

    /// The boundary's line of the request, which names the reading map its path took.
    fn request(l: *Lines, format: []const u8, host: []const u8) !void {
        try l.out.print(gpa, "{{\"kind\":\"request\",\"method\":\"POST\",\"path\":\"/\",\"format\":\"{s}\",\"id\":{d},\"request\":1,\"host\":\"{s}\"}}\n", .{ format, l.id, host });
    }

    fn read(l: *Lines, p: *const rmap.Program, side: facts.Side, bytes: []const u8) !void {
        l.side = side;
        const b = try gpa.create(rmap.Body(Lines));
        defer gpa.destroy(b);
        try b.init(p, side, .json, l);
        b.plain(bytes);
        b.finish();
        try testing.expect(!l.failed);
    }
};

/// One call of each format, as a program and its provider write it: the tools each provider runs
/// for search and for reading pages, turned on, and a reply with its counts. Then calls that
/// look like those and are not, or are under another name: a tool of the program named like
/// Anthropic's, OpenAI's dated kinds, a search model, and one Google tool turned on twice.
const Sample = struct { format: []const u8, host: []const u8, request: []const u8, reply: []const u8 = "" };
const samples = [_]Sample{
    .{
        .format = "anthropic-messages",
        .host = "api.anthropic.com",
        .request =
        \\{"model":"claude-fable-5-2","max_tokens":1024,"tools":[{"type":"web_search_20250305","name":"web_search"},{"type":"web_fetch_20250910","name":"web_fetch"},{"name":"read_file","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":"hi"}]}
        ,
        .reply =
        \\{"id":"msg_01","type":"message","role":"assistant","model":"claude-fable-5-2-20261101","content":[{"type":"server_tool_use","id":"srvtoolu_01","name":"web_search","input":{"query":"x"}},{"type":"tool_use","id":"toolu_01","name":"read_file","input":{}}],"stop_reason":"tool_use","usage":{"input_tokens":1200,"cache_read_input_tokens":800,"cache_creation_input_tokens":64,"output_tokens":340}}
        ,
    },
    .{
        .format = "openai-responses",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-6","tools":[{"type":"web_search"},{"type":"web_search_preview"},{"type":"function","name":"bash"}],"input":"hi"}
        ,
        .reply =
        \\{"id":"resp_1","object":"response","status":"completed","model":"gpt-6-2026-10-01","output":[{"type":"web_search_call","id":"ws_1","status":"completed","action":{"type":"search","query":"x"}},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"bash","arguments":"{}"}],"usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":40},"output_tokens":20,"output_tokens_details":{"reasoning_tokens":5},"total_tokens":120}}
        ,
    },
    .{
        .format = "openai-chat",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-6","messages":[{"role":"user","content":"hi"}],"web_search_options":{},"tools":[{"type":"function","function":{"name":"bash"}}]}
        ,
        .reply =
        \\{"id":"chatcmpl-1","object":"chat.completion","model":"gpt-6-2026-10-01","choices":[{"index":0,"message":{"role":"assistant","tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":100,"completion_tokens":20,"total_tokens":120,"prompt_tokens_details":{"cached_tokens":40},"completion_tokens_details":{"reasoning_tokens":5}}}
        ,
    },
    .{
        .format = "gemini",
        .host = "generativelanguage.googleapis.com",
        .request =
        \\{"contents":[{"role":"user","parts":[{"text":"hi"}]}],"tools":[{"googleSearch":{}},{"urlContext":{}},{"functionDeclarations":[{"name":"bash"}]}]}
        ,
        .reply =
        \\{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"bash","args":{}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":20,"totalTokenCount":125,"cachedContentTokenCount":40,"thoughtsTokenCount":5},"modelVersion":"gemini-3-pro","responseId":"r1"}
        ,
    },
    .{
        .format = "anthropic-messages",
        .host = "api.anthropic.com",
        .request =
        \\{"model":"claude-fable-5-2","max_tokens":1024,"tools":[{"name":"web_search","input_schema":{"type":"object"}}],"messages":[]}
        ,
    },
    .{
        .format = "openai-responses",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-6","tools":[{"type":"web_search_2025_08_26"},{"type":"web_search_preview_2025_03_11"}],"input":"hi"}
        ,
    },
    .{
        .format = "openai-chat",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-4o-search-preview","messages":[],"web_search_options":{}}
        ,
    },
    .{
        .format = "gemini",
        .host = "generativelanguage.googleapis.com",
        .request =
        \\{"contents":[],"tools":[{"googleSearch":{}},{"googleSearch":{}},{"googleSearchRetrieval":{}}]}
        ,
    },
};

/// How many sample calls are of `format`.
fn callsOf(format: []const u8) i64 {
    var n: i64 = 0;
    for (samples) |sample| n += @intFromBool(std.mem.eql(u8, sample.format, format));
    return n;
}

/// The value of item `item` of the widget `widget` of a panel's output.
fn itemOf(out: std.json.Value, widget: []const u8, item: []const u8) ?std.json.Value {
    for (out.object.get("widgets").?.array.items) |w| {
        const id = w.object.get("id") orelse continue;
        if (!std.mem.eql(u8, id.string, widget)) continue;
        for (w.object.get("items").?.array.items) |i| {
            if (std.mem.eql(u8, i.object.get("id").?.string, item)) return i.object.get("value").?;
        }
    }
    return null;
}

/// What each shipped panel shows of its own format's call, beside a call of every other format:
/// the widget, the item and its value.
const Want = struct { panel: []const u8, widget: []const u8, item: []const u8, value: i64 };
const wants = [_]Want{
    .{ .panel = "anthropic-traffic", .widget = "totals", .item = "calls", .value = 2 },
    .{ .panel = "anthropic-traffic", .widget = "totals", .item = "input", .value = 1200 },
    .{ .panel = "anthropic-traffic", .widget = "totals", .item = "cache-read", .value = 800 },
    .{ .panel = "anthropic-traffic", .widget = "totals", .item = "cache-write", .value = 64 },
    .{ .panel = "anthropic-traffic", .widget = "totals", .item = "output", .value = 340 },
    .{ .panel = "anthropic-traffic", .widget = "tools", .item = "web-search", .value = 1 },
    .{ .panel = "anthropic-traffic", .widget = "tools", .item = "web-fetch", .value = 1 },
    .{ .panel = "anthropic-traffic", .widget = "tools", .item = "provider-calls", .value = 1 },
    .{ .panel = "anthropic-traffic", .widget = "tools", .item = "program-calls", .value = 1 },
    .{ .panel = "anthropic-traffic", .widget = "tools", .item = "unknown-tools", .value = 0 },
    .{ .panel = "openai-responses-traffic", .widget = "totals", .item = "calls", .value = 2 },
    .{ .panel = "openai-responses-traffic", .widget = "totals", .item = "input", .value = 100 },
    .{ .panel = "openai-responses-traffic", .widget = "totals", .item = "cache-read", .value = 40 },
    .{ .panel = "openai-responses-traffic", .widget = "totals", .item = "output", .value = 20 },
    .{ .panel = "openai-responses-traffic", .widget = "totals", .item = "reasoning", .value = 5 },
    .{ .panel = "openai-responses-traffic", .widget = "tools", .item = "web-search", .value = 2 },
    .{ .panel = "openai-responses-traffic", .widget = "tools", .item = "web-search-preview", .value = 2 },
    .{ .panel = "openai-responses-traffic", .widget = "tools", .item = "searches", .value = 1 },
    .{ .panel = "openai-responses-traffic", .widget = "tools", .item = "provider-calls", .value = 1 },
    .{ .panel = "openai-responses-traffic", .widget = "tools", .item = "program-calls", .value = 1 },
    .{ .panel = "openai-chat-traffic", .widget = "totals", .item = "calls", .value = 2 },
    .{ .panel = "openai-chat-traffic", .widget = "totals", .item = "output", .value = 20 },
    .{ .panel = "openai-chat-traffic", .widget = "totals", .item = "cache-read", .value = 40 },
    .{ .panel = "openai-chat-traffic", .widget = "tools", .item = "web-search", .value = 2 },
    .{ .panel = "openai-chat-traffic", .widget = "tools", .item = "search-model", .value = 1 },
    .{ .panel = "openai-chat-traffic", .widget = "tools", .item = "program-calls", .value = 1 },
    .{ .panel = "google-traffic", .widget = "totals", .item = "calls", .value = 2 },
    .{ .panel = "google-traffic", .widget = "totals", .item = "input", .value = 100 },
    .{ .panel = "google-traffic", .widget = "totals", .item = "output", .value = 20 },
    .{ .panel = "google-traffic", .widget = "totals", .item = "reasoning", .value = 5 },
    .{ .panel = "google-traffic", .widget = "tools", .item = "google-search", .value = 2 },
    .{ .panel = "google-traffic", .widget = "tools", .item = "search-retrieval", .value = 1 },
    .{ .panel = "google-traffic", .widget = "tools", .item = "search-retrieval-snake", .value = 0 },
    .{ .panel = "google-traffic", .widget = "tools", .item = "url-context", .value = 1 },
    .{ .panel = "google-traffic", .widget = "tools", .item = "program-calls", .value = 1 },
};

test "every shipped panel is checked, keeps its own format's calls, and shows what its maps read" {
    const maps = try Maps.load();
    defer gpa.destroy(maps);
    // Every sample's call, each on a connection of its own, read with its format's map.
    var lines: Lines = .{ .id = 0 };
    defer lines.out.deinit(gpa);
    for (samples, 1..) |sample, id| {
        const p = maps.of(sample.format) orelse return error.TestUnexpectedResult;
        lines.id = id;
        try lines.request(sample.format, sample.host);
        try lines.read(p, .request, sample.request);
        if (sample.reply.len > 0) try lines.read(p, .reply, sample.reply);
    }
    // Two calls whose formats no shipped panel names: one read by an unknown map, one routed
    // to none.
    lines.id = 90;
    try lines.request("ollama-chat", "localhost.example.org");
    try lines.write("tokens.output=999");
    lines.id = 91;
    try lines.write("tokens.output=999");
    // A request routed to Chat Completions that the boundary did not read, such as a GET with a
    // query: its lines carry no fact, so it is no call.
    lines.id = 92;
    try lines.request("openai-chat", "api.openai.com");
    try lines.out.appendSlice(gpa, "{\"kind\":\"model_call\",\"id\":92,\"request\":1,\"side\":\"request\",\"not_read\":true}\n");
    try lines.out.appendSlice(gpa, "{\"kind\":\"model_call\",\"id\":92,\"request\":1,\"side\":\"reply\",\"header\":\"x-request-id\",\"value\":\"req_1\"}\n");

    const panel = try gpa.create(panels.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, panels.spec.scratch_min);
    defer gpa.free(scratch);
    const ev = try gpa.create(panels.Evaluator);
    defer gpa.destroy(ev);
    var shown: usize = 0;
    for (registry.shipped) |s| {
        for (s.files) |f| {
            if (!std.mem.endsWith(u8, f.name, ".json")) continue;
            try panels.parse(f.bytes, scratch, panel);
            // Its format is one a map of its own extension reads.
            const format = for (panel.from[0..panel.n_from]) |*flt| {
                if (std.mem.eql(u8, panel.field(flt.field), "format")) break flt.eq.str.slice();
            } else return error.TestUnexpectedResult;
            const p = maps.of(format) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(s.id, maps.ext[(@intFromPtr(p) - @intFromPtr(&maps.programs)) / @sizeOf(rmap.Program)]);
            try testing.expectEqual(panels.spec.Where.traffic, panel.where);

            ev.init(panel);
            var it = std.mem.splitScalar(u8, lines.out.items, '\n');
            while (it.next()) |l| ev.line(l);
            ev.finish();
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try ev.write(&out.writer);
            const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
            defer parsed.deinit();
            const v = parsed.value;
            try testing.expectEqual(@as(i64, 0), v.object.get("skipped").?.integer);
            try testing.expectEqual(callsOf(format), v.object.get("counted").?.integer);
            for (wants) |want| {
                if (!std.mem.eql(u8, want.panel, panel.id.slice())) continue;
                const got = itemOf(v, want.widget, want.item) orelse return error.TestUnexpectedResult;
                testing.expectEqual(want.value, got.integer) catch |err| {
                    std.debug.print("{s} {s}.{s}: {s}\n", .{ want.panel, want.widget, want.item, out.written() });
                    return err;
                };
            }
            shown += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), shown);
}

/// The kind of each tool a reading map declares of a request, in order.
const Declared = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    pub fn fact(d: *Declared, f: facts.Fact) void {
        switch (f) {
            .tool_declared => |t| {
                d.out.appendSlice(gpa, t.kind) catch {
                    d.failed = true;
                };
                d.out.append(gpa, '\n') catch {
                    d.failed = true;
                };
            },
            else => {},
        }
    }

    pub fn account(_: *Declared, _: facts.Account) void {}
};

/// Whether `rule` applies to a tool of kind `kind` declared in a request to `host`, as
/// `manifest.Match` says: the beginning of the kind, or all of it.
fn ruleHolds(rule: *const manifest.Rule, host: []const u8, kind: []const u8) bool {
    if (!std.mem.eql(u8, rule.host, host) or !std.mem.eql(u8, rule.fact, "tool_declared")) return false;
    return switch (rule.match) {
        .any => true,
        .versioned_prefix => |p| std.mem.startsWith(u8, kind, p),
        .equals => |e| std.mem.eql(u8, kind, e),
    };
}

/// A request a program writes, and for each tool its extension's reading map declares of it, the
/// kind and the ids of the rules that apply to it (`-` for none).
const RuleCase = struct { ext: []const u8, format: []const u8, host: []const u8, request: []const u8, want: []const u8 };
const rule_cases = [_]RuleCase{
    .{
        .ext = "anthropic",
        .format = "anthropic-messages",
        .host = "api.anthropic.com",
        .request =
        \\{"model":"claude-fable-5-2","max_tokens":1,"tools":[{"type":"web_search_20250305","name":"web_search"},{"type":"web_fetch_20250910","name":"web_fetch"},{"name":"web_search","input_schema":{"type":"object"}},{"type":"bash_20250124","name":"bash"}],"messages":[]}
        ,
        .want =
        \\web_search_20250305 allow-anthropic-web-search
        \\web_fetch_20250910 hold-anthropic-web-fetch
        \\ -
        \\bash_20250124 -
        \\
        ,
    },
    .{
        .ext = "openai",
        .format = "openai-responses",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-4o-search-preview","tools":[{"type":"web_search"},{"type":"web_search_preview"},{"type":"web_search_2025_08_26"},{"type":"function","name":"web_search"}],"input":"hi"}
        ,
        .want =
        \\search_model allow-openai-search-model
        \\web_search allow-openai-web-search
        \\web_search_preview allow-openai-web-search
        \\web_search_2025_08_26 allow-openai-web-search
        \\function -
        \\
        ,
    },
    .{
        .ext = "openai",
        .format = "openai-responses",
        .host = "chatgpt.com",
        .request =
        \\{"model":"gpt-6","tools":[{"type":"web_search"},{"type":"custom","name":"web_search"}],"input":"hi"}
        ,
        .want =
        \\web_search allow-chatgpt-web-search
        \\custom -
        \\
        ,
    },
    .{
        .ext = "openai",
        .format = "openai-chat",
        .host = "api.openai.com",
        .request =
        \\{"model":"gpt-4o-search-preview","messages":[],"web_search_options":{},"tools":[{"type":"function","function":{"name":"web_search"}}]}
        ,
        .want =
        \\search_model allow-openai-search-model
        \\web_search_options allow-openai-web-search
        \\function -
        \\
        ,
    },
    .{
        .ext = "google",
        .format = "gemini",
        .host = "generativelanguage.googleapis.com",
        .request =
        \\{"contents":[],"tools":[{"googleSearch":{}},{"google_search":{}},{"googleSearchRetrieval":{}},{"google_search_retrieval":{}},{"urlContext":{}},{"url_context":{}},{"googleSearchFoo":{}},{"url_contextual":{}},{"functionDeclarations":[{"name":"googleSearch"}]}]}
        ,
        .want =
        \\googleSearch allow-google-search
        \\google_search allow-google-search-snake-case
        \\googleSearchRetrieval allow-google-search-retrieval
        \\google_search_retrieval allow-google-search-retrieval-snake-case
        \\urlContext hold-google-url-context
        \\url_context hold-google-url-context-snake-case
        \\googleSearchFoo -
        \\url_contextual -
        \\ -
        \\
        ,
    },
};

test "every shipped rule applies to the kind its reading map gives the provider's tool, and to no tool of the program" {
    const maps = try Maps.load();
    defer gpa.destroy(maps);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(gpa);
    for (rule_cases) |c| {
        const s = for (registry.shipped) |s| {
            if (std.mem.eql(u8, s.id, c.ext)) break s;
        } else return error.TestUnexpectedResult;
        var m = try manifest.parseAndValidate(gpa, s.bytes, null);
        defer m.deinit();
        const p = maps.of(c.format) orelse return error.TestUnexpectedResult;
        var d: Declared = .{};
        defer d.out.deinit(gpa);
        const b = try gpa.create(rmap.Body(Declared));
        defer gpa.destroy(b);
        try b.init(p, .request, .json, &d);
        b.plain(c.request);
        b.finish();
        try testing.expect(!d.failed);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var kinds = std.mem.splitScalar(u8, d.out.items, '\n');
        while (kinds.next()) |kind| {
            if (kinds.peek() == null) break;
            try got.appendSlice(gpa, kind);
            var any = false;
            for (m.rules) |*rule| {
                if (!ruleHolds(rule, c.host, kind)) continue;
                try got.print(gpa, " {s}", .{rule.id});
                try used.put(gpa, try arena.allocator().dupe(u8, rule.id), {});
                any = true;
            }
            if (!any) try got.appendSlice(gpa, " -");
            try got.append(gpa, '\n');
        }
        try testing.expectEqualStrings(c.want, got.items);
    }
    // Every rule a shipped extension brings on a host applies to a tool of some request. A rule on
    // a service applies to no tool: it is read by the request it matches (see the Local Model's).
    for (registry.shipped) |s| {
        var m = try manifest.parseAndValidate(gpa, s.bytes, null);
        defer m.deinit();
        for (m.rules) |*rule| {
            if (rule.service != 0) continue;
            testing.expect(used.contains(rule.id)) catch |err| {
                std.debug.print("no request turns on a tool rule {s} applies to\n", .{rule.id});
                return err;
            };
        }
    }
}

/// Who runs each tool that OpenAI's map reads in `request`, in order: `p` the program, `o` OpenAI, `?` not known.
fn runnersIn(p: *const rmap.Program, request: []const u8, out: []u8) ![]const u8 {
    const Runners = struct {
        out: []u8,
        n: usize = 0,

        pub fn fact(r: *@This(), f: facts.Fact) void {
            switch (f) {
                .tool_declared => |t| if (r.n < r.out.len) {
                    r.out[r.n] = switch (t.runs) {
                        .program => 'p',
                        .provider => 'o',
                        .unknown => '?',
                    };
                    r.n += 1;
                },
                else => {},
            }
        }

        pub fn account(_: *@This(), _: facts.Account) void {}
    };
    var r: Runners = .{ .out = out };
    const b = try gpa.create(rmap.Body(Runners));
    defer gpa.destroy(b);
    try b.init(p, .request, .json, &r);
    b.plain(request);
    b.finish();
    return out[0..r.n];
}

test "OpenAI's map reads each tool of a namespace, in the request's tools as inside the conversation" {
    const maps = try Maps.load();
    defer gpa.destroy(maps);
    const p = maps.of("openai-responses") orelse return error.TestUnexpectedResult;
    const mcp = "{\"type\":\"mcp\",\"server_url\":\"https://s\"}";
    const function = "{\"type\":\"function\",\"name\":\"a\"}";
    for ([_]struct { tools: []const u8, runs: []const u8 }{
        .{ .tools = "[{\"type\":\"namespace\",\"name\":\"n\",\"tools\":[" ++ function ++ ",{\"type\":\"custom\",\"name\":\"b\"}]}]", .runs = "pp" },
        .{ .tools = "[{\"tools\":[" ++ function ++ "],\"type\":\"namespace\"}," ++ mcp ++ "," ++ function ++ "]", .runs = "pop" },
        .{ .tools = "[{\"type\":\"namespace\",\"tools\":[]}]", .runs = "" },
        // A namespace holds functions and custom tools alone: nothing else in one is known.
        .{ .tools = "[{\"type\":\"namespace\",\"tools\":[" ++ mcp ++ ",{\"name\":\"a\"},\"mcp\",null,7]}]", .runs = "?????" },
        .{ .tools = "[{\"type\":\"namespace\",\"tools\":[{\"type\":\"namespace\",\"tools\":[" ++ mcp ++ "]}]}]", .runs = "?" },
        .{ .tools = "[{\"type\":\"namespace\",\"tools\":" ++ function ++ "}]", .runs = "?" },
        .{ .tools = "[{\"type\":\"namespace\",\"tools\":\"mcp\"}]", .runs = "?" },
        // Its type said twice, or another tool that lists some.
        .{ .tools = "[{\"type\":\"namespace\",\"type\":\"mcp\",\"tools\":[]}]", .runs = "?" },
        .{ .tools = "[{\"type\":\"shell\",\"environment\":{\"type\":\"container_auto\"},\"tools\":[" ++ function ++ "]}]", .runs = "po" },
    }, 0..) |c, i| {
        for ([_][]const u8{ "{\"model\":\"m\",\"input\":\"hi\",\"tools\":", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"tools\":" }, [_][]const u8{ "}", "}]}" }) |head, tail| {
            errdefer std.debug.print("case {d}: {s}\n", .{ i, head });
            const request = try std.mem.concat(gpa, u8, &.{ head, c.tools, tail });
            defer gpa.free(request);
            var out: [16]u8 = undefined;
            try testing.expectEqualStrings(c.runs, try runnersIn(p, request, &out));
        }
    }
}

/// A WebSocket of a computer as the boundary reads it (`relayUpgraded`): one reader of each
/// direction for the whole socket, each message a document. Every fact is under request 1, as in a
/// record written before each call of a socket had a number of its own (`RecordSink.turns`).
const Socket = struct {
    lines: *Lines,
    up: *rmap.Body(Lines),
    down: *rmap.Body(Lines),

    fn open(lines: *Lines, p: *const rmap.Program) !Socket {
        const up = try gpa.create(rmap.Body(Lines));
        errdefer gpa.destroy(up);
        try up.init(p, .request, .messages, lines);
        const down = try gpa.create(rmap.Body(Lines));
        errdefer gpa.destroy(down);
        try down.init(p, .reply, .messages, lines);
        return .{ .lines = lines, .up = up, .down = down };
    }

    fn ask(s: *const Socket, model: []const u8) !void {
        var buf: [512]u8 = undefined;
        s.lines.side = .request;
        s.up.plain(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.create\",\"model\":\"{s}\",\"tools\":[{{\"type\":\"function\",\"name\":\"exec\"}}],\"input\":\"go on\"}}", .{model}));
        s.up.endDocument();
        try testing.expect(!s.lines.failed);
    }

    fn event(s: *const Socket, text: []const u8) !void {
        s.lines.side = .reply;
        s.down.plain(text);
        s.down.endDocument();
        try testing.expect(!s.lines.failed);
    }

    fn began(s: *const Socket, n: usize, model: []const u8) !void {
        var buf: [512]u8 = undefined;
        try s.event(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"resp_{d}\",\"object\":\"response\",\"status\":\"in_progress\",\"model\":\"{s}\",\"output\":[],\"usage\":null}}}}", .{ n, model }));
    }

    fn ended(s: *const Socket, n: usize, model: []const u8, how: []const u8, input: i64, output: i64) !void {
        var buf: [512]u8 = undefined;
        try s.event(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.{s}\",\"response\":{{\"id\":\"resp_{d}\",\"object\":\"response\",\"status\":\"{s}\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"total_tokens\":{d}}}}}}}", .{ how, n, how, model, input, output, input + output }));
    }

    fn close(s: *const Socket) void {
        s.up.finish();
        s.down.finish();
        gpa.destroy(s.up);
        gpa.destroy(s.down);
    }
};

/// What the panel of `spec_text` shows of `lines`.
fn shownBy(spec_text: []const u8, lines: []const u8) ![]u8 {
    const panel = try gpa.create(panels.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, panels.spec.scratch_min);
    defer gpa.free(scratch);
    try panels.parse(spec_text, scratch, panel);
    const ev = try gpa.create(panels.Evaluator);
    defer gpa.destroy(ev);
    ev.init(panel);
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |l| ev.line(l);
    ev.finish();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try ev.write(&out.writer);
    return out.toOwnedSlice();
}

test "the calls of one WebSocket are counted one by one, each with its model, its status and its own tokens" {
    const maps = try Maps.load();
    defer gpa.destroy(maps);
    var lines: Lines = .{ .id = 7 };
    defer lines.out.deinit(gpa);
    try lines.request("openai-responses", "api.openai.com");
    {
        const s = try Socket.open(&lines, maps.of("openai-responses") orelse return error.TestUnexpectedResult);
        defer s.close();
        try s.ask("gpt-6");
        try s.began(1, "gpt-6-2026-10-01");
        try s.ended(1, "gpt-6-2026-10-01", "completed", 1000, 10);
        // Another model answers, and is stopped short.
        try s.ask("gpt-6-mini");
        try s.began(2, "gpt-6-mini-2026-10-01");
        try s.ended(2, "gpt-6-mini-2026-10-01", "incomplete", 2000, 20);
        // Input added while the reply is under way belongs to its call.
        try s.ask("gpt-6");
        try s.began(3, "gpt-6-2026-10-01");
        lines.side = .request;
        s.up.plain("{\"type\":\"response.steer\",\"input\":\"stop there\"}");
        s.up.endDocument();
        try s.ended(3, "gpt-6-2026-10-01", "completed", 3000, 30);
        // The same model and the same status again: the map says neither twice.
        try s.ask("gpt-6");
        try s.began(4, "gpt-6-2026-10-01");
        try s.ended(4, "gpt-6-2026-10-01", "completed", 50, 5);
        // A call refused with an error, and one after it.
        try s.ask("gpt-6");
        try s.event("{\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}");
        try s.ask("gpt-6");
        try s.began(6, "gpt-6-2026-10-01");
        try s.ended(6, "gpt-6-2026-10-01", "completed", 7, 1);
    }
    // Among more calls than are kept open, a socket's next call is not told as one split.
    for (0..80) |i| {
        lines.id = 100 + i;
        try lines.request("anthropic-messages", "api.anthropic.com");
        try lines.write("tokens.output=1");
    }
    lines.id = 7;
    lines.side = .request;
    try lines.write("model_asked=gpt-6");
    lines.side = .reply;
    for ([_][]const u8{ "model_answered=gpt-6-2026-10-01", "stop=completed", "tokens.input=100" }) |fact| try lines.write(fact);
    const got = try shownBy(registry.shippedFile("openai", "responses-traffic.json").?, lines.out.items);
    defer gpa.free(got);
    errdefer std.debug.print("{s}\n", .{got});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, got, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqual(@as(i64, 7), itemOf(v, "totals", "calls").?.integer);
    try testing.expectEqual(@as(i64, 6157), itemOf(v, "totals", "input").?.integer);
    try testing.expectEqual(@as(i64, 66), itemOf(v, "totals", "output").?.integer);
    try testing.expectEqual(@as(i64, 0), v.object.get("calls_split").?.integer);
    for (v.object.get("widgets").?.array.items) |w| {
        const id = w.object.get("id").?.string;
        const rows = (w.object.get("rows") orelse continue).array.items;
        if (std.mem.eql(u8, id, "models")) {
            // Calls of each model; the refused one was answered by none.
            const want = [_]struct { ?[]const u8, i64 }{ .{ "gpt-6-2026-10-01", 5 }, .{ "gpt-6-mini-2026-10-01", 1 }, .{ null, 1 } };
            try testing.expectEqual(want.len, rows.len);
            for (want) |x| {
                for (rows) |r| {
                    const same = switch (r.array.items[0]) {
                        .string => |m| if (x[0]) |name| std.mem.eql(u8, m, name) else false,
                        .null => x[0] == null,
                        else => false,
                    };
                    if (same) break try testing.expectEqual(x[1], r.array.items[1].integer);
                } else return error.ModelNotShown;
            }
        } else if (std.mem.eql(u8, id, "recent")) {
            const statuses = [_]?[]const u8{ "completed", "incomplete", "completed", "completed", null, "completed", "completed" };
            try testing.expectEqual(statuses.len, rows.len);
            for (statuses, rows) |status, r| switch (r.array.items[3]) {
                .string => |t| try testing.expectEqualStrings(status orelse "", t),
                else => try testing.expectEqual(@as(?[]const u8, null), status),
            };
        }
    }
}

test "two texts that begin with the same 64 bytes are two rows, and a cut text says so" {
    const dir = "/work/node_modules/@babel/plugin-transform-modules-commonjs/node_modules/";
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for ([_][]const u8{ "a/index.js", "b/package.json", "a/index.js" }) |name| {
        try lines.print(gpa, "{{\"kind\":\"file_change\",\"path\":\"{s}{s}\"}}\n", .{ dir, name });
    }
    try lines.appendSlice(gpa, "{\"kind\":\"file_change\",\"path\":\"/work/short.js\"}\n");
    const got = try shownBy(
        \\{"id":"f","title":"Files","where":"traffic","rows":"lines","from":{"kind":"file_change"},"widgets":[{"kind":"table","group_by":"path","order_by":{"column":"n","dir":"desc"},"columns":[
        \\ {"id":"p","label":"Path","value":{"op":"key"}},{"id":"n","label":"Changes","value":{"op":"count"}}]}]}
    , lines.items);
    defer gpa.free(got);
    errdefer std.debug.print("{s}\n", .{got});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, got, .{});
    defer parsed.deinit();
    const w = parsed.value.object.get("widgets").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 3), w.get("groups").?.integer);
    const rows = w.get("rows").?.array.items;
    for ([_]i64{ 2, 1, 1 }, rows) |n, r| try testing.expectEqual(n, r.array.items[1].integer);
    var cut: usize = 0;
    for (rows) |r| {
        const path = r.array.items[0].string;
        if (std.mem.eql(u8, path, "/work/short.js")) continue;
        try testing.expectEqualStrings(dir[0..64] ++ "\u{2026}", path);
        cut += 1;
    }
    try testing.expectEqual(@as(usize, 2), cut);
}
