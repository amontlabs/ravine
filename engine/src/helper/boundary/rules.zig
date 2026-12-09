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
pub const reason_max = 160;
/// The most rules one computer holds.
pub const rules_max = 32;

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

    /// Whether the rule names more than a host: then it matches only a request Ravine reads.
    pub fn narrow(r: *const Rule) bool {
        return r.method != null or r.path_prefix != null;
    }

    /// Whether every field is within its bounds and of the form the boundary reads.
    pub fn valid(r: *const Rule) bool {
        if (r.id.len == 0 or r.id.len > id_max or !printable(r.id)) return false;
        if (r.host.len == 0 or r.host.len > 253 or !hostLike(r.host)) return false;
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
        if (r.action.allows() and !r.narrow() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
    }
    return false;
}

/// Whether a deny rule that names only `host` is in force: the host is refused whatever it asks,
/// is never looked up upstream and never opens an ask (`AlwaysDenyNoUpstream`).
pub fn hostDenied(rules: []const Rule, host: []const u8) bool {
    for (rules) |*r| {
        if (r.action.denies() and !r.narrow() and std.ascii.eqlIgnoreCase(r.host, host)) return true;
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

test "a rule is valid only with an id, a lowercase host, an uppercase method and a path that starts with a slash" {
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
