//! The decoders as the boundary reaches them (`adapters-follow-formats`,
//! `tools-the-provider-runs`, `foreign-credential-on-a-secret-host`): `boundary.model.Decoders`
//! over the `decoders` module, whose bodies are read with the reading maps the shipped
//! extensions hold (`declarative-extensions-need-no-computer`).
//!
//! - `route` gives a path's format as the decoders' own number for it and its name, with the
//!   model a path names, for the map that names one there.
//! - `open` makes a reader of one side of one call: a `dec.Body` on the heap, whose facts and
//!   account lines go to the boundary's `Sink` as text. A side no map can read opens no reader:
//!   a request with none is not sent. A line of the program's account starts
//!   with `program.`, so a record never reads what the program wrote of its own conversation as a
//!   fact: both have lines named alike (`previous_reply=`, `conversation=`).
//! - `finishRequest` fails closed: every reason a request could not be read is `Unreadable`, and
//!   the boundary refuses to send it.
//! - `accountOf` reads the ChatGPT account a sign-in's access token names, on OpenAI's hosts
//!   only and from a token written strictly: Codex renews the token, and the account in it stays
//!   (`foreign-credential-on-a-secret-host`, 25 November 2026).
//! - `isModelHost` names the provider hosts these decoders read calls to: the hosts of each
//!   extension Ravine ships with a reading map (`ModelHosts`). The boundary holds a limited
//!   computer's requests to one to its model-host rules only once the host is allowed and marked
//!   read: it never makes a host reachable or read (`explicit-hosts-and-reading`).

const std = @import("std");
const dec = @import("decoders");
const boundary = @import("boundary");
const extensions = @import("extensions");

const model = boundary.model;
const facts = dec.facts;
const walk = dec.walk;

/// Bytes a fact or an account line is written into, the longest line the boundary's sink takes
/// whole. A tool call at the decoders' longest texts, each character escaped, fits; a line that
/// does not is written as `facts.asText`'s notice, never cut.
pub const line_max = model.line_max;
/// What starts a line of the program's account.
pub const account_prefix = "program.";

