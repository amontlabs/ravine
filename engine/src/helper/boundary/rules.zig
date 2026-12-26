//! A computer's rules at the boundary (`allow-hold-or-deny`, `which-rule-wins`, `rules-are-data`,
//! `rule-carries-its-data`).
//!
//! A rule is data: an id, an action (allow, hold or deny), and what it matches, which it carries
//! itself: a host, and on a request Ravine reads, a method and a path prefix. Rules have no order.
//! The verdict on a request is the strictest action among the rules that match it: deny beats
//! hold, hold beats allow, and a request no rule allows is denied.
//!
//! Besides the rules the engine issues, three things act as rules here, so that one decision
//! covers them all:
//!
//! - each host on a limited computer's list is an allow rule for that host;
//! - an open computer allows every host;
//! - "ask on unlisted hosts" is a hold rule for every host no allow rule names.
//!
//! A rule that names a method or a path matches only what Ravine can read. On a connection Ravine
//! does not read, those facts are not known: a hold or deny rule that may match is taken to match,
//! and an allow rule that may match is not, so that what is not known never lets more through.
//!
//! The decision is a pure function of the rules and the facts, so that the same rules in any order
//! give the same verdict (`StrictestWinsOrderFree`).
//!
//! A tool rule matches the tools a model call turns on that the provider runs
//! (`tools-the-provider-runs`), not a request: it takes no part in `decide`, `listed` or
//! `hostDenied`, and lets no host through. `decideTools` decides a limited computer's read model
//! call by the tools it turns on: each tool by the strictest tool rule that matches it, a tool no
//! rule matches denied, and the call by the strictest of its tools. A tool whose kind could not be
//! read, or whose kind Ravine does not know, is never matched by an allow.

const std = @import("std");

pub const Action = enum(u8) {
    allow = 1,
    hold = 2,
    deny = 3,

    /// The strictness that decides which rule wins: higher wins.
    pub fn rank(a: Action) u8 {
        return switch (a) {
            .allow => 1,
            .hold => 2,
            .deny => 3,
        };
    }

    /// Whether the action lets a request through.
    pub fn allows(a: Action) bool {
        return switch (a) {
            .allow => true,
            .hold, .deny => false,
        };
    }

    /// Whether the action refuses a request.
    pub fn denies(a: Action) bool {
        return switch (a) {
            .deny => true,
            .allow, .hold => false,
        };
    }

    /// The action of strictness `r`, 1 to 3.
    fn ofRank(r: u8) ?Action {
        return switch (r) {
            1 => .allow,
            2 => .hold,
            3 => .deny,
            else => null,
        };
    }

    pub fn parse(text: []const u8) ?Action {
        return std.meta.stringToEnum(Action, text);
    }
};

/// The longest id, method, path prefix and reason a rule may carry.
pub const id_max = 64;
pub const method_max = 16;
pub const path_max = 256;
pub const reason_max = 200;
/// The longest tool kind a tool rule names, and the longest a tool's kind is kept.
pub const tool_kind_max = 64;
/// The most rules one computer holds.
pub const rules_max = 64;

/// Which tools a tool rule matches; `none` for a rule that matches requests.
pub const ToolMatch = union(enum) {
    none,
    /// Every tool.
    any,
    /// A tool whose kind is exactly this text.
    equals: []const u8,
    /// A tool whose kind starts with this text: `web_search_` matches `web_search_20250305`.
    versioned_prefix: []const u8,
};

/// How a service rule compares a field of a call's JSON body with each of its values.
pub const FieldOp = enum {
    equals,
    prefix,
    suffix,

    pub fn parse(text: []const u8) ?FieldOp {
        return std.meta.stringToEnum(FieldOp, text);
    }
};

/// The longest key of a body's field a service rule names, and of each value it compares it
/// with; and the most values.
pub const field_max = 64;
pub const field_values_max = 8;
/// The lowest port a service is granted on.
pub const service_port_min: u16 = 1024;

/// A top-level field of a call's JSON body a service rule matches (`operation-of-a-request`).
pub const FieldMatch = struct {
    key: []const u8,
    op: FieldOp,
    values: []const []const u8,
};

pub const Rule = struct {
    /// Stable, chosen by the engine: what the record and a refusal name.
    id: []const u8,
    action: Action,
    /// Lowercase, without its last dot. Empty for a service rule, which names no host.
    host: []const u8,
    /// When set, the request's method (`GET`, `POST`): exactly for an allow, whatever its case
    /// for a hold or a deny.
    method: ?[]const u8 = null,
    /// When set, the path the request's path is, or is under (`prefixMatch`).
    path_prefix: ?[]const u8 = null,
    /// `path_prefix` normalized (`normalizePath`), which `config.parse` keeps so that no request
    /// normalizes it again. Null: not kept, or it does not normalize.
    normalized_prefix: ?[]const u8 = null,
    /// What a refusal by this rule says it refused, in plain words. Empty: the refusal says the
    /// rule's id and the host.
    reason: []const u8 = "",
    /// The tools of a model call it matches: any but `none` makes it a tool rule, which names
    /// no method or path and takes part only in `decideTools`.
    tool: ToolMatch = .none,
    /// The port of the service of your Mac whose calls it decides; 0 for a rule on the network.
    /// A service rule names no host and no tool, and takes no part in any decision on the
    /// network: it decides only the calls on its service's channel.
    service: u16 = 0,
    /// The field of a call's body a service rule matches, with its method and path.
    field: ?FieldMatch = null,

    /// Whether the rule names more than a host: then it matches only a request Ravine reads.
    pub fn narrow(r: *const Rule) bool {
        return r.method != null or r.path_prefix != null;
    }

    /// Whether the rule matches the tools of a model call rather than requests.
    pub fn isTool(r: *const Rule) bool {
        return switch (r.tool) {
            .none => false,
            .any, .equals, .versioned_prefix => true,
        };
    }

    /// Whether the rule decides calls to a service of your Mac rather than the network.
    pub fn isService(r: *const Rule) bool {
        return r.service != 0;
    }

    /// Whether every field is within its bounds and of the form the boundary reads.
    pub fn valid(r: *const Rule) bool {
        if (r.id.len == 0 or r.id.len > id_max or !printable(r.id)) return false;
        if (r.service != 0) {
            // A service rule names exactly its service: no host and no tool.
            if (r.service < service_port_min or r.host.len != 0 or r.isTool()) return false;
        } else {
            if (r.host.len == 0 or r.host.len > 253 or !hostLike(r.host)) return false;
            if (r.field != null) return false;
        }
        if (r.field) |f| {
            if (!validFieldText(f.key) or f.values.len == 0 or f.values.len > field_values_max) return false;
            for (f.values) |v| if (!validFieldText(v)) return false;
        }
        switch (r.tool) {
            .none => {},
            .any => if (r.narrow()) return false,
            .equals, .versioned_prefix => |k| if (r.narrow() or !validToolKind(k)) return false,
        }
        if (r.method) |m| {
            if (m.len == 0 or m.len > method_max) return false;
            for (m) |ch| if (!std.ascii.isUpper(ch)) return false;
        }
        if (r.path_prefix) |p| {
            if (p.len == 0 or p.len > path_max or p[0] != '/' or !printable(p) or !oneReading(p)) return false;
        }
        if (r.reason.len > reason_max or !printable(r.reason)) return false;
        return true;
    }
};

/// Whether a rule's path prefix reads the same to every host: no path parameter, no back slash
/// or escaped slash, and no `.` or `..` segment, escaped or not. Normalizing such a prefix never
/// makes it name more paths than it says.
fn oneReading(prefix: []const u8) bool {
    if (std.mem.indexOfAny(u8, prefix, ";\\") != null) return false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, prefix, i, '%')) |at| : (i = at + 1) {
        if (prefix.len - at < 3) continue;
        const code = prefix[at + 1 .. at + 3];
        if (std.ascii.eqlIgnoreCase(code, "2f") or std.ascii.eqlIgnoreCase(code, "5c")) return false;
    }
    var it = std.mem.splitScalar(u8, prefix, '/');
    while (it.next()) |seg| if (dotSegment(seg)) return false;
    return true;
}

/// Whether `seg` reads as `.` or `..`, each dot written as it is or escaped.
pub fn dotSegment(seg: []const u8) bool {
    var dots: usize = 0;
    var j: usize = 0;
    while (j < seg.len) {
        if (seg[j] == '.') {
            j += 1;
        } else if (seg.len - j >= 3 and seg[j] == '%' and std.ascii.eqlIgnoreCase(seg[j + 1 .. j + 3], "2e")) {
            j += 3;
        } else return false;
        dots += 1;
    }
    return dots == 1 or dots == 2;
}

