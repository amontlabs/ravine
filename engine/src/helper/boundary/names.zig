//! The name of a host as rules see it: lower case, without the final dot that says a name is
//! whole. `Example.com.` and `example.com` are one host, whether a TLS hello or a proxy request
//! names it. Every name a program gives for a connection is read here before it is compared with
//! a rule, a list or another name. A request's `Host` is held to more: a server may take one with
//! a final dot for another site, so `http1.zig` refuses it.

const std = @import("std");
const mint = @import("mint.zig");

/// The longest name of a host, without its final dot.
pub const name_max = 253;

fn withoutDot(name: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
}

/// `name` as rules see it, in `buf`. Null when it can be the name of no host.
pub fn asRulesSee(name: []const u8, buf: *[name_max]u8) ?[]const u8 {
    const plain = withoutDot(name);
    if (!mint.isHostName(plain)) return null;
    return std.ascii.lowerString(buf[0..plain.len], plain);
}

/// Whether `a` and `b` name one host.
pub fn same(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(withoutDot(a), withoutDot(b));
}

test "a name is read in lower case and without its final dot, and what names no host is none" {
    const t = std.testing;
    var buf: [name_max]u8 = undefined;
    for ([_][]const u8{ "example.com", "Example.COM", "example.com.", "EXAMPLE.com." }) |name| {
        try t.expectEqualStrings("example.com", asRulesSee(name, &buf).?);
        try t.expect(same(name, "example.com") and same("example.com.", name));
    }
    for ([_][]const u8{ "", ".", "..", "example.com..", ".example.com", "example..com", "exa mple.com", "example.com/" }) |name| {
        try t.expectEqual(@as(?[]const u8, null), asRulesSee(name, &buf));
    }
    // As long as a name goes, with its dot.
    var long: [name_max + 1]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else '.';
    try t.expectEqualStrings(long[0..name_max], asRulesSee(&long, &buf).?);
    long[name_max] = 'a';
    try t.expectEqual(@as(?[]const u8, null), asRulesSee(&long, &buf));
    try t.expect(!same("example.com", "example.org") and !same("example.com..", "example.com"));
}