pub const Adapter = struct {
    gpa: std.mem.Allocator,
    hosts: ModelHosts,

    /// Reads the model hosts from the shipped manifests, and compiles the shipped maps once for
    /// the process, here rather than on the first connection's thread.
    pub fn init(gpa: std.mem.Allocator) Adapter {
        _ = dec.shipped();
        return .{ .gpa = gpa, .hosts = .ofShipped(gpa) };
    }

    /// The table the boundary is handed. It points at `self`, which must not move while the
    /// boundary holds it.
    pub fn decoders(self: *Adapter) model.Decoders {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: model.Decoders.VTable = .{ .route = route, .open = open, .accountOf = accountOf, .isModelHost = isModelHost };

    fn route(_: *anyopaque, path: []const u8) ?model.Route {
        const r = dec.route(path) orelse return null;
        return .{ .format = formatNumber(r.format), .name = r.format.name(), .model = r.model };
    }

    fn open(ptr: *anyopaque, r: model.Route, side: model.Side, framing: model.Framing, sink: model.Sink) ?model.Reader {
        const self: *Adapter = @ptrCast(@alignCast(ptr));
        // A number no decoder gave is read by none: the side is treated as unread.
        const format = formatOf(r.format) orelse return null;
        const reader = self.gpa.create(Reader) catch |err| switch (err) {
            error.OutOfMemory => return null,
        };
        reader.init(self.gpa, format, side, framing, sink) catch |err| switch (err) {
            error.MapsRefused, error.SideNotRead, error.FramingNotDeclared, error.Unverified, error.RawNotRead => {
                self.gpa.destroy(reader);
                return null;
            },
        };
        return .{ .ptr = reader, .vtable = &Reader.vtable };
    }

    fn accountOf(ptr: *anyopaque, host: []const u8, credential: []const u8) ?[]const u8 {
        const self: *Adapter = @ptrCast(@alignCast(ptr));
        // Each provider's subscription sign-in token is accepted strictly on that provider's own
        // hosts (`foreign-credential-on-a-secret-host`, B5).
        if (isOpenAiHost(host)) return chatgptAccount(credential, &account_buf);
        if (isAnthropicHost(host)) return anthropicAccount(credential, &account_buf);
        if (self.hosts.hasOf(google_extension, host)) return geminiAccount(credential, &account_buf);
        return null;
    }

    fn isModelHost(ptr: *anyopaque, host: []const u8) bool {
        const self: *Adapter = @ptrCast(@alignCast(ptr));
        return self.hosts.has(host);
    }
};

/// The shipped extension whose hosts take a Google sign-in's token: the Gemini API's.
const google_extension = "google";

/// The most model hosts kept, across the shipped extensions with a reading map.
pub const model_hosts_max = 16;
/// The longest host name (`extensions.manifest.validHost`).
const host_bytes_max = 253;

/// The model hosts the decoders here read calls to: the hosts each shipped extension that holds a
/// reading map (`decoders` in its manifest) allows (`presets.hosts`), read from the manifests the
/// build embeds. The boundary holds a limited computer's requests to one of them to its
/// model-host rules once the host is allowed and marked read. It never makes a host reachable or
/// read (`explicit-hosts-and-reading`).
pub const ModelHosts = struct {
    names: [model_hosts_max][host_bytes_max]u8 = undefined,
    lens: [model_hosts_max]u8 = undefined,
    /// The id of the shipped extension that names each host.
    owners: [model_hosts_max][]const u8 = undefined,
    n: usize = 0,
    /// Why the shipped manifests could not be read, if they could not. Every host is then a model
    /// host: a limited computer holds every request to a host it reads to the model-host rules
    /// rather than let one pass unread. No host then takes a sign-in's token by its extension.
    unread: ?ReadError = null,

    pub const ReadError = extensions.manifest.Error || error{
        /// The shipped extensions with a reading map allow more hosts than are kept.
        TooManyHosts,
    };

    /// The model hosts of the extensions Ravine ships. `gpa` holds each manifest while it is read.
    pub fn ofShipped(gpa: std.mem.Allocator) ModelHosts {
        var hosts: ModelHosts = .{};
        hosts.read(gpa) catch |err| {
            hosts.n = 0;
            hosts.unread = err;
        };
        return hosts;
    }

    fn read(hosts: *ModelHosts, gpa: std.mem.Allocator) ReadError!void {
        for (extensions.registry.shipped) |s| {
            var m = try extensions.manifest.parseAndValidate(gpa, s.bytes, null);
            defer m.deinit();
            if (m.decoders.len == 0) continue;
            for (m.hosts) |h| {
                if (hosts.n == model_hosts_max or h.len > host_bytes_max) return error.TooManyHosts;
                @memcpy(hosts.names[hosts.n][0..h.len], h);
                hosts.lens[hosts.n] = @intCast(h.len);
                hosts.owners[hosts.n] = s.id;
                hosts.n += 1;
            }
        }
    }

    fn name(hosts: *const ModelHosts, i: usize) []const u8 {
        return hosts.names[i][0..hosts.lens[i]];
    }

    /// Whether `host` is a model host, in any case, with or without the final dot.
    pub fn has(hosts: *const ModelHosts, host: []const u8) bool {
        if (hosts.unread != null) return true;
        const h = withoutFinalDot(host);
        for (0..hosts.n) |i| {
            if (std.ascii.eqlIgnoreCase(h, hosts.name(i))) return true;
        }
        return false;
    }

    /// Whether `host` is one the shipped extension `id` allows and reads calls to.
    pub fn hasOf(hosts: *const ModelHosts, id: []const u8, host: []const u8) bool {
        const h = withoutFinalDot(host);
        for (0..hosts.n) |i| {
            if (std.mem.eql(u8, hosts.owners[i], id) and std.ascii.eqlIgnoreCase(h, hosts.name(i))) return true;
        }
        return false;
    }
};

fn withoutFinalDot(host: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
}

/// The decoders' number for a format, as `Route.format` carries it.
pub fn formatNumber(f: dec.Format) u8 {
    return @backingInt(f);
}

/// The format a number names, or null for one no decoder gave.
pub fn formatOf(n: u8) ?dec.Format {
    for (std.enums.values(dec.Format)) |f| {
        if (formatNumber(f) == n) return f;
    }
    return null;
}

pub fn sideOf(side: model.Side) dec.Side {
    return switch (side) {
        .request => .request,
        .reply => .reply,
    };
}

pub fn framingOf(framing: model.Framing) dec.Framing {
    return switch (framing) {
        .json => .json,
        .events => .events,
        .messages => .messages,
    };
}

/// Where a body's facts and account lines go: the boundary's sink, one line each. On a request,
/// it also keeps each tool declared that may run past the computer's boundary, for the tool rules.
const LineSink = struct {
    sink: model.Sink,
    side: model.Side,
    buf: [line_max]u8 = undefined,
    tools: [model.tools_max]model.DeclaredTool = undefined,
    tools_len: u8 = 0,
    tools_overflow: bool = false,

    pub fn fact(self: *LineSink, f: facts.Fact) void {
        switch (f) {
            .tool_declared => |t| switch (self.side) {
                .request => self.keepTool(t),
                .reply => {},
            },
            else => {},
        }
        // A piece of a tool call's input, or its end, has no line of its own.
        const text = facts.asText(&self.buf, f) orelse return;
        self.sink.line(self.sink.ctx, self.side, text);
    }

    pub fn account(self: *LineSink, a: facts.Account) void {
        @memcpy(self.buf[0..account_prefix.len], account_prefix);
        const rest = self.buf[account_prefix.len..];
        const text = facts.accountText(rest, a);
        // When the line does not fit, `accountText` gives a short notice of its own instead,
        // which is copied in after the mark.
        if (text.ptr != rest.ptr) @memcpy(rest[0..text.len], text);
        self.sink.line(self.sink.ctx, self.side, self.buf[0 .. account_prefix.len + text.len]);
    }

    /// Keeps a tool the provider runs, or one of a kind Ravine does not know; past
    /// `model.tools_max`, only that there were more.
    fn keepTool(self: *LineSink, t: facts.ToolDeclared) void {
        const runs: model.DeclaredTool.Runs = switch (t.runs) {
            .program => return,
            .provider => .provider,
            .unknown => .unknown,
        };
        if (self.tools_len == model.tools_max) {
            self.tools_overflow = true;
            return;
        }
        self.tools[self.tools_len] = .of(runs, t.kind);
        self.tools_len += 1;
    }
};

const Body = dec.Body(LineSink);

/// One side of one call: a body and the sink it writes to, on the heap, since the body holds a
/// pointer to its sink.
const Reader = struct {
    gpa: std.mem.Allocator,
    lines: LineSink,
    body: Body,
    /// Whether the body ended: what a second `finish` reads is the first one's answer.
    finished: bool = false,

    const vtable: model.Reader.VTable = .{
        .plain = plain,
        .endDocument = endDocument,
        .finishRequest = finishRequest,
        .finishReply = finishReply,
        .release = release,
    };

    fn init(self: *Reader, gpa: std.mem.Allocator, format: dec.Format, side: model.Side, framing: model.Framing, sink: model.Sink) Body.InitError!void {
        self.gpa = gpa;
        self.lines = .{ .sink = sink, .side = side };
        self.finished = false;
        try self.body.init(format, sideOf(side), framingOf(framing), &self.lines);
    }

    fn of(ptr: *anyopaque) *Reader {
        return @ptrCast(@alignCast(ptr));
    }

    fn plain(ptr: *anyopaque, bytes: []const u8) void {
        const self = of(ptr);
        if (self.finished) return;
        self.body.plain(bytes);
    }

    fn endDocument(ptr: *anyopaque) void {
        const self = of(ptr);
        if (self.finished) return;
        self.body.endDocument();
    }

    fn finish(self: *Reader) void {
        if (self.finished) return;
        self.finished = true;
        self.body.finish();
    }

    fn finishRequest(ptr: *anyopaque) model.Unreadable!model.RequestRead {
        const self = of(ptr);
        self.finish();
        const read = self.body.request() catch |err| switch (err) {
            error.NotJson, error.TooDeep, error.NumberTooLong, error.CutShort, error.NoDocument, error.Malformed, error.TooLong => return error.Unreadable,
        };
        var out: model.RequestRead = .{
            .documents = read.documents,
            .lone_halves = read.lone_halves,
            .tools_past_boundary = read.toolsPastBoundary() or self.lines.tools_len > 0 or self.lines.tools_overflow,
            .declared_tools_len = self.lines.tools_len,
            // A count of tools past the boundary that the facts kept do not account for leaves a
            // tool the rules never saw: the call is then denied by no rule.
            .declared_tools_overflow = self.lines.tools_overflow or read.tools.provider + read.tools.unknown > self.lines.tools_len,
        };
        @memcpy(out.declared_tools[0..self.lines.tools_len], self.lines.tools[0..self.lines.tools_len]);
        return out;
    }

    fn finishReply(ptr: *anyopaque) model.ReplyRead {
        const self = of(ptr);
        self.finish();
        const read = self.body.reply();
        return .{ .documents = read.documents, .unread = read.unread, .lone_halves = read.lone_halves };
    }

    fn release(ptr: *anyopaque) void {
        const self = of(ptr);
        self.gpa.destroy(self);
    }
};

// --- The account a sign-in's token names.

/// The longest account id kept. A longer one names no account.
pub const account_max = 128;
/// The longest access token read: a ChatGPT access token is a few kilobytes.
pub const token_max = 16 << 10;

/// The answer of `accountOf`, by thread: the relay reads it before it asks again, and each
/// connection asks from a thread of its own. Valid until the next `accountOf` on the same thread.
threadlocal var account_buf: [account_max]u8 = undefined;

/// The claim of OpenAI's access tokens that holds the ChatGPT account.
const auth_claim = "https://api.openai.com/auth";

comptime {
    // The walker drops a key longer than it keeps: the claim's name must fit.
    std.debug.assert(auth_claim.len <= walk.key_max);
}

/// The token a credential carries: the whole value, or what follows `Bearer ` (one space, the
/// scheme in any case). The relay hands the value trimmed; any other space is in no token.
fn tokenOf(credential: []const u8) []const u8 {
    const scheme = "bearer ";
    if (credential.len > scheme.len and std.ascii.eqlIgnoreCase(credential[0..scheme.len], scheme)) return credential[scheme.len..];
    return credential;
}

/// Whether `host` is one of OpenAI's, where a ChatGPT sign-in's token goes: `openai.com`,
/// `chatgpt.com` and the names under them, in any case, with or without the final dot.
pub fn isOpenAiHost(host: []const u8) bool {
    return hostInDomains(host, &.{ "openai.com", "chatgpt.com" });
}

/// Whether `host` is one of Anthropic's (`anthropic.com` and its subdomains).
pub fn isAnthropicHost(host: []const u8) bool {
    return hostInDomains(host, &.{"anthropic.com"});
}

fn hostInDomains(host: []const u8, domains: []const []const u8) bool {
    const h = withoutFinalDot(host);
    for (domains) |domain| {
        if (std.ascii.eqlIgnoreCase(h, domain)) return true;
        if (h.len > domain.len + 1 and h[h.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(h[h.len - domain.len ..], domain)) return true;
    }
    return false;
}

/// The one string a token holds at a place, up to `max_len` bytes: refused when it is written
/// twice, is not a string, is longer, or lies in an array.
fn StringClaim(comptime max_len: usize) type {
    return struct {
        buf: [max_len]u8 = undefined,
        len: usize = 0,
        taking: bool = false,
        found: u32 = 0,
        refused: bool = false,

        fn take(self: *@This(), depth: usize, want_depth: usize, v: walk.Value) void {
            if (depth != want_depth) {
                if (v.carries()) self.refused = true;
                return;
            }
            switch (v) {
                .string => |piece| {
                    if (!self.taking) {
                        self.taking = true;
                        self.found += 1;
                        self.len = 0;
                    }
                    if (piece.bytes.len > max_len - self.len) {
                        self.refused = true;
                    } else {
                        @memcpy(self.buf[self.len..][0..piece.bytes.len], piece.bytes);
                        self.len += piece.bytes.len;
                    }
                    if (piece.last) self.taking = false;
                },
                .begin, .number, .bool => self.refused = true,
                .end, .null => {},
            }
        }

        fn slice(self: *const @This()) ?[]const u8 {
            if (self.refused or self.found != 1 or self.taking or self.len == 0) return null;
            return self.buf[0..self.len];
        }
    };
}

/// Reads `header.alg` and the one account id `Spec.paths` names from a streaming JWT reader,
/// refusing duplicate keys, array wrappers, non-strings, empty values, or values past `account_max`.
fn ClaimSink(comptime Spec: type) type {
    return struct {
        const Self = @This();
        const Key = Spec.Key;
        const Walker = walk.Walker(Key, Self);

        w: Walker = undefined,
        alg: StringClaim(32) = .{},
        claims: [Spec.paths.len]StringClaim(account_max) = @splat(.{}),

        pub fn value(self: *Self, w: *Walker, v: walk.Value) void {
            const p = w.path();
            if (walk.is(Key, p, &.{ .header, .alg })) {
                self.alg.take(w.depth, 2, v);
                return;
            }
            inline for (Spec.paths, 0..) |target, i| {
                if (walk.is(Key, p, target)) {
                    self.claims[i].take(w.depth, target.len, v);
                    return;
                }
            }
        }

        pub fn raw(_: *Self, _: []const u8) void {}

        pub fn twice(self: *Self, key: Key) void {
            if (self.w.n_keys == 0) return;
            switch (self.w.keys[0]) {
                .header => switch (key) {
                    .alg => self.alg.refused = true,
                    else => {},
                },
                .payload => switch (key) {
                    .unknown, .header, .payload, .alg => {},
                    else => {
                        inline for (Spec.paths, 0..) |_, i| self.claims[i].refused = true;
                    },
                },
                else => {},
            }
        }
    };
}

/// Extracts `Spec`'s account id from a strictly formatted signed JWT (`alg != none`, three
/// canonical base64url segments, valid UTF-8 JSON objects with no lone UTF-16 surrogates), copied
/// into `out`; null when the token names none, or names one in a way two readers could read apart.
///
/// The signature is not checked here, and need not be for what this answer decides, which is only
/// whether a request may carry the token to its provider's hosts: the provider checks it. A token
/// made up or changed inside the computer to name this computer's account fails there (401) and
/// carries nothing out, and a real token of another account carries that account's id, signed,
/// which matches no sign-in of this computer and is refused at the boundary.
fn extractJwtClaims(comptime Spec: type, credential: []const u8, out: *[account_max]u8) ?[]const u8 {
    const token = tokenOf(credential);
    if (token.len == 0 or token.len > token_max) return null;
    var sink: ClaimSink(Spec) = .{};
    sink.w = ClaimSink(Spec).Walker.init(&sink);
    var jwt: dec.jwt_claim.Reader = .{};
    jwt.feed(token, &sink.w) catch |err| switch (err) {
        error.Malformed, error.TooLong, error.Syntax, error.TooDeep, error.NumberTooLong => return null,
    };
    jwt.finish(&sink.w) catch |err| switch (err) {
        error.Malformed, error.TooLong, error.Syntax, error.TooDeep, error.NumberTooLong => return null,
    };
    if (jwt.loneHalves() > 0 or sink.w.loneHalves() > 0) return null;
    const alg = sink.alg.slice() orelse return null;
    if (std.ascii.eqlIgnoreCase(alg, "none")) return null;
    var chosen: ?[]const u8 = null;
    for (&sink.claims) |*c| {
        if (c.refused or c.found > 1 or c.taking or (c.found == 1 and c.len == 0)) return null;
        if (chosen == null) {
            if (c.slice()) |s| chosen = s;
        }
    }
    const id = chosen orelse return null;
    @memcpy(out[0..id.len], id);
    return out[0..id.len];
}

const ChatgptSpec = struct {
    const Key = enum { unknown, header, payload, alg, @"https://api.openai.com/auth", chatgpt_account_id };
    const paths = &[_][]const Key{&.{ .payload, .@"https://api.openai.com/auth", .chatgpt_account_id }};
};

const AnthropicSpec = struct {
    const Key = enum { unknown, header, payload, alg, org_uuid, account_uuid };
    const paths = &[_][]const Key{ &.{ .payload, .org_uuid }, &.{ .payload, .account_uuid } };
};

const GeminiSpec = struct {
    const Key = enum { unknown, header, payload, alg, sub };
    const paths = &[_][]const Key{&.{ .payload, .sub }};
};

pub fn chatgptAccount(credential: []const u8, out: *[account_max]u8) ?[]const u8 {
    return extractJwtClaims(ChatgptSpec, credential, out);
}

pub fn anthropicAccount(credential: []const u8, out: *[account_max]u8) ?[]const u8 {
    return extractJwtClaims(AnthropicSpec, credential, out);
}

pub fn geminiAccount(credential: []const u8, out: *[account_max]u8) ?[]const u8 {
    return extractJwtClaims(GeminiSpec, credential, out);
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// What the boundary's sink was handed, line by line, each with its side.
const Lines = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn sink(self: *Lines) model.Sink {
        return .{ .ctx = self, .line = line };
    }

    fn line(ctx: *anyopaque, side: model.Side, text: []const u8) void {
        const self: *Lines = @ptrCast(@alignCast(ctx));
        self.write(side, text) catch |err| switch (err) {
            error.OutOfMemory => self.failed = true,
        };
    }

    fn write(self: *Lines, side: model.Side, text: []const u8) error{OutOfMemory}!void {
        try self.out.appendSlice(testing.allocator, @tagName(side));
        try self.out.append(testing.allocator, ' ');
        try self.out.appendSlice(testing.allocator, text);
        try self.out.append(testing.allocator, '\n');
    }

    fn has(self: *const Lines, want: []const u8) bool {
        return std.mem.find(u8, self.out.items, want) != null;
    }

    fn deinit(self: *Lines) void {
        self.out.deinit(testing.allocator);
    }
};

/// A request read through the boundary's table, in pieces of `step` bytes.
fn readRequest(d: model.Decoders, path: []const u8, framing: model.Framing, docs: []const []const u8, step: usize, lines: *Lines) error{ NoRoute, NoReader }!model.Unreadable!model.RequestRead {
    const r = d.route(path) orelse return error.NoRoute;
    const reader = d.open(r, .request, framing, lines.sink()) orelse return error.NoReader;
    defer reader.release();
    for (docs) |doc| {
        var at: usize = 0;
        while (at < doc.len) : (at += step) reader.plain(doc[at..@min(doc.len, at + step)]);
        switch (framing) {
            .messages => reader.endDocument(),
            .json, .events => {},
        }
    }
    return reader.finishRequest();
}

test "each format's request is routed, read and written as lines, the account apart from the facts" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    // The Responses sample turns on `web_search`, which OpenAI runs.
    const cases = [_]struct { path: []const u8, name: []const u8, body: []const u8, want: []const u8, past: bool }{
        .{ .path = "/v1/messages", .name = "anthropic-messages", .body = dec.samples.anthropic.sample_request, .want = "request model_asked=claude-fable-5-2\n", .past = false },
        .{ .path = "/v1/responses", .name = "openai-responses", .body = dec.samples.responses.sample_request, .want = "request tool_declared index=2 runs=provider kind=web_search name=\n", .past = true },
        .{ .path = "/v1/chat/completions", .name = "openai-chat", .body = dec.samples.chat.sample_request, .want = "request model_asked=", .past = false },
        .{ .path = "/v1beta/models/gemini-3-pro:generateContent", .name = "gemini", .body = dec.samples.gemini.sample_request, .want = "request ", .past = false },
    };
    for (cases) |case| {
        const r = d.route(case.path) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.name, r.name);
        for ([_]usize{ case.body.len, 1, 7 }) |step| {
            var lines: Lines = .{};
            defer lines.deinit();
            const read = try (try readRequest(d, case.path, .json, &.{case.body}, step, &lines));
            try testing.expect(!lines.failed);
            try testing.expectEqual(@as(u64, 1), read.documents);
            try testing.expectEqual(case.past, read.tools_past_boundary);
            try testing.expect(lines.has(case.want));
            // Every line of the program's account is marked, and none is written bare.
            try testing.expect(lines.has("request program.messages="));
            try testing.expect(!lines.has("request messages="));
        }
    }
    try testing.expectEqual(@as(?model.Route, null), d.route("/v1/messages/batches"));
    try testing.expectEqual(@as(?model.Route, null), d.route("/v1beta/cachedContents"));
}