fn validVisible(text: []const u8, max: usize) bool {
    if (text.len == 0 or text.len > max) return false;
    for (text) |ch| if (ch <= 0x20 or ch >= 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

/// A field's key or a value a service rule compares it with: 1 to `field_max` visible ASCII
/// bytes, no quote or back slash.
pub fn validFieldText(text: []const u8) bool {
    return validVisible(text, field_max);
}

/// A tool kind a rule names: 1 to `tool_kind_max` visible ASCII bytes, no quote or back slash.
pub fn validToolKind(kind: []const u8) bool {
    return validVisible(kind, tool_kind_max);
}

fn printable(text: []const u8) bool {
    for (text) |ch| if (ch < 0x20 or ch == 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

fn hostLike(text: []const u8) bool {
    for (text) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '.' or ch == '-' or ch == '_')) return false;
    }
    return true;
}

/// Whether a request asks the server to take another method, or another path, than its request
/// line says: by a header such as `X-HTTP-Method-Override` or `X-Original-URL`, or by `_method` in
/// its query, which server frameworks follow. Its method, or its path, is then not known: a rule
/// that names one matches it as on a connection Ravine does not read.
pub const Overridden = packed struct(u2) {
    method: bool = false,
    path: bool = false,

    pub fn any(o: Overridden) bool {
        return o.method or o.path;
    }

    /// The record's word for it: `method`, `path` or `method-and-path`; empty for neither.
    pub fn word(o: Overridden) []const u8 {
        if (o.method and o.path) return "method-and-path";
        if (o.method) return "method";
        if (o.path) return "path";
        return "";
    }

    /// The same in words a refusal says: `method`, `path` or `method and path`.
    pub fn words(o: Overridden) []const u8 {
        if (o.method and o.path) return "method and path";
        return o.word();
    }

    pub fn of(o: anytype) Overridden {
        return .{ .method = o.method, .path = o.path };
    }
};

/// What the boundary knows of a request when it decides it.
pub const Facts = struct {
    /// Lowercase.
    host: []const u8,
    /// The request's method and path, when Ravine reads the connection; null otherwise.
    method: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// The request asks the server to take another method or path than `method` and `path`.
    overridden: Overridden = .{},
};

/// The computer's setting the rules are read with.
pub const Mode = enum { open, limited, closed };

/// Where a verdict came from.
pub const By = union(enum) {
    /// A rule the engine issued, by its index in the list.
    rule: usize,
    /// The limited computer's list of hosts.
    list,
    /// The open computer's setting, which allows every host.
    open,
    /// "Ask on unlisted hosts".
    ask_unlisted,
    /// A closed computer.
    closed,
    /// No rule matched.
    none,
};

pub const Verdict = struct {
    /// Null when no rule matched: the request is denied.
    action: ?Action,
    by: By,

    /// The place of the rule that decided among those decided by; null when none of them did.
    pub fn rule(v: Verdict) ?usize {
        return switch (v.by) {
            .rule => |i| i,
            .list, .open, .ask_unlisted, .closed, .none => null,
        };
    }

    /// Whether the request goes on: allowed by a rule.
    pub fn allows(v: Verdict) bool {
        return if (v.action) |a| a.allows() else false;
    }

    /// Whether the request is refused: denied by a rule, by a closed computer, or by no rule.
    pub fn denies(v: Verdict) bool {
        return if (v.action) |a| a.denies() else true;
    }
};

/// How a rule's narrower facts compare with what is known, from the least to the most sure.
const Match = enum(u2) {
    no,
    maybe,
    yes,

    fn least(a: Match, b: Match) Match {
        return if (@backingInt(a) < @backingInt(b)) a else b;
    }

    fn most(a: Match, b: Match) Match {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

/// What the rules know of a request.
const Known = struct {
    host: []const u8,
    method: ?[]const u8,
    /// Its path in every way a host may read it (`Reading`), each null when it is not a path.
    /// Null when the path is not known.
    paths: ?[]const ?[]const u8,
};

fn matchOf(r: *const Rule, f: *const Known) Match {
    if (!std.ascii.eqlIgnoreCase(r.host, f.host)) return .no;
    return narrowMatchOf(r, f);
}

/// How a rule's method and path compare with what is known of a request, whatever it names
/// besides.
fn narrowMatchOf(r: *const Rule, f: *const Known) Match {
    var out: Match = .yes;
    if (r.method) |m| {
        if (f.method) |fm| {
            // Methods differ by case, but server frameworks read one in capitals whatever its
            // case: `delete` may be a `DELETE`.
            if (!std.ascii.eqlIgnoreCase(m, fm)) return .no;
            if (!std.mem.eql(u8, m, fm)) out = .maybe;
        } else out = .maybe;
    }
    if (r.path_prefix) |p| {
        // The prefix is read as the path is, so that `/a//b` names what `/a/b` does: a valid one
        // reads the same every way (`oneReading`).
        const want = r.normalized_prefix orelse return normalizingMatchOf(r, p, f);
        const paths = f.paths orelse return .maybe;
        // An allow holds only where every reading falls under it; a refusal or a hold wherever
        // any does.
        const allows = r.action.allows();
        var under: Match = if (allows) .yes else .no;
        for (paths) |path| {
            const m = prefixMatch(want, path, allows);
            under = if (allows) under.least(m) else under.most(m);
            // No other reading can change it.
            switch (under) {
                .no => if (allows) break,
                .yes => if (!allows) break,
                .maybe => {},
            }
        }
        out = out.least(under);
    }
    return out;
}

/// `narrowMatchOf` for a rule whose prefix `p` is not kept normalized. One that does not
/// normalize may match any path: it counts only when it refuses or holds.
fn normalizingMatchOf(r: *const Rule, p: []const u8, f: *const Known) Match {
    var buf: [path_max + 1]u8 = undefined;
    var kept = r.*;
    kept.normalized_prefix = normalizePath(p, &buf, .segments) orelse return .maybe;
    return narrowMatchOf(&kept, f);
}

/// Gives `run` its `ctx` and what the rules know of `f`. The readings of the path are on this
/// call's stack, in buffers for as many as the path has: one for nearly every path.
fn withKnown(f: Facts, ctx: anytype, comptime run: anytype) Returned(run) {
    var known: Known = .{ .host = f.host, .method = if (f.overridden.method) null else f.method, .paths = null };
    const path = (if (f.overridden.path) null else f.path) orelse return run(ctx, &known);
    const differing: Reading.Flags = @bitCast(Reading.triggeredBy(path));
    return switch (@popCount(differing)) {
        inline 0...5 => |flags| @call(.never_inline, withReadings, .{ @as(usize, 1) << flags, &known, path, differing, ctx, run }),
        else => @call(.never_inline, withReadings, .{ readings_max, &known, path, differing, ctx, run }),
    };
}

/// `withKnown` for a path with `count` readings: one for each combination of the flags
/// `differing`. A flag whose byte is not in the path reads it as the flag cleared does.
fn withReadings(comptime count: usize, known: *Known, path: []const u8, differing: Reading.Flags, ctx: anytype, comptime run: anytype) Returned(run) {
    var bufs: [count][request_path_max]u8 = undefined;
    var readings: [count]?[]const u8 = undefined;
    var n: usize = 0;
    for (0..readings_max) |i| {
        const flags: Reading.Flags = @intCast(i);
        if (flags & ~differing != 0) continue;
        readings[n] = normalizePath(path, &bufs[n], @bitCast(flags));
        n += 1;
    }
    known.paths = readings[0..n];
    return run(ctx, known);
}

fn Returned(comptime run: anytype) type {
    return @typeInfo(@TypeOf(run)).@"fn".return_type orelse @compileError("a function whose result type is not known until it is called");
}

/// How a rule's prefix `want` compares with one reading of a path, both normalized. An allow
/// names the path it says and the paths under it, exactly: `/api/tags` is `/api/tags` and
/// `/api/tags/...`, never `/api/tagsX`, `/API/tags` or `/api/tags%3Ax`. A hold or a deny may
/// match whatever a service could take for its prefix (fails closed): its letters in any case,
/// every escape read as its byte (`/v1/models%3Aload` for `/v1/models:load`), a path that only
/// begins with it (`/adminX` for `/admin`), and its path without a slash at its end.
fn prefixMatch(want: []const u8, path: ?[]const u8, allows: bool) Match {
    const got = path orelse return .maybe;
    if (allows) return if (underPrefix(got, want)) .yes else .no;
    return if (looselyStartsWith(got, want)) .yes else .no;
}

/// Whether `path` is `prefix` or a path under it: the prefix ends on a segment's end.
fn underPrefix(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or prefix[prefix.len - 1] == '/' or path[prefix.len] == '/';
}

/// Whether `path` starts with `prefix` once each escape of either is read as its byte and their
/// letters are read without their case. A prefix that ends on a slash covers its path without that
/// slash too (`/admin` for `/admin/`): Express and Rails serve the two alike.
fn looselyStartsWith(path: []const u8, prefix: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (j < prefix.len) {
        if (i >= path.len) return j + 1 == prefix.len and prefix[j] == '/';
        const a = decodedAt(path, &i);
        const b = decodedAt(prefix, &j);
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

/// The byte at `at.*` of `s`, an escape read as the byte it names; `at` moves past it.
fn decodedAt(s: []const u8, at: *usize) u8 {
    const k = at.*;
    if (s[k] == '%' and s.len - k >= 3) {
        const hi = std.fmt.charToDigit(s[k + 1], 16) catch 0xff;
        const lo = std.fmt.charToDigit(s[k + 2], 16) catch 0xff;
        if (hi != 0xff and lo != 0xff) {
            at.* = k + 3;
            return hi * 16 + lo;
        }
    }
    at.* = k + 1;
    return s[k];
}

/// Whether a rule takes part in the verdict on `f`: one that surely matches, and one that may,
/// when it refuses rather than allows.
fn counts(r: *const Rule, f: *const Known) bool {
    // A tool rule matches the tools of a model call, never a request; a service rule matches
    // only the calls on its service's channel.
    if (r.isTool() or r.isService()) return false;
    return switch (matchOf(r, f)) {
        .no => false,
        .yes => true,
        .maybe => !r.action.allows(),
    };
}

/// Whether host `host` is listed: on the computer's list, or named by an allow rule that names
/// only a host. "Ask on unlisted hosts" holds every host that is not.
pub fn listed(list: []const []const u8, rules: []const Rule, host: []const u8) bool {
    for (list) |h| if (std.ascii.eqlIgnoreCase(h, host)) return true;
    for (rules) |*r| {
        if (r.action.allows() and !r.narrow() and !r.isTool() and !r.isService() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
    }
    return false;
}

/// Whether a deny rule that names only `host` is in force: the host is refused whatever it asks,
/// is never looked up upstream and never opens an ask (`AlwaysDenyNoUpstream`).
pub fn hostDenied(rules: []const Rule, host: []const u8) bool {
    for (rules) |*r| {
        if (r.action.denies() and !r.narrow() and !r.isTool() and !r.isService() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
    }
    return false;
}

/// The longest request path the rules read: a longer one is matched as one not known.
pub const request_path_max = 4096;

/// How one host reads a path's separators and empty segments: six questions hosts answer each
/// their own way, so a path is read under every combination of the answers. With every flag
/// cleared (`segments`), an escaped slash or back slash, a back slash and a `;` are bytes of their
/// segment, and doubled slashes collapse before `..`. Real hosts mix them: a WHATWG URL parser
/// (Node, Deno, Bun, Hono) reads a back slash as a slash, keeps `%2F`, and keeps empty segments
/// while resolving `..`; nginx, WSGI and Go read `%2F` as a slash and keep a back slash; Tomcat
/// takes out `;` parameters and keeps `%2F`. The readings differ most before a `..`:
/// `/a%2Fb/../v1` is `/v1` with `%2F` kept and `/a/v1` with it read as a slash, and
/// `/v1/admin//../x` is `/v1/x` with empty segments collapsed first and `/v1/admin/x` with them
/// kept for `..`. A path that starts with two slashes begins with a host's name to every parser of
/// URLs (`new URL(target, base)` in Node, `urlsplit` in Python, `URI.parse` in Ruby), which reads
/// `//x/admin` as `/admin`; a server that takes the target as it is reads `/x/admin`.
pub const Reading = packed struct(u6) {
    /// `\` is a slash.
    backslash_as_slash: bool = false,
    /// `%2F` and `%2f` are slashes.
    pct2f_as_slash: bool = false,
    /// `%5C` and `%5c` are slashes.
    pct5c_as_slash: bool = false,
    /// Each segment's path parameters, from a `;` to the segment's end, are taken out.
    strip_semicolon_params: bool = false,
    /// Empty segments stay in the path while `..` is resolved, as RFC 3986 and WHATWG URL parsers
    /// do, and doubled slashes collapse only afterwards.
    keep_empty_for_dots: bool = false,
    /// Two slashes or more at the start are followed by a host's name, which is no part of the path.
    leading_name: bool = false,

    pub const Flags = u6;
    pub const segments: Reading = .{};

    fn rewritesSeparators(r: Reading) bool {
        return r.backslash_as_slash or r.pct2f_as_slash or r.pct5c_as_slash or r.strip_semicolon_params;
    }

    /// The flags that can change how `path` reads: the others read it as they do cleared.
    pub fn triggeredBy(path: []const u8) Reading {
        var r: Reading = .{};
        var has_double_slash = false;
        var dots: usize = 0;
        for (path, 0..) |ch, i| switch (ch) {
            '/' => if (i > 0 and path[i - 1] == '/') {
                has_double_slash = true;
            },
            '\\' => r.backslash_as_slash = true,
            ';' => r.strip_semicolon_params = true,
            '.' => dots += 1,
            '%' => if (path.len - i >= 3) {
                const code = path[i + 1 .. i + 3];
                if (std.ascii.eqlIgnoreCase(code, "2f")) r.pct2f_as_slash = true;
                if (std.ascii.eqlIgnoreCase(code, "5c")) r.pct5c_as_slash = true;
                if (std.ascii.eqlIgnoreCase(code, "2e")) dots += 1;
            },
            else => {},
        };
        if (dots >= 2 and (has_double_slash or r.rewritesSeparators())) {
            r.keep_empty_for_dots = true;
        }
        if (path.len >= 2 and path[0] == '/') {
            const code: []const u8 = if (path.len >= 4 and path[1] == '%') path[2..4] else "";
            r.leading_name = path[1] == '/' or path[1] == '\\' or path[1] == ';' or std.ascii.eqlIgnoreCase(code, "2f") or std.ascii.eqlIgnoreCase(code, "5c");
        }
        return r;
    }
};

/// The number of combinations of `Reading`'s flags.
pub const readings_max = 1 << @bitSizeOf(Reading);

/// The path the rules match, as a host reading it by `reading` reads it: doubled slashes
/// collapsed, `.` and `..` segments resolved, and the escapes of unreserved bytes (letters,
/// digits, `-._~`) decoded; other escapes are kept, in uppercase, and a back slash kept in its
/// segment is written `%5C`. Null for a path that is not one: an escape that is not two hex
/// digits, a `..` above the root, no leading slash, or longer than `out` or `request_path_max`.
pub fn normalizePath(raw_path: []const u8, out: []u8, reading: Reading) ?[]const u8 {
    if (raw_path.len > request_path_max) return null;
    if (reading.rewritesSeparators()) return @call(.never_inline, normalizeSeparated, .{ raw_path, out, reading });
    return normalizeSegments(if (reading.leading_name) withoutName(raw_path) else raw_path, out, reading.keep_empty_for_dots);
}

/// `path` without the slashes and the host's name it starts with, when it starts with two slashes.
fn withoutName(path: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, path, "//")) return path;
    const name = std.mem.findNonePos(u8, path, 0, "/") orelse return "/";
    return path[std.mem.findScalarPos(u8, path, name, '/') orelse return "/" ..];
}

fn normalizeSeparated(raw_path: []const u8, out: []u8, reading: Reading) ?[]const u8 {
    var sep_buf: [request_path_max]u8 = undefined;
    const path = separated(raw_path, &sep_buf, reading) orelse return null;
    return normalizeSegments(if (reading.leading_name) withoutName(path) else path, out, reading.keep_empty_for_dots);
}

fn normalizeSegments(path: []const u8, out: []u8, keep_empty_for_dots: bool) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var n: usize = 0;
    // Whether the path ends on a slash: after an empty segment, `.` or `..`.
    var trailing = false;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |raw| {
        trailing = false;
        if (raw.len == 0) {
            if (keep_empty_for_dots) {
                if (n == out.len) return null;
                out[n] = '/';
                n += 1;
            }
            trailing = true;
            continue;
        }
        const start = n;
        if (n == out.len) return null;
        out[n] = '/';
        n += 1;
        var j: usize = 0;
        while (j < raw.len) {
            var byte = raw[j];
            var escaped = false;
            if (byte == '%') {
                if (raw.len - j < 3) return null;
                const hi = std.fmt.charToDigit(raw[j + 1], 16) catch |err| switch (err) {
                    error.InvalidCharacter => return null,
                };
                const lo = std.fmt.charToDigit(raw[j + 2], 16) catch |err| switch (err) {
                    error.InvalidCharacter => return null,
                };
                byte = hi * 16 + lo;
                escaped = !unreserved(byte);
                j += 3;
            } else {
                // A back slash a host keeps in its segment is the escaped one.
                escaped = byte == '\\';
                j += 1;
            }
            const need: usize = if (escaped) 3 else 1;
            if (out.len - n < need) return null;
            if (escaped) {
                const hex = "0123456789ABCDEF";
                out[n] = '%';
                out[n + 1] = hex[byte >> 4];
                out[n + 2] = hex[byte & 0xf];
            } else out[n] = byte;
            n += need;
        }
        const seg = out[start + 1 .. n];
        if (std.mem.eql(u8, seg, ".")) {
            n = start;
            trailing = true;
        } else if (std.mem.eql(u8, seg, "..")) {
            if (start == 0) return null;
            n = std.mem.findScalarLast(u8, out[0..start], '/') orelse return null;
            trailing = true;
        }
    }
    if (keep_empty_for_dots) {
        var w: usize = 0;
        for (out[0..n]) |b| {
            if (b == '/' and w > 0 and out[w - 1] == '/') continue;
            out[w] = b;
            w += 1;
        }
        n = w;
    }
    if (n == 0 or (trailing and out[n - 1] != '/')) {
        if (n == out.len) return null;
        out[n] = '/';
        n += 1;
    }
    return out[0..n];
}

/// `path` with every separator `reading` reads written `/`, and, when it takes them out, each
/// segment's path parameters taken out. Null when longer than `out`.
fn separated(path: []const u8, out: []u8, reading: Reading) ?[]const u8 {
    var n: usize = 0;
    var in_param = false;
    var i: usize = 0;
    while (i < path.len) {
        const code: []const u8 = if (path[i] == '%' and path.len - i >= 3) path[i + 1 .. i + 3] else "";
        const escaped_sep = (reading.pct2f_as_slash and std.ascii.eqlIgnoreCase(code, "2f")) or
            (reading.pct5c_as_slash and std.ascii.eqlIgnoreCase(code, "5c"));
        if (path[i] == '/' or (reading.backslash_as_slash and path[i] == '\\') or escaped_sep) {
            in_param = false;
            if (n == out.len) return null;
            out[n] = '/';
            n += 1;
            i += if (escaped_sep) 3 else 1;
            continue;
        }
        if (reading.strip_semicolon_params and path[i] == ';') in_param = true;
        if (!in_param) {
            if (n == out.len) return null;
            out[n] = path[i];
            n += 1;
        }
        i += 1;
    }
    return out[0..n];
}

fn unreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

/// The strictest action among the rules that match `f`, and where it came from. Rules have no
/// order: the result does not depend on the order of `rules` or of `list`. The request's path is
/// matched normalized every way a host may read it (`Reading`): a rule that refuses or holds
/// counts when any reading falls under it, one that allows only when every reading does. A reading that
/// does not normalize is matched as a path not known, so that only the rules that refuse or hold
/// count (fails closed).
pub fn decide(mode: Mode, list: []const []const u8, ask_unlisted: bool, rules: []const Rule, raw: Facts) Verdict {
    return decideFiltered(mode, list, ask_unlisted, rules, raw, false);
}

/// `decide`, with the rules that name a method or a path left out when `skip_narrow` is set.
pub fn decideFiltered(mode: Mode, list: []const []const u8, ask_unlisted: bool, rules: []const Rule, raw: Facts, skip_narrow: bool) Verdict {
    const d: Decider = .{ .mode = mode, .list = list, .ask_unlisted = ask_unlisted, .rules = rules, .skip_narrow = skip_narrow };
    return withKnown(raw, d, Decider.verdict);
}

/// What decides a request on the network, besides what is known of it.
const Decider = struct {
    mode: Mode,
    list: []const []const u8,
    ask_unlisted: bool,
    rules: []const Rule,
    skip_narrow: bool,

    fn verdict(d: Decider, f: *const Known) Verdict {
        // Each of the three settings is an allow, or a deny, of its own.
        const allowed_by: ?By, const asks: bool = switch (d.mode) {
            .closed => return .{ .action = .deny, .by = .closed },
            .open => .{ .open, false },
            .limited => .{ if (listed(d.list, &.{}, f.host)) .list else null, d.ask_unlisted and !listed(d.list, d.rules, f.host) },
        };
        var strictest_rule: ?usize = null;
        for (d.rules, 0..) |*r, i| {
            if (d.skip_narrow and r.narrow()) continue;
            if (counts(r, f) and namedOver(d.rules, i, strictest_rule)) strictest_rule = i;
        }
        // Of two as strict, a rule's hold is named over the ask's, and a setting's allow over a
        // rule's.
        if (strictest_rule) |i| if (!d.rules[i].action.allows()) return .{ .action = d.rules[i].action, .by = .{ .rule = i } };
        if (asks) return .{ .action = .hold, .by = .ask_unlisted };
        if (allowed_by) |by| return .{ .action = .allow, .by = by };
        if (strictest_rule) |i| return .{ .action = .allow, .by = .{ .rule = i } };
        return .{ .action = null, .by = .none };
    }
};

/// Whether rule `i` is the one named rather than `named`: the stricter, and of two as strict the
/// one with the smaller id, so that the record and the refusal name the same rule whatever the
/// order of `rules`.
fn namedOver(rules: []const Rule, i: usize, named: ?usize) bool {
    const other = &rules[named orelse return true];
    return switch (std.math.order(rules[i].action.rank(), other.action.rank())) {
        .gt => true,
        .lt => false,
        .eq => std.mem.lessThan(u8, rules[i].id, other.id),
    };
}

/// A tool a model call turns on that may run past the computer's boundary, as the rules see it.
pub const Tool = struct {
    /// The provider's word for its kind; empty when it could not be read.
    kind: []const u8,
    /// Its kind is empty, could not be read, or is one Ravine does not know: only a deny
    /// matches it.
    unclear: bool,
};

/// The verdict on the tools of a model call.
pub const ToolVerdict = struct {
    /// Never null: a call no rule lets through is denied.
    action: Action,
    /// The rule that gave it, by its index in the list; null when a tool no rule matches, or a
    /// call that turns on more tools than are read, denied it.
    rule: ?usize,
    /// The tool it is the verdict on, by its place among the tools; null for a call that turns
    /// on more tools than are read.
    tool: ?usize,
};

/// How tool rule `r` matches tool `t` on `host`. A tool whose kind could not be read may be any
/// kind: a rule that names one may match it. A tool whose kind Ravine does not know is matched
/// by its kind, but no more surely than one that could not be read: either way only a deny
/// counts it (`countsTool`).
fn toolMatchOf(r: *const Rule, host: []const u8, t: Tool) Match {
    if (!std.ascii.eqlIgnoreCase(r.host, host)) return .no;
    const named: Match = switch (r.tool) {
        .none => return .no,
        .any => .yes,
        .equals => |k| if (t.kind.len == 0) .maybe else if (std.mem.eql(u8, t.kind, k)) .yes else .no,
        .versioned_prefix => |k| if (t.kind.len == 0) .maybe else if (std.mem.startsWith(u8, t.kind, k)) .yes else .no,
    };
    return switch (named) {
        .no => .no,
        .maybe => .maybe,
        .yes => if (t.unclear) .maybe else .yes,
    };
}

/// Whether tool rule `r` takes part in the verdict on tool `t`: one that surely matches, and one
/// that may, when it denies. A tool that is not denied by a rule is denied by none, so a hold
/// that may match would loosen its verdict: its ask would name a kind the provider may not read,
/// and a yes would forward another tool (`slot-unclear-fails-closed`).
fn countsTool(r: *const Rule, host: []const u8, t: Tool) bool {
    return switch (toolMatchOf(r, host, t)) {
        .no => false,
        .yes => true,
        .maybe => switch (r.action) {
            .deny => true,
            .allow, .hold => false,
        },
    };
}

/// Whether verdict `a` wins over `b`: the stricter action; of two alike, the one a rule gave over
/// one no rule gave, then the rule with the smaller id, then the earlier tool.
fn toolWins(rules: []const Rule, a: ToolVerdict, b: ToolVerdict) bool {
    if (a.action.rank() != b.action.rank()) return a.action.rank() > b.action.rank();
    const ra = a.rule orelse return false;
    const rb = b.rule orelse return true;
    switch (std.mem.order(u8, rules[ra].id, rules[rb].id)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    const ta = a.tool orelse return false;
    const tb = b.tool orelse return true;
    return ta < tb;
}

/// The verdict of the tool rules on a limited computer's read model call to `host` that turns on
/// `tools`, the tools in it that may run past the computer's boundary, or more than are read
/// (`overflow`). Each tool gets the strictest action of the tool rules that match it (deny beats
/// hold, hold beats allow), and is denied when none does; the call gets the strictest of its
/// tools. Of several alike, the one named is the rule with the smallest id, so that the record
/// and the refusal name the same rule whatever the order of `rules` (`StrictestWinsOrderFree`).
/// A call that turns on more tools than are read is denied by no rule.
pub fn decideTools(rules: []const Rule, host: []const u8, tools: []const Tool, overflow: bool) ToolVerdict {
    if (overflow) return .{ .action = .deny, .rule = null, .tool = null };
    var best: ?ToolVerdict = null;
    for (tools, 0..) |t, ti| {
        var mine: ToolVerdict = .{ .action = .deny, .rule = null, .tool = ti };
        var matched = false;
        for (rules, 0..) |*r, ri| {
            if (!r.isTool() or !countsTool(r, host, t)) continue;
            const v: ToolVerdict = .{ .action = r.action, .rule = ri, .tool = ti };
            if (!matched or toolWins(rules, v, mine)) mine = v;
            matched = true;
        }
        if (best) |b| {
            if (toolWins(rules, mine, b)) best = mine;
        } else best = mine;
    }
    // A call that turns on no tool past the boundary leaves the tool rules nothing to decide.
    return best orelse .{ .action = .allow, .rule = null, .tool = null };
}

/// What reading a call's body gave for one key a service rule names (`operation-of-a-request`).
pub const FieldRead = union(enum) {
    /// Exactly one string value of the key, of 1 to `field_max` visible ASCII bytes.
    one: []const u8,
    /// Anything else: the key absent or written twice, a value that is not a string or does not
    /// fit, or a body that was not read whole as one JSON object.
    unclear,
};

/// One key of a call's body, as it was read.
pub const FieldFact = struct { key: []const u8, read: FieldRead };

/// What the boundary knows of a call on a service's channel when it decides it.
pub const ServiceFacts = struct {
    method: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// The call asks the service to take another method or path than `method` and `path`.
    overridden: Overridden = .{},
    /// What the body gave for each key the service's rules name. A key not here is unclear.
    fields: []const FieldFact = &.{},

    /// What the body gave for `key`.
    pub fn fieldOf(f: *const ServiceFacts, key: []const u8) FieldRead {
        for (f.fields) |ff| if (std.mem.eql(u8, ff.key, key)) return ff.read;
        return .unclear;
    }
};

/// The verdict of the service rules on a call.
pub const ServiceVerdict = struct {
    /// Never null: a call no rule allows is denied.
    action: Action,
    /// The rule that gave it, by its index in the list; null when no rule matched.
    rule: ?usize,

    pub fn allows(v: ServiceVerdict) bool {
        return v.action.allows();
    }
};

/// How a rule's field matcher compares with what the body gave. A value that compares true
/// exactly matches; one that compares true only once letters are read without their case may
/// match, since a service may read a name either way; an unclear read may match anything.
fn fieldMatchOf(fm: FieldMatch, read: FieldRead) Match {
    const v = switch (read) {
        .one => |v| v,
        .unclear => return .maybe,
    };
    var out: Match = .no;
    for (fm.values) |want| {
        if (fieldCompares(fm.op, v, want, false)) return .yes;
        if (fieldCompares(fm.op, v, want, true)) out = .maybe;
    }
    return out;
}

fn fieldCompares(op: FieldOp, v: []const u8, want: []const u8, fold: bool) bool {
    const part = switch (op) {
        .equals => if (v.len == want.len) v else return false,
        .prefix => if (v.len >= want.len) v[0..want.len] else return false,
        .suffix => if (v.len >= want.len) v[v.len - want.len ..] else return false,
    };
    return if (fold) std.ascii.eqlIgnoreCase(part, want) else std.mem.eql(u8, part, want);
}

/// How service rule `r` matches a call to the service on `port`: its method, path and field,
/// each yes, maybe or no, all three needed.
fn serviceMatchOf(r: *const Rule, port: u16, f: *const Known, facts: *const ServiceFacts) Match {
    if (port == 0 or r.service != port) return .no;
    const narrow = narrowMatchOf(r, f);
    const fm = r.field orelse return narrow;
    return narrow.least(fieldMatchOf(fm, facts.fieldOf(fm.key)));
}

/// Whether service rule `r` takes part in the verdict on a call: one that surely matches, and
/// one that may, when it holds or refuses.
fn countsService(r: *const Rule, port: u16, f: *const Known, facts: *const ServiceFacts) bool {
    return switch (serviceMatchOf(r, port, f, facts)) {
        .no => false,
        .yes => true,
        .maybe => !r.action.allows(),
    };
}

/// The verdict of the rules on a call to the service on `port` (`operation-of-a-request`): the
/// strictest action among the service rules that match it, deny over hold over allow, and a call
/// no rule allows is denied. No network setting, list or ask on unlisted hosts takes part: a
/// service's channel is not the network. A rule that may match counts only when it holds or
/// refuses, so that what is not known of a call (a path read two ways, a field not read) never
/// lets more through. Of several rules of the strictest action, the one named is the one with
/// the smallest id, whatever the order (`StrictestWinsOrderFree`).
pub fn decideService(rules: []const Rule, port: u16, raw: ServiceFacts) ServiceVerdict {
    const d: ServiceDecider = .{ .rules = rules, .port = port, .facts = &raw };
    return withKnown(.{ .host = "", .method = raw.method, .path = raw.path, .overridden = raw.overridden }, d, ServiceDecider.verdict);
}

/// What a call's method and path alone say of it.
pub const ServiceHead = struct {
    /// Its verdict when its body cannot change it; null when it can. That is a deny: by a rule
    /// that names no field and may match, the one with the smallest id named, or by none, when no
    /// allow surely matches the method and path and no hold may. `decideService` gives a deny on
    /// that call whatever its body.
    verdict: ?ServiceVerdict,
    /// Whether its body is read before it is decided: a rule that may match it names a field of
    /// the body, or holds it, and a held call's yes is given for its exact body. Otherwise the
    /// rules decide it by its method and path alone, whatever its body.
    reads_body: bool,
};

/// What the service rules say of a call to the service on `port` before its body is read.
pub fn decideServiceHead(rules: []const Rule, port: u16, method: []const u8, path: []const u8, overridden: Overridden) ServiceHead {
    const d: ServiceDecider = .{ .rules = rules, .port = port, .facts = &.{} };
    return withKnown(.{ .host = "", .method = method, .path = path, .overridden = overridden }, d, ServiceDecider.head);
}

/// What decides a call to a service, besides its method and path.
const ServiceDecider = struct {
    rules: []const Rule,
    port: u16,
    /// What was read of its body.
    facts: *const ServiceFacts,

    fn verdict(d: ServiceDecider, f: *const Known) ServiceVerdict {
        var strictest_rule: ?usize = null;
        for (d.rules, 0..) |*r, i| {
            if (countsService(r, d.port, f, d.facts) and namedOver(d.rules, i, strictest_rule)) strictest_rule = i;
        }
        const i = strictest_rule orelse return .{ .action = .deny, .rule = null };
        return .{ .action = d.rules[i].action, .rule = i };
    }

    fn head(d: ServiceDecider, f: *const Known) ServiceHead {
        var denied_by: ?usize = null;
        var may_go = false;
        var reads_body = false;
        for (d.rules, 0..) |*r, i| {
            if (r.service != d.port) continue;
            const surely = switch (narrowMatchOf(r, f)) {
                .no => continue,
                .maybe => false,
                .yes => true,
            };
            if (r.field != null) reads_body = true;
            switch (r.action) {
                .deny => if (r.field == null and namedOver(d.rules, i, denied_by)) {
                    denied_by = i;
                },
                .hold => {
                    may_go = true;
                    reads_body = true;
                },
                .allow => if (surely) {
                    may_go = true;
                },
            }
        }
        const denied = denied_by != null or !may_go;
        return .{ .verdict = if (denied) .{ .action = .deny, .rule = denied_by } else null, .reads_body = reads_body };
    }
};

// Tests.

const testing = std.testing;

test "deny beats hold beats allow, and a request no rule allows is denied" {
    const rules = [_]Rule{
        .{ .id = "a", .action = .allow, .host = "x.com" },
        .{ .id = "h", .action = .hold, .host = "x.com", .method = "POST" },
        .{ .id = "d", .action = .deny, .host = "x.com", .path_prefix = "/admin" },
    };
    const list = [_][]const u8{};
    try testing.expectEqual(Action.allow, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/" }).action.?);
    try testing.expectEqual(Action.hold, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = "/" }).action.?);
    try testing.expectEqual(Action.deny, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = "/admin/x" }).action.?);
    try testing.expectEqual(@as(?Action, null), decide(.limited, &list, false, &rules, .{ .host = "y.com", .method = "GET", .path = "/" }).action);
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "y.com" }).denies());
}

