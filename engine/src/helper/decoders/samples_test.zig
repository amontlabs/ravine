//! A sample call of each of the four model formats Ravine reads, and what its reading map reads
//! of it: a request, the same reply read whole and as a stream of events, and the facts and
//! account lines each gives (`trace.Lines`). The tests below read each through `decoders.Body`
//! whole and in pieces of any size; other tests, the fuzz targets and the boundary's adapter
//! read the samples too.

const std = @import("std");
const decoders = @import("decoders.zig");
const trace = @import("trace.zig");

/// Anthropic's Messages.
pub const anthropic = struct {
    pub const sample_request =
        \\{"model":"claude-fable-5-2","max_tokens":32000,"stream":true,
        \\ "thinking":{"type":"adaptive","budget_tokens":16000},"output_config":{"effort":"high"},"speed":"fast",
        \\ "metadata":{"user_id":"user_abc_account_def_session_0123"},
        \\ "system":[{"type":"text","text":"You are an agent.","cache_control":{"type":"ephemeral"}}],
        \\ "tools":[{"name":"bash","input_schema":{"type":"object"}},{"name":"edit","input_schema":{"type":"object"}}],
        \\ "messages":[
        \\  {"role":"user","content":"list the files"},
        \\  {"role":"assistant","content":[{"type":"thinking","thinking":"hm","signature":"c2ln"},{"type":"tool_use","id":"toolu_01A","name":"bash","input":{"command":"ls"}}]},
        \\  {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01A","content":"a.txt\nb.txt"},
        \\                             {"type":"tool_result","tool_use_id":"toolu_01B","content":[{"type":"text","text":"ok"}]}]}
        \\ ]}
    ;

    pub const sample_request_facts =
        \\model_asked=claude-fable-5-2
        \\max_output=32000
        \\stream=true
        \\thinking=adaptive
        \\thinking_budget=16000
        \\effort=high
        \\speed=fast
        \\program.client_tag=user_abc_account_def_session_0123
        \\tool_declared index=0 runs=program kind= name=bash
        \\tool_declared index=1 runs=program kind= name=edit
        \\program.tool_result id=toolu_01A bytes=11
        \\program.tool_result id=toolu_01B bytes=29
        \\program.messages=3
        \\tools=2
        \\
    ;

    pub const sample_reply =
        \\{"id":"msg_01XYZ","type":"message","role":"assistant","model":"claude-fable-5-2-20261101",
        \\ "content":[{"type":"thinking","thinking":"let me look","signature":"EuYBCkQ="},
        \\            {"type":"text","text":"I will list the files."},
        \\            {"type":"tool_use","id":"toolu_01A","name":"bash","input":{"command":"ls -la","timeout":5}}],
        \\ "stop_reason":"tool_use","stop_sequence":null,
        \\ "usage":{"input_tokens":25,"cache_creation_input_tokens":1200,"cache_read_input_tokens":90000,
        \\          "cache_creation":{"ephemeral_5m_input_tokens":1200,"ephemeral_1h_input_tokens":0},
        \\          "output_tokens":64,"service_tier":"standard"}}
    ;

    pub const sample_reply_facts =
        \\reply_id=msg_01XYZ
        \\model_answered=claude-fable-5-2-20261101
        \\tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash
        \\tool_input index=2 {"command":"ls -la","timeout":5}
        \\stop=tool_use
        \\tokens.input=25
        \\tokens.cache_write=1200
        \\tokens.cache_read=90000
        \\tokens.cache_write_5m=1200
        \\tokens.cache_write_1h=0
        \\tokens.output=64
        \\tier_answered=standard
        \\reasoning_bytes=19
        \\
    ;

    /// The same reply as a stream: one JSON document per event.
    pub const sample_stream = [_][]const u8{
        \\{"type":"message_start","message":{"id":"msg_01XYZ","type":"message","role":"assistant","model":"claude-fable-5-2-20261101","content":[],"stop_reason":null,"usage":{"input_tokens":25,"cache_creation_input_tokens":1200,"cache_read_input_tokens":90000,"output_tokens":1}}}
        ,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
        ,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"let me look"}}
        ,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EuYBCkQ="}}
        ,
        \\{"type":"content_block_stop","index":0}
        ,
        \\{"type":"ping"}
        ,
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
        ,
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"I will list the files."}}
        ,
        \\{"type":"content_block_stop","index":1}
        ,
        \\{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01A","name":"bash","input":{}}}
        ,
        \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":""}}
        ,
        \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"ls"}}
        ,
        \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":" -la\",\"timeout\":5}"}}
        ,
        \\{"type":"content_block_stop","index":2}
        ,
        \\{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":64}}
        ,
        \\{"type":"message_stop"}
        ,
    };

    pub const sample_stream_facts =
        \\reply_id=msg_01XYZ
        \\model_answered=claude-fable-5-2-20261101
        \\tokens.input=25
        \\tokens.cache_write=1200
        \\tokens.cache_read=90000
        \\tokens.output=1
        \\tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash
        \\tool_input index=2 {"command":"ls -la","timeout":5}
        \\stop=tool_use
        \\tokens.output=64
        \\reasoning_bytes=19
        \\
    ;
};

