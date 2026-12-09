//! Every reader of the decoders, as a fuzz target (`fuzz-untrusted-parsers`): the JSON
//! tokenizer, the four shipped reading maps on both sides of a call, the event reader under them,
//! the reading-map compiler, compiled maps broken at random, the wire readers, and the reader's
//! view of escaped text. A target takes any bytes without a crash, a hang or a broken
//! assertion, and checks what it reads against something else: Zig's own JSON scanner, or the
//! same reader fed the same bytes in other pieces. `zig build test` runs each on its corpus;
//! `zig build test-decoders --fuzz` fuzzes them where the system supports it.
//!
//! Who runs each tool a request turns on is a rule that must hold on every path, so it has a
//! model-based test of its own: random lists of tools, written in every spelling the formats
//! allow, are read one tool more at a time and checked against a reference model after every
//! step.
//!
//! Tests planted with a broken reader show the targets catch it (`check-must-catch-a-fault`).
//!
//! An input is two slices: the bytes under test, and eight bytes that decide how they are cut
//! into pieces and which variant runs.

const std = @import("std");
const decoders = @import("decoders.zig");
const trace = @import("trace.zig");
const json = decoders.json;
const sse = decoders.sse;
const unescape = decoders.unescape;
const anthropic = decoders.samples.anthropic;
const responses = decoders.samples.responses;
const chat = decoders.samples.chat;
const gemini = decoders.samples.gemini;
const Format = decoders.Format;
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;

const Input = struct {
    data: []const u8,
    knob: u64,
};

fn take(smith: *Smith, buf: []u8) Input {
    const n = smith.sliceWithHash(buf, 0x5101);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5102);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

/// A corpus entry as `take` reads it.
fn entry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try gpa.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(gpa, out);
}

fn freeCorpus(list: *std.ArrayList([]const u8)) void {
    for (list.items) |e| gpa.free(e);
    list.deinit(gpa);
}

/// Every seed, once for each of the 16 variants the knob's high bits pick.
fn corpusOf(list: *std.ArrayList([]const u8), seeds: []const []const u8) error{OutOfMemory}!void {
    for (seeds, 0..) |seed, i| {
        for (0..16) |variant| {
            const knob = (@as(u64, variant) << 56) | ((0x9E3779B97F4A7C15 *% @as(u64, i + 1)) & 0x00FF_FFFF_FFFF_FFFF);
            try entry(list, seed, knob);
        }
    }
}

/// The next piece's size: 1 to `max`, and now and then the whole rest.
fn piece(r: std.Random, left: usize, max: usize) usize {
    if (r.uintLessThan(u8, 16) == 0) return left;
    return @min(left, 1 + r.uintLessThan(usize, max));
}

/// How bytes reach a reader: the real way, or broken on purpose by a planted test.
const Feed = *const fn (body: *Body, bytes: []const u8) void;

fn feedAsTheyCome(body: *Body, bytes: []const u8) void {
    body.plain(bytes);
}

// ---------------------------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------------------------

/// Whether `data` holds a `\u` escape of a UTF-16 half (`\uD800` to `\uDFFF`, either case).
fn hasSurrogateEscape(data: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, data, i, "\\u")) |at| : (i = at + 1) {
        if (at + 4 > data.len) return false;
        const a = std.ascii.toLower(data[at + 2]);
        const b = std.ascii.toLower(data[at + 3]);
        if (a == 'd' and ((b >= '8' and b <= '9') or (b >= 'a' and b <= 'f'))) return true;
    }
    return false;
}

fn checkJson(data: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    var theirs: std.ArrayList(u8) = .empty;
    defer theirs.deinit(gpa);

    const mine: ?json.Error = if (trace.traceOf(gpa, data, null, 0, &whole)) |_| null else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax, error.TooDeep, error.NumberTooLong => |e| e,
    };
    // Read in pieces, a document gives the same events, or the same refusal.
    const cut: ?json.Error = if (trace.traceOf(gpa, data, prng.random(), 7, &pieces)) |_| null else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax, error.TooDeep, error.NumberTooLong => |e| e,
    };
    try testing.expectEqual(mine, cut);
    // Zig's own scanner reads the same document the same way.
    const std_ok = try trace.stdTrace(gpa, data, &theirs);
    if (mine) |err| {
        // The scanner has no limit of depth or of a number's length; this tokenizer has both.
        if (std_ok) switch (err) {
            error.TooDeep, error.NumberTooLong => {},
            error.Syntax => return error.RefusedWhatTheScannerReads,
        };
    } else {
        try testing.expectEqualStrings(whole.items, pieces.items);
        if (std_ok) {
            try testing.expectEqualStrings(theirs.items, whole.items);
        } else {
            // The two differences kept on purpose, both read the way the hosts' readers read
            // them, and refused by the scanner: bytes that are not UTF-8 pass here as they are,
            // and a UTF-16 half alone is read as U+FFFD.
            try testing.expect(!std.unicode.utf8ValidateSlice(data) or hasSurrogateEscape(data));
        }
    }
}

fn fuzzJson(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkJson(in.data, in.knob);
}

const json_seeds = [_][]const u8{
    "{\"a\":[1,2,{\"b\":null}],\"c\":\"x\\ny\\u00e9\\ud83d\\ude00\",\"d\":-1.5e-7,\"\":{}}",
    "[[[[[[[[[[[[[[[[\"deep\"]]]]]]]]]]]]]]]]",
    "  [ true , false , null , 0 , -0 , 1E+2 ]  ",
    "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"",
    "{\"k\":\"\xc3\xa9\xf0\x9f\x98\x80\"}",
    "{\"s\":\"\\ud800\",\"t\":\"\\udc00\\ud83d\\ude00\\ud83dx\"}",
    "{\"a\":1}{",
};

