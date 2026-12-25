//! A strict reader of HTTP/1.1 heads and body framing, for the connections the boundary ends
//! (`ending-the-encrypted-connection`). A reply may come in HTTP/1.0 too (`Response.parse`).
//!
//! The boundary reads a request, and the host reads it again. Whatever the two could read
//! differently is a way to pass a request unread, or to get a secret swapped into a request the
//! host takes for another. So this reader takes one spelling of each thing and refuses the rest:
//! lines end in CRLF, nothing is folded, a name is followed at once by its colon, a body has one
//! length written in digits or is chunked and never both, and each request names the host of the
//! connection, once. What it refuses has a name, for the record.
//!
//! Nothing is allocated. A head is read in place, and what is found in it is kept as offsets.

const std = @import("std");

pub const head_max = 64 * 1024;
pub const headers_max = 128;
pub const trailer_max = 8 * 1024;
/// The largest chunk read: 2^40 bytes, a terabyte.
pub const chunk_max: u64 = 1 << 40;

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn of(s: Span, bytes: []const u8) []const u8 {
        return bytes[s.start..s.end];
    }
    pub fn len(s: Span) usize {
        return s.end - s.start;
    }
};

pub const Header = struct {
    name: Span,
    value: Span,
};

/// Why a head is refused. Each is one fact for the record.
pub const Refusal = error{
    HeadTooLarge,
    BareLineFeed,
    BareCarriageReturn,
    ControlCharacter,
    BadRequestLine,
    BadStatusLine,
    BadMethod,
    BadTarget,
    TargetNotOriginForm,
    BadVersion,
    BadHeaderName,
    SpaceBeforeColon,
    FoldedLine,
    BadHeaderValue,
    TooManyHeaders,
    NoHost,
    TwoHosts,
    BadHost,
    HostDiffers,
    TwoContentLengths,
    BadContentLength,
    TwoTransferEncodings,
    /// A second `Content-Encoding` or `Content-Type`: RFC 9110 joins them into one list, which a
    /// program reads as every coding in it, where a reader that keeps one reads another body.
    TwoContentEncodings,
    TwoContentTypes,
    BadTransferEncoding,
    LengthAndChunked,
    AmbiguousFramingName,
};

pub const ChunkError = error{
    BadChunkSize,
    ChunkExtension,
    BadChunkEnding,
    TrailerTooLarge,
    BadTrailer,
};

pub fn refusalName(err: anyerror) []const u8 {
    return switch (err) {
        error.HeadTooLarge => "head-too-large",
        error.BareLineFeed => "bare-line-feed",
        error.BareCarriageReturn => "bare-carriage-return",
        error.ControlCharacter => "control-character",
        error.BadRequestLine => "bad-request-line",
        error.BadStatusLine => "bad-status-line",
        error.BadMethod => "bad-method",
        error.BadTarget => "bad-target",
        error.TargetNotOriginForm => "target-not-origin-form",
        error.BadVersion => "bad-version",
        error.BadHeaderName => "bad-header-name",
        error.SpaceBeforeColon => "space-before-colon",
        error.FoldedLine => "folded-line",
        error.BadHeaderValue => "bad-header-value",
        error.TooManyHeaders => "too-many-headers",
        error.NoHost => "no-host",
        error.TwoHosts => "two-hosts",
        error.BadHost => "bad-host",
        error.HostDiffers => "host-differs",
        error.TwoContentLengths => "two-content-lengths",
        error.BadContentLength => "bad-content-length",
        error.TwoTransferEncodings => "two-transfer-encodings",
        error.TwoContentEncodings => "two-content-encodings",
        error.TwoContentTypes => "two-content-types",
        error.BadTransferEncoding => "bad-transfer-encoding",
        error.LengthAndChunked => "length-and-chunked",
        error.AmbiguousFramingName => "ambiguous-framing-name",
        error.BadChunkSize => "bad-chunk-size",
        error.ChunkExtension => "chunk-extension",
        error.BadChunkEnding => "bad-chunk-ending",
        error.TrailerTooLarge => "trailer-too-large",
        error.BadTrailer => "bad-trailer",
        else => "unreadable",
    };
}

/// Where a head ends in `buf`: the index after its empty line, or null when more bytes are needed.
pub fn headEnd(buf: []const u8) Refusal!?usize {
    var scanned: usize = 0;
    return headEndFrom(buf, &scanned);
}

/// Incremental `headEnd`: searches from `scanned.* -| 3` so repeated calls stay O(n).
pub fn headEndFrom(buf: []const u8, scanned: *usize) Refusal!?usize {
    const start = scanned.* -| 3;
    if (std.mem.findPos(u8, buf, start, "\r\n\r\n")) |i| {
        if (i + 4 > head_max) return error.HeadTooLarge;
        scanned.* = i + 4;
        return i + 4;
    }
    scanned.* = buf.len;
    if (buf.len >= head_max) return error.HeadTooLarge;
    return null;
}

/// Reads bytes from `stream` into `buf` (starting at `len.*`) until an HTTP/1.1 head completes,
/// returning its length, `null` on clean EOF before a complete head, or an error on timeout/oversize.
pub fn readHead(stream: anytype, buf: []u8, len: *usize, deadline: i64) !?usize {
    var scanned: usize = 0;
    while (true) {
        if (try headEndFrom(buf[0..len.*], &scanned)) |e| return e;
        const n = try stream.readUntil(buf[len.*..], deadline);
        if (n == 0) return null;
        len.* += n;
    }
}

/// Formats a plain-text `Connection: close` HTTP/1.1 reply into `buf`.
pub fn formatPlainReply(buf: []u8, status: []const u8, body: []const u8) ?[]const u8 {
    return formatPlainReplyWith(buf, status, "", body);
}

/// `formatPlainReply`, with `lines`, whole header lines, in its head.
pub fn formatPlainReplyWith(buf: []u8, status: []const u8, lines: []const u8, body: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "HTTP/1.1 {s}\r\n{s}Content-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, lines, body.len, body }) catch null;
}

/// Whether a header's name is `want` (lower case), with `_` read as `-`.
pub fn headerNameIs(name: []const u8, want: []const u8) bool {
    if (name.len != want.len) return false;
    for (name, want) |a, b| {
        const folded = if (a == '_') '-' else lower(a);
        if (folded != b) return false;
    }
    return true;
}

