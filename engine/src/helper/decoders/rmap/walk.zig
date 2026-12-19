//! The walker of `../walk.zig`, with the keys a reading map names known when the map is loaded:
//! a key is the `u8` id the map gave it, 0 for any other.

const base = @import("../walk.zig");

pub const key_max = base.key_max;
pub const Container = base.Container;
pub const Value = base.Value;
pub const Key = u8;

/// `Handler` has `value(*Walker, Value)`, `raw([]const u8)`, `twice(Key)` and `keyOf([]const u8)
/// Key`, which gives a key's id, below 128, or 0.
pub fn Walker(comptime Handler: type) type {
    return base.Walker(Key, Handler);
}