test "on a connection Ravine does not read, a narrow refusal may match and a narrow allow does not" {
    const rules = [_]Rule{
        .{ .id = "a", .action = .allow, .host = "x.com", .method = "GET" },
        .{ .id = "d", .action = .deny, .host = "y.com", .path_prefix = "/admin" },
    };
    const list = [_][]const u8{"y.com"};
    // Not known to be a GET: not allowed by the narrow rule, and x.com is not listed.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com" }).denies());
    // Read, and a GET: allowed.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/" }).allows());
    // Not known not to be /admin: denied.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "y.com" }).denies());
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "y.com", .method = "GET", .path = "/ok" }).allows());
}

test "a method written in another case is refused or held as the method, and allowed as itself alone" {
    const list = [_][]const u8{"x.com"};
    const sent: Facts = .{ .host = "x.com", .method = "delete", .path = "/users/42" };
    for ([_]Action{ .deny, .hold }) |a| {
        const rules = [_]Rule{.{ .id = "m", .action = a, .host = "x.com", .method = "DELETE" }};
        try testing.expectEqual(a, decide(.limited, &list, false, &rules, sent).action.?);
        try testing.expectEqual(a, decide(.open, &.{}, false, &rules, sent).action.?);
        const svc = [_]Rule{
            .{ .id = "all", .action = .allow, .host = "", .service = 11434 },
            .{ .id = "m", .action = a, .host = "", .service = 11434, .method = "DELETE", .path_prefix = "/users" },
        };
        try testing.expectEqual(a, decideService(&svc, 11434, .{ .method = "Delete", .path = "/users/42" }).action);
        try testing.expectEqual(Action.allow, decideService(&svc, 11434, .{ .method = "GET", .path = "/users/42" }).action);
    }
    const allow = [_]Rule{.{ .id = "m", .action = .allow, .host = "x.com", .method = "DELETE" }};
    try testing.expect(decide(.limited, &.{}, false, &allow, sent).denies());
}

