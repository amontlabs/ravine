//! The fork's scrub follows symbolic links to the logins and the host keys it removes, as the
//! computer's kernel would (`login-handling`): what a link leads to goes, and a link that leads to
//! nothing leaves nothing to remove. The last test holds the scrub to a plain model of the kernel's
//! path lookup, on random folders, files and links.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const scrub = @import("scrub.zig");
const testing = std.testing;
const gpa = testing.allocator;
const block_size = ext4.block_size;

const secret = "{\"refresh_token\":\"rt_codexsecret\"}";
const host_key = "a host key";

/// `text` written `n` times.
fn times(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    return @ptrCast(&@as([n][text.len]u8, @splat(text[0..text.len].*)));
}

fn inodeBytes(d: []u8, ino: u32) []u8 {
    return d[image.itable_block * block_size + (ino - 1) * image.inode_size ..][0..image.inode_size];
}

/// A disk scrubbed on a simulated machine.
const Scrubbed = struct {
    sim: io_mod.SimStorageIo,

    fn run(d: []const u8) !Scrubbed {
        var out: Scrubbed = .{ .sim = .init(gpa, 1) };
        errdefer out.sim.deinit();
        const s = out.sim.storage();
        const h = try s.create("fork.tmp", true);
        defer s.close(h);
        try s.pwrite(h, d, 0);
        try scrub.scrub(gpa, s, h, &.{"RAVINETOK-"});
        return out;
    }

    fn holds(self: *const Scrubbed, text: []const u8) bool {
        return std.mem.indexOf(u8, self.sim.contents("fork.tmp") orelse text, text) != null;
    }
};

fn refused(want: anyerror, d: []const u8) !void {
    if (Scrubbed.run(d)) |ok| {
        var made = ok;
        made.sim.deinit();
        return error.TestExpectedError;
    } else |err| try testing.expectEqual(want, err);
}

fn testImage(blocks: usize) ![]u8 {
    const d = try gpa.alloc(u8, blocks * block_size);
    errdefer gpa.free(d);
    try image.format(d, true);
    return d;
}

/// `/srv` (inode 13, block 40), `/srv/.codex/auth.json` (inode 15) and a host key in `/srv`.
fn makeSrv(d: []u8) !void {
    try image.makeDir(d, 13, 40, image.root_ino, image.root_block, "srv");
    try image.makeDir(d, 14, 41, 13, 40, ".codex");
    try image.makeFile(d, 15, 42, 41, "auth.json", secret);
    try image.makeFile(d, 16, 43, 40, "ssh_host_ed25519_key", host_key);
}

test "a login or a host key goes when any part of the path to it is a symbolic link" {
    const Case = enum { login_folder, login_file, a_home, root_home, homes, etc, ssh, key_file };
    const root = image.root_block;
    for (std.enums.values(Case)) |case| {
        const d = try testImage(64);
        defer gpa.free(d);
        try makeSrv(d);
        var gone: []const u8 = secret;
        switch (case) {
            .login_folder => {
                try image.makeDir(d, 17, 44, image.root_ino, root, "root");
                try image.makeLink(d, 18, 44, ".codex", "/srv/.codex", 0);
            },
            .login_file => {
                try image.makeDir(d, 17, 44, image.root_ino, root, "root");
                try image.makeDir(d, 19, 45, 17, 44, ".codex");
                try image.makeLink(d, 18, 45, "auth.json", "../../srv/.codex/auth.json", 0);
            },
            .a_home => {
                try image.makeDir(d, 17, 44, image.root_ino, root, "home");
                try image.makeLink(d, 18, 44, "ana", "/srv", 0);
            },
            .root_home => try image.makeLink(d, 18, root, "root", "srv", 0),
            // `/home` is `/`: `/srv` is one of the homes.
            .homes => try image.makeLink(d, 18, root, "home", "/", 0),
            .etc => {
                try image.makeDir(d, 17, 44, 13, 40, "ssh");
                try image.makeFile(d, 19, 45, 44, "ssh_host_rsa_key", "another host key");
                try image.makeLink(d, 18, root, "etc", "/srv", 0);
                gone = "another host key";
            },
            .ssh => {
                try image.makeDir(d, 17, 44, image.root_ino, root, "etc");
                try image.makeLink(d, 18, 44, "ssh", "../srv", 0);
                gone = host_key;
            },
            .key_file => {
                try image.makeDir(d, 17, 44, image.root_ino, root, "etc");
                try image.makeDir(d, 19, 45, 17, 44, "ssh");
                try image.makeLink(d, 18, 45, "ssh_host_rsa_key", "/srv/ssh_host_ed25519_key", 0);
                gone = host_key;
            },
        }
        var out = Scrubbed.run(d) catch |err| {
            std.debug.print("refused: {t}\n", .{case});
            return err;
        };
        defer out.sim.deinit();
        if (out.holds(gone)) {
            std.debug.print("still there: {t}\n", .{case});
            return error.TestUnexpectedResult;
        }
        // The one the path does not lead to stays.
        try testing.expect(out.holds(if (gone.ptr == secret.ptr) host_key else secret));
    }
}