/// OpenAI's Responses.
pub const responses = struct {
    pub const sample_request =
        \\{"model":"gpt-6.2-sol","stream":true,"store":false,"reasoning":{"effort":"high","summary":"auto"},
        \\ "service_tier":"priority","previous_response_id":"resp_0aa","prompt_cache_key":"thread-77",
        \\ "max_output_tokens":8192,"instructions":"You are Codex.",
        \\ "tools":[{"type":"function","name":"exec_command"},{"type":"custom","name":"apply_patch"},{"type":"web_search"}],
        \\ "input":[{"type":"message","role":"user","content":[{"type":"input_text","text":"run the tests"}]},
        \\          {"type":"function_call","call_id":"call_A","name":"exec_command","arguments":"{\"cmd\":\"ls\"}"},
        \\          {"type":"function_call_output","call_id":"call_A","output":"a.txt\nb.txt"},
        \\          {"type":"custom_tool_call_output","call_id":"call_B","output":[{"type":"input_text","text":"done"}]}]}
    ;

    pub const sample_request_facts =
        \\model_asked=gpt-6.2-sol
        \\stream=true
        \\effort=high
        \\speed=priority
        \\program.previous_reply=resp_0aa
        \\program.client_tag=thread-77
        \\max_output=8192
        \\tool_declared index=0 runs=program kind=function name=exec_command
        \\tool_declared index=1 runs=program kind=custom name=apply_patch
        \\tool_declared index=2 runs=provider kind=web_search name=
        \\program.tool_result id=call_A bytes=11
        \\program.tool_result id=call_B bytes=37
        \\program.messages=4
        \\tools=3
        \\
    ;

    pub const sample_reply =
        \\{"id":"resp_0bb","object":"response","status":"completed","model":"gpt-6.2-sol-2026-10-01",
        \\ "previous_response_id":"resp_0aa","service_tier":"priority",
        \\ "output":[{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"gAAAAABencrypted=="},
        \\           {"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Running."}]},
        \\           {"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"},
        \\           {"type":"custom_tool_call","id":"ctc_1","call_id":"call_D","name":"apply_patch","input":"*** Begin Patch\n*** End Patch"}],
        \\ "usage":{"input_tokens":12000,"input_tokens_details":{"cached_tokens":11000},"output_tokens":300,
        \\          "output_tokens_details":{"reasoning_tokens":120},"total_tokens":12300}}
    ;

    pub const sample_reply_facts =
        \\reply_id=resp_0bb
        \\stop=completed
        \\model_answered=gpt-6.2-sol-2026-10-01
        \\previous_reply=resp_0aa
        \\tier_answered=priority
        \\tool_call index=2 runs=program kind=function_call id=call_C name=exec_command
        \\tool_input index=2 {"cmd":"cargo test"}
        \\tool_call index=3 runs=program kind=custom_tool_call id=call_D name=apply_patch
        \\tool_input index=3 *** Begin Patch
        \\*** End Patch
        \\tokens.input=12000
        \\tokens.cache_read=11000
        \\tokens.output=300
        \\tokens.reasoning=120
        \\tokens.total=12300
        \\reasoning_bytes=18
        \\
    ;

    pub const sample_stream = [_][]const u8{
        \\{"type":"response.created","sequence_number":0,"response":{"id":"resp_0bb","object":"response","status":"in_progress","model":"gpt-6.2-sol-2026-10-01","previous_response_id":"resp_0aa","output":[],"usage":null}}
        ,
        \\{"type":"response.in_progress","sequence_number":1,"response":{"id":"resp_0bb","status":"in_progress","model":"gpt-6.2-sol-2026-10-01","output":[]}}
        ,
        \\{"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[]}}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"gAAAAABencrypted=="}}
        ,
        \\{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":""}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":"{\"cmd\":\"cargo"}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":" test\"}"}
        ,
        \\{"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":1,"arguments":"{\"cmd\":\"cargo test\"}"}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"}}
        ,
        \\{"type":"response.completed","response":{"id":"resp_0bb","status":"completed","model":"gpt-6.2-sol-2026-10-01","service_tier":"priority","output":[{"type":"reasoning","id":"rs_1","encrypted_content":"gAAAAABencrypted=="},{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"}],"usage":{"input_tokens":12000,"input_tokens_details":{"cached_tokens":11000},"output_tokens":300,"output_tokens_details":{"reasoning_tokens":120},"total_tokens":12300}}}
        ,
    };

    pub const sample_stream_facts =
        \\reply_id=resp_0bb
        \\model_answered=gpt-6.2-sol-2026-10-01
        \\previous_reply=resp_0aa
        \\tool_call index=1 runs=program kind=function_call id=call_C name=exec_command
        \\tool_input index=1 {"cmd":"cargo test"}
        \\stop=completed
        \\tier_answered=priority
        \\tokens.input=12000
        \\tokens.cache_read=11000
        \\tokens.output=300
        \\tokens.reasoning=120
        \\tokens.total=12300
        \\reasoning_bytes=18
        \\
    ;
};

/// OpenAI's Chat Completions.
pub const chat = struct {
    pub const sample_request =
        \\{"model":"gpt-6.1-terra","stream":true,"stream_options":{"include_usage":true},"reasoning_effort":"medium",
        \\ "service_tier":"flex","max_completion_tokens":4096,
        \\ "tools":[{"type":"function","function":{"name":"read_file","parameters":{"type":"object"}}}],
        \\ "messages":[{"role":"system","content":"You are Aider."},{"role":"user","content":"fix the bug"},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a.py\"}"}}]},
        \\  {"role":"tool","tool_call_id":"call_1","content":"print('hi')\n"}]}
    ;

    pub const sample_request_facts =
        \\model_asked=gpt-6.1-terra
        \\stream=true
        \\effort=medium
        \\speed=flex
        \\max_output=4096
        \\tool_declared index=0 runs=program kind=function name=read_file
        \\program.tool_result id=call_1 bytes=12
        \\program.messages=4
        \\tools=1
        \\
    ;

    pub const sample_reply =
        \\{"id":"chatcmpl-9x","object":"chat.completion","created":1764500000,"model":"gpt-6.1-terra-2026-09-12",
        \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
        \\   "tool_calls":[{"id":"call_2","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"b.py\"}"}},
        \\                 {"id":"call_3","type":"function","function":{"name":"run","arguments":"{}"}}]},
        \\   "finish_reason":"tool_calls"}],
        \\ "usage":{"prompt_tokens":900,"completion_tokens":40,"total_tokens":940,
        \\          "prompt_tokens_details":{"cached_tokens":768,"audio_tokens":0},"completion_tokens_details":{"reasoning_tokens":16}},
        \\ "service_tier":"flex","system_fingerprint":"fp_1"}
    ;

    pub const sample_reply_facts =
        \\reply_id=chatcmpl-9x
        \\model_answered=gpt-6.1-terra-2026-09-12
        \\tool_call index=0 runs=program kind=function id=call_2 name=read_file
        \\tool_input index=0 {"path":"b.py"}
        \\tool_call index=1 runs=program kind=function id=call_3 name=run
        \\tool_input index=1 {}
        \\stop=tool_calls
        \\tokens.input=900
        \\tokens.output=40
        \\tokens.total=940
        \\tokens.cache_read=768
        \\tokens.reasoning=16
        \\tier_answered=flex
        \\
    ;

    /// Two calls under way at once, their pieces interleaved.
    pub const sample_stream = [_][]const u8{
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","service_tier":"flex","choices":[{"index":0,"delta":{"role":"assistant","content":null},"finish_reason":null}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_2","type":"function","function":{"name":"read_file","arguments":""}}]},"finish_reason":null}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]},"finish_reason":null}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_3","type":"function","function":{"name":"run","arguments":"{"}}]},"finish_reason":null}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"b.py\"}"}},{"index":1,"function":{"arguments":"}"}}]},"finish_reason":null}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":null}
        ,
        \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[],"usage":{"prompt_tokens":900,"completion_tokens":40,"total_tokens":940,"prompt_tokens_details":{"cached_tokens":768},"completion_tokens_details":{"reasoning_tokens":16}}}
        ,
    };

    pub const sample_stream_facts =
        \\reply_id=chatcmpl-9x
        \\model_answered=gpt-6.1-terra-2026-09-12
        \\tier_answered=flex
        \\tool_call index=0 runs=program kind=function id=call_2 name=read_file
        \\tool_call index=1 runs=program kind=function id=call_3 name=run
        \\tool_input index=0 {"path":"b.py"}
        \\tool_input index=1 {}
        \\stop=tool_calls
        \\tokens.input=900
        \\tokens.output=40
        \\tokens.total=940
        \\tokens.cache_read=768
        \\tokens.reasoning=16
        \\
    ;
};

