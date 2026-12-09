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
pub const rules_max = 32;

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

pub const Rule = struct {
    /// Stable, chosen by the engine: what the record and a refusal name.
    id: []const u8,
    action: Action,
    /// Lowercase, without its last dot.
    host: []const u8,
    /// When set, the request's method, exactly (`GET`, `POST`).
    method: ?[]const u8 = null,
    /// When set, a prefix the request's path starts with.
    path_prefix: ?[]const u8 = null,
    /// What a refusal by this rule says it refused, in plain words. Empty: the refusal says the
    /// rule's id and the host.
    reason: []const u8 = "",
    /// The tools of a model call it matches: any but `none` makes it a tool rule, which names
    /// no method or path and takes part only in `decideTools`.
    tool: ToolMatch = .none,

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

    /// Whether every field is within its bounds and of the form the boundary reads.
    pub fn valid(r: *const Rule) bool {
        if (r.id.len == 0 or r.id.len > id_max or !printable(r.id)) return false;
        if (r.host.len == 0 or r.host.len > 253 or !hostLike(r.host)) return false;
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
fn dotSegment(seg: []const u8) bool {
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

/// A tool kind a rule names: 1 to `tool_kind_max` visible ASCII bytes, no quote or back slash.
pub fn validToolKind(kind: []const u8) bool {
    if (kind.len == 0 or kind.len > tool_kind_max) return false;
    for (kind) |ch| if (ch <= 0x20 or ch >= 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

fn printable(text: []const u8) bool {
    for (text) |ch| if (ch < 0x20 or ch == 0x7f or ch == '"' or ch == '\\') return false;
    return true;
}

fn hostLike(text: []const u8) bool {
    for (text) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '.' or ch == '-')) return false;
    }
    return true;
}

/// What the boundary knows of a request when it decides it.
pub const Facts = struct {
    /// Lowercase.
    host: []const u8,
    /// The request's method and path, when Ravine reads the connection; null otherwise.
    method: ?[]const u8 = null,
    path: ?[]const u8 = null,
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
const Match = enum(u2) { no, maybe, yes };

/// The path of a request in every way a host may read it (`Reading`), each null when it is not a
/// path, or not known.
const Paths = struct {
    /// One per reading that can differ for this path: `len` of them.
    each: [readings_max]?[]const u8,
    len: usize,
};

/// What the rules know of a request, its path read every way a host may read it.
const Known = struct { host: []const u8, method: ?[]const u8, paths: ?Paths };

fn matchOf(r: *const Rule, f: *const Known) Match {
    if (!std.ascii.eqlIgnoreCase(r.host, f.host)) return .no;
    var out: Match = .yes;
    if (r.method) |m| {
        if (f.method) |fm| {
            if (!std.mem.eql(u8, m, fm)) return .no;
        } else out = .maybe;
    }
    if (r.path_prefix) |p| {
        // The prefix is read as the path is, so that `/a//b` names what `/a/b` does: a valid one
        // reads the same every way (`oneReading`). One that does not normalize may match any
        // path: it counts only when it refuses or holds.
        var prefix_buf: [path_max + 1]u8 = undefined;
        const want = normalizePath(p, &prefix_buf, .segments) orelse return .maybe;
        const paths = f.paths orelse return .maybe;
        // An allow holds only where every reading falls under it; a refusal or a hold wherever
        // any does.
        const allows = r.action.allows();
        var path_match: Match = if (allows) .yes else .no;
        for (paths.each[0..paths.len]) |path| {
            const m = prefixMatch(want, path);
            path_match = if (allows)
                @fromBackingInt(@intCast(@min(@backingInt(path_match), @backingInt(m))))
            else
                @fromBackingInt(@intCast(@max(@backingInt(path_match), @backingInt(m))));
        }
        switch (path_match) {
            .no => return .no,
            .maybe => out = .maybe,
            .yes => {},
        }
    }
    return out;
}

const PathBufs = [readings_max][request_path_max]u8;

/// What the rules know of `f`: its path normalized every way a host may read it, into `bufs`. A
/// flag of `Reading` whose byte is not in the path reads it as the flag cleared does, so only the
/// combinations of the flags whose bytes it holds are read: one reading for a path with none.
fn knownOf(f: Facts, bufs: *PathBufs) Known {
    const p = f.path orelse return .{ .host = f.host, .method = f.method, .paths = null };
    const present: u5 = @bitCast(Reading.triggeredBy(p));
    var paths: Paths = .{ .each = undefined, .len = 0 };
    var mask: u6 = 0;
    while (mask < readings_max) : (mask += 1) {
        const flags: u5 = @intCast(mask);
        if (flags & ~present != 0) continue;
        paths.each[paths.len] = normalizePath(p, &bufs[paths.len], @bitCast(flags));
        paths.len += 1;
    }
    return .{ .host = f.host, .method = f.method, .paths = paths };
}

fn prefixMatch(want: []const u8, path: ?[]const u8) Match {
    const got = path orelse return .maybe;
    return if (std.mem.startsWith(u8, got, want)) .yes else .no;
}

/// Whether a rule takes part in the verdict on `f`: one that surely matches, and one that may,
/// when it refuses rather than allows.
fn counts(r: *const Rule, f: *const Known) bool {
    // A tool rule matches the tools of a model call, never a request.
    if (r.isTool()) return false;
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
        if (r.action.allows() and !r.narrow() and !r.isTool() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
    }
    return false;
}

/// Whether a deny rule that names only `host` is in force: the host is refused whatever it asks,
/// is never looked up upstream and never opens an ask (`AlwaysDenyNoUpstream`).
pub fn hostDenied(rules: []const Rule, host: []const u8) bool {
    for (rules) |*r| {
        if (r.action.denies() and !r.narrow() and !r.isTool() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
    }
    return false;
}

/// The longest request path the rules read: a longer one is matched as one not known.
pub const request_path_max = 4096;

/// How one host reads a path's separators and empty segments: five questions hosts answer each
/// their own way, so a path is read under every combination of the answers. With every flag
/// cleared (`segments`), an escaped slash or back slash, a back slash and a `;` are bytes of their
/// segment, and doubled slashes collapse before `..`. Real hosts mix them: a WHATWG URL parser
/// (Node, Deno, Bun, Hono) reads a back slash as a slash, keeps `%2F`, and keeps empty segments
/// while resolving `..`; nginx, WSGI and Go read `%2F` as a slash and keep a back slash; Tomcat
/// takes out `;` parameters and keeps `%2F`. The readings differ most before a `..`:
/// `/a%2Fb/../v1` is `/v1` with `%2F` kept and `/a/v1` with it read as a slash, and
/// `/v1/admin//../x` is `/v1/x` with empty segments collapsed first and `/v1/admin/x` with them
/// kept for `..`.
pub const Reading = packed struct(u5) {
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

    pub const segments: Reading = .{};
    pub const separators: Reading = .{
        .backslash_as_slash = true,
        .pct2f_as_slash = true,
        .pct5c_as_slash = true,
        .strip_semicolon_params = true,
    };

    fn rewritesSeparators(r: Reading) bool {
        return r.backslash_as_slash or r.pct2f_as_slash or r.pct5c_as_slash or r.strip_semicolon_params;
    }

    /// The flags that can change how `path` reads: the others read it as they do cleared.
    fn triggeredBy(path: []const u8) Reading {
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
        return r;
    }
};

/// The number of combinations of `Reading`'s flags.
const readings_max = 32;

/// The path the rules match, as a host reading it by `reading` reads it: doubled slashes
/// collapsed, `.` and `..` segments resolved, and the escapes of unreserved bytes (letters,
/// digits, `-._~`) decoded; other escapes are kept, in uppercase, and a back slash kept in its
/// segment is written `%5C`. Null for a path that is not one: an escape that is not two hex
/// digits, a `..` above the root, no leading slash, or longer than `out` or `request_path_max`.
pub fn normalizePath(raw_path: []const u8, out: []u8, reading: Reading) ?[]const u8 {
    var sep_buf: [request_path_max]u8 = undefined;
    if (raw_path.len > request_path_max) return null;
    const path = if (!reading.rewritesSeparators()) raw_path else separated(raw_path, &sep_buf, reading) orelse return null;
    if (path.len == 0 or path[0] != '/') return null;
    var n: usize = 0;
    // Whether the path ends on a slash: after an empty segment, `.` or `..`.
    var trailing = false;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |raw| {
        trailing = false;
        if (raw.len == 0) {
            if (reading.keep_empty_for_dots) {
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
    if (reading.keep_empty_for_dots) {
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
    var bufs: PathBufs = undefined;
    const known = knownOf(raw, &bufs);
    const f = &known;
    var best: Verdict = .{ .action = null, .by = .none };
    const consider = struct {
        fn take(b: *Verdict, a: Action, by: By) void {
            const cur = if (b.action) |x| x.rank() else 0;
            if (a.rank() > cur) b.* = .{ .action = a, .by = by };
        }
    }.take;
    // Each of the three settings is an allow, or a deny, of its own.
    const asks = switch (mode) {
        .closed => return .{ .action = .deny, .by = .closed },
        .open => blk: {
            consider(&best, .allow, .open);
            break :blk false;
        },
        .limited => blk: {
            if (listed(list, &.{}, f.host)) consider(&best, .allow, .list);
            break :blk ask_unlisted;
        },
    };
    for (rules, 0..) |*r, i| {
        if (counts(r, f)) consider(&best, r.action, .{ .rule = i });
    }
    if (asks and !listed(list, rules, f.host)) consider(&best, .hold, .ask_unlisted);
    // Of several rules of the strictest action, the one named is the one with the smallest id,
    // so that the record and the refusal name the same rule whatever the order.
    switch (best.by) {
        .rule => |first| {
            const strict = rules[first].action.rank();
            var pick = first;
            for (rules, 0..) |*r, i| {
                if (r.action.rank() != strict or !counts(r, f)) continue;
                switch (std.mem.order(u8, r.id, rules[pick].id)) {
                    .lt => pick = i,
                    .eq, .gt => {},
                }
            }
            best.by = .{ .rule = pick };
        },
        .list, .open, .ask_unlisted, .closed, .none => {},
    }
    return best;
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
    var bufs: PathBufs = undefined;
    const known = knownOf(f, &bufs);
    var verdicts: [4]bool = @splat(false);
    const asks = switch (mode) {
        .closed => return .deny,
        .open => blk: {
            verdicts[1] = true;
            break :blk false;
        },
        .limited => ask,
    };
    for (list) |h| if (std.ascii.eqlIgnoreCase(h, f.host)) {
        verdicts[1] = true;
    };
    for (rules) |*r| {
        if (r.isTool()) continue;
        const matches = switch (matchOf(r, &known)) {
            .yes => true,
            .maybe => !r.action.allows(),
            .no => false,
        };
        if (matches) verdicts[r.action.rank()] = true;
    }
    if (asks and !listed(list, rules, f.host)) verdicts[2] = true;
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
    };
    const lists = [_][]const []const u8{ &.{}, &.{"h1.example"} };
    var prng = std.Random.DefaultPrng.init(20261208);
    const random = prng.random();
    var checked: usize = 0;
    // Every subset of the universe: 4096 sets.
    var mask: u32 = 0;
    while (mask < (1 << universe.len)) : (mask += 1) {
        var set: [12]Rule = undefined;
        var len: usize = 0;
        for (universe, 0..) |r, i| if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
            set[len] = r;
            len += 1;
        };
        var shuffled = set;
        random.shuffle(Rule, shuffled[0..len]);
        var reversed = set;
        std.mem.reverse(Rule, reversed[0..len]);
        for ([_]Mode{ .open, .limited, .closed }) |mode| for (lists) |list| for ([_]bool{ false, true }) |ask| for (facts) |f| {
            const want = strictest(mode, list, ask, set[0..len], f);
            const got = decide(mode, list, ask, set[0..len], f);
            try testing.expectEqual(want, got.action);
            // The same verdict, naming the same rule, in any order.
            for ([_][]const Rule{ shuffled[0..len], reversed[0..len] }) |other| {
                const o = decide(mode, list, ask, other, f);
                try testing.expectEqual(got.action, o.action);
                switch (got.by) {
                    .rule => |i| try testing.expectEqualStrings(set[i].id, other[o.by.rule].id),
                    else => try testing.expectEqual(std.meta.activeTag(got.by), std.meta.activeTag(o.by)),
                }
            }
            checked += 1;
        };
    }
    try testing.expect(checked > 100_000);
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
    };
    var mask: u32 = 0;
    while (mask < (1 << universe.len)) : (mask += 1) {
        var set: [12 + 18]Rule = undefined;
        var len: usize = 0;
        for (universe, 0..) |r, i| if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
            set[len] = r;
            len += 1;
        };
        const plain = set[0..len];
        @memcpy(set[len..][0..tool_rules.len], &tool_rules);
        const with_tools = set[0 .. len + tool_rules.len];
        for ([_]Mode{ .open, .limited, .closed }) |mode| for ([_]bool{ false, true }) |ask| for (facts) |f| {
            const want = decide(mode, &.{"h1.example"}, ask, plain, f);
            const got = decide(mode, &.{"h1.example"}, ask, with_tools, f);
            try testing.expectEqual(want.action, got.action);
            switch (want.by) {
                .rule => |i| try testing.expectEqualStrings(plain[i].id, with_tools[got.by.rule].id),
                else => try testing.expectEqual(std.meta.activeTag(want.by), std.meta.activeTag(got.by)),
            }
        };
        for (hosts) |h| {
            try testing.expectEqual(listed(&.{}, plain, h), listed(&.{}, with_tools, h));
            try testing.expectEqual(hostDenied(plain, h), hostDenied(with_tools, h));
        }
    }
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
        const got = normalizePath(cs.in, &buf, .separators);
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
    // Equivalence of triggeredBy fast-path with evaluating all 32 Reading combinations on mixed inputs.
    for ([_][]const u8{
        "/v1/admin//../x",
        "/admin/x//../../v1/public/y",
        "/v1/a%2Fb//../s\\../admin",
        "/v1/public/a;p//../x",
        "/v1/public/x",
    }) |p| {
        var all_bufs: [readings_max][request_path_max]u8 = undefined;
        var all_paths: Paths = .{ .each = undefined, .len = 0 };
        const Mask = @typeInfo(Reading).@"struct".backing_integer.?;
        var m: usize = 0;
        while (m < readings_max) : (m += 1) {
            all_paths.each[m] = normalizePath(p, &all_bufs[m], @bitCast(@as(Mask, @intCast(m))));
            all_paths.len += 1;
        }
        var fast_bufs: PathBufs = undefined;
        const fast_known = knownOf(.{ .host = "x.com", .method = "GET", .path = p }, &fast_bufs);
        const all_known: Known = .{ .host = "x.com", .method = "GET", .paths = all_paths };
        for (&deny_rules) |*r| {
            try testing.expectEqual(counts(r, &all_known), counts(r, &fast_known));
        }
        const fast_z = knownOf(.{ .host = "z.com", .method = "GET", .path = p }, &fast_bufs);
        const all_z: Known = .{ .host = "z.com", .method = "GET", .paths = all_paths };
        for (&allow_rules) |*r| {
            try testing.expectEqual(counts(r, &all_z), counts(r, &fast_z));
        }
    }
}
