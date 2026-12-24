//! The name a window offers for a server before one is typed (`multi-host-fleet`).

const std = @import("std");
const io = @import("io");
const ssh = @import("ssh");

const hosts = io.hosts;

/// What follows a label that is no server's name by itself, as the refusal of one proposes.
const suffix = "-box";

/// The name to offer for the server reached at `target`, in `buf`: the first label of its address, as a
/// server's name is written (`devbox` for `me@devbox.tail.ts.net`), and `-box` after one that names this
/// machine or that domains end in. A server may be registered under it, unless it is empty: nothing in
/// the address makes a name.
pub fn inferName(buf: *[hosts.name_max]u8, target: []const u8) []const u8 {
    const given = std.mem.trim(u8, target, &std.ascii.whitespace);
    const address = given[if (std.mem.lastIndexOfScalar(u8, given, '@')) |at| at + 1 else 0..];
    var len: usize = 0;
    for (address[0 .. std.mem.indexOfScalar(u8, address, '.') orelse address.len]) |byte| {
        // One character past ASCII is one `-`, which its first byte stands for.
        if (byte & 0xc0 == 0x80) continue;
        const c = std.ascii.toLower(byte);
        if (len == 0 and !std.ascii.isLower(c)) continue;
        if (len == buf.len) break;
        buf[len] = if (std.ascii.isAlphanumeric(c)) c else '-';
        len += 1;
    }
    const label = buf[0..len];
    if (len == 0 or (hosts.validName(label) and !ssh.shadowing.isDomainEnding(label))) return label;
    const kept = @min(len, buf.len - suffix.len);
    @memcpy(buf[kept..][0..suffix.len], suffix);
    return buf[0 .. kept + suffix.len];
}

test "the name offered for a server is one it may be registered under" {
    const longest: [hosts.name_max]u8 = @splat('a');
    var buf: [hosts.name_max]u8 = undefined;
    for ([_][2][]const u8{
        .{ "me@gpu-box.tail1234.ts.net", "gpu-box" },
        .{ "devbox", "devbox" },
        .{ " DevBox\n", "devbox" },
        .{ "123box.local", "box" },
        .{ "--My_Host.example", "my-host" },
        .{ "me@b\u{e9}ta", "b-ta" },
        .{ &longest ++ "b", &longest },
        // Domains end in it, or it names this machine.
        .{ "me@dev.example.com", "dev-box" },
        .{ "IO", "io-box" },
        .{ "local", "local-box" },
        .{ "me@localhost", "localhost-box" },
    }) |case| {
        const name = inferName(&buf, case[0]);
        try std.testing.expectEqualStrings(case[1], name);
        try std.testing.expect(hosts.validName(name) and !ssh.shadowing.isDomainEnding(name));
    }
    // Nothing in the address makes a name: an IP address, or no address.
    for ([_][]const u8{ "", "me@", "999", "me@10.0.0.7", "\u{e9}" }) |target| try std.testing.expectEqualStrings("", inferName(&buf, target));
}
