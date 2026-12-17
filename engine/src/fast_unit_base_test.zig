//! Grouped fast `.tiny = false` unit-test root for base helper/decoder/matcher/panel modules.
//! Consolidates `helper_daemon`, `matcher`, `panels`, and `decoders` into one `ReleaseSafe` test
//! compilation unit for `zig build test` (`prod`), while every individual `zig build test-*`
//! developer step remains intact.

test {
    _ = @import("helper/daemon/daemon.zig");
    _ = @import("receipts/matcher/matcher.zig");
    _ = @import("panels/panels.zig");
    _ = @import("helper/decoders/decoders.zig");
}