test "a refusal or a hold on a path that ends with a slash covers it without the slash, which many hosts serve the same, and an allow does not" {
    const list = [_][]const u8{"x.com"};
    for ([_]Action{ .deny, .hold }) |a| {
        const rules = [_]Rule{.{ .id = "p", .action = a, .host = "x.com", .path_prefix = "/admin/" }};
        for ([_][]const u8{ "/admin", "/admin/", "/ADMIN", "/%61dmin", "/admin/users" }) |path| {
            try testing.expectEqual(a, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = path }).action.?);
        }
        for ([_][]const u8{ "/adminX", "/admi", "/" }) |path| {
            try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = path }).allows());
        }
    }
    const allow = [_]Rule{.{ .id = "p", .action = .allow, .host = "x.com", .path_prefix = "/public/" }};
    try testing.expect(decide(.limited, &.{}, false, &allow, .{ .host = "x.com", .method = "GET", .path = "/public" }).denies());
    try testing.expect(decide(.limited, &.{}, false, &allow, .{ .host = "x.com", .method = "GET", .path = "/public/a" }).allows());
}

test "a request that asks the server to take another method or path is matched as one whose method or path is not known" {
    const list = [_][]const u8{"x.com"};
    const get: Facts = .{ .host = "x.com", .method = "GET", .path = "/users/42" };
    const by_method: Facts = .{ .host = "x.com", .method = "GET", .path = "/users/42", .overridden = .{ .method = true } };
    const by_path: Facts = .{ .host = "x.com", .method = "GET", .path = "/public/x", .overridden = .{ .path = true } };
    // An allow that names a method, or a path, does not let it through.
    {
        const rules = [_]Rule{.{ .id = "a", .action = .allow, .host = "x.com", .method = "GET" }};
        try testing.expect(decide(.limited, &.{}, false, &rules, get).allows());
        try testing.expect(decide(.limited, &.{}, false, &rules, by_method).denies());
        try testing.expect(decide(.limited, &.{}, false, &rules, by_path).allows());
    }
    {
        const rules = [_]Rule{.{ .id = "a", .action = .allow, .host = "x.com", .path_prefix = "/public" }};
        try testing.expect(decide(.limited, &.{}, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/public/x" }).allows());
        try testing.expect(decide(.limited, &.{}, false, &rules, by_path).denies());
        try testing.expect(decide(.limited, &.{}, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/public/x", .overridden = .{ .method = true } }).allows());
    }
    // A deny or a hold that names a method, or a path, matches it.
    for ([_]Action{ .deny, .hold }) |a| {
        const rules = [_]Rule{
            .{ .id = "m", .action = a, .host = "x.com", .method = "DELETE" },
            .{ .id = "p", .action = a, .host = "x.com", .path_prefix = "/admin" },
        };
        try testing.expect(decide(.limited, &list, false, &rules, get).allows());
        try testing.expectEqual(a, decide(.limited, &list, false, &rules, by_method).action.?);
        try testing.expectEqual(@as(usize, 0), decide(.limited, &list, false, &rules, by_method).by.rule);
        try testing.expectEqual(a, decide(.limited, &list, false, &rules, by_path).action.?);
        try testing.expectEqual(@as(usize, 1), decide(.limited, &list, false, &rules, by_path).by.rule);
    }
    // A host no rule narrows is decided by its host alone.
    const wide = [_]Rule{.{ .id = "a", .action = .allow, .host = "x.com" }};
    const both: Facts = .{ .host = "x.com", .method = "GET", .path = "/", .overridden = .{ .method = true, .path = true } };
    try testing.expect(decide(.limited, &.{}, false, &wide, both).allows());
    try testing.expect(decide(.open, &.{}, false, &.{}, both).allows());
    // On a service's channel too.
    const svc = [_]Rule{
        .{ .id = "tags", .action = .allow, .host = "", .service = 11434, .method = "GET", .path_prefix = "/api/tags" },
        .{ .id = "delete", .action = .deny, .host = "", .service = 11434, .path_prefix = "/api/delete" },
    };
    try testing.expect(decideService(&svc, 11434, .{ .method = "GET", .path = "/api/tags" }).allows());
    try testing.expectEqual(@as(?usize, null), decideService(&svc, 11434, .{ .method = "GET", .path = "/api/tags", .overridden = .{ .method = true } }).rule);
    try testing.expect(!decideService(&svc, 11434, .{ .method = "GET", .path = "/api/tags", .overridden = .{ .method = true } }).allows());
    try testing.expectEqual(@as(?usize, 1), decideService(&svc, 11434, .{ .method = "GET", .path = "/api/tags", .overridden = .{ .path = true } }).rule);
    try testing.expectEqual(@as(?usize, 1), decideServiceHead(&svc, 11434, "GET", "/api/tags", .{ .path = true }).verdict.?.rule);
    try testing.expectEqual(@as(?ServiceVerdict, null), decideServiceHead(&svc, 11434, "GET", "/api/tags", .{}).verdict);
}

test "ask on unlisted hosts holds every host no allow names, and loses to a deny" {
    const rules = [_]Rule{
        .{ .id = "d", .action = .deny, .host = "noisy.example" },
        .{ .id = "a", .action = .allow, .host = "rule-listed.example" },
    };
    const list = [_][]const u8{"listed.example"};
    try testing.expectEqual(By.ask_unlisted, decide(.limited, &list, true, &rules, .{ .host = "new.example" }).by);
    try testing.expectEqual(Action.hold, decide(.limited, &list, true, &rules, .{ .host = "new.example" }).action.?);
    try testing.expect(decide(.limited, &list, true, &rules, .{ .host = "listed.example" }).allows());
    try testing.expect(decide(.limited, &list, true, &rules, .{ .host = "rule-listed.example" }).allows());
    try testing.expect(decide(.limited, &list, true, &rules, .{ .host = "noisy.example" }).denies());
    try testing.expect(hostDenied(&rules, "noisy.example"));
    // Off: refused at once.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "new.example" }).denies());
    // An open computer allows every host, and its rules still deny and hold.
    try testing.expect(decide(.open, &.{}, false, &rules, .{ .host = "new.example" }).allows());
    try testing.expect(decide(.open, &.{}, false, &rules, .{ .host = "noisy.example" }).denies());
    // A closed one denies all.
    try testing.expectEqual(By.closed, decide(.closed, &list, true, &rules, .{ .host = "listed.example" }).by);
}

/// The specification of `decide`, stated rule by rule as `which-rule-wins` says it: each rule
/// that matches gives its action, and the strictest of them wins.
fn strictest(mode: Mode, list: []const []const u8, ask: bool, rules: []const Rule, f: Facts) ?Action {
    return withKnown(f, Decider{ .mode = mode, .list = list, .ask_unlisted = ask, .rules = rules, .skip_narrow = false }, strictestOf);
}

fn strictestOf(d: Decider, f: *const Known) ?Action {
    var verdicts: [4]bool = @splat(false);
    const asks = switch (d.mode) {
        .closed => return .deny,
        .open => blk: {
            verdicts[1] = true;
            break :blk false;
        },
        .limited => d.ask_unlisted,
    };
    for (d.list) |h| if (std.ascii.eqlIgnoreCase(h, f.host)) {
        verdicts[1] = true;
    };
    for (d.rules) |*r| {
        if (r.isTool()) continue;
        const matches = switch (matchOf(r, f)) {
            .yes => true,
            .maybe => !r.action.allows(),
            .no => false,
        };
        if (matches) verdicts[r.action.rank()] = true;
    }
    if (asks and !listed(d.list, d.rules, f.host)) verdicts[2] = true;
    var k: u8 = 3;
    while (k > 0) : (k -= 1) if (verdicts[k]) return Action.ofRank(k);
    return null;
}

test "StrictestWinsOrderFree: every set of rules over two hosts, in every order, gives the strictest verdict" {
    // The universe: every action on each of two hosts, host-wide and narrowed to a method.
    const hosts = [_][]const u8{ "h1.example", "h2.example" };
    var universe: [12]Rule = undefined;
    var ids: [12][3]u8 = undefined;
    var n: usize = 0;
    for (hosts) |h| for ([_]Action{ .allow, .hold, .deny }) |a| for ([_]?[]const u8{ null, "POST" }) |m| {
        ids[n] = .{ 'r', '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)) };
        universe[n] = .{ .id = &ids[n], .action = a, .host = h, .method = m };
        n += 1;
    };
    const facts = [_]Facts{
        .{ .host = "h1.example" },
        .{ .host = "h2.example" },
        .{ .host = "h1.example", .method = "GET", .path = "/" },
        .{ .host = "h1.example", .method = "POST", .path = "/" },
        .{ .host = "h2.example", .method = "POST", .path = "/" },
        .{ .host = "h3.example", .method = "GET", .path = "/" },
        .{ .host = "h1.example", .method = "GET", .path = "/", .overridden = .{ .method = true } },
        .{ .host = "h2.example", .method = "POST", .path = "/", .overridden = .{ .path = true } },
    };
    const lists = [_][]const []const u8{ &.{}, &.{"h1.example"} };
    var prng = std.Random.DefaultPrng.init(20261208);
    const random = prng.random();
    const mask_count: usize = 1 << universe.len;
    const MaskItem = struct { set: [12]Rule, shuffled: [12]Rule, reversed: [12]Rule, len: u8 };
    const items = try testing.allocator.alloc(MaskItem, mask_count);
    defer testing.allocator.free(items);
    for (items, 0..) |*item, mask| {
        var len: u8 = 0;
        for (universe, 0..) |r, i| if (mask & (@as(usize, 1) << @intCast(i)) != 0) {
            item.set[len] = r;
            len += 1;
        };
        item.len = len;
        item.shuffled = item.set;
        random.shuffle(Rule, item.shuffled[0..len]);
        item.reversed = item.set;
        std.mem.reverse(Rule, item.reversed[0..len]);
    }
    var checked: std.atomic.Value(usize) = .init(0);
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        items: []const MaskItem,
        lists: []const []const []const u8,
        facts: []const Facts,
        next: *std.atomic.Value(usize),
        checked: *std.atomic.Value(usize),
    };
    const Runner = struct {
        fn run(_: usize, _: usize, _: std.mem.Allocator, ctx: Ctx) anyerror!void {
            var local_checked: usize = 0;
            while (true) {
                const start = ctx.next.fetchAdd(64, .monotonic);
                if (start >= ctx.items.len) break;
                const end = @min(start + 64, ctx.items.len);
                for (ctx.items[start..end]) |*item| {
                    const len: usize = item.len;
                    for ([_]Mode{ .open, .limited, .closed }) |mode| for (ctx.lists) |list| for ([_]bool{ false, true }) |ask| for (ctx.facts) |f| {
                        const want = strictest(mode, list, ask, item.set[0..len], f);
                        const got = decide(mode, list, ask, item.set[0..len], f);
                        try testing.expectEqual(want, got.action);
                        // The same verdict, naming the same rule, in any order.
                        for ([_][]const Rule{ item.shuffled[0..len], item.reversed[0..len] }) |other| {
                            const o = decide(mode, list, ask, other, f);
                            try testing.expectEqual(got.action, o.action);
                            switch (got.by) {
                                .rule => |i| try testing.expectEqualStrings(item.set[i].id, other[o.by.rule].id),
                                else => try testing.expectEqual(std.meta.activeTag(got.by), std.meta.activeTag(o.by)),
                            }
                        }
                        local_checked += 1;
                    };
                }
            }
            _ = ctx.checked.fetchAdd(local_checked, .monotonic);
        }
    };
    const parallel = @import("test/parallel_test.zig");
    try parallel.parallelWorkers(16, mask_count, Ctx{
        .items = items,
        .lists = &lists,
        .facts = &facts,
        .next = &next,
        .checked = &checked,
    }, Runner.run);
    try testing.expect(checked.load(.monotonic) > 100_000);
}

test "tool rules never take part in the verdict on a request, the list, or a host denied whole" {
    const hosts = [_][]const u8{ "h1.example", "h2.example" };
    var universe: [12]Rule = undefined;
    var ids: [12][3]u8 = undefined;
    var n: usize = 0;
    for (hosts) |h| for ([_]Action{ .allow, .hold, .deny }) |a| for ([_]?[]const u8{ null, "POST" }) |m| {
        ids[n] = .{ 'r', '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)) };
        universe[n] = .{ .id = &ids[n], .action = a, .host = h, .method = m };
        n += 1;
    };
    // Every action and every kind of tool match, on both hosts, with ids that sort first.
    var tool_rules: [18]Rule = undefined;
    var tool_ids: [18][3]u8 = undefined;
    var k: usize = 0;
    for (hosts) |h| for ([_]Action{ .allow, .hold, .deny }) |a| for ([_]ToolMatch{ .any, .{ .equals = "web_fetch_1" }, .{ .versioned_prefix = "web_" } }) |m| {
        tool_ids[k] = .{ '0', '0' + @as(u8, @intCast(k / 10)), '0' + @as(u8, @intCast(k % 10)) };
        tool_rules[k] = .{ .id = &tool_ids[k], .action = a, .host = h, .tool = m };
        k += 1;
    };
    const facts = [_]Facts{
        .{ .host = "h1.example" },
        .{ .host = "h2.example", .method = "POST", .path = "/" },
        .{ .host = "h3.example", .method = "GET", .path = "/" },
        .{ .host = "h1.example", .method = "GET", .path = "/", .overridden = .{ .method = true } },
        .{ .host = "h2.example", .method = "POST", .path = "/", .overridden = .{ .path = true } },
    };
    const mask_count: usize = 1 << universe.len;
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        universe: []const Rule,
        tool_rules: []const Rule,
        hosts: []const []const u8,
        facts: []const Facts,
        next: *std.atomic.Value(usize),
    };
    const Runner = struct {
        fn run(_: usize, _: usize, _: std.mem.Allocator, ctx: Ctx) anyerror!void {
            while (true) {
                const start = ctx.next.fetchAdd(64, .monotonic);
                if (start >= mask_count) break;
                const end = @min(start + 64, mask_count);
                for (start..end) |mask| {
                    var set: [12 + 18]Rule = undefined;
                    var len: usize = 0;
                    for (ctx.universe, 0..) |r, i| if (mask & (@as(usize, 1) << @intCast(i)) != 0) {
                        set[len] = r;
                        len += 1;
                    };
                    const plain = set[0..len];
                    @memcpy(set[len..][0..ctx.tool_rules.len], ctx.tool_rules);
                    const with_tools = set[0 .. len + ctx.tool_rules.len];
                    for ([_]Mode{ .open, .limited, .closed }) |mode| for ([_]bool{ false, true }) |ask| for (ctx.facts) |f| {
                        const want = decide(mode, &.{"h1.example"}, ask, plain, f);
                        const got = decide(mode, &.{"h1.example"}, ask, with_tools, f);
                        try testing.expectEqual(want.action, got.action);
                        switch (want.by) {
                            .rule => |i| try testing.expectEqualStrings(plain[i].id, with_tools[got.by.rule].id),
                            else => try testing.expectEqual(std.meta.activeTag(want.by), std.meta.activeTag(got.by)),
                        }
                    };
                    for (ctx.hosts) |h| {
                        try testing.expectEqual(listed(&.{}, plain, h), listed(&.{}, with_tools, h));
                        try testing.expectEqual(hostDenied(plain, h), hostDenied(with_tools, h));
                    }
                }
            }
        }
    };
    const parallel = @import("test/parallel_test.zig");
    try parallel.parallelWorkers(16, mask_count, Ctx{
        .universe = &universe,
        .tool_rules = &tool_rules,
        .hosts = &hosts,
        .facts = &facts,
        .next = &next,
    }, Runner.run);
}

test "a model call's tools: each by the strictest tool rule that matches it, denied when none does, and the call by the strictest tool" {
    const rules = [_]Rule{
        .{ .id = "allow-search", .action = .allow, .host = "api.anthropic.com", .tool = .{ .versioned_prefix = "web_search_" } },
        .{ .id = "hold-fetch", .action = .hold, .host = "api.anthropic.com", .tool = .{ .versioned_prefix = "web_fetch_" } },
        .{ .id = "allow-everything", .action = .allow, .host = "api.anthropic.com" },
        .{ .id = "deny-mcp", .action = .deny, .host = "api.anthropic.com", .tool = .{ .equals = "mcp_servers" } },
        .{ .id = "allow-all-elsewhere", .action = .allow, .host = "other.example", .tool = .any },
    };
    const host = "api.anthropic.com";
    const search: Tool = .{ .kind = "web_search_20250305", .unclear = false };
    const fetch: Tool = .{ .kind = "web_fetch_20250910", .unclear = false };
    const code: Tool = .{ .kind = "code_execution_20250825", .unclear = false };
    // Allowed by the rule that names it.
    const v1 = decideTools(&rules, host, &.{search}, false);
    try testing.expectEqual(Action.allow, v1.action);
    try testing.expectEqualStrings("allow-search", rules[v1.rule.?].id);
    // One tool held, one allowed: the call is held, by the rule that holds the second tool.
    const v2 = decideTools(&rules, host, &.{ search, fetch }, false);
    try testing.expectEqual(Action.hold, v2.action);
    try testing.expectEqualStrings("hold-fetch", rules[v2.rule.?].id);
    try testing.expectEqual(@as(?usize, 1), v2.tool);
    // A tool no rule names is denied, by no rule: an allow that names no tool lets none through.
    const v3 = decideTools(&rules, host, &.{ search, code }, false);
    try testing.expectEqual(Action.deny, v3.action);
    try testing.expectEqual(@as(?usize, null), v3.rule);
    try testing.expectEqual(@as(?usize, 1), v3.tool);
    // A deny by a rule is named over a deny by none.
    const v4 = decideTools(&rules, host, &.{ code, .{ .kind = "mcp_servers", .unclear = false } }, false);
    try testing.expectEqualStrings("deny-mcp", rules[v4.rule.?].id);
    // A tool whose kind could not be read: a deny that may match it does, and no allow or hold:
    // with no deny, it is denied by no rule, never held.
    const unread: Tool = .{ .kind = "", .unclear = true };
    const v5 = decideTools(&rules, host, &.{unread}, false);
    try testing.expectEqual(Action.deny, v5.action);
    try testing.expectEqualStrings("deny-mcp", rules[v5.rule.?].id);
    const held_kind = decideTools(rules[0..3], host, &.{unread}, false);
    try testing.expectEqual(Action.deny, held_kind.action);
    try testing.expect(held_kind.rule == null);
    try testing.expect(decideTools(rules[0..1], host, &.{unread}, false).rule == null);
    // Nor a kind read two ways, kept as the one a hold names.
    try testing.expectEqual(Action.deny, decideTools(rules[0..3], host, &.{.{ .kind = "web_fetch_20250910", .unclear = true }}, false).action);
    // A kind Ravine does not know is never allowed, not even by a rule that allows every tool.
    const unknown: Tool = .{ .kind = "web_search_2099", .unclear = true };
    try testing.expectEqual(Action.deny, decideTools(rules[0..1], host, &.{unknown}, false).action);
    try testing.expectEqual(Action.deny, decideTools(rules[4..5], "other.example", &.{unknown}, false).action);
    try testing.expectEqual(Action.allow, decideTools(rules[4..5], "other.example", &.{fetch}, false).action);
    // More tools than are read: denied by no rule.
    const v6 = decideTools(&rules, host, &.{search}, true);
    try testing.expectEqual(Action.deny, v6.action);
    try testing.expect(v6.rule == null and v6.tool == null);
    // Another host's tool rules do not count.
    try testing.expectEqual(Action.deny, decideTools(&rules, "other.example", &.{unread}, false).action);
}

/// The specification of `decideTools`, stated tool by tool: a rule counts for a tool when it
/// surely matches it, or may and denies; a tool's verdict is the strictest that counts,
/// or a deny; the call's the strictest of its tools'; the rule named, the smallest id of the
/// rules of that action that count for a tool of that verdict.
fn strictestTools(rules: []const Rule, host: []const u8, tools: []const Tool, overflow: bool) struct { action: Action, rule: ?[]const u8 } {
    if (overflow) return .{ .action = .deny, .rule = null };
    if (tools.len == 0) return .{ .action = .allow, .rule = null };
    var ranks: [32]u8 = undefined;
    var call: u8 = 0;
    for (tools, 0..) |t, ti| {
        var rank: u8 = 0;
        for (rules) |*r| if (specCounts(r, host, t)) {
            rank = @max(rank, r.action.rank());
        };
        ranks[ti] = if (rank == 0) Action.deny.rank() else rank;
        call = @max(call, ranks[ti]);
    }
    var named: ?[]const u8 = null;
    for (tools, 0..) |t, ti| {
        if (ranks[ti] != call) continue;
        for (rules) |*r| {
            if (r.action.rank() != call or !specCounts(r, host, t)) continue;
            const smaller = if (named) |n| switch (std.mem.order(u8, r.id, n)) {
                .lt => true,
                .eq, .gt => false,
            } else true;
            if (smaller) named = r.id;
        }
    }
    return .{ .action = Action.ofRank(call) orelse .deny, .rule = named };
}

fn specCounts(r: *const Rule, host: []const u8, t: Tool) bool {
    if (!std.mem.eql(u8, r.host, host)) return false;
    const kind_read = t.kind.len > 0;
    const names = switch (r.tool) {
        .none => return false,
        .any => true,
        .equals => |k| kind_read and std.mem.eql(u8, t.kind, k),
        .versioned_prefix => |k| kind_read and std.mem.startsWith(u8, t.kind, k),
    };
    const may = names or !kind_read;
    const sure = names and !t.unclear;
    const denies = switch (r.action) {
        .deny => true,
        .allow, .hold => false,
    };
    return sure or (may and denies);
}

test "StrictestWinsOrderFree: every set of tool rules, in every order, gives each call the strictest verdict and names the same rule" {
    var universe: [11]Rule = undefined;
    var ids: [11][3]u8 = undefined;
    var n: usize = 0;
    for ([_]Action{ .allow, .hold, .deny }) |a| for ([_]ToolMatch{ .any, .{ .equals = "web_search_1" }, .{ .versioned_prefix = "web_f" } }) |m| {
        ids[n] = .{ 't', '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)) };
        universe[n] = .{ .id = &ids[n], .action = a, .host = "h1.example", .tool = m };
        n += 1;
    };
    ids[n] = "t09".*;
    universe[n] = .{ .id = &ids[n], .action = .deny, .host = "h2.example", .tool = .any };
    n += 1;
    // A rule that names no tool, which counts for none.
    ids[n] = "a00".*;
    universe[n] = .{ .id = &ids[n], .action = .allow, .host = "h1.example" };
    n += 1;
    const search: Tool = .{ .kind = "web_search_1", .unclear = false };
    const fetch: Tool = .{ .kind = "web_fetch_9", .unclear = false };
    const calls = [_][]const Tool{
        &.{},
        &.{search},
        &.{fetch},
        &.{ search, fetch },
        &.{.{ .kind = "", .unclear = true }},
        &.{ search, .{ .kind = "", .unclear = true } },
        &.{.{ .kind = "web_search_1", .unclear = true }},
        &.{.{ .kind = "mcp_servers", .unclear = false }},
    };
    var prng = std.Random.DefaultPrng.init(20261209);
    const random = prng.random();
    var checked: usize = 0;
    var mask: u32 = 0;
    while (mask < (1 << universe.len)) : (mask += 1) {
        var set: [11]Rule = undefined;
        var len: usize = 0;
        for (universe, 0..) |r, i| if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
            set[len] = r;
            len += 1;
        };
        var shuffled = set;
        random.shuffle(Rule, shuffled[0..len]);
        var reversed = set;
        std.mem.reverse(Rule, reversed[0..len]);
        for ([_][]const u8{ "h1.example", "h2.example" }) |host| for ([_]bool{ false, true }) |overflow| for (calls) |tools| {
            const want = strictestTools(set[0..len], host, tools, overflow);
            for ([_][]const Rule{ set[0..len], shuffled[0..len], reversed[0..len] }) |order| {
                const got = decideTools(order, host, tools, overflow);
                try testing.expectEqual(want.action, got.action);
                if (want.rule) |id| try testing.expectEqualStrings(id, order[got.rule.?].id) else try testing.expect(got.rule == null);
            }
            checked += 1;
        };
    }
    try testing.expect(checked > 60_000);
}

test "a rule is valid only with an id, a lowercase host, an uppercase method and a path that starts with a slash" {
    // A tool rule names the tools it matches, and no method or path.
    try testing.expect((Rule{ .id = "t", .action = .hold, .host = "x.com", .tool = .{ .versioned_prefix = "web_fetch_" } }).valid());
    try testing.expect((Rule{ .id = "t", .action = .deny, .host = "x.com", .tool = .any }).valid());
    try testing.expect(!(Rule{ .id = "t", .action = .hold, .host = "x.com", .method = "POST", .tool = .any }).valid());
    try testing.expect(!(Rule{ .id = "t", .action = .hold, .host = "x.com", .path_prefix = "/v1/", .tool = .{ .equals = "x" } }).valid());
    try testing.expect(!(Rule{ .id = "t", .action = .hold, .host = "x.com", .tool = .{ .equals = "" } }).valid());
    try testing.expect(!(Rule{ .id = "t", .action = .hold, .host = "x.com", .tool = .{ .equals = "a b" } }).valid());
    const long: [tool_kind_max + 1]u8 = @splat('a');
    try testing.expect(!(Rule{ .id = "t", .action = .hold, .host = "x.com", .tool = .{ .equals = &long } }).valid());
    try testing.expect((Rule{ .id = "r1", .action = .deny, .host = "x.com", .method = "POST", .path_prefix = "/a" }).valid());
    try testing.expect(!(Rule{ .id = "", .action = .deny, .host = "x.com" }).valid());
    try testing.expect((Rule{ .id = "r1", .action = .hold, .host = "my_app.example.com" }).valid());
    try testing.expect(!(Rule{ .id = "r1", .action = .hold, .host = "my app.example.com" }).valid());
    try testing.expect(!(Rule{ .id = "r1", .action = .deny, .host = "X.com" }).valid());
    try testing.expect(!(Rule{ .id = "r1", .action = .deny, .host = "x.com", .method = "post" }).valid());
    try testing.expect(!(Rule{ .id = "r1", .action = .deny, .host = "x.com", .path_prefix = "a" }).valid());
    try testing.expect(!(Rule{ .id = "r1", .action = .deny, .host = "x.com", .reason = "a\"b" }).valid());
}

test "a path is matched as the host reads it: doubled slashes, dot segments and escaped letters reach the same rule" {
    const rules = [_]Rule{
        .{ .id = "no-charges", .action = .deny, .host = "x.com", .path_prefix = "/v1/charges" },
        .{ .id = "hold-admin", .action = .hold, .host = "x.com", .path_prefix = "/admin" },
    };
    const list = [_][]const u8{"x.com"};
    for ([_][]const u8{ "/v1/charges", "//v1/charges", "/v1//charges", "/v1/./charges", "/v1/x/../charges", "/v1/%63harges", "/v1/%63%68arges/1", "/%761/charges" }) |p| {
        const v = decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = p });
        try testing.expectEqual(Action.deny, v.action.?);
    }
    // A path that is not one fails closed: the rules that refuse or hold count, and no other.
    for ([_][]const u8{ "/../v1/charges", "/v1/%zzcharges", "/v1/%6", "/v1/charges%" }) |p| {
        const v = decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = p });
        try testing.expectEqual(Action.deny, v.action.?);
    }
    // Other paths are as they were.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = "/v1/refunds" }).allows());
    try testing.expectEqual(Action.hold, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/x/../admin/users" }).action.?);
    // A path parameter kept escaped is part of its segment.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = "/v1/charges%3Bx" }).action.? == .deny);
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "POST", .path = "/v1%3B/charges" }).allows());
}

