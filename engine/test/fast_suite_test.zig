//! Grouped fast integration-suite test root (`prod` and `tiny`).
//! Consolidates fast overlapping suites (`record_version_test`, `older_log_test`,
//! `persistence_test`, `fuzz_test`, `e2e_engine`, `driver_contract_test`, `said_once_test`,
//! `extension_rules_test`, and `acceptance/harness`) into one `Debug` (by default) test compilation unit so
//! `zig build test` compiles their shared engine, loop, drivers, helper runner, and boundary graph
//! once instead of eight times. Every individual `zig build test-*` developer step (including
//! `zig build test-fuzz --fuzz`) remains intact.

test {
    _ = @import("record_version_test.zig");
    _ = @import("older_log_test.zig");
    _ = @import("persistence_test.zig");
    _ = @import("fuzz_test.zig");
    _ = @import("e2e_engine.zig");
    _ = @import("driver_contract_test.zig");
    _ = @import("said_once_test.zig");
    _ = @import("extension_rules_test.zig");
    _ = @import("acceptance/harness.zig");
}
