//! Recipes (`made-from-a-recipe`): a Linux computer made from a text you can read. The root of
//! the `recipes` module.
//!
//! - `toml`: a recipe as text, the part of TOML it is written in read strictly, and written
//!   back in one canonical form;
//! - `catalog`: the systems, the names nixpkgs gives packages, and the vendors of coding agents;
//! - `preflight`: the plan of a recipe for one architecture and one host, or every line of it
//!   that cannot be used;
//! - `nix`: the flake, the lock and the build script made from a recipe, and the hosts a build
//!   reaches;
//! - `store`: the registry of recipes with their locks, and what names a kept disk;
//! - `builder`: the disk of a recipe built once in a computer of its own, checked, kept, and
//!   copied with a new identity for every computer made from it;
//! - `helper_build`: the build computer as `ravine-helper` runs one, and the script sent to it;
//! - `claim`: the copy laid for a computer the engine is about to set up, which its setup takes.
//!
//! A computer is made from a recipe in this order, each step taking what only the step before
//! gives:
//!
//! ```
//! preflight.check(&report, source, arch, bounds)  -> *const preflight.Plan   (shown for a yes)
//! builder.ensureBuilt(gpa, &cfg, plan, &pin, &build_report)  -> builder.Entry
//! claim.Claim.make(gpa, &cfg, &entry.key, name, plan.disk_mib, wait_ms)  -> claim.Claim
//! ```
//!
//! The claim holds a copy made by `builder.stamp`. The engine is then asked to set up a
//! computer of that name, and its driver puts the copy in the computer's folder (`claim.take`).

pub const catalog = @import("catalog.zig");
pub const toml = @import("toml.zig");
pub const preflight = @import("preflight.zig");
pub const nix = @import("nix.zig");
pub const store = @import("store.zig");
pub const builder = @import("builder.zig");
pub const helper_build = @import("helper_build.zig");
pub const claim = @import("claim.zig");

pub const Recipe = toml.Recipe;
pub const Plan = preflight.Plan;
pub const Pin = nix.Pin;
pub const Registry = store.Registry;

test {
    _ = catalog;
    _ = toml;
    _ = preflight;
    _ = nix;
    _ = store;
    _ = builder;
    _ = helper_build;
    _ = claim;
    _ = @import("toml_test.zig");
    _ = @import("preflight_test.zig");
    _ = @import("nix_test.zig");
    _ = @import("store_test.zig");
    _ = @import("builder_test.zig");
    _ = @import("helper_build_test.zig");
    _ = @import("claim_test.zig");
}