test "a path with escaped or back slashes, path parameters, or a rule prefix with doubled slashes is matched as a host may read it" {
    const rules = [_]Rule{
        .{ .id = "d", .action = .deny, .host = "x.com", .path_prefix = "/admin/secret" },
        .{ .id = "e", .action = .deny, .host = "x.com", .path_prefix = "/a//b" },
    };
    const list = [_][]const u8{"x.com"};
    for ([_][]const u8{ "/admin%2Fsecret", "/admin%2fsecret", "/admin\\secret", "/admin%5Csecret", "/admin;v=1/secret", "/x/..;/admin/secret", "/admin/secret;jsessionid=1", "/a/b/c", "/a//b" }) |p| {
        const v = decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = p });
        try testing.expectEqual(Action.deny, v.action.?);
    }
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = "/admin/public" }).allows());
}

test "an allow's prefix ends on a segment's end and is matched exactly, and a hold's or a deny's matches in any case, its escapes decoded, on the network and on a service's channel" {
    const service_rules = [_]Rule{
        .{ .id = "tags", .action = .allow, .host = "", .service = 11434, .path_prefix = "/api/tags" },
        .{ .id = "models", .action = .allow, .host = "", .service = 11434, .path_prefix = "/v1/models" },
        .{ .id = "admin", .action = .deny, .host = "", .service = 11434, .path_prefix = "/admin" },
        .{ .id = "load", .action = .deny, .host = "", .service = 11434, .path_prefix = "/v1/models:load" },
        .{ .id = "show", .action = .hold, .host = "", .service = 11434, .path_prefix = "/api/show" },
    };
    const Case = struct { path: []const u8, want: Action, rule: ?[]const u8 };
    for ([_]Case{
        .{ .path = "/api/tags", .want = .allow, .rule = "tags" },
        .{ .path = "/api/tags/x", .want = .allow, .rule = "tags" },
        .{ .path = "/api/tagsX", .want = .deny, .rule = null },
        .{ .path = "/api/tags.json", .want = .deny, .rule = null },
        .{ .path = "/API/tags", .want = .deny, .rule = null },
        .{ .path = "/v1/models", .want = .allow, .rule = "models" },
        .{ .path = "/v1/models/llama3", .want = .allow, .rule = "models" },
        // `:` is not a segment's end: the allow does not name it, and the deny does.
        .{ .path = "/v1/models:load", .want = .deny, .rule = "load" },
        .{ .path = "/v1/models%3Aload", .want = .deny, .rule = "load" },
        .{ .path = "/v1/models%3aload", .want = .deny, .rule = "load" },
        .{ .path = "/V1/Models:Load", .want = .deny, .rule = "load" },
        .{ .path = "/v1/models%3Aunload", .want = .deny, .rule = null },
        .{ .path = "/admin", .want = .deny, .rule = "admin" },
        .{ .path = "/Admin", .want = .deny, .rule = "admin" },
        .{ .path = "/ADMIN/users", .want = .deny, .rule = "admin" },
        .{ .path = "/%41dmin", .want = .deny, .rule = "admin" },
        .{ .path = "/adminX", .want = .deny, .rule = "admin" },
        .{ .path = "/API/Show", .want = .hold, .rule = "show" },
        .{ .path = "/api/sh%6Fw", .want = .hold, .rule = "show" },
    }) |k| {
        const v = decideService(&service_rules, 11434, .{ .method = "POST", .path = k.path });
        testing.expectEqual(k.want, v.action) catch |err| {
            std.debug.print("service path {s}\n", .{k.path});
            return err;
        };
        try expectNamed(k.rule, &service_rules, v.rule);
    }
    // The same matcher on the network: an allow is not widened by case, escapes or a longer
    // segment, and a deny or a hold is not narrowed by them.
    const net_rules = [_]Rule{
        .{ .id = "pub", .action = .allow, .host = "x.com", .path_prefix = "/v1/public" },
        .{ .id = "admin", .action = .deny, .host = "x.com", .path_prefix = "/admin" },
        .{ .id = "load", .action = .hold, .host = "x.com", .path_prefix = "/v1/models:load" },
    };
    for ([_]Case{
        .{ .path = "/v1/public", .want = .allow, .rule = "pub" },
        .{ .path = "/v1/public/a", .want = .allow, .rule = "pub" },
        .{ .path = "/v1/publicX", .want = .deny, .rule = null },
        .{ .path = "/V1/public/a", .want = .deny, .rule = null },
        .{ .path = "/Admin", .want = .deny, .rule = "admin" },
        .{ .path = "/v1/models%3Aload", .want = .hold, .rule = "load" },
    }) |k| {
        const v = decide(.limited, &.{}, false, &net_rules, .{ .host = "x.com", .method = "GET", .path = k.path });
        const got = v.action orelse .deny;
        testing.expectEqual(k.want, got) catch |err| {
            std.debug.print("network path {s}\n", .{k.path});
            return err;
        };
        switch (v.by) {
            .rule => |i| try testing.expectEqualStrings(k.rule.?, net_rules[i].id),
            else => try testing.expect(k.rule == null),
        }
    }
}

