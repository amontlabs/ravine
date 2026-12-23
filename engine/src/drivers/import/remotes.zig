//! What an import changes in the Git configs it copies: the copy only, never the file on the
//! Mac.
//!
//! - Credentials are always taken out, each one counted once:
//!   - the userinfo of every URL of any scheme, wherever it stands in a value or in a section's
//!     name (`[url "https://token@host/"]`), as after a transport (`gcrypt::https://...`) or inside
//!     an alias: all of it, or in an SSH URL only its password, since the user there names an
//!     account and is no secret;
//!   - the userinfo of a proxy written with no scheme (`user:pass@proxy:port`) in `http.proxy`,
//!     `https.proxy`, `http.<url>.proxy` and `remote.<name>.proxy`, which Git hands to curl as
//!     an `http://` URL;
//!   - every `http.*.extraheader` entry, every entry of a `credential` section, and the
//!     password Git keeps in plain text for mail, `sendemail.*.smtpPass`. A section is known by its
//!     older header too, `[section.subsection]`;
//!   - every entry of any section whose key is `token`, `password`, `pass` or `secret`, where other
//!     programs keep theirs (`github.token`), and `imap.pass`;
//!   - what a comment holds, or a line that does not read, of the same: a line left out by a `#`
//!     keeps its secret (`free_text.zig`).
//! - SSH remotes are counted: a `url` or `pushurl` that is scp-like (`[user@]host:path`) or an
//!   `ssh://` URL. The computer has no key for them. When asked, each is rewritten to HTTPS:
//!   `git@host:owner/repo.git` to `https://host/owner/repo.git`, `ssh://[user@]host/path` to
//!   `https://host/path`. One with a port, or a path a URL cannot carry, is left as it is and
//!   still counted.
//!
//! The file is read as Git reads it (`config.c`): a UTF-8 byte order mark at its start skipped
//! (and sent as it is), sections in brackets with an optional quoted subsection, `key = value` lines whose values may be quoted, escaped and continued over lines
//! with a trailing `\`, and comments after `#` or `;`. A line that does not read is left as it is,
//! and one that Git may read otherwise says so (`Line.odd`).

const std = @import("std");
const free_text = @import("free_text.zig");

pub const Options = struct { https_remotes: bool };

pub const Scanned = struct {
    /// The config as it is sent.
    text: []u8,
    ssh_remotes: u16 = 0,
    remotes_rewritten: u16 = 0,
    credentials_removed: u16 = 0,
};

/// One logical line of a config: where it starts and ends in the text, and what it holds.
pub const Line = struct {
    start: usize,
    /// After its newline, or the end of the text.
    end: usize,
    /// Where in the text it is what no Git writes; null when Git reads the line so for certain. It
    /// is set in a line that does not read, and in one another reader may take for something else:
    /// a second header after the first, a carriage return that ends no line and stands in no
    /// quotes, a zero byte in a value.
    odd: ?usize,
    kind: union(enum) {
        /// Blank, a comment, or a line that does not read.
        other,
        section: Header,
        /// A key, with the section in force, and its value decoded (null for a key alone).
        entry: Entry,
    },
};

pub const Entry = struct {
    header: Header,
    key: []const u8,
    key_start: usize,
    value: ?[]const u8,
    /// The value as Git reads it up to 2.44, when that is another: with a space for each tab that
    /// stands inside it in no quotes.
    value_before_2_45: ?[]const u8,
    /// Where the comment that ends the line starts in the text; null when it has none.
    comment: ?usize,
};

pub const Header = struct {
    name: []const u8,
    sub: ?[]const u8,
    /// Where the subsection's quoted text sits in the line, to rewrite it.
    sub_span: ?[2]usize = null,
    /// After its bracket.
    end: usize = 0,
};

