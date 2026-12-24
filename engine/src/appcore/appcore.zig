//! What the hosts of a window share beside the client (`mac-app-language`): values and rules read
//! or worked out with no engine, no handle and nothing on a screen. The root of the `appcore` module.
//!
//! - `disk_browser`: the lines read from a record's disk beside those held;
//! - `feed`: all that is held of one computer's record, which moves on together;
//! - `grain` and `stratum`: what the bench and the aperture draw of it;
//! - `history`: what happened to the computers, from their records and the events followed;
//! - `hosts`: the name a window offers for a server;
//! - `launch`: how a window finds the engine beside it and starts it;
//! - `line_places` and `receipt_cut`: which lines of the records a host holds a receipt has;
//! - `opinion_log`: the matcher's opinions held of a computer's lines;
//! - `presenter`: the feeds of the hosts a window shows, as the C interface reads them;
//! - `recipes`: the recipes registered in a data directory, as a window offers them;
//! - `record_log`: the lines held of a record;
//! - `record_rows`: what each stored line of a record is;
//! - `validate`: the checks a window makes before it sends or opens anything.

pub const disk_browser = @import("disk_browser.zig");
pub const feed = @import("feed.zig");
pub const grain = @import("grain.zig");
pub const history = @import("history.zig");
pub const hosts = @import("hosts.zig");
pub const launch = @import("launch.zig");
pub const line_places = @import("line_places.zig");
pub const opinion_log = @import("opinion_log.zig");
pub const presenter = @import("presenter.zig");
pub const receipt_cut = @import("receipt_cut.zig");
pub const recipes = @import("recipes.zig");
pub const record_log = @import("record_log.zig");
pub const record_rows = @import("record_rows.zig");
pub const stratum = @import("stratum.zig");
pub const validate = @import("validate.zig");

test {
    _ = @import("feed_test.zig");
    _ = @import("history_test.zig");
    _ = disk_browser;
    _ = feed;
    _ = grain;
    _ = history;
    _ = hosts;
    _ = launch;
    _ = line_places;
    _ = opinion_log;
    _ = presenter;
    _ = receipt_cut;
    _ = recipes;
    _ = record_log;
    _ = record_rows;
    _ = stratum;
    _ = validate;
}
