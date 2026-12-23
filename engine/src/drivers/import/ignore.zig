//! Git's ignore rules, as `git check-ignore` applies them, for the import's walk: the patterns of
//! `.gitignore` files, of `.git/info/exclude` and of the user's global excludes, matched the way
//! Git's `dir.c` and `wildmatch.c` match them.
//!
//! - A line is a pattern unless it is blank or starts with `#`; a trailing `\r`, a zero byte and
//!   what follows it, and trailing spaces not escaped with `\` are dropped.
//! - `!` re-includes what an earlier pattern ignored; a trailing `/` matches only a directory; a
//!   pattern with no other `/` matches the last component of a path at any depth, and one with a
//!   `/` matches the whole path below the folder of its file.
//! - `*` and `?` never match `/`; `**` does when it stands between slashes or at an end; `[...]`
//!   is a set with ranges, `!`/`^` negation and `[:class:]`; `\` makes the next byte literal.
//! - Two stars right after the plain start of a pattern with a slash in it, as in `keys**/x`, are
//!   one star to Git from 2.52 on, and `**` to the ones before (`Git`).
//! - The last pattern that matches decides, across every list in force: the global excludes
//!   first, then `info/exclude`, then each `.gitignore` from the top of the repository down.
//!
//! On a volume that does not tell case apart, patterns match without regard to case, as Git does
//! with `core.ignoreCase`. A file of patterns Git would choke on (a run of stars beyond
//! `stars_max`, or a pattern over `pattern_max` bytes) is refused, never read in part.

const std = @import("std");
const builtin = @import("builtin");
const compose = @import("compose.zig");

const Spelled = compose.Spelled;
const Spelling = compose.Spelling;

/// The longest pattern read, in bytes.
pub const pattern_max = 4096;
/// The most runs of `*` in one pattern: each costs one level of the matcher's recursion.
pub const stars_max = 64;

pub const MatchKind = enum {
    /// No glob metacharacters (`*`, `?`, `[`, `\`) in the pattern body.
    literal,
    /// Basename pattern of the form `*<literal>` (e.g. `*.log`, `*.o`).
    suffix,
    /// General glob pattern requiring full `wildmatch`.
    glob,
};

pub const Pattern = struct {
    /// The glob: no leading `!`, no trailing `/`, a leading `/` kept (it anchors the pattern).
    text: []const u8,
    negate: bool,
    dir_only: bool,
    /// No `/` in it: matched against the last component.
    basename: bool,
    /// Pre-classified fast-path match kind computed once at parse time.
    kind: MatchKind = .glob,
    /// How long the plain start is that a Git before 2.52 takes off before it matches the rest, when
    /// that makes it read the rest otherwise than a later one does; else 0.
    cut: usize = 0,
    /// The folder of the pattern's file, relative to the top of its repository.
    base: Spelled,
};

/// The two ways the Gits in use read a pattern. One before 2.52 compares what stands before the first
/// wildcard by itself, and matches the rest as a pattern of its own: stars that start that rest are
/// `**` to it, so that `keys**/x` matches `keys/a/x` and `keysx`. A later one sees what they follow.
pub const Git = enum { before_2_52, since_2_52 };

pub const ParseError = error{ TooComplex, OutOfMemory };

/// The patterns in force, as a stack of the files they came from: a file is pushed when the walk
/// enters its folder and popped when it leaves.
pub const Set = struct {
    gpa: std.mem.Allocator,
    patterns: std.ArrayList(Pattern) = .empty,
    /// What each pushed file owns: its bytes and its base, freed when it is popped.
    owned: std.ArrayList(Owned) = .empty,
    /// How many of `patterns` have a `cut`.
    cuts: usize = 0,

    const Owned = struct { bytes: []u8, base: Spelled, first: usize };

    pub fn init(gpa: std.mem.Allocator) Set {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Set) void {
        s.popTo(0);
        s.patterns.deinit(s.gpa);
        s.owned.deinit(s.gpa);
    }

    /// Where the stack is now, for `popTo`.
    pub fn mark(s: *const Set) usize {
        return s.owned.items.len;
    }

    /// Pops every file pushed since `m`.
    pub fn popTo(s: *Set, m: usize) void {
        while (s.owned.items.len > m) {
            const o = s.owned.pop().?;
            s.cuts -= cutsIn(s.patterns.items[o.first..]);
            s.patterns.shrinkRetainingCapacity(o.first);
            s.gpa.free(o.bytes);
            o.base.free(s.gpa);
        }
    }

    /// The index of the first pattern of the files pushed from `m` on.
    pub fn firstOf(s: *const Set, m: usize) usize {
        return if (m < s.owned.items.len) s.owned.items[m].first else s.patterns.items.len;
    }

    /// Pushes the patterns of a file whose folder is `base`.
    pub fn push(s: *Set, base: Spelled, bytes: []const u8) ParseError!void {
        const own_bytes = try s.gpa.dupe(u8, bytes);
        errdefer s.gpa.free(own_bytes);
        const own_base = try base.dupe(s.gpa);
        errdefer own_base.free(s.gpa);
        const first = s.patterns.items.len;
        errdefer s.patterns.shrinkRetainingCapacity(first);
        try parse(s.gpa, &s.patterns, own_base, own_bytes);
        try s.owned.append(s.gpa, .{ .bytes = own_bytes, .base = own_base, .first = first });
        s.cuts += cutsIn(s.patterns.items[first..]);
    }

    /// What the patterns from index `from` on say of `rel` (relative to the top of their
    /// repository), read one way: `true` ignored, `false` re-included, null when none matches.
    pub fn decide(s: *const Set, from: usize, rel: Spelled, spelling: Spelling, is_dir: bool, fold: bool, git: Git, stopping: Stop) error{Stopping}!?bool {
        return decideIn(s.patterns.items[from..], rel, spelling, is_dir, fold, git, stopping);
    }
};

