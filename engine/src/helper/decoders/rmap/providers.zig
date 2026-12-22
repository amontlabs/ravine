//! The four model formats Ravine reads today, as reading maps: their readable text, shipped in the
//! extensions of their providers (`extensions/anthropic/messages.rvn`,
//! `extensions/openai/responses.rvn`, `extensions/openai/chat.rvn`, `extensions/google/gemini.rvn`)
//! and embedded from there by the build, compiled when they are loaded, and the route a request's
//! path takes to one of them. They are the only decoders of model calls: `decoders.Body` reads
//! every call with one (`../decoders.zig`), and `parity_test.zig` holds them to what the
//! hand-written decoders they replaced read.

const std = @import("std");
const facts = @import("../facts.zig");
const program = @import("program.zig");
const compiler = @import("compiler.zig");

pub const texts = [_]struct { facts.Format, []const u8 }{
    .{ .anthropic_messages, @embedFile("map_anthropic_messages") },
    .{ .openai_responses, @embedFile("map_openai_responses") },
    .{ .openai_chat, @embedFile("map_openai_chat") },
    .{ .gemini, @embedFile("map_gemini") },
};

/// The four maps, compiled. Large: keep it where it is made, such as on the heap.
pub const Set = struct {
    programs: [texts.len]program.Program,

    /// Compiles every map in place. A map that does not compile names itself in `which`.
    pub fn load(set: *Set, which: *usize, diag: *compiler.Diag) compiler.Error!void {
        for (texts, 0..) |t, i| {
            which.* = i;
            try compiler.compile(t[1], &set.programs[i], diag);
        }
    }

    pub fn of(set: *const Set, format: facts.Format) *const program.Program {
        return &set.programs[@backingInt(format)];
    }

    /// The format whose map a request's path picks, and the model the path names: the first map whose route
    /// the path ends as, in the order the maps are listed.
    pub fn route(set: *const Set, path: []const u8) ?Route {
        for (texts, &set.programs) |t, *p| {
            if (p.routes(path)) return .{ .format = t[0], .model = p.modelInPath(path) };
        }
        return null;
    }
};

pub const Route = struct {
    format: facts.Format,
    /// The model the path names, for a format that names it there.
    model: ?[]const u8 = null,
};

test "the maps are listed in the order of the formats" {
    for (texts, 0..) |t, i| try std.testing.expectEqual(i, @backingInt(t[0]));
}