/// Reads the logical lines of a config, one at a time. Decoded values live in `buf` until the
/// next call.
pub const Reader = struct {
    text: []const u8,
    /// Past the byte order mark, when the text starts with one.
    pos: usize = 0,
    header: Header = .{ .name = "", .sub = null },
    /// `Line.odd` of the line being read.
    odd: ?usize = null,
    value_buf: std.ArrayList(u8) = .empty,
    /// `Entry.value_before_2_45`, as long as `value_buf` all along.
    spaced_buf: std.ArrayList(u8) = .empty,
    sub_buf: std.ArrayList(u8) = .empty,
    spare_buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    /// A reader of `text` from its first line, past a byte order mark as Git skips it.
    pub fn init(gpa: std.mem.Allocator, text: []const u8) Reader {
        return .{ .text = text, .gpa = gpa, .pos = if (std.mem.startsWith(u8, text, bom)) bom.len else 0 };
    }

    pub fn deinit(r: *Reader) void {
        r.value_buf.deinit(r.gpa);
        r.spaced_buf.deinit(r.gpa);
        r.sub_buf.deinit(r.gpa);
        r.spare_buf.deinit(r.gpa);
    }

    pub fn next(r: *Reader) error{OutOfMemory}!?Line {
        if (r.pos >= r.text.len) return null;
        const start = r.pos;
        const t = r.text;
        r.odd = null;
        var i = r.afterBlanks(start);
        const headed = i < t.len and t[i] == '[';
        if (headed) {
            const parsed = try r.parseHeader(i) orelse {
                r.oddAt(i);
                return r.skipLine(start, .other);
            };
            r.header = parsed.header;
            i = r.afterBlanks(parsed.after);
        }
        // A key may follow the header on the same line.
        if (i < t.len and std.ascii.isAlphabetic(t[i])) {
            // The header and the key, as one line whose key starts after the header.
            if (try r.parseEntry(i)) |entry| return .{ .start = start, .end = entry.end, .odd = r.odd, .kind = .{ .entry = .{ .header = r.header, .key = entry.key, .key_start = i, .value = entry.value, .value_before_2_45 = entry.spaced, .comment = entry.comment } } };
        }
        if (!r.endsAt(i) and t[i] != '#' and t[i] != ';') r.oddAt(i);
        return r.skipLine(start, if (headed) .{ .section = r.header } else .other);
    }

    /// Notes that the line being read is odd at `i`, when it was not before.
    fn oddAt(r: *Reader, i: usize) void {
        r.odd = r.odd orelse i;
    }

    fn afterBlanks(r: *const Reader, from: usize) usize {
        return std.mem.indexOfNonePos(u8, r.text, from, " \t") orelse r.text.len;
    }

    /// Whether a line ends at `i`.
    fn endsAt(r: *const Reader, i: usize) bool {
        return i >= r.text.len or std.mem.startsWith(u8, r.text[i..], "\n") or std.mem.startsWith(u8, r.text[i..], "\r\n");
    }

    fn skipLine(r: *Reader, start: usize, kind: @FieldType(Line, "kind")) Line {
        const nl = std.mem.indexOfScalarPos(u8, r.text, start, '\n');
        r.pos = if (nl) |n| n + 1 else r.text.len;
        return .{ .start = start, .end = r.pos, .odd = r.odd, .kind = kind };
    }

    const ParsedHeader = struct { header: Header, after: usize };

    fn parseHeader(r: *Reader, open: usize) error{OutOfMemory}!?ParsedHeader {
        const t = r.text;
        var i = open + 1;
        const name_start = i;
        while (i < t.len and (std.ascii.isAlphanumeric(t[i]) or t[i] == '-' or t[i] == '.')) i += 1;
        const name = t[name_start..i];
        if (name.len == 0) return null;
        if (i < t.len and t[i] == ']') return .{ .header = .{ .name = name, .sub = null, .end = i + 1 }, .after = i + 1 };
        if (i >= t.len or (t[i] != ' ' and t[i] != '\t')) return null;
        while (i < t.len and (t[i] == ' ' or t[i] == '\t')) i += 1;
        if (i >= t.len or t[i] != '"') return null;
        const quote_start = i;
        i += 1;
        // Read into the spare buffer: the header in force points into the other one until this
        // one reads whole.
        r.spare_buf.clearRetainingCapacity();
        while (true) {
            if (i >= t.len or t[i] == '\n') return null;
            if (t[i] == '"') break;
            if (t[i] == '\\') {
                i += 1;
                if (i >= t.len or t[i] == '\n') return null;
            }
            try r.spare_buf.append(r.gpa, t[i]);
            i += 1;
        }
        const quote_end = i + 1;
        if (quote_end >= t.len or t[quote_end] != ']') return null;
        std.mem.swap(std.ArrayList(u8), &r.sub_buf, &r.spare_buf);
        return .{ .header = .{ .name = name, .sub = r.sub_buf.items, .sub_span = .{ quote_start, quote_end }, .end = quote_end + 1 }, .after = quote_end + 1 };
    }

    const ParsedEntry = struct { key: []const u8, value: ?[]const u8, spaced: ?[]const u8 = null, comment: ?usize = null, end: usize };

    fn parseEntry(r: *Reader, key_start: usize) error{OutOfMemory}!?ParsedEntry {
        const t = r.text;
        var i = key_start;
        while (i < t.len and (std.ascii.isAlphanumeric(t[i]) or t[i] == '-')) i += 1;
        const key = t[key_start..i];
        i = r.afterBlanks(i);
        if (r.endsAt(i)) return .{ .key = key, .value = null, .end = r.skipLine(key_start, .other).end };
        if (t[i] == '#' or t[i] == ';') {
            // Git takes a comment here for an error.
            r.oddAt(i);
            return .{ .key = key, .value = null, .comment = i, .end = r.skipLine(key_start, .other).end };
        }
        if (t[i] != '=') return null;
        i += 1;
        // The value, as Git's `parse_value` reads it.
        r.value_buf.clearRetainingCapacity();
        r.spaced_buf.clearRetainingCapacity();
        var quote = false;
        var comment: ?usize = null;
        // How much of it counts: all but the white space it ends with.
        var len: usize = 0;
        while (i < t.len) {
            const at = i;
            const ch = r.take(&i);
            if (ch == '\n') {
                if (!quote) break;
                r.oddAt(at);
                return null;
            }
            if (comment != null) continue;
            if (ch == 0 or (ch == '\r' and !quote)) r.oddAt(at);
            if ((ch == ' ' or ch == '\t' or ch == '\r') and !quote) {
                if (r.value_buf.items.len > 0) {
                    try r.value_buf.append(r.gpa, ch);
                    try r.spaced_buf.append(r.gpa, ' ');
                }
                continue;
            }
            if (!quote and (ch == ';' or ch == '#')) {
                comment = at;
                continue;
            }
            const kept: ?u8 = switch (ch) {
                '"' => blk: {
                    quote = !quote;
                    break :blk null;
                },
                '\\' => switch (if (i < t.len) r.take(&i) else 0) {
                    '\n' => null,
                    't' => '\t',
                    'b' => 8,
                    'n' => '\n',
                    '\\' => '\\',
                    '"' => '"',
                    else => {
                        r.oddAt(at);
                        return null;
                    },
                },
                else => ch,
            };
            if (kept) |byte| {
                try r.value_buf.append(r.gpa, byte);
                try r.spaced_buf.append(r.gpa, byte);
            }
            len = r.value_buf.items.len;
        }
        if (quote) {
            r.oddAt(i);
            return null;
        }
        r.pos = i;
        const value = r.value_buf.items[0..len];
        const spaced = r.spaced_buf.items[0..len];
        return .{ .key = key, .value = value, .spaced = if (std.mem.eql(u8, value, spaced)) null else spaced, .comment = comment, .end = i };
    }

    /// The byte at `i`, which goes past it; a carriage return and its newline are one newline.
    fn take(r: *const Reader, i: *usize) u8 {
        const ch = r.text[i.*];
        const pair = std.mem.startsWith(u8, r.text[i.*..], "\r\n");
        i.* += if (pair) 2 else 1;
        return if (pair) '\n' else ch;
    }
};