test "fuzz: json" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &json_seeds);
    try testing.fuzz({}, fuzzJson, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// The four formats
// ---------------------------------------------------------------------------------------------

const Lines = trace.Lines;
const Body = decoders.Body(Lines);

/// What a body read gave, besides its facts.
const Outcome = struct {
    reply: decoders.ReplyRead,
    request: decoders.Unreadable!decoders.RequestRead,
};

fn runBody(format: Format, side: decoders.Side, framing: decoders.Framing, data: []const u8, r: ?std.Random, feed: Feed, out: *std.ArrayList(u8)) anyerror!Outcome {
    out.clearRetainingCapacity();
    var lines: Lines = .{ .out = out, .gpa = gpa };
    defer lines.deinit();
    const body = try gpa.create(Body);
    defer gpa.destroy(body);
    try body.init(format, side, framing, &lines);
    var at: usize = 0;
    while (at < data.len) {
        const n = if (r) |x| piece(x, data.len - at, 9) else data.len - at;
        feed(body, data[at..][0..n]);
        at += n;
    }
    body.finish();
    if (lines.failed) return error.OutOfMemory;
    return .{ .reply = body.reply(), .request = body.request() };
}

fn checkFormats(data: []const u8, knob: u64, feed: Feed) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    const format: Format = switch ((knob >> 56) & 3) {
        0 => .anthropic_messages,
        1 => .openai_responses,
        2 => .openai_chat,
        else => .gemini,
    };
    const side: decoders.Side = if ((knob >> 58) & 1 == 0) .request else .reply;
    const events = (knob >> 59) & 1 == 1;
    const framing: decoders.Framing = switch (side) {
        .request => .json,
        .reply => if (events) .events else .json,
    };
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    const a = try runBody(format, side, framing, data, null, feedAsTheyCome, &whole);
    const b = try runBody(format, side, framing, data, prng.random(), feed, &pieces);
    // The facts, what could not be read and the verdict on a request do not depend on how the
    // bytes were cut.
    try testing.expectEqualStrings(whole.items, pieces.items);
    try testing.expectEqual(a.reply, b.reply);
    if (a.request) |x| {
        const y = b.request catch return error.VerdictDependsOnPieces;
        try testing.expectEqual(x, y);
        // A request read cleanly had no document it could not read.
        try testing.expectEqual(@as(u64, 0), a.reply.unread);
    } else |err| {
        try testing.expectError(err, b.request);
    }
    // What comes out is never more than what went in, with the lines each fact takes.
    try testing.expect(a.reply.documents <= data.len);
}

fn fuzzFormats(_: void, smith: *Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const in = take(smith, &buf);
    try checkFormats(in.data, in.knob, feedAsTheyCome);
}

pub const format_seeds = [_][]const u8{
    anthropic.sample_request,
    anthropic.sample_reply,
    responses.sample_request,
    responses.sample_reply,
    chat.sample_request,
    chat.sample_reply,
    gemini.sample_request,
    gemini.sample_reply,
    "data: " ++ anthropic.sample_stream[0] ++ "\n\ndata: " ++ anthropic.sample_stream[9] ++ "\n\ndata: " ++ anthropic.sample_stream[12] ++ "\n\ndata: " ++ anthropic.sample_stream[13] ++ "\n\ndata: " ++ anthropic.sample_stream[14] ++ "\n\n",
    "data: " ++ responses.sample_stream[0] ++ "\n\ndata: " ++ responses.sample_stream[8] ++ "\n\ndata: " ++ responses.sample_stream[9] ++ "\n\n",
    "data: " ++ chat.sample_stream[1] ++ "\n\ndata: " ++ chat.sample_stream[3] ++ "\n\ndata: " ++ chat.sample_stream[4] ++ "\n\ndata: " ++ chat.sample_stream[5] ++ "\n\ndata: [DONE]\n\n",
    "data: " ++ gemini.sample_stream[1] ++ "\r\n\r\ndata: " ++ gemini.sample_stream[2] ++ "\r\n\r\n",
    "{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\"},{\"typ\\u0065\":\"custom\",\"type\":\"x\"}],\"mcp_servers\":[{\"name\":\"s\"}]}",
    "{\"contents\":[],\"tools\":[{\"googleSearch\":{},\"functionDeclarations\":[{\"name\":\"f\"}]},{\"newKind\":1}]}",
    "{\"model\":\"sonar-pro\",\"plugins\":[{\"id\":\"web\"}],\"messages\":[]}",
    "{\"model\":\"m\",\"prompt\":{\"id\":\"p\"},\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_auto\"}}]}",
    "{\"contents\":[],\"cachedContent\":\"cachedContents/x\"}",
    "{\"model\":\"m\",\"web_search_options\":{},\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"f\"}}]}",
    "{\"system\":\"\\ud800\",\"model\":\"m\",\"messages\":[{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"\\udc00\"}]}]}",
};

test "fuzz: formats" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &format_seeds);
    try testing.fuzz({}, fuzzFormats, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------------------------

const Tape = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    pub fn data(t: *Tape, bytes: []const u8) void {
        t.out.appendSlice(gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => t.failed = true,
        };
    }
    pub fn dispatch(t: *Tape) void {
        t.out.append(gpa, 0) catch |err| switch (err) {
            error.OutOfMemory => t.failed = true,
        };
    }
};

fn checkEvents(data: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    var whole: Tape = .{};
    defer whole.out.deinit(gpa);
    var pieces: Tape = .{};
    defer pieces.out.deinit(gpa);
    var a: sse.Reader = .{};
    a.feed(data, &whole);
    var b: sse.Reader = .{};
    var at: usize = 0;
    while (at < data.len) {
        const n = piece(prng.random(), data.len - at, 5);
        b.feed(data[at..][0..n], &pieces);
        at += n;
    }
    if (whole.failed or pieces.failed) return error.OutOfMemory;
    try testing.expectEqualSlices(u8, whole.out.items, pieces.out.items);
    // Data never grows: what comes out is no longer than what went in.
    try testing.expect(whole.out.items.len <= data.len + 1);
}

fn fuzzEvents(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkEvents(in.data, in.knob);
}

const event_seeds = [_][]const u8{
    "event: a\ndata: {\"x\":1}\n\ndata: one\ndata: two\n\n: comment\r\ndata: crlf\r\n\r\n",
    "\xEF\xBB\xBFdata: after a mark\n\nid: 1\nretry: 5\ndata\n\ndata:no space\r\rdata: [DONE]\n\n",
    "\xEF\xBBdata: x\n\n\xEF\xBB\xBFdata: y\n\n",
};