test "a link that leads nowhere, or round in a loop, leaves the fork as it is" {
    const Case = struct { target: []const u8, second: []const u8 = "/srv" };
    const long: [300]u8 = @splat('n');
    const cases = [_]Case{
        .{ .target = "/nowhere/.codex" },
        .{ .target = "/srv/.codex/auth.json/more" },
        // A file with a slash after it is no file to the kernel.
        .{ .target = "/srv/.codex/auth.json/" },
        .{ .target = "/srv/.codex/auth.json/." },
        .{ .target = "/srv/.codex" },
        .{ .target = "auth.json" },
        .{ .target = "second", .second = "auth.json" },
        .{ .target = "/dev/null" },
        .{ .target = "/dev/null/auth.json" },
        .{ .target = "/" ++ long ++ "/.codex/auth.json" },
    };
    const root = image.root_block;
    for (cases) |c| {
        const d = try testImage(64);
        defer gpa.free(d);
        try makeSrv(d);
        try image.makeDir(d, 17, 44, image.root_ino, root, "root");
        try image.makeDir(d, 19, 45, 17, 44, ".codex");
        try image.makeLink(d, 18, 45, "auth.json", c.target, 50);
        try image.makeLink(d, 20, 45, "second", c.second, 51);
        try image.makeDir(d, 21, 46, image.root_ino, root, "dev");
        try image.makeFile(d, 22, 47, 46, "null", "");
        std.mem.writeInt(u16, inodeBytes(d, 22)[0..2], 0x21B6, .little);
        var out = Scrubbed.run(d) catch |err| {
            std.debug.print("refused: {s}\n", .{c.target});
            return err;
        };
        defer out.sim.deinit();
        if (!out.holds(secret)) {
            std.debug.print("removed: {s}\n", .{c.target});
            return error.TestUnexpectedResult;
        }
    }
}

test "a path of forty links is followed, and one of forty-one leads nowhere" {
    for ([_]u32{ 40, 41 }) |links| {
        const d = try testImage(64);
        defer gpa.free(d);
        try makeSrv(d);
        try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
        // `/root/.codex` is the first link, each names the next, and the last names the folder.
        for (0..links) |i| {
            var name: [8]u8 = undefined;
            var target: [8]u8 = undefined;
            const n = if (i == 0) ".codex" else try std.fmt.bufPrint(&name, "l{d}", .{i});
            const t = if (i + 1 == links) "/srv/.codex" else try std.fmt.bufPrint(&target, "l{d}", .{i + 1});
            try image.makeLink(d, @intCast(18 + i), 44, n, t, 0);
        }
        var out = try Scrubbed.run(d);
        defer out.sim.deinit();
        try testing.expectEqual(links == 41, out.holds(secret));
    }
}

test "a target held in a block is read, by extents or by ext2's block map" {
    for ([_]bool{ true, false }) |mapped_by_extents| {
        const d = try testImage(64);
        defer gpa.free(d);
        try makeSrv(d);
        try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
        const target = "/srv" ++ times("/../srv", 12) ++ "/.codex";
        try image.makeLink(d, 18, 44, ".codex", target, 50);
        if (!mapped_by_extents) {
            const inode = inodeBytes(d, 18);
            std.mem.writeInt(u32, inode[32..36], 0, .little);
            @memset(inode[40..100], 0);
            std.mem.writeInt(u32, inode[40..44], 50, .little);
        }
        var out = try Scrubbed.run(d);
        defer out.sim.deinit();
        try testing.expect(!out.holds(secret));
    }
}

