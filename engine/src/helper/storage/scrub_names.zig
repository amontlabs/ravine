//! The text ext4 keeps in its own blocks, to a fork's scrub (`scrub.zig`): the names in a folder's
//! blocks, the target of a link, and extended attributes. A program finds a file by its name, the
//! folder's index and its checksum are made from it, and other links hold it: a name is never
//! rewritten. One that only starts like a key stays; one that holds a whole key refuses the fork.
//! What no name uses is erased where it holds a token or a private key: what a removed name left in
//! its block, the bytes after a target, and the value of an attribute, whose hashes are made again.

const std = @import("std");
const ext4 = @import("ext4.zig");
const meta_csum = @import("csum.zig");
const files = @import("scrub_files.zig");
const pem = @import("scrub_pem.zig");
const token_forms = @import("scrub_tokens.zig");

const block_size = ext4.block_size;
const le16 = ext4.le16;
const le32 = ext4.le32;

/// Of an attribute: its name's length and place in its block, its value's, and its hash.
const attribute_head = 16;
/// The most attributes in a block, each of a head at least.
const attributes_max = block_size / attribute_head;

pub const Error = error{
    /// A name, a link's target or an attribute's name holds a whole key.
    KeyInName,
    /// A token or a private key lies over what the kernel reads of the filesystem itself.
    Overwritten,
};

/// Whether `text` holds a whole key: one of a known program, or a private key with its end line.
pub fn holdsKey(text: []const u8, tokens: []const []const u8) bool {
    if (token_forms.holdsKey(text, tokens)) return true;
    const begin = std.mem.indexOf(u8, text, "-----BEGIN ") orelse return false;
    if (!pem.keyAt(text, begin)) return false;
    const end = std.mem.indexOfPos(u8, text, begin, "-----END ") orelse return false;
    return std.mem.indexOfPos(u8, text, end, "PRIVATE KEY-----") != null;
}

/// Erases every token and private key in `bytes`, which are in use by nothing or are a value of
/// their own; returns whether there was one. What lies past their end is not looked at.
pub fn erase(bytes: []u8, tokens: []const []const u8) bool {
    return files.scrubWindow(bytes, 0, bytes.len, tokens, &.{}).changed;
}

/// Refuses a token or a private key that starts in `bytes[0..starts]`, which the kernel reads as
/// numbers and pointers of the filesystem: with stars in its place the fork would be damaged and
/// nothing would say so. In a superblock, a list of groups or a tree of extents, only root in the
/// computer puts one there, writing on the disk past the filesystem. In an inode a user can, for
/// their own file: its size and two of its times are what they say. A prefix alone is a number that
/// looks like one.
pub fn refuseOver(bytes: []const u8, starts: usize, tokens: []const []const u8) error{Overwritten}!void {
    if (token_forms.holdsLong(bytes, starts, tokens)) return error.Overwritten;
    var at: usize = 0;
    // Each turn looks at one header, past the last.
    while (std.mem.indexOfPos(u8, bytes, at, "-----BEGIN ")) |i| : (at = i + 1) {
        if (i >= starts) break;
        if (pem.keyAt(bytes, i)) return error.Overwritten;
    }
    at = 0;
    // Each turn looks at one end line, past the last.
    while (std.mem.indexOfPos(u8, bytes, at, "-----END ")) |i| : (at = i + 1) {
        if (i >= starts) return;
        if (pem.endAt(bytes, i)) return error.Overwritten;
    }
}

/// Refuses any long token or PEM private key marker that starts in `bytes[from..boundary]` and
/// extends across `boundary` into protected metadata bytes.
pub fn refuseCross(bytes: []const u8, from: usize, boundary: usize, tokens: []const []const u8) error{Overwritten}!void {
    if (from >= boundary) return;
    const start = @max(from, boundary -| @max(token_forms.prefix_max, pem.marker_max));
    for (tokens) |t| {
        var at = start;
        while (std.mem.indexOfPos(u8, bytes, at, t)) |i| : (at = i + 1) {
            if (i >= boundary) break;
            if (token_forms.tokenLongEnd(bytes, i, t, true)) |end| {
                if (end > boundary) return error.Overwritten;
            }
        }
    }
    var at = start;
    while (std.mem.indexOfPos(u8, bytes, at, "-----")) |i| : (at = i + 1) {
        if (i >= boundary) break;
        if (pem.markerSpanEnd(bytes, i)) |end| {
            if (end > boundary) return error.Overwritten;
        }
    }
}

