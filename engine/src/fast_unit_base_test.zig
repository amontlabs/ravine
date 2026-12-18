//! Grouped fast `.tiny = false`, `.libc = false` unit-test root for pure zero-libc modules.
//! Consolidates `matcher`, `panels`, and `decoders` into one no-libc `ReleaseSafe` test
//! compilation unit for `zig build test` (`prod`), preserving CI `.libc = false` enforcement
//! while every individual `zig build test-*` developer step remains intact.

test {
    _ = @import("receipts/matcher/matcher.zig");
    _ = @import("panels/panels.zig");
    _ = @import("helper/decoders/decoders.zig");
}
