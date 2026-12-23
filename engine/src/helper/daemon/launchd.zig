//! Each helper is a launchd job of the user's GUI domain, one label per computer
//! (`computers-linux-main-on-a-mac`, rules 7, 11, 12 and 13, A7):
//!
//! - `RunAtLoad`: launchd starts the helper once the job is bootstrapped;
//! - no `KeepAlive`: a helper that ends is never started again by launchd, so a generation runs
//!   at most once;
//! - `AbandonProcessGroup` false, written out: when the helper ends, launchd ends every process
//!   left in its process group. gvproxy stays in that group (no `setsid`), so it ends with its
//!   helper. The engine's and the recorder's jobs set it true; helper jobs must not copy them.
//!
//! The label holds the tag of the engine's data folder and the computer's id: each folder counts its
//! computers from 1, and a user may run an engine over each of several. The engine proves a helper gone by its lock, never by `bootout` returning, and bootstraps a job only when
//! `launchctl print` finds none of that label. A kill goes to the job by its label
//! (`launchctl kill`), never to a pid that may have been given to another process since.

const std = @import("std");
const lease = @import("lease.zig");

/// Every helper's label starts with this; the data folder's tag and the computer's id follow, each as
/// 16 hex digits, with a `.` between.
pub const label_prefix = "com.amontlabs.ravine.helper.";
pub const label_len = label_prefix.len + 16 + 1 + 16;

/// The label of the job of the helper of computer `id` of data folder `folder`.
pub fn label(buf: *[label_len]u8, folder: u64, id: u64) []const u8 {
    buf[0..label_prefix.len].* = label_prefix.*;
    lease.hex16(buf[label_prefix.len..][0..16], folder);
    buf[label_prefix.len + 16] = '.';
    lease.hex16(buf[label_prefix.len + 17 ..][0..16], id);
    return buf;
}

pub const Job = struct {
    /// The data folder's tag and the computer's id, which name the label.
    folder: u64,
    computer: u64,
    /// The helper program and its arguments, the program first.
    argv: []const []const u8,
    /// Where the helper's standard output and error go: its own log, never the engine's.
    log_path: []const u8,
};

pub const PlistError = error{ NoProgram, BadText, WriteFailed };

/// Writes the job's property list.
pub fn plist(w: *std.Io.Writer, job: Job) PlistError!void {
    if (job.argv.len == 0) return error.NoProgram;
    var buf: [label_len]u8 = undefined;
    const l = label(&buf, job.folder, job.computer);
    try out(w, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
        "<plist version=\"1.0\">\n<dict>\n\t<key>Label</key>\n\t<string>");
    try text(w, l);
    try out(w, "</string>\n\t<key>ProgramArguments</key>\n\t<array>\n");
    for (job.argv) |a| {
        try out(w, "\t\t<string>");
        try text(w, a);
        try out(w, "</string>\n");
    }
    try out(w, "\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n\t<key>KeepAlive</key>\n\t<false/>\n");
    // Left false on purpose, and written so that no default can change it: launchd ends gvproxy
    // with its helper.
    try out(w, "\t<key>AbandonProcessGroup</key>\n\t<false/>\n");
    try out(w, "\t<key>StandardOutPath</key>\n\t<string>");
    try text(w, job.log_path);
    try out(w, "</string>\n\t<key>StandardErrorPath</key>\n\t<string>");
    try text(w, job.log_path);
    try out(w, "</string>\n</dict>\n</plist>\n");
}

fn out(w: *std.Io.Writer, s: []const u8) PlistError!void {
    w.writeAll(s) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
}

/// Writes `s` as XML text. Text that is not UTF-8, or holds a control character, has no place
/// in a plist's string and is refused before any of it is written.
fn text(w: *std.Io.Writer, s: []const u8) PlistError!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.BadText;
    for (s) |b| {
        switch (b) {
            '&' => try out(w, "&amp;"),
            '<' => try out(w, "&lt;"),
            '>' => try out(w, "&gt;"),
            '"' => try out(w, "&quot;"),
            0...0x1f, 0x7f => return error.BadText,
            else => try out(w, &.{b}),
        }
    }
}

/// The launchctl program.
pub const launchctl = "/bin/launchctl";

/// `gui/<uid>`, the domain of the user's jobs.
pub fn domain(buf: []u8, uid: u32) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "gui/{d}", .{uid});
}

/// `gui/<uid>/<label>`, the service of computer `id` of data folder `folder`.
pub fn service(buf: []u8, uid: u32, folder: u64, id: u64) error{NoSpaceLeft}![]const u8 {
    var lb: [label_len]u8 = undefined;
    return std.fmt.bufPrint(buf, "gui/{d}/{s}", .{ uid, label(&lb, folder, id) });
}

/// What the engine asks launchctl, each with its arguments after the program.
pub const Command = enum {
    /// Loads the job from its plist: launchd starts the helper (`RunAtLoad`). Only when `print`
    /// finds no job of the label, and only once the lease naming the new generation is flushed.
    bootstrap,
    /// Unloads the job, ending its process group. Never proof that the helper is gone.
    bootout,
    /// Whether launchd still knows the job: exit 0 when it does.
    print,
    /// SIGKILL to the job's process, by its label: only for a helper wanted gone, once its
    /// deadline passed.
    kill,
};