/// Erases what the names of directory block `block` do not use; returns whether it changed. `index`
/// says the block is one of the folder's index. A name that holds a key is an error, `ino` the file
/// it names.
pub fn scrubFolder(block: *ext4.Block, index: bool, tokens: []const []const u8, ino: *u32) Error!bool {
    // Most blocks hold the start of no key, and a disk may hold a million names.
    const any = files.scanFirst(block, 0, block_size, tokens);
    if (any.tok == null and any.pem == null) return false;
    if (index) if (meta_csum.indexOf(block)) |x| {
        try refuseOver(block, x.used, tokens);
        var whole = block.*;
        if (x.end + 8 <= block_size) {
            try refuseOver(block[x.end..], 8, tokens);
            const f1 = files.scrubWindow(&whole, x.used, x.end, tokens, &.{});
            const f2 = files.scrubWindow(&whole, x.end + 8, block_size, tokens, &.{});
            if (!std.mem.eql(u8, whole[0..x.used], block[0..x.used])) return error.Overwritten;
            if (!std.mem.eql(u8, whole[x.end..][0..8], block[x.end..][0..8])) return error.Overwritten;
            block.* = whole;
            return f1.changed or f2.changed;
        }
        const f1 = files.scrubWindow(&whole, x.used, block_size, tokens, &.{});
        if (!std.mem.eql(u8, whole[0..x.used], block[0..x.used])) return error.Overwritten;
        block.* = whole;
        return f1.changed;
    };
    var changed = false;
    var at: usize = 0;
    // Each entry is at least 8 bytes.
    for (0..block_size / 8) |_| {
        if (at + 8 > block_size) break;
        const named = le32(block, at);
        const rec = le16(block, at + 4);
        const len: usize = if (named == 0) 0 else block[at + 6];
        // No name can be read from here on, by the kernel either.
        if (rec < 8 or rec % 4 != 0 or at + rec > block_size or 8 + len > rec) {
            return erase(block[at..], tokens) or changed;
        }
        if (holdsKey(block[at + 8 ..][0..len], tokens)) {
            ino.* = named;
            return error.KeyInName;
        }
        if (erase(block[at + 8 + len .. at + rec], tokens)) changed = true;
        at += rec;
    }
    return changed;
}

/// Erases what the target of a link, the first `size` bytes of `held` up to a NUL, does not use;
/// returns whether it changed.
pub fn scrubTarget(held: []u8, size: usize, tokens: []const []const u8) Error!bool {
    const target = std.mem.sliceTo(held[0..size], 0);
    if (holdsKey(target, tokens)) return error.KeyInName;
    return erase(held[target.len..], tokens);
}

/// Where a list of attributes keeps its entries and its values.
pub const Attributes = struct {
    /// The first entry, after the header.
    first: usize,
    /// What the place of a value counts from.
    values: usize,
    /// The list is a block of its own, whose header holds a hash of all of it.
    block: bool,

    pub const in_block: Attributes = .{ .first = 32, .values = 0, .block = true };
    pub const in_inode: Attributes = .{ .first = 4, .values = 4, .block = false };
};

/// The first four bytes of a list of extended attributes.
const attributes_magic = 0xEA020000;

/// How the hash of an attribute was made: some kernels took the bytes of a name with a sign.
const Hash = enum { none, plain, signed };

const Attribute = struct {
    at: usize,
    name: usize,
    value: usize,
    size: usize,
    hash: Hash,

    fn hashOf(a: *const Attribute, bytes: []const u8, how: Hash) u32 {
        var h: u32 = 0;
        for (bytes[a.at + attribute_head ..][0..a.name]) |c| {
            const byte: u32 = switch (how) {
                .none, .plain => c,
                .signed => @bitCast(@as(i32, @as(i8, @bitCast(c)))),
            };
            h = std.math.rotl(u32, h, 5) ^ byte;
        }
        var at = a.value;
        while (at < a.value + a.size) : (at += 4) h = std.math.rotl(u32, h, 16) ^ le32(bytes, at);
        return h;
    }
};

