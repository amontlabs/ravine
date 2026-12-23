//! What comes back to a program when Ravine refuses its request (`refusal-says-so`,
//! `reason-in-a-refusal`, `what-comes-back-to-an-agent`, `how-a-hold-ends`, `hold-sentence`).
//!
//! A refusal says so, in the terms of what the connection carries, and its words are always true:
//!
//! - a request Ravine reads gets the status 403 and a body that says what was refused;
//! - a request to a model provider gets the status 400 in that provider's own error format, with
//!   Ravine's words as its message, which every agent program shows and stops on;
//! - a refusal by a rule names what the rule refused; a refusal by a precaution says only
//!   "denied", because what a precaution rests on can be fooled, and the program is not told
//!   what watches it;
//! - a hold that ended without your answer says it was held and not answered, that the ask is
//!   still open, and that the request passes if it is sent again once you allow it.
//!
//! A connection Ravine does not read is refused by the relay itself, with TLS's `access_denied`
//! alert, and a name lookup with an answer of the lookup's own (`dns.zig`): neither carries words.

const std = @import("std");

/// Why a request was refused: each says only what is true and what the program may be told.
pub const Why = union(enum) {
    /// A rule denied it. `what` says what the rule refused: its own reason, or the host, method
    /// and path it matched.
    rule: Rule,
    /// A limited computer's list does not name the host.
    unlisted: []const u8,
    /// The request asks its host to take another method or path than it sends, and no rule
    /// allows a request whose method or path is not known.
    overridden: Overridden,
    /// You answered Deny, or Always deny, on its ask.
    you_denied: []const u8,
    /// It was held and the hold ended without your answer.
    held_not_answered,
    /// It was held, and your yes let a newer copy of the same request go instead: a yes lets one
    /// copy through.
    other_copy,
    /// Too many requests of the computer wait for an answer already: it was not held.
    too_many_held,
    /// Your yes let it go, but that yes was spent already, or a deny used it up meanwhile.
    yes_used,
    /// A precaution refused it: nothing more is said.
    precaution,

    pub const Rule = struct {
        id: []const u8,
        host: []const u8,
        /// The rule's own words; empty when it has none.
        reason: []const u8 = "",
        /// For a tool rule, the kind of the tool it refused a model call for
        /// (`tools-the-provider-runs`), empty when its kind could not be read; null for a rule
        /// on requests.
        tool: ?[]const u8 = null,
        /// What the request asks its host to take in place of what it sends, when that is why
        /// the rule matched it: `method`, `path` or `method and path`; empty otherwise.
        overridden: []const u8 = "",
        /// The field the rule reads of the body, when the body was read and did not give it as one
        /// value; empty otherwise.
        unread: []const u8 = "",
    };

    pub const Overridden = struct {
        host: []const u8,
        /// `method`, `path` or `method and path`.
        what: []const u8,
    };
};

/// The words a hold ended without an answer comes back with (`hold-sentence`).
pub const held_sentence = "held and not answered: the ask is still open in Ravine; send the request again after it is allowed";

/// The longest refusal text: a rule's, with the longest id, reason and host, for a request that
/// asks for another method and path.
pub const text_max = 704;

/// The sentence a refusal says, without the HTTP around it.
pub fn text(why: Why, buf: *[text_max]u8) []const u8 {
    return switch (why) {
        .rule => |r| ruleText(r, buf) catch "denied",
        .unlisted => |host| std.fmt.bufPrint(buf, "denied: {s} is not on this computer's list of hosts", .{cut(host, 253)}) catch "denied",
        .overridden => |o| std.fmt.bufPrint(buf, "denied: the request asks {s} to take another {s} than it sends, and no rule of this computer allows that", .{ cut(o.host, 253), cut(o.what, 16) }) catch "denied",
        .you_denied => |host| std.fmt.bufPrint(buf, "denied: the request to {s} was refused in Ravine", .{cut(host, 253)}) catch "denied",
        .held_not_answered => held_sentence,
        .other_copy => "not sent: a newer copy of this exact request went on with the answer it was given in Ravine",
        .too_many_held => "not sent: too many requests of this computer are waiting for an answer in Ravine; send it again later",
        .yes_used => "not sent: the answer that let this exact request go in Ravine was used already",
        .precaution => "denied",
    };
}

/// What a rule refused: its own words, else the tool or the host it names.
fn ruleText(r: Why.Rule, buf: *[text_max]u8) error{NoSpaceLeft}![]const u8 {
    const id = cut(r.id, 64);
    const host = cut(r.host, 253);
    const reason = cut(r.reason, 200);
    if (r.overridden.len > 0) {
        // It matched because the request asks for another method or path: that is said too.
        const lead: []const u8 = if (reason.len > 0) "" else "requests to ";
        const what = if (reason.len > 0) reason else host;
        return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): {s}{s}; the request asks {s} to take another {s} than it sends", .{ id, lead, what, host, cut(r.overridden, 16) });
    }
    if (r.unread.len > 0) {
        // It matched because the field may hold anything: what makes it readable is said too.
        const lead: []const u8 = if (reason.len > 0) "" else "requests to ";
        const what = if (reason.len > 0) reason else host;
        return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): {s}{s}; the field {s} of its body could not be read as one value: send it once, as a string, in a JSON object with Content-Type: application/json", .{ id, lead, what, cut(r.unread, 64) });
    }
    if (reason.len > 0) return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): {s}", .{ id, reason });
    const kind = r.tool orelse return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): requests to {s}", .{ id, host });
    if (kind.len == 0) return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): a tool the provider at {s} runs, whose kind could not be read", .{ id, host });
    return std.fmt.bufPrint(buf, "denied by a rule of this computer ({s}): the tool {s} that the provider at {s} runs", .{ id, cut(kind, 64), host });
}

