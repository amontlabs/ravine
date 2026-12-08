//! The acid test of the reading maps: every sample of the four decoders, every case of
//! `decoders_test.zig` and every seed of `fuzz_test.zig`, read by the hand-written decoders and by
//! the four shipped maps in lockstep (`lockstep.zig`), whole, in pieces of 1, 3 and 7 bytes and in
//! random pieces, and found the same byte for byte: every fact in order, every piece of every
//! call's input, every end of a call, every line of the program's account, what was read of a
//! reply and the verdict on a request. Then the same inputs, mutated at random, in every format,
//! side and framing. A planted test shows the comparison catches one fact that differs
//! (`check-must-catch-a-fault`).

const std = @import("std");
const decoders = @import("../decoders.zig");
const fuzz = @import("../fuzz_test.zig");
const lockstep = @import("lockstep.zig");
const providers = @import("providers.zig");
const compiler = @import("compiler.zig");
const program = @import("program.zig");
const vm = @import("vm.zig");
const body = @import("body.zig");

const anthropic = decoders.anthropic;
const responses = decoders.responses;
const chat = decoders.chat;
const gemini = decoders.gemini;
const Format = decoders.Format;
const Side = decoders.Side;
const Framing = decoders.Framing;
const testing = std.testing;
const gpa = testing.allocator;

const formats = [_]Format{ .anthropic_messages, .openai_responses, .openai_chat, .gemini };
const sides = [_]Side{ .request, .reply };
const framings = [_]Framing{ .json, .events, .messages };

fn loadSet() !*providers.Set {
    const set = try gpa.create(providers.Set);
    errdefer gpa.destroy(set);
    var which: usize = 0;
    var diag: compiler.Diag = .{};
    try set.load(&which, &diag);
    return set;
}

/// One reading the decoders' tests make.
const Case = struct {
    format: Format,
    side: Side,
    framing: Framing,
    input: lockstep.Input,
};

/// The documents of a stream, as the events a host sends.
fn asEvents(a: std.mem.Allocator, docs: []const []const u8, done: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (docs) |doc| {
        try out.appendSlice(a, "event: message\ndata: ");
        try out.appendSlice(a, doc);
        try out.appendSlice(a, "\n\n");
    }
    if (done) try out.appendSlice(a, "data: [DONE]\n\n");
    return out.items;
}

fn withTools(comptime format: Format, comptime list: []const u8) []const u8 {
    return switch (format) {
        .anthropic_messages => "{\"model\":\"m\",\"messages\":[],\"tools\":[" ++ list ++ "]}",
        .openai_responses => "{\"model\":\"m\",\"input\":[],\"tools\":[" ++ list ++ "]}",
        .openai_chat => "{\"model\":\"m\",\"messages\":[],\"tools\":[" ++ list ++ "]}",
        .gemini => "{\"contents\":[],\"tools\":[" ++ list ++ "]}",
    };
}