test "normalizing a path" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { in: []const u8, out: ?[]const u8 }{
        .{ .in = "/", .out = "/" },
        .{ .in = "//", .out = "/" },
        .{ .in = "/a/", .out = "/a/" },
        .{ .in = "/a/.", .out = "/a/" },
        .{ .in = "/a/..", .out = "/" },
        .{ .in = "/a/b/../c", .out = "/a/c" },
        .{ .in = "/%7euser/%2f", .out = "/~user/" },
        .{ .in = "/a\\b;p=1/c", .out = "/a/b/c" },
        .{ .in = "/..", .out = null },
        .{ .in = "/a/%g1", .out = null },
        .{ .in = "relative", .out = null },
    };
    for (cases) |cs| {
        const got = normalizePath(cs.in, &buf, .{ .backslash_as_slash = true, .pct2f_as_slash = true, .pct5c_as_slash = true, .strip_semicolon_params = true });
        if (cs.out) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }
}

test "a path a host may read several ways is refused or held when any reading is, and allowed only when every one is" {
    const rules = [_]Rule{
        .{ .id = "d", .action = .deny, .host = "x.com", .path_prefix = "/v1/secret" },
        .{ .id = "h", .action = .hold, .host = "y.com", .path_prefix = "/v1/" },
        .{ .id = "a", .action = .allow, .host = "z.com", .path_prefix = "/v1/public" },
    };
    const list = [_][]const u8{};
    // An escaped or back slash before `..`: a host that keeps it inside its segment resolves the
    // `..` against that segment, one that reads it as a slash against the half after it.
    for ([_][]const u8{ "/a%2Fb/../v1/secret", "/a\\b/../v1/secret", "/a%5Cb/../v1/secret", "/a%2fb/../v1/secret", "/v1%2Fsecret", "/v1\\secret" }) |p| {
        try testing.expectEqual(Action.deny, decide(.limited, &list, false, &rules, .{ .host = "x.com", .method = "GET", .path = p }).action.?);
    }
    for ([_][]const u8{ "/a%2Fb/../v1/x", "/v1%2Fx", "/a\\b/../v1/x" }) |p| {
        try testing.expectEqual(Action.hold, decide(.limited, &list, false, &rules, .{ .host = "y.com", .method = "GET", .path = p }).action.?);
    }
    // An allow counts only when every reading falls under it.
    try testing.expect(decide(.limited, &list, false, &rules, .{ .host = "z.com", .method = "GET", .path = "/v1/public/x" }).allows());
    for ([_][]const u8{ "/v1/public%2F..%2F..%2Fadmin", "/v1/public\\..\\..\\admin", "/v1/public%5C..%5Cadmin" }) |p| {
        try testing.expect(!decide(.limited, &list, false, &rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
}

test "a rule's path prefix has one reading: no path parameter, back slash, escaped slash or dot segment" {
    for ([_][]const u8{ "/files;public", "/a%2Fb", "/a%2fb", "/a%5Cb", "/a%5cb", "/a/../b", "/a/./b", "/..", "/.", "/a/..", "/a/%2e%2e/b", "/a/%2E/b" }) |p| {
        try testing.expect(!(Rule{ .id = "r", .action = .allow, .host = "x.com", .path_prefix = p }).valid());
    }
    for ([_][]const u8{ "/", "/v1/", "/a//b", "/a.b/c..d", "/%7euser", "/a/...", "/files%3Bpublic" }) |p| {
        try testing.expect((Rule{ .id = "r", .action = .allow, .host = "x.com", .path_prefix = p }).valid());
    }
}

test "a path whose separators a host may read by mixed rules is refused when any reading is, and allowed only when every reading is" {
    // A WHATWG parser reads a back slash as a slash and keeps `%2F`; nginx, WSGI and Go read
    // `%2F` as a slash and keep a back slash; Tomcat strips `;` parameters and keeps `%2F`.
    const deny_rules = [_]Rule{
        .{ .id = "d1", .action = .deny, .host = "x.com", .path_prefix = "/v1/secret" },
        .{ .id = "d2", .action = .deny, .host = "x.com", .path_prefix = "/v1/admin" },
        .{ .id = "h", .action = .hold, .host = "y.com", .path_prefix = "/v1/admin" },
    };
    const listed_hosts = [_][]const u8{ "x.com", "y.com" };
    for ([_][]const u8{ "/v1/a%2Fb/../s\\../secret", "/v1/x/..;/a%2Fb/../secret", "/v1/x/a\\b/..%2F..%2Fadmin" }) |p| {
        try testing.expectEqual(Action.deny, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "x.com", .method = "GET", .path = p }).action.?);
    }
    try testing.expectEqual(Action.hold, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "y.com", .method = "GET", .path = "/v1/x/a\\b/..%2F..%2Fadmin" }).action.?);
    const allow_rules = [_]Rule{.{ .id = "a", .action = .allow, .host = "z.com", .path_prefix = "/v1/public" }};
    for ([_][]const u8{ "/v1/public/p%2Fq\\..\\..\\private", "/v1/public/p%2Fq/..;/../private" }) |p| {
        try testing.expect(!decide(.limited, &.{}, false, &allow_rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
    // Clean paths, and paths every reading puts under the rule, match as before.
    for ([_][]const u8{ "/v1/public/x", "/v1/public/a;b", "/v1/public/a%2Fb", "/v1/public/a\\b", "/v1/public/a%5Cb/c" }) |p| {
        try testing.expect(decide(.limited, &.{}, false, &allow_rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
    for ([_][]const u8{ "/v1/other", "/v1/secrets-not/../ok" }) |p| {
        try testing.expect(decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "x.com", .method = "GET", .path = p }).allows());
    }
}

test "an empty segment before .. is read both collapsed and kept, as RFC 3986 and WHATWG hosts do" {
    const deny_rules = [_]Rule{
        .{ .id = "d", .action = .deny, .host = "x.com", .path_prefix = "/v1/admin" },
        .{ .id = "h", .action = .hold, .host = "y.com", .path_prefix = "/v1/admin" },
    };
    const listed_hosts = [_][]const u8{ "x.com", "y.com" };
    // A WHATWG URL parser keeps the empty segment before `..`, so `..` pops it and leaves `/v1/admin/x`.
    for ([_][]const u8{
        "/v1/admin//../x",
        "/v1/admin/%2F../x",
        "/v1/admin/;p/../x",
        "/v1/admin/\\../x",
        "/v1/admin//%2e%2e/x",
        "/v1/admin//./../x",
        "/v1/admin///../../x",
        "/v1/admin//..",
    }) |p| {
        try testing.expectEqual(Action.deny, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "x.com", .method = "GET", .path = p }).action.?);
        try testing.expectEqual(Action.hold, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "y.com", .method = "GET", .path = p }).action.?);
    }
    // Conversely, an allow rule never widens via an empty segment before `..`.
    const allow_rules = [_]Rule{.{ .id = "a", .action = .allow, .host = "z.com", .path_prefix = "/v1/public" }};
    for ([_][]const u8{
        "/admin/x//../../v1/public/y",
        "/admin/x/%2F../../v1/public/y",
        "/x//../v1/public/y",
    }) |p| {
        try testing.expect(!decide(.limited, &.{}, false, &allow_rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
    // Equivalence of triggeredBy fast-path with evaluating every Reading combination on mixed inputs.
    for ([_][]const u8{
        "/v1/admin//../x",
        "/admin/x//../../v1/public/y",
        "/v1/a%2Fb//../s\\../admin",
        "/v1/public/a;p//../x",
        "/v1/public/x",
        "//v1/public/a%2Fb;p//../s\\../x",
        "/\\x/v1/admin",
        "/;p/x/admin",
        "/;p/x/v1/admin",
    }) |p| {
        var all_bufs: [readings_max][request_path_max]u8 = undefined;
        var all: [readings_max]?[]const u8 = undefined;
        for (&all, &all_bufs, 0..) |*reading, *buf, flags| reading.* = normalizePath(p, buf, @bitCast(@as(Reading.Flags, @intCast(flags))));
        const same = struct {
            fn check(readings: []const ?[]const u8, f: *const Known) !void {
                const by_all: Known = .{ .host = f.host, .method = f.method, .paths = readings };
                for (&deny_rules) |*r| try testing.expectEqual(counts(r, &by_all), counts(r, f));
                for (&allow_rules) |*r| try testing.expectEqual(counts(r, &by_all), counts(r, f));
            }
        }.check;
        for ([_][]const u8{ "x.com", "z.com" }) |host| try withKnown(.{ .host = host, .method = "GET", .path = p }, @as([]const ?[]const u8, &all), same);
    }
}

test "a path that starts with two slashes is read both whole and without its first segment, which a host may take for a name" {
    // Node's `new URL('//x/admin/users', base)`, Python's `urlsplit` and Ruby's `URI.parse` all read
    // the path `/admin/users`; Node also where the second slash is a back slash, or more follow.
    const deny_rules = [_]Rule{
        .{ .id = "d", .action = .deny, .host = "x.com", .path_prefix = "/admin" },
        .{ .id = "h", .action = .hold, .host = "y.com", .path_prefix = "/admin" },
    };
    const listed_hosts = [_][]const u8{ "x.com", "y.com" };
    for ([_][]const u8{ "//x/admin/users", "///x/admin/users", "/\\x/admin/users", "/\\/x/admin", "//x\\admin", "//x//admin", "//x/a/../admin", "//u:p@x:80/admin", "//admin", "//x/%61dmin", "/%2Fx/admin", "/;p/x/admin" }) |p| {
        try testing.expectEqual(Action.deny, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "x.com", .method = "GET", .path = p }).action.?);
        try testing.expectEqual(Action.hold, decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "y.com", .method = "GET", .path = p }).action.?);
    }
    const allow_rules = [_]Rule{.{ .id = "a", .action = .allow, .host = "z.com", .path_prefix = "/public" }};
    for ([_][]const u8{ "//public/admin/users", "///public/admin", "/\\public/admin", "//x/public/a", "//public" }) |p| {
        try testing.expect(!decide(.limited, &.{}, false, &allow_rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
    // A path every reading puts under the rule, and two slashes further on, are as before.
    for ([_][]const u8{ "//public/public/a", "/public//admin", "/public/a//b" }) |p| {
        try testing.expect(decide(.limited, &.{}, false, &allow_rules, .{ .host = "z.com", .method = "GET", .path = p }).allows());
    }
    for ([_][]const u8{ "/x/admin/users", "/x//admin", "//x/y/admin" }) |p| {
        try testing.expect(decide(.limited, &listed_hosts, false, &deny_rules, .{ .host = "x.com", .method = "GET", .path = p }).allows());
    }
}

test "a call on a service's channel is decided by that service's rules alone: deny beats hold beats allow, and a call no rule allows is denied" {
    const field: FieldMatch = .{ .key = "model", .op = .prefix, .values = &.{"llama3:"} };
    const rules = [_]Rule{
        .{ .id = "tags", .action = .allow, .host = "", .service = 11434, .method = "GET", .path_prefix = "/api/tags" },
        .{ .id = "chat", .action = .allow, .host = "", .service = 11434, .method = "POST", .path_prefix = "/api/chat", .field = field },
        .{ .id = "pull", .action = .deny, .host = "", .service = 11434, .path_prefix = "/api/pull" },
        .{ .id = "show", .action = .hold, .host = "", .service = 11434, .path_prefix = "/api/show" },
        .{ .id = "other", .action = .allow, .host = "", .service = 8080 },
        // A rule on the network, even one that allows everything on a host, decides no call.
        .{ .id = "net", .action = .allow, .host = "127.0.0.1" },
    };
    const llama: []const FieldFact = &.{.{ .key = "model", .read = .{ .one = "llama3:8b" } }};
    try testing.expectEqual(Action.allow, decideService(&rules, 11434, .{ .method = "GET", .path = "/api/tags" }).action);
    try testing.expectEqualStrings("chat", rules[decideService(&rules, 11434, .{ .method = "POST", .path = "/api/chat", .fields = llama }).rule.?].id);
    try testing.expectEqual(Action.deny, decideService(&rules, 11434, .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "qwen:7b" } }} }).action);
    try testing.expectEqual(Action.deny, decideService(&rules, 11434, .{ .method = "POST", .path = "/api/chat" }).action);
    try testing.expectEqualStrings("pull", rules[decideService(&rules, 11434, .{ .method = "POST", .path = "/api/pull" }).rule.?].id);
    try testing.expectEqual(Action.hold, decideService(&rules, 11434, .{ .method = "POST", .path = "/api/show" }).action);
    // No rule names it: denied by none.
    const none = decideService(&rules, 11434, .{ .method = "GET", .path = "/api/ps" });
    try testing.expectEqual(Action.deny, none.action);
    try testing.expect(none.rule == null);
    // Another port's rules: All calls there, nothing here.
    try testing.expectEqual(Action.allow, decideService(&rules, 8080, .{ .method = "DELETE", .path = "/x" }).action);
    try testing.expectEqual(Action.deny, decideService(&rules, 9090, .{ .method = "GET", .path = "/" }).action);
    // A path read two ways by a host: the deny on any reading counts.
    try testing.expectEqual(Action.deny, decideService(&rules, 11434, .{ .method = "GET", .path = "/api/tags/..%2F..%2Fapi/pull" }).action);
}