test "fuzz: events" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &event_seeds);
    try testing.fuzz({}, fuzzEvents, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// The reader's view of escaped text
// ---------------------------------------------------------------------------------------------

const ViewByte = struct { b: u8, from: u64, to: u64, escaped: bool };

/// A sink that takes the view byte by byte.
const Bytes = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Bytes, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(gpa, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
};

/// A sink that also takes runs, as the boundary's own sinks do.
const Runs = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Runs, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(gpa, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
    pub fn viewRun(s: *Runs, run: []const u8, from: u64, dropped: bool) void {
        for (run, 0..) |b, k| s.view(b, from + k, from + k + 1, dropped and k == 0);
    }
};

fn viewInPieces(comptime Sink: type, text: []const u8, nest: bool, rnd: ?std.Random) anyerror!std.ArrayList(ViewByte) {
    var sink: Sink = .{};
    var u: unescape.Unescaper = .{ .opts = .{ .nest = nest } };
    var at: usize = 0;
    while (at < text.len) {
        const n = if (rnd) |r| @min(text.len - at, 1 + r.uintLessThan(usize, 9)) else text.len;
        u.feed(text[at..][0..n], &sink);
        at += n;
    }
    u.finish(&sink);
    if (sink.failed) {
        sink.out.deinit(gpa);
        return error.OutOfMemory;
    }
    return sink.out;
}

fn checkView(text: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    for ([_]bool{ false, true }) |nest| {
        var whole = try viewInPieces(Bytes, text, nest, null);
        defer whole.deinit(gpa);
        var pieces = try viewInPieces(Runs, text, nest, prng.random());
        defer pieces.deinit(gpa);
        try testing.expectEqualSlices(ViewByte, whole.items, pieces.items);
        // Each byte names text no longer than the bound, in order: the bytes of one escape
        // name the same text, and the next byte starts where they end.
        for (whole.items, 0..) |v, i| {
            try testing.expect(v.to > v.from and v.to - v.from <= unescape.Unescaper.text_per_byte);
            if (i > 0) {
                const p = whole.items[i - 1];
                try testing.expect((v.from == p.from and v.to == p.to) or v.from >= p.to);
            }
        }
    }
}

fn fuzzView(_: void, smith: *Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const in = take(smith, &buf);
    try checkView(in.data, in.knob);
}

const view_seeds = [_][]const u8{
    "a%5C%2Fb %5Cu002Bc a\\u00252Fb a%25252Fb a&amp;#x2F;b %26%2347%3Bc",
    "a&#x000000002F;b&#0000000043;c a&#43b&#x2F;c&#61 a&sol;b&plus;c&equals;d",
    "\xff\xfek\x00e\x00y\x00=\x00a\x00/\x00b\x00 data: x\r\ndata: y\n\\n\\r",
};

test "fuzz: the view of escaped text" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &view_seeds);
    try testing.fuzz({}, fuzzView, .{ .corpus = corpus.items });
}

test "the view is the same in any pieces and through either sink, on random text of escapes" {
    // Wave 5's bounded fuzzing of the view, kept as a test.
    const alphabet = "%%%\\\\\\&&&#;xXuU0123456789abcdefABCDEF/+=nrtd:a s\r\n\x00lgtamp";
    var prng = std.Random.DefaultPrng.init(20261202);
    const rnd = prng.random();
    var text: [240]u8 = undefined;
    for (0..2_000) |i| {
        const len = 1 + rnd.uintLessThan(usize, text.len);
        for (text[0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        try checkView(text[0..len], i);
    }
}

// ---------------------------------------------------------------------------------------------
// Who runs each tool: a model-based test
// ---------------------------------------------------------------------------------------------

/// A tool as a request writes it, and what a reader must count of it.
const Written = struct { text: []const u8, count: decoders.Count };

const anthropic_tools = [_]Written{
    .{ .text = "{\"name\":\"t\",\"input_schema\":{\"type\":\"object\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"name\":\"t\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"bash_20250124\",\"name\":\"bash\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"text_edit\\u006fr_20250728\",\"name\":\"e\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"web_fetch_20250910\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"code_execution_20250825\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"typ\\u0065\":\"web_search_20250305\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"custom\",\"type\":\"web_search_20250305\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"bash_2025x\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":7}", .count = .{ .unknown = 1 } },
    .{ .text = "\"web_search\"", .count = .{ .unknown = 1 } },
};
const responses_tools = [_]Written{
    .{ .text = "{\"type\":\"function\",\"name\":\"f\",\"parameters\":{\"type\":\"object\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"name\":\"c\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"local_shell\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"shell\",\"environment\":{\"type\":\"local\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"environment\":{\"type\":\"container_auto\"},\"type\":\"shell\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"shell\",\"environment\":{}}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"web_search\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"web_se\\u0061rch_preview\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"mcp\",\"server_label\":\"s\",\"server_url\":\"https://s\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"file_search\",\"vector_store_ids\":[]}", .count = .{ .provider = 1 } },
    .{ .text = "{\"name\":\"no_type\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"functions\"}", .count = .{ .unknown = 1 } },
};
const chat_tools = [_]Written{
    .{ .text = "{\"type\":\"function\",\"function\":{\"name\":\"f\",\"parameters\":{\"type\":\"object\"}}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"custom\":{\"name\":\"c\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"web_search\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"function\":{\"name\":\"f\"}}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"function\",\"type\":\"function\"}", .count = .{ .unknown = 1 } },
};
const gemini_tools = [_]Written{
    .{ .text = "{\"functionDeclarations\":[{\"name\":\"a\"}]}", .count = .{ .program = 1 } },
    .{ .text = "{\"function_declarations\":[{\"name\":\"a\"},{\"name\":\"b\"}]}", .count = .{ .program = 2 } },
    .{ .text = "{\"googleSearch\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"google_search\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"urlContext\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"g\\u006fogleSearch\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"codeExecution\":{},\"functionDeclarations\":[]}", .count = .{ .provider = 1 } },
    .{ .text = "{\"newThing\":{}}", .count = .{ .unknown = 1 } },
    .{ .text = "\"googleSearch\"", .count = .{ .unknown = 1 } },
};

fn writtenOf(format: Format) []const Written {
    return switch (format) {
        .anthropic_messages => &anthropic_tools,
        .openai_responses => &responses_tools,
        .openai_chat => &chat_tools,
        .gemini => &gemini_tools,
    };
}

/// The reference model: what a request with these tools turns on, counted by who runs them.
fn modelCount(list: []const Written) decoders.Count {
    var c: decoders.Count = .{};
    for (list) |w| {
        c.program += w.count.program;
        c.provider += w.count.provider;
        c.unknown += w.count.unknown;
    }
    return c;
}

/// Writes a request in `format` holding `list`, the tools split at `split` between two `tools`
/// keys of one object, as a reader that takes the last key would not see the first.
fn writeRequest(format: Format, list: []const Written, split: usize, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    const head = switch (format) {
        .anthropic_messages => "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]",
        .openai_responses => "{\"model\":\"m\",\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":\"hi\"}]",
        .openai_chat => "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]",
        .gemini => "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}]",
    };
    try out.appendSlice(gpa, head);
    const parts = [2][]const Written{ list[0..split], list[split..] };
    for (parts) |part| {
        try out.appendSlice(gpa, ",\"tools\":[");
        for (part, 0..) |w, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, w.text);
        }
        try out.append(gpa, ']');
    }
    try out.append(gpa, '}');
}