/// How many of `patterns` one Git reads otherwise than another.
pub fn cutsIn(patterns: []const Pattern) usize {
    var n: usize = 0;
    for (patterns) |p| n += @intFromBool(p.cut > 0);
    return n;
}

/// Raised by the teardown: what waits on it is not kept.
pub const Stop = ?*const std.atomic.Value(bool);

/// What `patterns` say of `rel`: the last that matches decides. `stopping` is looked at before
/// each pattern: one is decided in milliseconds at most, but a project may bring any number.
pub fn decideIn(patterns: []const Pattern, path: Spelled, spelling: Spelling, is_dir: bool, fold: bool, git: Git, stopping: Stop) error{Stopping}!?bool {
    const rel = path.of(spelling);
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const name = if (slash) |at| rel[at + 1 ..] else rel;
    var i = patterns.len;
    while (i > 0) {
        i -= 1;
        if (stopping) |s| if (s.load(.acquire)) return error.Stopping;
        const p = patterns[i];
        if (matchesWith(p, p.base.of(spelling), rel, name, is_dir, fold, git)) return !p.negate;
    }
    return null;
}

/// Whether `p`, whose file is in the folder `base`, matches `rel`, whose last name is `name`.
fn matchesWith(p: Pattern, base: []const u8, rel: []const u8, name: []const u8, is_dir: bool, fold: bool, git: Git) bool {
    // Patterns say nothing of their own folder, nor of one above it.
    if (rel.len <= base.len) return false;
    if (p.dir_only and !is_dir) return false;
    if (p.basename) {
        return switch (p.kind) {
            .literal => samePrefix(name, p.text, fold),
            .suffix => endsWithFold(name, p.text[1..], fold),
            .glob => wildmatch(p.text, name, false, fold),
        };
    }
    var text = p.text;
    if (text.len > 0 and text[0] == '/') text = text[1..];
    const target = if (base.len > 0) blk: {
        if (rel[base.len] != '/') return false;
        if (!samePrefix(rel[0..base.len], base, fold)) return false;
        break :blk rel[base.len + 1 ..];
    } else rel;
    return switch (p.kind) {
        .literal => samePrefix(target, text, fold),
        .suffix, .glob => {
            const cut = switch (git) {
                .before_2_52 => p.cut,
                .since_2_52 => 0,
            };
            if (target.len < cut or !samePrefix(target[0..cut], text[0..cut], fold)) return false;
            return wildmatch(text[cut..], target[cut..], true, fold);
        },
    };
}

fn samePrefix(a: []const u8, b: []const u8, fold: bool) bool {
    return if (fold) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn endsWithFold(haystack: []const u8, suffix: []const u8, fold: bool) bool {
    if (haystack.len < suffix.len) return false;
    return samePrefix(haystack[haystack.len - suffix.len ..], suffix, fold);
}

fn hasGlobMeta(s: []const u8) bool {
    for (s) |ch| {
        if (isGlobSpecial(ch)) return true;
    }
    return false;
}

fn classifyPattern(text: []const u8, is_basename: bool) MatchKind {
    const effective = if (!is_basename and text.len > 0 and text[0] == '/') text[1..] else text;
    if (!hasGlobMeta(effective)) return .literal;
    if (is_basename and effective.len >= 2 and effective[0] == '*' and !hasGlobMeta(effective[1..])) return .suffix;
    return .glob;
}

/// `Pattern.cut` of a pattern with a slash in it.
fn cutOf(text: []const u8) usize {
    const whole = if (text[0] == '/') text[1..] else text;
    const start = for (whole, 0..) |ch, i| {
        if (isGlobSpecial(ch)) break i;
    } else return 0;
    // At the start of a name they are `**` to every Git.
    if (start == 0 or whole[start - 1] == '/') return 0;
    const after = std.mem.trimStart(u8, whole[start..], "*");
    if (whole.len - start - after.len < 2) return 0;
    const ends = after.len == 0 or std.mem.startsWith(u8, after, "/") or std.mem.startsWith(u8, after, "\\/");
    return if (ends) start else 0;
}

/// Reads the patterns of `bytes` into `out`, each with `base`. The patterns point into `bytes`.
pub fn parse(gpa: std.mem.Allocator, out: *std.ArrayList(Pattern), base: Spelled, bytes: []const u8) ParseError!void {
    var lines: Lines = .init(bytes);
    while (lines.next()) |line| {
        var p = readLine(line) orelse continue;
        if (tooComplex(p.text)) return error.TooComplex;
        p.base = base;
        try out.append(gpa, p);
    }
}

/// Whether every pattern of `bytes` is one `parse` takes.
pub fn readsWhole(bytes: []const u8) bool {
    var lines: Lines = .init(bytes);
    while (lines.next()) |line| {
        const p = readLine(line) orelse continue;
        if (tooComplex(p.text)) return false;
    }
    return true;
}

fn tooComplex(text: []const u8) bool {
    return text.len > pattern_max or starRuns(text) > stars_max;
}

/// The lines of a file of patterns.
const Lines = struct {
    left: std.mem.SplitIterator(u8, .scalar),

    fn init(bytes: []const u8) Lines {
        // A byte-order mark at the start, which Git skips.
        const mark = "\xef\xbb\xbf";
        return .{ .left = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, bytes, mark)) bytes[mark.len..] else bytes, '\n') };
    }

    fn next(l: *Lines) ?[]const u8 {
        return l.left.next();
    }
};

