//! Grouped fast `.tiny = true` unit-test root for the C client wrapper and `ravine` command.
//! Consolidates `ravine_client` and `command` into one `Debug` (by default) test compilation unit
//! so `zig build test` (prod and tiny) compiles their shared `engine`, `io`, `client`, and `ssh`
//! graph once.

test {
    _ = @import("client/c.zig");
    _ = @import("command/command.zig");
}