fn isTchar(c: u8) bool {
    return switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        '0'...'9', 'A'...'Z', 'a'...'z' => true,
        else => false,
    };
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (lower(x) != lower(y)) return false;
    }
    return true;
}

/// Whether `name` is `canonical` once `_` is read as `-`, which some servers do, and is not
/// written exactly so. Such a name is a second spelling of a header that frames the message.
fn isUnderscoreSpelling(name: []const u8, canonical: []const u8) bool {
    if (name.len != canonical.len) return false;
    var differs = false;
    for (name, canonical) |x, y| {
        const c = lower(x);
        if (c == y) continue;
        if (c == '_' and y == '-') {
            differs = true;
            continue;
        }
        return false;
    }
    return differs;
}

/// What a request asks its server to take in place of what its request line says: another
/// method, or another path, carried in a header or in `_method` of the query. Frameworks and
/// proxies follow such asks (Laravel, Symfony, Express's `method-override`, Rails for the
/// header, ASP.NET, Spring, IIS's URL Rewrite, Traefik, nginx), so the method or path a rule
/// reads off the request line may not be what the server does. `_method` inside a POST body
/// (Rails `Rack::MethodOverride`, Laravel/Symfony form or JSON bodies) is not read here.
pub const Overrides = struct {
    method: bool = false,
    path: bool = false,
};

/// The headers that ask for another method: their value is the method the server takes.
const method_override_headers = [_][]const u8{ "x-http-method-override", "x-http-method", "x-method-override" };
/// The headers that ask for another path: their value is the path the server routes.
const path_override_headers = [_][]const u8{
    "x-original-url",
    "x-rewrite-url",
    "x-original-uri",
    "x-forwarded-uri",
    "x-forwarded-prefix",
};

/// What a header of this name asks for, read without its case and, as some servers read it, with
/// `_` for `-`; null for a header that asks for neither.
pub fn overrideOf(name: []const u8) ?enum { method, path } {
    for (method_override_headers) |h| if (eqlIgnoreCase(name, h) or isUnderscoreSpelling(name, h)) return .method;
    for (path_override_headers) |h| if (eqlIgnoreCase(name, h) or isUnderscoreSpelling(name, h)) return .path;
    return null;
}

/// Whether `query` holds a key a framework reads as `_method`, which it takes as the method: each
/// key between `&` or `;`, its escapes decoded and `+` read as a space, then as PHP reads a name,
/// its leading spaces dropped and `.` or a space read as `_`, compared without its case.
pub fn queryOverridesMethod(query: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, query, "&;");
    while (it.next()) |param| {
        const key = param[0 .. std.mem.findScalar(u8, param, '=') orelse param.len];
        if (keyIsMethod(key)) return true;
    }
    return false;
}

fn keyIsMethod(key: []const u8) bool {
    const want = "_method";
    var i: usize = 0;
    var n: usize = 0;
    var lead = true;
    while (i < key.len) {
        var b = key[i];
        i += 1;
        if (b == '%' and key.len - i >= 2) {
            const hi = std.fmt.charToDigit(key[i], 16) catch 0xff;
            const lo = std.fmt.charToDigit(key[i + 1], 16) catch 0xff;
            if (hi != 0xff and lo != 0xff) {
                b = hi * 16 + lo;
                i += 2;
            }
        } else if (b == '+') b = ' ';
        if (b == 0) break;
        if (lead and b == ' ') continue;
        lead = false;
        if (b == '.' or b == ' ') b = '_';
        if (n == want.len or lower(b) != want[n]) return false;
        n += 1;
    }
    return n == want.len;
}

pub const BodyKind = union(enum) {
    none,
    length: u64,
    chunked,
    /// A reply with no length: it ends when the host closes.
    until_close,

    pub fn hasBody(b: BodyKind) bool {
        return switch (b) {
            .none => false,
            .length, .chunked, .until_close => true,
        };
    }

    pub fn isUntilClose(b: BodyKind) bool {
        return switch (b) {
            .until_close => true,
            .none, .length, .chunked => false,
        };
    }

    pub fn isChunked(b: BodyKind) bool {
        return switch (b) {
            .chunked => true,
            .none, .length, .until_close => false,
        };
    }
};