/// Google's generateContent.
pub const gemini = struct {
    pub const sample_request =
        \\{"contents":[{"role":"user","parts":[{"text":"what is in this folder?"}]},
        \\  {"role":"model","parts":[{"functionCall":{"name":"list_directory","args":{"path":"."}}}]},
        \\  {"role":"user","parts":[{"functionResponse":{"name":"list_directory","response":{"output":"a.txt"}}},
        \\                          {"functionResponse":{"id":"fc-2","name":"read_file","response":{"output":"hi"}}}]}],
        \\ "systemInstruction":{"parts":[{"text":"You are Gemini CLI."}]},
        \\ "tools":[{"functionDeclarations":[{"name":"list_directory"},{"name":"read_file"},{"name":"run_shell_command"}]}],
        \\ "generationConfig":{"temperature":0,"maxOutputTokens":65536,"thinkingConfig":{"includeThoughts":true,"thinkingBudget":8192,"thinkingLevel":"HIGH"}}}
    ;

    pub const sample_request_facts =
        \\program.tool_result id=list_directory bytes=18
        \\program.tool_result id=fc-2 bytes=15
        \\tool_declared index=0 runs=program kind= name=list_directory
        \\tool_declared index=1 runs=program kind= name=read_file
        \\tool_declared index=2 runs=program kind= name=run_shell_command
        \\max_output=65536
        \\thinking_budget=8192
        \\effort=HIGH
        \\program.messages=3
        \\tools=3
        \\
    ;

    pub const sample_reply =
        \\{"candidates":[{"content":{"role":"model","parts":[
        \\     {"thought":true,"text":"The user wants a listing."},
        \\     {"text":"Let me look.","thoughtSignature":"CiQB0e2Kb3"},
        \\     {"functionCall":{"name":"list_directory","args":{"path":".","depth":1}}},
        \\     {"functionCall":{"id":"fc-9","name":"read_file","args":{"path":"a.txt"}}}]},
        \\   "finishReason":"STOP","index":0}],
        \\ "usageMetadata":{"promptTokenCount":5000,"candidatesTokenCount":120,"totalTokenCount":5200,
        \\                  "cachedContentTokenCount":4096,"thoughtsTokenCount":80,"toolUsePromptTokenCount":12},
        \\ "modelVersion":"gemini-3.8-flash","responseId":"abc123"}
    ;

    pub const sample_reply_facts =
        \\tool_call index=0 runs=program kind=functionCall id= name=list_directory
        \\tool_input index=0 {"path":".","depth":1}
        \\tool_call index=1 runs=program kind=functionCall id=fc-9 name=read_file
        \\tool_input index=1 {"path":"a.txt"}
        \\stop=STOP
        \\tokens.input=5000
        \\tokens.output=120
        \\tokens.total=5200
        \\tokens.cache_read=4096
        \\tokens.reasoning=80
        \\tokens.tool_prompt=12
        \\model_answered=gemini-3.8-flash
        \\reply_id=abc123
        \\reasoning_bytes=35
        \\
    ;

    /// The same reply in three events, the code-assist way: each wrapped under `response`.
    pub const sample_stream = [_][]const u8{
        \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"The user wants a listing."}]},"index":0}],"usageMetadata":{"promptTokenCount":5000,"totalTokenCount":5000},"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
        ,
        \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"text":"Let me look.","thoughtSignature":"CiQB0e2Kb3"},{"functionCall":{"name":"list_directory","args":{"path":".","depth":1}}}]},"index":0}],"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
        ,
        \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"id":"fc-9","name":"read_file","args":{"path":"a.txt"}}}]},"finishReason":"STOP","index":0}],"usageMetadata":{"promptTokenCount":5000,"candidatesTokenCount":120,"totalTokenCount":5200,"cachedContentTokenCount":4096,"thoughtsTokenCount":80,"toolUsePromptTokenCount":12},"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
        ,
    };

    pub const sample_stream_facts =
        \\tokens.input=5000
        \\tokens.total=5000
        \\model_answered=gemini-3.8-flash
        \\reply_id=abc123
        \\tool_call index=0 runs=program kind=functionCall id= name=list_directory
        \\tool_input index=0 {"path":".","depth":1}
        \\tool_call index=1 runs=program kind=functionCall id=fc-9 name=read_file
        \\tool_input index=1 {"path":"a.txt"}
        \\stop=STOP
        \\tokens.input=5000
        \\tokens.output=120
        \\tokens.total=5200
        \\tokens.cache_read=4096
        \\tokens.reasoning=80
        \\tokens.tool_prompt=12
        \\reasoning_bytes=35
        \\
    ;
};