test "the model hosts are exactly the providers' API hosts, in any case, with or without the final dot" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    for ([_][]const u8{ "api.anthropic.com", "api.openai.com", "chatgpt.com", "generativelanguage.googleapis.com", "API.Anthropic.com", "chatgpt.com." }) |host| {
        try testing.expect(d.isModelHost(host));
    }
    for ([_][]const u8{ "anthropic.com", "console.anthropic.com", "openai.com", "auth.openai.com", "www.chatgpt.com", "googleapis.com", "api.typeform.com", "api.github.com", "", "." }) |host| {
        try testing.expect(!d.isModelHost(host));
    }
}

test "the model hosts are the hosts of each shipped extension with a reading map, and no other" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    try testing.expectEqual(@as(?ModelHosts.ReadError, null), adapter.hosts.unread);
    var with_maps: usize = 0;
    for (extensions.registry.shipped) |s| {
        var m = try extensions.manifest.parseAndValidate(testing.allocator, s.bytes, null);
        defer m.deinit();
        for (m.hosts) |h| try testing.expectEqual(m.decoders.len > 0, d.isModelHost(h));
        if (m.decoders.len > 0) with_maps += m.hosts.len;
    }
    try testing.expectEqual(with_maps, adapter.hosts.n);
    // A Google sign-in's token goes to the hosts of Google's extension alone.
    try testing.expect(adapter.hosts.hasOf("google", "generativelanguage.googleapis.com."));
    try testing.expect(!adapter.hosts.hasOf("google", "api.openai.com"));
    try testing.expect(!adapter.hosts.hasOf("openai", "generativelanguage.googleapis.com"));
}

test "planted: model hosts that cannot be read make every host a model host, and none take a token by its extension" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const hosts = ModelHosts.ofShipped(failing.allocator());
    try testing.expectEqual(@as(?ModelHosts.ReadError, error.OutOfMemory), hosts.unread);
    for ([_][]const u8{ "api.anthropic.com", "api.github.com", "example.org" }) |h| try testing.expect(hosts.has(h));
    try testing.expect(!hosts.hasOf("google", "generativelanguage.googleapis.com"));
}

test "a route keeps the format's number and the model a Gemini path names" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    for (std.enums.values(dec.Format)) |f| {
        try testing.expectEqual(@as(?dec.Format, f), formatOf(formatNumber(f)));
    }
    try testing.expectEqual(@as(?dec.Format, null), formatOf(200));
    const g = d.route("/v1beta/models/gemini-3-pro:streamGenerateContent") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("gemini-3-pro", g.model orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?dec.Format, .gemini), formatOf(g.format));
    const a = d.route("/api/anthropic/v1/messages") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?[]const u8, null), a.model);
    // A number no decoder gave opens no reader: the side stays unread.
    var lines: Lines = .{};
    defer lines.deinit();
    try testing.expectEqual(@as(?model.Reader, null), d.open(.{ .format = 99, .name = "x" }, .request, .json, lines.sink()));
}

test "a tool the provider runs is past the boundary, in every format" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const cases = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "/v1/messages", .body =
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","name":"web_search"}],"messages":[{"role":"user","content":"hi"}]}
        },
        .{ .path = "/v1/responses", .body =
        \\{"model":"m","tools":[{"type":"web_search"}],"input":"hi"}
        },
        .{ .path = "/v1beta/models/gemini-3-pro:generateContent", .body =
        \\{"tools":[{"googleSearch":{}}],"contents":[{"role":"user","parts":[{"text":"hi"}]}]}
        },
    };
    for (cases) |case| {
        var lines: Lines = .{};
        defer lines.deinit();
        const read = try (try readRequest(d, case.path, .json, &.{case.body}, case.body.len, &lines));
        try testing.expect(read.tools_past_boundary);
        try testing.expect(lines.has("runs=provider"));
    }
}

test "a request that cannot be read is refused, whatever the reason" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const bad = [_][]const u8{
        "{\"model\":\"m\",", // cut short
        "not json at all",
        "", // no document
        "{\"model\":\"m\"}{", // a second document cut
    };
    for (bad) |body| {
        var lines: Lines = .{};
        defer lines.deinit();
        try testing.expectError(error.Unreadable, try readRequest(d, "/v1/messages", .json, &.{body}, 3, &lines));
    }
    // Deeper than the tokenizer holds.
    var deep: [dec.json.depth_max + 10]u8 = @splat('[');
    var lines: Lines = .{};
    defer lines.deinit();
    try testing.expectError(error.Unreadable, try readRequest(d, "/v1/chat/completions", .json, &.{&deep}, deep.len, &lines));
    // A reader of a reply reads no request.
    const r = d.route("/v1/messages") orelse return error.TestUnexpectedResult;
    const reply = d.open(r, .reply, .json, lines.sink()) orelse return error.TestUnexpectedResult;
    defer reply.release();
    reply.plain(dec.samples.anthropic.sample_reply);
    try testing.expectError(error.Unreadable, reply.finishRequest());
}