/// The pattern of `raw`, a line without its newline, of a file at the top; null when it holds none.
fn readLine(raw: []const u8) ?Pattern {
    var line = raw;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    if (line.len == 0 or line[0] == '#') return null;
    line = trimTrailingSpaces(std.mem.sliceTo(line, 0));
    var p: Pattern = .{ .text = line, .negate = false, .dir_only = false, .basename = false, .base = .top };
    if (p.text.len > 0 and p.text[0] == '!') {
        p.negate = true;
        p.text = p.text[1..];
    }
    if (p.text.len > 0 and p.text[p.text.len - 1] == '/') {
        p.dir_only = true;
        p.text = p.text[0 .. p.text.len - 1];
    }
    // An empty pattern matches nothing.
    if (p.text.len == 0) return null;
    p.basename = std.mem.indexOfScalar(u8, p.text, '/') == null;
    p.kind = classifyPattern(p.text, p.basename);
    if (!p.basename) p.cut = cutOf(p.text);
    return p;
}

fn starRuns(text: []const u8) usize {
    var runs: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '*' and (i == 0 or text[i - 1] != '*')) runs += 1;
    }
    return runs;
}

/// Drops trailing spaces, but not one escaped with `\`, as Git's `trim_trailing_spaces` does.
fn trimTrailingSpaces(line: []const u8) []const u8 {
    var last_space: ?usize = null;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            ' ' => {
                if (last_space == null) last_space = i;
            },
            '\\' => {
                i += 1;
                if (i >= line.len) return line;
                last_space = null;
            },
            else => last_space = null,
        }
    }
    return if (last_space) |at| line[0..at] else line;
}

/// What one start of the matcher found. The two aborts say that no later start of a star before
/// it can match either, so that a pattern of many stars does not try them all: `abort_all` that
/// the text ran out, `abort_to_starstar` that its component did, which only a `**` goes past.
const Wild = enum { match, no_match, abort_all, abort_to_starstar };

/// Whether `text` matches `pattern`, as Git's `wildmatch` with `WM_PATHNAME` when `pathname` and
/// `WM_CASEFOLD` when `fold`.
pub fn wildmatch(pattern: []const u8, text: []const u8, pathname: bool, fold: bool) bool {
    return switch (dowild(pattern, 0, text, 0, pathname, fold)) {
        .match => true,
        .no_match, .abort_all, .abort_to_starstar => false,
    };
}

fn byteAt(s: []const u8, i: usize) u8 {
    return if (i < s.len) s[i] else 0;
}

fn lower(ch: u8) u8 {
    return std.ascii.toLower(ch);
}

/// How many times the matcher started on a part of a pattern, for the tests that bound it.
threadlocal var starts: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {};