/// Erases the tokens and keys in the values of the attributes of `bytes`, and in what no attribute
/// uses; returns whether it changed. Where a value changed, its hash is made again if the one
/// before it was right, and so is the block's. Bytes that are no list of attributes to the kernel
/// are all in use by nothing.
pub fn scrubAttributes(bytes: []u8, list: Attributes, tokens: []const []const u8) Error!bool {
    var all: [attributes_max]Attribute = undefined;
    const found = attributesOf(bytes, list, &all) orelse return erase(bytes, tokens);
    var used: std.StaticBitSet(block_size) = .empty;
    used.setRangeValue(.{ .start = 0, .end = found.end }, true);
    var changed = false;
    for (found.list) |a| {
        if (holdsKey(bytes[a.at + attribute_head ..][0..a.name], tokens)) return error.KeyInName;
        used.setRangeValue(.{ .start = a.value, .end = a.value + std.mem.alignForward(usize, a.size, 4) }, true);
        if (erase(bytes[a.value..][0..a.size], tokens)) changed = true;
    }
    if (changed) {
        for (found.list) |a| switch (a.hash) {
            .none => {},
            .plain, .signed => std.mem.writeInt(u32, bytes[a.at + 12 ..][0..4], a.hashOf(bytes, a.hash), .little),
        };
        if (list.block) std.mem.writeInt(u32, bytes[12..16], blockHash(bytes, found.list), .little);
    }
    var from: usize = 0;
    // Each turn goes past one run of bytes in use and the run of others after it.
    while (from < bytes.len) {
        while (from < bytes.len and used.isSet(from)) from += 1;
        var to = from;
        while (to < bytes.len and !used.isSet(to)) to += 1;
        if (erase(bytes[from..to], tokens)) changed = true;
        from = to;
    }
    return changed;
}

/// Whether the kernel reads a list of attributes in `bytes`.
pub fn holdsAttributes(bytes: []const u8, list: Attributes) bool {
    var all: [attributes_max]Attribute = undefined;
    return attributesOf(bytes, list, &all) != null;
}

/// The attributes of `bytes`, and where their list ends; null when the kernel reads none there.
fn attributesOf(bytes: []const u8, list: Attributes, all: *[attributes_max]Attribute) ?struct { list: []Attribute, end: usize } {
    if (bytes.len < list.first + 4 or le32(bytes, 0) != attributes_magic) return null;
    var n: usize = 0;
    var at = list.first;
    while (n < attributes_max) : (n += 1) {
        if (at + 4 > bytes.len) return null;
        if (le32(bytes, at) == 0) break;
        if (at + attribute_head > bytes.len) return null;
        const name: usize = bytes[at];
        const next = at + std.mem.alignForward(usize, attribute_head + name, 4);
        const size = le32(bytes, at + 8);
        // A value in an inode of its own is of a feature that is refused.
        if (next + 4 > bytes.len or le32(bytes, at + 4) != 0 or size > bytes.len) return null;
        const value = if (size == 0) next else list.values + le16(bytes, at + 2);
        if (value + std.mem.alignForward(usize, size, 4) > bytes.len) return null;
        all[n] = .{ .at = at, .name = name, .value = value, .size = size, .hash = .none };
        const hash = le32(bytes, at + 12);
        for ([_]Hash{ .plain, .signed }) |how| {
            if (hash != 0 and hash == all[n].hashOf(bytes, how)) all[n].hash = how;
        }
        at = next;
    } else return null;
    // No value lies over the list.
    for (all[0..n]) |a| if (a.size > 0 and a.value < at + 4) return null;
    return .{ .list = all[0..n], .end = at + 4 };
}

/// The hash of a block of attributes, by which the kernel finds a block another file can share: 0,
/// for none, when an attribute has no hash.
fn blockHash(bytes: []const u8, list: []const Attribute) u32 {
    var h: u32 = 0;
    for (list) |a| {
        const hash = le32(bytes, a.at + 12);
        if (hash == 0) return 0;
        h = std.math.rotl(u32, h, 16) ^ hash;
    }
    return h;
}
