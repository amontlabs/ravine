//! Grouped fast `.tiny = false` simulator unit-test root.
//! Consolidates `matcher_sim`, `storage_sim`, and `helper_sim` into one `ReleaseSafe` test
//! compilation unit for `zig build test` (`prod`), while `zig build test-matcher-sim`,
//! `zig build test-storage-sim`, and `zig build test-helper-sim` remain intact.

test {
    _ = @import("matcher_sim.zig");
    _ = @import("storage_sim.zig");
    _ = @import("helper_sim.zig");
}
