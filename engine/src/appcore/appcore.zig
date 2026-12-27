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
//! - `presenter`: what a window shows of the engines it follows and asks of them. `presenter_host` follows one
//!   by a `presenter_engine`; its calls are in `presenter_calls`, by the laws of `presenter_actions`, its reads
//!   in `presenter_lanes` and `presenter_ask`, and what it does of a damaged record in `presenter_damage`.
//!   `presenter_read` writes what the window reads;
//! - `recipes`: the recipes registered in a data directory, as a window offers them;
//! - `record_log`: the lines held of a record;
//! - `record_rows`: what each stored line of a record is;
//! - `validate`: the checks a window makes before it sends or opens anything;
//! - `wire`: a value read back from the JSON it is written as.

pub const disk_browser = @import("disk_browser.zig");
pub const feed = @import("feed.zig");
pub const grain = @import("grain.zig");
pub const history = @import("history.zig");
pub const hosts = @import("hosts.zig");
pub const launch = @import("launch.zig");
pub const line_places = @import("line_places.zig");
pub const opinion_log = @import("opinion_log.zig");
pub const presenter = @import("presenter.zig");
pub const presenter_engine = @import("presenter_engine.zig");
pub const presenter_host = @import("presenter_host.zig");
pub const receipt_cut = @import("receipt_cut.zig");
pub const recipes = @import("recipes.zig");
pub const record_log = @import("record_log.zig");
pub const record_rows = @import("record_rows.zig");
pub const stratum = @import("stratum.zig");
pub const validate = @import("validate.zig");
pub const wire = @import("wire.zig");

test {
    _ = @import("feed_test.zig");
    _ = @import("history_test.zig");
    _ = @import("presenter_test.zig");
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
    _ = wire;
}
