//! Grouped fast `.tiny = false` unit-test root for helper adapters and sign-in.
//! Consolidates `helper_adapters` and `signin` into one `Debug` (by default) test compilation unit
//! for `zig build test` (`prod`), while `zig build test-helper-adapters` and `zig build test-signin`
//! remain intact.

test {
    _ = @import("helper/adapters/adapters.zig");
    _ = @import("helper/signin/signin.zig");
}
