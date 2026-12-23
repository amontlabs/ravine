//! Panels over lines written as the record writes them (`recorder/recorder.zig`, with the fields
//! `helper/runner/managed_record.zig` gives the boundary's lines): Anthropic's panel of the
//! research (`research/2026-12-08-declarative-reading-maps/carbon.md`), every operation and its
//! edge cases, every spec refused, lines that are not the record's, and fuzz targets.

const std = @import("std");
const spec = @import("spec.zig");
const eval = @import("eval.zig");

const testing = std.testing;
const gpa = testing.allocator;

/// Lines of a record, written as the recorder writes them.
const Record = struct {
    text: std.ArrayList(u8) = .empty,
    seq: u64 = 0,

    fn deinit(r: *Record) void {
        r.text.deinit(gpa);
    }

    fn head(r: *Record, computer: []const u8, kind: []const u8) !void {
        r.seq += 1;
        try r.text.print(gpa, "{{\"v\":1,\"seq\":{d},\"prev\":\"{s}\",\"time\":\"2026-12-08T10:00:{d:0>2}.000000000Z\",\"computer\":\"{s}\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"{s}\"", .{ r.seq, "0000000000000000000000000000000000000000000000000000000000000000", r.seq % 60, computer, kind });
    }

    /// A fact the boundary read of a call, as `facts.asText` writes it.
    fn fact(r: *Record, computer: []const u8, id: u64, request: u64, side: []const u8, text: []const u8) !void {
        const tool = std.mem.startsWith(u8, text, "tool_call") or std.mem.startsWith(u8, text, "tool_use");
        try r.head(computer, if (tool) "tool_call" else "model_call");
        try r.text.print(gpa, ",\"id\":{d},\"request\":{d},\"side\":\"{s}\",\"fact\":\"{s}\"}}\n", .{ id, request, side, text });
    }

    /// The line of a connection the boundary passed unread, written when it ends; a call's
    /// lines before it take its host.
    fn host(r: *Record, computer: []const u8, id: u64, name: []const u8) !void {
        try r.head(computer, "host_reached");
        try r.text.print(gpa, ",\"id\":{d},\"host\":\"{s}\",\"address\":\"160.79.104.10:443\",\"way\":\"passed\",\"ech\":false,\"bytes_out\":2048,\"bytes_in\":9000}}\n", .{ id, name });
    }

    /// The boundary's line of a request, written when its head is read: `format` names the
    /// reading map the request's path took, empty for a request no map reads.
    fn requestLine(r: *Record, computer: []const u8, id: u64, request_n: u64, path: []const u8, format: []const u8, host_name: []const u8) !void {
        try r.head(computer, "request");
        try r.text.print(gpa, ",\"method\":\"POST\",\"path\":\"{s}\",\"path_bytes\":{d},\"swaps\":1,\"format\":\"{s}\",\"id\":{d},\"request\":{d},\"host\":\"{s}\"}}\n", .{ path, path.len, format, id, request_n, host_name });
    }

    /// A connection's line as the record maps the boundary's (`managed_record.boundaryLine`):
    /// `ended` when both encrypted sides are ended at the boundary, `refused` with no host for a
    /// datagram the boundary refuses, and `closed` when a connection read ends.
    fn conn(r: *Record, computer: []const u8, id: u64, name: []const u8, way: []const u8) !void {
        try r.head(computer, "host_reached");
        if (std.mem.eql(u8, way, "closed")) {
            try r.text.print(gpa, ",\"id\":{d},\"host\":\"{s}\",\"requests\":1,\"bytes_out\":2048,\"bytes_in\":9000,\"way\":\"closed\"}}\n", .{ id, name });
        } else if (std.mem.eql(u8, way, "refused")) {
            try r.text.print(gpa, ",\"id\":{d},\"host\":\"{s}\",\"address\":\"10.0.0.9:53\",\"way\":\"refused\",\"why\":\"udp-refused\",\"ech\":false,\"denied\":true}}\n", .{ id, name });
        } else {
            try r.text.print(gpa, ",\"id\":{d},\"host\":\"{s}\",\"address\":\"160.79.104.10:443\",\"way\":\"{s}\",\"ech\":false}}\n", .{ id, name, way });
        }
    }

    fn line(r: *Record, text: []const u8) !void {
        try r.text.appendSlice(gpa, text);
        try r.text.append(gpa, '\n');
    }
};

/// Three calls to Anthropic over two connections, one to OpenAI, and other lines of the record.
fn traffic(r: *Record) !void {
    // Connection 1, request 1: a streamed reply whose output count comes twice, and a web search
    // the provider ran.
    try r.fact("c1", 1, 1, "request", "model_asked=claude-fable-5-2");
    try r.fact("c1", 1, 1, "request", "stream=true");
    try r.fact("c1", 1, 1, "request", "tool_declared index=0 runs=provider kind=web_search_20250305 name=web_search");
    try r.fact("c1", 1, 1, "reply", "model_answered=claude-fable-5-2-20261101");
    try r.fact("c1", 1, 1, "reply", "tokens.input=1200");
    try r.fact("c1", 1, 1, "reply", "tokens.cache_read=800");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1");
    try r.fact("c1", 1, 1, "reply", "tool_call index=1 runs=provider kind=server_tool_use id=srvtoolu_01 name=web_search");
    // Connection 2 begins while connection 1 is still under way.
    try r.fact("c1", 2, 1, "reply", "model_answered=claude-sonnet-5-5");
    try r.fact("c1", 1, 1, "reply", "tokens.output=340");
    try r.fact("c1", 1, 1, "reply", "stop=end_turn");
    try r.fact("c1", 2, 1, "reply", "tokens.input=100");
    try r.fact("c1", 2, 1, "reply", "tokens.output=20");
    try r.line("{\"v\":1,\"seq\":99,\"kind\":\"file_change\",\"path\":\"/work/a.txt\"}");
    // Connection 1, request 2: a program's tool, and no cache read.
    try r.fact("c1", 1, 2, "reply", "model_answered=claude-fable-5-2-20261101");
    try r.fact("c1", 1, 2, "reply", "tokens.input=500");
    try r.fact("c1", 1, 2, "reply", "tokens.output=50");
    try r.fact("c1", 1, 2, "reply", "tool_call index=0 runs=program kind=tool_use id=toolu_01 name=read file");
    // Connection 3: OpenAI.
    try r.fact("c1", 3, 1, "reply", "model_answered=gpt-6");
    try r.fact("c1", 3, 1, "reply", "tokens.output=999");
    try r.host("c1", 1, "api.anthropic.com");
    try r.host("c1", 2, "api.anthropic.com");
    try r.host("c1", 3, "api.openai.com");
}