fn dowild(p_all: []const u8, p_start: usize, t_all: []const u8, t_start: usize, pathname: bool, fold: bool) Wild {
    if (builtin.is_test) starts += 1;
    var p = p_start;
    var t = t_start;
    while (p < p_all.len) : ({
        t += 1;
        p += 1;
    }) {
        var p_ch = p_all[p];
        var t_ch = byteAt(t_all, t);
        if (t >= t_all.len and p_ch != '*') return .abort_all;
        if (fold and std.ascii.isUpper(t_ch)) t_ch = lower(t_ch);
        if (fold and std.ascii.isUpper(p_ch)) p_ch = lower(p_ch);
        switch (p_ch) {
            '?' => {
                if (pathname and t_ch == '/') return .no_match;
                continue;
            },
            '*' => {
                var match_slash: bool = undefined;
                p += 1;
                if (byteAt(p_all, p) == '*') {
                    const prev_ok = p < p_start + 2 or p_all[p - 2] == '/';
                    while (byteAt(p_all, p) == '*') p += 1;
                    const next = byteAt(p_all, p);
                    if (prev_ok and (p >= p_all.len or next == '/' or (next == '\\' and byteAt(p_all, p + 1) == '/'))) {
                        if (next == '/') switch (dowild(p_all, p + 1, t_all, t, pathname, fold)) {
                            // Git goes on past an `abort_all` here, to the same answer: with the
                            // text run out from `t`, it runs out from every later slash. A chain
                            // of `**/` would double the work at each of them.
                            .match => return .match,
                            .abort_all => return .abort_all,
                            .no_match, .abort_to_starstar => {},
                        };
                        match_slash = true;
                    } else {
                        match_slash = false;
                    }
                } else {
                    match_slash = !pathname;
                }
                if (p >= p_all.len) {
                    // A trailing `**` matches everything; a trailing `*` only what has no slash.
                    if (!match_slash and std.mem.indexOfScalarPos(u8, t_all, t, '/') != null) return .abort_to_starstar;
                    return .match;
                } else if (!match_slash and p_all[p] == '/') {
                    // One star then a slash matches the rest of this component.
                    const slash = std.mem.indexOfScalarPos(u8, t_all, t, '/') orelse return .abort_all;
                    t = slash;
                    // The loop's step consumes the slash of both.
                    continue;
                }
                while (true) {
                    if (t >= t_all.len) break;
                    var tc = t_all[t];
                    if (!isGlobSpecial(p_all[p])) {
                        var pc = p_all[p];
                        if (fold and std.ascii.isUpper(pc)) pc = lower(pc);
                        while (t < t_all.len) : (t += 1) {
                            tc = t_all[t];
                            if (!match_slash and tc == '/') break;
                            if (fold and std.ascii.isUpper(tc)) tc = lower(tc);
                            if (tc == pc) break;
                        }
                        if (t >= t_all.len or tc != pc) return if (match_slash) .abort_all else .abort_to_starstar;
                    }
                    const matched = dowild(p_all, p, t_all, t, pathname, fold);
                    switch (matched) {
                        .match, .abort_all => return matched,
                        .abort_to_starstar => if (!match_slash) return matched,
                        .no_match => if (!match_slash and tc == '/') return .abort_to_starstar,
                    }
                    t += 1;
                }
                return .abort_all;
            },
            '[' => {
                p += 1;
                p_ch = byteAt(p_all, p);
                if (p_ch == '^') p_ch = '!';
                const negated = p_ch == '!';
                if (negated) {
                    p += 1;
                    p_ch = byteAt(p_all, p);
                }
                var prev_ch: u8 = 0;
                var matched = false;
                while (true) {
                    if (p >= p_all.len) return .abort_all;
                    if (p_ch == '\\') {
                        p += 1;
                        if (p >= p_all.len) return .abort_all;
                        p_ch = p_all[p];
                        if (t_ch == p_ch) matched = true;
                    } else if (p_ch == '-' and prev_ch != 0 and p + 1 < p_all.len and p_all[p + 1] != ']') {
                        p += 1;
                        p_ch = p_all[p];
                        if (p_ch == '\\') {
                            p += 1;
                            if (p >= p_all.len) return .abort_all;
                            p_ch = p_all[p];
                        }
                        if (t_ch <= p_ch and t_ch >= prev_ch) {
                            matched = true;
                        } else if (fold and std.ascii.isLower(t_ch)) {
                            const up = std.ascii.toUpper(t_ch);
                            if (up <= p_ch and up >= prev_ch) matched = true;
                        }
                        p_ch = 0;
                    } else if (p_ch == '[' and byteAt(p_all, p + 1) == ':') {
                        const s = p + 2;
                        var e = s;
                        while (e < p_all.len and p_all[e] != ']') e += 1;
                        if (e >= p_all.len) return .abort_all;
                        if (e == s or p_all[e - 1] != ':') {
                            // No `:]`: a plain `[` in the set.
                            p_ch = '[';
                            if (t_ch == p_ch) matched = true;
                        } else {
                            p = e;
                            const class = p_all[s .. e - 1];
                            switch (classMatch(class, t_ch, fold)) {
                                .yes => matched = true,
                                .no => {},
                                .malformed => return .abort_all,
                            }
                            p_ch = 0;
                        }
                    } else if (t_ch == p_ch) {
                        matched = true;
                    }
                    prev_ch = p_ch;
                    p += 1;
                    p_ch = byteAt(p_all, p);
                    if (p >= p_all.len) return .abort_all;
                    if (p_ch == ']') break;
                }
                if (matched == negated or (pathname and t_ch == '/')) return .no_match;
                continue;
            },
            '\\' => {
                p += 1;
                // The byte after `\` is compared as it is written, never folded, as Git does.
                if (p >= p_all.len or t_ch != p_all[p]) return .no_match;
                continue;
            },
            else => {
                if (t_ch != p_ch) return .no_match;
                continue;
            },
        }
    }
    return if (t < t_all.len) .no_match else .match;
}

fn isGlobSpecial(ch: u8) bool {
    return ch == '*' or ch == '?' or ch == '[' or ch == '\\';
}

const ClassMatch = enum { yes, no, malformed };

