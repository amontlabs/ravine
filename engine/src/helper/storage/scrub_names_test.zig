//! The fork's scrub and the text ext4 keeps in its own blocks (`scrub_names.zig`): a name is never
//! rewritten, a whole key in one refuses the fork, what no name uses is erased, and an attribute's
//! value too, with every checksum and hash as the kernel makes them.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const meta_csum = @import("csum.zig");
const scrub = @import("scrub.zig");
const testing = std.testing;
const gpa = testing.allocator;
const block_size = ext4.block_size;

const key = "ghp_0123456789abcdefghijABCDEFGHIJ012345";

/// The bytes of `d` scrubbed on a simulated machine, which the caller frees.
fn scrubbed(d: []const u8) ![]u8 {
    var sim = io_mod.SimStorageIo.init(gpa, 1);
    defer sim.deinit();
    const s = sim.storage();
    const h = try s.create("fork.tmp", true);
    defer s.close(h);
    try s.pwrite(h, d, 0);
    try scrub.scrub(gpa, s, h, &scrub.login_token_prefixes);
    return gpa.dupe(u8, sim.contents("fork.tmp") orelse return error.TestUnexpectedResult);
}

/// That the scrub leaves `d` as it is, byte for byte.
fn expectKept(d: []const u8) !void {
    const out = try scrubbed(d);
    defer gpa.free(out);
    for (0..d.len / block_size) |b| try testing.expectEqualSlices(u8, d[b * block_size ..][0..block_size], out[b * block_size ..][0..block_size]);
}

fn testImage() ![]u8 {
    const d = try gpa.alloc(u8, 64 * block_size);
    errdefer gpa.free(d);
    try image.format(d, true);
    try image.makeDir(d, 13, 40, image.root_ino, image.root_block, "app");
    try image.makeFile(d, 14, 41, 40, "keep.txt", "kept");
    return d;
}

fn blockOf(d: []u8, b: usize) *[block_size]u8 {
    return d[b * block_size ..][0..block_size];
}

/// Adds an attribute named `name` of value `value` to the list `bytes`, whose entries start at
/// `first` and whose values count from `base`, its value before the ones there. Its hash is made as
/// the kernel makes it, `signed` as some older ones did, when `hashed`.
fn addAttribute(bytes: []u8, first: usize, base: usize, name: []const u8, value: []const u8, hashed: enum { none, plain, signed }) void {
    std.mem.writeInt(u32, bytes[0..4], 0xEA020000, .little);
    var at = first;
    var low = bytes.len;
    while (ext4.le32(bytes, at) != 0) {
        low = @min(low, base + ext4.le16(bytes, at + 2));
        at += std.mem.alignForward(usize, 16 + bytes[at], 4);
    }
    const from = low - std.mem.alignForward(usize, value.len, 4);
    @memcpy(bytes[from..][0..value.len], value);
    bytes[at] = @intCast(name.len);
    bytes[at + 1] = 1;
    std.mem.writeInt(u16, bytes[at + 2 ..][0..2], @intCast(from - base), .little);
    std.mem.writeInt(u32, bytes[at + 8 ..][0..4], @intCast(value.len), .little);
    @memcpy(bytes[at + 16 ..][0..name.len], name);
    switch (hashed) {
        .none => {},
        .plain => std.mem.writeInt(u32, bytes[at + 12 ..][0..4], attributeHash(bytes, at, base, false), .little),
        .signed => std.mem.writeInt(u32, bytes[at + 12 ..][0..4], attributeHash(bytes, at, base, true), .little),
    }
}

/// `ext4_xattr_hash_entry`, written as the kernel writes it.
fn attributeHash(bytes: []const u8, at: usize, base: usize, signed: bool) u32 {
    var hash: u32 = 0;
    for (bytes[at + 16 ..][0..bytes[at]]) |c| {
        const x: u32 = if (signed and c >= 0x80) @as(u32, c) | 0xFFFF_FF00 else c;
        hash = (hash << 5) ^ (hash >> 27) ^ x;
    }
    const from = base + ext4.le16(bytes, at + 2);
    for (0..(ext4.le32(bytes, at + 8) + 3) / 4) |i| hash = (hash << 16) ^ (hash >> 16) ^ ext4.le32(bytes, from + 4 * i);
    return hash;
}