// ---------------------------------------------------------------------------------------------
// Each sample, read through `decoders.Body`
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const gpa = testing.allocator;
const Format = decoders.Format;
const Body = decoders.Body(trace.Lines);

fn feedPieces(b: *Body, doc: []const u8, rnd: ?std.Random) void {
    var at: usize = 0;
    while (at < doc.len) {
        const n = if (rnd) |r| @min(doc.len - at, 1 + r.uintLessThan(usize, 9)) else doc.len - at;
        b.plain(doc[at..][0..n]);
        at += n;
    }
}

/// What reading `docs` gives on `side`: one document as `.json`, or each a WebSocket message.
/// Returns the body, read and finished, for its counts; `out` holds its lines.
fn readSide(format: Format, side: decoders.Side, framing: decoders.Framing, docs: []const []const u8, rnd: ?std.Random, out: *std.ArrayList(u8)) !*Body {
    out.clearRetainingCapacity();
    var lines: trace.Lines = .{ .out = out, .gpa = gpa };
    defer lines.deinit();
    const b = try gpa.create(Body);
    errdefer gpa.destroy(b);
    try b.init(format, side, framing, &lines);
    for (docs) |doc| {
        feedPieces(b, doc, rnd);
        switch (framing) {
            .messages => b.endDocument(),
            .json, .events => {},
        }
    }
    b.finish();
    try testing.expect(!lines.failed);
    return b;
}

