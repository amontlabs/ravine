//! Reading maps (`declarative-extensions-need-no-computer`,
//! `grammars-in-core-vocabularies-in-extensions`): what a format's decoder reads, written as a
//! readable table instead of code, compiled when it is loaded, and followed over Ravine's own
//! JSON and event readers.
//!
//! - `compiler.zig` reads a map's text into a `Program` of fixed size, and `program.zig` checks it:
//!   forward jumps only, every index within bounds, every table of choices failing closed, each
//!   event's steps and each stream's bytes bounded;
//! - `why.zig` says in words why a map is refused;
//! - `vm.zig` follows a program over one side of a call, with `walk.zig`, the walker of the
//!   decoders with the map's keys known at load time, and `body.zig` frames a body: JSON
//!   documents, events or WebSocket messages, or through a wire reader for a body that is no JSON (Git's
//!   pkt-lines, a form, a JSON Web Token), read as JSON's events (`wire_test.zig`);
//! - `providers.zig` holds the four maps of the formats Ravine reads today, the only decoders of
//!   model calls, and `parity_test.zig` holds every sample, test case and fuzz seed to what the
//!   hand-written decoders the maps replaced read of it, byte for byte.
//!
//! Nothing here allocates. A map's text is data: it names keys, registers and facts, and nothing
//! in it runs.

pub const program = @import("program.zig");
pub const compiler = @import("compiler.zig");
const why = @import("why.zig");
pub const vm = @import("vm.zig");
pub const walk = @import("walk.zig");
pub const body = @import("body.zig");
pub const providers = @import("providers.zig");

pub const Program = program.Program;
pub const Body = body.Body;
pub const compile = compiler.compile;
pub const verify = program.verify;
/// What is wrong with a map `compile` refused, in words.
pub const writeWhy = why.write;
pub const why_text_max = why.text_max;

test {
    _ = program;
    _ = compiler;
    _ = why;
    _ = vm;
    _ = walk;
    _ = body;
    _ = providers;
    _ = @import("parity_test.zig");
    _ = @import("compiler_test.zig");
    _ = @import("wire_test.zig");
    _ = @import("maps_test.zig");
}