/// `ext4_xattr_rehash`, over the hashes the entries hold.
fn listHash(bytes: []const u8) u32 {
    var hash: u32 = 0;
    var at: usize = 32;
    while (ext4.le32(bytes, at) != 0) : (at += std.mem.alignForward(usize, 16 + bytes[at], 4)) {
        if (ext4.le32(bytes, at + 12) == 0) return 0;
        hash = (hash << 16) ^ (hash >> 16) ^ ext4.le32(bytes, at + 12);
    }
    return hash;
}

/// Gives inodes `inos` the attribute block `b`, with its hash.
fn shareAttributes(d: []u8, b: u32, inos: []const u32) void {
    const blk = blockOf(d, b);
    std.mem.writeInt(u32, blk[4..8], @intCast(inos.len), .little);
    std.mem.writeInt(u32, blk[8..12], 1, .little);
    std.mem.writeInt(u32, blk[12..16], listHash(blk), .little);
    image.setBlockUsed(d, b, true);
    for (inos) |ino| std.mem.writeInt(u32, image.inodeBytes(d, ino)[104..108], b, .little);
}

const starred = "ghp_" ++ @as([key.len - 4]u8, @splat('*'));

/// That nothing of `key` past its public start is in `out`, and that a scrub finds no more there.
fn expectStarred(out: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, out, key[4..12]) == null);
    try testing.expect(!scrub.holdsToken(out, &scrub.login_token_prefixes));
}

test "a disk whose names only start like keys is left as it is, byte for byte" {
    for ([_]bool{ true, false }) |by_extents| {
        const d = try testImage();
        defer gpa.free(d);
        const root = image.root_block;
        // Two names of one file, and the name a letter mask would give another.
        try image.makeFile(d, 15, 42, 40, "task-admin-list.tsx", "a page");
        try image.addEntry(d, 40, 15, "task-admin-menu.tsx", 1);
        std.mem.writeInt(u16, image.inodeBytes(d, 15)[26..28], 2, .little);
        try image.makeFile(d, 16, 43, 40, "taxxxxxxxxxxx15.tsx", "another");
        // Links to them, held in an inode and in a block of their own.
        try image.makeLink(d, 17, root, "page", "app/task-admin-list.tsx", 0);
        try image.makeLink(d, 18, root, "far", "/app/../app/../app/../app/../app/../app/../app/task-admin-menu.tsx", 44);
        // Attributes in their order, the first named like a key, of two files that share them; and
        // one in an inode.
        addAttribute(blockOf(d, 45), 32, 0, "sk-admin-list", "one", .plain);
        addAttribute(blockOf(d, 45), 32, 0, "test-property", "two", .plain);
        shareAttributes(d, 45, &.{ 14, 16 });
        addAttribute(image.inodeBytes(d, 14)[160..], 4, 4, "task-admin-0123456789", "three", .none);
        // The folder of the names by ext2's block map, as ext3 leaves one.
        if (!by_extents) {
            const inode = image.inodeBytes(d, 13);
            std.mem.writeInt(u32, inode[32..36], 0, .little);
            @memset(inode[40..100], 0);
            std.mem.writeInt(u32, inode[40..44], 40, .little);
        }
        image.sealAll(d);
        try expectKept(d);
    }
}

test "a name that holds a whole key refuses the fork" {
    const Case = enum { file, folder, target_in_inode, target_in_block, attribute, attribute_in_inode, private_key };
    const private = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIAAAMC4CAQAwBQYDK2VwBCIEIAAAMC4CAQAwBQYDK2Vw\n-----END PRIVATE KEY-----\n";
    for (std.enums.values(Case)) |case| {
        const d = try testImage();
        defer gpa.free(d);
        switch (case) {
            .file => try image.makeFile(d, 15, 42, 40, "token-" ++ key ++ ".txt", "a page"),
            .folder => try image.makeDir(d, 15, 42, 13, 40, key),
            .target_in_inode => try image.makeLink(d, 15, 40, "lock", "host:" ++ key, 0),
            .target_in_block => try image.makeLink(d, 15, 40, "lock", "/run/user/1000/a-program-that-keeps-its-token-here/" ++ key, 42),
            .attribute => {
                addAttribute(blockOf(d, 45), 32, 0, key, "one", .plain);
                shareAttributes(d, 45, &.{14});
            },
            .attribute_in_inode => addAttribute(image.inodeBytes(d, 14)[160..], 4, 4, key, "one", .none),
            .private_key => try image.makeLink(d, 15, 40, "lock", private, 42),
        }
        image.sealAll(d);
        if (scrubbed(d)) |out| {
            gpa.free(out);
            std.debug.print("not refused: {t}\n", .{case});
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.KeyInName, err);
    }
}