fn cut(s: []const u8, n: usize) []const u8 {
    return s[0..@min(s.len, n)];
}

/// The status line a refusal of a read request takes.
pub const Status = enum {
    forbidden,
    bad_request,

    pub fn line(s: Status) []const u8 {
        return switch (s) {
            .forbidden => "403 Forbidden",
            .bad_request => "400 Bad Request",
        };
    }
};

/// The error formats of the model providers the boundary reads.
pub const Provider = enum {
    anthropic,
    openai,
    google,

    /// The provider whose format a route's name says, as the decoders name formats
    /// (`anthropic-messages`, `openai-responses`, `gemini-...`). A name the boundary does not
    /// know gets OpenAI's format, which most clients read.
    pub fn ofRoute(name: []const u8) Provider {
        if (std.mem.startsWith(u8, name, "anthropic")) return .anthropic;
        if (std.mem.startsWith(u8, name, "gemini") or std.mem.startsWith(u8, name, "google")) return .google;
        return .openai;
    }
};

/// The longest whole HTTP refusal.
pub const reply_max = 2048;

/// A refusal of a request Ravine reads, not to a model provider: the status 403 and the words
/// as plain text. The connection closes after it.
pub fn plain(why: Why, buf: *[reply_max]u8) []const u8 {
    var t: [text_max]u8 = undefined;
    const words = text(why, &t);
    // The words are at most `text_max` bytes, and the head around them well under the rest.
    return std.fmt.bufPrint(buf, "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}\n", .{ words.len + 1, words }) catch |err| switch (err) {
        error.NoSpaceLeft => fallback,
    };
}

/// What is sent should a refusal not fit its buffer, which its sizes never let happen.
const fallback = "HTTP/1.1 403 Forbidden\r\nContent-Length: 7\r\nConnection: close\r\n\r\ndenied\n";

/// A refusal of a model request: the status 400 in `provider`'s own error format, with Ravine's
/// words as its message. The connection closes after it.
pub fn model(provider: Provider, why: Why, buf: *[reply_max]u8) []const u8 {
    var t: [text_max]u8 = undefined;
    const words = text(why, &t);
    var esc: [2 * text_max]u8 = undefined;
    const message = jsonEscape(words, &esc);
    var body_buf: [reply_max - 200]u8 = undefined;
    const body = switch (provider) {
        .anthropic => std.fmt.bufPrint(&body_buf, "{{\"type\":\"error\",\"error\":{{\"type\":\"invalid_request_error\",\"message\":\"Ravine: {s}\"}}}}", .{message}),
        .openai => std.fmt.bufPrint(&body_buf, "{{\"error\":{{\"message\":\"Ravine: {s}\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"ravine_refused\"}}}}", .{message}),
        .google => std.fmt.bufPrint(&body_buf, "{{\"error\":{{\"code\":400,\"message\":\"Ravine: {s}\",\"status\":\"INVALID_ARGUMENT\"}}}}", .{message}),
    } catch |err| switch (err) {
        error.NoSpaceLeft => return fallback,
    };
    return std.fmt.bufPrint(buf, "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch |err| switch (err) {
        error.NoSpaceLeft => fallback,
    };
}

fn jsonEscape(s: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (ch == '"' or ch == '\\') {
            out[n] = '\\';
            n += 1;
        }
        out[n] = if (ch < 0x20) ' ' else ch;
        n += 1;
    }
    return out[0..n];
}

// Tests.

const testing = std.testing;

fn bodyOf(reply: []const u8) []const u8 {
    const at = std.mem.find(u8, reply, "\r\n\r\n") orelse return "";
    return reply[at + 4 ..];
}