/// How a request's tools are counted: by the decoders, or broken on purpose by a planted test.
const CountTools = *const fn (format: Format, request: []const u8, rnd: std.Random) anyerror!decoders.Count;

fn countByDecoder(format: Format, request: []const u8, rnd: std.Random) anyerror!decoders.Count {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const outcome = try runBody(format, .request, .json, request, rnd, feedAsTheyCome, &out);
    const read = try outcome.request;
    // Each tool is told as a fact, as many as are counted.
    var told: u64 = 0;
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "tool_declared ")) told += 1;
    }
    try testing.expectEqual(read.tools.total(), told);
    return read.tools;
}

/// Random lists of tools, each read one tool more at a time, in random pieces, and checked
/// against the model after every step.
fn checkTools(seed: u64, rounds: usize, count: CountTools) anyerror!void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(gpa);
    var list: [10]Written = undefined;
    for (0..rounds) |_| {
        const format: Format = switch (rnd.uintLessThan(u8, 4)) {
            0 => .anthropic_messages,
            1 => .openai_responses,
            2 => .openai_chat,
            else => .gemini,
        };
        const written = writtenOf(format);
        const n = rnd.uintAtMost(usize, list.len);
        for (list[0..n]) |*w| w.* = written[rnd.uintLessThan(usize, written.len)];
        for (0..n + 1) |step| {
            const split = rnd.uintAtMost(usize, step);
            try writeRequest(format, list[0..step], split, &request);
            const want = modelCount(list[0..step]);
            const got = try count(format, request.items, rnd);
            try testing.expectEqual(want, got);
            try testing.expectEqual(want.pastBoundary(), got.pastBoundary());
        }
    }
}

test "who runs each tool, on random lists of tools in every spelling, against a model" {
    try checkTools(20261202, 300, countByDecoder);
}

// ---------------------------------------------------------------------------------------------
// Planted: the targets catch a reader that is broken
// ---------------------------------------------------------------------------------------------

test "planted: a reader that takes a kind Ravine does not know for the program's is caught" {
    const lenient = struct {
        fn count(format: Format, request: []const u8, rnd: std.Random) anyerror!decoders.Count {
            var c = try countByDecoder(format, request, rnd);
            c.program += c.unknown;
            c.unknown = 0;
            return c;
        }
    }.count;
    try testing.expectError(error.TestExpectedEqual, checkTools(20261202, 300, lenient));
}

test "planted: a reader that loses a byte where the bytes were cut is caught" {
    const dropping = struct {
        fn feed(body: *Body, bytes: []const u8) void {
            body.plain(bytes[0 .. bytes.len - @intFromBool(bytes.len == 1)]);
        }
    }.feed;
    var caught = false;
    for (format_seeds, 0..) |seed, i| {
        for (0..16) |variant| {
            const knob = (@as(u64, variant) << 56) | ((0x9E3779B97F4A7C15 *% @as(u64, i + 1)) & 0x00FF_FFFF_FFFF_FFFF);
            checkFormats(seed, knob, dropping) catch |err| switch (err) {
                error.TestExpectedEqual, error.VerdictDependsOnPieces, error.TestExpectedError, error.TestUnexpectedError => caught = true,
                else => return err,
            };
        }
    }
    try testing.expect(caught);
}

// ---------------------------------------------------------------------------------------------
// Reading maps
// ---------------------------------------------------------------------------------------------

const rmap = decoders.rmap;
const lockstep = @import("rmap/lockstep.zig");

fn loadMaps() anyerror!*rmap.providers.Set {
    const set = try gpa.create(rmap.providers.Set);
    errdefer gpa.destroy(set);
    var which: usize = 0;
    var diag: rmap.compiler.Diag = .{};
    try set.load(&which, &diag);
    return set;
}

/// What the knob's high bits pick for a reading in lockstep: one of the 48 variants of format,
/// side, framing, and whether the last WebSocket message was ended.
const Variant = struct {
    format: Format,
    side: decoders.Side,
    framing: decoders.Framing,
    ended: bool,

    const count = 48;

    fn of(knob: u64) Variant {
        const v = (knob >> 56) % count;
        return .{
            .format = switch (v % 4) {
                0 => .anthropic_messages,
                1 => .openai_responses,
                2 => .openai_chat,
                else => .gemini,
            },
            .side = if ((v / 4) % 2 == 0) .request else .reply,
            .framing = switch ((v / 8) % 3) {
                0 => .json,
                1 => .events,
                else => .messages,
            },
            .ended = (v / 24) % 2 == 0,
        };
    }
};

/// WebSocket messages: `data` split at each line feed, the last one ended or not.
const Messages = struct {
    docs: [16][]const u8 = undefined,
    n: usize = 0,
    rest: []const u8 = "",

    fn split(m: *Messages, data: []const u8, ended: bool) lockstep.Input {
        var rest = data;
        while (m.n < m.docs.len - 1) {
            const at = std.mem.findScalar(u8, rest, '\n') orelse break;
            m.docs[m.n] = rest[0..at];
            m.n += 1;
            rest = rest[at + 1 ..];
        }
        if (ended) {
            m.docs[m.n] = rest;
            m.n += 1;
        }
        m.rest = rest;
        return .{ .messages = .{ .docs = m.docs[0..m.n], .unended = if (ended) null else m.rest } };
    }
};

fn inputOf(data: []const u8, v: Variant, m: *Messages) lockstep.Input {
    return switch (v.framing) {
        .json, .events => .{ .body = data },
        .messages => m.split(data, v.ended),
    };
}

/// Reads any bytes with a format's map whole and in random pieces, in lockstep: the same facts,
/// the same input of each call, the same account and the same verdicts. The knob picks the
/// variant; a fault is planted in the reading in pieces.
fn checkLockstep(set: *const rmap.providers.Set, data: []const u8, knob: u64, fault: lockstep.Fault) anyerror!void {
    const v = Variant.of(knob);
    var m: Messages = .{};
    const input = inputOf(data, v, &m);
    const p = set.of(v.format);
    try lockstep.run(gpa, .{ .program = p }, .{ .program = p, .cuts = .{ .size = 1 + knob % 7 }, .fault = fault }, v.side, v.framing, input);
    try lockstep.run(gpa, .{ .program = p }, .{ .program = p, .cuts = .{ .random = knob }, .fault = fault }, v.side, v.framing, input);
}

fn fuzzLockstep(set: *const rmap.providers.Set, smith: *Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const in = take(smith, &buf);
    try checkLockstep(set, in.data, in.knob, .{});
}