test "in a folder's block, only what no name uses is erased, and a token is looked for there alone" {
    const d = try testImage();
    defer gpa.free(d);
    // A short name over a longer one that was removed: the end of the longer one is still there,
    // and reads on from the live name as one token.
    try image.addEntry(d, 40, 14, "risk-admin-ui", 1);
    const blk = blockOf(d, 40);
    const live = std.mem.indexOf(u8, blk, "risk-admin-ui") orelse return error.TestUnexpectedResult;
    @memcpy(blk[live + 13 ..][0..8], ".old.tsx");
    image.sealAll(d);
    try expectKept(d);
    // A removed name that was a key goes, the names around it stay.
    const removed = "token-" ++ key;
    @memcpy(blk[live + 40 ..][0..removed.len], removed);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, key) == null);
    try testing.expectEqualSlices(u8, blk[0 .. live + 21], blockOf(out, 40)[0 .. live + 21]);
    try image.expectSealed(out);
}

test "what a folder's index has room for is erased, and its entries stay" {
    const d = try testImage();
    defer gpa.free(d);
    // The folder's first block becomes its index: one entry, room for the most.
    const blk = blockOf(d, 40);
    @memset(blk[12..], 0);
    std.mem.writeInt(u32, blk[12..16], image.root_ino, .little);
    std.mem.writeInt(u16, blk[16..18], block_size - 12, .little);
    @memcpy(blk[18..22], "\x02\x02..");
    blk[29] = 8;
    std.mem.writeInt(u16, blk[32..34], (block_size - 32 - 8) / 8, .little);
    std.mem.writeInt(u16, blk[34..36], 2, .little);
    std.mem.writeInt(u32, blk[36..40], 1, .little);
    // The second entry's hash and block start with a prefix (8 bytes, shorter than a token).
    @memcpy(blk[40..48], "ghp_abcd");
    @memcpy(blk[600..][0..key.len], key);
    const inode = image.inodeBytes(d, 13);
    std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, key) == null);
    try testing.expectEqualSlices(u8, blk[0..48], blockOf(out, 40)[0..48]);
    try image.expectSealed(out);
}

test "a token in an attribute's value goes, with its hashes made again, the order and the names kept" {
    const d = try testImage();
    defer gpa.free(d);
    try image.makeFile(d, 15, 42, 40, "second.txt", "second");
    const list = blockOf(d, 45);
    addAttribute(list, 32, 0, "a.note", "short", .plain);
    addAttribute(list, 32, 0, "caf\xC3\xA9", "token " ++ key ++ "!", .signed);
    addAttribute(list, 32, 0, "th\xC3\xA9", key, .plain);
    addAttribute(list, 32, 0, "z.last", "sk-ant-api03-0123456789", .plain);
    // What an attribute removed left between the list and the values.
    @memcpy(list[1000..][0..key.len], key);
    shareAttributes(d, 45, &.{ 14, 15 });
    const own = image.inodeBytes(d, 14)[160..];
    addAttribute(own, 4, 4, "in", key ++ "??", .none);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try expectStarred(out);
    try testing.expect(std.mem.indexOf(u8, out, "sk-ant-api03-") == null);
    try image.expectSealed(out);
    const after = blockOf(out, 45);
    // Each entry as before but for its hash, which is the kernel's over the value there now.
    var at: usize = 32;
    for ([_]bool{ false, true, false, false }) |signed| {
        try testing.expectEqualSlices(u8, list[at..][0..12], after[at..][0..12]);
        try testing.expectEqualSlices(u8, list[at + 16 ..][0..list[at]], after[at + 16 ..][0..list[at]]);
        try testing.expectEqual(attributeHash(after, at, 0, signed), ext4.le32(after, at + 12));
        at += std.mem.alignForward(usize, 16 + list[at], 4);
    }
    try testing.expectEqual(listHash(after), ext4.le32(after, 12));
    try testing.expect(std.mem.indexOf(u8, after, "token " ++ starred ++ "!") != null and std.mem.indexOf(u8, after, "sk-ant-****************") != null);
    // One with no hash keeps none.
    const own_after = image.inodeBytes(out, 14)[160..];
    try testing.expectEqual(@as(u32, 0), ext4.le32(own_after, 4 + 12));
    try testing.expect(std.mem.indexOf(u8, own_after, starred ++ "??") != null);
}