fn classMatch(class: []const u8, ch: u8, fold: bool) ClassMatch {
    const eql = std.mem.eql;
    const yes = struct {
        fn f(b: bool) ClassMatch {
            return if (b) .yes else .no;
        }
    }.f;
    if (eql(u8, class, "alnum")) return yes(std.ascii.isAlphanumeric(ch));
    if (eql(u8, class, "alpha")) return yes(std.ascii.isAlphabetic(ch));
    if (eql(u8, class, "blank")) return yes(ch == ' ' or ch == '\t');
    if (eql(u8, class, "cntrl")) return yes(std.ascii.isControl(ch));
    if (eql(u8, class, "digit")) return yes(std.ascii.isDigit(ch));
    if (eql(u8, class, "graph")) return yes(ch > 0x20 and ch < 0x7f);
    if (eql(u8, class, "lower")) return yes(std.ascii.isLower(ch));
    if (eql(u8, class, "print")) return yes(ch >= 0x20 and ch < 0x7f);
    if (eql(u8, class, "punct")) return yes(ch > 0x20 and ch < 0x7f and !std.ascii.isAlphanumeric(ch));
    if (eql(u8, class, "space")) return yes(ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r');
    if (eql(u8, class, "upper")) return yes(std.ascii.isUpper(ch) or (fold and std.ascii.isLower(ch)));
    if (eql(u8, class, "xdigit")) return yes(std.ascii.isHex(ch));
    return .malformed;
}

const testing = std.testing;
const fixture = @import("fixture_test.zig");

test "wildmatch: stars, sets, escapes and double stars as Git reads them" {
    const T = struct { p: []const u8, t: []const u8, path: bool = true, want: bool };
    const cases = [_]T{
        .{ .p = "foo", .t = "foo", .want = true },
        .{ .p = "*", .t = "a/b", .want = false },
        .{ .p = "*", .t = "a/b", .path = false, .want = true },
        .{ .p = "**", .t = "a/b", .want = true },
        .{ .p = "**/b", .t = "a/x/b", .want = true },
        .{ .p = "**/b", .t = "b", .want = true },
        .{ .p = "a/**/b", .t = "a/b", .want = true },
        .{ .p = "a/**/b", .t = "a/x/y/b", .want = true },
        .{ .p = "a/**", .t = "a/x/y", .want = true },
        .{ .p = "a**b", .t = "a/b", .want = false },
        .{ .p = "a**b", .t = "axxb", .want = true },
        .{ .p = "a?c", .t = "a/c", .want = false },
        .{ .p = "a?c", .t = "abc", .want = true },
        .{ .p = "[a-c]x", .t = "bx", .want = true },
        .{ .p = "[!a-c]x", .t = "bx", .want = false },
        .{ .p = "[^a-c]x", .t = "dx", .want = true },
        .{ .p = "[]]", .t = "]", .want = true },
        .{ .p = "[[:digit:]]", .t = "7", .want = true },
        .{ .p = "\\*", .t = "*", .want = true },
        .{ .p = "\\*", .t = "a", .want = false },
        .{ .p = "*.txt", .t = "a.txt", .want = true },
        .{ .p = "*/x", .t = "a/x", .want = true },
        .{ .p = "*/x", .t = "a/b/x", .want = false },
        .{ .p = "[a", .t = "a", .want = false },
    };
    for (cases) |cs| {
        if (wildmatch(cs.p, cs.t, cs.path, false) != cs.want) {
            std.debug.print("wildmatch {s} {s}\n", .{ cs.p, cs.t });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(wildmatch("FOO*", "foobar", true, true));
    try testing.expect(!wildmatch("FOO*", "foobar", true, false));
    // Folding lowers the text and the pattern's plain bytes, never a byte of a set or one after
    // `\`: an upper-case one there matches no letter at all.
    for ([_][]const u8{ "[AB]", "[\\A]", "\\A" }) |upper| {
        for ([_][]const u8{ "a", "A" }) |text| try testing.expect(!wildmatch(upper, text, true, true));
        try testing.expect(wildmatch(upper, "A", true, false));
        try testing.expect(!wildmatch(upper, "a", true, false));
    }
    try testing.expect(wildmatch("[!AB]", "a", true, true));
    // A range takes either case.
    try testing.expect(wildmatch("[A-B]", "a", true, true));
}

test "parsing: comments, negation, folders only, anchors and trailing spaces" {
    var list: std.ArrayList(Pattern) = .empty;
    defer list.deinit(testing.allocator);
    try parse(testing.allocator, &list, .top, "# c\n\n!keep\nbuild/\n/top\nlogs/*.log\ntrail   \nesc\\ \n\\#hash\r\n");
    const items = list.items;
    try testing.expectEqual(@as(usize, 7), items.len);
    try testing.expect(items[0].negate and items[0].basename);
    try testing.expect(items[1].dir_only and std.mem.eql(u8, items[1].text, "build"));
    try testing.expect(!items[2].basename);
    try testing.expect(!items[3].basename);
    try testing.expectEqualStrings("trail", items[4].text);
    try testing.expectEqualStrings("esc\\ ", items[5].text);
    try testing.expectEqualStrings("\\#hash", items[6].text);
    var deep: std.ArrayList(Pattern) = .empty;
    defer deep.deinit(testing.allocator);
    try testing.expectError(error.TooComplex, parse(testing.allocator, &deep, .top, fixture.rep("a*", (stars_max + 1))));
}

test "stars after the plain start of a pattern are read as the Gits before 2.52 and since do" {
    // `inside`: every Git ignores the folder it is in, and asks no pattern of it.
    const T = struct { p: []const u8, t: []const u8, before: bool, since: bool, inside: bool = false };
    const cases = [_]T{
        .{ .p = "keys**/x", .t = "keys/a/x", .before = true, .since = false },
        .{ .p = "keys**/x", .t = "keysx", .before = true, .since = false },
        .{ .p = "/keys**/x", .t = "keys-2/a/x", .before = true, .since = false },
        .{ .p = "a/keys***/x", .t = "a/keys/b/c/x", .before = true, .since = false },
        .{ .p = "a/keys**", .t = "a/keys-2/x", .before = true, .since = false, .inside = true },
        .{ .p = "KEYS**/x", .t = "keys/a/x", .before = false, .since = false },
        .{ .p = "keys**/x", .t = "keys-2/x", .before = true, .since = true },
        .{ .p = "keys**/x", .t = "key", .before = false, .since = false },
        .{ .p = "keys/**/x", .t = "keys/a/b/x", .before = true, .since = true },
        .{ .p = "keys**x/y", .t = "keys/ax/y", .before = false, .since = false },
        .{ .p = "k?ys**/x", .t = "keys/a/x", .before = false, .since = false },
        .{ .p = "keys*/x", .t = "keys/a/x", .before = false, .since = false },
    };
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    for (cases) |case| {
        errdefer std.debug.print("{s} on {s}\n", .{ case.p, case.t });
        var list: std.ArrayList(Pattern) = .empty;
        defer list.deinit(testing.allocator);
        try parse(testing.allocator, &list, .top, case.p);
        for ([_]Git{ .before_2_52, .since_2_52 }, [_]bool{ case.before, case.since }) |git, want| {
            const says = try decideIn(list.items, plain(case.t), .written, false, false, git, null);
            try testing.expectEqual(want, says orelse false);
            // What reads both alike says so.
            if (case.before != case.since) try testing.expectEqual(@as(usize, 1), cutsIn(list.items));
            if (git != git_tpl.reads or case.inside) continue;
            const file = try std.fmt.allocPrint(testing.allocator, "{s}\n", .{case.p});
            defer testing.allocator.free(file);
            try testing.expectEqual(want, try git_tpl.ignores(file, case.t));
        }
    }
}

test "a pattern of many stars is decided in a bounded number of steps" {
    const rep = fixture.rep;
    const T = struct { p: []const u8, t: []const u8 };
    const cases = [_]T{
        .{ .p = rep("a*", 9) ++ "b", .t = rep("a", 40) ++ "/x" },
        .{ .p = rep("a*", 9) ++ "b", .t = rep("a", 40) },
        .{ .p = rep("*a", 9) ++ "?b", .t = rep("a", 40) ++ "/x" },
        .{ .p = rep("a*", 9) ++ "/b", .t = rep("a", 40) ++ "/x" },
        .{ .p = "**/" ++ rep("a*", 8) ++ "b", .t = rep("a", 40) ++ "/x" },
        .{ .p = rep("**/a/", 14) ++ "**/b", .t = rep("a/", 40) ++ "x" },
        .{ .p = rep("**/a*/", 14) ++ "**/b", .t = rep("aa/", 40) ++ "x" },
        .{ .p = rep("a**", 9) ++ "b", .t = rep("a", 40) ++ "/x" },
    };
    for (cases) |cs| {
        starts = 0;
        try testing.expect(!wildmatch(cs.p, cs.t, true, false));
        // Each run of stars is tried at each byte of the text at most.
        const most = (starRuns(cs.p) + 1) * (cs.t.len + 1);
        if (starts > most) {
            std.debug.print("{s} against {s}: {d} starts, {d} at most\n", .{ cs.p, cs.t, starts, most });
            return error.TestUnexpectedResult;
        }
    }
}

/// A random pattern over the names the model test makes.
fn randomPattern(r: std.Random, buf: []u8) []const u8 {
    const atoms = [_][]const u8{ "a", "b", "ab", "x.txt", "y.log", "d", "*", "?", "**", "*.txt", "*.log", "[ab]", "[!a]", "a*", "[a-c]", "\\a", "A", "B*", "X.TXT", "[[:alpha:]]", "[AB]", "\\A", "[\\B]", "[!A]", "[A-C]" };
    var w: std.Io.Writer = .fixed(buf);
    const roll = r.uintLessThan(u8, 20);
    if (roll == 0) return "# a comment";
    if (roll == 1) w.writeByte('!') catch return "";
    if (r.uintLessThan(u8, 4) == 0) w.writeByte('/') catch return "";
    const parts = 1 + r.uintLessThan(u8, 3);
    for (0..parts) |i| {
        if (i > 0) w.writeByte('/') catch return "";
        w.writeAll(atoms[r.uintLessThan(usize, atoms.len)]) catch return "";
    }
    if (r.uintLessThan(u8, 5) == 0) w.writeByte('/') catch return "";
    if (r.uintLessThan(u8, 8) == 0) w.writeAll("  ") catch return "";
    return w.buffered();
}

test "the matcher agrees with git check-ignore on random patterns and paths" {
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    try fixture.eachCase(12, 12, @as(*const fixture.GitTemplate, &git_tpl), struct {
        fn run(tpl: *const fixture.GitTemplate, w_gpa: std.mem.Allocator, case: usize) !void {
            const names = [_][]const u8{ "a", "b", "ab", "x.txt", "y.log", "d" };
            var prng = std.Random.DefaultPrng.init(0x1A0E_2026 +% @as(u64, case) *% 0x9e3779b97f4a7c15);
            const r = prng.random();
            var tmp = try fixture.Tmp.makeWith(w_gpa);
            defer tmp.remove();
            const top = try tmp.mkdir("repo");
            const home = try tmp.mkdir("home");
            try tpl.cloneInto(w_gpa, top);
            const fold = try fixture.caseInsensitive(top);
            // A tree of folders and files, every path kept with its kind.
            var paths: std.ArrayList([]const u8) = .empty;
            defer paths.deinit(w_gpa);
            var dirs: std.ArrayList([]const u8) = .empty;
            defer dirs.deinit(w_gpa);
            try dirs.append(w_gpa, "");
            var made: usize = 0;
            while (made < 40) : (made += 1) {
                const parent = dirs.items[r.uintLessThan(usize, dirs.items.len)];
                const name = names[r.uintLessThan(usize, names.len)];
                const rel = if (parent.len == 0) try tmp.arena.allocator().dupe(u8, name) else try std.fmt.allocPrint(tmp.arena.allocator(), "{s}/{s}", .{ parent, name });
                if (fixture.lexists(try tmp.join("repo", rel))) continue;
                if (std.mem.count(u8, rel, "/") < 3 and r.boolean()) {
                    _ = try tmp.mkdir(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{rel}));
                    try dirs.append(w_gpa, rel);
                } else {
                    _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{rel}), "x");
                }
                try paths.append(w_gpa, rel);
            }
            // Pattern files in some folders, and the repository's own exclude file.
            var set = Set.init(w_gpa);
            defer set.deinit();
            var files: std.ArrayList(struct { base: []const u8, bytes: []const u8 }) = .empty;
            defer files.deinit(w_gpa);
            for (dirs.items) |d| {
                if (r.uintLessThan(u8, 3) == 0 and d.len > 0) continue;
                var text: std.ArrayList(u8) = .empty;
                for (0..1 + r.uintLessThan(usize, 5)) |_| {
                    var pb: [128]u8 = undefined;
                    try text.appendSlice(tmp.arena.allocator(), randomPattern(r, &pb));
                    try text.append(tmp.arena.allocator(), '\n');
                }
                const rel = if (d.len == 0) ".gitignore" else try std.fmt.allocPrint(tmp.arena.allocator(), "{s}/.gitignore", .{d});
                _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{rel}), text.items);
                try files.append(w_gpa, .{ .base = d, .bytes = text.items });
                try paths.append(w_gpa, rel);
            }
            var exclude: [256]u8 = undefined;
            const ex = randomPattern(r, &exclude);
            _ = try tmp.writeFile("repo/.git/info/exclude", ex);
            var exclude_list: std.ArrayList(Pattern) = .empty;
            defer exclude_list.deinit(w_gpa);
            try parse(w_gpa, &exclude_list, .top, ex);

            // What git says of each path.
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(w_gpa);
            for (paths.items) |p| {
                try input.appendSlice(w_gpa, p);
                try input.append(w_gpa, 0);
            }
            var cfg: [64]u8 = undefined;
            const case_opt = try std.fmt.bufPrint(&cfg, "core.ignoreCase={s}", .{if (fold) "true" else "false"});
            const ran = try fixture.run(w_gpa, &.{ "git", "-C", top, "-c", "core.excludesFile=/dev/null", "-c", case_opt, "check-ignore", "--no-index", "-v", "-n", "-z", "--stdin" }, input.items, home);
            defer w_gpa.free(ran.out);
            var fields = std.mem.splitScalar(u8, ran.out, 0);
            var seen: usize = 0;
            while (fields.next()) |source| {
                if (source.len == 0 and fields.peek() == null) break;
                _ = fields.next().?;
                const pattern = fields.next().?;
                const path = fields.next().?;
                const git_ignored = pattern.len > 0 and pattern[0] != '!';
                const ours = try modelDecide(w_gpa, files.items, exclude_list.items, path, &tmp, fold, tpl.reads);
                if (git_ignored != ours) {
                    std.debug.print("disagree on {s}: git {} (pattern {s} from {s}), ours {}\n", .{ path, git_ignored, pattern, source, ours });
                    return error.TestUnexpectedResult;
                }
                seen += 1;
            }
            try testing.expectEqual(paths.items.len, seen);
        }
    }.run);
}

