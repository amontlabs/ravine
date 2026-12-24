//! Grouped fast `.tiny = true` unit-test root for the client, the engine entry point and `appcore`.
//! Consolidates them into one `Debug` (by default) test compilation unit so `zig build test` (prod
//! and tiny) does not compile `engine`, `io`, `loop`, and `drivers` twice, while
//! `zig build test-client` keeps working as a standalone step. `client/c.zig` imports the `appcore`
//! module, whose files are this root's own here, so its tests are in `fast_tiny_cli_test.zig`.

test {
    _ = @import("client/client.zig");
    _ = @import("main_engine.zig");
    _ = @import("appcore/appcore.zig");
}