test "a token in an inode no file uses goes, and in one that is no longer whole" {
    const d = try testImage();
    defer gpa.free(d);
    @memcpy(image.inodeBytes(d, 16)[180..][0..key.len], key);
    // Attributes that are no list.
    @memcpy(image.inodeBytes(d, 14)[170..][0..key.len], key);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try expectStarred(out);
    try image.expectSealed(out);
}

test "a token or a key over what the kernel reads of the filesystem refuses the fork" {
    const Case = enum { map, times, link_past_target, free_inode, list_of_groups, tree_block, key_in_list_of_groups, key_in_fields };
    const pem = "-----BEGIN RSA PRIVATE KEY-----\nTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n";
    for (std.enums.values(Case)) |case| {
        const d = try testImage();
        defer gpa.free(d);
        try image.makeLink(d, 15, 40, "page", "task-admin-list.tsx", 0);
        image.writeInodeTree(d, 17, 0x8180, block_size, 1, 46, &.{.{ .start = 47, .len = 1 }}, 1);
        image.setInodeUsed(d, 17, true);
        for ([_]u64{ 46, 47 }) |b| image.setBlockUsed(d, b, true);
        var goes = false;
        switch (case) {
            .map => @memcpy(image.inodeBytes(d, 14)[76..][0..24], key[0..24]),
            .times => @memcpy(image.inodeBytes(d, 14)[132..][0..40], key),
            // The kernel reads a target to its end and nothing of what is after it.
            .link_past_target => {
                @memcpy(image.inodeBytes(d, 15)[80..][0..16], key[0..16]);
                goes = true;
            },
            .free_inode => {
                @memcpy(image.inodeBytes(d, 16)[60..][0..key.len], key);
                goes = true;
            },
            .list_of_groups => @memcpy(blockOf(d, image.gdt_block)[2000..][0..key.len], key),
            .tree_block => @memcpy(blockOf(d, 46)[2000..][0..key.len], key),
            .key_in_list_of_groups => @memcpy(blockOf(d, image.gdt_block)[2000..][0..pem.len], pem),
            .key_in_fields => @memcpy(image.inodeBytes(d, 14)[132..][0..pem.len], pem),
        }
        image.sealAll(d);
        errdefer std.debug.print("{t}\n", .{case});
        if (!goes) {
            const in_fields = switch (case) {
                .map, .times, .key_in_fields => true,
                else => false,
            };
            try testing.expectError(if (in_fields) error.LoginInFields else error.Overwritten, scrubbed(d));
            continue;
        }
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try image.expectSealed(out);
    }
}

test "an active bitmap that spells a token refuses the fork, and unused bitmap padding is erased" {
    // Active block bitmap (bpg = 32768 -> active_bytes = 4096) holding a token refuses the fork.
    {
        const d = try testImage();
        defer gpa.free(d);
        @memcpy(blockOf(d, image.bbitmap_block)[2000..][0..key.len], key);
        image.sealAll(d);
        try expectRefused(error.Overwritten, d);
    }
    // Unused trailing inode bitmap padding (ipg = 64 -> active_bytes = 8) holding a token is erased.
    {
        const d = try testImage();
        defer gpa.free(d);
        @memcpy(blockOf(d, image.ibitmap_block)[2000..][0..key.len], key);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try image.expectSealed(out);
    }
}

test "four bytes of a prefix among the filesystem's own numbers are left as they are" {
    const d = try testImage();
    defer gpa.free(d);
    // A time, an active bitmap byte range, and the unused room of a list of groups, by chance.
    @memcpy(image.inodeBytes(d, 14)[132..136], "ghp_");
    @memcpy(blockOf(d, image.bbitmap_block)[2000..2004], "gho_");
    @memcpy(blockOf(d, image.gdt_block)[2000..2004], "ghs_");
    image.sealAll(d);
    try expectKept(d);
}