/// The UTF-8 byte order mark, which Git skips at the start of a config.
pub const bom = "\xEF\xBB\xBF";

/// The value of `section.key` (no subsection) in `text`, the last one set; null when none is.
pub fn find(gpa: std.mem.Allocator, text: []const u8, section: []const u8, key: []const u8) error{OutOfMemory}!?[]u8 {
    var r: Reader = .init(gpa, text);
    defer r.deinit();
    var found: ?[]u8 = null;
    errdefer if (found) |f| gpa.free(f);
    while (try r.next()) |line| switch (line.kind) {
        .other, .section => {},
        .entry => |e| {
            if (e.header.sub != null or !std.ascii.eqlIgnoreCase(e.header.name, section) or !std.ascii.eqlIgnoreCase(e.key, key)) continue;
            const v = e.value orelse continue;
            if (found) |f| gpa.free(f);
            found = try gpa.dupe(u8, v);
        },
    };
    return found;
}

/// The config `text` as it is sent, and what was found and changed in it.
pub fn scan(gpa: std.mem.Allocator, text: []const u8, opts: Options) error{OutOfMemory}!Scanned {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var result: Scanned = .{ .text = &.{} };
    var r: Reader = .init(gpa, text);
    defer r.deinit();
    try out.appendSlice(gpa, text[0..r.pos]);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    var scratch_comment: std.ArrayList(u8) = .empty;
    defer scratch_comment.deinit(gpa);
    while (try r.next()) |line| {
        const raw = text[line.start..line.end];
        switch (line.kind) {
            .other => result.credentials_removed +|= try free_text.strip(gpa, &out, raw, .comment),
            .section => |h| {
                try writeHeader(gpa, &out, text, line, h, &result, h.end);
                result.credentials_removed +|= try free_text.strip(gpa, &out, text[h.end..line.end], .comment);
            },
            .entry => |e| {
                const value = e.value;
                // The header, when the key shares its line.
                const header_part = text[line.start..e.key_start];
                const has_header = std.mem.indexOfScalar(u8, header_part, '[') != null;
                if (has_header) try writeHeader(gpa, &out, text, line, e.header, &result, e.key_start);
                const section = e.header.name;
                const lead = if (has_header) "" else header_part;
                if (isCredentialEntry(section, e.key)) {
                    result.credentials_removed +|= 1;
                    if (has_header) try out.append(gpa, '\n');
                    continue;
                }
                // The line as it is, its indentation kept; after a header, from its key.
                const comment = e.comment orelse line.end;
                const whole = text[if (has_header) e.key_start else line.start..comment];
                const v = value orelse {
                    try out.appendSlice(gpa, whole);
                    result.credentials_removed +|= try free_text.strip(gpa, &out, text[comment..line.end], .comment);
                    continue;
                };
                scratch.clearRetainingCapacity();
                // The credentials go first: what a rewriting drops is counted all the same.
                const cut = try withoutUserinfo(gpa, &scratch, v, if (isProxyEntry(section, e.key)) .proxy else .value);
                var changed = cut > 0;
                result.credentials_removed +|= cut;
                var key_scratch: std.ArrayList(u8) = .empty;
                defer key_scratch.deinit(gpa);
                const keys_cut = try free_text.stripKeys(gpa, &key_scratch, scratch.items);
                if (keys_cut > 0) {
                    changed = true;
                    result.credentials_removed +|= keys_cut;
                }
                var current: []const u8 = if (keys_cut > 0) key_scratch.items else scratch.items;
                var https: ?[]u8 = null;
                defer if (https) |h| gpa.free(h);
                const is_url = std.ascii.eqlIgnoreCase(e.key, "url") or std.ascii.eqlIgnoreCase(e.key, "pushurl");
                if (is_url and sshKind(current) != null) {
                    result.ssh_remotes +|= 1;
                    if (opts.https_remotes) https = try httpsOf(gpa, current);
                    if (https) |h| {
                        current = h;
                        changed = true;
                        result.remotes_rewritten +|= 1;
                    }
                }
                if (!changed) {
                    try out.appendSlice(gpa, whole);
                    result.credentials_removed +|= try free_text.strip(gpa, &out, text[comment..line.end], .comment);
                    continue;
                }
                // A line written anew has no comment: a credential in it goes all the same.
                scratch_comment.clearRetainingCapacity();
                result.credentials_removed +|= try free_text.strip(gpa, &scratch_comment, text[comment..line.end], .comment);
                try out.appendSlice(gpa, lead);
                try out.appendSlice(gpa, e.key);
                try out.appendSlice(gpa, " = ");
                try encodeValue(gpa, &out, current);
                try out.append(gpa, '\n');
            },
        }
    }
    result.text = try out.toOwnedSlice(gpa);
    return result;
}