fn expectReads(format: Format, side: decoders.Side, framing: decoders.Framing, docs: []const []const u8, rnd: ?std.Random, want: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const b = try readSide(format, side, framing, docs, rnd, &out);
    defer gpa.destroy(b);
    try testing.expectEqualStrings(want, out.items);
}

/// Each format's request, whole and in pieces, and its reply read whole and as a stream of
/// WebSocket messages, in pieces.
fn expectSamples(format: Format, comptime s: type, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    for (0..100) |round| {
        const rnd = if (round == 0) null else prng.random();
        try expectReads(format, .request, .json, &.{s.sample_request}, rnd, s.sample_request_facts);
        try expectReads(format, .reply, .json, &.{s.sample_reply}, rnd, s.sample_reply_facts);
        try expectReads(format, .reply, .messages, &s.sample_stream, rnd, s.sample_stream_facts);
    }
}

test "Anthropic's sample: a request's facts, and a reply read whole and as a stream, in pieces" {
    try expectSamples(.anthropic_messages, anthropic, 31);
}

test "OpenAI Responses' sample: a request's facts, and a reply read whole and as a stream, in pieces" {
    try expectSamples(.openai_responses, responses, 41);
}

test "OpenAI Chat Completions' sample: a request's facts, and a stream whose two calls arrive interleaved" {
    try expectSamples(.openai_chat, chat, 51);
}