test "a removed file's inode keeps a checksum that holds, in a block where no inode is in use" {
    const d = try testImage();
    defer gpa.free(d);
    // The last inode of the table, with the time 2020-09-27 10:24:39 UTC, which spells a prefix, and
    // no other of its block in use.
    const ino = image.inodes;
    image.writeInode(d, ino, 0x81A4, 0, 0, 0, 0, 7);
    @memcpy(image.inodeBytes(d, ino)[12..16], "ghp_");
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try testing.expect(!std.mem.eql(u8, image.inodeBytes(out, ino)[12..16], "ghp_"));
    try image.expectSealed(out);
}

test "a private key that runs into a block of names is erased up to its last line" {
    const d = try testImage();
    defer gpa.free(d);
    // In a block in use that no file names, before the folder's. One byte alone shows the end of the
    // last line, which stays.
    const last = "\nQUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5QUJDREVGR0hJSktM\n";
    const cut = "-----BEGIN RSA PRIVATE KEY-----\nTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0" ++ last;
    @memcpy(blockOf(d, 39)[block_size - cut.len ..], cut);
    image.setBlockUsed(d, 39, true);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "TUlJ") == null);
    try testing.expect(std.mem.endsWith(u8, blockOf(out, 39), "*" ++ last));
    try testing.expectEqualSlices(u8, blockOf(d, 40), blockOf(out, 40));
}

test "what lies before a block of names on the disk is erased up to it" {
    const d = try testImage();
    defer gpa.free(d);
    // A file's last bytes are the start of a token, and the next block on the disk is a link's
    // target.
    const target = "admin-list/of/pages/that/are/kept/in/a/folder/of/their/own/for/the/app";
    try image.makeLink(d, 15, 40, "lock", target, 44);
    try image.makeFile(d, 16, 43, 40, "end.txt", "");
    @memcpy(blockOf(d, 43)[block_size - 7 ..], "sk-ant-");
    std.mem.writeInt(u32, image.inodeBytes(d, 16)[4..8], block_size, .little);
    image.sealAll(d);
    const out = try scrubbed(d);
    defer gpa.free(out);
    try testing.expectEqualSlices(u8, blockOf(d, 44), blockOf(out, 44));
    try testing.expect(std.mem.indexOf(u8, out, "sk-ant-") == null);
}

fn expectRefused(want: anyerror, d: []const u8) !void {
    if (scrubbed(d)) |out| {
        gpa.free(out);
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(want, err);
}

test "HIGH-1: forged EXT4_INLINE_DATA_FL on file, directory, or orphan fails closed with error.Feature" {
    // Case 1: forged inline_flag on regular file.
    {
        const d = try testImage();
        defer gpa.free(d);
        try image.makeDir(d, 15, 42, image.root_ino, image.root_block, "root");
        try image.makeDir(d, 16, 43, 15, 42, ".codex");
        try image.makeFile(d, 17, 44, 43, "auth.json", "{\"t\":\"secret-login\"}");
        const ino = image.inodeBytes(d, 17);
        std.mem.writeInt(u32, ino[32..36], ext4.le32(ino, 32) | ext4.inline_flag, .little);
        try expectRefused(error.Feature, d);
    }
    // Case 2: forged inline_flag on directory.
    {
        const d = try testImage();
        defer gpa.free(d);
        const ino = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, ino[32..36], ext4.le32(ino, 32) | ext4.inline_flag, .little);
        try expectRefused(error.Feature, d);
    }
    // Case 3: forged inline_flag on orphan file.
    {
        const d = try testImage();
        defer gpa.free(d);
        image.writeInode(d, 18, 0x8180, 64, 0, 45, 1, 1);
        image.setInodeUsed(d, 18, true);
        image.setBlockUsed(d, 45, true);
        const ino = image.inodeBytes(d, 18);
        std.mem.writeInt(u32, ino[32..36], ext4.le32(ino, 32) | ext4.inline_flag, .little);
        std.mem.writeInt(u32, d[1024 + 0xE8 ..][0..4], 18, .little);
        try expectRefused(error.Feature, d);
    }
    // Case 4: non-extent symlink with external block returns its 1-block extent.
    {
        const d = try testImage();
        defer gpa.free(d);
        const long_target = "/usr/local/share/a-very-long-symlink-target-exceeding-sixty-bytes-in-length";
        try image.makeLink(d, 19, 40, "extlink", long_target, 46);
        const raw = image.inodeBytes(d, 19);
        std.mem.writeInt(u32, raw[32..36], 0, .little);
        @memset(raw[40..100], 0);
        std.mem.writeInt(u32, raw[40..44], 46, .little);
        var mem: image.MemReader = .{ .img = d };
        var geo = try ext4.Geo.parse(gpa, d[1024..2048], mem.reader());
        defer geo.deinit(gpa);
        const inode = try ext4.Inode.parse(raw);
        var exts: [4]ext4.Extent = undefined;
        var tree: [4]u64 = undefined;
        const got = try ext4.extents(&geo, &inode, mem.reader(), &exts, &tree);
        try testing.expectEqual(@as(usize, 1), got.extents);
        try testing.expectEqual(@as(u64, 46), exts[0].pblk);
    }
}

