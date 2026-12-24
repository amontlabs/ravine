//! What the hosts of a window share beside the client (`mac-app-language`): values and rules read
//! or worked out with no engine, no handle and nothing on a screen. The root of the `appcore` module.
//!
//! - `hosts`: the name a window offers for a server;
//! - `launch`: how a window finds the engine beside it and starts it;
//! - `line_places` and `receipt_cut`: which lines of the records a host holds a receipt has;
//! - `recipes`: the recipes registered in a data directory, as a window offers them;
//! - `record_rows`: what each stored line of a record is;
//! - `validate`: the checks a window makes before it sends or opens anything.

pub const hosts = @import("hosts.zig");
pub const launch = @import("launch.zig");
pub const line_places = @import("line_places.zig");
pub const receipt_cut = @import("receipt_cut.zig");
pub const recipes = @import("recipes.zig");
pub const record_rows = @import("record_rows.zig");
pub const validate = @import("validate.zig");

test {
    _ = hosts;
    _ = launch;
    _ = line_places;
    _ = receipt_cut;
    _ = recipes;
    _ = record_rows;
    _ = validate;
}
