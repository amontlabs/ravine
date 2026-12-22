//! What the walk of an import has to say beside its summary. The driver leaves it in the computer's
//! folder, under the import's operation, and the program that waited for the import reads it there:
//! the summary itself has a fixed form that every build reads. A program on another machine than
//! the engine's finds none.

const std = @import("std");
const api = @import("engine").api;
const sys = @import("sys.zig");

/// The most bytes of the notes of one import.
pub const max = 8 * 1024;

/// Said of a folder that Git ignores as a whole, and that was sent.
pub const folder_ignored = "Git ignores this folder. It was copied because you chose it.";

pub const Notes = struct {
    /// Git ignores the folder that was chosen.
    ignored: bool = false,
    /// The rest, in words: which file stopped the walk, or which folder it went on without; empty
    /// when there is none.
    words: []const u8 = "",

    /// The notes as they are kept: the sentence on a line of its own, then the words.
    pub fn write(n: Notes, buf: *[max]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for ([_][]const u8{ if (n.ignored) folder_ignored ++ "\n" else "", n.words }) |part| w.writeAll(part) catch |err| switch (err) {
            // What fits is what is said.
            error.WriteFailed => {},
        };
        return w.buffered();
    }

    pub fn parse(text: []const u8) Notes {
        if (!std.mem.startsWith(u8, text, folder_ignored)) return .{ .words = text };
        return .{ .ignored = true, .words = std.mem.trimStart(u8, text[folder_ignored.len..], "\n") };
    }
};

/// The notes as they were read: `notes` points into `text`.
pub const Kept = struct {
    text: []u8,
    notes: Notes,

    pub fn deinit(k: Kept, gpa: std.mem.Allocator) void {
        gpa.free(k.text);
    }
};

/// The notes that the engine at `data` keeps of the import `line` tells of; null when it left none.
pub fn read(gpa: std.mem.Allocator, data: []const u8, line: *const api.FilesImported) error{OutOfMemory}!?Kept {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/computers/c-{x:0>16}/imports/{x:0>16}.why", .{ data, @backingInt(line.computer), @backingInt(line.op) }) catch return null;
    const text = sys.readFileAlloc(gpa, path, max) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.ReadFailed, error.TooLarge => null,
    };
    var notes: Notes = .parse(text);
    switch (line.outcome) {
        .done => {},
        // Nothing was copied.
        .failed => notes.ignored = false,
    }
    return .{ .text = text, .notes = notes };
}

test "the notes of an import read back as they were written, and what an older build left is words" {
    var buf: [max]u8 = undefined;
    for ([_]Notes{ .{}, .{ .ignored = true }, .{ .words = "Line 3 of a names b." }, .{ .ignored = true, .words = "Ravine could not open /a\n/b." } }) |n| {
        const back: Notes = .parse(n.write(&buf));
        try std.testing.expectEqual(n.ignored, back.ignored);
        try std.testing.expectEqualStrings(n.words, back.words);
    }
    // More words than are kept are cut.
    const long: Notes = .{ .ignored = true, .words = &@as([max]u8, @splat('a')) };
    try std.testing.expectEqual(@as(usize, max), long.write(&buf).len);
}