test "HIGH-2: forged dx_node and HTree slack are scrubbed/refused and valid metadata_csum HTree stays sealed" {
    // Case 1: forged dx_node (limit=1, count=1) with token in trailing slack after dx_tail -> erased!
    {
        const d = try testImage();
        defer gpa.free(d);
        image.writeInodeExtents(d, 13, 0x41ED, 2 * block_size, 2, &.{ .{ 40, 1 }, .{ 42, 1 } }, 1);
        image.setBlockUsed(d, 42, true);
        const inode = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
        const node = blockOf(d, 42);
        @memset(node, 0);
        std.mem.writeInt(u16, node[4..6], block_size, .little);
        std.mem.writeInt(u16, node[8..10], 1, .little); // limit = 1
        std.mem.writeInt(u16, node[10..12], 1, .little); // count = 1 -> x.used = x.end = 16, dx_tail = 16..24
        @memcpy(node[100..][0..key.len], key);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try image.expectSealed(out);
    }
    // Case 2: forged dx_node with ino != 0 is NOT treated as dx_node -> slack erased / KeyInName caught!
    {
        const d = try testImage();
        defer gpa.free(d);
        const inode = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
        image.writeInodeExtents(d, 13, 0x41ED, 2 * block_size, 2, &.{ .{ 40, 1 }, .{ 42, 1 } }, 1);
        image.setBlockUsed(d, 42, true);
        const node = blockOf(d, 42);
        @memset(node, 0);
        std.mem.writeInt(u32, node[0..4], 14, .little); // ino != 0!
        std.mem.writeInt(u16, node[4..6], block_size, .little);
        node[6] = 4; // name_len = 4 ("fake")
        node[7] = 1;
        @memcpy(node[8..12], "fake");
        @memcpy(node[100..][0..key.len], key);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
    }
    // Case 3: token inside 0..x.used of an HTree index block refuses with error.Overwritten!
    {
        const d = try testImage();
        defer gpa.free(d);
        const blk = blockOf(d, 40);
        @memset(blk[12..], 0);
        std.mem.writeInt(u32, blk[12..16], image.root_ino, .little);
        std.mem.writeInt(u16, blk[16..18], block_size - 12, .little);
        @memcpy(blk[18..22], "\x02\x02..");
        blk[29] = 8;
        std.mem.writeInt(u16, blk[32..34], (block_size - 32 - 8) / 8, .little);
        std.mem.writeInt(u16, blk[34..36], 8, .little);
        std.mem.writeInt(u32, blk[36..40], 1, .little);
        @memcpy(blk[40..][0..key.len], key);
        const inode = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
        image.sealAll(d);
        try expectRefused(error.Overwritten, d);
    }
    // Case 4: valid metadata_csum HTree dx_node (limit=100, count=2) with token in unused entries
    // AND slack after dx_tail -> scrubbed AND indexBlockOk remains true!
    {
        const d = try testImage();
        defer gpa.free(d);
        image.writeInodeExtents(d, 13, 0x41ED, 2 * block_size, 2, &.{ .{ 40, 1 }, .{ 42, 1 } }, 1);
        image.setBlockUsed(d, 42, true);
        const inode = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
        const node = blockOf(d, 42);
        @memset(node, 0);
        std.mem.writeInt(u16, node[4..6], block_size, .little);
        std.mem.writeInt(u16, node[8..10], 100, .little); // limit = 100 -> x.end = 808, dx_tail = 808..816
        std.mem.writeInt(u16, node[10..12], 2, .little); // count = 2 -> x.used = 24
        std.mem.writeInt(u32, node[12..16], 1, .little);
        @memcpy(node[100..][0..key.len], key);
        @memcpy(node[900..][0..key.len], key);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        const seed = meta_csum.seed(out[1024..2048]);
        const dir_seed = meta_csum.inodeSeed(seed, 13, ext4.le32(image.inodeBytes(out, 13), 100));
        try testing.expect(meta_csum.indexBlockOk(dir_seed, blockOf(out, 42)));
        try image.expectSealed(out);
    }
}