test "a field matcher: an allow matches only one value that compares true, a hold or deny matches unless the one value compares false" {
    const allow_rule: Rule = .{ .id = "a", .action = .allow, .host = "", .service = 11434, .field = .{ .key = "model", .op = .equals, .values = &.{ "llama3", "qwen2.5" } } };
    const deny_rule: Rule = .{ .id = "d", .action = .deny, .host = "", .service = 11434, .field = .{ .key = "model", .op = .suffix, .values = &.{ "-cloud", ":cloud" } } };
    const both = [_]Rule{ allow_rule, deny_rule };
    const Case = struct { read: FieldRead, want: Action };
    for ([_]Case{
        .{ .read = .{ .one = "llama3" }, .want = .allow },
        .{ .read = .{ .one = "qwen2.5" }, .want = .allow },
        // Compares true only without case: not allowed.
        .{ .read = .{ .one = "LLAMA3" }, .want = .deny },
        .{ .read = .{ .one = "mistral" }, .want = .deny },
        .{ .read = .unclear, .want = .deny },
    }) |k| {
        const facts: ServiceFacts = .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = k.read }} };
        try testing.expectEqual(k.want, decideService(&.{allow_rule}, 11434, facts).action);
    }
    // The deny: matched by `-cloud`, by a case it may be read as, and by what is unclear; not by
    // a value it surely does not name, which the allow then lets through.
    for ([_]Case{
        .{ .read = .{ .one = "llama3" }, .want = .allow },
        .{ .read = .{ .one = "gpt-oss:120b-cloud" }, .want = .deny },
        .{ .read = .{ .one = "llama3:cloud" }, .want = .deny },
        .{ .read = .{ .one = "gpt-oss:120b-CLOUD" }, .want = .deny },
        .{ .read = .unclear, .want = .deny },
    }) |k| {
        const facts: ServiceFacts = .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = k.read }} };
        const v = decideService(&both, 11434, facts);
        try testing.expectEqual(k.want, v.action);
        if (k.want == .deny) try testing.expectEqualStrings("d", both[v.rule.?].id);
    }
    // A key no fact names is unclear: the hold that names it counts, and holds.
    const hold_rule: Rule = .{ .id = "h", .action = .hold, .host = "", .service = 11434, .field = .{ .key = "stream", .op = .equals, .values = &.{"x"} } };
    try testing.expectEqual(Action.hold, decideService(&.{ allow_rule, hold_rule }, 11434, .{ .fields = &.{.{ .key = "model", .read = .{ .one = "llama3" } }} }).action);
}

test "service rules never take part in a verdict on the network, the list, a host denied whole or a model call's tools" {
    const service_rules = [_]Rule{
        .{ .id = "0a", .action = .allow, .host = "", .service = 11434 },
        .{ .id = "0d", .action = .deny, .host = "", .service = 11434, .method = "POST" },
        .{ .id = "0h", .action = .hold, .host = "", .service = 11434, .field = .{ .key = "model", .op = .equals, .values = &.{"m"} } },
    };
    const net_rules = [_]Rule{
        .{ .id = "a", .action = .allow, .host = "x.example" },
        .{ .id = "h", .action = .hold, .host = "y.example", .method = "POST" },
    };
    var both: [5]Rule = undefined;
    @memcpy(both[0..2], &net_rules);
    @memcpy(both[2..], &service_rules);
    for ([_]Mode{ .open, .limited, .closed }) |mode| for ([_]bool{ false, true }) |ask| for ([_]Facts{
        .{ .host = "x.example" },
        .{ .host = "y.example", .method = "POST", .path = "/" },
        .{ .host = "", .method = "POST", .path = "/" },
        .{ .host = "127.0.0.1", .method = "GET", .path = "/" },
    }) |f| {
        const want = decide(mode, &.{}, ask, &net_rules, f);
        const got = decide(mode, &.{}, ask, &both, f);
        try testing.expectEqual(want.action, got.action);
        try testing.expectEqual(std.meta.activeTag(want.by), std.meta.activeTag(got.by));
    };
    for ([_][]const u8{ "", "x.example", "127.0.0.1" }) |h| {
        try testing.expectEqual(listed(&.{}, &net_rules, h), listed(&.{}, &both, h));
        try testing.expectEqual(hostDenied(&net_rules, h), hostDenied(&both, h));
        try testing.expectEqual(decideTools(&net_rules, h, &.{.{ .kind = "web_search_1", .unclear = false }}, false), decideTools(&both, h, &.{.{ .kind = "web_search_1", .unclear = false }}, false));
    }
    // And the network's rules decide no call to a service.
    for ([_][]const u8{ "GET", "POST" }) |m| {
        const alone = decideService(&service_rules, 11434, .{ .method = m, .path = "/" });
        const mixed = decideService(&both, 11434, .{ .method = m, .path = "/" });
        try testing.expectEqual(alone.action, mixed.action);
        try testing.expectEqualStrings(service_rules[alone.rule.?].id, both[mixed.rule.?].id);
    }
}