/// The Anthropic panel of `carbon.md`, with its `from` as given.
const carbon_panel =
    \\{
    \\  "id": "anthropic-traffic",
    \\  "title": "Anthropic Calls",
    \\  "where": "traffic",
    \\  "from": { "format": "anthropic-messages" },
    \\  "widgets": [
    \\    {
    \\      "kind": "summary",
    \\      "items": [
    \\        { "label": "Calls", "value": { "op": "count" } },
    \\        { "label": "Input", "value": { "op": "sum", "field": "tokens.input" } },
    \\        { "label": "Cache Read", "value": { "op": "sum", "field": "tokens.cache_read" } },
    \\        { "label": "Output", "value": { "op": "sum", "field": "tokens.output" } }
    \\      ]
    \\    },
    \\    {
    \\      "kind": "table",
    \\      "group_by": "model_answered",
    \\      "order_by": { "column": "output_tokens", "dir": "desc" },
    \\      "columns": [
    \\        { "id": "model", "label": "Model", "value": { "op": "key" } },
    \\        { "id": "calls", "label": "Calls", "value": { "op": "count" } },
    \\        { "id": "cached", "label": "Cached", "value": { "op": "sum", "field": "tokens.cache_read" } },
    \\        { "id": "output_tokens", "label": "Output", "value": { "op": "sum", "field": "tokens.output" } },
    \\        { "id": "provider_tools", "label": "Provider Tools", "value": { "op": "count_where", "field": "tool_call.runs", "eq": "provider" } }
    \\      ]
    \\    }
    \\  ]
    \\}
;

/// The panel's spec checked, and the record folded into it: its output.
fn show(spec_text: []const u8, lines: []const u8) ![]u8 {
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    try spec.parse(spec_text, scratch, panel);
    const ev = try gpa.create(eval.Evaluator);
    defer gpa.destroy(ev);
    ev.init(panel);
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |l| ev.line(l);
    ev.finish();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try ev.write(&out.writer);
    try testing.expect(try std.json.validate(gpa, out.written()));
    return gpa.dupe(u8, out.written());
}

fn expectShows(spec_text: []const u8, lines: []const u8, want: []const u8) !void {
    const got = try show(spec_text, lines);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

/// `carbon_panel` with its `from` replaced.
fn carbonFrom(buf: []u8, from: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, carbon_panel, "{ \"format\": \"anthropic-messages\" }") orelse return error.TestUnexpectedResult;
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ carbon_panel[0..at], from, carbon_panel[at + "{ \"format\": \"anthropic-messages\" }".len ..] });
}

test "the Anthropic panel of the research, over the record's lines, by host" {
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    var buf: [4096]u8 = undefined;
    try expectShows(try carbonFrom(&buf, "{ \"host\": \"api.anthropic.com\" }"), r.text.items,
        \\{"id":"anthropic-traffic","title":"Anthropic Calls","where":"traffic","rows":"calls","read":23,"skipped":0,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Calls","value":3},{"label":"Input","value":1800},{"label":"Cache Read","value":800},{"label":"Output","value":410}]},{"kind":"table","columns":[{"id":"model","label":"Model"},{"id":"calls","label":"Calls"},{"id":"cached","label":"Cached"},{"id":"output_tokens","label":"Output"},{"id":"provider_tools","label":"Provider Tools"}],"rows":[["claude-fable-5-2-20261101",2,800,390,1],["claude-sonnet-5-5",1,0,20,0]],"groups":2,"truncated":false}]}
    );
}

test "the Anthropic panel as the research writes it reads no row without the boundary's request lines" {
    // Only the boundary's `request` line names a call's format: with none, every call fails it.
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    const got = try show(carbon_panel, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":0,") != null);
    try testing.expect(std.mem.indexOf(u8, got, "{\"label\":\"Calls\",\"value\":0}") != null);
}

test "the same lines give the same output, byte for byte" {
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    var buf: [4096]u8 = undefined;
    const text = try carbonFrom(&buf, "{ \"host\": \"api.anthropic.com\" }");
    const a = try show(text, r.text.items);
    defer gpa.free(a);
    const b = try show(text, r.text.items);
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
}

