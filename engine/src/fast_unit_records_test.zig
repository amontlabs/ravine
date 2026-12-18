//! Grouped fast `.tiny = false` unit-test root for recorder, receipts, extensions, and helper_daemon.
//! Consolidates `recorder`, `receipts`, `extensions`, and `helper_daemon` into one `ReleaseSafe`
//! test compilation unit for `zig build test` (`prod`), while every individual `zig build test-*`
//! developer step remains intact.

test {
    _ = @import("recorder/recorder.zig");
    _ = @import("receipts/export.zig");
    _ = @import("extensions/extensions.zig");
    _ = @import("helper/daemon/daemon.zig");
}
