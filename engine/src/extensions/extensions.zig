//! Data-only extensions (`extension-manifest-and-presets`): their manifest, read and held to its
//! limits, the grants it shows before it is enabled, and the registry of the extensions Ravine
//! ships and those the user imported, with the reading maps and panels the shipped ones name.
//! Nothing here makes a computer or changes a policy: it imports only `std`, and enabling is a
//! plan the caller applies. Its tests compile the shipped reading maps with the decoders and show
//! the shipped panels with the panels' evaluator.

pub const manifest = @import("manifest.zig");
pub const registry = @import("registry.zig");

test {
    _ = manifest;
    _ = registry;
    _ = @import("extensions_test.zig");
    _ = @import("shipped_test.zig");
    _ = @import("local_model_test.zig");
}