/// Writes a section's line up to `end`, its subsection's credentials taken out.
fn writeHeader(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, line: Line, h: Header, result: *Scanned, end: usize) error{OutOfMemory}!void {
    const sub = h.sub orelse return out.appendSlice(gpa, text[line.start..end]);
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    const cut = try withoutUserinfo(gpa, &clean, sub, .value);
    if (cut == 0) return out.appendSlice(gpa, text[line.start..end]);
    const q = h.sub_span.?;
    result.credentials_removed +|= cut;
    try out.appendSlice(gpa, text[line.start..q[0]]);
    try out.append(gpa, '"');
    for (clean.items) |ch| {
        if (ch == '"' or ch == '\\') try out.append(gpa, '\\');
        try out.append(gpa, ch);
    }
    try out.append(gpa, '"');
    try out.appendSlice(gpa, text[q[1]..end]);
}

/// Writes `v` as a config value Git reads back as `v`: bare when it can be, else quoted.
fn encodeValue(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: []const u8) error{OutOfMemory}!void {
    var plain = v.len > 0 and v[0] != ' ' and v[v.len - 1] != ' ';
    for (v) |ch| {
        if (ch == '"' or ch == '\\' or ch == '#' or ch == ';' or ch == '\n' or ch == '\t' or ch == 8) plain = false;
    }
    if (plain) return out.appendSlice(gpa, v);
    try out.append(gpa, '"');
    for (v) |ch| switch (ch) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        8 => try out.appendSlice(gpa, "\\b"),
        else => try out.append(gpa, ch),
    };
    try out.append(gpa, '"');
}

pub const SshKind = enum { scp_like, url };

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

const ssh_schemes = [_][]const u8{ "ssh://", "git+ssh://", "ssh+git://" };

/// Whether `url` reaches its host over SSH, and in which form.
pub fn sshKind(url: []const u8) ?SshKind {
    for (ssh_schemes) |s| {
        if (startsWithIgnoreCase(url, s)) return .url;
    }
    if (std.mem.indexOf(u8, url, "://") != null) return null;
    // scp-like, as Git tells it from a local path: a colon before any slash, after a host.
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return null;
    if (std.mem.indexOfScalar(u8, url[0..colon], '/') != null) return null;
    const host_part = url[0..colon];
    const host = if (std.mem.lastIndexOfScalar(u8, host_part, '@')) |a| host_part[a + 1 ..] else host_part;
    if (host.len == 0) return null;
    // `C:...` is a drive, not a host.
    if (host_part.len == 1 and std.ascii.isAlphabetic(host_part[0])) return null;
    return .scp_like;
}

/// The HTTPS form of an SSH remote, or null when it has none: a port, an IPv6 or empty host, a
/// path from a home (`~`), or an empty path.
pub fn httpsOf(gpa: std.mem.Allocator, url: []const u8) error{OutOfMemory}!?[]u8 {
    const kind = sshKind(url) orelse return null;
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;
    switch (kind) {
        .url => {
            const rest = url[std.mem.indexOf(u8, url, "://").? + 3 ..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
            const authority = rest[0..slash];
            host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |a| authority[a + 1 ..] else authority;
            path = rest[slash + 1 ..];
        },
        .scp_like => {
            const colon = std.mem.indexOfScalar(u8, url, ':').?;
            const host_part = url[0..colon];
            host = if (std.mem.lastIndexOfScalar(u8, host_part, '@')) |a| host_part[a + 1 ..] else host_part;
            path = url[colon + 1 ..];
            while (path.len > 0 and path[0] == '/') path = path[1..];
        },
    }
    if (host.len == 0 or path.len == 0 or path[0] == '~') return null;
    for (host) |ch| {
        if (ch == ':' or ch == '[' or ch == ']' or ch == ' ' or ch == '/') return null;
    }
    return try std.fmt.allocPrint(gpa, "https://{s}/{s}", .{ host, path });
}

/// The section a header's name is of: up to its first dot, what follows being its subsection in
/// the older form Git still reads (`[sendemail.work]`).
fn sectionOf(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
}

/// Whether the entry `key` under the header `name` is a credential as a whole: removed, never
/// rewritten.
fn isCredentialEntry(name: []const u8, key: []const u8) bool {
    if (free_text.isSecretName(key)) return true;
    const section = sectionOf(name);
    if (std.ascii.eqlIgnoreCase(section, "credential")) return true;
    return false;
}

/// Whether the entry `key` under the header `name` names a proxy, which may be written with no
/// scheme.
fn isProxyEntry(name: []const u8, key: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(key, "proxy")) return false;
    const section = sectionOf(name);
    return std.ascii.eqlIgnoreCase(section, "http") or std.ascii.eqlIgnoreCase(section, "https") or std.ascii.eqlIgnoreCase(section, "remote");
}

