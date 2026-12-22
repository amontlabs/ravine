//! A private key a program writes on one line, to a fork's scrub (`scrub.zig`): the lines of its
//! PEM file with their ends escaped, as JSON, an .env file and source code hold it, escaped again in
//! a transcript, turned into spaces or lone carriage returns, or gone. `scrub_files.zig` finds the
//! keys of files whose lines end; here is where the body of one of these starts, and where the key
//! ends.

const std = @import("std");
const files = @import("scrub_files.zig");
const token_forms = @import("scrub_tokens.zig");

/// The most bytes read between a header and the body, and of the body to know it for one.
const look = 128;
/// The fewest characters of base64 that are a line of a key after the end of its header, and the
/// fewest that are one right behind it. A line of a PEM file has 64. Programs hold a header with
/// words after it.
const line_min = 24;
const joined_min = 40;
/// The fewest that are more of a key once it has started: its last line may have as few as four,
/// but its end line follows that one.
const more_min = 16;

const end_marker = "-----END ";
const tail = "PRIVATE KEY-----";

/// Where the body starts of the key whose header ends at `at`, or null when none follows.
pub fn bodyAfter(window: []const u8, at: usize) ?usize {
    const limit = @min(window.len, at + look);
    const gap = skip(window, at, limit);
    const body = gap.to;
    if (body > at) for (header_lines) |h| {
        if (std.mem.startsWith(u8, window[body..], h)) return body;
    };
    const to = runEnd(window, body, @min(window.len, body + look));
    const line = window[body..to];
    // What a page of a database cuts off after an escape is the start of a line all the same.
    if (gap.escaped and line.len >= 4 and to < window.len and isBinary(window[to..])) return body;
    if (line.len < @as(usize, if (body > at) line_min else joined_min)) return null;
    var kinds: struct { small: bool = false, capital: bool = false, digit: bool = false } = .{};
    for (line) |c| switch (c) {
        'a'...'z' => kinds.small = true,
        'A'...'Z' => kinds.capital = true,
        '0'...'9' => kinds.digit = true,
        else => {},
    };
    return if (kinds.small and kinds.capital and kinds.digit) body else null;
}

/// The lines a PEM file may hold before the body.
const header_lines = [_][]const u8{ "Proc-Type:", "DEK-Info:", "Comment:" };

pub const End = union(enum) {
    at: usize,
    /// The key fills the window and goes on, or the window ends with it: the caller goes on to its
    /// end line.
    past_window,
    /// The key goes on where the bytes after it do not say.
    lost,
};

/// Where the key ends whose body starts at `body`: after its end line, when no other key starts
/// before that; else where its body stops, as when a program kept only the start of a long text.
pub fn endOf(window: []const u8, body: usize) End {
    const near = window[0..@min(window.len, body + files.pem_max)];
    if (endLine(near, body)) |end| return .{ .at = end };
    var at = body;
    // Each turn goes past a line of the body, or past what stands between two.
    while (true) {
        for (header_lines) |h| {
            if (std.mem.startsWith(u8, near[at..], h)) at = std.mem.indexOfAnyPos(u8, near, at, "\\\r\n\"'") orelse near.len;
        }
        at = runEnd(near, at, near.len);
        if (at == near.len) return .past_window;
        if (isBinary(near[at..])) {
            // Zeros to the end of a block, or the few bytes between two pages of a database.
            if (std.mem.allEqual(u8, near[at..@min(near.len, at + 8)], 0)) return .{ .at = at };
            at = for (at + 1..@min(near.len, at + 16)) |next| {
                if (runEnd(near, next, near.len) - next >= more_min) break next;
            } else return .lost;
            continue;
        }
        const next = skip(near, at, near.len).to;
        const more = runEnd(near, next, near.len);
        const goes_on = more - next >= more_min or more == near.len or (more > next and isBinary(near[more..]));
        if (next == at or !goes_on) return .{ .at = at };
        at = next;
    }
}

/// The end of the first end line from `from`, when no key starts before it.
fn endLine(window: []const u8, from: usize) ?usize {
    const e = std.mem.indexOfPos(u8, window, from, end_marker) orelse return null;
    if (std.mem.indexOf(u8, window[from..e], "-----BEGIN ") != null) return null;
    const t = std.mem.indexOfPos(u8, window[0..@min(window.len, e + 80)], e, tail) orelse return null;
    return t + tail.len;
}

/// Whether the first byte of `b` is no text: no text's control, and no whole character of UTF-8.
fn isBinary(b: []const u8) bool {
    return switch (b[0]) {
        '\t', '\n', '\r', 0x20...0x7E => false,
        else => token_forms.wideChar(b) == 0,
    };
}

/// Where the characters of base64 from `at` stop, before `limit`: with a slash that JSON escapes,
/// and those an address writes with a percent.
fn runEnd(window: []const u8, at: usize, limit: usize) usize {
    var end = at;
    while (end < limit) {
        const rest = window[end..limit];
        switch (rest[0]) {
            'a'...'z', 'A'...'Z', '0'...'9', '+', '/', '=' => end += 1,
            '\\' => {
                const slash = std.mem.indexOfNone(u8, rest, "\\") orelse return end;
                if (rest[slash] != '/') return end;
                end += slash + 1;
            },
            '%' => {
                if (rest.len < 3 or std.mem.indexOf(u8, "2B2F3D2b2f3d", rest[1..3]) == null) return end;
                end += 3;
            },
            else => return end,
        }
    }
    return end;
}

/// Where what stands between two lines of a key ends, from `at` on: white space, ends of line
/// escaped once or more, and what source code puts between two texts it joins.
fn skip(window: []const u8, at: usize, limit: usize) struct { to: usize, escaped: bool } {
    var to = at;
    var escaped = false;
    while (to < limit) {
        const n = gapAt(window[to..limit]);
        if (n == 0) break;
        if (n > 1) escaped = true;
        to += n;
    }
    return .{ .to = to, .escaped = escaped };
}

fn gapAt(b: []const u8) usize {
    switch (b[0]) {
        ' ', '\t', '\r', '\n', '"', '\'', '`', '+', ',' => return 1,
        '\\' => {
            const n = std.mem.indexOfNone(u8, b, "\\") orelse return b.len;
            if (b[n] == 'n' or b[n] == 'r' or b[n] == 't') return n + 1;
            for ([_][]const u8{ "u000a", "u000A", "u000d", "u000D", "x0a", "x0A", "x0d", "x0D" }) |e| {
                if (std.mem.startsWith(u8, b[n..], e)) return n + e.len;
            }
            // Before an end of line or a quote, the backslashes alone.
            return if (std.mem.indexOfScalar(u8, "\r\n\"'", b[n]) != null) n else 0;
        },
        '%' => {
            for ([_][]const u8{ "%0A", "%0a", "%0D", "%0d", "%20" }) |e| if (std.mem.startsWith(u8, b, e)) return e.len;
            return 0;
        },
        '&' => {
            for ([_][]const u8{ "&#10;", "&#13;", "&#xA;", "&#xa;", "&#xD;", "&#xd;" }) |e| if (std.mem.startsWith(u8, b, e)) return e.len;
            return 0;
        },
        else => return 0,
    }
}