fn variantKnob(seed: usize, variant: usize) u64 {
    return (@as(u64, variant) << 56) | ((0x9E3779B97F4A7C15 *% @as(u64, seed + 1)) & 0x00FF_FFFF_FFFF_FFFF);
}

/// Every seed of the formats, once for each variant.
fn lockstepCorpus(list: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    for (format_seeds, 0..) |seed, i| {
        for (0..Variant.count) |variant| try entry(list, seed, variantKnob(i, variant));
    }
}

test "fuzz: the maps in lockstep, whole and in pieces, in every format, side, framing and ending" {
    const set = try loadMaps();
    defer gpa.destroy(set);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try lockstepCorpus(&corpus);
    try testing.fuzz(@as(*const rmap.providers.Set, set), fuzzLockstep, .{ .corpus = corpus.items });
}

test "the knob of the lockstep target reaches every format, side, framing and ending" {
    var seen: [Variant.count]bool = @splat(false);
    for (0..Variant.count) |variant| {
        const v = Variant.of(variantKnob(0, variant));
        const at = @backingInt(v.format) + 4 * @as(usize, @backingInt(v.side)) + 8 * @as(usize, @backingInt(v.framing)) + 24 * @as(usize, @intFromBool(!v.ended));
        try testing.expect(!seen[at]);
        seen[at] = true;
    }
    for (seen) |s| try testing.expect(s);
}

test "planted: the lockstep target catches a reading that drops one fact, each time a fact was given" {
    const set = try loadMaps();
    defer gpa.destroy(set);
    var caught: usize = 0;
    var droppable: usize = 0;
    for (format_seeds, 0..) |seed, i| {
        for (0..Variant.count) |variant| {
            const knob = variantKnob(i, variant);
            try checkLockstep(set, seed, knob, .{});
            const v = Variant.of(knob);
            var m: Messages = .{};
            const input = inputOf(seed, v, &m);
            const p = set.of(v.format);
            if (try lockstep.factsOf(gpa, .{ .program = p }, v.side, v.framing, input) > 0) droppable += 1;
            lockstep.run(gpa, .{ .program = p }, .{ .program = p, .fault = .{ .drop_fact = 0 } }, v.side, v.framing, input) catch |err| switch (err) {
                error.LogDiffers => caught += 1,
                else => return err,
            };
        }
    }
    try testing.expect(droppable > 0);
    try testing.expectEqual(droppable, caught);
}

/// Takes facts and accounts and holds nothing.
const Discard = struct {
    pub fn fact(_: *Discard, _: decoders.Fact) void {}
    pub fn account(_: *Discard, _: decoders.Account) void {}
};

/// Follows `p` over `data`, on both sides and every framing it declares, cut as the knob says:
/// any program `verify` accepts reads any bytes without a crash.
fn followAnywhere(p: *const rmap.Program, data: []const u8, knob: u64) anyerror!void {
    const MapBody = rmap.Body(Discard);
    const b = try gpa.create(MapBody);
    defer gpa.destroy(b);
    var sink: Discard = .{};
    var prng = std.Random.DefaultPrng.init(knob);
    const size = 1 + knob % 7;
    for ([_]decoders.Side{ .request, .reply }) |side| {
        for (std.enums.values(rmap.body.Framing)) |framing| {
            for (0..2) |round| {
                b.init(p, side, framing, &sink) catch |err| switch (err) {
                    error.SideNotRead, error.FramingNotDeclared, error.RawNotRead => continue,
                    error.Unverified => return err,
                };
                var at: usize = 0;
                while (at < data.len) {
                    const n = if (round == 0) @min(data.len - at, size) else piece(prng.random(), data.len - at, 9);
                    b.plain(data[at..][0..n]);
                    at += n;
                    switch (framing) {
                        .messages => if (prng.random().boolean()) b.endDocument(),
                        .json, .events, .git_pktline, .form_urlencoded, .jwt_claim => {},
                    }
                }
                b.finish();
                const read = b.reply();
                try testing.expect(read.unread <= read.documents);
                if (b.request()) |r| try testing.expect(r.documents > 0) else |err| switch (err) {
                    error.NotJson, error.TooDeep, error.NumberTooLong, error.CutShort, error.NoDocument, error.Malformed, error.TooLong => {},
                }
            }
        }
    }
}

/// Compiles the bytes before the first zero byte as a map, and follows any map that compiles
/// over the bytes after it, cut as the knob says, and over every seed of the formats.
fn checkCompile(p: *rmap.Program, data: []const u8, knob: u64) anyerror!void {
    const split = std.mem.findScalar(u8, data, 0) orelse data.len;
    var diag: rmap.compiler.Diag = .{};
    // Text that is no map is refused by name, which is all asked of it here.
    rmap.compile(data[0..split], p, &diag) catch return;
    try rmap.verify(p);
    const input = if (split < data.len) data[split + 1 ..] else "";
    try followAnywhere(p, input, knob);
    for (format_seeds) |seed| try followAnywhere(p, seed, knob);
}

fn fuzzCompile(p: *rmap.Program, smith: *Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const in = take(smith, &buf);
    try checkCompile(p, in.data, in.knob);
}

const compile_seeds = [_][]const u8{
    "reading t\nroute ends \"/t\"\nframing json\nrequest {\n  scratch 16\n  doc counter n\n  on string model { whole { fact model_asked text } }\n  on begin items if array { add n 1 }\n  on document end { account messages n }\n}\n\x00{\"model\":\"m\",\"items\":[[],{}]}",
    "reading t route ends \"/t\" framing json, events request { doc slot k 8 doc text n 8 declared name n reset k, n classify c of k { == \"a\" -> program else -> unknown } on string begin number bool null tools.type { take k } on end tools if object { declare c k } }\x00{\"tools\":[{\"type\":\"a\"},{\"type\":7}]}",
    "reading t route ends \"/t\" framing json, messages reply { u32 i body bits open proc p { set open[i] } on string a.(b|c).* { do p } on begin x { capture } on raw { fact tool_input 0 raw } on body end { fact tool_call_end each open } }\x00{\"a\":{\"b\":{\"z\":\"v\"}},\"x\":{\"q\":[1,2]}}",
};

test "fuzz: the reading-map compiler, and what a map it compiles reads" {
    const p = try gpa.create(rmap.Program);
    defer gpa.destroy(p);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for (rmap.providers.texts, 0..) |t, i| {
        const with = try std.mem.concat(gpa, u8, &.{ t[1], "\x00", format_seeds[i] });
        defer gpa.free(with);
        try entry(&corpus, with, i);
    }
    for (compile_seeds, 0..) |s, i| try entry(&corpus, s, i);
    try testing.fuzz(p, fuzzCompile, .{ .corpus = corpus.items });
}