fn isSchemeChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.';
}

/// What a text with URLs is: a value of a config; one that names a proxy, which is read as an
/// authority, as curl reads it, when it starts with no URL; or words, among which a URL ends with its
/// own.
pub const Shape = enum { value, proxy, prose };

/// Appends `value` to `out` with the userinfo of each of its URLs cut out, and gives how many
/// were: `user:pass@` whole for any scheme, but in an SSH URL only `:pass`, its user kept.
pub fn withoutUserinfo(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8, shape: Shape) error{OutOfMemory}!u16 {
    var cut: u16 = 0;
    var kept: usize = 0;
    var from: usize = 0;
    const is_proxy, const is_prose = switch (shape) {
        .value => .{ false, false },
        .proxy => .{ true, false },
        .prose => .{ false, true },
    };
    if (is_proxy) {
        const first = std.mem.indexOf(u8, value, "://");
        const has_scheme = if (first) |sep| schemeStart(value, sep) == 0 and sep > 0 else false;
        if (!has_scheme) if (userinfoSpan(value, 0, true, false)) |span| {
            kept = span[1];
            from = span[1];
            cut += 1;
        };
    }
    while (std.mem.indexOfPos(u8, value, from, "://")) |sep| {
        from = sep + 3;
        const scheme = value[schemeStart(value, sep)..sep];
        // A value that is one URL, a transport before it or not, is read to its first `/`. One
        // among other words ends with its word: an `@` further on is not its own.
        const whole = !is_prose and std.mem.indexOfAny(u8, value[0..sep], &word_ends) == null;
        const keep_user = for (ssh_schemes) |s| {
            if (std.ascii.eqlIgnoreCase(scheme, s[0 .. s.len - 3])) break true;
        } else false;
        const span = userinfoSpan(value, from, whole, keep_user) orelse continue;
        try out.appendSlice(gpa, value[kept..span[0]]);
        kept = span[1];
        from = span[1];
        cut +|= 1;
    }
    try out.appendSlice(gpa, value[kept..]);
    return cut;
}

/// Where the scheme that ends at `sep` starts: the letters, digits, `+`, `-` and `.` before it.
fn schemeStart(value: []const u8, sep: usize) usize {
    var i = sep;
    while (i > 0 and isSchemeChar(value[i - 1])) i -= 1;
    return i;
}

/// What ends a URL among other words: a space, or the quote that holds it.
const word_ends = [_]u8{ ' ', '\t', '\n', '\'', '"', '`' };

/// Where the credentials of the authority that starts at `start` sit, to be cut out; null when it
/// has none. `whole`: nothing but the URL's own `/`, `?` or `#` ends it.
fn userinfoSpan(value: []const u8, start: usize, whole: bool, keep_user: bool) ?[2]usize {
    const rest = value[start..];
    var end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    if (!whole) end = std.mem.indexOfAny(u8, rest[0..end], &word_ends) orelse end;
    const at = std.mem.lastIndexOfScalar(u8, rest[0..end], '@') orelse return null;
    if (keep_user) {
        const colon = std.mem.indexOfScalar(u8, rest[0..at], ':') orelse return null;
        return .{ start + colon, start + at };
    }
    return .{ start, start + at + 1 };
}

const testing = std.testing;

test "SSH remotes are told from HTTPS ones and local paths" {
    try testing.expectEqual(@as(?SshKind, .scp_like), sshKind("git@github.com:owner/repo.git"));
    try testing.expectEqual(@as(?SshKind, .scp_like), sshKind("host:path"));
    try testing.expectEqual(@as(?SshKind, .url), sshKind("ssh://git@host/owner/repo"));
    try testing.expectEqual(@as(?SshKind, .url), sshKind("SSH://host:2222/x"));
    try testing.expectEqual(@as(?SshKind, null), sshKind("https://github.com/owner/repo.git"));
    try testing.expectEqual(@as(?SshKind, null), sshKind("./local:dir"));
    try testing.expectEqual(@as(?SshKind, null), sshKind("/abs/path"));
    try testing.expectEqual(@as(?SshKind, null), sshKind("C:repo"));
}

test "rewrites: scp-like and ssh:// to HTTPS, a port left alone" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, out: ?[]const u8 }{
        .{ .in = "git@github.com:owner/repo.git", .out = "https://github.com/owner/repo.git" },
        .{ .in = "git@host:/abs/repo.git", .out = "https://host/abs/repo.git" },
        .{ .in = "ssh://git@host/owner/repo", .out = "https://host/owner/repo" },
        .{ .in = "ssh://host/owner/repo", .out = "https://host/owner/repo" },
        .{ .in = "ssh://git@host:2222/owner/repo", .out = null },
        .{ .in = "git@host:~user/repo", .out = null },
        .{ .in = "https://host/x", .out = null },
    };
    for (cases) |cs| {
        const got = try httpsOf(gpa, cs.in);
        defer if (got) |g| gpa.free(g);
        if (cs.out) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }
}