/// The header lines of a head, read strictly. `lines` starts after the first line and ends with
/// the empty line.
const Fields = struct {
    headers: [headers_max]Header = undefined,
    count: usize = 0,
    host: ?Span = null,
    content_length: ?u64 = null,
    chunked: bool = false,
    content_encoding: ?Span = null,
    content_type: ?Span = null,
    connection_close: bool = false,
    connection_upgrade: bool = false,
    upgrade_websocket: bool = false,
    upgrade_other: bool = false,
    sec_websocket_key: ?Span = null,
    sec_websocket_version_13: bool = false,
    sec_websocket_accept: ?Span = null,
    sec_websocket_protocol: ?Span = null,
    ws_protocol_count: u8 = 0,
    ws_resp_proto_invalid: bool = false,
    ws_header_invalid: bool = false,
    expect_continue: bool = false,

    fn parse(f: *Fields, head: []const u8, first_line_end: usize) Refusal!void {
        var at = first_line_end;
        var seen_te = false;
        while (true) {
            if (at + 2 > head.len) return error.BadHeaderValue;
            if (head[at] == '\r' and head[at + 1] == '\n') {
                // The empty line: the head ends here, and nothing follows it in `head`.
                if (at + 2 != head.len) return error.BadHeaderValue;
                break;
            }
            if (head[at] == ' ' or head[at] == '\t') return error.FoldedLine;
            const line_end = std.mem.findPos(u8, head, at, "\r\n") orelse return error.BadHeaderValue;
            const line = head[at..line_end];
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadHeaderName;
            const name = line[0..colon];
            if (name.len == 0) return error.BadHeaderName;
            if (name[name.len - 1] == ' ' or name[name.len - 1] == '\t') return error.SpaceBeforeColon;
            for (name) |c| {
                if (!isTchar(c)) return error.BadHeaderName;
            }
            var vs = colon + 1;
            var ve = line.len;
            while (vs < ve and (line[vs] == ' ' or line[vs] == '\t')) vs += 1;
            while (ve > vs and (line[ve - 1] == ' ' or line[ve - 1] == '\t')) ve -= 1;
            for (line[vs..ve]) |c| {
                switch (c) {
                    '\n' => return error.BareLineFeed,
                    '\r' => return error.BareCarriageReturn,
                    '\t', ' '...0x7e, 0x80...0xff => {},
                    else => return error.ControlCharacter,
                }
            }
            if (f.count == headers_max) return error.TooManyHeaders;
            const value: Span = .{ .start = @intCast(at + vs), .end = @intCast(at + ve) };
            f.headers[f.count] = .{ .name = .{ .start = @intCast(at), .end = @intCast(at + colon) }, .value = value };
            f.count += 1;
            const v = line[vs..ve];

            if (eqlIgnoreCase(name, "host")) {
                if (f.host != null) return error.TwoHosts;
                f.host = value;
            } else if (eqlIgnoreCase(name, "content-length")) {
                if (f.content_length != null) return error.TwoContentLengths;
                if (v.len == 0 or v.len > 18) return error.BadContentLength;
                var n: u64 = 0;
                for (v) |c| {
                    if (c < '0' or c > '9') return error.BadContentLength;
                    n = n * 10 + (c - '0');
                }
                f.content_length = n;
            } else if (eqlIgnoreCase(name, "transfer-encoding")) {
                if (seen_te) return error.TwoTransferEncodings;
                seen_te = true;
                if (!eqlIgnoreCase(v, "chunked")) return error.BadTransferEncoding;
                f.chunked = true;
            } else if (isUnderscoreSpelling(name, "content-length") or isUnderscoreSpelling(name, "transfer-encoding")) {
                return error.AmbiguousFramingName;
            } else if (eqlIgnoreCase(name, "content-encoding")) {
                if (f.content_encoding != null) return error.TwoContentEncodings;
                f.content_encoding = value;
            } else if (eqlIgnoreCase(name, "content-type")) {
                if (f.content_type != null) return error.TwoContentTypes;
                f.content_type = value;
            } else if (eqlIgnoreCase(name, "connection")) {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |raw_token| {
                    const token = std.mem.trim(u8, raw_token, " \t");
                    if (eqlIgnoreCase(token, "close")) f.connection_close = true;
                    if (eqlIgnoreCase(token, "upgrade")) f.connection_upgrade = true;
                }
            } else if (eqlIgnoreCase(name, "upgrade")) {
                var it = std.mem.splitScalar(u8, v, ',');
                while (it.next()) |raw_proto| {
                    const proto = std.mem.trim(u8, raw_proto, " \t");
                    if (proto.len == 0) continue;
                    if (eqlIgnoreCase(proto, "websocket")) {
                        f.upgrade_websocket = true;
                    } else {
                        f.upgrade_other = true;
                    }
                }
            } else if (eqlIgnoreCase(name, "sec-websocket-key")) {
                if (f.sec_websocket_key != null or !isValidWebSocketKey(v)) {
                    f.ws_header_invalid = true;
                } else {
                    f.sec_websocket_key = value;
                }
            } else if (eqlIgnoreCase(name, "sec-websocket-version")) {
                if (f.sec_websocket_version_13 or !std.mem.eql(u8, v, "13")) {
                    f.ws_header_invalid = true;
                } else {
                    f.sec_websocket_version_13 = true;
                }
            } else if (eqlIgnoreCase(name, "sec-websocket-accept")) {
                if (f.sec_websocket_accept != null or v.len == 0) {
                    f.ws_header_invalid = true;
                } else {
                    f.sec_websocket_accept = value;
                }
            } else if (eqlIgnoreCase(name, "sec-websocket-protocol")) {
                if (f.sec_websocket_protocol == null) f.sec_websocket_protocol = value;
                if (f.ws_protocol_count < 2) f.ws_protocol_count += 1;
                if (!isToken(v)) f.ws_resp_proto_invalid = true;
            } else if (eqlIgnoreCase(name, "expect")) {
                if (eqlIgnoreCase(v, "100-continue")) f.expect_continue = true;
            }
            at = line_end + 2;
        }
        if (f.content_length != null and f.chunked) return error.LengthAndChunked;
    }
};

/// Whether `s` is a non-empty RFC 9110 token (`1*tchar`).
fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!isTchar(ch)) return false;
    }
    return true;
}

/// RFC 6455 section 4.1: `Sec-WebSocket-Key` is a 16-byte nonce in standard base64 (24 chars).
fn isValidWebSocketKey(v: []const u8) bool {
    if (v.len != 24) return false;
    const n = std.base64.standard.Decoder.calcSizeForSlice(v) catch return false;
    if (n != 16) return false;
    var decoded: [16]u8 = undefined;
    std.base64.standard.Decoder.decode(&decoded, v) catch return false;
    return true;
}