// A compiled program broken at random: `verify` refuses it, or it reads any bytes safely.

const Mutable = struct {
    base: *rmap.Program,
    work: *rmap.Program,
};

fn wide(x: u8, y: u8) u16 {
    return (@as(u16, x) << 8) | y;
}

fn randomText(x: u8, y: u8) rmap.program.Text {
    return switch (x % 5) {
        0 => .{ .reg = y % 70 },
        1 => .{ .lit = y },
        2 => .whole,
        3 => .piece,
        else => .key,
    };
}

fn randomNum(x: u8, y: u8) rmap.program.Num {
    return switch (x % 5) {
        0 => .{ .lit = y },
        1 => .{ .reg = y % 70 },
        2 => .len,
        3 => .count,
        else => .declared,
    };
}

fn randomOp(t: u8, x: u8, y: u8) rmap.program.Op {
    const P = rmap.program;
    const reg: P.Reg = y % 70;
    return switch (t % 27) {
        0 => .{ .jump = wide(x, y) % 300 },
        1 => .{ .jump_unless = .{ .cond = .{ .from = x, .n = y % 5 }, .to = wide(x, y) % 300 } },
        2 => .{ .text_add = .{ .reg = x % 70, .src = randomText(x, y) } },
        3 => .{ .text_set = .{ .reg = x % 70, .src = randomText(x, y) } },
        4 => .{ .take = reg },
        5 => .{ .other = reg },
        6 => .{ .mark = reg },
        7 => .{ .reset = .{ .from = x, .n = y % 9 } },
        8 => .{ .num_add = .{ .reg = x % 70, .src = randomNum(x, y) } },
        9 => .{ .num_set = .{ .reg = x % 70, .src = randomNum(x, y) } },
        10 => .{ .flag = .{ .reg = reg, .to = @fromBackingInt(@intCast(x % 3)) } },
        11 => .{ .index_count = reg },
        12 => .{ .temp_set = .{ .reg = reg, .at = x } },
        13 => .{ .bit = .{ .reg = reg, .on = x & 1 == 0, .at = x } },
        14 => .{ .close_all = reg },
        15 => .capture,
        16 => .{ .fact_text = .{ .kind = @fromBackingInt(@intCast(x % 11)), .src = randomText(x, y) } },
        17 => .{ .fact_num = .{ .kind = @fromBackingInt(@intCast(x % 4)), .src = randomNum(x, y) } },
        18 => .fact_stream,
        19 => .{ .fact_tokens = .{ .kind = @fromBackingInt(@intCast(x % 9)), .src = randomNum(x, y) } },
        20 => .{ .fact_call = y % 70 },
        21 => .{ .fact_input = .{ .at = x, .raw = y & 1 == 0 } },
        22 => .{ .fact_end = x },
        23 => .{ .account_text = .{ .kind = @fromBackingInt(@intCast(x % 3)), .src = randomText(x, y) } },
        24 => .{ .account_messages = randomNum(x, y) },
        25 => .{ .account_result = .{ .id = randomText(x, y), .bytes = randomNum(y, x), .cut = .{ .from = x, .n = 1 + y % 3 } } },
        else => .{ .declare = .{ .runs = if (x & 1 == 0) .{ .lit = @fromBackingInt(@intCast(y % 3)) } else .{ .table = y % 40 }, .kind = randomText(y, x) } },
    };
}

fn randomAtom(t: u8, x: u8, y: u8) rmap.program.Atom {
    return switch (t % 16) {
        0 => .object,
        1 => .array,
        2 => .last,
        3 => .empty,
        4 => .first,
        5 => .wrapped,
        6 => .key,
        7 => .cut,
        8 => .{ .at = .{ .root = x & 1 == 0, .n = y % 20 } },
        9 => .{ .reg = y % 70 },
        10 => .{ .reg_cut = y % 70 },
        11 => .{ .state = .{ .reg = y % 70, .state = @fromBackingInt(@intCast(x % 4)) } },
        12 => .{ .match = .{ .src = switch (x % 3) {
            0 => .{ .reg = y % 70 },
            1 => .whole,
            else => .key,
        }, .how = @fromBackingInt(@intCast(x % 8)), .strs = .{ .from = y, .n = x % 4 } } },
        13 => .{ .same = y % 70 },
        14 => .{ .bit = .{ .reg = y % 70, .at = x } },
        else => .{ .under = wide(x, y) % 600 },
    };
}