test "a link the scrub cannot read refuses the fork" {
    const Case = enum { long_in_inode, long_in_block, hole, past_disk, map_past_disk, no_inode, broken_folder };
    for (std.enums.values(Case)) |case| {
        const d = try testImage(64);
        defer gpa.free(d);
        try makeSrv(d);
        try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
        const in_block = "/srv" ++ times("/../srv", 12) ++ "/.codex";
        try image.makeLink(d, 18, 44, ".codex", if (case == .long_in_inode or case == .broken_folder) "/srv/.codex" else in_block, 50);
        const inode = inodeBytes(d, 18);
        var want: anyerror = error.Dirent;
        switch (case) {
            .long_in_inode => std.mem.writeInt(u32, inode[4..8], 60, .little),
            .long_in_block => std.mem.writeInt(u32, inode[4..8], block_size, .little),
            .hole => std.mem.writeInt(u16, inode[42..44], 0, .little),
            .past_disk => {
                std.mem.writeInt(u32, inode[60..64], 9999, .little);
                want = error.Extent;
            },
            .map_past_disk => {
                std.mem.writeInt(u32, inode[32..36], 0, .little);
                @memset(inode[40..100], 0);
                std.mem.writeInt(u32, inode[40..44], 9999, .little);
                want = error.Extent;
            },
            .no_inode => {
                std.mem.writeInt(u32, d[44 * block_size + 24 ..][0..4], 9999, .little);
                want = error.Inode;
            },
            // The folder the link leads to has no mode: no kind of file at all.
            .broken_folder => std.mem.writeInt(u16, inodeBytes(d, 14)[0..2], 0, .little),
        }
        refused(want, d) catch |err| {
            std.debug.print("not refused: {t}\n", .{case});
            return err;
        };
    }
}

test "the scrub refuses a disk with a pipe where it looks for a folder" {
    const d = try testImage(64);
    defer gpa.free(d);
    try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
    try image.makeFile(d, 18, 45, 44, ".codex", "");
    std.mem.writeInt(u16, inodeBytes(d, 18)[0..2], 0x1180, .little);
    try refused(error.Dirent, d);
}

test "a login path that leads to one of the filesystem's own files refuses the fork, that file untouched" {
    const Case = enum { journal, orphan_file };
    for (std.enums.values(Case)) |case| {
        const d = try testImage(64);
        defer gpa.free(d);
        try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
        const ino: u32 = switch (case) {
            .journal => image.journal_ino,
            // As mke2fs makes it: one empty block, whose magic is its last eight bytes'.
            .orphan_file => orphans: {
                const sb = d[1024..2048];
                std.mem.writeInt(u32, sb[0x5C..0x60], ext4.le32(sb, 0x5C) | ext4.compat_orphan_file, .little);
                std.mem.writeInt(u32, sb[0x280..0x284], 12, .little);
                image.writeInode(d, 12, 0x8180, block_size, 1, 57, 1, 1);
                image.setInodeUsed(d, 12, true);
                image.setBlockUsed(d, 57, true);
                std.mem.writeInt(u32, d[57 * block_size + ext4.orphan_block_magic_at ..][0..4], ext4.orphan_block_magic, .little);
                break :orphans 12;
            },
        };
        // Root inside gives the file a name where a login is looked for.
        try image.addEntry(d, 44, ino, ".claude.json", 1);
        refused(error.Inode, d) catch |err| {
            std.debug.print("not refused: {t}\n", .{case});
            return err;
        };
    }
}

test "links that make the scrub read folders without end refuse the fork" {
    const d = try testImage(64 + 4096);
    defer gpa.free(d);
    const root = image.root_block;
    // `/w` holds 4096 blocks, and its one name in the last: every lookup in it reads them all.
    try image.makeDir(d, 13, 64, image.root_ino, root, "w");
    image.writeInode(d, 13, 0x41ED, 4096 * block_size, 2, 64, 4096, 1);
    for (64..64 + 4096) |b| {
        const raw = d[b * block_size ..][0..block_size];
        @memset(raw, 0);
        std.mem.writeInt(u16, raw[4..6], block_size, .little);
        image.setBlockUsed(d, b, true);
    }
    try image.makeDir(d, 14, 40, 13, 64 + 4095, "a");
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    const target = "/w" ++ times("/a/..", 800);
    try image.makeLink(d, 18, 44, ".codex", target, 50);
    try refused(error.Links, d);
}

