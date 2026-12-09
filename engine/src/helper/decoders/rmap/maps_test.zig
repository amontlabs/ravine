//! What the shipped reading maps write where the hand-written decoders they replaced said nothing
//! or too little:
//!
//! - the WebSocket messages of OpenAI's Responses that steer a response under way
//!   (`response.steer`, answered by `response.steer.accepted` or `response.steer.failed`).
//!   `parity_test.zig` shows the decoder the map replaced read them the same; these tests say what
//!   the map writes;
//! - a block or an item of a reply, of Anthropic's Messages or OpenAI's Responses, whose type is
//!   written twice or is no string: its kind is unclear, and it is told as a call of a kind no one
//!   knows rather than hidden, or taken by its last or its joined value; and so is one whose type
//!   is longer than the 64 bytes kept, while a long type kept whole that names no call is none.

const std = @import("std");
const facts = @import("../facts.zig");
const lockstep = @import("lockstep.zig");
const providers = @import("providers.zig");
const compiler = @import("compiler.zig");
const body = @import("body.zig");

const testing = std.testing;
const gpa = testing.allocator;

/// What the map of `format` writes of WebSocket messages `docs` on `side`, as `lockstep.Log`
/// writes it.
fn readMessages(format: facts.Format, side: facts.Side, docs: []const []const u8) ![]u8 {
    const set = try gpa.create(providers.Set);
    defer gpa.destroy(set);
    var which: usize = 0;
    var diag: compiler.Diag = .{};
    try set.load(&which, &diag);
    var reading: lockstep.Log = .{ .gpa = gpa };
    errdefer reading.deinit();
    const b = try gpa.create(body.Body(lockstep.Log));
    defer gpa.destroy(b);
    try b.init(set.of(format), side, .messages, &reading);
    for (docs) |doc| {
        b.plain(doc);
        b.endDocument();
    }
    b.finish();
    reading.close();
    try testing.expect(!reading.failed);
    return reading.out.toOwnedSlice(gpa);
}

test "a response.steer message is read as the program's account, with no count of tools" {
    const got = try readMessages(.openai_responses, .request, &.{
        \\{"type":"response.create","model":"gpt-6","input":[{"type":"message","role":"user","content":"hi"}]}
        ,
        \\{"type":"response.steer","previous_response_id":"resp_1","input":[{"type":"message","role":"user","content":"use tabs"},{"type":"function_call_output","call_id":"call_1","output":"done"}]}
        ,
        // Another type of message is no request, as before.
        \\{"type":"response.cancel","response_id":"resp_1"}
        ,
    });
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\model_asked=gpt-6
        \\program.messages=1
        \\tools=0
        \\program.previous_reply=resp_1
        \\program.tool_result id=call_1 bytes=4
        \\program.messages=2
        \\
    , got);
}

test "a tool in a response.steer message is still told, so a rule on it holds" {
    const got = try readMessages(.openai_responses, .request, &.{
        \\{"type":"response.steer","previous_response_id":"resp_1","input":[],"tools":[{"type":"web_search"}]}
        ,
    });
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\program.previous_reply=resp_1
        \\tool_declared index=0 runs=provider kind=web_search name=
        \\program.messages=0
        \\
    , got);
}

test "a type written twice, in either order, is no steer: the message is read with its count of tools" {
    const got = try readMessages(.openai_responses, .request, &.{
        \\{"type":"response.create","type":"response.steer","input":[{"type":"message"}],"tools":[{"type":"web_search"}]}
        ,
        \\{"type":"response.steer","type":"response.create","input":[{"type":"message"}],"tools":[{"type":"web_search"}]}
        ,
        \\{"type":"response.steer","type":"response.cancel","input":[{"type":"message"}]}
        ,
    });
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\twice=type
        \\tool_declared index=0 runs=provider kind=web_search name=
        \\program.messages=1
        \\tools=1
        \\twice=type
        \\tool_declared index=0 runs=provider kind=web_search name=
        \\program.messages=1
        \\tools=1
        \\twice=type
        \\program.messages=1
        \\tools=0
        \\
    , got);
}

test "a steer under an envelope, or a type that is no string, is no steer" {
    const got = try readMessages(.openai_responses, .request, &.{
        \\{"response":{"type":"response.steer","input":[{"type":"message"}]}}
        ,
        \\{"type":["response.steer"],"input":[]}
        ,
    });
    defer gpa.free(got);
    // The first message is read as a request nested under `response`, whose root names no type.
    try testing.expectEqualStrings(
        \\program.messages=1
        \\tools=0
        \\program.messages=0
        \\tools=0
        \\
    , got);
}

test "the answers to a steer are no outcome of the response, which is read as before" {
    const got = try readMessages(.openai_responses, .reply, &.{
        \\{"type":"response.created","response":{"id":"resp_2","object":"response","status":"in_progress","model":"gpt-6-2026-10-01","output":[]}}
        ,
        \\{"type":"response.steer.accepted","response_id":"resp_2","id":"steer_1","model":"other","status":"accepted"}
        ,
        \\{"type":"response.steer.failed","response_id":"resp_2","error":{"code":"steer_not_allowed","type":"invalid_request_error","message":"no"}}
        ,
        \\{"type":"response.completed","response":{"id":"resp_2","object":"response","status":"completed","model":"gpt-6-2026-10-01","output":[],"usage":{"input_tokens":5,"output_tokens":2,"total_tokens":7}}}
        ,
    });
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\reply_id=resp_2
        \\model_answered=gpt-6-2026-10-01
        \\stop=completed
        \\tokens.input=5
        \\tokens.output=2
        \\tokens.total=7
        \\
    , got);
}

