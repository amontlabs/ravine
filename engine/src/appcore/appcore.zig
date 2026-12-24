//! What the hosts of a window share beside the client (`mac-app-language`): values and rules read
//! or worked out with no engine, no handle and nothing on a screen. The root of the `appcore` module.
//!
//! - `hosts`: the name a window offers for a server;
//! - `recipes`: the recipes registered in a data directory, as a window offers them;
//! - `validate`: the checks a window makes before it sends or opens anything.

pub const hosts = @import("hosts.zig");
pub const recipes = @import("recipes.zig");
pub const validate = @import("validate.zig");

test {
    _ = hosts;
    _ = recipes;
    _ = validate;
}