/// The specification of `decideService`, stated rule by rule: each part a rule names is sure,
/// may be or is not of the call; a rule counts when every part surely is, or every part may be
/// and the rule holds or refuses; the strictest action that counts wins, with the smallest id
/// named, and a call no rule counts for is denied. Its paths are those that read one way only.
fn serviceSpec(rules: []const Rule, port: u16, f: ServiceFacts) struct { action: Action, rule: ?[]const u8 } {
    var best: u8 = 0;
    var named: ?[]const u8 = null;
    // An override leaves the method, or the path, not known.
    const method = if (f.overridden.method) null else f.method;
    const path = if (f.overridden.path) null else f.path;
    for (rules) |*r| {
        if (r.service != port) continue;
        var sure = true;
        var may = true;
        if (r.method) |m| if (method) |fm| {
            if (!std.mem.eql(u8, m, fm)) may = false;
        } else {
            sure = false;
        };
        if (r.path_prefix) |p| if (path) |fp| {
            if (!specPrefix(fp, p, r.action.allows())) may = false;
        } else {
            sure = false;
        };
        if (r.field) |fm| switch (f.fieldOf(fm.key)) {
            .unclear => sure = false,
            .one => |v| {
                var exact = false;
                var folded = false;
                for (fm.values) |want| {
                    const fits = switch (fm.op) {
                        .equals => v.len == want.len,
                        .prefix, .suffix => v.len >= want.len,
                    };
                    if (!fits) continue;
                    const part = switch (fm.op) {
                        .equals, .prefix => v[0..want.len],
                        .suffix => v[v.len - want.len ..],
                    };
                    if (std.mem.eql(u8, part, want)) exact = true;
                    if (std.ascii.eqlIgnoreCase(part, want)) folded = true;
                }
                if (!exact) sure = false;
                if (!folded) may = false;
            },
        };
        const counted = may and (sure or !r.action.allows());
        if (!counted) continue;
        const rank = r.action.rank();
        const smaller = if (named) |n| switch (std.mem.order(u8, r.id, n)) {
            .lt => true,
            .eq, .gt => false,
        } else true;
        if (rank > best or (rank == best and smaller)) {
            best = rank;
            named = r.id;
        }
    }
    return .{ .action = Action.ofRank(best) orelse .deny, .rule = named };
}

/// The specification of a prefix, on a path that reads one way: an allow's is the path or a
/// segment under it, byte for byte; a hold's or a deny's, any path whose start reads as it once
/// every escape is decoded and every letter lowered.
fn specPrefix(path: []const u8, prefix: []const u8, allows: bool) bool {
    if (allows) {
        if (std.mem.eql(u8, path, prefix)) return true;
        const dir = if (std.mem.endsWith(u8, prefix, "/")) prefix[0 .. prefix.len - 1] else prefix;
        return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
    }
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    const pa = specDecoded(path, &a);
    const pb = specDecoded(prefix, &b);
    return std.mem.startsWith(u8, pa, pb);
}

fn specDecoded(s: []const u8, out: *[256]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%' and i + 3 <= s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            const hi: u8 = std.fmt.charToDigit(s[i + 1], 16) catch 0;
            const lo: u8 = std.fmt.charToDigit(s[i + 2], 16) catch 0;
            out[n] = std.ascii.toLower(hi * 16 + lo);
            i += 3;
            continue;
        }
        out[n] = std.ascii.toLower(s[i]);
        i += 1;
    }
    return out[0..n];
}

test "StrictestWinsOrderFree: every set of service rules, field matchers among them, in every order, gives the strictest verdict and names the same rule" {
    // The universe: every action on the service, port-wide, narrowed to a method, by an allowed
    // model and by a model it refuses; and one rule of another port.
    var universe: [13]Rule = undefined;
    var ids: [13][3]u8 = undefined;
    var n: usize = 0;
    const local: FieldMatch = .{ .key = "model", .op = .prefix, .values = &.{"llama3:"} };
    const cloud: FieldMatch = .{ .key = "model", .op = .suffix, .values = &.{ "-cloud", ":cloud" } };
    for ([_]Action{ .allow, .hold, .deny }) |a| for ([_]u2{ 0, 1, 2, 3 }) |kind| {
        ids[n] = .{ 's', '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)) };
        universe[n] = .{ .id = &ids[n], .action = a, .host = "", .service = 11434 };
        switch (kind) {
            0 => {},
            1 => universe[n].method = "POST",
            2 => universe[n].field = local,
            3 => universe[n].field = cloud,
        }
        n += 1;
    };
    ids[n] = "s99".*;
    universe[n] = .{ .id = &ids[n], .action = .deny, .host = "", .service = 8080 };
    n += 1;
    const facts = [_]ServiceFacts{
        .{ .method = "GET", .path = "/api/tags" },
        .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "llama3:8b" } }} },
        .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "llama3:cloud" } }} },
        .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "LLAMA3:8B" } }} },
        .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .{ .one = "qwen" } }} },
        .{ .method = "POST", .path = "/api/chat", .fields = &.{.{ .key = "model", .read = .unclear }} },
        .{ .method = "GET", .path = "/api/chat" },
        .{},
    };
    var prng = std.Random.DefaultPrng.init(20261210);
    const random = prng.random();
    const mask_count: usize = 1 << universe.len;
    const MaskItem = struct { set: [13]Rule, shuffled: [13]Rule, reversed: [13]Rule, len: u8 };
    const items = try testing.allocator.alloc(MaskItem, mask_count);
    defer testing.allocator.free(items);
    for (items, 0..) |*item, mask| {
        var len: u8 = 0;
        for (universe, 0..) |r, i| if (mask & (@as(usize, 1) << @intCast(i)) != 0) {
            item.set[len] = r;
            len += 1;
        };
        item.len = len;
        item.shuffled = item.set;
        random.shuffle(Rule, item.shuffled[0..len]);
        item.reversed = item.set;
        std.mem.reverse(Rule, item.reversed[0..len]);
    }
    var checked: std.atomic.Value(usize) = .init(0);
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        items: []const MaskItem,
        facts: []const ServiceFacts,
        next: *std.atomic.Value(usize),
        checked: *std.atomic.Value(usize),
    };
    const Runner = struct {
        fn run(_: usize, _: usize, _: std.mem.Allocator, ctx: Ctx) anyerror!void {
            var local_checked: usize = 0;
            while (true) {
                const start = ctx.next.fetchAdd(64, .monotonic);
                if (start >= ctx.items.len) break;
                const end = @min(start + 64, ctx.items.len);
                for (ctx.items[start..end]) |*item| {
                    const len: usize = item.len;
                    for ([_]u16{ 11434, 8080 }) |port| for (ctx.facts) |f| {
                        const want = serviceSpec(item.set[0..len], port, f);
                        for ([_][]const Rule{ item.set[0..len], item.shuffled[0..len], item.reversed[0..len] }) |order| {
                            const got = decideService(order, port, f);
                            try testing.expectEqual(want.action, got.action);
                            try expectNamed(want.rule, order, got.rule);
                        }
                        local_checked += 1;
                    };
                }
            }
            _ = ctx.checked.fetchAdd(local_checked, .monotonic);
        }
    };
    const parallel = @import("test/parallel_test.zig");
    try parallel.parallelWorkers(16, mask_count, Ctx{
        .items = items,
        .facts = &facts,
        .next = &next,
        .checked = &checked,
    }, Runner.run);
    try testing.expect(checked.load(.monotonic) > 100_000);
}

/// That `got`, an index in `rules`, names the rule whose id is `want`, or none when `want` is null.
fn expectNamed(want: ?[]const u8, rules: []const Rule, got: ?usize) !void {
    const id = want orelse return testing.expect(got == null);
    const i = got orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings(id, rules[i].id);
}

const DecideService = fn ([]const Rule, u16, ServiceFacts) ServiceVerdict;

/// Random sets of service rules and random calls, `steps` of them, each decided by `decideFn`
/// and checked against `serviceSpec` and the laws of a field not read.
fn serviceModel(comptime decideFn: DecideService, steps_max: usize) !void {
    const methods = [_]?[]const u8{ null, "GET", "POST" };
    const prefixes = [_]?[]const u8{ null, "/api/", "/api/chat", "/v1", "/v1/models:load" };
    const paths = [_]?[]const u8{ null, "/api/chat", "/api/tags", "/v1/models", "/", "/api/chatX", "/API/chat", "/v1x", "/v1/models%3Aload", "/v1/models%3aload/x", "/V1/MODELS:LOAD" };
    const keys = [_][]const u8{ "model", "stream" };
    const values = [_][]const u8{ "llama3", "llama3:8b", "LLAMA3:8B", "x-cloud", "x:Cloud", "qwen", "l" };
    const reads = [_][]const u8{ "llama3", "llama3:8b", "LLAMA3:8b", "gpt:120b-cloud", "x:cloud", "qwen2", "l", "z" };
    var prng = std.Random.DefaultPrng.init(0x5e_41ce);
    const random = prng.random();
    var ids: [8][2]u8 = undefined;
    var value_lists: [8][3][]const u8 = undefined;
    var head_denied: usize = 0;
    var body_unread: usize = 0;
    var steps: usize = 0;
    while (steps < steps_max) : (steps += 1) {
        // A random set of rules, some on another port.
        var set: [8]Rule = undefined;
        const len = random.uintLessThan(usize, set.len + 1);
        for (set[0..len], 0..) |*r, i| {
            ids[i] = .{ 'r', '0' + @as(u8, @intCast(i)) };
            r.* = .{
                .id = &ids[i],
                .action = random.enumValue(Action),
                .host = "",
                .service = if (random.uintLessThan(u8, 6) == 0) 8080 else 11434,
                .method = methods[random.uintLessThan(usize, methods.len)],
                .path_prefix = prefixes[random.uintLessThan(usize, prefixes.len)],
            };
            if (random.boolean()) {
                const nv = 1 + random.uintLessThan(usize, 3);
                for (value_lists[i][0..nv]) |*v| v.* = values[random.uintLessThan(usize, values.len)];
                r.field = .{ .key = keys[random.uintLessThan(usize, keys.len)], .op = random.enumValue(FieldOp), .values = value_lists[i][0..nv] };
            }
        }
        // A random call: each key read as one value, unclear, or not read at all.
        var fields: [keys.len]FieldFact = undefined;
        var nf: usize = 0;
        for (keys) |k| switch (random.uintLessThan(u8, 3)) {
            0 => {},
            1 => {
                fields[nf] = .{ .key = k, .read = .unclear };
                nf += 1;
            },
            else => {
                fields[nf] = .{ .key = k, .read = .{ .one = reads[random.uintLessThan(usize, reads.len)] } };
                nf += 1;
            },
        };
        // One call in four asks the service to take another method, path or both.
        const overridden: Overridden = if (random.uintLessThan(u8, 4) == 0) @bitCast(@as(u2, 1) + random.uintLessThan(u2, 3)) else .{};
        const f: ServiceFacts = .{ .method = methods[random.uintLessThan(usize, methods.len)], .path = paths[random.uintLessThan(usize, paths.len)], .fields = fields[0..nf], .overridden = overridden };
        const want = serviceSpec(set[0..len], 11434, f);
        const got = decideFn(set[0..len], 11434, f);
        try testing.expectEqual(want.action, got.action);
        try expectNamed(want.rule, set[0..len], got.rule);
        // Fails closed: the same call with any one field read unclear is allowed only when it
        // was, and refused whenever a rule refused it; and nothing is allowed by a rule whose
        // field was not read as one value.
        for (0..nf) |i| {
            var blurred = fields;
            blurred[i].read = .unclear;
            const b = decideFn(set[0..len], 11434, .{ .method = f.method, .path = f.path, .fields = blurred[0..nf], .overridden = f.overridden });
            if (b.allows()) try testing.expect(got.allows());
            if (got.action.denies() and got.rule != null) try testing.expectEqual(Action.deny, b.action);
        }
        // Fails closed: the same call with an override is allowed only when it was without
        // one, and refused by a rule whenever it was without one.
        if (!f.overridden.any()) for (1..4) |o| {
            const b = decideFn(set[0..len], 11434, .{ .method = f.method, .path = f.path, .fields = f.fields, .overridden = @bitCast(@as(u2, @intCast(o))) });
            if (b.allows()) try testing.expect(got.allows());
            if (got.action.denies() and got.rule != null) try testing.expectEqual(Action.deny, b.action);
        };
        if (got.action.allows()) {
            const i = got.rule orelse return error.TestUnexpectedResult;
            if (set[i].field) |fm| switch (f.fieldOf(fm.key)) {
                .one => {},
                .unclear => return error.TestUnexpectedResult,
            };
        }
        // Decided before its body is read: a deny that every body gets, by a rule that names no
        // field; and a call whose body is not read gets the verdict it gets with no field read.
        const method = f.method orelse continue;
        const path = f.path orelse continue;
        const head = decideServiceHead(set[0..len], 11434, method, path, f.overridden);
        if (head.verdict) |early| {
            head_denied += 1;
            try testing.expectEqual(Action.deny, early.action);
            try testing.expectEqual(Action.deny, got.action);
            if (early.rule) |i| {
                try testing.expectEqual(Action.deny, set[i].action);
                try testing.expect(set[i].field == null);
                try testing.expectEqual(Action.deny, serviceSpec(set[i .. i + 1], 11434, .{ .method = method, .path = path, .overridden = f.overridden }).action);
            }
        }
        if (!head.reads_body) {
            body_unread += 1;
            const bare = decideFn(set[0..len], 11434, .{ .method = method, .path = path, .overridden = f.overridden });
            try testing.expectEqual(bare.action, got.action);
            switch (got.action) {
                .hold => return error.TestUnexpectedResult,
                .allow, .deny => {},
            }
        }
    }
    try testing.expect(head_denied > 0 and body_unread > 0);
}

test "model: random service rules and calls give the reference verdict, and a field read unclear never loosens one" {
    try serviceModel(decideService, 20_000);
}

/// Planted: a field read unclear is taken as the value an allow rule names.
fn unclearAllowed(rules: []const Rule, port: u16, f: ServiceFacts) ServiceVerdict {
    var fields: [4]FieldFact = undefined;
    @memcpy(fields[0..f.fields.len], f.fields);
    for (fields[0..f.fields.len]) |*ff| switch (ff.read) {
        .one => {},
        .unclear => for (rules) |r| if (r.action.allows()) if (r.field) |fm| if (std.mem.eql(u8, fm.key, ff.key)) {
            ff.read = .{ .one = fm.values[0] };
            break;
        },
    };
    return decideService(rules, port, .{ .method = f.method, .path = f.path, .fields = fields[0..f.fields.len], .overridden = f.overridden });
}

test "planted: the service model catches a field read unclear that an allow matches" {
    // Caught by the reference or by the law of a field not read, whichever step sees it first.
    if (serviceModel(unclearAllowed, 20_000)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.TestExpectedEqual, error.TestUnexpectedResult => {},
    }
}
