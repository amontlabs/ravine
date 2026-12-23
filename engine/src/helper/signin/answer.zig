//! What the browser on the Mac is answered once a callback went to the computer.
//!
//! The computer's reply is hostile bytes, and the address the browser asked is the Mac's own
//! loopback: a page served there runs as `http://localhost:<port>`, the same site as every service
//! of the Mac, its cookies are sent to all of them and its cache rule outlives the sign-in. So no
//! byte of the reply is passed on. `ReplyReader` reads from it whether the program took the
//! callback, and the browser gets one of the pages below, each whole in itself: no script, no
//! address, never kept, and a policy that allows its own style and nothing else.
//!
//! A redirect is not followed either, wherever it leads. Its address is the computer's choice: it
//! could carry data out of a computer that has no network, or lead to a page made to be taken for
//! the provider's.

const std = @import("std");
const http = @import("listener.zig");

/// What the computer's reply says of the callback.
pub const Answer = enum {
    /// The program took it: a status of 200 to 399, so a redirect too. It says nothing of whether
    /// the sign-in then succeeded, which the program learns from its provider.
    received,
    /// The program answered with an error: a status of 400 or more.
    refused,
    /// No reply, or one with no status that can be read.
    unclear,
};

/// Bytes held of a reply: the most an interim head, or the line of the status, may take.
pub const head_max = 16 * 1024;

/// Reads a reply as it comes, up to what tells the answer.
pub const ReplyReader = struct {
    buf: [head_max]u8 = undefined,
    len: usize = 0,

    /// Takes the next bytes of the reply. Returns the answer once they tell it, and null while
    /// they do not.
    pub fn take(self: *ReplyReader, bytes: []const u8) ?Answer {
        var rest = bytes;
        while (true) {
            const part = rest[0..@min(rest.len, self.buf.len - self.len)];
            @memcpy(self.buf[self.len..][0..part.len], part);
            self.len += part.len;
            rest = rest[part.len..];
            if (self.read()) |answer| return answer;
            if (self.len == self.buf.len) return self.end();
            if (rest.len == 0) return null;
        }
    }

    /// The answer of a reply that ended, or that fills the reader before it tells one.
    pub fn end(self: *const ReplyReader) Answer {
        const line_end = std.mem.indexOfScalar(u8, self.buf[0..self.len], '\n') orelse return .unclear;
        const status = statusOf(self.buf[0..line_end]) orelse return .unclear;
        return ofStatus(status);
    }

    /// Clears every byte read: dropping an interim head leaves some behind what is held.
    pub fn wipe(self: *ReplyReader) void {
        std.crypto.secureZero(u8, &self.buf);
        self.len = 0;
    }

    /// Reads what is held, dropping each interim (`1xx`) head in front of the reply's own.
    fn read(self: *ReplyReader) ?Answer {
        while (true) {
            const held = self.buf[0..self.len];
            const line_end = std.mem.indexOfScalar(u8, held, '\n') orelse return null;
            const status = statusOf(held[0..line_end]) orelse return .unclear;
            switch (status) {
                // A protocol the browser did not ask for.
                101 => return .unclear,
                100, 102...199 => {
                    const head_end = headEnd(held) orelse return null;
                    std.mem.copyForwards(u8, self.buf[0..], held[head_end..]);
                    self.len -= head_end;
                },
                else => return ofStatus(status),
            }
        }
    }
};

fn ofStatus(status: u16) Answer {
    return switch (status) {
        200...399 => .received,
        400...599 => .refused,
        else => .unclear,
    };
}

/// The status of `HTTP/1.x NNN`, with or without a reason behind it.
fn statusOf(raw: []const u8) ?u16 {
    const line = std.mem.trimEnd(u8, raw, "\r");
    const before = "HTTP/1.";
    if (line.len < before.len + 5 or !std.mem.startsWith(u8, line, before)) return null;
    if (line[before.len] != '0' and line[before.len] != '1') return null;
    if (line[before.len + 1] != ' ') return null;
    if (line.len > before.len + 5 and line[before.len + 5] != ' ') return null;
    return http.parseHttpDecimal(u16, line[before.len + 2 ..][0..3]);
}

/// Where a head ends, after its empty line. Lines may end in a bare line feed, as a browser reads
/// them too.
fn headEnd(bytes: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, from, '\n')) |at| {
        const line = std.mem.trimEnd(u8, bytes[from..at], "\r");
        if (line.len == 0) return at + 1;
        from = at + 1;
    }
    return null;
}

pub const received_page = page(
    "200 OK",
    "Your sign-in reached the computer",
    "The program that asked for it in Ravine has it now, and shows whether you are signed in.",
);
pub const refused_page = page(
    "502 Bad Gateway",
    "The program did not accept this sign-in",
    "The program that asked for it in Ravine answered with an error. Look there for the reason, then start the sign-in again.",
);
pub const unclear_page = page(
    "502 Bad Gateway",
    "No clear answer from the program",
    "Ravine cannot tell whether the program that asked for this sign-in got it. Look there: if you are not signed in, start the sign-in again.",
);

const style = "body{color-scheme:light dark;font:16px/1.5 system-ui,sans-serif;max-width:34rem;margin:20vh auto 0;padding:0 1.5rem}h1{font-size:1.375rem;line-height:1.3;margin:0 0 .75rem}p{margin:0 0 .75rem}";

fn page(comptime status: []const u8, comptime title: []const u8, comptime text: []const u8) []const u8 {
    comptime {
        const body = "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>" ++
            title ++ "</title><style>" ++ style ++ "</style></head><body><h1>" ++ title ++ "</h1><p>" ++ text ++
            "</p><p>You can close this tab.</p></body></html>\n";
        return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: text/html; charset=utf-8\r\n" ++
            "Content-Security-Policy: default-src 'none'; style-src 'sha256-{s}'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n" ++
            "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\n" ++
            "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, style_hash, body.len, body });
    }
}

/// The style's SHA-256 in base64, by which the policy allows it and no other.
const style_hash = blk: {
    @setEvalBranchQuota(200_000);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(style, &digest, .{});
    var text: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&text, &digest);
    const hash = text;
    break :blk hash;
};

test {
    _ = @import("answer_test.zig");
}