test "one file reached by two paths is removed once, and every checksum holds" {
    const d = try testImage(64);
    defer gpa.free(d);
    const root = image.root_block;
    // `/srv/auth.json` is what root's login and ana's are links to; `/root/.claude.json` is a link
    // to `/root/.gemini/oauth_creds.json`, a login file itself.
    try image.makeDir(d, 13, 40, image.root_ino, root, "srv");
    try image.makeFile(d, 15, 42, 40, "auth.json", secret);
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeDir(d, 18, 45, 17, 44, ".codex");
    try image.makeLink(d, 19, 45, "auth.json", "/srv/auth.json", 0);
    try image.makeDir(d, 20, 46, image.root_ino, root, "home");
    try image.makeDir(d, 21, 47, 20, 46, "ana");
    try image.makeLink(d, 22, 47, ".codex", "/root/.codex", 0);
    try image.makeDir(d, 23, 48, 17, 44, ".gemini");
    try image.makeFile(d, 24, 49, 48, "oauth_creds.json", "geminisecret");
    try image.makeLink(d, 25, 44, ".claude.json", ".gemini/oauth_creds.json", 0);
    image.sealAll(d);
    var made = try Scrubbed.run(d);
    defer made.sim.deinit();
    try testing.expect(!made.holds("codexsecret") and !made.holds("geminisecret"));
    const out = try gpa.dupe(u8, made.sim.contents("fork.tmp") orelse return error.TestUnexpectedResult);
    defer gpa.free(out);
    try image.expectSealed(out);
    // Both files are on the orphan list, each once, with no link left; the links are as they were.
    const first = ext4.le32(out[1024..2048], 0xE8);
    const second = ext4.le32(inodeBytes(out, first), 20);
    try testing.expectEqual(@as(u32, 15 + 24), first + second);
    try testing.expectEqual(@as(u32, 0), ext4.le32(inodeBytes(out, second), 20));
    for ([_]u32{ 15, 24 }) |ino| try testing.expectEqual(@as(u16, 0), ext4.le16(inodeBytes(out, ino), 26));
    for ([_]u32{ 19, 22, 25 }) |ino| try testing.expectEqualSlices(u8, inodeBytes(d, ino), inodeBytes(out, ino));
}

fn own(d: []u8, ino: u32, uid: u32) void {
    std.mem.writeInt(u16, inodeBytes(d, ino)[2..4], @truncate(uid), .little);
    std.mem.writeInt(u16, inodeBytes(d, ino)[120..122], @truncate(uid >> 16), .little);
}

