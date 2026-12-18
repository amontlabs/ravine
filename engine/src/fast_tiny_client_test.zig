//! Grouped fast `.tiny = true` unit-test root for the client and engine entry point.
//! Consolidates `client` and `main_engine` into one `Debug` (by default) test compilation unit so
//! `zig build test` (prod and tiny) does not compile `engine`, `io`, `loop`, and `drivers` twice,
//! while `zig build test-client` keeps working as a standalone step.

test {
    _ = @import("client/client.zig");
    _ = @import("main_engine.zig");
}