/// Edits `p` as `bytes` say, four bytes an edit: each edit writes one field of one of its arrays
/// or sides with a value of the field's own type, in range or past it.
fn mutateProgram(p: *rmap.Program, bytes: []const u8) void {
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) {
        const what = bytes[i];
        const a = bytes[i + 1];
        const b = bytes[i + 2];
        const c = bytes[i + 3];
        const side = if (a & 1 == 0) &p.request else &p.reply;
        switch (what % 14) {
            0 => if (p.n_ops > 0) {
                p.ops[wide(a, b) % p.n_ops] = randomOp(c, a, b);
            },
            1 => if (p.n_ops > 0) switch (p.ops[wide(a, b) % p.n_ops]) {
                .jump => p.ops[wide(a, b) % p.n_ops] = .{ .jump = wide(b, c) % (p.n_ops + 3) },
                .jump_unless => |j| p.ops[wide(a, b) % p.n_ops] = .{ .jump_unless = .{ .cond = j.cond, .to = wide(b, c) % (p.n_ops + 3) } },
                else => {},
            },
            2 => if (p.n_regs > 0) {
                const r = &p.regs[a % p.n_regs];
                switch (b % 4) {
                    0 => r.kind = @fromBackingInt(@intCast(c % 7)),
                    1 => r.cap = @as(u16, c) * 9,
                    2 => r.off = @as(u16, c) * 9,
                    else => r.life = @fromBackingInt(@intCast(c % 2)),
                }
            },
            3 => if (p.n_rules > 0) {
                const r = &p.rules[a % p.n_rules];
                switch (b % 5) {
                    0 => r.events = c,
                    1 => r.body.from = wide(b, c) % (p.n_ops + 2),
                    2 => r.body.n = c,
                    3 => r.guard = if (c & 1 == 0) null else .{ .from = c, .n = 1 + b % 4 },
                    else => r.pats = .{ .from = wide(b, c) % (p.n_patterns + 2), .n = c % 4 },
                }
            },
            4 => if (p.n_conds > 0) {
                p.conds[wide(a, b) % p.n_conds] = switch (c % 5) {
                    0 => .not_,
                    1 => .and_,
                    2 => .or_,
                    else => .{ .atom = randomAtom(c, a, b) },
                };
            },
            5 => if (p.n_indexes > 0) {
                const ix = &p.indexes[a % p.n_indexes];
                ix.sources[b % 3] = switch (c % 4) {
                    0 => .{ .reg = b % 70 },
                    1 => .{ .at = c % 20 },
                    2 => .{ .at_root = c % 20 },
                    else => .{ .lit = c },
                };
                if (c & 0x80 != 0) ix.n = b % 5;
            },
            6 => switch (b % 10) {
                0 => side.scratch = c % 70,
                1 => side.envelope = c,
                2 => side.declare_name = if (c & 1 == 0) null else c % 70,
                3 => side.pool = @as(u16, c) * 9,
                4 => side.regs = .{ .from = c % 70, .n = a % 30 },
                5 => side.rules = .{ .from = wide(a, c) % 200, .n = b },
                6 => side.raw = .{ .from = wide(a, c) % (p.n_ops + 2), .n = c % 9 },
                7 => side.doc_end = .{ .from = wide(a, c) % (p.n_ops + 2), .n = c % 9 },
                8 => side.twice ^= @as(u128, 1) << @intCast(c % 128),
                else => side.declare_reset = .{ .from = wide(a, c) % 600, .n = b % 5 },
            },
            7 => if (p.n_arms > 0) {
                const arm = &p.arms[a % p.n_arms];
                switch (b % 5) {
                    0 => arm.result = if (c & 1 == 0) .{ .lit = @fromBackingInt(@intCast(c % 3)) } else .{ .table = c % 40 },
                    1 => arm.how = if (c & 1 == 0) null else @fromBackingInt(@intCast(c % 8)),
                    2 => arm.when = @fromBackingInt(@intCast(c % 3)),
                    3 => arm.guard = if (c & 1 == 0) null else .{ .from = c, .n = 1 + b % 3 },
                    else => arm.strs = .{ .from = c, .n = b % 4 },
                }
            },
            8 => if (p.n_tables > 0) {
                const t = &p.tables[a % p.n_tables];
                switch (b % 3) {
                    0 => t.src = switch (c % 4) {
                        0 => null,
                        1 => .whole,
                        2 => .key,
                        else => .{ .reg = c % 70 },
                    },
                    1 => t.arms = .{ .from = c, .n = b % 8 },
                    else => t.name = c,
                }
            },
            9 => if (p.n_resets > 0) {
                p.resets[wide(a, b) % p.n_resets] = c % 70;
            },
            10 => if (p.n_calls > 0) {
                const call = &p.calls[a % p.n_calls];
                switch (b % 4) {
                    0 => call.index = c,
                    1 => call.kind = randomText(b, c),
                    2 => call.runs = if (c & 1 == 0) .{ .lit = @fromBackingInt(@intCast(c % 3)) } else .{ .table = c % 40 },
                    else => call.cut = .{ .from = c, .n = 1 + b % 3 },
                }
            },
            11 => if (p.n_patterns > 0) {
                const pat = &p.patterns[a % p.n_patterns];
                switch (b % 3) {
                    0 => pat.segs.n = c % 20,
                    1 => pat.root = c & 1 == 0,
                    else => if (p.n_segments > 0) {
                        p.segments[wide(b, c) % p.n_segments] ^= @as(u128, 1) << @intCast(c % 128);
                    },
                }
            },
            12 => switch (b % 6) {
                0 => p.n_ops = @min(rmap.program.ops_max, p.n_ops + c % 4),
                1 => p.n_conds = p.n_conds -| (c % 4),
                2 => p.n_regs = @min(rmap.program.regs_max, p.n_regs + c % 3),
                3 => p.n_keys = @min(rmap.program.keys_max + 1, p.n_keys + c % 3),
                4 => p.n_tables = p.n_tables -| (c % 2),
                else => p.n_indexes = p.n_indexes -| (c % 3),
            },
            else => if (p.n_strs > 0) {
                p.strs[wide(a, b) % p.n_strs] = .{ .off = wide(b, c), .len = c };
            },
        }
    }
}

/// Breaks a compiled map as the first half of `data` says; when `verify` still accepts it, reads
/// the second half with it in every way it can.
fn checkMutated(m: Mutable, data: []const u8, knob: u64) anyerror!void {
    const half = data.len / 2;
    m.work.* = m.base.*;
    mutateProgram(m.work, data[0..half]);
    rmap.verify(m.work) catch return;
    try followAnywhere(m.work, data[half..], knob);
    for (format_seeds[0..4]) |seed| try followAnywhere(m.work, seed, knob);
}

fn fuzzMutated(m: Mutable, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkMutated(m, in.data, in.knob);
}

test "fuzz: compiled maps broken at random are refused, or read safely" {
    const base = try gpa.create(rmap.Program);
    defer gpa.destroy(base);
    const work = try gpa.create(rmap.Program);
    defer gpa.destroy(work);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var prng = std.Random.DefaultPrng.init(20261208);
    var seed: [64]u8 = undefined;
    for (0..64) |i| {
        prng.random().bytes(&seed);
        try entry(&corpus, seed[0 .. 8 + i % 56], i);
    }
    var diag: rmap.compiler.Diag = .{};
    try rmap.compile(rmap.providers.texts[0][1], base, &diag);
    try testing.fuzz(Mutable{ .base = base, .work = work }, fuzzMutated, .{ .corpus = corpus.items });
    // The same edits, on many more random inputs, to each of the four maps.
    for (rmap.providers.texts, 0..) |t, i| {
        try rmap.compile(t[1], base, &diag);
        var r = std.Random.DefaultPrng.init(i);
        var bytes: [96]u8 = undefined;
        var refused: usize = 0;
        for (0..2000) |round| {
            r.random().bytes(&bytes);
            const n = 8 + r.random().uintLessThan(usize, 40);
            work.* = base.*;
            mutateProgram(work, bytes[0..n]);
            rmap.verify(work) catch {
                refused += 1;
                continue;
            };
            try followAnywhere(work, format_seeds[round % format_seeds.len], round);
        }
        try testing.expect(refused > 0);
    }
}

