//! What the hosts of a window share beside the client (`mac-app-language`): values and rules read
//! or worked out with no engine, no handle and nothing on a screen. The root of the `appcore` module.
//!
//! - `recipes`: the recipes registered in a data directory, as a window offers them.

pub const recipes = @import("recipes.zig");

test {
    _ = recipes;
}
