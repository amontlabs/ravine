//! The four model formats Ravine reads today, as reading maps: their readable text, shipped beside
//! this file in `maps/`, compiled when they are loaded, and the route a request's path takes to
//! one of them. Until the maps replace the hand-written decoders, both read every call in the
//! tests, in lockstep (`parity_test.zig`).

const std = @import("std");
const facts = @import("../facts.zig");
const program = @import("program.zig");
const compiler = @import("compiler.zig");

pub const texts = [_]struct { facts.Format, []const u8 }{
    .{ .anthropic_messages, @embedFile("maps/anthropic-messages.rvn") },
    .{ .openai_responses, @embedFile("maps/openai-responses.rvn") },
    .{ .openai_chat, @embedFile("maps/openai-chat.rvn") },
    .{ .gemini, @embedFile("maps/gemini.rvn") },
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

    /// The map a request's path picks, and the model the path names: the first map whose route
    /// the path ends as, in the order the maps are listed.
    pub fn route(set: *const Set, path: []const u8) ?Route {
        for (&set.programs) |*p| {
            if (p.routes(path)) return .{ .program = p, .model = p.modelInPath(path) };
        }
        return null;
    }
};

pub const Route = struct {
    program: *const program.Program,
    model: ?[]const u8,
};

test "the maps are listed in the order of the formats" {
    for (texts, 0..) |t, i| try std.testing.expectEqual(i, @backingInt(t[0]));
}