test "Google's sample: a request's facts, a reply, a stream, and one array that grows" {
    try expectSamples(.gemini, gemini, 61);
    // Without `alt=sse`, the stream is one JSON array of the same objects.
    var prng = std.Random.DefaultPrng.init(62);
    var array: std.ArrayList(u8) = .empty;
    defer array.deinit(gpa);
    try array.append(gpa, '[');
    for (gemini.sample_stream, 0..) |doc, i| {
        if (i > 0) try array.appendSlice(gpa, ",\n");
        try array.appendSlice(gpa, doc);
    }
    try array.append(gpa, ']');
    for (0..100) |round| {
        try expectReads(.gemini, .reply, .json, &.{array.items}, if (round == 0) null else prng.random(), gemini.sample_stream_facts);
    }
}

test "the model a Google path names" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "/v1beta/models/gemini-3-pro:streamGenerateContent", "gemini-3-pro" },
        .{ "/v1/projects/p/locations/us/publishers/google/models/gemini-3.8-flash:generateContent", "gemini-3.8-flash" },
        .{ "/v1internal:streamGenerateContent", null },
        .{ "/v1beta/models/:generateContent", null },
    };
    for (cases) |c| {
        const r = decoders.route(c[0]) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Format.gemini, r.format);
        if (c[1]) |want| {
            try testing.expectEqualStrings(want, r.model orelse return error.TestUnexpectedResult);
        } else try testing.expectEqual(@as(?[]const u8, null), r.model);
    }
}

test "an Anthropic error reply, a key that comes twice, and an event that is not JSON" {
    try expectReads(.anthropic_messages, .reply, .json, &.{"{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}"}, null, "failure=rate_limit_error\n");
    try expectReads(.anthropic_messages, .request, .json, &.{"{\"model\":\"cheap\",\"mod\\u0065l\":\"dear\",\"messages\":[]}"}, null, "model_asked=cheap\ntwice=model\nmodel_asked=dear\nprogram.messages=0\ntools=0\n");
    // One event that is not JSON is refused, and the next is read.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const b = try readSide(.anthropic_messages, .reply, .messages, &.{
        "{\"type\":\"message_delta\",oops",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}",
    }, null, &out);
    defer gpa.destroy(b);
    try testing.expectEqualStrings("stop=end_turn\ntokens.output=7\n", out.items);
    try testing.expectEqual(decoders.ReplyRead{ .documents = 2, .unread = 1, .lone_halves = 0 }, b.reply());
}

test "a Responses WebSocket message that is no request gives nothing, and the next request is read" {
    try expectReads(.openai_responses, .request, .messages, &.{
        responses.sample_request,
        "{\"type\":\"response.cancel\",\"response_id\":\"resp_1\"}",
        "{\"type\":\"response.create\",\"model\":\"gpt-6.2-sol\",\"previous_response_id\":\"resp_9\",\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"ok\"}]}",
    }, null, responses.sample_request_facts ++ "model_asked=gpt-6.2-sol\nprogram.previous_reply=resp_9\nprogram.tool_result id=c1 bytes=2\nprogram.messages=1\ntools=0\n");
}