/// What random patterns and the paths held against them are made of.
const Alphabet = struct { atoms: []const []const u8, bytes: []const u8 };
const alphabets = [_]Alphabet{
    // Many stars, over few letters.
    .{ .atoms = &.{ "a", "b", "A", "*", "*", "**", "**/", "/**/", "/", "?", "a*", "*a", "a**", "[ab]", "[!b]", "\\a" }, .bytes = "aaabA" },
    // What an editor or a hostile project may leave in a line.
    .{ .atoms = &.{ "a", "a", "a", "ab", "b", " ", "  ", "\\ ", "\\", "\r", "\t", "\x00", "\x00", "#", "!", "/", "//", "*", "[", "]", "[ a]", "\xff", "\xef\xbb\xbf" }, .bytes = "aab #!\\\r\t[]\xff" },
};

test "the matcher agrees with git check-ignore on random lines of many stars and of odd bytes" {
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    try fixture.eachCase(8, 40, @as(*const fixture.GitTemplate, &git_tpl), struct {
        fn run(tpl: *const fixture.GitTemplate, w_gpa: std.mem.Allocator, case: usize) !void {
            const atoms = alphabets[case % 2].atoms;
            const letters = alphabets[case % 2].bytes;
            var prng = std.Random.DefaultPrng.init(0x57A2_2026 +% @as(u64, case) *% 0x9e3779b97f4a7c15);
            const r = prng.random();
            var tmp = try fixture.Tmp.makeWith(w_gpa);
            defer tmp.remove();
            const a = tmp.arena.allocator();
            const top = try tmp.mkdir("repo");
            const home = try tmp.mkdir("home");
            try tpl.cloneInto(w_gpa, top);
            const fold = case % 4 < 2;

            var lines: std.ArrayList(u8) = .empty;
            for (0..12) |_| {
                if (r.uintLessThan(u8, 4) == 0) try lines.append(a, '!');
                for (0..1 + r.uintLessThan(usize, 7)) |_| try lines.appendSlice(a, atoms[r.uintLessThan(usize, atoms.len)]);
                try lines.append(a, '\n');
            }
            _ = try tmp.writeFile("repo/.gitignore", lines.items);
            var patterns: std.ArrayList(Pattern) = .empty;
            try parse(a, &patterns, .top, lines.items);

            // No path is there: Git and the walk both read these as text.
            var input: std.ArrayList(u8) = .empty;
            const paths = 300;
            for (0..paths) |_| {
                const parts = 1 + r.uintLessThan(usize, 4);
                for (0..parts) |i| {
                    if (i > 0) try input.append(a, '/');
                    for (0..1 + r.uintLessThan(usize, 4)) |_| try input.append(a, letters[r.uintLessThan(usize, letters.len)]);
                }
                try input.append(a, 0);
            }
            const case_opt = if (fold) "core.ignoreCase=true" else "core.ignoreCase=false";
            const ran = try fixture.run(w_gpa, &.{ "git", "-C", top, "-c", "core.excludesFile=/dev/null", "-c", case_opt, "check-ignore", "--no-index", "-v", "-n", "-z", "--stdin" }, input.items, home);
            defer w_gpa.free(ran.out);
            var fields = std.mem.splitScalar(u8, ran.out, 0);
            var seen: usize = 0;
            while (fields.next()) |source| {
                if (source.len == 0 and fields.peek() == null) break;
                _ = fields.next().?;
                const pattern = fields.next().?;
                const path = fields.next().?;
                const git_ignored = pattern.len > 0 and pattern[0] != '!';
                var end: usize = 0;
                const ours = while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
                    if (try decideIn(patterns.items, plain(path[0..slash]), .written, true, fold, tpl.reads, null) orelse false) break true;
                } else try decideIn(patterns.items, plain(path), .written, false, fold, tpl.reads, null) orelse false;
                if (git_ignored != ours) {
                    std.debug.print("disagree on {f}: git {} (pattern {f}), ours {}, of {f}\n", .{ std.zig.fmtString(path), git_ignored, std.zig.fmtString(pattern), ours, std.zig.fmtString(lines.items) });
                    return error.TestUnexpectedResult;
                }
                seen += 1;
            }
            try testing.expectEqual(@as(usize, paths), seen);
        }
    }.run);
}