/// Requests of `decoders_test.zig`, each read as a request whole in its format.
const requests = [_]struct { Format, []const u8 }{
    // The tools a request turns on, in every format.
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"name\":\"bash\",\"input_schema\":{\"type\":\"object\"}}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"custom\",\"name\":\"x\"},{\"type\":\"bash_20250124\",\"name\":\"bash\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"web_fetch_20250910\",\"name\":\"web_fetch\"},{\"type\":\"code_execution_20250825\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"teleport_20270101\",\"name\":\"t\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"typ\\u0065\":\"web_s\\u0065arch_20250305\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"custom\",\"type\":\"web_search_20250305\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":[\"custom\"]}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":null,\"name\":\"x\"}") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "\"web_search\"") },
    .{ .anthropic_messages, withTools(.anthropic_messages, "[{\"type\":\"custom\"}]") },
    .{ .anthropic_messages, "{\"tools\":[{\"name\":\"a\"}],\"tools\":[{\"type\":\"web_search_20250305\"}]}" },
    .{ .anthropic_messages, "{\"tools\":{\"type\":\"web_search_20250305\"}}" },
    .{ .anthropic_messages, "{\"mcp_servers\":[{\"type\":\"url\",\"url\":\"https://mcp.example\",\"name\":\"x\"}],\"tools\":[]}" },
    .{ .anthropic_messages, "{\"mcp_servers\":[],\"tools\":null}" },
    .{ .anthropic_messages, withTools(.anthropic_messages, "{\"name\":\"x\",\"input_schema\":{\"type\":\"web_search_20250305\",\"properties\":{\"type\":{\"type\":\"string\"}}}}") },
    .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"function\",\"name\":\"f\"},{\"type\":\"custom\",\"name\":\"c\"}") },
    .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"web_search\"},{\"type\":\"mcp\",\"server_label\":\"x\",\"server_url\":\"https://x\"}") },
    .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"file_search\"},{\"type\":\"code_interpreter\"},{\"type\":\"image_generation\"}") },
    .{ .openai_responses, withTools(.openai_responses, "{\"name\":\"f\"}") },
    .{ .openai_responses, "{\"type\":\"response.create\",\"response\":{\"tools\":[{\"type\":\"web_search_preview\"}]}}" },
    .{ .openai_chat, withTools(.openai_chat, "{\"type\":\"function\",\"function\":{\"name\":\"f\"}}") },
    .{ .openai_chat, withTools(.openai_chat, "{\"type\":\"web_search\"}") },
    .{ .openai_chat, "{\"model\":\"m\",\"web_search_options\":{}}" },
    .{ .openai_chat, "{\"model\":\"m\",\"web_search_options\":null}" },
    .{ .gemini, withTools(.gemini, "{\"functionDeclarations\":[{\"name\":\"a\"},{\"name\":\"b\"}]}") },
    .{ .gemini, withTools(.gemini, "{\"googleSearch\":{}},{\"url_context\":{}},{\"codeExecution\":{}}") },
    .{ .gemini, withTools(.gemini, "{\"function_declarations\":[{\"name\":\"a\"}],\"google_search\":{}}") },
    .{ .gemini, withTools(.gemini, "{\"g\\u006fogleSearch\":{}}") },
    .{ .gemini, withTools(.gemini, "{\"somethingNew\":{}}") },
    .{ .gemini, withTools(.gemini, "{\"" ++ @as([60]u8, @splat('g')) ++ "\":{}}") },
    .{ .gemini, withTools(.gemini, "\"googleSearch\"") },
    .{ .gemini, "{\"request\":{\"tools\":[{\"googleSearch\":{}}]}}" },
    .{ .gemini, withTools(.gemini, "{\"mcpServers\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"googleSearch\":[\"x\",\"y\"]}") },
    // A UTF-16 half alone.
    .{ .anthropic_messages, "{\"system\":\"\\ud800\",\"model\":\"claude-fable-5-2\",\"messages\":[{\"role\":\"user\",\"content\":\"\\udc00x\\ud83d\"}]," ++
        "\"tools\":[{\"type\":\"web_s\\u0065arch_20250305\",\"name\":\"web_search\"}]}" },
    .{ .anthropic_messages, "{\"mod\\ud800el\":\"m\",\"model\":\"n\"}" },
    // Search models and plugins.
    .{ .openai_chat, "{\"model\":\"sonar\\u002dpro\",\"messages\":[]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":[{\"id\":\"web\",\"max_results\":3}]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":[{\"id\":\"file-parser\"},{\"id\":\"web\"}]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":[{\"max_results\":3}]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":[\"web\"]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":{\"id\":\"web\"}}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":[]}" },
    .{ .openai_chat, "{\"model\":\"m\",\"plugins\":null}" },
    .{ .openai_responses, "{\"model\":\"m\",\"input\":[],\"plugins\":[{\"id\":\"web\"}]}" },
    // Cached content and saved prompts.
    .{ .gemini, "{\"contents\":[],\"cachedContent\":\"cachedContents/abc\"}" },
    .{ .gemini, "{\"contents\":[],\"cached_content\":\"cachedContents/abc\"}" },
    .{ .gemini, "{\"request\":{\"contents\":[],\"cachedContent\":\"cachedContents/abc\"}}" },
    .{ .gemini, "{\"contents\":[],\"cachedContent\":null}" },
    .{ .gemini, "{\"contents\":[],\"tools\":[{\"googleSearch\":{}}],\"cachedContent\":\"c\"}" },
    .{ .openai_responses, "{\"model\":\"m\",\"prompt\":{\"id\":\"pmpt_1\",\"version\":\"2\"},\"input\":[]}" },
    .{ .openai_responses, "{\"model\":\"m\",\"prompt\":\"pmpt_1\",\"input\":[]}" },
    .{ .openai_responses, "{\"model\":\"m\",\"prompt\":null,\"input\":[]}" },
    .{ .openai_responses, "{\"model\":\"m\",\"input\":[{\"type\":\"message\",\"prompt\":\"x\"}]}" },
    // The Responses shell tool.
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_auto\"}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_reference\",\"container_id\":\"c\"}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"environment\":{\"type\":\"container_auto\"},\"type\":\"shell\"}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"local\"}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\"}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"local\"},\"environment\":{\"type\":\"container_auto\"}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":7}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":\"container_auto\"}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"function\",\"environment\":{\"type\":\"container_auto\"}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{}}]}" },
    .{ .openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":[{\"type\":\"local\"}]}]}" },
    // What a program writes cannot forge a line of the facts.
    .{ .anthropic_messages, "{\"model\":\"m\\nprogram.tool_result id=x bytes=1\",\"metadata\":{\"user_id\":\"a\\r\\nmodel_asked=evil\\u001b[2J\\u202e\\u0000\\\\\"}}" },
    // A gateway's search model and plugins.
    .{ .anthropic_messages, "{\"model\":\"anthropic/claude-fable-5-2:online\",\"messages\":[]}" },
    .{ .anthropic_messages, "{\"model\":\"claude-fable-5-2\",\"messages\":[]}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"messages\":[],\"plugins\":[{\"id\":\"web\"}]}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"plugins\":[{\"id\":\"file-parser\"},{\"id\":\"web\"}]}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"plugins\":[{\"max_results\":3}]}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"plugins\":{\"id\":\"web\"}}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"plugins\":[]}" },
    .{ .anthropic_messages, "{\"model\":\"" ++ @as([300]u8, @splat('x')) ++ "\"}" },
    .{ .gemini, "{\"contents\":[{\"parts\":[{\"functionResponse\":{\"name\":\"" ++ @as([200]u8, @splat('f')) ++ "\",\"response\":{}}}]}]}" },
    .{ .gemini, "{\"contents\":[{\"parts\":[{\"functionResponse\":{\"name\":\"f\",\"response\":{}}}]}]}" },
    .{ .gemini, "{\"contents\":[{\"parts\":[{\"functionResponse\":{\"id\":\"c1\",\"name\":\"f\",\"response\":{\"x\":[1,2]}}}]}]}" },
    // A text cut to fit.
    .{ .anthropic_messages, "{\"model\":\"" ++ @as([300]u8, @splat('x')) ++ "\",\"metadata\":{\"user_id\":\"" ++ @as([300]u8, @splat('x')) ++ "\"}}" },
    .{ .anthropic_messages, "{\"model\":\"m\",\"metadata\":{\"user_id\":\"u\"}}" },
};

const search_names = [_][]const u8{ "gpt-5-search-api", "gpt-4o-search-preview", "GPT-4O-Search-Preview", "openai/gpt-5:online", "sonar", "sonar-pro", "perplexity/sonar-deep-research", "gpt-5", "gpt-5-mini", "research-model", "claude-fable-5-2" };

const unreadable = [_][]const u8{
    "{\"model\":\"m\",oops}",
    "{\"model\":\"m\"}{\"model\":\"n\"}",
    "{\"model\":\"m\"} trailing",
    "{\"model\":\"m\",\"a\":\"\x01\"}",
    "{\"model\":\"m\",\"messages\":[",
    "{\"model\":\"m\",\"s\":\"\\ud8",
    "",
    &@as([200]u8, @splat('[')),
    "{\"max_tokens\":" ++ @as([80]u8, @splat('9')) ++ "}",
    "{\"model\":\"m\"}",
};

/// Replies of `decoders_test.zig`, each in its format and framing.
const replies = [_]struct { Format, Framing, []const u8 }{
    .{ .anthropic_messages, .events, "data: {\"type\":\"message_start\",\"message\":{\"model\":\"m1\"}}\n\n" ++ "data: {not json}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++ "data: {\"type\":\"cut short" },
    .{ .openai_chat, .events, "data: {\"model\":\"\\ud800m\"}\n\ndata: {\"id\":\"\\udfff\"}\n\n" },
    .{ .anthropic_messages, .json, "{\"content\":[{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\",\"input\":{\"query\":\"q\"}}," ++
        "{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":[]},{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"bash\",\"input\":{}}]}" },
    .{ .anthropic_messages, .events, "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"mcp_tool_use\",\"id\":\"m1\",\"name\":\"lookup\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" },
    .{ .openai_responses, .json, "{\"output\":[{\"type\":\"web_search_call\",\"id\":\"ws_1\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\"}}]}" },
    .{ .gemini, .json, "{\"candidates\":[{\"content\":{\"parts\":[{\"executableCode\":{\"language\":\"PYTHON\",\"code\":\"print(1)\"}},{\"codeExecutionResult\":{\"outcome\":\"OUTCOME_OK\"}}]}}]}" },
    .{ .anthropic_messages, .json, "{\"id\":\"" ++ @as([300]u8, @splat('x')) ++ "\",\"model\":\"" ++ @as([300]u8, @splat('x')) ++ "\",\"stop_reason\":\"" ++ @as([300]u8, @splat('x')) ++ "\"}" },
    .{ .openai_chat, .json, "{\"choices\":[{\"message\":{\"tool_calls\":[{\"id\":\"" ++ @as([300]u8, @splat('x')) ++ "\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}" },
    .{ .openai_chat, .json, "{\"choices\":[{\"message\":{\"tool_calls\":[{\"id\":\"c1\",\"type\":\"custom\",\"custom\":{\"name\":\"apply\",\"input\":\"a patch\"}}," ++
        "{\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}," ++
        "{\"id\":\"c3\",\"type\":\"search\",\"search\":{\"name\":\"s\"}}]},\"finish_reason\":\"tool_calls\"}]}" },
    .{ .openai_chat, .events, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"custom\",\"custom\":{\"name\":\"apply\",\"input\":\"a \"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"custom\":{\"input\":\"patch\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" },
    // Interleaved tool calls, closed together.
    .{ .openai_chat, .events, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"g\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\",\"arguments\":\"{\\\"x\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"{}\"}},{\"index\":70,\"id\":\"z\"}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\":1}\"}}]}}]}\n\n" ++
        "data: [DONE]\n\n" },
    .{ .gemini, .json, "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"" ++ @as([200]u8, @splat('f')) ++ "\",\"args\":{}}}]}}]}" },
    .{ .gemini, .json, "{\"response\":{\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"hmm\"},{\"functionCall\":{\"id\":\"c\",\"name\":\"f\",\"args\":{\"a\":1}},\"thoughtSignature\":\"sig\"}]}}],\"modelVersion\":\"g\"}}" },
    .{ .openai_responses, .json, "{\"output\":[{\"type\":\"shell_call\",\"call_id\":\"c1\",\"action\":{}},{\"type\":\"local_shell_call\",\"call_id\":\"c2\"}]}" },
    .{ .anthropic_messages, .json, "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}" },
    .{ .openai_responses, .events, "data: {\"type\":\"error\",\"code\":\"rate_limited\",\"message\":\"x\"}\n\n" },
    .{ .openai_responses, .events, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r\",\"previous_response_id\":\"p\",\"conversation\":{\"id\":\"c\"},\"status\":\"in_progress\",\"service_tier\":\"auto\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"previous_response_id\":\"p\",\"status\":\"completed\",\"service_tier\":\"default\",\"incomplete_details\":{\"reason\":\"max\"}}}\n\n" },
};

/// The documents a WebSocket carries in `decoders_test.zig`.
const messages = [_]struct { Format, []const []const u8, ?[]const u8 }{
    .{ .openai_responses, &.{ "{\"type\":\"response.create\",\"model\":\"m\"}", "{\"type\":\"response.create\"," }, null },
    .{ .anthropic_messages, &.{ "{\"model\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"input\":[{\"type\":\"message\"}],\"contents\":[{}],\"tools\":[{\"type\":\"web_search_20250305\"}]}", "{\"model\":\"b\"}" }, null },
    .{ .openai_responses, &.{ "{\"model\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"input\":[{\"type\":\"message\"}],\"contents\":[{}],\"tools\":[{\"type\":\"web_search_20250305\"}]}", "{\"model\":\"b\"}" }, null },
    .{ .openai_chat, &.{ "{\"model\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"input\":[{\"type\":\"message\"}],\"contents\":[{}],\"tools\":[{\"type\":\"web_search_20250305\"}]}", "{\"model\":\"b\"}" }, null },
    .{ .gemini, &.{ "{\"model\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"input\":[{\"type\":\"message\"}],\"contents\":[{}],\"tools\":[{\"type\":\"web_search_20250305\"}]}", "{\"model\":\"b\"}" }, null },
    .{ .anthropic_messages, &.{"{\"model\":\"a\"}"}, "{\"model\":\"b\",\"tools\":[{\"type\":\"web_search_20250305\"}]}" },
    .{ .openai_responses, &.{"{\"model\":\"a\"}"}, "{\"model\":\"b\",\"tools\":[{\"type\":\"web_search_20250305\"}]}" },
    .{ .openai_chat, &.{"{\"model\":\"a\"}"}, "{\"model\":\"b\",\"tools\":[{\"type\":\"web_search_20250305\"}]}" },
    .{ .gemini, &.{"{\"model\":\"a\"}"}, "{\"model\":\"b\",\"tools\":[{\"type\":\"web_search_20250305\"}]}" },
    // A tool's name left by a message cut short, and the tool the next message holds.
    .{ .openai_responses, &.{ "{\"tools\":[{\"name\":\"left", "{\"tools\":[\"x\"]}" }, null },
    .{ .anthropic_messages, &.{ "{\"tools\":[{\"name\":\"left", "{\"tools\":[\"x\"]}" }, null },
};

const paths = [_][]const u8{
    "/v1/messages",                                     "/v1/responses",                                     "/backend-api/codex/responses",
    "/v1/chat/completions",                             "/v1beta/models/gemini-3-pro:streamGenerateContent", "/v1beta/models/gemini-3-pro:generateContent",
    "/v1/messages/count_tokens",                        "/v1//messages",                                     "/v1/models",
    "/api/anthropic/v1/messages",                       "/v1/messages/batches",                              "/v1/messages/batches/msgbatch_1/results",
    "/v1beta/models/gemini-3-pro:batchGenerateContent", "/v1beta/cachedContents",                            "/v1/assistants",
    "/v1/threads/thread_1/runs",                        "/v1/responses/resp_1/cancel",                       "/v1/completions",
    "/v1/messages/",                                    "",                                                  "/models/:generateContent",
    "/v1/models/a:b/models/c:generateContent",          ":generateContent",                                  "/x/models/m:streamGenerateContent",
};

/// Every case of the decoders' own tests, in their own format, side and framing.
fn decoderCases(a: std.mem.Allocator, list: *std.ArrayList(Case)) !void {
    const samples = [_]struct { Format, []const u8, []const u8, []const []const u8, bool }{
        .{ .anthropic_messages, anthropic.sample_request, anthropic.sample_reply, &anthropic.sample_stream, false },
        .{ .openai_responses, responses.sample_request, responses.sample_reply, &responses.sample_stream, false },
        .{ .openai_chat, chat.sample_request, chat.sample_reply, &chat.sample_stream, true },
        .{ .gemini, gemini.sample_request, gemini.sample_reply, &gemini.sample_stream, false },
    };
    for (samples) |s| {
        try list.append(a, .{ .format = s[0], .side = .request, .framing = .json, .input = .{ .body = s[1] } });
        try list.append(a, .{ .format = s[0], .side = .request, .framing = .messages, .input = .{ .messages = .{ .docs = try a.dupe([]const u8, &.{ s[1], s[1] }) } } });
        try list.append(a, .{ .format = s[0], .side = .reply, .framing = .json, .input = .{ .body = s[2] } });
        try list.append(a, .{ .format = s[0], .side = .reply, .framing = .events, .input = .{ .body = try asEvents(a, s[3], s[4]) } });
        try list.append(a, .{ .format = s[0], .side = .reply, .framing = .messages, .input = .{ .messages = .{ .docs = s[3] } } });
        for (s[3]) |doc| try list.append(a, .{ .format = s[0], .side = .reply, .framing = .json, .input = .{ .body = doc } });
    }
    // The format files' own tests: a stream of Google's as one JSON array that grows, WebSocket
    // messages of OpenAI's that are no request, a key written twice, and an event not JSON.
    var array: std.ArrayList(u8) = .empty;
    try array.append(a, '[');
    for (gemini.sample_stream, 0..) |doc, i| {
        if (i > 0) try array.appendSlice(a, ",\n");
        try array.appendSlice(a, doc);
    }
    try array.append(a, ']');
    try list.append(a, .{ .format = .gemini, .side = .reply, .framing = .json, .input = .{ .body = array.items } });
    try list.append(a, .{ .format = .openai_responses, .side = .request, .framing = .messages, .input = .{ .messages = .{ .docs = try a.dupe([]const u8, &.{
        responses.sample_request,
        "{\"type\":\"response.cancel\",\"response_id\":\"resp_1\"}",
        "{\"type\":\"response.create\",\"model\":\"gpt-6.2-sol\",\"previous_response_id\":\"resp_9\",\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"ok\"}]}",
    }) } } });
    try list.append(a, .{ .format = .anthropic_messages, .side = .request, .framing = .json, .input = .{ .body = "{\"model\":\"cheap\",\"mod\\u0065l\":\"dear\",\"messages\":[]}" } });
    try list.append(a, .{ .format = .anthropic_messages, .side = .reply, .framing = .messages, .input = .{ .messages = .{ .docs = try a.dupe([]const u8, &.{
        "{\"type\":\"message_delta\",oops",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}",
    }) } } });
    for (requests) |r| try list.append(a, .{ .format = r[0], .side = .request, .framing = .json, .input = .{ .body = r[1] } });
    for (formats) |f| {
        for (unreadable) |u| try list.append(a, .{ .format = f, .side = .request, .framing = .json, .input = .{ .body = u } });
    }
    for (search_names) |name| {
        const doc = try std.fmt.allocPrint(a, "{{\"model\":\"{s}\",\"messages\":[]}}", .{name});
        try list.append(a, .{ .format = .openai_chat, .side = .request, .framing = .json, .input = .{ .body = doc } });
        try list.append(a, .{ .format = .openai_responses, .side = .request, .framing = .json, .input = .{ .body = doc } });
        try list.append(a, .{ .format = .anthropic_messages, .side = .request, .framing = .json, .input = .{ .body = doc } });
    }
    for (replies) |r| try list.append(a, .{ .format = r[0], .side = .reply, .framing = r[1], .input = .{ .body = r[2] } });
    for (messages) |m| try list.append(a, .{ .format = m[0], .side = .request, .framing = .messages, .input = .{ .messages = .{ .docs = m[1], .unended = m[2] } } });
    // What a decoder holds is fixed: a string of any length passes in pieces.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"");
    try long.appendNTimes(a, 'a', 64 * 1024);
    try long.appendSlice(a, "\"}],\"tools\":[{\"type\":\"web_search_20250305\"}]}");
    try list.append(a, .{ .format = .anthropic_messages, .side = .request, .framing = .json, .input = .{ .body = long.items } });
    var long_id: std.ArrayList(u8) = .empty;
    try long_id.appendSlice(a, "data: {\"id\":\"");
    try long_id.appendNTimes(a, 'a', 64 * 1024);
    try long_id.appendSlice(a, "\"}\n\n");
    try list.append(a, .{ .format = .openai_chat, .side = .reply, .framing = .events, .input = .{ .body = long_id.items } });
}

/// The bodies of every case and every fuzz seed, to be read in every format, side and framing.
fn bodies(a: std.mem.Allocator, cases: []const Case, list: *std.ArrayList([]const u8)) !void {
    for (cases) |c| switch (c.input) {
        .body => |b| try list.append(a, b),
        .messages => |m| for (m.docs) |d| try list.append(a, d),
    };
    for (fuzz.format_seeds) |s| try list.append(a, s);
}

const Tally = struct {
    runs: usize = 0,
    same: usize = 0,
};

/// Reads one case in lockstep. On a difference, `why` holds the case and the two logs.
fn check(set: *const providers.Set, c: Case, cuts: lockstep.Cuts, tally: *Tally, why: *std.ArrayList(u8)) !void {
    tally.runs += 1;
    lockstep.run(gpa, set, c.format, c.side, c.framing, c.input, cuts, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.LogDiffers, error.ReplyDiffers, error.RequestDiffers, error.MapRefused => {
            var x: std.ArrayList(u8) = .empty;
            defer x.deinit(gpa);
            var y: std.ArrayList(u8) = .empty;
            defer y.deinit(gpa);
            lockstep.explain(gpa, set, c.format, c.side, c.framing, c.input, cuts, &x, &y) catch |e| switch (e) {
                error.OutOfMemory, error.MapRefused => {},
            };
            const shown = switch (c.input) {
                .body => |b| b[0..@min(b.len, 300)],
                .messages => |m| if (m.docs.len > 0) m.docs[0][0..@min(m.docs[0].len, 300)] else "",
            };
            try why.print(gpa, "{t}: {t} {t} {t} cuts {any}\ninput: {s}\ndecoder:\n{s}\nmap:\n{s}\n", .{ err, c.format, c.side, c.framing, cuts, shown, x.items, y.items });
            return err;
        },
    };
    tally.same += 1;
}

test "every case of the decoders' tests reads the same with the maps, byte for byte, in any pieces" {
    const set = try loadSet();
    defer gpa.destroy(set);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cases: std.ArrayList(Case) = .empty;
    try decoderCases(a, &cases);
    var tally: Tally = .{};
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    errdefer std.debug.print("{s}", .{why.items});
    for (cases.items, 0..) |c, i| {
        for (lockstep.allCuts(i + 1)) |cuts| try check(set, c, cuts, &tally, &why);
    }
    try testing.expectEqual(tally.runs, tally.same);
    std.debug.print("rmap parity: decoders' cases {d}/{d} readings the same byte for byte ({d} cases x 5 cuts)\n", .{ tally.same, tally.runs, cases.items.len });
}

test "every body of the tests and every fuzz seed reads the same in every format, side and framing" {
    const set = try loadSet();
    defer gpa.destroy(set);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cases: std.ArrayList(Case) = .empty;
    try decoderCases(a, &cases);
    var list: std.ArrayList([]const u8) = .empty;
    try bodies(a, cases.items, &list);
    var tally: Tally = .{};
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    errdefer std.debug.print("{s}", .{why.items});
    for (list.items, 0..) |b, i| {
        const one = [_][]const u8{b};
        for (formats) |f| for (sides) |s| for (framings) |fr| {
            const input: lockstep.Input = switch (fr) {
                .json, .events => .{ .body = b },
                .messages => .{ .messages = .{ .docs = &one } },
            };
            const c: Case = .{ .format = f, .side = s, .framing = fr, .input = input };
            try check(set, c, .whole, &tally, &why);
            try check(set, c, .{ .random = i *% 31 + 7 }, &tally, &why);
        };
    }
    try testing.expectEqual(tally.runs, tally.same);
    std.debug.print("rmap parity: bodies across formats {d}/{d} readings the same ({d} bodies)\n", .{ tally.same, tally.runs, list.items.len });
}

/// Breaks a body at random: a byte changed, dropped or doubled, a piece moved, or a piece of JSON
/// that the formats read put in.
fn mutate(r: std.Random, from: []const u8, buf: []u8) []const u8 {
    const words = [_][]const u8{
        "{",            "}",           "[",          "]",               ",",             ":",                               "\"",                                     "\\u0000",            "\\ud800",           "null",           "true",                    "1e999",                      "18446744073709551616", "-1",
        "\"type\":",    "\"tools\":[", "\"index\":", "\"model\":\"m\"", "\"content\":[", "\"tool_calls\":[{",               "\"parts\":[{",                           "\"functionCall\":{", "\"name\":\"n\"",    "\"input\":{",    "\"arguments\":\"",        "\"response\":{",             "\"message\":{",        "\"item\":{",
        "\"output\":[", "data: ",      "\n\n",       "\r\n",            "[DONE]",        "\"type\":\"content_block_stop\"", "\"type\":\"response.output_item.done\"", "\"thought\":true",   "\"environment\":{", "\"id\":\"web\"", "\"web_search_20250305\"", "\"finish_reason\":\"stop\"", "\"googleSearch\":{}",  "\"mcp_servers\":[",
    };
    var n = @min(from.len, buf.len);
    @memcpy(buf[0..n], from[0..n]);
    const edits = 1 + r.uintLessThan(usize, 4);
    for (0..edits) |_| {
        const at = if (n == 0) 0 else r.uintLessThan(usize, n);
        switch (r.uintLessThan(u8, 5)) {
            0 => if (n > 0) {
                buf[at] = r.int(u8);
            },
            1 => if (n > 0) {
                std.mem.copyForwards(u8, buf[at .. n - 1], buf[at + 1 .. n]);
                n -= 1;
            },
            2 => {
                const w = words[r.uintLessThan(usize, words.len)];
                if (n + w.len <= buf.len) {
                    std.mem.copyBackwards(u8, buf[at + w.len .. n + w.len], buf[at..n]);
                    @memcpy(buf[at..][0..w.len], w);
                    n += w.len;
                }
            },
            3 => if (n > 0) {
                const len = @min(n - at, 1 + r.uintLessThan(usize, 16));
                if (n + len <= buf.len) {
                    std.mem.copyBackwards(u8, buf[at + len .. n + len], buf[at..n]);
                    n += len;
                }
            },
            else => if (n > 0) {
                n = at + r.uintLessThan(usize, n - at + 1);
            },
        }
    }
    return buf[0..n];
}

test "bodies broken at random read the same with the maps in every format, side and framing" {
    const set = try loadSet();
    defer gpa.destroy(set);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cases: std.ArrayList(Case) = .empty;
    try decoderCases(a, &cases);
    var list: std.ArrayList([]const u8) = .empty;
    try bodies(a, cases.items, &list);
    var prng = std.Random.DefaultPrng.init(20261208);
    const r = prng.random();
    var buf: [8192]u8 = undefined;
    var tally: Tally = .{};
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    errdefer std.debug.print("{s}", .{why.items});
    for (0..6000) |i| {
        const from = list.items[r.uintLessThan(usize, list.items.len)];
        const b = mutate(r, from, &buf);
        const fr = framings[r.uintLessThan(usize, framings.len)];
        const two = [_][]const u8{ b, b };
        const input: lockstep.Input = switch (fr) {
            .json, .events => .{ .body = b },
            .messages => .{ .messages = .{ .docs = &two } },
        };
        const c: Case = .{ .format = formats[r.uintLessThan(usize, 4)], .side = sides[r.uintLessThan(usize, 2)], .framing = fr, .input = input };
        try check(set, c, if (i % 2 == 0) .whole else .{ .random = i }, &tally, &why);
    }
    try testing.expectEqual(tally.runs, tally.same);
    std.debug.print("rmap parity: mutated bodies {d}/{d} readings the same\n", .{ tally.same, tally.runs });
}

test "a path picks the same format, and the same model, through the maps" {
    const set = try loadSet();
    defer gpa.destroy(set);
    for (paths) |path| {
        const want = decoders.route(path);
        const got = set.route(path);
        if (want) |w| {
            const g = got orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(w.format.name(), g.program.formatName());
            if (w.model) |m| {
                try testing.expectEqualStrings(m, g.model orelse return error.TestUnexpectedResult);
            } else try testing.expect(g.model == null);
        } else try testing.expect(got == null);
    }
}

test "planted: the lockstep comparison catches one fact the map drops" {
    const set = try loadSet();
    defer gpa.destroy(set);
    // The same reading with no fault is the same, so the fault alone is what is caught.
    try lockstep.run(gpa, set, .anthropic_messages, .reply, .json, .{ .body = anthropic.sample_reply }, .whole, .{});
    for (0..5) |n| {
        try testing.expectError(error.LogDiffers, lockstep.run(gpa, set, .anthropic_messages, .reply, .json, .{ .body = anthropic.sample_reply }, .whole, .{ .drop_fact = n }));
    }
}

test "planted: a map that reads one fact differently is caught" {
    const set = try loadSet();
    defer gpa.destroy(set);
    // The chat map with its finish reason read as a failure.
    const text = providers.texts[@backingInt(Format.openai_chat)][1];
    const at = std.mem.find(u8, text, "fact stop text") orelse return error.TestUnexpectedResult;
    const broken = try std.mem.concat(gpa, u8, &.{ text[0..at], "fact failure text", text[at + "fact stop text".len ..] });
    defer gpa.free(broken);
    var diag: compiler.Diag = .{};
    try compiler.compile(broken, &set.programs[@backingInt(Format.openai_chat)], &diag);
    try testing.expectError(error.LogDiffers, lockstep.run(gpa, set, .openai_chat, .reply, .json, .{ .body = chat.sample_reply }, .whole, .{}));
}

test "what a stream of a map holds is fixed, and of the order of a decoder's" {
    const Discard = struct {
        pub fn fact(_: *@This(), _: decoders.Fact) void {}
        pub fn account(_: *@This(), _: decoders.Account) void {}
    };
    const state = @sizeOf(vm.State);
    const reader = @sizeOf(vm.Reader(Discard));
    const mapped = @sizeOf(body.Body(Discard));
    const decoded = @sizeOf(decoders.Body(Discard));
    comptime std.debug.assert(@sizeOf(vm.State) <= 4 * 1024);
    comptime std.debug.assert(@sizeOf(body.Body(Discard)) <= 2 * @sizeOf(decoders.Body(Discard)));
    std.debug.print("rmap sizes: State {d} B, Reader {d} B, Body {d} B; decoders.Body {d} B; Program {d} B\n", .{ state, reader, mapped, decoded, @sizeOf(program.Program) });
    // The pools the four maps use, each side within `pool_max`.
    const set = try loadSet();
    defer gpa.destroy(set);
    for (&set.programs) |*p| {
        try testing.expect(p.request.pool <= program.pool_max);
        try testing.expect(p.reply.pool <= program.pool_max);
    }
}
