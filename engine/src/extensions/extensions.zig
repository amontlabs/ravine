//! Data-only extensions (`extension-manifest-and-presets`): their manifest, read and held to its
//! limits, the grants it shows before it is enabled, and the registry of the extensions Ravine
//! ships and those the user imported. Nothing here makes a computer or changes a policy: it
//! imports only `std`, and enabling is a plan the caller applies.

pub const manifest = @import("manifest.zig");
pub const registry = @import("registry.zig");

const tests = @import("extensions_test.zig");

test {
    _ = manifest;
    _ = registry;
    _ = tests;
}