/// The arguments of `cmd` for computer `id` of data folder `folder`: `argv` gets the program and its
/// arguments, built in `buf`.
pub fn argvOf(cmd: Command, uid: u32, folder: u64, id: u64, plist_path: []const u8, buf: []u8, argv: *[5][]const u8) error{NoSpaceLeft}![]const []const u8 {
    argv[0] = launchctl;
    switch (cmd) {
        .bootstrap => {
            argv[1] = "bootstrap";
            argv[2] = try domain(buf, uid);
            argv[3] = plist_path;
            return argv[0..4];
        },
        .bootout => {
            argv[1] = "bootout";
            argv[2] = try service(buf, uid, folder, id);
            return argv[0..3];
        },
        .print => {
            argv[1] = "print";
            argv[2] = try service(buf, uid, folder, id);
            return argv[0..3];
        },
        .kill => {
            argv[1] = "kill";
            argv[2] = "SIGKILL";
            argv[3] = try service(buf, uid, folder, id);
            return argv[0..4];
        },
    }
}

/// What `launchctl print`'s exit status says of the job: found on 0, gone on 113 (launchd's
/// "could not find service"), and unknown otherwise, which proves nothing.
pub const Found = enum { found, gone, unknown };

pub fn foundOf(exit_status: u8) Found {
    return switch (exit_status) {
        0 => .found,
        113 => .gone,
        else => .unknown,
    };
}

const testing = std.testing;

test "a helper's plist runs at load, is never kept alive, and keeps its process group" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try plist(&w, .{ .folder = 0xf0, .computer = 0xabc, .argv = &.{ "/Applications/Ravine.app/Contents/MacOS/ravine-helper", "--computer", "a&b<c>" }, .log_path = "/x/helper.log" });
    const p = w.buffered();
    try testing.expect(std.mem.indexOf(u8, p, "<key>Label</key>\n\t<string>com.amontlabs.ravine.helper.00000000000000f0.0000000000000abc</string>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>RunAtLoad</key>\n\t<true/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>KeepAlive</key>\n\t<false/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>AbandonProcessGroup</key>\n\t<false/>") != null);
    try testing.expect(std.mem.indexOf(u8, p, "<key>AbandonProcessGroup</key>\n\t<true/>") == null);
    try testing.expect(std.mem.indexOf(u8, p, "a&amp;b&lt;c&gt;") != null);
    var w2: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w2, .{ .folder = 0xf0, .computer = 1, .argv = &.{"a\nb"}, .log_path = "l" }));
    try testing.expectError(error.NoProgram, plist(&w2, .{ .folder = 0xf0, .computer = 1, .argv = &.{}, .log_path = "l" }));
}

test "a label names one computer of one data folder" {
    var buf: [label_len]u8 = undefined;
    const l = label(&buf, 0xdead_beef_0000_0001, 7);
    try testing.expectEqualStrings("com.amontlabs.ravine.helper.deadbeef00000001.0000000000000007", l);
    var other: [label_len]u8 = undefined;
    try testing.expect(!std.mem.eql(u8, l, label(&other, 0xdead_beef_0000_0001, 8)));
    try testing.expect(!std.mem.eql(u8, l, label(&other, 0xdead_beef_0000_0002, 7)));
}

test "launchctl is asked by label, and a kill names the job, never a pid" {
    var buf: [96]u8 = undefined;
    var argv: [5][]const u8 = undefined;
    const kill = try argvOf(.kill, 501, 0xf0, 7, "", &buf, &argv);
    try testing.expectEqual(@as(usize, 4), kill.len);
    try testing.expectEqualStrings("SIGKILL", kill[2]);
    try testing.expectEqualStrings("gui/501/com.amontlabs.ravine.helper.00000000000000f0.0000000000000007", kill[3]);
    var buf2: [64]u8 = undefined;
    var argv2: [5][]const u8 = undefined;
    const boot = try argvOf(.bootstrap, 501, 0xf0, 7, "/p.plist", &buf2, &argv2);
    try testing.expectEqualStrings("gui/501", boot[2]);
    try testing.expectEqualStrings("/p.plist", boot[3]);
    try testing.expect(foundOf(0) == .found);
    try testing.expect(foundOf(113) == .gone);
    try testing.expect(foundOf(1) == .unknown);
}

test "text that is not UTF-8 is refused before it reaches a plist" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w, .{ .folder = 0xf0, .computer = 1, .argv = &.{"/a\xff\xfe"}, .log_path = "l" }));
    var w2: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.BadText, plist(&w2, .{ .folder = 0xf0, .computer = 1, .argv = &.{"/a"}, .log_path = "\xc0\xaf" }));
    var w3: std.Io.Writer = .fixed(&buf);
    try plist(&w3, .{ .folder = 0xf0, .computer = 1, .argv = &.{"/Users/é/ravine-helper"}, .log_path = "l" });
}
