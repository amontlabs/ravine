//! `ravine-helper`'s runs (`computers-linux-main-on-a-mac`, Cluster A `RavineHelper`): the root of the
//! `helper_runner` module, which puts the helper's parts together into the program.
//!
//! - `prep`: one machine booted offline with its control socket, as `vm/image/prep-base.sh`
//!   prepares the base disk;
//! - `managed`: a computer's helper as the engine starts it, `ravine-helper run`: its lock and lease,
//!   its storage and the matcher, its boundary and gvproxy, its machine and its control socket;
//! - `managed_net`: the managed helper's boundary and gvproxy, and the boundary's configuration
//!   made from the computer's lease;
//! - `mac_roots`: the roots macOS ships, which the boundary checks hosts against on a Mac;
//! - `managed_record`: the computer's lines sent to the engine's recorder, and the matcher's
//!   opinions kept apart from them;
//! - `serve`: the control socket served to every connection at once;
//! - `owed`: what the helper says once, kept while no engine is there to take it;
//! - `signin`: the links the computer's `BROWSER` sends, and its sign-ins' callback ports;
//! - `contract_probe`: the contract that socket keeps, run against the helper and the engine's
//!   fake of it alike;
//! - `process`: the program's own path, its libkrun, its stop signals and the console's pty.
//!
//! gvproxy's guard is `ravine-helper --gvproxy-guard`: `main_helper.zig` hands it to
//! `helper_daemon.gvproxy.runGuardArgs` before anything else.

pub const process = @import("runner/process.zig");
pub const serve = @import("runner/serve.zig");
pub const owed = @import("runner/owed.zig");
pub const signin = @import("runner/managed_signin.zig");
pub const prep = @import("runner/prep.zig");
pub const managed = @import("runner/managed.zig");
pub const managed_net = @import("runner/managed_net.zig");
pub const managed_record = @import("runner/managed_record.zig");
pub const artifacts = @import("runner/artifacts.zig");
pub const contract_probe = @import("runner/contract_probe.zig");

test {
    _ = process;
    _ = serve;
    _ = owed;
    _ = prep;
    _ = managed;
    _ = artifacts;
    _ = @import("runner/runner_test.zig");
}