pub const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Computes the RFC 6455 `Sec-WebSocket-Accept` value for `key`.
pub fn webSocketAccept(key: []const u8, out: *[28]u8) []const u8 {
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(ws_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    h.final(&digest);
    return std.base64.standard.Encoder.encode(out, &digest);
}

/// Checks that no line of the head ends in anything but CRLF, and finds the first line's end.
fn firstLine(head: []const u8) Refusal!usize {
    if (head.len > head_max) return error.HeadTooLarge;
    for (head, 0..) |c, i| {
        if (c == '\n' and (i == 0 or head[i - 1] != '\r')) return error.BareLineFeed;
        if (c == '\r' and (i + 1 >= head.len or head[i + 1] != '\n')) return error.BareCarriageReturn;
    }
    const end = std.mem.find(u8, head, "\r\n") orelse return error.BadRequestLine;
    return end;
}

pub const Request = struct {
    method: Span,
    /// The whole target, and its two parts: the path, and the query without its `?`.
    target: Span,
    path: Span,
    query: ?Span,
    fields: Fields,
    body: BodyKind,

    pub fn headers(r: *const Request) []const Header {
        return r.fields.headers[0..r.fields.count];
    }

    /// What the request asks its server to take in place of its method or path: by a header,
    /// or, for the method, by its query.
    pub fn overrides(r: *const Request, head: []const u8) Overrides {
        var o: Overrides = .{ .method = if (r.query) |q| queryOverridesMethod(q.of(head)) else false };
        for (r.headers()) |h| switch (overrideOf(h.name.of(head)) orelse continue) {
            .method => o.method = true,
            .path => o.path = true,
        };
        return o;
    }

    /// Whether this request asks to upgrade the connection to WebSocket (RFC 6455 section 4.1):
    /// `GET`, `Upgrade: websocket`, an `upgrade` token in `Connection`, a valid 16-byte base64
    /// `Sec-WebSocket-Key`, and `Sec-WebSocket-Version: 13`.
    pub fn isWebSocketUpgrade(r: *const Request, head: []const u8) bool {
        return std.mem.eql(u8, r.method.of(head), "GET") and
            r.fields.upgrade_websocket and
            r.fields.connection_upgrade and
            r.fields.sec_websocket_key != null and
            r.fields.sec_websocket_version_13 and
            !r.fields.ws_header_invalid;
    }

    /// Validated `Sec-WebSocket-Protocol` tokens offered by a request, joined by `'\n'`.
    pub const OfferedProtocols = struct {
        buf: []u8 = &.{},
        len: usize = 0,

        pub fn items(p: OfferedProtocols) []const u8 {
            return p.buf[0..p.len];
        }

        pub fn deinit(p: *OfferedProtocols, gpa: std.mem.Allocator) void {
            if (p.buf.len > 0) {
                std.crypto.secureZero(u8, p.buf);
                gpa.free(p.buf);
            }
            p.* = .{};
        }
    };

    /// Copies every comma-separated `Sec-WebSocket-Protocol` token offered by `r`, bounded only
    /// by `head_max`, and checks RFC 6455 section 4.1 token validity and uniqueness. Allocates
    /// nothing when no `Sec-WebSocket-Protocol` header is present.
    pub fn copyOfferedWebSocketProtocols(r: *const Request, gpa: std.mem.Allocator, head: []const u8) error{ Invalid, OutOfMemory }!OfferedProtocols {
        var total: usize = 0;
        var count: usize = 0;
        for (r.headers()) |h| {
            if (!eqlIgnoreCase(h.name.of(head), "sec-websocket-protocol")) continue;
            count += 1;
            total += h.value.len() + 1;
        }
        if (count == 0) return .{};
        const out = try gpa.alloc(u8, total);
        errdefer {
            std.crypto.secureZero(u8, out);
            gpa.free(out);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var n: usize = 0;
        for (r.headers()) |h| {
            if (!eqlIgnoreCase(h.name.of(head), "sec-websocket-protocol")) continue;
            var it = std.mem.splitScalar(u8, h.value.of(head), ',');
            var any = false;
            while (it.next()) |raw| {
                const tok = std.mem.trim(u8, raw, " \t");
                if (!isToken(tok)) return error.Invalid;
                const gop = try seen.getOrPut(gpa, tok);
                if (gop.found_existing) return error.Invalid;
                any = true;
                if (n > 0) {
                    out[n] = '\n';
                    n += 1;
                }
                @memcpy(out[n..][0..tok.len], tok);
                n += tok.len;
            }
            if (!any) return error.Invalid;
        }
        return .{ .buf = out, .len = n };
    }

    /// Reads a request head, `head`, which ends with its empty line. `host` and `port` are those
    /// of the connection: the name the program gave in the TLS handshake.
    pub fn parse(r: *Request, head: []const u8, host: []const u8, port: u16) Refusal!void {
        try r.parseHead(head);
        const host_span = r.fields.host orelse return error.NoHost;
        try checkHost(host_span.of(head), host, port);
    }

    /// `parse`, for a connection whose Host the reader sets itself: one Host line, of any name
    /// and port, written as a name or a bracketed IPv6 address, and an optional port.
    pub fn parseAnyHost(r: *Request, head: []const u8) Refusal!void {
        try r.parseHead(head);
        const host_span = r.fields.host orelse return error.NoHost;
        try wellFormedHost(host_span.of(head));
    }

    fn parseHead(r: *Request, head: []const u8) Refusal!void {
        const line_end = try firstLine(head);
        const line = head[0..line_end];
        // The method ends at the first space and the version starts after the last: a target with
        // a space in it is then read whole, and refused.
        const sp1 = std.mem.findScalar(u8, line, ' ') orelse return error.BadRequestLine;
        const sp2 = std.mem.findScalarLast(u8, line, ' ') orelse return error.BadRequestLine;
        if (sp1 == sp2) return error.BadRequestLine;
        const method = line[0..sp1];
        const target = line[sp1 + 1 .. sp2];
        const version = line[sp2 + 1 ..];
        if (method.len == 0 or method.len > 32) return error.BadMethod;
        for (method) |c| {
            if (!isTchar(c)) return error.BadMethod;
        }
        if (target.len == 0) return error.BadTarget;
        for (target) |c| {
            switch (c) {
                0x21...0x22, 0x24...0x7e => {},
                else => return error.BadTarget,
            }
        }
        if (!std.mem.eql(u8, version, "HTTP/1.1")) return error.BadVersion;
        // The target is a path on this host. A whole URL would name a host of its own, and some
        // servers take it over the Host header.
        if (target[0] != '/') return error.TargetNotOriginForm;
        r.method = .{ .start = 0, .end = @intCast(sp1) };
        r.target = .{ .start = @intCast(sp1 + 1), .end = @intCast(sp2) };
        if (std.mem.findScalar(u8, target, '?')) |q| {
            r.path = .{ .start = r.target.start, .end = r.target.start + @as(u32, @intCast(q)) };
            r.query = .{ .start = r.path.end + 1, .end = r.target.end };
        } else {
            r.path = r.target;
            r.query = null;
        }
        r.fields = .{};
        try r.fields.parse(head, line_end + 2);
        r.body = if (r.fields.chunked) .chunked else if (r.fields.content_length) |n| (if (n == 0) .none else .{ .length = n }) else .none;
    }
};

/// A Host of any value, written well: a name, or an IPv6 address in brackets, and a port of at
/// most 65535 after a colon when it gives one.
fn wellFormedHost(value: []const u8) Refusal!void {
    var name = value;
    if (value.len > 0 and value[0] == '[') {
        const close = std.mem.findScalar(u8, value, ']') orelse return error.BadHost;
        for (value[1..close]) |c| switch (c) {
            '0'...'9', 'a'...'f', 'A'...'F', ':', '.' => {},
            else => return error.BadHost,
        };
        if (close == 1) return error.BadHost;
        const rest = value[close + 1 ..];
        if (rest.len == 0) return;
        if (rest[0] != ':') return error.BadHost;
        _ = try portOf(rest[1..]);
        return;
    }
    if (std.mem.findScalarLast(u8, value, ':')) |colon| {
        _ = try portOf(value[colon + 1 ..]);
        name = value[0..colon];
    }
    if (name.len == 0) return error.BadHost;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_' => {},
        else => return error.BadHost,
    };
}

fn portOf(digits: []const u8) Refusal!u16 {
    if (digits.len == 0 or digits.len > 5) return error.BadHost;
    var n: u32 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.BadHost;
        n = n * 10 + (c - '0');
    }
    if (n > 65535) return error.BadHost;
    return @intCast(n);
}