test "a ratio over nothing is null, and count_where counts the rows that hold a value" {
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    try expectShows(
        \\{"id":"p","title":"T","where":"overview","widgets":[{"kind":"summary","items":[
        \\ {"label":"Cache share","value":{"op":"ratio","num":"tokens.cache_read","den":"tokens.input"}},
        \\ {"label":"Over nothing","value":{"op":"ratio","num":"tokens.input","den":"tokens.cache_write"}},
        \\ {"label":"Streamed","value":{"op":"count_where","field":"stream","eq":true}},
        \\ {"label":"Program tools","value":{"op":"count_where","field":"tool_call.runs","eq":"program"}},
        \\ {"label":"Last stop","value":{"op":"last","field":"stop"}},
        \\ {"label":"Last tool name","value":{"op":"last","field":"tool_call.name"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"overview","rows":"calls","read":23,"skipped":0,"counted":4,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Cache share","value":0.4444444444444444},{"label":"Over nothing","value":null},{"label":"Streamed","value":1},{"label":"Program tools","value":1},{"label":"Last stop","value":"end_turn"},{"label":"Last tool name","value":"read file"}]}]}
    );
}

const priced =
    \\{"id":"cost","title":"Cost","where":"traffic","from":{"host":"api.anthropic.com"},
    \\ "lookups":{"price":{"claude-fable-5-2-20261101":{"input":5,"output":25,"tier":"top"},
    \\                     "claude-haiku-5-5":{"input":1,"output":5,"tier":"small"}}},
    \\ "widgets":[
    \\  {"kind":"summary","items":[
    \\    {"label":"Output cost","value":{"op":"sum","field":"tokens.output","mul_lookup":{"table":"price","key":"model_answered","column":"output"}}}]},
    \\  {"kind":"table","group_by":"model_answered","columns":[
    \\    {"id":"model","label":"Model","value":{"op":"key"}},
    \\    {"id":"tier","label":"Tier","value":{"op":"lookup","table":"price","key":"model_answered","column":"tier"}},
    \\    {"id":"cost","label":"Cost","value":{"op":"sum","field":"tokens.output","mul_lookup":{"table":"price","key":"model_answered","column":"output"}}}]}]}
;

test "a lookup finds a model's price, and a model it does not know is left out and counted" {
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    // Fable: 340 + 50 output tokens at 25 each; Sonnet is not in the table.
    try expectShows(priced, r.text.items,
        \\{"id":"cost","title":"Cost","where":"traffic","rows":"calls","read":23,"skipped":0,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Output cost","value":9750,"unpriced":1}]},{"kind":"table","columns":[{"id":"model","label":"Model"},{"id":"tier","label":"Tier"},{"id":"cost","label":"Cost"}],"rows":[["claude-fable-5-2-20261101","top",9750],["claude-sonnet-5-5",null,null]],"groups":2,"truncated":false}]}
    );
}

test "a table sorts by its column either way, ties by the group's key, and nothing last" {
    var r: Record = .{};
    defer r.deinit();
    for ([_][]const u8{ "b", "a", "c", "d" }, 0..) |m, i| {
        var buf: [64]u8 = undefined;
        try r.fact("c1", i + 1, 1, "reply", try std.fmt.bufPrint(&buf, "model_answered={s}", .{m}));
        // a, b and c tie on 10; d has no count at all.
        if (!std.mem.eql(u8, m, "d")) try r.fact("c1", i + 1, 1, "reply", "tokens.output=10");
    }
    try r.fact("c1", 9, 1, "reply", "model_answered=e");
    try r.fact("c1", 9, 1, "reply", "tokens.output=30");
    const table =
        \\{"id":"t","title":"T","where":"traffic","widgets":[{"kind":"table","group_by":"model_answered","order_by":{"column":"out","dir":"DIR"},"columns":[
        \\ {"id":"m","label":"M","value":{"op":"key"}},{"id":"out","label":"Out","value":{"op":"last","field":"tokens.output"}}]}]}
    ;
    var desc_text: [1024]u8 = undefined;
    const n_desc = std.mem.replacementSize(u8, table, "DIR", "desc");
    _ = std.mem.replace(u8, table, "DIR", "desc", desc_text[0..n_desc]);
    var asc_text: [1024]u8 = undefined;
    const n_asc = std.mem.replacementSize(u8, table, "DIR", "asc");
    _ = std.mem.replace(u8, table, "DIR", "asc", asc_text[0..n_asc]);
    const head = "{\"id\":\"t\",\"title\":\"T\",\"where\":\"traffic\",\"rows\":\"calls\",\"read\":9,\"skipped\":0,\"counted\":5,\"calls_split\":0,\"widgets\":[{\"kind\":\"table\",\"columns\":[{\"id\":\"m\",\"label\":\"M\"},{\"id\":\"out\",\"label\":\"Out\"}],\"rows\":";
    const tail = ",\"groups\":5,\"truncated\":false}]}";
    try expectShows(desc_text[0..n_desc], r.text.items, head ++ "[[\"e\",30],[\"a\",10],[\"b\",10],[\"c\",10],[\"d\",null]]" ++ tail);
    try expectShows(asc_text[0..n_asc], r.text.items, head ++ "[[\"a\",10],[\"b\",10],[\"c\",10],[\"e\",30],[\"d\",null]]" ++ tail);
}

test "a table full past its groups says it is truncated, and shows its limit" {
    var r: Record = .{};
    defer r.deinit();
    for (0..spec.groups_max + 40) |i| {
        var buf: [64]u8 = undefined;
        try r.line(try std.fmt.bufPrint(&buf, "{{\"kind\":\"x\",\"key\":\"k{d:0>4}\"}}", .{i}));
    }
    const got = try show(
        \\{"id":"t","title":"T","where":"overview","rows":"lines","widgets":[{"kind":"table","group_by":"key","limit":3,"columns":[
        \\ {"id":"k","label":"K","value":{"op":"key"}},{"id":"n","label":"N","value":{"op":"count"}}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.endsWith(u8, got, "\"rows\":[[\"k0000\",1],[\"k0001\",1],[\"k0002\",1]],\"groups\":256,\"truncated\":true}]}"));
}

test "a list keeps the last rows, oldest first, and says how many it saw" {
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    try expectShows(
        \\{"id":"l","title":"L","where":"computer","rows":"lines","from":{"kind":"tool_call"},"widgets":[{"kind":"list","limit":1,"fields":[
        \\ {"label":"Runs","field":"tool_call.runs"},{"label":"Name","field":"tool_call.name"},{"label":"Computer","field":"computer"}]}]}
    , r.text.items,
        \\{"id":"l","title":"L","where":"computer","rows":"lines","read":23,"skipped":0,"counted":2,"calls_split":0,"widgets":[{"kind":"list","columns":[{"label":"Runs"},{"label":"Name"},{"label":"Computer"}],"rows":[["program","read file","c1"]],"seen":2,"truncated":true}]}
    );
}

test "lines that are not the record's are skipped and counted, and never stop the panel" {
    var r: Record = .{};
    defer r.deinit();
    try r.line("not json");
    try r.line("[1,2]");
    try r.line("{\"kind\":\"model_call\",\"kind\":\"tool_call\",\"id\":1,\"request\":1}");
    try r.line("{\"kind\":\"model_call\",\"id\":1,\"request\":1,\"fact\":\"tokens.output=");
    try r.line("{\"kind\":\"model_call\",\"id\":\"1\",\"request\":1,\"fact\":\"tokens.output=5\"}");
    try r.line("{\"kind\":\"model_call\",\"id\":1,\"fact\":\"tokens.output=5\"}");
    try r.line("");
    const long = try gpa.alloc(u8, eval.line_max + 1);
    defer gpa.free(long);
    @memset(long, ' ');
    long[0] = '{';
    long[long.len - 1] = '}';
    try r.line(long);
    try r.fact("c1", 1, 1, "reply", "tokens.output=7");
    try expectShows(
        \\{"id":"p","title":"T","where":"overview","widgets":[{"kind":"summary","items":[{"label":"Out","value":{"op":"sum","field":"tokens.output"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"overview","rows":"calls","read":8,"skipped":5,"counted":1,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Out","value":7}]}]}
    );
}

test "the Anthropic panel as the research writes it keeps the calls its reading map read" {
    var r: Record = .{};
    defer r.deinit();
    // The boundary's request lines come before the facts of their calls; one request on the
    // Anthropic host takes no reading map, and is no model call.
    try r.requestLine("c1", 1, 1, "/v1/messages", "anthropic-messages", "api.anthropic.com");
    try r.requestLine("c1", 2, 1, "/v1/messages?beta=true", "anthropic-messages", "api.anthropic.com");
    try r.requestLine("c1", 1, 2, "/v1/messages", "anthropic-messages", "api.anthropic.com");
    try r.requestLine("c1", 3, 1, "/v1/responses", "openai-responses", "api.openai.com");
    try r.requestLine("c1", 4, 1, "/v1/models", "", "api.anthropic.com");
    try traffic(&r);
    const got = try show(carbon_panel, r.text.items);
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\{"id":"anthropic-traffic","title":"Anthropic Calls","where":"traffic","rows":"calls","read":28,"skipped":0,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Calls","value":3},{"label":"Input","value":1800},{"label":"Cache Read","value":800},{"label":"Output","value":410}]},{"kind":"table","columns":[{"id":"model","label":"Model"},{"id":"calls","label":"Calls"},{"id":"cached","label":"Cached"},{"id":"output_tokens","label":"Output"},{"id":"provider_tools","label":"Provider Tools"}],"rows":[["claude-fable-5-2-20261101",2,800,390,1],["claude-sonnet-5-5",1,0,20,0]],"groups":2,"truncated":false}]}
    , got);
    // The same calls by format, counted in a table of formats.
    try expectShows(
        \\{"id":"f","title":"F","where":"overview","widgets":[{"kind":"table","group_by":"format","columns":[{"id":"f","label":"Format","value":{"op":"key"}},{"id":"n","label":"Calls","value":{"op":"count"}},{"id":"a","label":"Anthropic","value":{"op":"count_where","field":"format","eq":"anthropic-messages"}}]}]}
    , r.text.items,
        \\{"id":"f","title":"F","where":"overview","rows":"calls","read":28,"skipped":0,"counted":4,"calls_split":0,"widgets":[{"kind":"table","columns":[{"id":"f","label":"Format"},{"id":"n","label":"Calls"},{"id":"a","label":"Anthropic"}],"rows":[["anthropic-messages",3,3],["openai-responses",1,0]],"groups":2,"truncated":false}]}
    );
}

const by_host =
    \\{"id":"p","title":"T","where":"traffic","from":{"host":"api.anthropic.com"},"widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}}]}]}
;

test "refused connections never push out a connection still open before its first call" {
    var r: Record = .{};
    defer r.deinit();
    // A connection read to its end opens first, as the boundary writes it.
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    // A computer that floods the boundary with refused UDP and ICMP before the call's request.
    for (0..eval.conns_max) |i| try r.conn("c1", i + 2, "", "refused");
    try r.fact("c1", 1, 1, "request", "model_asked=claude-fable-5-2");
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    // The panel is shown while the connection is still open: no `closed` line names its host
    // again.
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "connections already closed are forgotten before one still open" {
    var r: Record = .{};
    defer r.deinit();
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    for (0..eval.conns_max) |i| {
        try r.conn("c1", i + 2, "api.openai.com", "ended");
        try r.conn("c1", i + 2, "api.openai.com", "closed");
    }
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "a connection id used again is open again, and outlives refused datagrams and closed connections" {
    var r: Record = .{};
    defer r.deinit();
    // The helper starts again and numbers its connections from 1 again.
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    try r.conn("c1", 1, "api.anthropic.com", "closed");
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    for (0..eval.conns_max) |i| try r.conn("c1", i + 2, "", "refused");
    for (0..eval.conns_max) |i| {
        try r.conn("c1", i + 1000, "api.openai.com", "ended");
        try r.conn("c1", i + 1000, "api.openai.com", "closed");
    }
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "a refused datagram never pushes out one of as many open connections as are kept" {
    var r: Record = .{};
    defer r.deinit();
    for (0..eval.conns_max) |i| try r.conn("c1", i + 1, if (i == 0) "api.anthropic.com" else "api.openai.com", "ended");
    try r.conn("c1", eval.conns_max + 1, "", "refused");
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "a connection that carries calls outlives connections opened after it and left idle" {
    var r: Record = .{};
    defer r.deinit();
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    for (1..eval.conns_max) |i| try r.conn("c1", i + 1, "api.openai.com", "ended");
    // The first connection is kept alive and carries a call; then one more connection opens.
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    try r.conn("c1", eval.conns_max + 1, "api.openai.com", "ended");
    try r.fact("c1", 1, 2, "reply", "tokens.output=6");
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":2,") != null);
}

test "a connection that ends unknown gives its calls their host and pushes out no open one" {
    var r: Record = .{};
    defer r.deinit();
    for (0..eval.conns_max) |i| try r.conn("c1", i + 1, if (i == 0) "api.anthropic.com" else "api.openai.com", "ended");
    // A call on a connection whose opening line was dropped, then its closing line.
    try r.fact("c1", 900, 1, "reply", "tokens.output=5");
    try r.conn("c1", 900, "api.anthropic.com", "closed");
    try r.fact("c1", 1, 1, "reply", "tokens.output=6");
    const got = try show(by_host, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":2,") != null);
}

test "count_where counts a call any of whose tool lines holds the value, once" {
    var r: Record = .{};
    defer r.deinit();
    // One call declares three tools, two the provider runs, and calls two of them.
    try r.fact("c1", 1, 1, "request", "tool_declared index=0 runs=provider kind=web_search_20250305 name=web_search");
    try r.fact("c1", 1, 1, "request", "tool_declared index=1 runs=provider kind=web_fetch_20250910 name=web_fetch");
    try r.fact("c1", 1, 1, "request", "tool_declared index=2 runs=program kind=custom name=read_file");
    try r.fact("c1", 1, 1, "reply", "model_answered=claude-fable-5-2");
    try r.fact("c1", 1, 1, "reply", "tool_call index=0 runs=provider kind=server_tool_use id=srvtoolu_01 name=web_search");
    try r.fact("c1", 1, 1, "reply", "tool_call index=1 runs=provider kind=server_tool_use id=srvtoolu_02 name=web_fetch");
    // Another call holds none.
    try r.fact("c1", 2, 1, "reply", "model_answered=claude-fable-5-2");
    try r.host("c1", 1, "api.anthropic.com");
    try r.host("c1", 2, "api.anthropic.com");
    try expectShows(
        \\{"id":"p","title":"T","where":"traffic","widgets":[{"kind":"summary","items":[
        \\ {"label":"Provider tools declared","value":{"op":"count_where","field":"tool_declared.runs","eq":"provider"}},
        \\ {"label":"Provider calls","value":{"op":"count_where","field":"tool_call.runs","eq":"provider"}},
        \\ {"label":"Anthropic calls","value":{"op":"count_where","field":"host","eq":"api.anthropic.com"}},
        \\ {"label":"Model calls","value":{"op":"count_where","field":"kind","eq":"model_call"}}]},
        \\ {"kind":"table","group_by":"model_answered","columns":[{"id":"m","label":"M","value":{"op":"key"}},
        \\  {"id":"p","label":"P","value":{"op":"count_where","field":"tool_call.name","eq":"web_fetch"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"traffic","rows":"calls","read":9,"skipped":0,"counted":2,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Provider tools declared","value":1},{"label":"Provider calls","value":1},{"label":"Anthropic calls","value":2},{"label":"Model calls","value":2}]},{"kind":"table","columns":[{"id":"m","label":"M"},{"id":"p","label":"P"}],"rows":[["claude-fable-5-2",1]],"groups":1,"truncated":false}]}
    );
}

test "a call that declares one tool twice counts once, and a field written twice counts by its last value" {
    var r: Record = .{};
    defer r.deinit();
    try r.fact("c1", 1, 1, "request", "tool_declared index=0 runs=provider kind=googleSearch name=");
    try r.fact("c1", 1, 1, "request", "tool_declared index=1 runs=provider kind=googleSearch name=");
    try r.fact("c1", 1, 1, "reply", "model_answered=gemini-a");
    try r.fact("c1", 1, 1, "reply", "model_answered=gemini-b");
    try expectShows(
        \\{"id":"p","title":"T","where":"traffic","widgets":[{"kind":"summary","items":[
        \\ {"label":"Search","value":{"op":"count_where","field":"tool_declared.kind","eq":"googleSearch"}},
        \\ {"label":"A","value":{"op":"count_where","field":"model_answered","eq":"gemini-a"}},
        \\ {"label":"B","value":{"op":"count_where","field":"model_answered","eq":"gemini-b"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"traffic","rows":"calls","read":4,"skipped":0,"counted":1,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Search","value":1},{"label":"A","value":0},{"label":"B","value":1}]}]}
    );
}

test "count_where with starts counts the values that begin with it" {
    var r: Record = .{};
    defer r.deinit();
    // A tool of the program named like the provider's, and the provider's under another name.
    try r.fact("c1", 1, 1, "request", "tool_declared index=0 runs=program kind=custom name=web_search");
    try r.fact("c1", 2, 1, "request", "tool_declared index=0 runs=provider kind=web_search_20260209 name=search");
    try r.fact("c1", 3, 1, "request", "model_asked=web_search_x");
    try expectShows(
        \\{"id":"p","title":"T","where":"traffic","widgets":[{"kind":"summary","items":[
        \\ {"label":"Search","value":{"op":"count_where","field":"tool_declared.kind","starts":"web_search_"}},
        \\ {"label":"Named","value":{"op":"count_where","field":"tool_declared.name","eq":"web_search"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"traffic","rows":"calls","read":3,"skipped":0,"counted":3,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Search","value":1},{"label":"Named","value":1}]}]}
    );
}

test "more calls open at once than are kept: the oldest is folded, and its late lines counted" {
    var r: Record = .{};
    defer r.deinit();
    for (0..eval.calls_open_max + 1) |i| try r.fact("c1", i + 1, 1, "reply", "tokens.output=1");
    // The first call's line comes after it was folded to make room.
    try r.fact("c1", 1, 1, "reply", "tokens.input=5");
    const got = try show(
        \\{"id":"p","title":"T","where":"overview","widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}},{"label":"Out","value":{"op":"sum","field":"tokens.output"}}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":66,\"calls_split\":1,") != null);
    try testing.expect(std.mem.indexOf(u8, got, "{\"label\":\"Out\",\"value\":65}") != null);
}

const anthropic_format =
    \\{"id":"p","title":"T","where":"traffic","from":{"format":"anthropic-messages"},"widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}},{"label":"In","value":{"op":"sum","field":"tokens.input"}}]}]}
;

test "a call split past the calls kept open keeps the format its request line named" {
    var r: Record = .{};
    defer r.deinit();
    try r.requestLine("c1", 1, 1, "/v1/messages", "anthropic-messages", "api.anthropic.com");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1");
    for (0..eval.calls_open_max) |i| try r.fact("c1", i + 2, 1, "reply", "tokens.output=1");
    // The first call's line comes after it was folded to make room.
    try r.fact("c1", 1, 1, "reply", "tokens.input=5");
    const got = try show(anthropic_format, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":2,\"calls_split\":1,") != null);
    try testing.expect(std.mem.indexOf(u8, got, "{\"label\":\"In\",\"value\":5}") != null);
}

test "each turn of a WebSocket is a call with the format of the request that opened it" {
    var r: Record = .{};
    defer r.deinit();
    try r.requestLine("c1", 1, 1, "/v1/chat/completions", "openai-chat", "api.openai.com");
    try r.fact("c1", 1, 1, "reply", "tokens.input=1");
    // The second request of the connection opens a WebSocket: the turns after it have no request line.
    try r.requestLine("c1", 1, 2, "/v1/responses", "openai-responses", "api.openai.com");
    for ([_][]const u8{ "tokens.input=12000", "tokens.input=12500", "tokens.input=13000" }, 2..) |tokens, request| {
        // Enough other requests that the socket's would be forgotten if no turn used it.
        for (0..eval.requests_max - 1) |i| try r.requestLine("c1", request * 1000 + i, 1, "/v1/messages", "anthropic-messages", "api.anthropic.com");
        try r.fact("c1", 1, request, "reply", tokens);
    }
    // A call of another connection takes nothing from it.
    try r.fact("c1", 2, 5, "reply", "tokens.input=7");
    const got = try show(
        \\{"id":"p","title":"T","where":"traffic","from":{"format":"openai-responses"},"widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}},{"label":"In","value":{"op":"sum","field":"tokens.input"}}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "{\"label\":\"Calls\",\"value\":3},{\"label\":\"In\",\"value\":37500}") != null);
}

test "a request line with no fact after it is no call, and a model line may name its own format" {
    var r: Record = .{};
    defer r.deinit();
    // A routed request whose call the map read nothing of, such as a GET with a query.
    try r.requestLine("c1", 1, 1, "/v1/messages?limit=10", "anthropic-messages", "api.anthropic.com");
    try r.line("{\"kind\":\"model_call\",\"computer\":\"c1\",\"id\":2,\"request\":1,\"format\":\"anthropic-messages\",\"fact\":\"tokens.input=7\"}");
    const got = try show(anthropic_format, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
    try testing.expect(std.mem.indexOf(u8, got, "{\"label\":\"In\",\"value\":7}") != null);
}

test "a format is any name a reading map may take" {
    var r: Record = .{};
    defer r.deinit();
    try r.requestLine("c1", 1, 1, "/v2/chat", "Open_AI.chat:v1-2", "api.example.com");
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    const got = try show(
        \\{"id":"p","title":"T","where":"traffic","from":{"format":"Open_AI.chat:v1-2"},"widgets":[{"kind":"summary","items":[{"label":"Calls","value":{"op":"count"}}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "a request whose lines carry no fact is no call: what the boundary did not read, and the reply's headers" {
    var r: Record = .{};
    defer r.deinit();
    // A routed GET with a query: the boundary reads none of it, and notes the reply's request id.
    try r.requestLine("c1", 1, 1, "/v1/chat/completions?limit=10", "openai-chat", "api.openai.com");
    try r.line("{\"kind\":\"model_call\",\"computer\":\"c1\",\"id\":1,\"request\":1,\"side\":\"request\",\"not_read\":true,\"host\":\"api.openai.com\"}");
    try r.line("{\"kind\":\"model_call\",\"computer\":\"c1\",\"id\":1,\"request\":1,\"side\":\"reply\",\"header\":\"x-request-id\",\"value\":\"req_1\",\"host\":\"api.openai.com\"}");
    // A call read whole, whose header line comes after its first fact, and joins it.
    try r.requestLine("c1", 1, 2, "/v1/chat/completions", "openai-chat", "api.openai.com");
    try r.fact("c1", 1, 2, "reply", "tokens.output=5");
    try r.line("{\"kind\":\"model_call\",\"computer\":\"c1\",\"id\":1,\"request\":2,\"side\":\"reply\",\"header\":\"x-request-id\",\"value\":\"req_2\",\"host\":\"api.openai.com\"}");
    const got = try show(
        \\{"id":"p","title":"T","where":"traffic","from":{"format":"openai-chat"},"widgets":[{"kind":"list","limit":5,"fields":[{"label":"Request","field":"value"},{"label":"Out","field":"tokens.output"}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,\"calls_split\":0,") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"rows\":[[\"req_2\",5]]") != null);
}

test "a connection id used again after the helper starts again begins new calls, after the old ones" {
    var r: Record = .{};
    defer r.deinit();
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    // The helper starts again: its connections and their requests are numbered from 1 again.
    try r.conn("c1", 1, "api.openai.com", "ended");
    try r.fact("c1", 1, 1, "reply", "tokens.output=7");
    try expectShows(
        \\{"id":"p","title":"T","where":"traffic","widgets":[{"kind":"table","group_by":"host","columns":[{"id":"h","label":"Host","value":{"op":"key"}},{"id":"o","label":"Out","value":{"op":"sum","field":"tokens.output"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"traffic","rows":"calls","read":4,"skipped":0,"counted":2,"calls_split":0,"widgets":[{"kind":"table","columns":[{"id":"h","label":"Host"},{"id":"o","label":"Out"}],"rows":[["api.anthropic.com",5],["api.openai.com",7]],"groups":2,"truncated":false}]}
    );
}

test "a call opened again keeps its routed request past many others routed after it" {
    var r: Record = .{};
    defer r.deinit();
    try r.requestLine("c1", 1, 1, "/v1/messages", "anthropic-messages", "api.anthropic.com");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1");
    for (0..200) |i| try r.requestLine("c1", 1000 + i, 1, "/v1/chat/completions", "openai-chat", "api.openai.com");
    // Enough other calls to fold the first, whose next line opens it again.
    for (0..eval.calls_open_max) |i| try r.fact("c1", 2 + i, 1, "reply", "tokens.output=1");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1");
    for (0..100) |i| try r.requestLine("c1", 2000 + i, 1, "/v1/chat/completions", "openai-chat", "api.openai.com");
    for (0..eval.calls_open_max) |i| try r.fact("c1", 100 + i, 1, "reply", "tokens.output=1");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1");
    const got = try show(anthropic_format, r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":3,\"calls_split\":2,") != null);
}

test "every spec that breaks a rule or a limit is refused with the rule's name" {
    const w = "\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count\"}}]}]";
    const Case = struct { []const u8, spec.Error };
    const cases = [_]Case{
        .{ "{", error.NotJson },
        .{ "{\"id\":\"a\",\"id\":\"b\"}", error.NotJson },
        .{ "[]", error.WrongType },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"color\":\"red\"," ++ w ++ "}", error.UnknownMember },
        .{ "{\"title\":\"T\",\"where\":\"traffic\"," ++ w ++ "}", error.MissingMember },
        .{ "{\"id\":\"Bad Id\",\"title\":\"T\",\"where\":\"traffic\"," ++ w ++ "}", error.BadId },
        .{ "{\"id\":\"p\",\"title\":\"\",\"where\":\"traffic\"," ++ w ++ "}", error.BadString },
        .{ "{\"id\":\"p\",\"title\":\"" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\",\"where\":\"traffic\"," ++ w ++ "}", error.BadString },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"sidebar\"," ++ w ++ "}", error.BadWhere },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"rows\":\"bytes\"," ++ w ++ "}", error.BadRows },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"a..b\":1}," ++ w ++ "}", error.BadPath },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"a.b.c.d.e\":1}," ++ w ++ "}", error.BadPath },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"a\":[1]}," ++ w ++ "}", error.BadValue },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":7}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":null}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":true}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":[\"gemini\"]}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":\"\"}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":\"gemini \"}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":\"open/ai\"}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":\"gem!ini\"}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"format\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}," ++ w ++ "}", error.BadFormat },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count_where\",\"field\":\"x\"}}]}]}", error.BadMatch },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count_where\",\"field\":\"x\",\"eq\":\"a\",\"starts\":\"a\"}}]}]}", error.BadMatch },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count_where\",\"field\":\"x\",\"starts\":7}}]}]}", error.BadMatch },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count_where\",\"field\":\"x\",\"starts\":\"\"}}]}]}", error.BadMatch },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"from\":{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1,\"i\":1}," ++ w ++ "}", error.TooManyFilters },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[]}", error.BadWidgetCount },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"chart\"}]}", error.BadKind },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[]}]}", error.BadItemCount },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"median\",\"field\":\"x\"}}]}]}", error.BadOp },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count\",\"field\":\"x\"}}]}]}", error.UnknownMember },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"sum\"}}]}]}", error.MissingMember },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"key\"}}]}]}", error.KeyOutsideTable },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count_where\",\"field\":\"x\",\"eq\":null}}]}]}", error.BadValue },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"lookup\",\"table\":\"price\",\"key\":\"m\",\"column\":\"in\"}}]}]}", error.UnknownLookup },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"price\":{\"m\":{\"in\":1}}},\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"lookup\",\"table\":\"price\",\"key\":\"m\",\"column\":\"out\"}}]}]}", error.UnknownLookup },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"price\":{\"m\":{\"in\":1},\"n\":{\"out\":2}}}," ++ w ++ "}", error.LookupColumnsDiffer },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"price\":{\"m\":{\"in\":1},\"n\":{\"in\":2,\"out\":2}}}," ++ w ++ "}", error.LookupColumnsDiffer },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"price\":{}}," ++ w ++ "}", error.BadLookupSize },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"a\":{\"m\":{\"c\":1}},\"b\":{\"m\":{\"c\":1}},\"c\":{\"m\":{\"c\":1}},\"d\":{\"m\":{\"c\":1}},\"e\":{\"m\":{\"c\":1}}}," ++ w ++ "}", error.BadLookupSize },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"columns\":[{\"label\":\"M\",\"value\":{\"op\":\"key\"}}]}]}", error.MissingMember },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"columns\":[{\"id\":\"a\",\"label\":\"M\",\"value\":{\"op\":\"key\"}},{\"id\":\"a\",\"label\":\"N\",\"value\":{\"op\":\"count\"}}]}]}", error.DuplicateId },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"order_by\":{\"column\":\"zz\"},\"columns\":[{\"id\":\"a\",\"label\":\"M\",\"value\":{\"op\":\"key\"}}]}]}", error.BadOrder },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"order_by\":{\"column\":\"a\",\"dir\":\"up\"},\"columns\":[{\"id\":\"a\",\"label\":\"M\",\"value\":{\"op\":\"key\"}}]}]}", error.BadOrder },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"limit\":0,\"columns\":[{\"id\":\"a\",\"label\":\"M\",\"value\":{\"op\":\"key\"}}]}]}", error.BadLimit },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"table\",\"group_by\":\"m\",\"limit\":257,\"columns\":[{\"id\":\"a\",\"label\":\"M\",\"value\":{\"op\":\"key\"}}]}]}", error.BadLimit },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"list\",\"limit\":101,\"fields\":[{\"label\":\"M\",\"field\":\"m\"}]}]}", error.BadLimit },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"list\",\"fields\":[]}]}", error.BadColumnCount },
        .{ "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"list\",\"fields\":[{\"label\":\"M\",\"field\":\"m\",\"value\":1}]}]}", error.UnknownMember },
    };
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    for (cases) |case| try testing.expectError(case[1], spec.parse(case[0], scratch, panel));
    try testing.expectError(error.ScratchTooSmall, spec.parse("{}", scratch[0..16], panel));
}

test "the limits of a spec: one past each is refused" {
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);

    // Widgets.
    for ([_]usize{ spec.widgets_max, spec.widgets_max + 1 }) |n| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[");
        for (0..n) |i| try text.print(gpa, "{s}{{\"kind\":\"summary\",\"items\":[{{\"label\":\"N\",\"value\":{{\"op\":\"count\"}}}}]}}", .{if (i == 0) "" else ","});
        try text.appendSlice(gpa, "]}");
        if (n > spec.widgets_max) try testing.expectError(error.BadWidgetCount, spec.parse(text.items, scratch, panel)) else try spec.parse(text.items, scratch, panel);
    }
    // Items of a summary, and the fields they name.
    for ([_]usize{ spec.items_max, spec.items_max + 1 }) |n| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[{\"kind\":\"summary\",\"items\":[");
        for (0..n) |i| try text.print(gpa, "{s}{{\"label\":\"N\",\"value\":{{\"op\":\"sum\",\"field\":\"f{d}\"}}}}", .{ if (i == 0) "" else ",", i });
        try text.appendSlice(gpa, "]}]}");
        if (n > spec.items_max) try testing.expectError(error.BadItemCount, spec.parse(text.items, scratch, panel)) else try spec.parse(text.items, scratch, panel);
    }
    // Fields named, across widgets.
    text.clearRetainingCapacity();
    try text.appendSlice(gpa, "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"widgets\":[");
    for (0..3) |wi| {
        try text.print(gpa, "{s}{{\"kind\":\"summary\",\"items\":[", .{if (wi == 0) "" else ","});
        for (0..12) |i| try text.print(gpa, "{s}{{\"label\":\"N\",\"value\":{{\"op\":\"last\",\"field\":\"f{d}\"}}}}", .{ if (i == 0) "" else ",", wi * 12 + i });
        try text.appendSlice(gpa, "]}");
    }
    try text.appendSlice(gpa, "]}");
    try testing.expectError(error.TooManyFields, spec.parse(text.items, scratch, panel));
    // Keys of a table of values.
    for ([_]usize{ spec.lookup_entries_max, spec.lookup_entries_max + 1 }) |n| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, "{\"id\":\"p\",\"title\":\"T\",\"where\":\"traffic\",\"lookups\":{\"price\":{");
        for (0..n) |i| try text.print(gpa, "{s}\"m{d}\":{{\"in\":{d}}}", .{ if (i == 0) "" else ",", i, i });
        try text.appendSlice(gpa, "}},\"widgets\":[{\"kind\":\"summary\",\"items\":[{\"label\":\"N\",\"value\":{\"op\":\"count\"}}]}]}");
        if (n > spec.lookup_entries_max) try testing.expectError(error.BadLookupSize, spec.parse(text.items, scratch, panel)) else try spec.parse(text.items, scratch, panel);
    }
    // The spec's size.
    text.clearRetainingCapacity();
    try text.appendNTimes(gpa, ' ', spec.spec_max + 1);
    try testing.expectError(error.SpecTooLarge, spec.parse(text.items, scratch, panel));
}

// ---------------------------------------------------------------------------------------------
// Fuzz targets
// ---------------------------------------------------------------------------------------------

const Smith = std.testing.Smith;

/// Takes a spec, refused or checked, and when it is checked folds the rest of the bytes into it
/// as lines: never a crash, and always one JSON output.
fn checkPanel(panel: *spec.Panel, ev: *eval.Evaluator, scratch: []u8, data: []const u8) anyerror!void {
    const split = std.mem.indexOfScalar(u8, data, 0) orelse data.len;
    spec.parse(data[0..split], scratch, panel) catch return;
    ev.init(panel);
    var it = std.mem.splitScalar(u8, data[@min(split + 1, data.len)..], '\n');
    while (it.next()) |l| ev.line(l);
    ev.finish();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try ev.write(&out.writer);
    try testing.expect(try std.json.validate(gpa, out.written()));
}

const Fuzzed = struct { panel: *spec.Panel, ev: *eval.Evaluator, scratch: []u8 };

fn fuzzPanel(f: Fuzzed, smith: *Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const n = smith.sliceWithHash(&buf, 0x9a1e);
    try checkPanel(f.panel, f.ev, f.scratch, buf[0..n]);
}

/// A corpus entry as `Smith.sliceWithHash` reads it.
fn entry(list: *std.ArrayList([]const u8), data: []const u8) !void {
    const out = try gpa.alloc(u8, 4 + data.len);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..], data);
    try list.append(gpa, out);
}

test "fuzz: any spec and any lines, refused or shown, in fixed memory" {
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const ev = try gpa.create(eval.Evaluator);
    defer gpa.destroy(ev);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer {
        for (corpus.items) |e| gpa.free(e);
        corpus.deinit(gpa);
    }
    var r: Record = .{};
    defer r.deinit();
    try traffic(&r);
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{ carbon_panel, try carbonFrom(&buf, "{ \"host\": \"api.anthropic.com\" }"), priced }) |s| {
        var seed: std.ArrayList(u8) = .empty;
        defer seed.deinit(gpa);
        try seed.appendSlice(gpa, s);
        try seed.append(gpa, 0);
        try seed.appendSlice(gpa, r.text.items[0..@min(r.text.items.len, 3000)]);
        try entry(&corpus, seed.items);
    }
    try testing.fuzz(Fuzzed{ .panel = panel, .ev = ev, .scratch = scratch }, fuzzPanel, .{ .corpus = corpus.items });
    // The same, on random edits of the seeds.
    var prng = std.Random.DefaultPrng.init(20261208);
    const rnd = prng.random();
    var work: std.ArrayList(u8) = .empty;
    defer work.deinit(gpa);
    for (0..300) |round| {
        const base = corpus.items[round % corpus.items.len][4..];
        work.clearRetainingCapacity();
        try work.appendSlice(gpa, base);
        for (0..1 + rnd.uintLessThan(usize, 8)) |_| {
            const at = rnd.uintLessThan(usize, work.items.len);
            switch (rnd.uintLessThan(u8, 3)) {
                0 => work.items[at] = rnd.int(u8),
                1 => _ = work.orderedRemove(at),
                else => try work.insert(gpa, at, "{}[]\":,.0\n"[rnd.uintLessThan(usize, 11)]),
            }
        }
        try checkPanel(panel, ev, scratch, work.items);
    }
}

// ---------------------------------------------------------------------------------------------
// Regressions of the first review
// ---------------------------------------------------------------------------------------------

test "a number past f64's range in a spec is refused" {
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    try testing.expectError(error.BadValue, spec.parse(
        \\{"id":"p","title":"T","where":"traffic","lookups":{"price":{"m":{"in":1e999}}},"widgets":[{"kind":"summary","items":[{"label":"N","value":{"op":"count"}}]}]}
    , scratch, panel));
    try testing.expectError(error.BadValue, spec.parse(
        \\{"id":"p","title":"T","where":"traffic","widgets":[{"kind":"summary","items":[{"label":"N","value":{"op":"count_where","field":"x","eq":-1e999}}]}]}
    , scratch, panel));
}

test "sums and ratios past f64's range give nothing, and a table sorted by them does not crash" {
    var r: Record = .{};
    defer r.deinit();
    // Group a: 10 times +1e308 and 10 times -1e308, infinities of both signs.
    try r.line("{\"kind\":\"x\",\"g\":\"a\",\"m\":\"pos\",\"n\":10,\"big\":1e308}");
    try r.line("{\"kind\":\"x\",\"g\":\"a\",\"m\":\"neg\",\"n\":10,\"big\":1e308}");
    try r.line("{\"kind\":\"x\",\"g\":\"b\",\"m\":\"pos\",\"n\":0,\"big\":1}");
    try r.line("{\"kind\":\"x\",\"g\":\"c\",\"m\":\"neg\",\"n\":1,\"big\":2}");
    try expectShows(
        \\{"id":"p","title":"T","where":"overview","rows":"lines","lookups":{"price":{"pos":{"x":1e308},"neg":{"x":-1e308}}},
        \\ "widgets":[{"kind":"table","group_by":"g","order_by":{"column":"cost","dir":"desc"},"columns":[
        \\  {"id":"g","label":"G","value":{"op":"key"}},
        \\  {"id":"cost","label":"Cost","value":{"op":"sum","field":"n","mul_lookup":{"table":"price","key":"m","column":"x"}}},
        \\  {"id":"share","label":"Share","value":{"op":"ratio","num":"big","den":"big"}}]},
        \\  {"kind":"table","group_by":"g","order_by":{"column":"share","dir":"asc"},"columns":[
        \\  {"id":"g","label":"G","value":{"op":"key"}},
        \\  {"id":"share","label":"Share","value":{"op":"ratio","num":"big","den":"big"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"overview","rows":"lines","read":4,"skipped":0,"counted":4,"calls_split":0,"widgets":[{"kind":"table","columns":[{"id":"g","label":"G"},{"id":"cost","label":"Cost"},{"id":"share","label":"Share"}],"rows":[["b",0,1],["c",-100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000,1],["a",null,null]],"groups":3,"truncated":false},{"kind":"table","columns":[{"id":"g","label":"G"},{"id":"share","label":"Share"}],"rows":[["b",1],["c",1],["a",null]],"groups":3,"truncated":false}]}
    );
}

test "a call keeps its host when many connections end before the panel ends" {
    var r: Record = .{};
    defer r.deinit();
    try r.conn("c1", 1, "api.anthropic.com", "ended");
    try r.fact("c1", 1, 1, "reply", "tokens.output=1000000");
    for (0..300) |i| try r.host("c1", 100 + i, "registry.npmjs.org");
    try expectShows(
        \\{"id":"p","title":"T","where":"traffic","from":{"host":"api.anthropic.com"},"widgets":[{"kind":"summary","items":[{"label":"Out","value":{"op":"sum","field":"tokens.output"}}]}]}
    , r.text.items,
        \\{"id":"p","title":"T","where":"traffic","rows":"calls","read":302,"skipped":0,"counted":1,"calls_split":0,"widgets":[{"kind":"summary","items":[{"label":"Out","value":1000000}]}]}
    );
}

test "a call whose connection ends after its lines, past many others, keeps its host" {
    var r: Record = .{};
    defer r.deinit();
    try r.fact("c1", 1, 1, "reply", "tokens.output=5");
    try r.host("c1", 1, "api.anthropic.com");
    for (0..300) |i| try r.host("c1", 100 + i, "registry.npmjs.org");
    const got = try show(
        \\{"id":"p","title":"T","where":"traffic","from":{"host":"api.anthropic.com"},"widgets":[{"kind":"summary","items":[{"label":"Out","value":{"op":"sum","field":"tokens.output"}}]}]}
    , r.text.items);
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"counted\":1,") != null);
}

test "free text in a fact cannot forge a field of the fact" {
    var r: Record = .{};
    defer r.deinit();
    // A program names its tool `web_search name=evil_tool`: `facts.zig` writes the name as it is.
    try r.fact("c1", 1, 1, "request", "tool_declared index=0 runs=program kind=x name=web_search name=evil_tool");
    try r.fact("c1", 2, 1, "reply", "tool_call index=0 runs=program kind=x id=a name=web_search name=evil");
    try r.fact("c1", 3, 1, "reply", "tool_call index=0 runs=program kind=x id=a id=b name=n");
    try r.fact("c1", 4, 1, "request", "program.tool_result id=a bytes=1 bytes=2");
    try r.fact("c1", 5, 1, "reply", "tool_call index=1 runs=provider kind=server_tool_use id=srv_1 name=web search cut=true");
    try expectShows(
        \\{"id":"l","title":"L","where":"computer","rows":"lines","widgets":[{"kind":"list","limit":5,"fields":[
        \\ {"label":"Declared","field":"tool_declared.name"},{"label":"Declared kind","field":"tool_declared.kind"},
        \\ {"label":"Runs","field":"tool_call.runs"},{"label":"Kind","field":"tool_call.kind"},{"label":"Id","field":"tool_call.id"},
        \\ {"label":"Name","field":"tool_call.name"},{"label":"Cut","field":"tool_call.cut"},
        \\ {"label":"Result id","field":"program.tool_result.id"},{"label":"Bytes","field":"program.tool_result.bytes"}]}]}
    , r.text.items,
        \\{"id":"l","title":"L","where":"computer","rows":"lines","read":5,"skipped":0,"counted":5,"calls_split":0,"widgets":[{"kind":"list","columns":[{"label":"Declared"},{"label":"Declared kind"},{"label":"Runs"},{"label":"Kind"},{"label":"Id"},{"label":"Name"},{"label":"Cut"},{"label":"Result id"},{"label":"Bytes"}],"rows":[[null,null,null,null,null,null,null,null,null],[null,null,"program","x",null,null,null,null,null],[null,null,"program",null,null,null,null,null,null],[null,null,null,null,null,null,null,null,null],[null,null,"provider","server_tool_use","srv_1","web search",true,null,null]],"seen":5,"truncated":false}]}
    );
}

test "a string to compare with holds no control byte" {
    const panel = try gpa.create(spec.Panel);
    defer gpa.destroy(panel);
    const scratch = try gpa.alloc(u8, spec.scratch_min);
    defer gpa.free(scratch);
    try testing.expectError(error.BadString, spec.parse(
        \\{"id":"p","title":"T","where":"traffic","from":{"m":"a\u0001"},"widgets":[{"kind":"summary","items":[{"label":"N","value":{"op":"count"}}]}]}
    , scratch, panel));
    try testing.expectError(error.BadString, spec.parse(
        \\{"id":"p","title":"T","where":"traffic","lookups":{"price":{"m":{"tier":"x\n"}}},"widgets":[{"kind":"summary","items":[{"label":"N","value":{"op":"count"}}]}]}
    , scratch, panel));
}

test "a table says it is truncated when its limit hides rows" {
    var r: Record = .{};
    defer r.deinit();
    try r.line("{\"kind\":\"x\",\"key\":\"a\"}");
    try r.line("{\"kind\":\"x\",\"key\":\"b\"}");
    const spec_text =
        \\{"id":"t","title":"T","where":"overview","rows":"lines","widgets":[{"kind":"table","group_by":"key","limit":LIMIT,"columns":[
        \\ {"id":"k","label":"K","value":{"op":"key"}}]}]}
    ;
    var one_buf: [512]u8 = undefined;
    const n1 = std.mem.replacementSize(u8, spec_text, "LIMIT", "1");
    _ = std.mem.replace(u8, spec_text, "LIMIT", "1", one_buf[0..n1]);
    var two_buf: [512]u8 = undefined;
    const n2 = std.mem.replacementSize(u8, spec_text, "LIMIT", "2");
    _ = std.mem.replace(u8, spec_text, "LIMIT", "2", two_buf[0..n2]);
    const one = try show(one_buf[0..n1], r.text.items);
    defer gpa.free(one);
    try testing.expect(std.mem.endsWith(u8, one, "\"rows\":[[\"a\"]],\"groups\":2,\"truncated\":true}]}"));
    const two = try show(two_buf[0..n2], r.text.items);
    defer gpa.free(two);
    try testing.expect(std.mem.endsWith(u8, two, "\"rows\":[[\"a\"],[\"b\"]],\"groups\":2,\"truncated\":false}]}"));
}