test "a reply is read as JSON, as events and as WebSocket messages" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const r = d.route("/v1/messages") orelse return error.TestUnexpectedResult;

    var json_lines: Lines = .{};
    defer json_lines.deinit();
    const one = d.open(r, .reply, .json, json_lines.sink()) orelse return error.TestUnexpectedResult;
    one.plain(dec.samples.anthropic.sample_reply);
    const read_one = one.finishReply();
    one.release();
    try testing.expectEqual(@as(u64, 1), read_one.documents);
    try testing.expectEqual(@as(u64, 0), read_one.unread);
    try testing.expect(json_lines.has("reply model_answered=claude-fable-5-2-20261101\n"));
    try testing.expect(json_lines.has("reply tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash\n"));

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    for (dec.samples.anthropic.sample_stream) |doc| {
        try stream.appendSlice(testing.allocator, "event: message\ndata: ");
        try stream.appendSlice(testing.allocator, doc);
        try stream.appendSlice(testing.allocator, "\n\n");
    }
    var event_lines: Lines = .{};
    defer event_lines.deinit();
    const events = d.open(r, .reply, .events, event_lines.sink()) orelse return error.TestUnexpectedResult;
    var at: usize = 0;
    while (at < stream.items.len) : (at += 5) events.plain(stream.items[at..@min(stream.items.len, at + 5)]);
    const read_events = events.finishReply();
    // A second finish answers as the first did.
    try testing.expectEqual(read_events, events.finishReply());
    events.release();
    try testing.expectEqual(@as(u64, dec.samples.anthropic.sample_stream.len), read_events.documents);
    try testing.expectEqual(@as(u64, 0), read_events.unread);
    try testing.expect(event_lines.has("reply model_answered=claude-fable-5-2-20261101\n"));

    var ws_lines: Lines = .{};
    defer ws_lines.deinit();
    const ws = d.open(r, .reply, .messages, ws_lines.sink()) orelse return error.TestUnexpectedResult;
    for (dec.samples.anthropic.sample_stream) |doc| {
        ws.plain(doc);
        ws.endDocument();
    }
    ws.plain("not json");
    ws.endDocument();
    const read_ws = ws.finishReply();
    ws.release();
    try testing.expectEqual(@as(u64, dec.samples.anthropic.sample_stream.len + 1), read_ws.documents);
    try testing.expectEqual(@as(u64, 1), read_ws.unread);
    try testing.expectEqualStrings(event_lines.out.items, ws_lines.out.items);
}

/// The tool rules of shipped extension `id`, as the boundary reads them, in `out`; `m` keeps
/// their texts.
fn shippedToolRules(m: *extensions.manifest.Manifest, id: []const u8, out: []boundary.rules.Rule) ![]const boundary.rules.Rule {
    const s = for (extensions.registry.shipped) |s| {
        if (std.mem.eql(u8, s.id, id)) break s;
    } else return error.TestUnexpectedResult;
    m.* = try extensions.manifest.parseAndValidate(testing.allocator, s.bytes, null);
    for (m.rules, out[0..m.rules.len]) |r, *o| o.* = .{
        .id = r.id,
        .host = r.host,
        .action = switch (r.action) {
            .allow => .allow,
            .hold => .hold,
            .deny => .deny,
        },
        .tool = switch (r.match) {
            .any => .any,
            .equals => |k| .{ .equals = k },
            .versioned_prefix => |k| .{ .versioned_prefix = k },
        },
    };
    return out[0..m.rules.len];
}

/// The verdict of `rules` on the tools a request to `host` read on `path` turns on.
fn toolVerdictOf(d: model.Decoders, rules: []const boundary.rules.Rule, host: []const u8, path: []const u8, body: []const u8) !struct { v: boundary.rules.ToolVerdict, read: model.RequestRead } {
    var lines: Lines = .{};
    defer lines.deinit();
    const read = try (try readRequest(d, path, .json, &.{body}, 7, &lines));
    var buf: [model.tools_max]boundary.rules.Tool = undefined;
    return .{ .v = boundary.rules.decideTools(rules, host, model.ruledTools(read.tools(), &buf), read.toolsOverflow()), .read = read };
}

test "a request keeps each tool past the boundary for the tool rules: its kind, and whether it could be read" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var lines: Lines = .{};
    defer lines.deinit();
    const body =
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","name":"web_search"},{"name":"read_file","input_schema":{}},
        \\{"type":"web_fetch_20250910","name":"web_fetch"},{"type":"brand_new_tool_2030","name":"x"},{"type":7,"name":"y"}],"messages":[]}
    ;
    const read = try (try readRequest(d, "/v1/messages", .json, &.{body}, 5, &lines));
    try testing.expect(read.tools_past_boundary);
    try testing.expect(!read.toolsOverflow());
    // The tool the program runs is not kept.
    const tools = read.tools();
    try testing.expectEqual(@as(usize, 4), tools.len);
    try testing.expectEqualStrings("web_search_20250305", tools[0].kind());
    try testing.expect(!tools[0].unclear);
    try testing.expectEqualStrings("web_fetch_20250910", tools[1].kind());
    try testing.expect(tools[2].unclear);
    try testing.expectEqualStrings("brand_new_tool_2030", tools[2].kind());
    try testing.expect(tools[3].unclear and tools[3].kind().len == 0);

    // Past the most kept: the call is denied by no rule.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, "{\"model\":\"m\",\"tools\":[");
    for (0..model.tools_max + 1) |i| {
        if (i > 0) try many.append(testing.allocator, ',');
        try many.appendSlice(testing.allocator, "{\"type\":\"web_search_20250305\",\"name\":\"s\"}");
    }
    try many.appendSlice(testing.allocator, "],\"messages\":[]}");
    var many_lines: Lines = .{};
    defer many_lines.deinit();
    const big = try (try readRequest(d, "/v1/messages", .json, &.{many.items}, 64, &many_lines));
    try testing.expectEqual(@as(usize, model.tools_max), big.tools().len);
    try testing.expect(big.toolsOverflow());
}

test "the shipped tool rules: Anthropic's web search goes on, its web fetch is held, and a tool written so two readers differ is denied, never held" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var m: extensions.manifest.Manifest = undefined;
    var buf: [8]boundary.rules.Rule = undefined;
    const rules = try shippedToolRules(&m, "anthropic", &buf);
    defer m.deinit();
    const host = "api.anthropic.com";
    const search = try toolVerdictOf(d, rules, host, "/v1/messages",
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","name":"web_search"}],"messages":[]}
    );
    try testing.expectEqual(boundary.rules.Action.allow, search.v.action);
    try testing.expectEqualStrings("allow-anthropic-web-search", rules[search.v.rule orelse return error.TestUnexpectedResult].id);
    const both = try toolVerdictOf(d, rules, host, "/v1/messages",
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","name":"web_search"},{"type":"web_fetch_20250910","name":"web_fetch"}],"messages":[]}
    );
    try testing.expectEqual(boundary.rules.Action.hold, both.v.action);
    try testing.expectEqualStrings("hold-anthropic-web-fetch", rules[both.v.rule orelse return error.TestUnexpectedResult].id);
    try testing.expectEqualStrings("web_fetch_20250910", both.read.tools()[both.v.tool orelse return error.TestUnexpectedResult].kind());
    // A tool the shipped rules do not name is denied by no rule.
    const code = try toolVerdictOf(d, rules, host, "/v1/messages",
        \\{"model":"m","max_tokens":5,"tools":[{"type":"code_execution_20250825","name":"code"}],"messages":[]}
    );
    try testing.expectEqual(boundary.rules.Action.deny, code.v.action);
    try testing.expect(code.v.rule == null);
    // A `type` written twice, once with its name escaped, or as no string: the kind cannot be
    // read, so it may be any tool, and neither an allow nor a hold counts for it: it is denied
    // by no rule, as a tool no rule names is. A hold would ask about the kind it names and
    // forward whatever the provider reads instead.
    for ([_][]const u8{
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_fetch_20250910","type":"code_execution_20250825","name":"c"}],"messages":[]}
        ,
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_fetch_20250910","\u0074ype":"code_execution_20250825","name":"c"}],"messages":[]}
        ,
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","type":"web_fetch_20250910","name":"w"}],"messages":[]}
        ,
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","\u0074ype":"web_fetch_20250910","name":"w"}],"messages":[]}
        ,
        \\{"model":"m","max_tokens":5,"tools":[{"type":["web_search_20250305"],"name":"w"}],"messages":[]}
        ,
        \\{"model":"m","max_tokens":5,"tools":[{"type":null,"name":"w"}],"messages":[]}
        ,
    }) |body| {
        errdefer std.debug.print("body: {s}\n", .{body});
        const got = try toolVerdictOf(d, rules, host, "/v1/messages", body);
        try testing.expectEqual(boundary.rules.Action.deny, got.v.action);
        try testing.expect(got.v.rule == null);
        try testing.expect(got.read.tools()[0].unclear);
        const allow_only = try toolVerdictOf(d, rules[0..1], host, "/v1/messages", body);
        try testing.expectEqual(boundary.rules.Action.deny, allow_only.v.action);
        try testing.expect(allow_only.v.rule == null);
    }
}

test "the shipped tool rules: Google's search goes on and its URL context is held, in either spelling" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var m: extensions.manifest.Manifest = undefined;
    var buf: [8]boundary.rules.Rule = undefined;
    const rules = try shippedToolRules(&m, "google", &buf);
    defer m.deinit();
    const host = "generativelanguage.googleapis.com";
    const path = "/v1beta/models/gemini-3-pro:generateContent";
    const search = try toolVerdictOf(d, rules, host, path,
        \\{"tools":[{"googleSearch":{}}],"contents":[{"role":"user","parts":[{"text":"hi"}]}]}
    );
    try testing.expectEqual(boundary.rules.Action.allow, search.v.action);
    try testing.expectEqualStrings("allow-google-search", rules[search.v.rule orelse return error.TestUnexpectedResult].id);
    for ([_]struct { body: []const u8, rule: []const u8, kind: []const u8 }{
        .{ .body =
        \\{"tools":[{"googleSearch":{}},{"urlContext":{}}],"contents":[{"role":"user","parts":[{"text":"hi"}]}]}
        , .rule = "hold-google-url-context", .kind = "urlContext" },
        .{ .body =
        \\{"tools":[{"google_search":{}},{"url_context":{}}],"contents":[{"role":"user","parts":[{"text":"hi"}]}]}
        , .rule = "hold-google-url-context-snake-case", .kind = "url_context" },
    }) |case| {
        const got = try toolVerdictOf(d, rules, host, path, case.body);
        try testing.expectEqual(boundary.rules.Action.hold, got.v.action);
        try testing.expectEqualStrings(case.rule, rules[got.v.rule orelse return error.TestUnexpectedResult].id);
        try testing.expectEqualStrings(case.kind, got.read.tools()[got.v.tool orelse return error.TestUnexpectedResult].kind());
    }
}

