//! The report-to-fact matcher (`reports-matched-to-facts`, `processes-in-the-record`): the root
//! of the `matcher` module. `match.zig` says the rules; `matcher-sim` (`engine/sim/matcher_sim.zig`)
//! checks the trial `MatcherRing`'s properties on the real matcher.

pub const types = @import("types.zig");
pub const counts = @import("counts.zig");
pub const procs = @import("procs.zig");
pub const files = @import("files.zig");
pub const lists = @import("lists.zig");
pub const past = @import("past.zig");
pub const match = @import("match.zig");

pub const Matcher = match.Matcher;
pub const MatcherOf = match.MatcherOf;
pub const MatcherSized = match.MatcherSized;
pub const Size = match.Size;
pub const Planted = match.Planted;
pub const Mark = match.Mark;
pub const Said = match.Said;
pub const Error = match.Error;

test {
    _ = counts;
    _ = procs;
    _ = files;
    _ = lists;
    _ = past;
    _ = match;
    _ = @import("scenarios_test.zig");
}