/// The Host header names the connection's host, and its port when it gives one.
fn checkHost(value: []const u8, host: []const u8, port: u16) Refusal!void {
    if (value.len == 0) return error.BadHost;
    var name = value;
    if (std.mem.findScalarLast(u8, value, ':')) |colon| {
        if (try portOf(value[colon + 1 ..]) != port) return error.HostDiffers;
        name = value[0..colon];
    }
    for (name) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_' => {},
            else => return error.BadHost,
        }
    }
    if (!eqlIgnoreCase(name, host)) return error.HostDiffers;
}

pub const Response = struct {
    status: u16,
    fields: Fields,

    pub fn headers(r: *const Response) []const Header {
        return r.fields.headers[0..r.fields.count];
    }

    /// Whether this reply confirms a switch to WebSocket (RFC 6455 section 4.2.2, RFC 9110
    /// section 8.6): status `101`, `Upgrade: websocket` (and no other protocol), an `upgrade`
    /// token in `Connection`, `Sec-WebSocket-Accept`, at most one valid token
    /// `Sec-WebSocket-Protocol`, and no `Content-Length` or `Transfer-Encoding`.
    pub fn isWebSocketUpgrade(r: *const Response) bool {
        return r.status == 101 and
            r.fields.upgrade_websocket and
            !r.fields.upgrade_other and
            r.fields.connection_upgrade and
            r.fields.sec_websocket_accept != null and
            r.fields.ws_protocol_count <= 1 and
            !r.fields.ws_resp_proto_invalid and
            r.fields.content_length == null and
            !r.fields.chunked and
            !r.fields.ws_header_invalid;
    }

    /// Whether this reply's `Sec-WebSocket-Accept` matches the request's `Sec-WebSocket-Key`.
    pub fn matchesWebSocketKey(r: *const Response, reply_head: []const u8, req_key: []const u8) bool {
        const accept = r.fields.sec_websocket_accept orelse return false;
        var want: [28]u8 = undefined;
        return std.mem.eql(u8, accept.of(reply_head), webSocketAccept(req_key, &want));
    }

    /// Whether this reply's selected `Sec-WebSocket-Protocol` (if present) is a single token that
    /// appeared in `offered` (`'\n'`-separated tokens from `Request.copyOfferedWebSocketProtocols`).
    pub fn matchesWebSocketProtocol(r: *const Response, reply_head: []const u8, offered: []const u8) bool {
        const sel_span = r.fields.sec_websocket_protocol orelse return true;
        const sel = sel_span.of(reply_head);
        if (!isToken(sel) or offered.len == 0) return false;
        var it = std.mem.splitScalar(u8, offered, '\n');
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, sel)) return true;
        }
        return false;
    }

    /// Reads a reply's head. An older host's, in `HTTP/1.0`, is taken too, as a small server on a
    /// person's own computer often is one: its body ends by its length or with the connection, which
    /// is not used again whatever it says. That version has no chunks: some readers would take them
    /// as such and some as they stand, so one that names a transfer coding is refused. So is one
    /// that comes before the reply, or that switches protocols.
    pub fn parse(r: *Response, head: []const u8) Refusal!void {
        const line_end = try firstLine(head);
        const line = head[0..line_end];
        // "HTTP/1.1 200" and then nothing, or a space and a reason.
        if (line.len < 12) return error.BadStatusLine;
        const older = std.mem.eql(u8, line[0..9], "HTTP/1.0 ");
        if (!older and !std.mem.eql(u8, line[0..9], "HTTP/1.1 ")) return error.BadVersion;
        var status: u16 = 0;
        for (line[9..12]) |c| {
            if (c < '0' or c > '9') return error.BadStatusLine;
            status = status * 10 + (c - '0');
        }
        if (status < 100) return error.BadStatusLine;
        if (line.len > 12 and line[12] != ' ') return error.BadStatusLine;
        for (line[12..]) |c| {
            switch (c) {
                '\t', ' '...0x7e, 0x80...0xff => {},
                else => return error.ControlCharacter,
            }
        }
        r.status = status;
        r.fields = .{};
        try r.fields.parse(head, line_end + 2);
        if (!older) return;
        if (status < 200) return error.BadVersion;
        if (r.fields.chunked) return error.BadTransferEncoding;
        r.fields.connection_close = true;
    }

    /// How the reply's body is framed, given the method of the request it answers.
    pub fn body(r: *const Response, request_was_head: bool) BodyKind {
        if (request_was_head or r.status < 200 or r.status == 204 or r.status == 304) return .none;
        if (r.fields.chunked) return .chunked;
        if (r.fields.content_length) |n| return if (n == 0) .none else .{ .length = n };
        return .until_close;
    }
};

/// Removes every line of the header `name` from a head, in place. Returns the head's new length.
pub fn dropHeader(head: []u8, name: []const u8) usize {
    var len = head.len;
    var at = (std.mem.find(u8, head[0..len], "\r\n") orelse return len) + 2;
    while (at + 2 <= len) {
        const line_end = std.mem.findPos(u8, head[0..len], at, "\r\n") orelse break;
        if (line_end == at) break;
        const line = head[at..line_end];
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        if (eqlIgnoreCase(line[0..colon], name)) {
            const gone = line_end + 2 - at;
            std.mem.copyForwards(u8, head[at .. len - gone], head[line_end + 2 .. len]);
            len -= gone;
            continue;
        }
        at = line_end + 2;
    }
    return len;
}

test "a header is dropped from a head, every line of it" {
    var buf = "GET / HTTP/1.1\r\nHost: a\r\nSec-WebSocket-Extensions: permessage-deflate\r\nX: 1\r\nsec-websocket-extensions: x\r\n\r\n".*;
    const n = dropHeader(&buf, "sec-websocket-extensions");
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n\r\n", buf[0..n]);
}

pub const Segment = struct {
    kind: Kind,
    len: usize,

    pub const Kind = enum {
        /// Bytes HTTP adds around the body.
        framing,
        /// Bytes of the body.
        content,
        /// Header lines after a chunked body.
        trailer,
        /// The body is over; `len` is 0.
        end,

        pub fn isContent(k: Kind) bool {
            return switch (k) {
                .content => true,
                .framing, .trailer, .end => false,
            };
        }
    };
};