test "a request sent as WebSocket messages is read message by message" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var lines: Lines = .{};
    defer lines.deinit();
    const docs = [_][]const u8{
        \\{"type":"response.create","model":"gpt-6","input":"hi"}
        ,
        \\{"type":"response.create","model":"gpt-6","tools":[{"type":"file_search"}],"input":"again"}
        ,
    };
    const read = try (try readRequest(d, "/v1/responses", .messages, &docs, 4, &lines));
    try testing.expectEqual(@as(u64, 2), read.documents);
    try testing.expect(read.tools_past_boundary);
}

test "a fact with control characters is written escaped, and never too long for its line" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var lines: Lines = .{};
    defer lines.deinit();
    const body = "{\"model\":\"evil\\nmodel_asked=forged\\u001b[2J\",\"max_tokens\":1,\"messages\":[]}";
    _ = try (try readRequest(d, "/v1/messages", .json, &.{body}, body.len, &lines));
    try testing.expect(lines.has("request model_asked=evil\\u000amodel_asked=forged\\u001b[2J\n"));
    try testing.expect(!lines.has("\nmodel_asked=forged"));
    var sink_lines: Lines = .{};
    defer sink_lines.deinit();
    var ls: LineSink = .{ .sink = sink_lines.sink(), .side = .request };
    // A control character takes six bytes escaped: a tool call at the decoders' longest kind (32),
    // id and name (128 each) still fits the line.
    const kind: [32]u8 = @splat(0x01);
    const long: [128]u8 = @splat(0x01);
    ls.fact(.{ .tool_call = .{ .index = 0, .kind = &kind, .id = &long, .name = &long, .runs = .program } });
    ls.account(.{ .tool_result = .{ .id = &long, .bytes = 3 } });
    try testing.expect(!sink_lines.has("too long"));
    const huge: [line_max]u8 = @splat(0x01);
    ls.fact(.{ .model_asked = &huge });
    ls.account(.{ .client_tag = &huge });
    try testing.expect(sink_lines.has("request (a fact too long to write)\n"));
    try testing.expect(sink_lines.has("request program.(an account too long to write)\n"));
}

/// A token `<header>.<payload>.<signature>`, each segment base64url without padding.
fn makeTokenWith(buf: []u8, header: []const u8, payload: []const u8, signature: []const u8) []const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    var at: usize = 0;
    for ([_][]const u8{ header, payload, signature }, 0..) |part, i| {
        if (i > 0) {
            buf[at] = '.';
            at += 1;
        }
        at += enc.encode(buf[at..], part).len;
    }
    return buf[0..at];
}

/// A token signed with RS256, whose signature is not checked here.
fn makeToken(buf: []u8, payload: []const u8) []const u8 {
    return makeTokenWith(buf, "{\"alg\":\"RS256\",\"typ\":\"JWT\"}", payload, "signature-bytes");
}

test "a sign-in's renewed token names the same account, and another account's does not" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    const t1 = makeToken(&b1, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\",\"chatgpt_plan_type\":\"pro\"},\"exp\":2}");
    const t2 = makeToken(&b2, "{\"exp\":3,\"https://api.openai.com/auth\":{\"chatgpt_plan_type\":\"pro\",\"chatgpt_account_id\":\"acct-1\"}}");
    const t3 = makeToken(&b3, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-2\"},\"exp\":2}");
    var header: [600]u8 = undefined;
    const bearer = try std.fmt.bufPrint(&header, "Bearer {s}", .{t1});
    try testing.expectEqualStrings("acct-1", d.accountOf("chatgpt.com", bearer) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-1", d.accountOf("chatgpt.com", t2) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-2", d.accountOf("chatgpt.com", t3) orelse return error.TestUnexpectedResult);
    // The answer is the thread's own copy: the credential's bytes may go.
    const got = d.accountOf("chatgpt.com", t1) orelse return error.TestUnexpectedResult;
    @memset(&b1, 'x');
    try testing.expectEqualStrings("acct-1", got);
}

test "a credential that names no account, or names one doubtfully, names none" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const long_id: [account_max + 1]u8 = @splat('a');
    const payloads = [_][]const u8{
        // Not where the claim is.
        "{\"chatgpt_account_id\":\"acct-1\"}",
        "{\"https://api.openai.com/auth\":[{\"chatgpt_account_id\":\"acct-1\"}]}",
        "{\"x\":{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}}",
        "{\"https://api.openai.com/auth\":{\"inner\":{\"chatgpt_account_id\":\"acct-1\"}}}",
        // Two readers could read two accounts.
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\",\"chatgpt_account_id\":\"acct-2\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"},\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-2\"}}",
        // Not a string, empty, too long, cut.
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":7}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"" ++ long_id ++ "\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}",
        "[]",
    };
    for (payloads) |p| {
        var b: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeToken(&b, p)));
    }
    const plain = [_][]const u8{ "", "sk-proj-abc", "Bearer sk-ant-oat01-xyz", "a.!!!.b", "a.b", "a.b.c.d", "Basic dXNlcjpwYXNz" };
    for (plain) |c| try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", c));
    var long: [token_max + 10]u8 = @splat('a');
    long[10] = '.';
    long[20] = '.';
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", &long));
}

test "a token is read only on OpenAI's hosts, and only when written strictly" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const claim = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}";
    var b: [1024]u8 = undefined;
    const good = makeToken(&b, claim);
    for ([_][]const u8{ "chatgpt.com", "api.openai.com", "API.OpenAI.com.", "ab.chatgpt.com" }) |host| {
        try testing.expectEqualStrings("acct-1", d.accountOf(host, good) orelse return error.TestUnexpectedResult);
    }
    for ([_][]const u8{ "api.anthropic.com", "evilopenai.com", "openai.com.evil.net", "chatgpt.co", "", "." }) |host| {
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf(host, good));
    }
    var c: [1024]u8 = undefined;
    const refused = [_][]const u8{
        // alg none, in any case, or missing, empty, twice, not a string.
        makeTokenWith(&c, "{\"alg\":\"none\"}", claim, "s"),
    };
    for (refused) |t| try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", t));
    const headers = [_][]const u8{
        "{\"alg\":\"NoNe\"}",
        "{\"typ\":\"JWT\"}",
        "{\"alg\":\"\"}",
        "{\"alg\":\"RS256\",\"alg\":\"none\"}",
        "{\"alg\":7}",
        "{\"x\":{\"alg\":\"RS256\"}}",
        "{\"alg\":\"RS\\ud800\"}",
        "not json",
    };
    for (headers) |h| {
        var hb: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeTokenWith(&hb, h, claim, "sig")));
    }
    // A payload with bytes that are not UTF-8, or a UTF-16 half alone.
    const payloads = [_][]const u8{
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-\xff\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"},\"x\":\"\\ud800\"}",
    };
    for (payloads) |p| {
        var pb: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeToken(&pb, p)));
    }
    // Segments not written one way only: an empty signature, padding, a stray character,
    // whitespace, a length no bytes give, bits past the last byte, a fourth segment.
    var e: [1024]u8 = undefined;
    const empty_sig = makeTokenWith(&e, "{\"alg\":\"RS256\"}", claim, "");
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", empty_sig));
    var forms: [7][1100]u8 = undefined;
    const variants = [_][]const u8{ "=", "==", " ", "!", "A", "AB", ".sig" };
    for (variants, &forms) |v, *f| {
        @memcpy(f[0..good.len], good);
        @memcpy(f[good.len..][0..v.len], v);
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", f[0 .. good.len + v.len]));
    }
}

test "a line at the sink's longest, of characters and backslashes, reaches the record whole and valid" {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.Pipe;
    defer _ = std.c.close(fds[0]);
    var record: boundary.record.Record = .{ .fd = fds[1], .gpa = testing.allocator, .computer = "c1" };
    var rs: boundary.relay.RecordSink = .{ .record = &record, .conn = 1, .request = 2 };
    var ls: LineSink = .{ .sink = rs.sink(), .side = .request };
    // 500 backslashes, each written `\\` on the line and `\\\\` in the record, and 500 "é".
    var text: [1500]u8 = undefined;
    @memset(text[0..500], '\\');
    for (0..500) |i| @memcpy(text[500 + 2 * i ..][0..2], "é");
    ls.fact(.{ .model_asked = &text });
    _ = std.c.close(fds[1]);
    var got: [8192]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const rc = std.c.read(fds[0], got[n..].ptr, got.len - n);
        if (rc <= 0) break;
        n += @intCast(rc);
    }
    const line = got[0..n];
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    const fact = switch (parsed.value) {
        .object => |o| o.get("fact") orelse return error.TestUnexpectedResult,
        else => return error.TestUnexpectedResult,
    };
    var want: [2100]u8 = undefined;
    const prefix = "model_asked=";
    @memcpy(want[0..prefix.len], prefix);
    @memset(want[prefix.len..][0..1000], '\\');
    @memcpy(want[prefix.len + 1000 ..][0..1000], text[500..]);
    switch (fact) {
        .string => |s| try testing.expectEqualStrings(want[0 .. prefix.len + 2000], s),
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(prefix.len + 2000 <= line_max);
}

test "Anthropic and Gemini subscription JWTs extract account ids strictly on their own hosts" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var b1: [1024]u8 = undefined;
    var b2: [1024]u8 = undefined;
    var b3: [1024]u8 = undefined;
    const ant_org = makeToken(&b1, "{\"org_uuid\":\"org-ant-42\",\"exp\":9}");
    const ant_acct = makeToken(&b2, "{\"account_uuid\":\"acct-ant-7\",\"exp\":9}");
    const google_sub = makeToken(&b3, "{\"sub\":\"goog-sub-99\",\"exp\":9}");

    try testing.expectEqualStrings("org-ant-42", d.accountOf("api.anthropic.com", ant_org) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-ant-7", d.accountOf("api.anthropic.com", ant_acct) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", ant_org));
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("evil.example.com", ant_org));

    try testing.expectEqualStrings("goog-sub-99", d.accountOf("generativelanguage.googleapis.com", google_sub) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.anthropic.com", google_sub));
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", google_sub));
}