test "a config: SSH remotes counted and rewritten, pushurl and comments kept, credentials taken out" {
    const gpa = testing.allocator;
    const text =
        \\[core]
        \\    bare = false
        \\# a comment with git@host:x/y
        \\[remote "origin"]
        \\    url = git@github.com:owner/repo.git ; the main one
        \\    pushurl = "ssh://git@github.com/owner/repo.git"
        \\    fetch = +refs/heads/*:refs/remotes/origin/*
        \\[remote "mirror"]
        \\    url = ssh://git@host:2222/owner/repo
        \\[remote "web"]
        \\    url = https://user:tok3n@github.com/owner/repo.git
        \\[http "https://github.com/"]
        \\    extraheader = AUTHORIZATION: basic c2VjcmV0
        \\[credential]
        \\    helper = store
        \\[url "https://tok@ghe.example/"]
        \\    insteadOf = gh:
        \\
    ;
    const plain = try scan(gpa, text, .{ .https_remotes = false });
    defer gpa.free(plain.text);
    try testing.expectEqual(@as(u16, 3), plain.ssh_remotes);
    try testing.expectEqual(@as(u16, 0), plain.remotes_rewritten);
    try testing.expectEqual(@as(u16, 4), plain.credentials_removed);
    try testing.expect(std.mem.indexOf(u8, plain.text, "git@github.com:owner/repo.git ; the main one") != null);
    for ([_][]const u8{ "tok3n", "c2VjcmV0", "helper", "tok@" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, plain.text, secret) == null);
    }
    try testing.expect(std.mem.indexOf(u8, plain.text, "url = https://github.com/owner/repo.git") != null);
    try testing.expect(std.mem.indexOf(u8, plain.text, "[url \"https://ghe.example/\"]") != null);

    const rewritten = try scan(gpa, text, .{ .https_remotes = true });
    defer gpa.free(rewritten.text);
    try testing.expectEqual(@as(u16, 3), rewritten.ssh_remotes);
    try testing.expectEqual(@as(u16, 2), rewritten.remotes_rewritten);
    try testing.expect(std.mem.indexOf(u8, rewritten.text, "url = https://github.com/owner/repo.git\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten.text, "pushurl = https://github.com/owner/repo.git\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten.text, "url = ssh://git@host:2222/owner/repo") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten.text, "# a comment with git@host:x/y") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten.text, "fetch = +refs/heads/*:refs/remotes/origin/*") != null);

    // What is rewritten reads back as Git reads it.
    const back = (try find(gpa, "[core]\n\texcludesFile = \"~/my ignore\" # x\n", "core", "excludesfile")).?;
    defer gpa.free(back);
    try testing.expectEqualStrings("~/my ignore", back);
}

test "credentials go from every URL scheme, schemeless proxies, mail passwords and a config led by a byte order mark" {
    const gpa = testing.allocator;
    const text = "\xEF\xBB\xBF[http]\n" ++
        "\textraheader = AUTH-BOM\n" ++
        "\tproxy = socks5://u:SOCKS5@p:1080\n" ++
        "[remote \"a\"]\n" ++
        "\turl = ssh://git:SSHPW@host/x\n" ++
        "\tproxy = socks5h://u:SOCKSH@p:1080\n" ++
        "[remote \"b\"]\n" ++
        "\turl = git://u:GITPW@host/x\n" ++
        "\tpushurl = ftp://u:FTPPW@host/x\n" ++
        "\tproxy = u:REMOTEPROXY@proxy:3128\n" ++
        "[https]\n" ++
        "\tproxy = u:SCHEMELESS@proxy:3128\n" ++
        "[http \"https://example.com/\"]\n" ++
        "\tproxy = \"u:URLPROXY@proxy:3128\"\n" ++
        "[url \"foo+bar://u:CUSTOM@h/\"]\n" ++
        "\tinsteadOf = x:\n" ++
        "[sendemail]\n" ++
        "\tsmtpUser = keep-user\n" ++
        "\tsmtpPass = SMTPPW\n" ++
        "[sendemail \"work\"]\n" ++
        "\tsmtppass = SMTPPW2\n" ++
        "[imap]\n" ++
        "\tuser = keep-imap\n" ++
        "\tpass = IMAPPW\n" ++
        "[remote \"kept\"]\n" ++
        "\turl = ssh://git@host/keep-user-only\n" ++
        "\tproxy = proxy:3128\n";
    const s = try scan(gpa, text, .{ .https_remotes = false });
    defer gpa.free(s.text);
    const secrets = [_][]const u8{ "AUTH-BOM", "SOCKS5", "SSHPW", "SOCKSH", "GITPW", "FTPPW", "REMOTEPROXY", "SCHEMELESS", "URLPROXY", "CUSTOM", "SMTPPW", "IMAPPW" };
    for (secrets) |secret| {
        if (std.mem.indexOf(u8, s.text, secret) != null) std.debug.print("{s} kept\n", .{secret});
        try testing.expect(std.mem.indexOf(u8, s.text, secret) == null);
    }
    try testing.expectEqual(@as(u16, 13), s.credentials_removed);
    try testing.expect(std.mem.startsWith(u8, s.text, "\xEF\xBB\xBF[http]\n"));
    for ([_][]const u8{
        "proxy = socks5://p:1080\n",
        "url = ssh://git@host/x\n",
        "proxy = socks5h://p:1080\n",
        "url = git://host/x\n",
        "pushurl = ftp://host/x\n",
        "proxy = proxy:3128\n",
        "[url \"foo+bar://h/\"]",
        "smtpUser = keep-user\n",
        "user = keep-imap\n",
        "url = ssh://git@host/keep-user-only\n",
    }) |kept| {
        if (std.mem.indexOf(u8, s.text, kept) == null) std.debug.print("{s} missing\n", .{kept});
        try testing.expect(std.mem.indexOf(u8, s.text, kept) != null);
    }
    // A user alone is no credential in an SSH URL: the remote is sent as it is.
    try testing.expectEqual(@as(u16, 2), s.ssh_remotes);
    // Git reads a value past the mark as it reads one without it.
    const found = (try find(gpa, "\xEF\xBB\xBF[core]\n\texcludesFile = /x\n", "core", "excludesfile")).?;
    defer gpa.free(found);
    try testing.expectEqualStrings("/x", found);
}

test "a config with nothing to change is sent byte for byte" {
    const gpa = testing.allocator;
    const text = "[core]\n\trepositoryformatversion = 0\n[remote \"o\"]\n\turl = https://github.com/a/b\n\tfetch = x\n[branch \"main\"] remote = o\n";
    const s = try scan(gpa, text, .{ .https_remotes = true });
    defer gpa.free(s.text);
    try testing.expectEqualStrings(text, s.text);
}

test "a credential goes wherever a value holds a URL, and from the older header of a section and its subsection" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, out: []const u8, removed: u16, https: bool = false }{
        .{ .in = "[remote \"origin\"]\n\turl = gcrypt::https://alice:TOKEN@github.com/a/b.git\n", .out = "[remote \"origin\"]\n\turl = gcrypt::https://github.com/a/b.git\n", .removed = 1 },
        .{ .in = "[remote \"hg\"]\n\turl = hg::https://alice:PASS@hg.example.com/repo\n", .out = "[remote \"hg\"]\n\turl = hg::https://hg.example.com/repo\n", .removed = 1 },
        .{ .in = "[alias]\n\tdeploy = push https://x-access-token:TOKEN@github.com/a/b.git main\n", .out = "[alias]\n\tdeploy = push https://github.com/a/b.git main\n", .removed = 1 },
        .{ .in = "[sendemail.work]\n\tsmtppass = PASS\n\tsmtpuser = me\n", .out = "[sendemail.work]\n\tsmtpuser = me\n", .removed = 1 },
        // Every section whose credentials go, by its older header too.
        .{ .in = "[credential.work]\n\thelper = store\n[remote.origin]\n\tproxy = u:PASS@proxy:3128\n", .out = "[credential.work]\n[remote.origin]\n\tproxy = proxy:3128\n", .removed = 2 },
        // Each URL of a value, each counted, whatever quotes it.
        .{ .in = "[alias]\n\tboth = \"!git push 'https://a:T1@h1/x' && git push \\\"https://b:T2@h2\\\" main\"\n", .out = "[alias]\n\tboth = \"!git push 'https://h1/x' && git push \\\"https://h2\\\" main\"\n", .removed = 2 },
        .{ .in = "[url \"gcrypt::https://tok@h/\"]\n\tinsteadOf = x:\n", .out = "[url \"gcrypt::https://h/\"]\n\tinsteadOf = x:\n", .removed = 1 },
        // An SSH URL keeps its user, which is no secret, and loses its password.
        .{ .in = "[remote \"g\"]\n\turl = gcrypt::ssh://git:PASS@h/x\n", .out = "[remote \"g\"]\n\turl = gcrypt::ssh://git@h/x\n", .removed = 1 },
        // A password that goes with the rewriting of its remote is a credential removed.
        .{ .in = "[remote \"s\"]\n\turl = ssh://git:PASS@h/x\n", .out = "[remote \"s\"]\n\turl = https://h/x\n", .removed = 1, .https = true },
    };
    for (cases) |cs| {
        errdefer std.debug.print("config: {s}\n", .{cs.in});
        const s = try scan(gpa, cs.in, .{ .https_remotes = cs.https });
        defer gpa.free(s.text);
        try testing.expectEqualStrings(cs.out, s.text);
        try testing.expectEqual(cs.removed, s.credentials_removed);
    }
    // What is no credential is sent as it was written, though it holds a URL and an `@`.
    const kept =
        "[alias]\n" ++
        "\tup = push https://github.com main@{u}\n" ++
        "\tsync = \"!git fetch 'https://h' \\\"$1@{0}\\\"\"\n" ++
        "\tmail = !echo https://h/x me@example.com\n" ++
        "[remote \"g\"]\n" ++
        "\turl = gcrypt::ssh://git@h/x\n" ++
        "\turl = gcrypt::git@h:x\n" ++
        "[url \"https://h/a@b/\"]\n" ++
        "\tinsteadOf = \"at://\"\n" ++
        "[http.work]\n" ++
        "\tproxy = proxy:3128\n";
    const s = try scan(gpa, kept, .{ .https_remotes = false });
    defer gpa.free(s.text);
    try testing.expectEqualStrings(kept, s.text);
    try testing.expectEqual(@as(u16, 0), s.credentials_removed);
}

test "a key named as a secret goes from any section, and so do the credentials of comments and of lines that do not read" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, out: []const u8, removed: u16, https: bool = false }{
        .{ .in = "[github]\n\ttoken = S1\n\tuser = me\n", .out = "[github]\n\tuser = me\n", .removed = 1 },
        .{ .in = "[auth]\n\tpassword = S1\n", .out = "[auth]\n", .removed = 1 },
        .{ .in = "[x \"y\"]\n\tpass = \"S1 \\\n S2\"\n[foo]\n\tSECRET = S3\n", .out = "[x \"y\"]\n[foo]\n", .removed = 2 },
        .{ .in = "[gitlab] Token = S1\n\tuser = me\n", .out = "[gitlab] \n\tuser = me\n", .removed = 1 },
        // A line in a comment, a comment after a value, a header or a key alone.
        .{ .in = "[a]\n# url = https://me:S1@h/x\n\t; see ssh://git:S2@h/x too\n", .out = "[a]\n# url = https://h/x\n\t; see ssh://git@h/x too\n", .removed = 2 },
        .{ .in = "#token=S1\n; Password = S1 S2\r\n# GITHUB_TOKEN: S3\n# old accessToken=S4\n", .out = "#token=\n; Password =\r\n# GITHUB_TOKEN:\n# old accessToken=\n", .removed = 4 },
        .{ .in = "[a] # pass = S1\n\tb = c ; use ghp_S10123456789abcdefghij here\n\td ; secret=S2\n", .out = "[a] # pass =\n\tb = c ; use  here\n\td ; secret=\n", .removed = 3 },
        .{ .in = "#\textraheader = AUTHORIZATION: basic S1\n", .out = "#\textraheader =\n", .removed = 1 },
        .{ .in = "# token=S1 password=S2", .out = "# token=", .removed = 2 },
        // The comment of a remote that is rewritten goes with its line, its credential counted.
        .{ .in = "[remote \"o\"]\n\turl = git@h:a/b # was https://S1@h/a\n", .out = "[remote \"o\"]\n\turl = https://h/a/b\n", .removed = 1, .https = true },
        // A quote that never ends, and a header that does.
        .{ .in = "[a]\n\tpassword = \"S1\n[b\ntoken = S2\\q\n[c] secret = \"S3\n", .out = "[a]\n\tpassword =\n[b\ntoken =\n[c] secret =\n", .removed = 3 },
        // Compound secret key names and known key shapes inside ordinary values (such as aliases).
        .{ .in = "[hub]\n\toauthtoken = S1\n[github]\n\toauth-token = S2\n[gitlab]\n\taccesstoken = S3\n[bitbucket]\n\tapppassword = S4\n[x]\n\tapikey = sk-ant-api03-0123456789abcdefghij\n\tauthToken = ghp_0123456789abcdefghij\n[alias]\n\tci = \"!curl -H \\\"Authorization: Bearer ghp_0123456789abcdefghij\\\" https://api.example\"\n", .out = "[hub]\n[github]\n[gitlab]\n[bitbucket]\n[x]\n[alias]\n\tci = \"!curl -H \\\"Authorization: Bearer \\\" https://api.example\"\n", .removed = 7 },
    };
    for (cases) |cs| {
        errdefer std.debug.print("config: {s}\n", .{cs.in});
        const s = try scan(gpa, cs.in, .{ .https_remotes = cs.https });
        defer gpa.free(s.text);
        try testing.expectEqualStrings(cs.out, s.text);
        try testing.expectEqual(cs.removed, s.credentials_removed);
    }
    // What only looks like one stays as it was written.
    const kept =
        "# a token is asked for: see https://h/x or me@h, not https://h (ask me@h)\n" ++
        "; compass = north, bypass=yes, tokens = 3, password =\n" ++
        "# ghp_ and sk-learn-is-a-name-of-many-words and task-0123456789abcdefghij\n" ++
        "[token \"password\"] ; git@h:x/y\n" ++
        "\ttokens = 3 # the most\n" ++
        "\tpassphrase\n" ++
        "[remote \"origin\"]\n" ++
        "\turl = https://github.com/acme/pypi-mirror-sync-service2.git\n" ++
        "[branch \"main\"]\n" ++
        "\tmerge = refs/heads/npm_upgrade_to_v10_packages\n" ++
        "[init]\n" ++
        "\tdefaultBranch = hf_transformers_upgrade_4_40\n" ++
        "[submodule \"cache\"]\n" ++
        "\turl = https://github.com/acme/hf_hub_download_cache_v2\n";
    const s = try scan(gpa, kept, .{ .https_remotes = true });
    defer gpa.free(s.text);
    try testing.expectEqualStrings(kept, s.text);
    try testing.expectEqual(@as(u16, 0), s.credentials_removed);

    const ssh_npm = "[remote \"origin\"]\n\turl = git@github.com:acme/npm_package_builder_v2_tools.git\n";
    const ssh_rewritten = try scan(gpa, ssh_npm, .{ .https_remotes = true });
    defer gpa.free(ssh_rewritten.text);
    try testing.expectEqualStrings("[remote \"origin\"]\n\turl = https://github.com/acme/npm_package_builder_v2_tools.git\n", ssh_rewritten.text);
    try testing.expectEqual(@as(u16, 0), ssh_rewritten.credentials_removed);
}
