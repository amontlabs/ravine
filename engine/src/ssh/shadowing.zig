//! Which new servers would have `ssh` reach one host in place of another. A computer `alice` of a
//! server `dev` is the entry `alice.dev`, and a computer `web` of this machine the entry `web`:
//! a server under the first name, or at the second address, is not registered. `ravine` and the
//! app both ask here.

const std = @import("std");
const sys = @import("io").sys;
const config = @import("config.zig");
const include = @import("include.zig");

pub const Shadowing = enum {
    /// The server's name is the ending of domains people reach over ssh.
    domain_ending,
    /// The server's address is the name of a computer of this machine.
    computer_here,
};

/// Endings of domains people reach over ssh. `local` and `localhost` are no server's name at all
/// (`hosts.validName`).
const domain_endings = [_][]const u8{
    "ai", "app", "biz", "cc", "cloud", "co", "com", "dev", "edu", "gg", "gov", "info", "internal", "io", "lan", "me", "net", "org", "sh", "tech", "tv", "xyz",
};

pub fn isDomainEnding(name: []const u8) bool {
    for (domain_endings) |ending| {
        if (std.mem.eql(u8, name, ending)) return true;
    }
    return false;
}

/// The host of an ssh target, without its user.
pub fn addressOf(target: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, target, '@')) |at| target[at + 1 ..] else target;
}

/// What a new server `name`, reached at `target`, would hide or be hidden by on the machine whose
/// data directory is `data`; null when nothing.
pub fn check(gpa: std.mem.Allocator, data: []const u8, name: []const u8, target: []const u8) error{OutOfMemory}!?Shadowing {
    if (isDomainEnding(name)) return .domain_ending;
    return if (try reachesComputerHere(gpa, data, addressOf(target))) .computer_here else null;
}

/// Whether `ssh <address>` reaches a computer of this machine: one of the entries the engine keeps
/// in the data directory has that name. The file is read, not the engine asked, so that a server is
/// registered while none runs. Entries that do not read name no computer.
fn reachesComputerHere(gpa: std.mem.Allocator, data: []const u8, address: []const u8) error{OutOfMemory}!bool {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/ssh/{s}", .{ std.mem.trimEnd(u8, data, "/"), include.local_conf_name }) catch |err| switch (err) {
        error.NameTooLong => return false,
    };
    const entries = sys.readFileAlloc(gpa, path, config.text_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed => return false,
    };
    defer gpa.free(entries);
    var lines = std.mem.splitScalar(u8, entries, '\n');
    while (lines.next()) |line| {
        // ssh compares a host with a pattern in any case.
        if (std.mem.startsWith(u8, line, "Host ") and std.ascii.eqlIgnoreCase(line["Host ".len..], address)) return true;
    }
    return false;
}
