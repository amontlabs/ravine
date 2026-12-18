//! Grouped fast `.tiny = false` unit-test root for `ravine-helper` CLI and recipes.
//! Consolidates `main_helper` and `recipes` into one `Debug` (by default) test compilation unit for
//! `zig build test` (`prod`), while `zig build test-main-helper` and `zig build test-recipes`
//! remain intact.

test {
    _ = @import("main_helper.zig");
    _ = @import("recipes/recipes.zig");
}
