//! What the shipped reading maps read where the hand-written decoders they replace read nothing,
//! so that the lockstep of `parity_test.zig` cannot show it: OpenAI's WebSocket messages that
//! steer a response under way (`response.steer`, answered by `response.steer.accepted` or
//! `response.steer.failed`).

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

test "a type written twice is no steer, and a steer under an envelope is no steer" {
    const got = try readMessages(.openai_responses, .request, &.{
        \\{"type":"response.steer","type":"response.cancel","input":[{"type":"message"}]}
        ,
        \\{"response":{"type":"response.steer","input":[{"type":"message"}]}}
        ,
    });
    defer gpa.free(got);
    // The second message is read as a request nested under `response`, whose root names no type.
    try testing.expectEqualStrings(
        \\program.messages=1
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