test "HIGH-3: token and PEM key in ibitmap trailing padding are erased and active bitmap tokens refuse" {
    const pem_key = "-----BEGIN RSA PRIVATE KEY-----\n" ++
        "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
        "-----END RSA PRIVATE KEY-----\n";
    // Case 1: trailing ibitmap padding (past ipg/8 = 8) holding token + PEM key -> erased!
    {
        const d = try testImage();
        defer gpa.free(d);
        @memcpy(blockOf(d, image.ibitmap_block)[100..][0..key.len], key);
        @memcpy(blockOf(d, image.ibitmap_block)[200..][0..pem_key.len], pem_key);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try testing.expect(std.mem.indexOf(u8, out, "TUlJRXBRSUJBQUtD") == null);
        try image.expectSealed(out);
    }
    // Case 2: active bbitmap prefix (within (bpg+7)/8 = 4096) holding token -> error.Overwritten!
    {
        const d = try testImage();
        defer gpa.free(d);
        @memcpy(blockOf(d, image.bbitmap_block)[2000..][0..key.len], key);
        image.sealAll(d);
        try expectRefused(error.Overwritten, d);
    }
}

test "MEDIUM-1: refuseOver rejects headerless END PRIVATE KEY and long prefixes, keepOwn erases boot/jsb padding, and scrubInodes scrubs cross-itable-block splits" {
    const scrub_names = @import("scrub_names.zig");
    // Case 1: headerless -----END PRIVATE KEY----- in refuseOver.
    try testing.expectError(error.Overwritten, scrub_names.refuseOver("xxxx-----END PRIVATE KEY-----yyyy", 20, &scrub.login_token_prefixes));
    try testing.expectError(error.Overwritten, scrub_names.refuseOver("xxxx-----END RSA PRIVATE KEY-----yyyy", 20, &scrub.login_token_prefixes));
    // Case 2: long-prefix token (t.len > chance_max, total < 12) in refuseOver.
    try testing.expectError(error.Overwritten, scrub_names.refuseOver("xxsk-ant-\x00yy", 10, &scrub.login_token_prefixes));
    try testing.expectError(error.Overwritten, scrub_names.refuseOver("xxsk-proj-12\x00", 10, &scrub.login_token_prefixes));
    // Case 3: boot-sector (0..1024, 2048..4096) and journal-superblock (1024..4096) padding erased!
    {
        const d = try testImage();
        defer gpa.free(d);
        @memcpy(blockOf(d, 0)[100..][0..key.len], key);
        @memcpy(blockOf(d, 0)[2500..][0..key.len], key);
        @memcpy(blockOf(d, image.journal_block)[1500..][0..key.len], key);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try image.expectSealed(out);
    }
    // Case 4: token split across two adjacent dead-inode itable blocks (block 4 end -> block 5 start)!
    {
        const d = try testImage();
        defer gpa.free(d);
        // Inode 16 is the last inode of itable_block (block 4); inode 17 is the first of block 5. Both dead.
        @memcpy(blockOf(d, image.itable_block)[block_size - 2 ..], key[0..2]); // "gh"
        @memcpy(blockOf(d, image.itable_block + 1)[0 .. key.len - 2], key[2..]); // "p_0123..."
        // Also test a PEM key split across block 5 end -> block 6 start (inodes 32 and 33, both dead).
        const pem_key = "-----BEGIN RSA PRIVATE KEY-----\n" ++
            "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
            "-----END RSA PRIVATE KEY-----\n";
        const split_at = 60;
        @memcpy(blockOf(d, image.itable_block + 1)[block_size - split_at ..], pem_key[0..split_at]);
        @memcpy(blockOf(d, image.itable_block + 2)[0 .. pem_key.len - split_at], pem_key[split_at..]);
        image.sealAll(d);
        const out = try scrubbed(d);
        defer gpa.free(out);
        try expectStarred(out);
        try testing.expect(std.mem.indexOf(u8, out, "TUlJRXBRSUJBQUtD") == null);
        try image.expectSealed(out);
    }
}