test "a user's link removes a file of that same user alone, and refuses the fork when it leads to another's" {
    // Ana is a user whose number does not fit in its first sixteen bits.
    const ana = 70_000;
    const bob = 1001;
    const Case = enum { ana_to_shadow, ana_to_bob, bobs_link_in_the_way, ana_to_her_own_folder, root_to_shared_folder, no_link, ana_to_a_folder_of_root, ana_in_a_home_of_root, roots_home_through_anas_link, bobs_link_to_a_file_of_ana, bobs_link_to_his_own_file, two_users_links };
    for (std.enums.values(Case)) |case| {
        const d = try testImage(64);
        defer gpa.free(d);
        const root = image.root_block;
        try image.makeDir(d, 13, 40, image.root_ino, root, "etc");
        try image.makeFile(d, 14, 41, 40, "shadow", "root:shadowsecret");
        try image.makeDir(d, 15, 42, image.root_ino, root, "home");
        try image.makeDir(d, 16, 43, 15, 42, "ana");
        own(d, 16, ana);
        try image.makeDir(d, 17, 44, image.root_ino, root, "srv");
        try image.makeFile(d, 18, 45, 44, "claude.json", secret);
        var gone = true;
        switch (case) {
            .ana_to_shadow => {
                try image.makeLink(d, 19, 43, ".claude.json", "/etc/shadow", 0);
                own(d, 19, ana);
            },
            .ana_to_bob => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/claude.json", 0);
                own(d, 19, ana);
                own(d, 18, bob);
            },
            // Root's link leads to one of bob's, which leads to a file of root.
            .bobs_link_in_the_way => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/next", 0);
                try image.makeLink(d, 20, 44, "next", "claude.json", 0);
                own(d, 20, bob);
            },
            .ana_to_her_own_folder => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/claude.json", 0);
                own(d, 19, ana);
                own(d, 18, ana);
            },
            .root_to_shared_folder => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/claude.json", 0);
                own(d, 18, bob);
            },
            .no_link => {
                try image.makeFile(d, 19, 46, 43, ".claude.json", "a file root made in ana's home");
            },
            // A home of root's that users write to: the file is its owner's, and not ana's.
            .ana_in_a_home_of_root => {
                own(d, 16, 0);
                try image.makeLink(d, 19, 43, ".claude.json", "/etc/shadow", 0);
                own(d, 19, ana);
            },
            .roots_home_through_anas_link => {
                try image.makeDir(d, 21, 47, image.root_ino, root, "root");
                try image.makeLink(d, 19, 47, ".claude.json", "/home/ana/next", 0);
                try image.makeLink(d, 20, 43, "next", "/etc/shadow", 0);
                own(d, 20, ana);
            },
            .bobs_link_to_a_file_of_ana => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/claude.json", 0);
                own(d, 19, bob);
                own(d, 18, ana);
            },
            .bobs_link_to_his_own_file => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/claude.json", 0);
                own(d, 19, bob);
                own(d, 18, bob);
            },
            // The file is of the user whose link comes last, and of the one whose link comes first.
            .two_users_links => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv/next", 0);
                try image.makeLink(d, 20, 44, "next", "claude.json", 0);
                own(d, 19, ana);
                own(d, 20, bob);
                own(d, 18, ana);
                try refused(error.Owner, d);
                own(d, 18, bob);
            },
            // Nothing there is a file to remove.
            .ana_to_a_folder_of_root => {
                try image.makeLink(d, 19, 43, ".claude.json", "/srv", 0);
                own(d, 19, ana);
                gone = false;
            },
        }
        errdefer std.debug.print("{t}\n", .{case});
        switch (case) {
            .ana_to_shadow, .ana_to_bob, .bobs_link_in_the_way, .ana_in_a_home_of_root, .roots_home_through_anas_link, .bobs_link_to_a_file_of_ana, .two_users_links => try refused(error.Owner, d),
            .ana_to_her_own_folder, .root_to_shared_folder, .ana_to_a_folder_of_root, .bobs_link_to_his_own_file => {
                var out = try Scrubbed.run(d);
                defer out.sim.deinit();
                try testing.expect(out.holds("shadowsecret"));
                try testing.expectEqual(!gone, out.holds(secret));
            },
            .no_link => {
                var out = try Scrubbed.run(d);
                defer out.sim.deinit();
                try testing.expect(!out.holds("a file root made"));
            },
        }
    }
}