/// A path of a test, the same in both ways.
fn plain(path: []const u8) Spelled {
    return .{ .written = path, .composed = path };
}

/// The walk's reading of `path`: ignored when a folder above it is, else what the lists in force
/// at its folder say.
fn modelDecide(gpa: std.mem.Allocator, files: anytype, exclude: []const Pattern, path: []const u8, t: *fixture.Tmp, fold: bool, git: Git) !bool {
    var set = Set.init(gpa);
    defer set.deinit();
    var end: usize = 0;
    while (true) {
        // The folder whose entries are decided now: `path[0..end]`.
        const dir = path[0..end];
        for (files) |f| {
            if (std.mem.eql(u8, f.base, dir)) try set.push(plain(f.base), f.bytes);
        }
        const next = std.mem.indexOfScalarPos(u8, path, if (end == 0) 0 else end + 1, '/');
        const upto = next orelse path.len;
        const rel = path[0..upto];
        const info = try t.lstat("repo", rel);
        const is_dir = switch (info.kind) {
            .directory => true,
            .file, .socket, .symlink, .other => false,
        };
        const verdict = try set.decide(0, plain(rel), .written, is_dir, fold, git, null) orelse try decideIn(exclude, plain(rel), .written, is_dir, fold, git, null) orelse false;
        if (next == null) return verdict;
        if (verdict) return true;
        end = upto;
    }
}
