//! Data-only extensions (`extension-manifest-and-presets`): their manifest, read and held to its
//! limits, the grants it shows before it is enabled, and the registry of the extensions Ravine
//! ships and those the user imported, with the reading maps and panels the shipped ones name.
//! `refusal.zig` says in words why an extension is not imported.
//! Nothing here makes a computer or changes a policy: it imports only `std`, the decoders for
//! the compiler of reading maps and the panels for their reader, and enabling is a plan the
//! caller applies.

pub const manifest = @import("manifest.zig");
pub const registry = @import("registry.zig");
pub const refusal = @import("refusal.zig");
/// The most groups a panel's table keeps: one that reached it may have left others out.
pub const panel_groups_max = @import("panels").spec.groups_max;
/// For the tests of this module and of those built on it.
pub const mutate = @import("mutate_test.zig").mutate;

test {
    _ = manifest;
    _ = registry;
    _ = refusal;
    _ = @import("refusal_test.zig");
    _ = @import("extensions_test.zig");
    _ = @import("shipped_test.zig");
    _ = @import("local_model_test.zig");
}