test "an Anthropic block that opens a call with its type written twice, in either order, is a call of a kind no one knows" {
    for ([_][]const u8{ "\"type\":\"tool_use\",\"type\":\"text\"", "\"type\":\"text\",\"type\":\"tool_use\"" }) |types| {
        var start: std.ArrayList(u8) = .empty;
        defer start.deinit(gpa);
        try start.print(gpa, "{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{{s},\"id\":\"toolu_1\",\"name\":\"bash\",\"input\":{{}}}}}}", .{types});
        const got = try readMessages(.anthropic_messages, .reply, &.{
            start.items,
            \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"rm\"}"}}
            ,
            \\{"type":"content_block_stop","index":0}
            ,
        });
        defer gpa.free(got);
        try testing.expectEqualStrings(
            \\twice=type
            \\tool_call index=0 runs=unknown kind= id=toolu_1 name=bash
            \\tool_input 0:{"command":"rm"}
            \\tool_call_end 0
            \\
        , got);
    }
}

test "an Anthropic block of a reply read whole, its type twice or no string, is a call of a kind no one knows" {
    const got = try readMessages(.anthropic_messages, .reply, &.{
        \\{"content":[{"type":"tool_use","type":"text","id":"toolu_2","name":"bash"},{"type":7,"id":"toolu_3","name":"bash"},{"type":"text","text":"hi"}],"stop_reason":"tool_use"}
        ,
    });
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\twice=type
        \\tool_call index=0 runs=unknown kind= id=toolu_2 name=bash
        \\tool_call_end 0
        \\tool_call index=1 runs=unknown kind= id=toolu_3 name=bash
        \\tool_call_end 1
        \\stop=tool_use
        \\
    , got);
}

test "a Responses item whose type is written twice or is no string is a call of a kind no one knows" {
    const whole = try readMessages(.openai_responses, .reply, &.{
        \\{"output":[{"type":"function_call","type":"message","call_id":"call_1","name":"shell"},{"type":"message","content":[]}],"status":"completed"}
        ,
    });
    defer gpa.free(whole);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=unknown kind= id=call_1 name=shell
        \\tool_call_end 0
        \\stop=completed
        \\
    , whole);
    const stream = try readMessages(.openai_responses, .reply, &.{
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","type":"message","call_id":"call_1","name":"shell"}}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":7,"call_id":"call_2","name":"shell"}}
        ,
        \\{"type":"response.output_item.done","output_index":2,"item":{"type":"message","content":[]}}
        ,
    });
    defer gpa.free(stream);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=unknown kind= id=call_1 name=shell
        \\tool_call_end 0
        \\tool_call index=1 runs=unknown kind= id=call_2 name=shell
        \\tool_call_end 1
        \\
    , stream);
}

test "an Anthropic block whose type is longer than is kept is a call of a kind no one knows, and a long type that is no call is still none" {
    const long_type = "a_block_type_longer_than_sixty_four_bytes_that_ends_as_no_call_known_tool_use";
    comptime std.debug.assert(long_type.len > 64);
    const whole = try readMessages(.anthropic_messages, .reply, &.{
        "{\"content\":[{\"type\":\"" ++ long_type ++ "\",\"id\":\"toolu_4\",\"name\":\"x\"},{\"type\":\"text_editor_code_execution_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":{}}],\"stop_reason\":\"end_turn\"}",
    });
    defer gpa.free(whole);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=unknown kind= id=toolu_4 name=x
        \\tool_call_end 0
        \\stop=end_turn
        \\
    , whole);
    const stream = try readMessages(.anthropic_messages, .reply, &.{
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"" ++ long_type ++ "\",\"id\":\"toolu_5\",\"name\":\"y\"}}",
        \\{"type":"content_block_stop","index":0}
        ,
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text_editor_code_execution_tool_result","tool_use_id":"srvtoolu_1","content":{}}}
        ,
        \\{"type":"content_block_stop","index":1}
        ,
    });
    defer gpa.free(stream);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=unknown kind= id=toolu_5 name=y
        \\tool_call_end 0
        \\
    , stream);
}

test "a Responses item whose type is longer than is kept is a call of a kind no one knows, and a root output beside an event's item never writes the item's type" {
    const long_type = "an_output_item_type_longer_than_sixty_four_bytes_that_no_reader_knows_call";
    comptime std.debug.assert(long_type.len > 64);
    const whole = try readMessages(.openai_responses, .reply, &.{
        "{\"output\":[{\"type\":\"" ++ long_type ++ "\",\"call_id\":\"call_7\",\"name\":\"z\"},{\"type\":\"code_interpreter_call_output_of_forty_bytes\",\"id\":\"o_1\"}],\"status\":\"completed\"}",
    });
    defer gpa.free(whole);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=unknown kind= id=call_7 name=z
        \\tool_call_end 0
        \\stop=completed
        \\
    , whole);
    // The event's item is a function call; a root `output` read before the event's type does
    // not make its type unclear.
    const stream = try readMessages(.openai_responses, .reply, &.{
        \\{"output":[{"type":"message","content":[]}],"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_8","name":"shell"}}
        ,
    });
    defer gpa.free(stream);
    try testing.expectEqualStrings(
        \\tool_call index=0 runs=program kind=function_call id=call_8 name=shell
        \\tool_call_end 0
        \\
    , stream);
}