/// A tree of folders, files and links as the kernel sees it, by whole paths, and its lookup written
/// the plainest way: a link's target takes its place in the text of the path, which is read again
/// from the start.
const Model = struct {
    const Node = struct {
        /// Neither is a file.
        dir: bool = false,
        link: bool = false,
        parent: usize,
        name: []const u8,
        target: []const u8 = "",
        there: bool = true,
        uid: u32 = 0,
    };
    nodes: std.ArrayList(Node) = .empty,
    a: std.mem.Allocator,
    /// The links the last lookup followed, and the files removed past one or more.
    links: usize = 0,
    past_links: usize = 0,
    /// The users whose links those were.
    users: std.ArrayList(u32) = .empty,

    fn child(m: *const Model, dir: usize, name: []const u8) ?usize {
        for (m.nodes.items, 0..) |n, i| {
            if (i != 0 and n.there and n.parent == dir and std.mem.eql(u8, n.name, name)) return i;
        }
        return null;
    }

    /// The node at `path`, a file or a folder, or null.
    fn lookup(m: *Model, whole: []const u8) !?usize {
        var path = whole;
        var links: usize = 0;
        defer m.links = links;
        m.users = .empty;
        again: while (true) {
            const must_be_dir = std.mem.endsWith(u8, path, "/") or std.mem.endsWith(u8, path, "/.") or std.mem.endsWith(u8, path, "/..");
            var at: usize = 0;
            var done: std.ArrayList(u8) = .empty;
            var parts = std.mem.tokenizeScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (!m.nodes.items[at].dir) return null;
                if (std.mem.eql(u8, part, ".")) continue;
                if (std.mem.eql(u8, part, "..")) {
                    at = m.nodes.items[at].parent;
                    try done.appendSlice(m.a, "/..");
                    continue;
                }
                const next = m.child(at, part) orelse return null;
                const n = m.nodes.items[next];
                if (n.link) {
                    links += 1;
                    if (links > 40) return null;
                    if (n.uid != 0) try m.users.append(m.a, n.uid);
                    const before = if (std.mem.startsWith(u8, n.target, "/")) "" else done.items;
                    path = try std.fmt.allocPrint(m.a, "{s}/{s}{s}", .{ before, n.target, path[parts.index..] });
                    continue :again;
                }
                at = next;
                try done.appendSlice(m.a, try std.fmt.allocPrint(m.a, "/{s}", .{part}));
            }
            if (must_be_dir and !m.nodes.items[at].dir) return null;
            return at;
        }
    }

    fn remove(m: *Model, path: []const u8) !void {
        const at = try m.lookup(path) orelse return;
        if (m.nodes.items[at].dir) return;
        for (m.users.items) |user| if (user != m.nodes.items[at].uid) return error.Owner;
        m.nodes.items[at].there = false;
        m.past_links += @intFromBool(m.links > 0);
    }

    /// Removes what the login paths `logins` of each home and the host keys lead to.
    fn removeLogins(m: *Model, logins: []const []const u8) !void {
        if (try m.lookup("/etc/ssh/")) |ssh| {
            for (m.nodes.items) |n| {
                if (n.parent != ssh or !n.there) continue;
                if (std.mem.startsWith(u8, n.name, "ssh_host_") and std.mem.endsWith(u8, n.name, "_key"))
                    try m.remove(try std.fmt.allocPrint(m.a, "/etc/ssh/{s}", .{n.name}));
            }
        }
        for (logins) |l| try m.remove(try std.fmt.allocPrint(m.a, "/root/{s}", .{l}));
        const homes = try m.lookup("/home/") orelse return;
        for (m.nodes.items, 0..) |n, i| {
            if (i == 0 or n.parent != homes) continue;
            for (logins) |l| try m.remove(try std.fmt.allocPrint(m.a, "/home/{s}/{s}", .{ n.name, l }));
        }
    }
};