test "a refusal by a rule names what it refused, with the status 403" {
    var buf: [reply_max]u8 = undefined;
    const r = plain(.{ .rule = .{ .id = "r7", .host = "registry.npmjs.org", .reason = "packages younger than seven days" } }, &buf);
    try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 403 Forbidden\r\n"));
    try testing.expectEqualStrings("denied by a rule of this computer (r7): packages younger than seven days\n", bodyOf(r));
    const bare = plain(.{ .rule = .{ .id = "r8", .host = "x.example" } }, &buf);
    try testing.expectEqualStrings("denied by a rule of this computer (r8): requests to x.example\n", bodyOf(bare));
    // The length the head says is the body's.
    try testing.expect(std.mem.find(u8, bare, "Content-Length: 62\r\n") != null);
    // A tool rule names the tool it refused, or says its kind could not be read.
    var t: [text_max]u8 = undefined;
    try testing.expectEqualStrings(
        "denied by a rule of this computer (no-fetch): the tool web_fetch_20250910 that the provider at api.anthropic.com runs",
        text(.{ .rule = .{ .id = "no-fetch", .host = "api.anthropic.com", .tool = "web_fetch_20250910" } }, &t),
    );
    try testing.expectEqualStrings(
        "denied by a rule of this computer (no-tools): a tool the provider at api.anthropic.com runs, whose kind could not be read",
        text(.{ .rule = .{ .id = "no-tools", .host = "api.anthropic.com", .tool = "" } }, &t),
    );
    // Its own words win, as any rule's do.
    try testing.expectEqualStrings("denied by a rule of this computer (no-fetch): no fetching", text(.{ .rule = .{ .id = "no-fetch", .host = "h", .reason = "no fetching", .tool = "web_fetch_1" } }, &t));
}

test "the longest refusal by a rule says all of it, in every format" {
    const host: [253]u8 = @splat('h');
    const id: [64]u8 = @splat('i');
    const quotes: [200]u8 = @splat('"');
    for ([_][]const u8{ &quotes, "" }) |reason| {
        const why: Why = .{ .rule = .{ .id = &id, .host = &host, .reason = reason, .overridden = "method and path" } };
        var t: [text_max]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, text(why, &t), "h to take another method and path than it sends"));
        const field: [64]u8 = @splat('f');
        try testing.expect(std.mem.endsWith(u8, text(.{ .rule = .{ .id = &id, .host = &host, .reason = reason, .unread = &field } }, &t), "with Content-Type: application/json"));
        var buf: [reply_max]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, bodyOf(plain(why, &buf)), "than it sends\n"));
        for ([_]Provider{ .anthropic, .openai, .google }) |p| {
            const r = model(p, why, &buf);
            try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 400 Bad Request\r\n"));
            const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bodyOf(r), .{});
            defer parsed.deinit();
            const message = parsed.value.object.get("error").?.object.get("message").?.string;
            try testing.expect(std.mem.endsWith(u8, message, "than it sends"));
        }
    }
}

test "a hold that ended says held and not answered, and that the ask is still open" {
    var buf: [reply_max]u8 = undefined;
    const r = plain(.held_not_answered, &buf);
    try testing.expect(std.mem.find(u8, bodyOf(r), "held and not answered") != null);
    try testing.expect(std.mem.find(u8, bodyOf(r), "ask is still open") != null);
}

test "a copy a newer one went on in place of, and a request past the most held, say so" {
    var buf: [reply_max]u8 = undefined;
    try testing.expect(std.mem.find(u8, bodyOf(plain(.other_copy, &buf)), "a newer copy of this exact request went on") != null);
    try testing.expect(std.mem.find(u8, bodyOf(plain(.too_many_held, &buf)), "too many requests") != null);
    // A yes used already says so, and never that an ask is still open.
    const used = bodyOf(plain(.yes_used, &buf));
    try testing.expect(std.mem.find(u8, used, "used already") != null);
    try testing.expect(std.mem.find(u8, used, "still open") == null);
}

test "a refusal by a precaution says only denied: nothing of what watches the computer" {
    var buf: [reply_max]u8 = undefined;
    const r = plain(.precaution, &buf);
    try testing.expectEqualStrings("denied\n", bodyOf(r));
    for ([_][]const u8{ "classifier", "precaution", "watch", "opinion", "report" }) |word| {
        try testing.expect(std.ascii.findIgnoreCase(r, word) == null);
    }
    var mbuf: [reply_max]u8 = undefined;
    const m = model(.anthropic, .precaution, &mbuf);
    try testing.expect(std.mem.find(u8, m, "\"message\":\"Ravine: denied\"") != null);
}

test "a model request is refused with the status 400 in its provider's error format" {
    var buf: [reply_max]u8 = undefined;
    const why: Why = .{ .rule = .{ .id = "r1", .host = "api.anthropic.com", .reason = "model \"x\" calls" } };
    inline for (.{ Provider.anthropic, Provider.openai, Provider.google }) |p| {
        const r = model(p, why, &buf);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 400 Bad Request\r\n"));
        const body = bodyOf(r);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer parsed.deinit();
        const err = parsed.value.object.get("error").?.object;
        try testing.expect(std.mem.find(u8, err.get("message").?.string, "model \"x\" calls") != null);
        switch (p) {
            .anthropic => try testing.expectEqualStrings("error", parsed.value.object.get("type").?.string),
            .openai => try testing.expectEqualStrings("invalid_request_error", err.get("type").?.string),
            .google => try testing.expectEqual(@as(i64, 400), err.get("code").?.integer),
        }
    }
    try testing.expectEqual(Provider.anthropic, Provider.ofRoute("anthropic-messages"));
    try testing.expectEqual(Provider.openai, Provider.ofRoute("openai-responses"));
    try testing.expectEqual(Provider.google, Provider.ofRoute("gemini-generate"));
}
