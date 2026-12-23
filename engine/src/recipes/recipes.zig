//! Recipes (`made-from-a-recipe`): a Linux computer made from a text you can read. The root of
//! the `recipes` module.
//!
//! - `toml`: a recipe as text, the part of TOML it is written in read strictly, and written
//!   back in one canonical form;
//! - `catalog`: base systems, architectures, nixpkgs attributes, versions, checksums, GitHub
//!   release references and https addresses;
//! - `preflight`: the plan of a recipe (with or without a resolved lock) for one architecture
//!   and one host, or every line of it that cannot be used;
//! - `nix`: the flake, the v2 lock, build hosts and build script made from a recipe and its
//!   resolved facts;
//! - `resolve`: the resolver seam, untrusted `resolved.json` validation & lock merging, ext4
//!   file reading, and the isolated-VM resolver;
//! - `checked`: the nixpkgs commits known to be on the branch recipes are built from;
//! - `store`: the registry of recipes with their v2 locks, and what names a kept disk;
//! - `builder`: the disk of a recipe built once in a computer of its own, checked, kept, and
//!   copied with a new identity for every computer made from it;
//! - `machine`: the CPUs and the memory a computer made from a recipe keeps in its folder;
//! - `helper_build`: the build computer as `ravine-helper` runs one, and the script sent to it;
//! - `claim`: the copy laid for a computer the engine is about to set up, which its setup takes.

pub const catalog = @import("catalog.zig");
pub const toml = @import("toml.zig");
pub const preflight = @import("preflight.zig");
pub const nix = @import("nix.zig");
pub const resolve = @import("resolve.zig");
pub const checked = @import("checked.zig");
pub const store = @import("store.zig");
pub const builder = @import("builder.zig");
pub const machine = @import("machine.zig");
pub const helper_build = @import("helper_build.zig");
pub const claim = @import("claim.zig");

pub const Recipe = toml.Recipe;
pub const Plan = preflight.Plan;
pub const Pin = nix.Pin;
pub const Resolved = nix.Resolved;
pub const Resolver = resolve.Resolver;
pub const Registry = store.Registry;

test {
    _ = catalog;
    _ = toml;
    _ = preflight;
    _ = nix;
    _ = resolve;
    _ = checked;
    _ = store;
    _ = builder;
    _ = machine;
    _ = helper_build;
    _ = claim;
    _ = @import("toml_test.zig");
    _ = @import("preflight_test.zig");
    _ = @import("nix_test.zig");
    _ = @import("resolve_test.zig");
    _ = @import("checked_test.zig");
    _ = @import("store_test.zig");
    _ = @import("builder_test.zig");
    _ = @import("helper_build_test.zig");
    _ = @import("claim_test.zig");
}