test "the scrub removes the files a plain lookup of each login path finds, whatever the links" {
    const names = [_][]const u8{ "etc", "ssh", "root", "home", ".codex", ".claude", "auth.json", ".credentials.json", ".claude.json", ".gemini", "oauth_creds.json", "ssh_host_a_key", "ssh_host_b_key", "ana", "x" };
    const logins = [_][]const u8{ ".codex/auth.json", ".claude/.credentials.json", ".claude.json", ".gemini/oauth_creds.json" };
    var prng = std.Random.DefaultPrng.init(0x11d5);
    const r = prng.random();
    var gone: usize = 0;
    var through_links: usize = 0;
    var refusals: usize = 0;
    for (0..1600) |round| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const d = try testImage(160);
        defer gpa.free(d);
        var m: Model = .{ .a = a };
        try m.nodes.append(a, .{ .dir = true, .parent = 0, .name = "" });
        // Node i is inode 10 + i, and what it holds lies in block 100 + i.
        const count = 6 + r.uintLessThan(usize, 44);
        // In half of the disks, some of it belongs to users.
        const users = round % 2 == 0;
        for (1..count) |i| {
            const parent = for (0..64) |_| {
                const p = r.uintLessThan(usize, i);
                if (m.nodes.items[p].dir) break p;
            } else 0;
            // The names the scrub looks for come where it looks for them more often than not.
            const usual: []const []const u8 = if (parent == 0)
                names[0..4]
            else if (std.mem.eql(u8, m.nodes.items[parent].name, "etc"))
                names[1..2]
            else if (std.mem.eql(u8, m.nodes.items[parent].name, "ssh"))
                names[11..13]
            else if (std.mem.eql(u8, m.nodes.items[parent].name, "home"))
                names[13..15]
            else
                names[4..11];
            const name = if (r.uintLessThan(u8, 4) != 0) usual[r.uintLessThan(usize, usual.len)] else names[r.uintLessThan(usize, names.len)];
            if (m.child(parent, name) != null) {
                try m.nodes.append(a, .{ .parent = 0, .name = "", .there = false });
                continue;
            }
            const ino: u32 = @intCast(10 + i);
            const pino: u32 = if (parent == 0) image.root_ino else @intCast(10 + parent);
            const pblock: u64 = if (parent == 0) image.root_block else 100 + parent;
            const looks_like_file = std.mem.endsWith(u8, name, ".json") or std.mem.endsWith(u8, name, "_key");
            const kind = r.uintLessThan(u8, 10);
            if (kind < 4) {
                var target: std.ArrayList(u8) = .empty;
                if (r.boolean()) try target.append(a, '/');
                for (0..1 + r.uintLessThan(usize, 4)) |k| {
                    if (k > 0) try target.appendSlice(a, if (r.uintLessThan(u8, 8) == 0) "//" else "/");
                    try target.appendSlice(a, switch (r.uintLessThan(u8, 8)) {
                        0 => ".",
                        1, 2 => "..",
                        else => names[r.uintLessThan(usize, names.len)],
                    });
                }
                if (r.uintLessThan(u8, 8) == 0) try target.append(a, '/');
                // A target of 60 bytes and more lies in a block of its own.
                if (r.uintLessThan(u8, 4) == 0) try target.insertSlice(a, 0, times("./", 30));
                try image.makeLink(d, ino, pblock, name, target.items, 100 + i);
                try m.nodes.append(a, .{ .link = true, .parent = parent, .name = name, .target = target.items });
            } else if (looks_like_file == (kind != 9)) {
                try image.makeFile(d, ino, 100 + i, pblock, name, try std.fmt.allocPrint(a, "content of node {d}.", .{i}));
                try m.nodes.append(a, .{ .parent = parent, .name = name });
            } else {
                try image.makeDir(d, ino, 100 + i, pino, pblock, name);
                try m.nodes.append(a, .{ .dir = true, .parent = parent, .name = name });
            }
        }
        if (users) for (m.nodes.items[1..], 1..) |*n, i| {
            if (n.name.len == 0 or r.boolean()) continue;
            n.uid = 1000 + r.uintLessThan(u32, 2);
            own(d, @intCast(10 + i), n.uid);
        };
        const was = m.nodes.items.len;
        const refuses = if (m.removeLogins(&logins)) |_| false else |err| switch (err) {
            error.Owner => true,
            else => |e| return e,
        };
        refusals += @intFromBool(refuses);
        try testing.expectEqual(was, m.nodes.items.len);
        errdefer std.debug.print("round {d}\n", .{round});
        if (refuses) {
            try refused(error.Owner, d);
            continue;
        }
        var out = try Scrubbed.run(d);
        defer out.sim.deinit();
        for (m.nodes.items, 0..) |n, i| {
            if (n.dir or n.link or n.name.len == 0) continue;
            const text = try std.fmt.allocPrint(a, "content of node {d}.", .{i});
            if (out.holds(text) != n.there) {
                std.debug.print("round {d}: node {d} {s} expected {s}\n", .{ round, i, n.name, if (n.there) "kept" else "removed" });
                return error.TestUnexpectedResult;
            }
            if (n.there) continue;
            gone += 1;
        }
        through_links += m.past_links;
    }
    // Files went, and some of them past a link.
    errdefer std.debug.print("{d} files went, {d} past links, {d} disks refused\n", .{ gone, through_links, refusals });
    try testing.expect(gone > 300);
    try testing.expect(through_links > 50);
    try testing.expect(refusals > 10);
}