/// Splits the bytes of a body, as they come, into framing and content.
pub const Body = struct {
    state: State,
    remaining: u64 = 0,
    digits: u8 = 0,
    trailer_len: usize = 0,
    /// How much of the line being read was seen: for a trailer line, whether it is empty so far.
    line_len: usize = 0,

    const State = enum { length, until_close, size, size_lf, data, data_cr, data_lf, trailer, trailer_lf, done };

    pub fn init(kind: BodyKind) Body {
        return switch (kind) {
            .none => .{ .state = .done },
            .length => |n| .{ .state = .length, .remaining = n },
            .chunked => .{ .state = .size },
            .until_close => .{ .state = .until_close },
        };
    }

    pub fn done(b: *const Body) bool {
        return switch (b.state) {
            .done => true,
            else => false,
        };
    }

    /// The next segment at the start of `in`. `in` is not empty unless the body is done.
    pub fn next(b: *Body, in: []const u8) ChunkError!Segment {
        switch (b.state) {
            .done => return .{ .kind = .end, .len = 0 },
            .until_close => return .{ .kind = .content, .len = in.len },
            .length => {
                const n: usize = @intCast(@min(in.len, b.remaining));
                b.remaining -= n;
                if (b.remaining == 0) b.state = .done;
                return .{ .kind = .content, .len = n };
            },
            .size => {
                var i: usize = 0;
                while (i < in.len) : (i += 1) {
                    const c = in[i];
                    const d: u64 = switch (c) {
                        '0'...'9' => c - '0',
                        'a'...'f' => c - 'a' + 10,
                        'A'...'F' => c - 'A' + 10,
                        '\r' => {
                            if (b.digits == 0) return error.BadChunkSize;
                            b.state = .size_lf;
                            return .{ .kind = .framing, .len = i + 1 };
                        },
                        ';', ' ', '\t' => return error.ChunkExtension,
                        else => return error.BadChunkSize,
                    };
                    if (b.digits == 16) return error.BadChunkSize;
                    b.remaining = (b.remaining << 4) | d;
                    b.digits += 1;
                    // No chunk is larger than the boundary ever forwards: a reader that keeps a
                    // size in 32 or 63 bits would see another body than this one.
                    if (b.remaining > chunk_max) return error.BadChunkSize;
                }
                return .{ .kind = .framing, .len = in.len };
            },
            .size_lf => {
                if (in[0] != '\n') return error.BadChunkSize;
                b.digits = 0;
                if (b.remaining == 0) {
                    b.state = .trailer;
                    b.line_len = 0;
                } else {
                    b.state = .data;
                }
                return .{ .kind = .framing, .len = 1 };
            },
            .data => {
                const n: usize = @intCast(@min(in.len, b.remaining));
                b.remaining -= n;
                if (b.remaining == 0) b.state = .data_cr;
                return .{ .kind = .content, .len = n };
            },
            .data_cr => {
                if (in[0] != '\r') return error.BadChunkEnding;
                b.state = .data_lf;
                return .{ .kind = .framing, .len = 1 };
            },
            .data_lf => {
                if (in[0] != '\n') return error.BadChunkEnding;
                b.state = .size;
                return .{ .kind = .framing, .len = 1 };
            },
            .trailer => {
                // Lines up to the empty one. An empty line at once is the common case.
                var i: usize = 0;
                while (i < in.len) : (i += 1) {
                    const c = in[i];
                    if (c == '\r') {
                        const empty = b.line_len == 0;
                        b.state = .trailer_lf;
                        b.trailer_len += i + 1;
                        if (b.trailer_len > trailer_max) return error.TrailerTooLarge;
                        // `line_len` 0 after the CR means the line was empty.
                        b.line_len = if (empty) 0 else 1;
                        return .{ .kind = if (empty and b.trailer_len == 1) .framing else .trailer, .len = i + 1 };
                    }
                    if (c == '\n' or (c < 0x20 and c != '\t') or c == 0x7f) return error.BadTrailer;
                    b.line_len += 1;
                }
                b.trailer_len += in.len;
                if (b.trailer_len > trailer_max) return error.TrailerTooLarge;
                return .{ .kind = .trailer, .len = in.len };
            },
            .trailer_lf => {
                if (in[0] != '\n') return error.BadTrailer;
                const was_empty = b.line_len == 0;
                const only = b.trailer_len == 1;
                b.trailer_len += 1;
                if (was_empty) {
                    b.state = .done;
                } else {
                    b.state = .trailer;
                    b.line_len = 0;
                }
                return .{ .kind = if (was_empty and only) .framing else .trailer, .len = 1 };
            },
        }
    }
};

const testing = std.testing;

fn parseReq(head: []const u8) Refusal!Request {
    var r: Request = undefined;
    try r.parse(head, "api.anthropic.com", 443);
    return r;
}

test "a plain request is read: method, path, query, headers and body" {
    const head = "POST /v1/messages?beta=true HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nx-api-key:  abc \r\nContent-Length: 12\r\n\r\n";
    const r = try parseReq(head);
    try testing.expectEqualStrings("POST", r.method.of(head));
    try testing.expectEqualStrings("/v1/messages", r.path.of(head));
    try testing.expectEqualStrings("beta=true", r.query.?.of(head));
    try testing.expectEqual(@as(usize, 4), r.headers().len);
    try testing.expectEqualStrings("x-api-key", r.headers()[2].name.of(head));
    try testing.expectEqualStrings("abc", r.headers()[2].value.of(head));
    try testing.expectEqual(BodyKind{ .length = 12 }, r.body);
    try testing.expectEqual(@as(?usize, head.len), try headEnd(head ++ "body"));
    try testing.expectEqual(@as(?usize, null), try headEnd(head[0 .. head.len - 1]));
}