test "LOW-1: Anthropic OAuth JWT with both org_uuid and account_uuid returns org_uuid and rejects duplicates" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var b1: [1024]u8 = undefined;
    var b2: [1024]u8 = undefined;
    var b3: [1024]u8 = undefined;
    var b4: [1024]u8 = undefined;
    var b5: [1024]u8 = undefined;
    var b6: [1024]u8 = undefined;
    const both_org_first = makeToken(&b1, "{\"org_uuid\":\"org-ant-42\",\"account_uuid\":\"acct-ant-7\",\"exp\":9}");
    const both_acct_first = makeToken(&b2, "{\"account_uuid\":\"acct-ant-7\",\"org_uuid\":\"org-ant-42\",\"exp\":9}");
    const null_org = makeToken(&b3, "{\"org_uuid\":null,\"account_uuid\":\"acct-ant-7\",\"exp\":9}");
    const dup_org = makeToken(&b4, "{\"org_uuid\":\"org-ant-42\",\"org_uuid\":\"org-ant-99\",\"exp\":9}");
    const dup_acct = makeToken(&b5, "{\"org_uuid\":\"org-ant-42\",\"account_uuid\":\"acct-1\",\"account_uuid\":\"acct-2\",\"exp\":9}");
    const bad_acct = makeToken(&b6, "{\"org_uuid\":\"org-ant-42\",\"account_uuid\":7,\"exp\":9}");

    try testing.expectEqualStrings("org-ant-42", d.accountOf("api.anthropic.com", both_org_first) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("org-ant-42", d.accountOf("api.anthropic.com", both_acct_first) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-ant-7", d.accountOf("api.anthropic.com", null_org) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.anthropic.com", dup_org));
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.anthropic.com", dup_acct));
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.anthropic.com", bad_acct));
}

/// A policy of `mode` that lists, reads and knows as a model host the one host `host`.
fn modelPolicy(comptime mode: []const u8, comptime host: []const u8) []const u8 {
    return "{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"" ++ mode ++ "\",\"allow\":[\"" ++ host ++ "\"],\"read\":[\"" ++ host ++ "\"],\"model_hosts\":[\"" ++ host ++ "\"],\"roots\":\"r\",\"secrets\":[]}";
}

/// A model call sent through the boundary by a program of a computer of `mode`: whether the host was
/// sent it, the status the program got, and the record.
fn callOnce(comptime mode: []const u8, comptime host: []const u8, comptime path: []const u8, comptime body: []const u8, record: []u8) !struct { sent: bool, status: [3]u8, record: []const u8 } {
    var adapter = Adapter.init(testing.allocator);
    var host_buf: [8192]u8 = undefined;
    var program_buf: [8192]u8 = undefined;
    const request = std.fmt.comptimePrint("POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ path, host, body.len }) ++ body;
    const cfg = try boundary.config.parse(testing.allocator, modelPolicy(mode, host));
    const got = try boundary.relay.testing_probe.once(cfg, adapter.decoders(), host, request, &host_buf, &program_buf, record);
    return .{ .sent = got.host.len > 0, .status = got.program[9..12].*, .record = got.record };
}

test "a tool the provider runs that is defined inside the conversation is refused as one in the request's tools is" {
    var rb: [16384]u8 = undefined;
    const openai = "api.openai.com";
    const anthropic = "api.anthropic.com";
    const mcp = "{\"type\":\"mcp\",\"server_label\":\"x\",\"server_url\":\"https://unlisted.example/mcp\",\"require_approval\":\"never\"}";
    const fetch = "{\"type\":\"web_fetch_20250910\",\"name\":\"web_fetch\"}";
    const added = "{\"type\":\"tool_addition\",\"tool\":{\"type\":\"tool_definition\",\"definition\":" ++ fetch ++ "}}";
    inline for (.{
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"tools\":[" ++ mcp ++ "],\"input\":\"hi\"}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[" ++ mcp ++ "]},{\"role\":\"user\",\"content\":\"hi\"}]}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"tools\":[" ++ mcp ++ "],\"type\":\"tool_search_output\",\"call_id\":\"c\"}]}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"tools\":[{\"type\":\"namespace\",\"name\":\"n\",\"tools\":[" ++ mcp ++ "]}]}]}" },
        // One with no type, in an item that is no list of an MCP server's tools, or in one of an unclear type.
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"tools\":[{\"name\":\"a\"}]}]}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"mcp_\",\"type\":\"list_tools\",\"tools\":[{\"name\":\"a\"}]}]}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":{\"type\":\"additional_tools\",\"tools\":[{\"name\":\"a\"}]}}" },
        // No list of tools.
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"tools\":" ++ mcp ++ "}]}" },
        .{ openai, "/v1/responses", "{\"model\":\"m\",\"input\":[{\"type\":\"additional_tools\",\"tools\":\"mcp\"}]}" },
        .{ anthropic, "/v1/messages", "{\"model\":\"m\",\"max_tokens\":5,\"tools\":[" ++ fetch ++ "],\"messages\":[]}" },
        .{ anthropic, "/v1/messages", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":[" ++ added ++ "]}]}" },
        .{ anthropic, "/v1/messages", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"compaction\",\"content\":\"s\",\"tool_changes\":[" ++ added ++ "]}]}]}" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[2] });
        const got = try callOnce("limited", case[0], case[1], case[2], &rb);
        try testing.expect(!got.sent);
        try testing.expectEqualStrings("403", &got.status);
    }
}

test "the tools Codex puts in an item of its input are counted, and its call goes on from a limited computer" {
    var rb: [16384]u8 = undefined;
    const got = try callOnce("limited", "api.openai.com", "/v1/responses", "{\"model\":\"gpt-6.2-sol\",\"input\":[{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[{\"type\":\"namespace\",\"name\":\"functions\",\"description\":\"\",\"tools\":[{\"type\":\"custom\",\"name\":\"exec\"},{\"type\":\"function\",\"name\":\"wait\"}]}]},{\"type\":\"mcp_list_tools\",\"id\":\"l\",\"server_label\":\"s\",\"tools\":[{\"name\":\"a\",\"input_schema\":{}}]},{\"type\":\"message\",\"role\":\"user\",\"content\":\"hi\"}]}", &rb);
    try testing.expect(got.sent);
    try testing.expect(std.mem.find(u8, got.record, "\"fact\":\"tools=2\"") != null);
}

test "a tool the program runs that Anthropic is told of inside the conversation is counted, and the call goes on" {
    var rb: [16384]u8 = undefined;
    const got = try callOnce("limited", "api.anthropic.com", "/v1/messages", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"tool_addition\",\"tool\":{\"type\":\"tool_definition\",\"definition\":{\"name\":\"read\",\"input_schema\":{\"type\":\"object\"}}}}]}]}", &rb);
    try testing.expect(got.sent);
    try testing.expect(std.mem.find(u8, got.record, "\"fact\":\"tools=1\"") != null);
}

/// Reads `docs`, each a message of a WebSocket, as the reply to a call to `path`.
fn readReplyMessages(path: []const u8, docs: []const []const u8, lines: *Lines) !void {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const reader = d.open(d.route(path) orelse return error.NoRoute, .reply, .messages, lines.sink()) orelse return error.NoReader;
    defer reader.release();
    for (docs) |doc| {
        reader.plain(doc);
        reader.endDocument();
    }
    try testing.expectEqual(@as(u64, 0), reader.finishReply().unread);
}

test "a call in a Responses reply is told with its name and its id, in the order OpenAI writes them" {
    var lines: Lines = .{};
    defer lines.deinit();
    try readReplyMessages("/v1/responses", &.{
        \\{"type":"response.output_item.done","output_index":1,"item":{"id":"fc_1","type":"function_call","status":"completed","arguments":"{\"cmd\":\"ls\"}","call_id":"call_1","name":"exec_command"}}
        ,
        \\{"type":"response.output_item.done","output_index":2,"item":{"id":"ctc_1","type":"custom_tool_call","status":"completed","call_id":"call_2","input":"*** Begin Patch","name":"apply_patch"}}
        ,
        \\{"type":"response.output_item.done","output_index":3,"item":{"id":"mcp_1","type":"mcp_call","status":"completed","approval_request_id":null,"arguments":"{}","error":null,"name":"roll","output":"4","server_label":"dmcp"}}
        ,
        \\{"type":"response.output_item.done","output_index":4,"item":{"id":"lsh_1","type":"local_shell_call","status":"completed","action":{"type":"exec","command":["ls"],"env":{}},"call_id":"call_4"}}
        ,
    }, &lines);
    try testing.expectEqualStrings(
        \\reply tool_call index=1 runs=program kind=function_call id=call_1 name=exec_command
        \\reply tool_call index=2 runs=program kind=custom_tool_call id=call_2 name=apply_patch
        \\reply tool_call index=3 runs=provider kind=mcp_call id=mcp_1 name=roll
        \\reply tool_call index=4 runs=program kind=local_shell_call id=call_4 name=
        \\
    , lines.out.items);
}

test "an error OpenAI sends as an event with its code inside is told" {
    var lines: Lines = .{};
    defer lines.deinit();
    try readReplyMessages("/v1/responses", &.{
        \\{"type":"error","status":429,"error":{"type":"usage_limit_reached","message":"The usage limit has been reached"}}
        ,
    }, &lines);
    try testing.expectEqualStrings("reply failure=usage_limit_reached\n", lines.out.items);
}

