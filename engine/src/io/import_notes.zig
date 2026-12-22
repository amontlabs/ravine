//! What the walk of an import has to say beside its summary. The driver leaves it in the computer's
//! folder, under the import's operation, and the program that waited for the import reads it there:
//! the summary itself has a fixed form that every build reads. A program on another machine than
//! the engine's finds none.
//!
//! Each kind of note has a file of its own, so that a program reads only those it knows.

const std = @import("std");
const api = @import("engine").api;
const sys = @import("sys.zig");

/// What the name of a note's file ends with, after the operation.
pub const Kind = enum {
    /// Which file stopped the walk, or which folder it went on without, and why, in words.
    why,
    /// Git ignores the folder that was chosen. The file being there says it.
    ignored,
};

/// The most bytes of the words of one import.
pub const max = 8 * 1024;

/// Said of a folder that Git ignores as a whole, and that was sent.
pub const folder_ignored = "Git ignores this folder. It was copied because you chose it.";

pub const Notes = struct {
    /// Git ignores the folder that was copied.
    ignored: bool,
    /// Those of `Kind.why`, empty when there are none.
    words: []u8,

    pub fn deinit(n: Notes, gpa: std.mem.Allocator) void {
        gpa.free(n.words);
    }
};

/// The notes that the engine at `data` keeps of the import `line` tells of.
pub fn read(gpa: std.mem.Allocator, data: []const u8, line: *const api.FilesImported) error{OutOfMemory}!Notes {
    var buf: sys.PathBuf = undefined;
    const ignored = switch (line.outcome) {
        .done => if (pathOf(&buf, data, line, .ignored)) |path| (if (sys.stat(path)) |_| true else |_| false) else false,
        // Nothing was copied.
        .failed => false,
    };
    const path = pathOf(&buf, data, line, .why) orelse return .{ .ignored = ignored, .words = &.{} };
    const words: []u8 = sys.readFileAlloc(gpa, path, max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed, error.TooLarge => &.{},
    };
    return .{ .ignored = ignored, .words = words };
}

fn pathOf(buf: *sys.PathBuf, data: []const u8, line: *const api.FilesImported, kind: Kind) ?[:0]const u8 {
    return sys.pathZ(buf, "{s}/computers/c-{x:0>16}/imports/{x:0>16}.{s}", .{ data, @backingInt(line.computer), @backingInt(line.op), @tagName(kind) }) catch null;
}
