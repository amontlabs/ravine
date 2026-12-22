//! Grouped fast `.tiny = false` unit-test root for recorder, extensions, and helper_daemon.
//! Consolidates `recorder`, `extensions`, and `helper_daemon` into one `ReleaseSafe` test
//! compilation unit for `zig build test` (`prod`), while every individual `zig build test-*`
//! developer step remains intact. `receipts` imports the `recorder` module, whose files are this
//! one's own here, so its tests are a program of their own.

test {
    _ = @import("recorder/recorder.zig");
    _ = @import("extensions/extensions.zig");
    _ = @import("helper/daemon/daemon.zig");
}