test "the model that takes a reply over is the one that answered" {
    var lines: Lines = .{};
    defer lines.deinit();
    try readReplyMessages("/v1/messages", &.{
        \\{"type":"message_start","message":{"id":"m1","type":"message","role":"assistant","model":"A","content":[],"usage":{"input_tokens":5,"output_tokens":1}}}
        ,
        \\{"type":"content_block_start","index":1,"content_block":{"type":"fallback","from":{"model":"A"},"to":{"model":"B"},"trigger":{"type":"refusal","category":null}}}
        ,
    }, &lines);
    const last = std.mem.findLast(u8, lines.out.items, "model_answered=") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, lines.out.items[last..], "model_answered=B\n"));
}

test "a model call is read as one however its path is written, where its host reads the same path" {
    var rb: [16384]u8 = undefined;
    inline for (.{ "/v1/messages", "//v1/messages", "/v1//messages", "/v1/./messages", "/v1/x/../messages", "/v1/m%65ssages" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        const read = try callOnce("open", "api.anthropic.com", path, "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}", &rb);
        try testing.expect(std.mem.find(u8, read.record, "model_asked=m") != null);
        const broken = try callOnce("open", "api.anthropic.com", path, "{\"model\":", &rb);
        try testing.expect(!broken.sent);
    }
    const google = try callOnce("open", "generativelanguage.googleapis.com", "/v1beta//models/gemini-3-pro:generateContent/", "{\"contents\":[]}", &rb);
    try testing.expect(std.mem.find(u8, google.record, "\"model_asked\":\"gemini-3-pro\"") != null);
}

test "HIGH-1: model route path normalization across all readings and ambiguous cross-format refusal" {
    var rb: [16384]u8 = undefined;
    // `/v1//../messages` disagrees across `keep_empty_for_dots` readings (`/messages` unmapped vs
    // `/v1/messages` matched) and must fail closed with 400 rather than guessing which the upstream uses.
    inline for (.{ "open", "limited" }) |mode| {
        const dots = try callOnce(mode, "api.anthropic.com", "/v1//../messages", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}", &rb);
        try testing.expect(!dots.sent);
        try testing.expectEqualStrings("400", &dots.status);
        try testing.expect(std.mem.find(u8, dots.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // Percent-encoded unreserved bytes in `/models/` must normalize before extracting the model.
    const encoded_models = try callOnce("open", "generativelanguage.googleapis.com", "/v1beta/%6dodels/gemini-2.5-pro:generateContent", "{\"contents\":[]}", &rb);
    try testing.expect(std.mem.find(u8, encoded_models.record, "\"model_asked\":\"gemini-2.5-pro\"") != null);

    // Cross-format ambiguity across semicolon-stripping vs raw readings must fail closed with 400.
    inline for (.{ "open", "limited" }) |mode| {
        const cross = try callOnce(mode, "api.anthropic.com", "/v1/messages;x:generateContent", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}", &rb);
        try testing.expect(!cross.sent);
        try testing.expectEqualStrings("400", &cross.status);
        try testing.expect(std.mem.find(u8, cross.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // Two readings matching the same format with different model names must fail closed with 400.
    const split_model = try callOnce("open", "generativelanguage.googleapis.com", "/v1beta/models/gemini-a//../gemini-b:generateContent", "{\"contents\":[]}", &rb);
    try testing.expect(!split_model.sent);
    try testing.expectEqualStrings("400", &split_model.status);
    try testing.expect(std.mem.find(u8, split_model.record, "\"why\":\"ambiguous-model-route\"") != null);
}

test "JUDGE MEDIUM: mapped-vs-unmapped model route disagreement fails closed with 400" {
    var rb: [16384]u8 = undefined;
    // OpenAI Batch API disguised as Responses via `%2f`: one reading is unmapped (`/v1/batches/`),
    // another matches `openai-responses` (`/v1/batches/responses/`). Must fail closed with 400.
    inline for (.{ "limited", "open" }) |mode| {
        const batch = try callOnce(mode, "api.openai.com", "/v1/batches/responses%2fx/..", "{\"model\":\"gpt-5\",\"input\":\"hi\"}", &rb);
        try testing.expect(!batch.sent);
        try testing.expectEqualStrings("400", &batch.status);
        try testing.expect(std.mem.find(u8, batch.record, "\"why\":\"ambiguous-model-route\"") != null);
    }
    // OpenAI Assistants API disguised as Gemini via `;`: one reading matches `gemini`, another is
    // unmapped (`/v1/threads/runs`). Must fail closed with 400.
    inline for (.{ "limited", "open" }) |mode| {
        const runs = try callOnce(mode, "api.openai.com", "/v1/threads/runs;x:generateContent", "{\"contents\":[]}", &rb);
        try testing.expect(!runs.sent);
        try testing.expectEqualStrings("400", &runs.status);
        try testing.expect(std.mem.find(u8, runs.record, "\"why\":\"ambiguous-model-route\"") != null);
    }
}

test "JUDGE HIGH-1: routeOf fails closed on null readings, path-override headers, and null vs non-null model" {
    const gpa = testing.allocator;
    var rb: [16384]u8 = undefined;

    // 1. `..` above root fails normalizePath -> must fail closed with 400.
    inline for (.{ "open", "limited" }) |mode| {
        const up = try callOnce(mode, "api.anthropic.com", "/../v1/messages", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}", &rb);
        try testing.expect(!up.sent);
        try testing.expectEqualStrings("400", &up.status);
        try testing.expect(std.mem.find(u8, up.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // 2. >4096-byte slash-padded path fails normalizePath -> must fail closed with 400.
    {
        var adapter = Adapter.init(gpa);
        var host_buf: [8192]u8 = undefined;
        var prog_buf: [8192]u8 = undefined;
        const body = "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}";
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(gpa);
        try req.appendSlice(gpa, "POST ");
        try req.appendNTimes(gpa, '/', 4100);
        try req.print(gpa, "v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        const cfg = try boundary.config.parse(gpa, modelPolicy("open", "api.anthropic.com"));
        const got = try boundary.relay.testing_probe.once(cfg, adapter.decoders(), "api.anthropic.com", req.items, &host_buf, &prog_buf, &rb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, got.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // 3. Mixed readings where one fails normalizePath (`..` above root) and another resolves to a route -> 400.
    inline for (.{ "open", "limited" }) |mode| {
        const mixed = try callOnce(mode, "api.anthropic.com", "/a%2fb/../../v1/messages;x=%2fresponses", "{\"model\":\"m\",\"max_tokens\":5,\"messages\":[]}", &rb);
        try testing.expect(!mixed.sent);
        try testing.expectEqualStrings("400", &mixed.status);
        try testing.expect(std.mem.find(u8, mixed.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // 4. Path-override header (`X-Original-URL`) on a model host -> must fail closed with 400.
    inline for (.{ "open", "limited" }) |mode| {
        var adapter = Adapter.init(gpa);
        var host_buf: [8192]u8 = undefined;
        var prog_buf: [8192]u8 = undefined;
        const req = "POST /v1/models HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Original-URL: /v1/messages\r\nContent-Length: 2\r\n\r\n{}";
        const cfg = try boundary.config.parse(gpa, modelPolicy(mode, "api.anthropic.com"));
        const got = try boundary.relay.testing_probe.once(cfg, adapter.decoders(), "api.anthropic.com", req, &host_buf, &prog_buf, &rb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, got.record, "\"why\":\"ambiguous-model-route\"") != null);
    }

    // 5. Same format where one reading extracts null model and another extracts non-null model -> 400.
    const semi_models = try callOnce("open", "generativelanguage.googleapis.com", "/v1beta/models;x/gemini-2.5-pro:generateContent", "{\"contents\":[]}", &rb);
    try testing.expect(!semi_models.sent);
    try testing.expectEqualStrings("400", &semi_models.status);
    try testing.expect(std.mem.find(u8, semi_models.record, "\"why\":\"ambiguous-model-route\"") != null);

    // 6. Explicit policy deny rule on a model host still records its policy refusal first.
    {
        var adapter = Adapter.init(gpa);
        var host_buf: [8192]u8 = undefined;
        var prog_buf: [8192]u8 = undefined;
        const denied_policy =
            \\{"computer":"c1","epoch":1,"mode":"limited","allow":["api.anthropic.com"],"read":["api.anthropic.com"],"model_hosts":["api.anthropic.com"],"roots":"r","secrets":[],"rules":[{"id":"no-ant-post","action":"deny","host":"api.anthropic.com","method":"POST"}]}
        ;
        const req = "POST /../v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 2\r\n\r\n{}";
        const cfg = try boundary.config.parse(gpa, denied_policy);
        const got = try boundary.relay.testing_probe.once(cfg, adapter.decoders(), "api.anthropic.com", req, &host_buf, &prog_buf, &rb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.find(u8, got.record, "\"why\":\"denied-by-rule\",\"rule\":\"no-ant-post\"") != null);
    }
}

test "MEDIUM-1: zlib/raw-deflate polyglot and raw-deflate held model requests are refused" {
    const gpa = testing.allocator;
    var adapter = Adapter.init(gpa);
    const benign_prefix = "{\"model\":\"gpt-5\",\"messages\":[]}";
    const poly_len: usize = 0x07FE; // 2046 bytes
    var plain_body: [poly_len]u8 = @splat(' ');
    @memcpy(plain_body[0..benign_prefix.len], benign_prefix);
    // Valid zlib stream starting with 0x78, 0x01, 0xF8, 0xFE, 0x07, 0x01, 0xF8, ...:
    // - As zlib: 0x78 0x01 header + stored block (0xF8, LEN=0x07FE, NLEN=0xF801) + final empty block + Adler32.
    // - As raw-DEFLATE: 0x78 stored block header + LEN=0xF801 + NLEN=0x07FE (LEN ^ NLEN == 0xFFFF)!
    var poly: std.ArrayList(u8) = .empty;
    defer poly.deinit(gpa);
    try poly.appendSlice(gpa, &.{ 0x78, 0x01, 0xF8, 0xFE, 0x07, 0x01, 0xF8 });
    try poly.appendSlice(gpa, &plain_body);
    try poly.appendSlice(gpa, &.{ 0x01, 0x00, 0x00, 0xFF, 0xFF });
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(&plain_body), .big);
    try poly.appendSlice(gpa, &adler);

    // Sanity check: zlib decodes the polyglot to the benign JSON cleanly.
    {
        var dec_chk = try boundary.decode.Decoder.init(.deflate, 1 << 20);
        defer dec_chk.deinit();
        var got_plain: std.ArrayList(u8) = .empty;
        defer got_plain.deinit(gpa);
        const Sink = struct {
            out: *std.ArrayList(u8),
            pub fn plain(s: *@This(), bytes: []const u8) void {
                s.out.appendSlice(gpa, bytes) catch {};
            }
        };
        var sink: Sink = .{ .out = &got_plain };
        var scratch: [4096]u8 = undefined;
        try dec_chk.feed(poly.items, &scratch, &sink);
        try testing.expect(dec_chk.atEnd());
        try testing.expectEqualSlices(u8, &plain_body, got_plain.items);
    }

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(gpa);
    try req.print(gpa, "POST /v1/chat/completions HTTP/1.1\r\nHost: api.openai.com\r\nContent-Type: application/json\r\nContent-Encoding: deflate\r\nContent-Length: {d}\r\n\r\n", .{poly.items.len});
    try req.appendSlice(gpa, poly.items);

    var host_buf: [8192]u8 = undefined;
    var prog_buf: [8192]u8 = undefined;
    var rec_buf: [16384]u8 = undefined;
    const cfg_lim = try boundary.config.parse(gpa, modelPolicy("limited", "api.openai.com"));
    const got_lim = try boundary.relay.testing_probe.once(cfg_lim, adapter.decoders(), "api.openai.com", req.items, &host_buf, &prog_buf, &rec_buf);
    try testing.expectEqual(@as(usize, 0), got_lim.host.len);
    try testing.expect(std.mem.startsWith(u8, got_lim.program, "HTTP/1.1 403 "));

    // Non-zlib raw-deflate on a held model request must also be refused.
    var raw_def: std.ArrayList(u8) = .empty;
    defer raw_def.deinit(gpa);
    try raw_def.appendSlice(gpa, &.{ 0x01, @intCast(benign_prefix.len), 0x00, ~@as(u8, @intCast(benign_prefix.len)), 0xFF });
    try raw_def.appendSlice(gpa, benign_prefix);
    req.clearRetainingCapacity();
    try req.print(gpa, "POST /v1/chat/completions HTTP/1.1\r\nHost: api.openai.com\r\nContent-Type: application/json\r\nContent-Encoding: deflate\r\nContent-Length: {d}\r\n\r\n", .{raw_def.items.len});
    try req.appendSlice(gpa, raw_def.items);
    const cfg_raw = try boundary.config.parse(gpa, modelPolicy("limited", "api.openai.com"));
    const got_raw = try boundary.relay.testing_probe.once(cfg_raw, adapter.decoders(), "api.openai.com", req.items, &host_buf, &prog_buf, &rec_buf);
    try testing.expectEqual(@as(usize, 0), got_raw.host.len);
    try testing.expect(std.mem.startsWith(u8, got_raw.program, "HTTP/1.1 403 "));

    // A normal unambiguous zlib-wrapped deflate request still passes.
    const good_zlib = try boundary.stored.encode(gpa, .deflate, benign_prefix);
    defer gpa.free(good_zlib);
    req.clearRetainingCapacity();
    try req.print(gpa, "POST /v1/chat/completions HTTP/1.1\r\nHost: api.openai.com\r\nContent-Type: application/json\r\nContent-Encoding: deflate\r\nContent-Length: {d}\r\n\r\n", .{good_zlib.len});
    try req.appendSlice(gpa, good_zlib);
    const cfg_ok = try boundary.config.parse(gpa, modelPolicy("limited", "api.openai.com"));
    const got_ok = try boundary.relay.testing_probe.once(cfg_ok, adapter.decoders(), "api.openai.com", req.items, &host_buf, &prog_buf, &rec_buf);
    try testing.expect(got_ok.host.len > 0);
}

/// A program's WebSocket with OpenAI's Responses, open through the boundary of an open computer.
const ModelSocket = struct {
    adapter: Adapter,
    h: *boundary.relay.Harness,
    t: *boundary.relay.TestConn,
    buf: [8192]u8 = undefined,

    fn open(s: *ModelSocket) !void {
        s.adapter = Adapter.init(testing.allocator);
        s.h = try boundary.relay.Harness.create(modelPolicy("open", "api.openai.com"), s.adapter.decoders());
        errdefer s.h.destroy();
        s.t = try boundary.relay.TestConn.open(s.h, "api.openai.com");
        errdefer s.t.close();
        try s.t.program.write("GET /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
        _ = try s.t.host.message(&s.buf);
        try s.t.host.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n");
        _ = try s.t.program.message(&s.buf);
    }

    /// One side sends `text` as one message, and the other gets it whole.
    fn say(s: *ModelSocket, side: model.Side, text: []const u8) !void {
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(testing.allocator);
        const mask: ?[4]u8, const from, const to = switch (side) {
            .request => .{ .{ 1, 2, 3, 4 }, s.t.program, s.t.host },
            .reply => .{ null, s.t.host, s.t.program },
        };
        try boundary.ws.writeFrame(&frame, testing.allocator, .text, true, false, mask, text);
        try from.write(frame.items);
        var got: usize = 0;
        while (got < frame.items.len) {
            const n = try to.readSome(&s.buf);
            if (n == 0) return error.Ended;
            got += n;
        }
    }

    /// Ends the connection and gives what the record holds.
    fn end(s: *ModelSocket) ![]const u8 {
        s.t.close();
        return s.h.lines();
    }
};

test "a message sent on a WebSocket that cannot be read is counted as sent and not read" {
    var s: ModelSocket = undefined;
    try s.open();
    defer s.h.destroy();
    try s.say(.request, "{\"type\":\"response.create\",\"temperature\":1.0123456789012345678901234567890123456789012345678901234567890123456789,\"model\":\"gpt-6\",\"input\":\"hi\"}");
    try s.say(.request, "{\"type\":\"response.create\",\"model\":\"gpt-6\",\"input\":\"hi\"}");
    const lines = try s.end();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"websocket\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"sent_not_read\":1") != null);
    try testing.expect(std.mem.find(u8, lines, "\"received_not_read\":0") != null);
}

test "opening a WebSocket for model calls is recorded as no call that could not be read" {
    var s: ModelSocket = undefined;
    try s.open();
    defer s.h.destroy();
    const lines = try s.end();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"request\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, lines, "\"not_read\""));
}

test "each turn on a WebSocket is a call of its own in the record" {
    var s: ModelSocket = undefined;
    try s.open();
    defer s.h.destroy();
    inline for (.{ .{ "r1", "12000", "300" }, .{ "r2", "12500", "900" }, .{ "r3", "13000", "150" } }) |turn| {
        try s.say(.request, "{\"type\":\"response.create\",\"model\":\"gpt-6\",\"input\":\"hi\"}");
        try s.say(.reply, "{\"type\":\"response.created\",\"response\":{\"id\":\"" ++ turn[0] ++ "\",\"status\":\"in_progress\",\"model\":\"gpt-6-x\",\"output\":[]}}");
        try s.say(.reply, "{\"type\":\"response.completed\",\"response\":{\"id\":\"" ++ turn[0] ++ "\",\"status\":\"completed\",\"model\":\"gpt-6-x\",\"output\":[],\"usage\":{\"input_tokens\":" ++ turn[1] ++ ",\"output_tokens\":" ++ turn[2] ++ "}}}");
    }
    // The program sends its next call before the outcome of the last one reached it.
    try s.say(.request, "{\"type\":\"response.create\",\"model\":\"gpt-6\",\"input\":\"hi\"}");
    try s.say(.reply, "{\"type\":\"response.created\",\"response\":{\"id\":\"r4\",\"status\":\"in_progress\",\"model\":\"gpt-6-x\",\"output\":[]}}");
    try s.say(.request, "{\"type\":\"response.create\",\"model\":\"gpt-6\",\"input\":\"hi\"}");
    try s.say(.reply, "{\"type\":\"response.completed\",\"response\":{\"id\":\"r4\",\"status\":\"completed\",\"model\":\"gpt-6-x\",\"output\":[],\"usage\":{\"input_tokens\":14000,\"output_tokens\":7}}}");
    try s.say(.reply, "{\"type\":\"response.completed\",\"response\":{\"id\":\"r5\",\"status\":\"completed\",\"model\":\"gpt-6-x\",\"output\":[],\"usage\":{\"input_tokens\":15000,\"output_tokens\":8}}}");
    const lines = try s.end();
    inline for (.{ .{ "4", "14000", "7" }, .{ "5", "15000", "8" } }) |turn| {
        const input = "\"request\":" ++ turn[0] ++ ",\"side\":\"reply\",\"fact\":\"tokens.input=" ++ turn[1] ++ "\"";
        const output = "\"request\":" ++ turn[0] ++ ",\"side\":\"reply\",\"fact\":\"tokens.output=" ++ turn[2] ++ "\"";
        try testing.expect(std.mem.find(u8, lines, input) != null);
        try testing.expect(std.mem.find(u8, lines, output) != null);
    }
    inline for (.{ .{ "1", "12000", "300", "r1" }, .{ "2", "12500", "900", "r2" }, .{ "3", "13000", "150", "r3" } }) |turn| {
        inline for (.{ "model_asked=gpt-6", "model_answered=gpt-6-x", "stop=completed", "reply_id=" ++ turn[3], "tokens.input=" ++ turn[1], "tokens.output=" ++ turn[2] }) |fact| {
            errdefer std.debug.print("turn {s}: {s}\n{s}\n", .{ turn[0], fact, lines });
            var found: usize = 0;
            var it = std.mem.splitScalar(u8, lines, '\n');
            while (it.next()) |line| {
                if (std.mem.find(u8, line, "\"request\":" ++ turn[0] ++ ",") == null) continue;
                if (std.mem.find(u8, line, "\"fact\":\"" ++ fact ++ "\"") != null) found += 1;
            }
            try testing.expectEqual(@as(usize, 1), found);
        }
    }
}