test "HIGH-A: token or PEM straddling into dx_tail or primary superblock 1024..2048 refuses with error.Overwritten" {
    // Case 1: token starting in x.used..x.end (unused HTree entries) and straddling into 8-byte dx_tail.
    // Previously `erase(x.used..x.end)` starred `76..88` before `refuseCross` ran, leaving `88..92` unrefused!
    {
        const d = try testImage();
        defer gpa.free(d);
        image.writeInodeExtents(d, 13, 0x41ED, 2 * block_size, 2, &.{ .{ 40, 1 }, .{ 42, 1 } }, 1);
        image.setBlockUsed(d, 42, true);
        const inode = image.inodeBytes(d, 13);
        std.mem.writeInt(u32, inode[32..36], ext4.extents_flag | 0x1000, .little);
        const node = blockOf(d, 42);
        @memset(node, 0);
        std.mem.writeInt(u16, node[4..6], block_size, .little);
        std.mem.writeInt(u16, node[8..10], 10, .little); // limit = 10 -> x.end = 88, dx_tail = 88..96
        std.mem.writeInt(u16, node[10..12], 2, .little); // count = 2 -> x.used = 24
        std.mem.writeInt(u32, node[12..16], 1, .little);
        // Straddle x.end = 88: "ghp_01234567" in 76..88 (unused entries) and "89ab" in 88..92 (dx_tail.dt_reserved)!
        @memcpy(node[76..92], "ghp_0123456789ab");
        image.sealAll(d);
        try expectRefused(error.Overwritten, d);
    }
    // Case 2: PEM base64 lines inside primary superblock (1024..2048) with -----END PRIVATE KEY----- in 2048..4096 padding.
    {
        const d = try gpa.alloc(u8, 64 * block_size);
        defer gpa.free(d);
        try image.format(d, false);
        try image.makeDir(d, 13, 40, image.root_ino, image.root_block, "app");
        try image.makeFile(d, 14, 41, 40, "keep.txt", "kept");
        const b0 = blockOf(d, 0);
        const body = "\n" ++
            "TUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUtDTUlJRXBRSUJBQUt0\n" ++
            "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5QUJDREVGR0hJSktM";
        // Place two 64-byte base64 lines ending right at byte 2048 (strictly inside 1024..2048),
        // followed by "\n-----END RSA PRIVATE KEY-----\n" starting at byte 2048 (in 2048..4096 padding).
        @memcpy(b0[2048 - body.len .. 2048], body);
        const end_line = "\n-----END RSA PRIVATE KEY-----\n";
        @memcpy(b0[2048..][0..end_line.len], end_line);
        try expectRefused(error.Overwritten, d);
    }
}

test "MEDIUM-A: token straddling dead->live or live(no-slack)->dead inode boundary refuses with error.LoginInFields" {
    // Case 1: dead inode 15 -> live inode 16 straddling byte 256 boundary.
    {
        const d = try testImage();
        defer gpa.free(d);
        // Make inode 16 a live directory with mode 0x4141 ("AA", valid S_IFDIR | 0o501), uid "BC", size "DEFG" (valid).
        image.writeInode(d, 16, 0x4141, 0x47464544, 1, 0, 0, 1);
        std.mem.writeInt(u16, image.inodeBytes(d, 16)[2..4], 0x4342, .little); // uid = "BC"
        image.setInodeUsed(d, 16, true);
        // Dead inode 15 ends with "ghp_0123" (8 bytes, < 12) right before inode 16's "AABCDEFG" (total 16 bytes >= 12!).
        @memcpy(image.inodeBytes(d, 15)[image.inode_size - 8 ..], "ghp_0123");
        image.sealAll(d);
        try expectRefused(error.LoginInFields, d);
    }
    // Case 2: live inode 14 with in-inode xattrs (slack_from == null) -> dead inode 15 straddling byte 256 boundary.
    {
        const d = try testImage();
        defer gpa.free(d);
        // Add a valid in-inode xattr to live inode 14 whose value sits at the very end of inode 14 and ends with "gh".
        addAttribute(image.inodeBytes(d, 14)[160..], 4, 4, "a", "xxgh", .none);
        // Dead inode 15 starts with "p_0123456789abcdefghij" right at offset 0.
        @memcpy(image.inodeBytes(d, 15)[0..22], "p_0123456789abcdefghij");
        image.sealAll(d);
        try expectRefused(error.LoginInFields, d);
    }
}