test "a request that asks its server for another method or path says so, and one that only looks like it does not" {
    const Case = struct { head: []const u8, method: bool, path: bool };
    const cases = [_]Case{
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-HTTP-Method-Override: DELETE\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nx-http-method: DELETE\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-METHOD-OVERRIDE: DELETE\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX_HTTP_METHOD_OVERRIDE: DELETE\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nx-http_method: DELETE\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_MeThOd=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?%5fmethod=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?%5Fmethod=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?%2emethod=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?.method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_m%65thod=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?+_method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?+.method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?%20%20.method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?a=1&_method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?a=1;_method=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_method HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_method%00x=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a?_method%00=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = true, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-Original-URL: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nx-rewrite-url: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX_Original_URL: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-Original-URI: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-Forwarded-Uri: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-Forwarded-Prefix: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX_Forwarded_Prefix: /admin\r\n\r\n", .method = false, .path = true },
        .{ .head = "GET /a?_method=PUT HTTP/1.1\r\nHost: x\r\nX-Rewrite-URL: /admin\r\n\r\n", .method = true, .path = true },
        // Only alike.
        .{ .head = "GET /a?_met%00hod=DELETE HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?method=card HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?payment_method=1 HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?x=foo_method HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?x=_method HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?_methods=1 HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?__method=1 HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a?a+_method=1 HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /_method HTTP/1.1\r\nHost: x\r\n\r\n", .method = false, .path = false },
        .{ .head = "GET /a HTTP/1.1\r\nHost: x\r\nX-Method: DELETE\r\nX-Original-Host: y\r\nX-HTTP-Method-Overrides: z\r\n\r\n", .method = false, .path = false },
    };
    for (cases) |k| {
        var r: Request = undefined;
        try r.parseAnyHost(k.head);
        const o = r.overrides(k.head);
        testing.expect(o.method == k.method and o.path == k.path) catch |err| {
            std.debug.print("read wrong: {s}\n", .{k.head});
            return err;
        };
    }
}

test "every second spelling of a request is refused, each by name" {
    const cases = [_]struct { []const u8, Refusal }{
        .{ "GET / HTTP/1.1\nHost: api.anthropic.com\r\n\r\n", error.BareLineFeed },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\rb\r\n\r\n", error.BareCarriageReturn },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\x00b\r\n\r\n", error.ControlCharacter },
        .{ "GET /\r\nHost: api.anthropic.com\r\n\r\n", error.BadRequestLine },
        .{ "GET  / HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "G(T / HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadMethod },
        .{ "GET /a\tb HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "GET /a#b HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "GET https://evil.example/ HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.TargetNotOriginForm },
        .{ "GET * HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.TargetNotOriginForm },
        .{ "GET / HTTP/1.0\r\nHost: api.anthropic.com\r\n\r\n", error.BadVersion },
        .{ "GET / HTTP/1.1\r\nHost : api.anthropic.com\r\n\r\n", error.SpaceBeforeColon },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\r\n b\r\n\r\n", error.FoldedLine },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nno colon\r\n\r\n", error.BadHeaderName },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx y: a\r\n\r\n", error.BadHeaderName },
        .{ "GET / HTTP/1.1\r\nx: a\r\n\r\n", error.NoHost },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nhost: api.anthropic.com\r\n\r\n", error.TwoHosts },
        .{ "GET / HTTP/1.1\r\nHost: evil.example\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com:8443\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: user@api.anthropic.com\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com, evil.example\r\n\r\n", error.BadHost },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n", error.TwoContentLengths },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: +5\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 5, 5\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 0x10\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", error.BadTransferEncoding },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", error.TwoTransferEncodings },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n", error.LengthAndChunked },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer_Encoding: chunked\r\n\r\n", error.AmbiguousFramingName },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent_Length: 5\r\n\r\n", error.AmbiguousFramingName },
    };
    for (cases) |case| {
        try testing.expectError(case[1], parseReq(case[0]));
    }
    // The host of the connection in another case, and with its port, is the same host.
    _ = try parseReq("GET / HTTP/1.1\r\nHOST: API.Anthropic.com:443\r\n\r\n");
}

test "a Host whose name holds `_` is read, on a read host of that name and to a service of the Mac" {
    var r: Request = undefined;
    try r.parse("GET / HTTP/1.1\r\nHost: My_App.example.com:443\r\n\r\n", "my_app.example.com", 443);
    try testing.expectError(error.HostDiffers, r.parse("GET / HTTP/1.1\r\nHost: my_app.example.com\r\n\r\n", "myapp.example.com", 443));
    try r.parseAnyHost("GET / HTTP/1.1\r\nHost: ollama_1:11434\r\n\r\n");
}