test "a folder's block with a wrong checksum on the way to a login refuses the fork" {
    // `/root/.codex` is a link to `/srv/.codex`, and `/srv` has an index in its first block, its
    // names in the second.
    const d = try testImage(64);
    defer gpa.free(d);
    try makeSrv(d);
    try image.makeDir(d, 17, 44, image.root_ino, image.root_block, "root");
    try image.makeLink(d, 18, 44, ".codex", "/srv/.codex", 0);
    const index = d[40 * block_size ..][0..block_size];
    const names = d[46 * block_size ..][0..block_size];
    names.* = index.*;
    // The second block has no "." and "..": their entries name nothing.
    @memset(names[0..4], 0);
    @memset(names[12..16], 0);
    @memset(index[12..], 0);
    std.mem.writeInt(u32, index[12..16], image.root_ino, .little);
    std.mem.writeInt(u16, index[16..18], block_size - 12, .little);
    @memcpy(index[18..22], "\x02\x02..");
    index[29] = 8;
    std.mem.writeInt(u16, index[32..34], (block_size - 32 - 8) / 8, .little);
    std.mem.writeInt(u16, index[34..36], 1, .little);
    std.mem.writeInt(u32, index[36..40], 1, .little);
    image.writeInodeExtents(d, 13, 0x41ED, 2 * block_size, 2, &.{ .{ 40, 1 }, .{ 46, 1 } }, 1);
    image.setBlockUsed(d, 46, true);
    std.mem.writeInt(u32, inodeBytes(d, 13)[32..36], ext4.extents_flag | 0x1000, .little);
    image.sealAll(d);
    var made = try Scrubbed.run(d);
    try testing.expect(!made.holds("codexsecret"));
    made.sim.deinit();
    for ([_]u64{ image.root_block, 44, 40, 46, 41 }) |b| {
        const bad = try gpa.dupe(u8, d);
        defer gpa.free(bad);
        // A bit of the first entry's kind, which no lookup reads.
        bad[b * block_size + 7] ^= 0x40;
        refused(error.Checksum, bad) catch |err| {
            std.debug.print("not refused: block {d}\n", .{b});
            return err;
        };
    }
}

test "every block read past a link counts against what links may make the scrub read" {
    const d = try testImage(1024);
    defer gpa.free(d);
    const root = image.root_block;
    // `/w` holds 300 blocks, each in a leaf of its own under one block of the tree; its name is in
    // the first, so a lookup in it reads 302 blocks and one of them is the folder's.
    const leaves = 300;
    try image.makeDir(d, 13, 400, image.root_ino, root, "w");
    try image.makeDir(d, 14, 40, 13, 400, "a");
    const put16 = struct {
        fn f(b: []u8, o: usize, v: usize) void {
            std.mem.writeInt(u16, b[o..][0..2], @intCast(v), .little);
        }
    }.f;
    const put32 = struct {
        fn f(b: []u8, o: usize, v: usize) void {
            std.mem.writeInt(u32, b[o..][0..4], @intCast(v), .little);
        }
    }.f;
    const top = d[50 * block_size ..][0..block_size];
    put16(inodeBytes(d, 13), 46, 2);
    put32(inodeBytes(d, 13), 56, 50);
    put16(inodeBytes(d, 13), 60, 0);
    put16(top, 0, 0xF30A);
    put16(top, 2, leaves);
    put16(top, 4, 340);
    put16(top, 6, 1);
    for (0..leaves) |i| {
        const leaf = d[(60 + i) * block_size ..][0..block_size];
        put32(top, 12 + 12 * i, i);
        put32(top, 16 + 12 * i, 60 + i);
        put16(leaf, 0, 0xF30A);
        put16(leaf, 2, 1);
        put16(leaf, 4, 340);
        put32(leaf, 12, i);
        put16(leaf, 16, 1);
        put32(leaf, 20, 400 + i);
        if (i > 0) put16(d[(400 + i) * block_size ..][0..block_size], 4, block_size);
        for ([_]usize{ 60 + i, 400 + i }) |b| image.setBlockUsed(d, b, true);
    }
    image.setBlockUsed(d, 50, true);
    try image.makeDir(d, 17, 44, image.root_ino, root, "root");
    try image.makeLink(d, 18, 44, ".codex", "/w" ++ times("/a/..", 800) ++ "/a/../../root/more", 45);
    try image.makeLink(d, 19, 44, "more", "/w" ++ times("/a/..", 800), 46);
    try refused(error.Links, d);
}