test "who runs each tool, through the maps, on random lists of tools, against the model, whole and in pieces" {
    const set = try loadMaps();
    defer gpa.destroy(set);
    var prng = std.Random.DefaultPrng.init(20261208);
    const rnd = prng.random();
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(gpa);
    var list: [10]Written = undefined;
    const MapBody = rmap.Body(lockstep.Log);
    const b = try gpa.create(MapBody);
    defer gpa.destroy(b);
    for (0..300) |round| {
        const format: Format = switch (rnd.uintLessThan(u8, 4)) {
            0 => .anthropic_messages,
            1 => .openai_responses,
            2 => .openai_chat,
            else => .gemini,
        };
        const written = writtenOf(format);
        const n = rnd.uintAtMost(usize, list.len);
        for (list[0..n]) |*w| w.* = written[rnd.uintLessThan(usize, written.len)];
        for (0..n + 1) |step| {
            const split = rnd.uintAtMost(usize, step);
            try writeRequest(format, list[0..step], split, &request);
            const p = set.of(format);
            try lockstep.run(gpa, .{ .program = p }, .{ .program = p, .cuts = .{ .random = round *% 977 + step } }, .request, .json, .{ .body = request.items });
            var log: lockstep.Log = .{ .gpa = gpa };
            defer log.deinit();
            try b.init(set.of(format), .request, .json, &log);
            b.plain(request.items);
            b.finish();
            const got = (try b.request()).tools;
            try testing.expectEqual(modelCount(list[0..step]), got);
        }
    }
}

// ---------------------------------------------------------------------------------------------
// The wire readers
// ---------------------------------------------------------------------------------------------

const wire_log = @import("events.zig");
const wire_test = @import("rmap/wire_test.zig");

const Wire = enum { git_pktline, form_urlencoded, jwt_claim };

/// Reads `data` with one wire reader, whole or in pieces `r` picks; the error it ended with, if
/// any.
fn readWire(which: Wire, data: []const u8, r: ?std.Random, log: *wire_log.Log) ?anyerror {
    switch (which) {
        .git_pktline => {
            var reader: decoders.git_pktline.Reader = .{};
            feedWire(&reader, data, r, log) catch |err| return err;
            reader.finish() catch |err| return err;
        },
        .form_urlencoded => {
            var reader: decoders.form_urlencoded.Reader = .{};
            feedWire(&reader, data, r, log) catch |err| return err;
            reader.finish(log) catch |err| return err;
        },
        .jwt_claim => {
            var reader: decoders.jwt_claim.Reader = .{};
            feedWire(&reader, data, r, log) catch |err| return err;
            reader.finish(log) catch |err| return err;
        },
    }
    return null;
}

fn feedWire(reader: anytype, data: []const u8, r: ?std.Random, log: *wire_log.Log) !void {
    const rnd = r orelse return reader.feed(data, log);
    var at: usize = 0;
    while (at < data.len) {
        const n = piece(rnd, data.len - at, 9);
        try reader.feed(data[at..][0..n], log);
        at += n;
    }
}

/// Reads any bytes with the wire reader the knob picks, whole and in random pieces: the same
/// events up to the same verdict, and a document read whole that is JSON.
fn checkWire(data: []const u8, knob: u64) anyerror!void {
    const which: Wire = @fromBackingInt(@intCast((knob >> 56) % 3));
    var prng = std.Random.DefaultPrng.init(knob);
    var whole: wire_log.Log = .{};
    defer whole.deinit();
    var pieces: wire_log.Log = .{};
    defer pieces.deinit();
    const a = readWire(which, data, null, &whole);
    const b = readWire(which, data, prng.random(), &pieces);
    try testing.expect(!whole.failed and !pieces.failed);
    try testing.expectEqual(a, b);
    try testing.expectEqualStrings(whole.text(), pieces.text());
    if (a == null) try testing.expect(try std.json.validate(gpa, whole.text()));
}

fn fuzzWire(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkWire(in.data, in.knob);
}

const wire_seeds = [_][]const u8{
    "00820000000000000000000000000000000000000000 1111111111111111111111111111111111111111 refs/heads/main\x00report-status side-band-64k\n0000PACK\x00\x00\x00\x02",
    "003cwant 1111111111111111111111111111111111111111 ofs-delta\n000ddeepen 1\n0000",
    "0000",
    "amount=2000&currency=usd&description=Tea+%26+cake&amount=1",
    "a=%zz&&=&%e2%82%AC=b",
    "eyJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJpIiwic3ViIjoicyIsImF1ZCI6WyJhIiwiYiJdfQ.c2lnbmF0dXJl",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1In1.c2ln",
};

test "fuzz: the wire readers, whole and in pieces" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &wire_seeds);
    try testing.fuzz({}, fuzzWire, .{ .corpus = corpus.items });
}

const WireMaps = struct { git: *rmap.Program, form: *rmap.Program, jwt: *rmap.Program };

fn fuzzWireMaps(maps: WireMaps, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    for ([_]*rmap.Program{ maps.git, maps.form, maps.jwt }) |p| try followAnywhere(p, in.data, in.knob);
}

test "fuzz: maps over the wire readers read any bytes safely" {
    var diag: rmap.compiler.Diag = .{};
    const maps: WireMaps = .{
        .git = try gpa.create(rmap.Program),
        .form = try gpa.create(rmap.Program),
        .jwt = try gpa.create(rmap.Program),
    };
    defer {
        gpa.destroy(maps.git);
        gpa.destroy(maps.form);
        gpa.destroy(maps.jwt);
    }
    try rmap.compile(wire_test.git_map, maps.git, &diag);
    try rmap.compile(wire_test.form_map, maps.form, &diag);
    try rmap.compile(wire_test.jwt_map, maps.jwt, &diag);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &wire_seeds);
    try testing.fuzz(maps, fuzzWireMaps, .{ .corpus = corpus.items });
}

test "the wire target catches a reader whose events depend on how its bytes are cut" {
    // A planted fault: a form read in pieces loses its first piece's bytes.
    const Broken = struct {
        inner: decoders.form_urlencoded.Reader = .{},
        calls: usize = 0,
        fn feed(b: *@This(), bytes: []const u8, log: *wire_log.Log) !void {
            b.calls += 1;
            if (b.calls == 2) return;
            try b.inner.feed(bytes, log);
        }
    };
    var prng = std.Random.DefaultPrng.init(1);
    var whole: wire_log.Log = .{};
    defer whole.deinit();
    var pieces: wire_log.Log = .{};
    defer pieces.deinit();
    var a: Broken = .{};
    try feedWire(&a, wire_seeds[3], null, &whole);
    var b: Broken = .{};
    try feedWire(&b, wire_seeds[3], prng.random(), &pieces);
    try testing.expect(!std.mem.eql(u8, whole.text(), pieces.text()));
}