test "a reply's status and body framing" {
    var r: Response = undefined;
    try r.parse("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqual(BodyKind.chunked, r.body(false));
    try testing.expectEqual(BodyKind.none, r.body(true));
    try r.parse("HTTP/1.1 204\r\n\r\n");
    try testing.expectEqual(BodyKind.none, r.body(false));
    try r.parse("HTTP/1.1 200 OK\r\n\r\n");
    try testing.expectEqual(BodyKind.until_close, r.body(false));
    try testing.expectError(error.LengthAndChunked, r.parse("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n"));
    // An older host's: its body ends by its length or by the close, and its connection is not used
    // again, whatever it says.
    try r.parse("HTTP/1.0 200 OK\r\n\r\n");
    try testing.expectEqual(BodyKind.until_close, r.body(false));
    try testing.expect(r.fields.connection_close);
    try r.parse("HTTP/1.0 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\n");
    try testing.expectEqual(BodyKind{ .length = 5 }, r.body(false));
    try testing.expect(r.fields.connection_close);
    try testing.expectError(error.BadTransferEncoding, r.parse("HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"));
    // It has no reply before the reply, and switches to nothing.
    try testing.expectError(error.BadVersion, r.parse("HTTP/1.0 100 Continue\r\n\r\n"));
    try testing.expectError(error.BadVersion, r.parse("HTTP/1.0 101 Switching Protocols\r\n\r\n"));
    try testing.expectError(error.BadVersion, r.parse("HTTP/0.9 200 OK\r\n\r\n"));
    try testing.expectError(error.BadVersion, r.parse("HTTP/2.0 200 OK\r\n\r\n"));
    try testing.expectError(error.BadStatusLine, r.parse("HTTP/1.1 20x OK\r\n\r\n"));
}

/// Reads a whole chunked body in pieces and returns its content.
fn dechunk(wire: []const u8, rnd: std.Random, content: *std.ArrayList(u8), trailer: *std.ArrayList(u8)) !usize {
    var b = Body.init(.chunked);
    var at: usize = 0;
    content.clearRetainingCapacity();
    trailer.clearRetainingCapacity();
    while (!b.done()) {
        if (at == wire.len) return error.Truncated;
        const n = @min(wire.len - at, 1 + rnd.uintLessThan(usize, 7));
        const seg = try b.next(wire[at..][0..n]);
        switch (seg.kind) {
            .content => try content.appendSlice(testing.allocator, wire[at..][0..seg.len]),
            .trailer => try trailer.appendSlice(testing.allocator, wire[at..][0..seg.len]),
            .framing, .end => {},
        }
        at += seg.len;
    }
    return at;
}

test "a chunked body in pieces of any size gives its content, and stops where it ends" {
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    var trailer: std.ArrayList(u8) = .empty;
    defer trailer.deinit(testing.allocator);
    const wire = "5\r\nhello\r\nA\r\n, chunked \r\n0\r\n\r\nNEXT";
    for (0..200) |_| {
        const used = try dechunk(wire, rnd, &content, &trailer);
        try testing.expectEqualStrings("hello, chunked ", content.items);
        try testing.expectEqual(wire.len - 4, used);
        try testing.expectEqual(@as(usize, 0), trailer.items.len);
    }
    const with_trailer = "3\r\nabc\r\n0\r\nx-sum: 1\r\ny: 2\r\n\r\n";
    for (0..200) |_| {
        const used = try dechunk(with_trailer, rnd, &content, &trailer);
        try testing.expectEqualStrings("abc", content.items);
        try testing.expectEqualStrings("x-sum: 1\r\ny: 2\r\n\r\n", trailer.items);
        try testing.expectEqual(with_trailer.len, used);
    }
    const bad = [_]struct { []const u8, ChunkError }{
        .{ "5;ext=1\r\nhello\r\n0\r\n\r\n", error.ChunkExtension },
        .{ "5 \r\nhello\r\n0\r\n\r\n", error.ChunkExtension },
        .{ "\r\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "5\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "0x5\r\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "11111111111111111\r\n", error.BadChunkSize },
        .{ "5\r\nhelloXX0\r\n\r\n", error.BadChunkEnding },
        .{ "5\r\nhello\n0\r\n\r\n", error.BadChunkEnding },
        .{ "0\r\nx: a\nb\r\n\r\n", error.BadTrailer },
    };
    for (bad) |case| {
        try testing.expectError(case[1], dechunk(case[0], rnd, &content, &trailer));
    }
}

test "a body with a length stops at its length" {
    var b = Body.init(.{ .length = 5 });
    const seg = try b.next("hello world");
    try testing.expectEqual(Segment{ .kind = .content, .len = 5 }, seg);
    try testing.expect(b.done());
}

test "a chunk larger than a terabyte is refused, as soon as its size says so" {
    var b = Body.init(.chunked);
    try std.testing.expectError(error.BadChunkSize, b.next("FFFFFFFFFFFFFFFF\r\n"));
    var c = Body.init(.chunked);
    try std.testing.expectError(error.BadChunkSize, c.next("10000000001\r\n"));
    var ok = Body.init(.chunked);
    _ = try ok.next("10000000000\r\n");
}

test "websocket upgrade requires GET, Upgrade: websocket and a Connection upgrade token" {
    // RFC 6455 section 1.3 example key and its expected Sec-WebSocket-Accept.
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    var computed: [28]u8 = undefined;
    try testing.expectEqualStrings(accept, webSocketAccept(key, &computed));

    // Missing Connection: upgrade, non-token substring, wrong method, missing key or version:
    // none is a WebSocket upgrade.
    const not_ws = [_][]const u8{
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: keep-alive\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: notupgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: keep-alive upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "POST /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: not-a-key\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 8\r\n\r\n",
    };
    for (not_ws) |raw| {
        const r = try parseReq(raw);
        try testing.expect(!r.isWebSocketUpgrade(raw));
    }
    const ok_ws = [_][]const u8{
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: WebSocket\r\nConnection: keep-alive, upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: keep-alive\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n",
    };
    for (ok_ws) |raw| {
        const r = try parseReq(raw);
        try testing.expect(r.isWebSocketUpgrade(raw));
    }
    const bad_resp = [_][]const u8{
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket, h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: a\r\nSec-WebSocket-Protocol: b\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: \r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: a, b\r\n\r\n",
        "HTTP/1.1 200 OK\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
    };
    for (bad_resp) |raw| {
        var resp: Response = undefined;
        try resp.parse(raw);
        try testing.expect(!resp.isWebSocketUpgrade());
    }
    const ok_resp = [_][]const u8{
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: WebSocket\r\nConnection: keep-alive, upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n",
    };
    for (ok_resp) |raw| {
        var resp: Response = undefined;
        try resp.parse(raw);
        try testing.expect(resp.isWebSocketUpgrade());
        try testing.expect(resp.matchesWebSocketKey(raw, key));
        try testing.expect(!resp.matchesWebSocketKey(raw, "AAAAAAAAAAAAAAAAAAAAAA=="));
        try testing.expect(resp.matchesWebSocketProtocol(raw, ""));
    }
    // Subprotocol negotiation: response may only select a token the client offered, duplicate
    // offers are rejected (RFC 6455 section 4.1), and long (>512 B) offers within head_max work.
    const req_proto = "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat, superchat\r\n\r\n";
    const parsed_proto = try parseReq(req_proto);
    var offered = try parsed_proto.copyOfferedWebSocketProtocols(testing.allocator, req_proto);
    defer offered.deinit(testing.allocator);
    try testing.expectEqualStrings("chat\nsuperchat", offered.items());
    var sel_ok: Response = undefined;
    const sel_ok_raw = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: superchat\r\n\r\n";
    try sel_ok.parse(sel_ok_raw);
    try testing.expect(sel_ok.isWebSocketUpgrade());
    try testing.expect(sel_ok.matchesWebSocketProtocol(sel_ok_raw, offered.items()));
    try testing.expect(!sel_ok.matchesWebSocketProtocol(sel_ok_raw, ""));
    try testing.expect(!sel_ok.matchesWebSocketProtocol(sel_ok_raw, "other"));

    const dup_proto = "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat, chat\r\n\r\n";
    const parsed_dup = try parseReq(dup_proto);
    try testing.expectError(error.Invalid, parsed_dup.copyOfferedWebSocketProtocols(testing.allocator, dup_proto));

    const long_tok: [600]u8 = @splat('p');
    const long_proto = "GET /v1/ws HTTP/1.1\r\nHost: api.anthropic.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: " ++ long_tok ++ "\r\n\r\n";
    const parsed_long = try parseReq(long_proto);
    var long_offered = try parsed_long.copyOfferedWebSocketProtocols(testing.allocator, long_proto);
    defer long_offered.deinit(testing.allocator);
    try testing.expectEqualStrings(&long_tok, long_offered.items());
}
