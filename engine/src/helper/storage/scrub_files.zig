//! The parts of a fork's scrub that read ext4's files (`scrub.zig`):
//!
//! - main's private SSH host keys (`/etc/ssh/ssh_host_*_key`) and the login files of the agents
//!   Ravine knows, under `/root` and every `/home/*`, are removed as ext4 removes a file: their
//!   blocks punched, their name dropped, one link fewer, no size, and the inode on the orphan
//!   list, every checksum written again. The fork's kernel deletes them at mount, or empties a
//!   file another hard link still names. The fork makes its own host keys and signs in on its
//!   own (`fork-identity`, `RavineLoginIsolation`'s `RemoveFile`). A symbolic link anywhere on the
//!   path to one is followed as the computer's kernel follows it, inside the image, and the file it
//!   leads to is removed where it lies; the link stays (`login-handling`). A link of
//!   root's leads anywhere. One of another user's on the way counts only when the file in the end is
//!   that same user's, and fails the scrub otherwise: a user cannot have another's file removed,
//!   and no login stays without a word;
//! - the files on the orphan list or in the orphan file, open after their last name went, have
//!   their blocks punched; a file being truncated has those past its end punched. The list stays:
//!   the fork's kernel finishes the deletions at mount and frees the blocks;
//! - every regular file is read in the order of its own blocks, so a token or a private key split
//!   across blocks that are not next to each other on the disk is overwritten on every side.
//!
//! Every directory, inode and extent tree is the guest's: each walk is bounded, a path has a
//! fixed length, and a structure the reader refuses fails the scrub.

const std = @import("std");
const io_mod = @import("io.zig");
const ext4 = @import("ext4.zig");
const meta_csum = @import("csum.zig");
const names = @import("scrub_names.zig");
const pem = @import("scrub_pem.zig");
const tokenEnd = @import("scrub_tokens.zig").tokenEnd;

const StorageIo = io_mod.StorageIo;
const block_size = ext4.block_size;
const Block = ext4.Block;

/// The most blocks of one directory read.
const dir_blocks_max = 4096;
/// The most symbolic links followed on one path: past them the kernel says the path loops.
const links_max = 40;
/// The longest target of a link kept in its inode, and of one kept in a block: the kernel keeps a
/// byte of each for the end of the text.
const target_in_inode_max = 59;
const target_in_block_max = block_size - 1;
/// The most turns of one path's lookup: each reads a name or follows a link, and a name takes a
/// byte of the path or of a target at least.
const lookup_steps_max = (links_max + 2) * block_size;
/// The most blocks read past the first link of a path, over all the paths of a disk, of whatever
/// kind: links can send each lookup through the longest directories again and again.
const linked_blocks_max = 1 << 18;
/// How many times the blocks of the disk its files may say they hold, all together.
const held_per_block = 4;
/// The most homes under `/home` scrubbed; a disk with more fails the scrub.
const homes_max = 1024;
/// The most inodes followed on the orphan list and named by the orphan file, together.
const orphans_max = 65536;
/// The most blocks of the orphan file read; mke2fs makes it a few hundred at most.
const orphan_blocks_max = 4096;
/// The most host keys removed; a disk with more fails the scrub.
const host_keys_max = 64;
/// The longest name of a file.
const name_max = 255;
/// The flag of an inode that counts its blocks in blocks of the filesystem, not of 512 bytes.
const huge_file_flag = 0x40000;
pub const root_ino = 2;
const root_uid = 0;
/// The flag of a directory with an index.
const index_flag = 0x1000;
/// The lowest number ext4 gives the first inode of a file: those before are its own.
const first_ino_min = 11;

pub const Error = io_mod.Error || ext4.Error || names.Error || error{
    OutOfMemory,
    TooMany,
    /// The orphan list loops, names no inode, or is longer than any filesystem's; or the orphan
    /// file is not a file, has a block with no magic, or names an inode past the filesystem.
    Orphans,
    /// The links on the paths of logins and host keys make the scrub read more than
    /// `linked_blocks_max` blocks.
    Links,
    /// A link on a login's path is a user's, not root's, and the file it leads to in the end is not
    /// that user's.
    Owner,
    /// On a filesystem that keeps metadata checksums, a block to change has no checksum or a
    /// wrong one: the scrub does not seal what it cannot trust.
    Checksum,
};

/// What the scrub was at, for the line that says why it refused a disk: words of Ravine's own and an
/// inode of the image. The names on the disk are the guest's and may hold a login: none is kept
/// here.
pub const Where = struct {
    pub const Step = enum { filesystem, journal, open_deleted_files, logins, files, free_blocks, whole_disk };

    step: Step = .filesystem,
    look: ?Look = null,
    /// The inode read last on the way: of the image, 0 for none.
    ino: u32 = 0,

    fn at(w: *Where, look: Look) void {
        w.look = look;
        w.ino = root_ino;
    }

    pub fn enter(w: *Where, step: Step) void {
        w.* = .{ .step = step };
    }

    /// Says where the scrub was.
    pub fn write(w: *const Where, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll(switch (w.step) {
            .filesystem => "reading the filesystem's layout",
            .journal => "replaying the journal",
            .open_deleted_files => "emptying the files deleted while open",
            .logins => "looking for logins and host keys",
            .files => "reading the files for tokens and keys",
            .free_blocks => "emptying the free blocks",
            .whole_disk => "reading the whole disk for tokens and keys",
        });
        if (w.look) |look| switch (look) {
            .host_keys => try out.writeAll(", the host keys in /etc/ssh"),
            .homes => try out.writeAll(", the homes in /home"),
            .of_root => |login| try out.print(", {s} of root", .{login.path()}),
            .of_home => |login| try out.print(", {s} in a home", .{login.path()}),
        };
        if (w.ino != 0) try out.print(", inode {d}", .{w.ino});
    }
};

/// The login files of the agents Ravine knows, under a home.
const Login = enum {
    codex,
    claude_credentials,
    claude,
    gemini,

    fn path(login: Login) []const u8 {
        return switch (login) {
            .codex => ".codex/auth.json",
            .claude_credentials => ".claude/.credentials.json",
            .claude => ".claude.json",
            .gemini => ".gemini/oauth_creds.json",
        };
    }
};

/// What a path of the scrub is looked up for.
const Look = union(enum) {
    host_keys,
    homes,
    of_root: Login,
    of_home: Login,
};

/// Counts the blocks read through it.
pub const Counter = struct {
    from: ext4.Reader,
    blocks: u64 = 0,

    fn read(ctx: *anyopaque, b: u64, out: *Block) ext4.Error!void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.blocks += 1;
        return self.from.get(b, out);
    }

    fn reader(self: *Counter) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

pub const Fs = struct {
    gpa: std.mem.Allocator,
    s: StorageIo,
    h: io_mod.Handle,
    geo: *const ext4.Geo,
    reader: ext4.Reader,
    /// The filesystem keeps metadata checksums, from this seed.
    sums: bool,
    seed: u32,
    /// The superblock as the scrub leaves it: the orphan list grows as files are removed.
    sb: [1024]u8,
    /// The inodes on the orphan list.
    orphans: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The orphan file, once `checkOrphanFile` found it whole; 0 before, or when there is none.
    orphan_file: u32 = 0,
    /// The blocks the files read so far say they hold (`count`).
    held: u64 = 0,
    /// The blocks of names, targets and attributes: scrubbed by their own form, and by nothing else.
    kept: std.DynamicBitSetUnmanaged,
    /// What the scrub is at.
    where: *Where,
    /// Every block the scrub reads by itself is read through it.
    counter: *Counter,
    /// The path looked up went past a link: what is read until the next path counts.
    past_link: bool = false,
    /// The blocks read past links, and the counter when they were last added.
    linked_blocks: u64 = 0,
    counted: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, s: StorageIo, h: io_mod.Handle, geo: *const ext4.Geo, counter: *Counter, sb: []const u8, where: *Where) Error!Fs {
        return .{
            .gpa = gpa,
            .s = s,
            .h = h,
            .geo = geo,
            .reader = counter.reader(),
            .counter = counter,
            .sums = meta_csum.metadataCsum(sb),
            .seed = meta_csum.seed(sb),
            .sb = sb[0..1024].*,
            .kept = try .initEmpty(gpa, @intCast(geo.blocks_count)),
            .where = where,
        };
    }

    pub fn deinit(self: *Fs) void {
        self.kept.deinit(self.gpa);
        self.orphans.deinit(self.gpa);
    }

    /// Whether inode `ino` is marked in use in its group's inode bitmap.
    fn allocated(self: *Fs, ino: u32) Error!bool {
        const g = (ino - 1) / self.geo.ipg;
        if (g >= self.geo.groups.len) return false;
        if (self.geo.groups[g].flags & ext4.bg_inode_uninit != 0) return false;
        var bitmap: Block = undefined;
        try self.reader.get(self.geo.groups[g].ibitmap, &bitmap);
        const i = (ino - 1) % self.geo.ipg;
        return bitmap[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
    }

    fn lastOrphan(self: *const Fs) u32 {
        return ext4.le32(&self.sb, 0xE8);
    }

    /// Puts `ino` at the head of the orphan list, its next in its deletion time, and writes the
    /// superblock with its checksum.
    fn addOrphan(self: *Fs, ino: u32, inode: []u8) Error!void {
        std.mem.writeInt(u32, inode[20..24], self.lastOrphan(), .little);
        std.mem.writeInt(u32, self.sb[0xE8..0xEC], ino, .little);
        if (self.sums) meta_csum.sealSuper(&self.sb);
        try self.s.pwrite(self.h, &self.sb, 1024);
        try self.orphans.put(self.gpa, ino, {});
    }

    const Loaded = struct { inode: ext4.Inode, block: u64, off: usize };

    fn load(self: *Fs, ino: u32, raw: *Block) Error!Loaded {
        const loc = try self.geo.inodeLoc(ino);
        try self.reader.get(loc.block, raw);
        return .{ .inode = try ext4.Inode.parse(raw[loc.off..][0..self.geo.inode_size]), .block = loc.block, .off = loc.off };
    }

    /// Adds what was read since the last call to what links made the scrub read, once the path went
    /// past one.
    fn spend(self: *Fs) Error!void {
        const read = self.counter.blocks - self.counted;
        self.counted = self.counter.blocks;
        if (!self.past_link) return;
        self.linked_blocks += read;
        if (self.linked_blocks > linked_blocks_max) return error.Links;
    }

    /// Counts `n` blocks that a file says it holds, before they are read. A block belongs to one
    /// file, and the scrub reads a file at most twice, so past `held_per_block` times the disk's
    /// blocks the files are forged, and reading each would never end.
    fn count(self: *Fs, n: u64) Error!void {
        self.held += n;
        if (self.held > held_per_block * self.geo.blocks_count) return error.Extent;
    }

    /// The extents of `inode`, in the order of its blocks, one at a time: a file may be in half as
    /// many pieces as the disk has blocks. As `ext4.extents`, it finds none in a link held in its
    /// inode, a device or inline data.
    fn piecesOf(self: *Fs, inode: *const ext4.Inode) Error!Pieces {
        var p: Pieces = .{ .fs = self };
        if (inode.flags & ext4.inline_flag != 0) return p;
        if (inode.flags & ext4.extents_flag == 0) {
            if (std.mem.allEqual(u8, &inode.iblock, 0)) return p;
            switch (inode.kind()) {
                .link, .other => return p,
                .dir, .file => return error.Extent,
            }
        }
        @memcpy(p.nodes[0].bytes[0..inode.iblock.len], &inode.iblock);
        try p.enter(inode.iblock.len, null);
        return p;
    }

    /// Calls `visit` with each live entry of directory `dir`, and the block that holds it, until
    /// it returns true. On a filesystem that keeps metadata checksums a block must hold its own,
    /// made from the directory's number, as the kernel asks: an entry of a damaged block, or of
    /// another directory's, could lead a login's path to a file that is no login.
    fn entries(self: *Fs, dir: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), u64, ext4.Dirent) Error!bool) Error!void {
        var raw: Block = undefined;
        const d = try self.load(dir, &raw);
        switch (d.inode.kind()) {
            .dir => {},
            .file, .link, .other => return error.Dirent,
        }
        var tree: [ext4.extents_max]u64 = undefined;
        var exts: [ext4.extents_max]ext4.Extent = undefined;
        const got = try ext4.extents(self.geo, &d.inode, self.reader, &exts, &tree);
        const dir_seed = meta_csum.inodeSeed(self.seed, dir, d.inode.generation);
        const indexed = d.inode.flags & index_flag != 0;
        var seen: usize = 0;
        var block: Block = undefined;
        for (exts[0..got.extents]) |e| {
            for (0..e.len) |k| {
                seen += 1;
                if (seen > dir_blocks_max) return error.TooMany;
                try self.reader.get(e.pblk + k, &block);
                try self.spend();
                if (self.sums) {
                    // An index's blocks are the first, and those with one unused entry as long as
                    // the block.
                    const index = indexed and (e.lblk + k == 0 or ext4.le16(&block, 4) == block_size);
                    const whole = if (index) meta_csum.indexBlockOk(dir_seed, &block) else meta_csum.hasDirTail(&block) and meta_csum.dirBlockOk(dir_seed, &block);
                    if (!whole) return error.Checksum;
                }
                var it: ext4.Dirents = .{ .block = &block };
                while (try it.next()) |entry| {
                    if (try visit(ctx, e.pblk + k, entry)) return;
                }
            }
        }
    }

    const Found = struct { ino: u32, block: u64 };

    /// The entry named `name` in directory `dir`, of inode `ino` when that is given, and the block
    /// that holds it. Null when there is none.
    fn find(self: *Fs, dir: u32, name: []const u8, ino: ?u32) Error!?Found {
        const Find = struct {
            name: []const u8,
            ino: ?u32,
            found: ?Found = null,
            fn visit(f: *@This(), b: u64, e: ext4.Dirent) Error!bool {
                if (e.ino != f.ino orelse e.ino or !std.mem.eql(u8, e.name, f.name)) return false;
                f.found = .{ .ino = e.ino, .block = b };
                return true;
            }
        };
        var f: Find = .{ .name = name, .ino = ino };
        self.entries(dir, &f, Find.visit) catch |err| switch (err) {
            // A lookup in a directory of more blocks than are read says the directory is broken.
            error.TooMany => return error.Dirent,
            else => |e| return e,
        };
        return f.found;
    }

    /// The users other than root who made the links on a path.
    const Users = union(enum) {
        none,
        one: u32,
        /// Two or more: no file is of each of them.
        many,

        fn with(users: Users, uid: u32) Users {
            if (uid == root_uid) return users;
            return switch (users) {
                .none => .{ .one = uid },
                .one => |other| if (other == uid) users else .many,
                .many => .many,
            };
        }

        /// Whether their links may have a file of `owner` removed.
        fn mayRemove(users: Users, owner: u32) bool {
            return switch (users) {
                .none => true,
                .one => |uid| uid == owner,
                .many => false,
            };
        }
    };

    /// Where a path leads: inode `ino`, and the directory and the name it lies under there. The
    /// root, and a path that ends with a slash or a dot, has no name.
    const Place = struct {
        ino: u32,
        dir: u32,
        /// Whose links lie on the way, root's left out.
        made_by: Users = .none,
        name_buf: [name_max]u8 = undefined,
        name_len: usize = 0,

        fn name(p: *const Place) []const u8 {
            return p.name_buf[0..p.name_len];
        }
    };

    /// Where `path` leads in the image, from its root, as the computer's kernel looks it up: a
    /// link's target takes the link's place in the path, from the root when it starts with a slash
    /// and from the link's own directory otherwise; `..` goes back to the directory before, and at
    /// the root stays there. Null when the path leads nowhere: a part is missing or too long to
    /// name a file, a file has a part or a slash after it, or more than `links_max` links lie on
    /// it. What cannot be read is an error, and so is anything on the path itself, no link
    /// followed yet, that is neither a directory, a file nor a link where a directory should be.
    fn resolve(self: *Fs, path: []const u8, look: Look) Error!?Place {
        self.where.at(look);
        try self.spend();
        self.past_link = false;
        // What is left of the path to look up, and the directories it went through, the root first.
        var rest = try self.gpa.dupe(u8, path);
        defer self.gpa.free(rest);
        var dirs: std.ArrayList(u32) = .empty;
        defer dirs.deinit(self.gpa);
        try dirs.append(self.gpa, root_ino);
        var at: usize = 0;
        var links: u32 = 0;
        var made_by: Users = .none;
        for (0..lookup_steps_max) |_| {
            try self.spend();
            while (at < rest.len and rest[at] == '/') at += 1;
            const dir = dirs.items[dirs.items.len - 1];
            if (at == rest.len) return .{ .ino = dir, .dir = dir };
            const end = std.mem.indexOfScalarPos(u8, rest, at, '/') orelse rest.len;
            const part = rest[at..end];
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
                if (part.len == 2 and dirs.items.len > 1) _ = dirs.pop();
                at = end;
                continue;
            }
            if (part.len > name_max) return null;
            const ino = (try self.find(dir, part, null) orelse return null).ino;
            self.where.ino = ino;
            if (self.reserved(ino)) return error.Inode;
            var raw: Block = undefined;
            const f = try self.load(ino, &raw);
            switch (f.inode.kind()) {
                .dir => {
                    try dirs.append(self.gpa, ino);
                    at = end;
                },
                .link => {
                    links += 1;
                    if (links > links_max) return null;
                    try self.spend();
                    self.past_link = true;
                    made_by = made_by.with(ownerOf(raw[f.off..]));
                    var held: Block = undefined;
                    const target = try self.linkTarget(&f.inode, raw[f.off..][0..self.geo.inode_size], &held);
                    if (target[0] == '/') dirs.shrinkRetainingCapacity(1);
                    const joined = try std.mem.concat(self.gpa, u8, &.{ target, rest[end..] });
                    self.gpa.free(rest);
                    rest = joined;
                    at = 0;
                },
                .file, .other => {
                    if (!known(f.inode.mode)) return error.Dirent;
                    if (end != rest.len) return switch (f.inode.kind()) {
                        .other => if (links == 0) error.Dirent else null,
                        .file, .dir, .link => null,
                    };
                    var place: Place = .{ .ino = ino, .dir = dir, .made_by = made_by, .name_len = part.len };
                    @memcpy(place.name_buf[0..part.len], part);
                    return place;
                },
            }
        }
        return error.Links;
    }

    /// The user the inode of bytes `bytes` belongs to.
    fn ownerOf(bytes: []const u8) u32 {
        return ext4.le16(bytes, 2) | @as(u32, ext4.le16(bytes, 120)) << 16;
    }

    /// Whether inode `ino` is the filesystem's own, as its journal, its resize inode or its orphan
    /// file: the kernel opens none of them by a name, and one emptied as a login leaves a
    /// filesystem that does not mount.
    fn reserved(self: *const Fs, ino: u32) bool {
        if (ino == root_ino) return false;
        const first = @max(first_ino_min, ext4.le32(&self.sb, 0x54));
        return ino < first or ino == self.geo.orphan_ino or ino == self.geo.journal_ino;
    }

    /// Whether `mode` is one of a file, a device, a pipe or a socket: an inode of no kind at all is
    /// a broken one.
    fn known(mode: u16) bool {
        return switch (mode & 0xF000) {
            0x1000, 0x2000, 0x6000, 0x8000, 0xC000 => true,
            else => false,
        };
    }

    /// Whether the target of link `inode`, whose bytes are `bytes`, lies in the inode: the link holds
    /// no block but that of its extended attributes.
    fn targetInInode(inode: *const ext4.Inode, bytes: []const u8) bool {
        const sectors = ext4.le32(bytes, 28) | @as(u64, ext4.le16(bytes, 116)) << 32;
        const attributes = ext4.le32(bytes, 104) | @as(u64, ext4.le16(bytes, 118)) << 32;
        const own = sectors * @as(u64, if (inode.flags & huge_file_flag != 0) block_size / 512 else 1);
        return own == @as(u64, if (attributes != 0) block_size / 512 else 0);
    }

    /// The first block of link `inode`, which holds its target.
    fn targetBlock(self: *Fs, inode: *const ext4.Inode) Error!u64 {
        const b: u64 = if (inode.flags & ext4.extents_flag != 0) mapped: {
            var pieces = try self.piecesOf(inode);
            const first = try pieces.next() orelse return error.Dirent;
            if (first.lblk != 0) return error.Dirent;
            break :mapped first.pblk;
        } else ext4.le32(&inode.iblock, 0);
        if (b == 0) return error.Dirent;
        if (!self.geo.within(b, 1)) return error.Extent;
        return b;
    }

    /// The target of link `inode`, whose bytes are `bytes`; one held in a block is read into `held`.
    fn linkTarget(self: *Fs, inode: *const ext4.Inode, bytes: []const u8, held: *Block) Error![]const u8 {
        const in_inode = targetInInode(inode, bytes);
        if (inode.size == 0 or inode.size > @as(u64, if (in_inode) target_in_inode_max else target_in_block_max)) return error.Dirent;
        if (inode.flags & ext4.inline_flag != 0) return error.Dirent;
        const size: usize = @intCast(inode.size);
        const target = if (in_inode) inode.iblock[0..size] else in_block: {
            try self.reader.get(try self.targetBlock(inode), held);
            break :in_block held[0..size];
        };
        if (std.mem.indexOfScalar(u8, target, 0) != null) return error.Dirent;
        return target;
    }

    /// Punches every block of `inode` from logical block `from` on.
    fn punchFrom(self: *Fs, inode: *const ext4.Inode, from: u64) Error!void {
        var pieces = try self.piecesOf(inode);
        while (try pieces.next()) |e| {
            const end = @as(u64, e.lblk) + e.len;
            if (end <= from) continue;
            const skip = if (from > e.lblk) from - e.lblk else 0;
            try self.s.punch(self.h, (e.pblk + skip) * block_size, (e.len - skip) * block_size);
        }
    }

    /// Removes the name `name` of file `ino` in directory `dir` as ext4 removes a file: its blocks
    /// punched, its size 0, one link fewer, and the inode on the orphan list. The fork's kernel
    /// finishes at mount: it deletes an inode with no link left, and truncates one that keeps
    /// another name, which reads as an empty file. Inode, directory block and superblock keep
    /// their checksums.
    fn remove(self: *Fs, dir: u32, ino: u32, name: []const u8) Error!void {
        var raw: Block = undefined;
        const f = try self.load(ino, &raw);
        switch (f.inode.kind()) {
            .file => {},
            .dir, .link, .other => return,
        }
        try self.punchFrom(&f.inode, 0);
        try self.dropName(dir, ino, name);
        // The block may have been rewritten by the name's removal: read it again.
        try self.reader.get(f.block, &raw);
        const b = raw[f.off..][0..self.geo.inode_size];
        const links = std.mem.readInt(u16, b[26..28], .little);
        std.mem.writeInt(u16, b[26..28], if (links > 0) links - 1 else 0, .little);
        std.mem.writeInt(u32, b[4..8], 0, .little);
        std.mem.writeInt(u32, b[108..112], 0, .little);
        if (!self.orphans.contains(ino)) try self.addOrphan(ino, b);
        if (self.sums) meta_csum.sealInode(self.seed, ino, b);
        try self.s.pwrite(self.h, &raw, f.block * block_size);
    }

    /// Removes the entry `name` of `ino` from directory `dir`.
    fn dropName(self: *Fs, dir: u32, ino: u32, name: []const u8) Error!void {
        const b = (try self.find(dir, name, ino) orelse return).block;
        var block: Block = undefined;
        try self.reader.get(b, &block);
        // On a checksummed filesystem the block must carry its tail and a checksum that holds:
        // a block sealed again after a change would otherwise turn a broken one into a valid one.
        var dir_seed: u32 = 0;
        if (self.sums) {
            var raw: Block = undefined;
            const d = try self.load(dir, &raw);
            dir_seed = meta_csum.inodeSeed(self.seed, dir, d.inode.generation);
            if (!meta_csum.hasDirTail(&block) or !meta_csum.dirBlockOk(dir_seed, &block)) return error.Checksum;
        }
        // The record goes to the one before it, as ext4 deletes; the first of a block is marked
        // unused with inode 0.
        var at: usize = 0;
        var prev: ?usize = null;
        const removed = for (0..block_size / 8) |_| {
            if (at + 8 > block_size) break false;
            const rec = std.mem.readInt(u16, block[at + 4 ..][0..2], .little);
            const nl = block[at + 6];
            if (rec < 8 or at + rec > block_size or 8 + @as(usize, nl) > rec) return error.Dirent;
            if (ext4.le32(&block, at) == ino and std.mem.eql(u8, block[at + 8 ..][0..nl], name)) {
                if (prev) |p| {
                    const prec = std.mem.readInt(u16, block[p + 4 ..][0..2], .little);
                    std.mem.writeInt(u16, block[p + 4 ..][0..2], prec + rec, .little);
                    @memset(block[at..][0 .. 8 + @as(usize, nl)], 0);
                } else {
                    std.mem.writeInt(u32, block[at..][0..4], 0, .little);
                    @memset(block[at + 8 ..][0..nl], 0);
                }
                break true;
            }
            prev = at;
            at += rec;
        } else false;
        if (!removed) return;
        if (self.sums) meta_csum.sealDirBlock(dir_seed, &block);
        try self.s.pwrite(self.h, &block, b * block_size);
    }

    /// Removes main's private host keys and its agents' login files, wherever their paths lead.
    pub fn removeSecrets(self: *Fs) Error!void {
        // Names first, then the removals: a removal rewrites the block being read.
        var keys: NameList = .{ .gpa = self.gpa, .max = host_keys_max, .wanted = isHostKey };
        defer keys.deinit();
        try self.list("/etc/ssh/", .host_keys, &keys);
        for (keys.names.items) |*key| try self.removeAt(&.{ "/etc/ssh/", key.slice() }, .host_keys);
        for (std.enums.values(Login)) |login| try self.removeAt(&.{ "/root/", login.path() }, .{ .of_root = login });
        var homes: NameList = .{ .gpa = self.gpa, .max = homes_max };
        defer homes.deinit();
        try self.list("/home/", .homes, &homes);
        for (homes.names.items) |*home| {
            for (std.enums.values(Login)) |login| try self.removeAt(&.{ "/home/", home.slice(), "/", login.path() }, .{ .of_home = login });
        }
        self.past_link = false;
    }

    fn isHostKey(name: []const u8) bool {
        return std.mem.startsWith(u8, name, "ssh_host_") and std.mem.endsWith(u8, name, "_key");
    }

    /// Names of a directory, those `wanted` says yes to.
    const NameList = struct {
        const Name = struct {
            buf: [name_max]u8,
            len: u8,

            fn slice(n: *const Name) []const u8 {
                return n.buf[0..n.len];
            }
        };

        gpa: std.mem.Allocator,
        max: usize,
        wanted: *const fn ([]const u8) bool = any,
        names: std.ArrayList(Name) = .empty,

        fn any(_: []const u8) bool {
            return true;
        }

        fn deinit(l: *NameList) void {
            l.names.deinit(l.gpa);
        }

        fn visit(l: *NameList, _: u64, e: ext4.Dirent) Error!bool {
            if (!l.wanted(e.name)) return false;
            if (l.names.items.len == l.max) return error.TooMany;
            const n = try l.names.addOne(l.gpa);
            n.len = @intCast(e.name.len);
            @memcpy(n.buf[0..e.name.len], e.name);
            return false;
        }
    };

    /// The names in the directory `path`, which ends with a slash, leads to: none when it leads to
    /// none.
    fn list(self: *Fs, path: []const u8, look: Look, out: *NameList) Error!void {
        const place = try self.resolve(path, look) orelse return;
        try self.entries(place.ino, out, NameList.visit);
    }

    /// Removes the file the path of `parts` leads to, if it leads to one that the users whose links
    /// lie on the way may have removed.
    fn removeAt(self: *Fs, parts: []const []const u8, look: Look) Error!void {
        const path = try std.mem.concat(self.gpa, u8, parts);
        defer self.gpa.free(path);
        const place = try self.resolve(path, look) orelse return;
        if (place.name_len == 0) return;
        var raw: Block = undefined;
        const f = try self.load(place.ino, &raw);
        switch (f.inode.kind()) {
            .file => if (!place.made_by.mayRemove(ownerOf(raw[f.off..]))) return error.Owner,
            .dir, .link, .other => {},
        }
        try self.remove(place.dir, place.ino, place.name());
        try self.spend();
    }

    /// Punches every block of an orphan with no name left, and of one being truncated those past
    /// its end.
    fn punchOrphan(self: *Fs, inode: *const ext4.Inode) Error!void {
        const from = if (inode.links == 0) 0 else inode.size / block_size + @intFromBool(inode.size % block_size != 0);
        switch (inode.kind()) {
            .file, .dir => try self.punchFrom(inode, from),
            .link, .other => {},
        }
    }

    /// Punches the blocks of the files on the orphan list, then checks the orphan file and
    /// punches those it names.
    pub fn emptyOrphans(self: *Fs) Error!void {
        const seen = &self.orphans;
        var ino = self.lastOrphan();
        var raw: Block = undefined;
        for (0..orphans_max) |_| {
            if (ino == 0) return if (self.geo.feature_compat & ext4.compat_orphan_file != 0) self.checkOrphanFile();
            if (ino > self.geo.inodes_count) return error.Orphans;
            if ((try seen.getOrPut(self.gpa, ino)).found_existing) return error.Orphans;
            // An orphan is an inode in use: allocated in its group's bitmap, with a mode. A free
            // one names no file, and its deletion time is no next.
            if (!try self.allocated(ino)) return error.Orphans;
            self.where.ino = ino;
            const f = try self.load(ino, &raw);
            if (f.inode.mode == 0) return error.Orphans;
            try self.punchOrphan(&f.inode);
            // An orphan's next is kept in its deletion time.
            ino = f.inode.dtime;
        }
        return error.Orphans;
    }

    /// Checks the orphan file whole, and when it may hold entries (orphan_present) punches the
    /// blocks of the files they name, as `emptyOrphans` does for the list. The orphan file is a
    /// regular file in use with a link, as mke2fs makes it, whose size is a whole number of
    /// blocks, at most `orphan_blocks_max`, each mapped from its first with no hole, each with the
    /// magic and, on a checksummed filesystem, its own checksum. Only once all of that holds is it
    /// the orphan file that `fileOrderPass` leaves alone. The orphan file is left as it is: the
    /// fork's kernel finishes those deletions at mount. Its entries are written outside the
    /// journal, so one can still name an inode whose deletion the journal replayed: a free inode
    /// is passed over.
    fn checkOrphanFile(self: *Fs) Error!void {
        const ino = self.geo.orphan_ino;
        self.where.ino = ino;
        var raw: Block = undefined;
        const of = try self.load(ino, &raw);
        if (!try self.allocated(ino) or of.inode.mode == 0 or of.inode.links == 0) return error.Orphans;
        switch (of.inode.kind()) {
            .file => {},
            .dir, .link, .other => return error.Orphans,
        }
        if (of.inode.size == 0 or of.inode.size % block_size != 0) return error.Orphans;
        const blocks = of.inode.size / block_size;
        if (blocks > orphan_blocks_max) return error.Orphans;
        var held: std.ArrayList(ext4.Extent) = .empty;
        defer held.deinit(self.gpa);
        var next: u64 = 0;
        var pieces = try self.piecesOf(&of.inode);
        while (try pieces.next()) |e| {
            if (e.lblk != next or held.items.len == blocks) return error.Orphans;
            next += e.len;
            try held.append(self.gpa, e);
        }
        const exts = held.items;
        if (next != blocks) return error.Orphans;
        var ob: Block = undefined;
        for (exts) |e| {
            for (0..e.len) |k| {
                const pblk = e.pblk + k;
                try self.reader.get(pblk, &ob);
                if (ext4.le32(&ob, ext4.orphan_block_magic_at) != ext4.orphan_block_magic) return error.Orphans;
                if (self.sums and !meta_csum.orphanBlockOk(self.seed, ino, of.inode.generation, pblk, &ob)) return error.Checksum;
            }
        }
        self.orphan_file = ino;
        if (!self.geo.orphan_present) return;
        for (exts) |e| {
            for (0..e.len) |k| {
                try self.reader.get(e.pblk + k, &ob);
                try self.emptyOrphanBlock(&ob);
            }
        }
    }

    /// Punches the blocks of the files one block of the orphan file names.
    fn emptyOrphanBlock(self: *Fs, ob: *const Block) Error!void {
        var raw: Block = undefined;
        for (0..ext4.orphan_block_slots) |slot| {
            const ino = ext4.le32(ob, slot * 4);
            if (ino == 0) continue;
            if (ino > self.geo.inodes_count) return error.Orphans;
            if (self.orphans.contains(ino)) continue;
            if (self.orphans.count() >= orphans_max) return error.Orphans;
            if (!try self.allocated(ino)) continue;
            const f = try self.load(ino, &raw);
            if (f.inode.mode == 0) continue;
            try self.orphans.put(self.gpa, ino, {});
            try self.punchOrphan(&f.inode);
        }
    }

    /// Reads every regular file in the order of its blocks and overwrites each token and private
    /// key in it, also those that run from one block into another wherever on the disk the two
    /// lie. It runs before the pass over the disk in its own order, which would cut a token at the
    /// end of a block and leave its rest in the file's next block. Interior blocks of contiguous
    /// extents (`len > look_blocks`) are marked in `clean` so the physical pass can skip them. The
    /// blocks that hold names, targets and attributes are scrubbed as `scrub_names.zig` says, and
    /// marked in `kept`: the physical pass, which cannot tell a name from other bytes, stops there.
    /// So are the blocks the filesystem keeps for itself, which are checked and never rewritten.
    pub fn fileOrderPass(self: *Fs, tokens: []const []const u8, clean: ?*std.DynamicBitSetUnmanaged) Error!void {
        var bitmap: Block = undefined;
        var raw: Block = undefined;
        const stream = try self.gpa.create(Stream);
        defer self.gpa.destroy(stream);
        const per = block_size / self.geo.inode_size;
        try self.keepOwn(tokens);
        for (self.geo.groups, 0..) |g, gi| {
            if (g.flags & ext4.bg_inode_uninit != 0) continue;
            try self.reader.get(g.ibitmap, &bitmap);
            for (0..self.geo.ipg / per) |k| {
                var live: std.StaticBitSet(block_size / 128) = .empty;
                for (0..per) |i| {
                    const bit = k * per + i;
                    if (bitmap[bit / 8] & (@as(u8, 1) << @intCast(bit % 8)) != 0) live.set(i);
                }
                if (live.count() == 0) continue;
                try self.reader.get(g.itable + k, &raw);
                for (0..per) |i| {
                    if (live.isSet(i) and !(try ext4.Inode.parse(raw[i * self.geo.inode_size ..][0..self.geo.inode_size])).inUse()) live.unset(i);
                }
                // Blocks with no inode in use hold no name.
                if (live.count() == 0) continue;
                const first: u32 = @intCast(gi * self.geo.ipg + k * per + 1);
                try self.scrubInodes(g.itable + k, &raw, first, &live, tokens);
                for (0..per) |i| {
                    if (!live.isSet(i)) continue;
                    const ino = first + @as(u32, @intCast(i));
                    // The orphan file, once checked whole, holds inode numbers under a checksum and
                    // no token: its blocks are not rewritten.
                    if (ino == self.orphan_file) continue;
                    self.where.ino = ino;
                    const inode = try ext4.Inode.parse(raw[i * self.geo.inode_size ..][0..self.geo.inode_size]);
                    switch (inode.kind()) {
                        .file => try self.scrubFile(stream, &inode, tokens, clean),
                        .dir => try self.scrubFolder(ino, &inode, tokens),
                        .link, .other => {},
                    }
                }
            }
        }
    }

    /// Keeps the superblocks and their lists of groups, the bitmaps in use, and the journal's
    /// superblock from the pass over the disk.
    fn keepOwn(self: *Fs, tokens: []const []const u8) Error!void {
        for (self.geo.groups, 0..) |g, gi| {
            if (self.geo.hasSuper(@intCast(gi))) {
                const first = self.geo.first_data + @as(u64, gi) * self.geo.bpg;
                for (0..1 + self.geo.gdt_blocks) |k| {
                    if (self.geo.within(first + k, 1)) try self.keepBlock(first + k, tokens);
                }
            }
            if (g.flags & ext4.bg_block_uninit == 0) try self.keepBlock(g.bbitmap, tokens);
            if (g.flags & ext4.bg_inode_uninit == 0) try self.keepBlock(g.ibitmap, tokens);
        }
        if (self.geo.journal_ino == 0) return;
        const journal = try ext4.readInode(self.geo, self.reader, self.geo.journal_ino);
        var pieces = try self.piecesOf(&journal);
        if (try pieces.next()) |first| try self.keepBlock(first.pblk, tokens);
    }

    fn keepBlock(self: *Fs, b: u64, tokens: []const []const u8) Error!void {
        var block: Block = undefined;
        try self.reader.get(b, &block);
        try names.refuseOver(&block, block_size, tokens);
        self.kept.set(@intCast(b));
    }

    /// Overwrites the tokens and keys in the data of regular file `inode`.
    fn scrubFile(self: *Fs, stream: *Stream, inode: *const ext4.Inode, tokens: []const []const u8, clean: ?*std.DynamicBitSetUnmanaged) Error!void {
        stream.n = 0;
        stream.carry = .{};
        stream.next = 0;
        if (inode.flags & (ext4.extents_flag | ext4.inline_flag) == 0) {
            try self.blockMapPass(.{ .file = stream }, tokens, &inode.iblock);
            return self.flush(stream, tokens, true);
        }
        var pieces = try self.piecesOf(inode);
        pieces.kept_from = tokens;
        while (try pieces.next()) |e| {
            try self.feedRun(stream, tokens, e.lblk, e.pblk, e.len);
            // Scanned by the flush below at the latest: one that fails ends the scrub.
            const c = clean orelse continue;
            if (e.len <= look_blocks or e.pblk >= c.bit_length) continue;
            const end = @min(c.bit_length, @as(usize, @intCast(e.pblk + (e.len - look_blocks))));
            c.setRangeValue(.{ .start = @intCast(e.pblk), .end = end }, true);
        }
        try self.flush(stream, tokens, true);
    }

    /// Scrubs block `b` of the inode table, whose bytes are `raw` and whose first inode is `first`:
    /// the target and the attributes of each inode in use (`live`), with those kept in blocks of
    /// their own, and the whole of the others. Every checksum that held is written again.
    fn scrubInodes(self: *Fs, b: u64, raw: *Block, first: u32, live: *const std.StaticBitSet(block_size / 128), tokens: []const []const u8) Error!void {
        const size = self.geo.inode_size;
        const per = block_size / size;
        const before = raw.*;
        var changed = false;
        var i: usize = 0;
        // Each turn goes past an inode in use, or past a run of the others.
        while (i < per) {
            var end = i + 1;
            if (live.isSet(i)) {
                self.where.ino = first + @as(u32, @intCast(i));
                if (try self.scrubInode(raw[i * size ..][0..size], tokens)) changed = true;
            } else {
                while (end < per and !live.isSet(end)) end += 1;
                if (try names.erase(raw[i * size .. end * size], tokens)) changed = true;
            }
            i = end;
        }
        self.kept.set(@intCast(b));
        if (!changed) return;
        if (self.sums) for (0..per) |k| {
            const ino = first + @as(u32, @intCast(k));
            const was = before[k * size ..][0..size];
            const is = raw[k * size ..][0..size];
            if (!std.mem.eql(u8, was, is) and meta_csum.inodeOk(self.seed, ino, was)) meta_csum.sealInode(self.seed, ino, is);
        };
        try self.s.pwrite(self.h, raw, b * block_size);
    }

    /// Scrubs what the inode of bytes `bytes`, in use, holds besides its data; returns whether they
    /// changed.
    fn scrubInode(self: *Fs, bytes: []u8, tokens: []const []const u8) Error!bool {
        const inode = try ext4.Inode.parse(bytes);
        const attributes = self.attributesBlock(bytes);
        if (attributes != 0 and self.geo.within(attributes, 1)) try self.scrubAttributes(attributes, tokens);
        // The fields end where a list of attributes starts; with no list, the rest is in use by
        // nothing.
        const extra: usize = if (bytes.len > 128) @min(bytes.len, 128 + @as(usize, ext4.le16(bytes, 128))) else 128;
        const listed = names.holdsAttributes(bytes[extra..], .in_inode);
        var target: usize = 0;
        switch (inode.kind()) {
            .link => if (inode.flags & ext4.inline_flag == 0) {
                if (!targetInInode(&inode, bytes)) {
                    try self.scrubTarget(&inode, tokens);
                } else if (inode.size <= target_in_inode_max) target = @intCast(inode.size);
            },
            .file, .dir, .other => {},
        }
        var changed = false;
        if (target == 0) {
            try names.refuseOver(bytes, extra, tokens);
        } else {
            try names.refuseOver(bytes[0..40], 40, tokens);
            changed = try names.scrubTarget(bytes[40..100], target, tokens);
            try names.refuseOver(bytes[100..], extra - 100, tokens);
        }
        const rest = if (listed) try names.scrubAttributes(bytes[extra..], .in_inode, tokens) else try names.erase(bytes[extra..], tokens);
        return changed or rest;
    }

    /// The block of the attributes of the inode of bytes `bytes`, 0 for none.
    fn attributesBlock(self: *const Fs, bytes: []const u8) u64 {
        const high = if (self.geo.feature_incompat & ext4.incompat_64bit != 0) @as(u64, ext4.le16(bytes, 118)) << 32 else 0;
        return ext4.le32(bytes, 104) | high;
    }

    /// Scrubs block `b` of attributes, which many files may share: once.
    fn scrubAttributes(self: *Fs, b: u64, tokens: []const []const u8) Error!void {
        if (self.kept.isSet(@intCast(b))) return;
        var block: Block = undefined;
        try self.reader.get(b, &block);
        const whole = self.sums and meta_csum.attributesOk(self.seed, b, &block);
        const changed = try names.scrubAttributes(&block, .in_block, tokens);
        self.kept.set(@intCast(b));
        if (!changed) return;
        if (whole) meta_csum.sealAttributes(self.seed, b, &block);
        try self.s.pwrite(self.h, &block, b * block_size);
    }

    /// Scrubs the block that holds the target of link `inode`. One that cannot be found is left to
    /// the pass over the disk: the kernel reads no target there.
    fn scrubTarget(self: *Fs, inode: *const ext4.Inode, tokens: []const []const u8) Error!void {
        if (inode.size == 0 or inode.size > target_in_block_max) return;
        const b = self.targetBlock(inode) catch |err| switch (err) {
            error.Extent, error.Dirent => return,
            else => |e| return e,
        };
        var block: Block = undefined;
        try self.reader.get(b, &block);
        const changed = try names.scrubTarget(&block, @intCast(inode.size), tokens);
        self.kept.set(@intCast(b));
        if (changed) try self.s.pwrite(self.h, &block, b * block_size);
    }

    /// Scrubs the blocks of directory `ino`. Those that cannot be found are left to the pass over
    /// the disk: the kernel reads no name there.
    fn scrubFolder(self: *Fs, ino: u32, inode: *const ext4.Inode, tokens: []const []const u8) Error!void {
        if (inode.flags & ext4.inline_flag != 0) return;
        const folder: Folder = .{ .seed = meta_csum.inodeSeed(self.seed, ino, inode.generation), .indexed = inode.flags & index_flag != 0 };
        self.eachFolderBlock(folder, inode, tokens) catch |err| switch (err) {
            error.Extent => return,
            else => |e| return e,
        };
    }

    fn eachFolderBlock(self: *Fs, folder: Folder, inode: *const ext4.Inode, tokens: []const []const u8) Error!void {
        if (inode.flags & ext4.extents_flag == 0) return self.blockMapPass(.{ .folder = folder }, tokens, &inode.iblock);
        var pieces = try self.piecesOf(inode);
        pieces.kept_from = tokens;
        while (try pieces.next()) |e| {
            for (0..e.len) |k| try self.scrubFolderBlock(folder, e.pblk + k, tokens);
        }
    }

    fn scrubFolderBlock(self: *Fs, folder: Folder, b: u64, tokens: []const []const u8) Error!void {
        var block: Block = undefined;
        try self.reader.get(b, &block);
        const whole = self.sums and meta_csum.hasDirTail(&block) and meta_csum.dirBlockOk(folder.seed, &block);
        const changed = try names.scrubFolder(&block, folder.indexed, tokens, &self.where.ino);
        self.kept.set(@intCast(b));
        if (!changed) return;
        if (whole) meta_csum.sealDirBlock(folder.seed, &block);
        try self.s.pwrite(self.h, &block, b * block_size);
    }

    /// Puts block `pblk`, the file's logical block `lblk`, in `stream`, after the blocks before it
    /// in the file's order. A hole ends what reads on: the bytes before it are scanned to their
    /// end.
    fn feed(self: *Fs, stream: *Stream, tokens: []const []const u8, lblk: u64, pblk: u64) Error!void {
        if (stream.n > 0 and lblk != stream.next) try self.flush(stream, tokens, true);
        if (stream.n == stream_blocks) try self.flush(stream, tokens, false);
        try self.reader.get(pblk, stream.block(stream.n));
        stream.pblk[stream.n] = pblk;
        stream.n += 1;
        stream.next = lblk + 1;
    }

    /// Feeds the `len` blocks from `pblk`, the file's logical blocks from `lblk`, as `feed` feeds
    /// each in turn, reading as many as the stream has room for in one read.
    fn feedRun(self: *Fs, stream: *Stream, tokens: []const []const u8, lblk: u64, pblk: u64, len: u64) Error!void {
        var k: u64 = 0;
        while (k < len) {
            if (stream.n > 0 and lblk + k != stream.next) try self.flush(stream, tokens, true);
            if (stream.n == stream_blocks) try self.flush(stream, tokens, false);
            const take: usize = @intCast(@min(len - k, stream_blocks - stream.n));
            // Read as the block reader reads: a block it could not get is unreadable.
            self.s.preadExact(self.h, stream.bytes[stream.n * block_size ..][0 .. take * block_size], (pblk + k) * block_size) catch return error.Unreadable;
            for (0..take) |j| stream.pblk[stream.n + j] = pblk + k + j;
            stream.n += take;
            k += take;
            stream.next = lblk + k;
        }
    }

    /// Feeds a file mapped by ext2's block map, not extents (the resize inode mke2fs makes, or a
    /// file the guest turned back): its twelve direct blocks, then its single, double and triple
    /// indirect trees, in the file's order. Every pointer is the guest's. Its index blocks are
    /// read first, each once: one named twice fails, so a tree that loops ends. Then the data
    /// blocks are fed, and one that is an index block of the file fails, so no index block is
    /// ever scanned or rewritten as data. A pointer past the filesystem fails, and so does a map of
    /// more than `index_blocks_max` index blocks. Its blocks count as any file's do, so a tree
    /// forged huge ends.
    fn blockMapPass(self: *Fs, sink: Sink, tokens: []const []const u8, iblock: *const [60]u8) Error!void {
        var map: BlockMap = .{ .fs = self, .sink = sink, .tokens = tokens };
        defer map.indexes.deinit(self.gpa);
        for (1..4) |depth| try map.collect(ext4.le32(iblock, 44 + 4 * depth), @intCast(depth));
        for (0..12) |i| try map.data(i, ext4.le32(iblock, 4 * i));
        var lblk: u64 = 12;
        for (1..4) |depth| try map.index(ext4.le32(iblock, 44 + 4 * depth), @intCast(depth), &lblk);
    }

    /// Scans the blocks of `stream` for what starts in them, all of them when `all`, else all but
    /// the last few, which a key that starts earlier can still run into; writes those it changed
    /// and keeps the rest at the front.
    fn flush(self: *Fs, stream: *Stream, tokens: []const []const u8, all: bool) Error!void {
        const keep: usize = if (all) 0 else @min(stream.n, look_blocks);
        const done = stream.n - keep;
        var dirty: [stream_blocks]bool = @splat(false);
        _ = try scrubWindow(stream.bytes[0 .. stream.n * block_size], done * block_size, tokens, dirty[0..stream.n], &stream.carry, all);
        // A key that runs on goes on in the next window, which starts `done` blocks later; a
        // hole or the file's end ends it.
        if (all) {
            stream.carry = .{};
        } else if (stream.carry.active) {
            stream.carry.at -= done * block_size;
        }
        for (0..done) |b| {
            if (dirty[b]) try self.s.pwrite(self.h, stream.block(b), stream.pblk[b] * block_size);
        }
        for (0..keep) |b| {
            stream.block(b).* = stream.block(done + b).*;
            stream.pblk[b] = stream.pblk[done + b];
            // A block kept and changed is written now: the next window finds nothing in it to
            // change again, and would not mark it.
            if (dirty[done + b]) try self.s.pwrite(self.h, stream.block(b), stream.pblk[b] * block_size);
        }
        stream.n = keep;
    }
};

/// How far past a block a key that starts in it is read before the window moves on.
pub const pem_max = 16384;
/// The blocks a key that starts in a block can run into.
const look_blocks = pem_max / block_size + 1;
/// The blocks of a file read at once in its own order.
const stream_blocks = 64;

const Stream = struct {
    bytes: [stream_blocks * block_size]u8,
    pblk: [stream_blocks]u64,
    n: usize,
    carry: Carry,
    /// The logical block that follows the last one put in.
    next: u64,

    fn block(self: *Stream, i: usize) *Block {
        return self.bytes[i * block_size ..][0..block_size];
    }
};

/// The most index blocks of one file mapped by ext2's block map, which are kept while it is read:
/// enough for a file of 256 GiB with no hole.
const index_blocks_max = 65536;
/// The pointers in one index block.
const pointers = block_size / 4;

/// A directory as its blocks are scrubbed.
const Folder = struct {
    /// Of the checksum of each block.
    seed: u32,
    indexed: bool,
};

/// Where the data blocks of a block map go.
const Sink = union(enum) { file: *Stream, folder: Folder };

/// One walk of a file's extents. It keeps the blocks on the way from the root of the tree to the
/// extent it is at, and no other. Every block counts as one the file says it holds before it is
/// read (`Fs.count`), and each extent must start past the one before, so a forged tree ends.
const Pieces = struct {
    const Node = struct {
        bytes: Block = undefined,
        /// Its entries, and the next to read.
        count: usize = 0,
        at: usize = 0,
    };

    fs: *Fs,
    nodes: [ext4.depth_max + 1]Node = @splat(.{}),
    /// The nodes in use, and how many levels lie below the last of them.
    used: usize = 0,
    depth: u16 = 0,
    next_lblk: u64 = 0,
    /// The blocks of the tree are kept from the pass over the disk, once none of these tokens is
    /// found over one.
    kept_from: ?[]const []const u8 = null,

    /// Puts in use the node whose `len` bytes were read after the last; `depth` is what the node
    /// above says of it.
    fn enter(p: *Pieces, len: usize, depth: ?u16) Error!void {
        const node = &p.nodes[p.used];
        const count = ext4.le16(&node.bytes, 2);
        const most = ext4.le16(&node.bytes, 4);
        const below = ext4.le16(&node.bytes, 6);
        if (ext4.le16(&node.bytes, 0) != 0xF30A or count > most or 12 + 12 * @as(usize, most) > len) return error.Extent;
        if (below != depth orelse below or p.used + below >= p.nodes.len) return error.Extent;
        node.count = count;
        node.at = 0;
        p.used += 1;
        p.depth = below;
    }

    fn next(p: *Pieces) Error!?ext4.Extent {
        // Each turn takes an entry of a node, or leaves one.
        while (p.used > 0) {
            const node = &p.nodes[p.used - 1];
            if (node.at == node.count) {
                p.used -= 1;
                p.depth += 1;
                continue;
            }
            const e = node.bytes[12 + 12 * node.at ..][0..12];
            node.at += 1;
            if (p.depth > 0) {
                const b = @as(u64, ext4.le32(e, 4)) | @as(u64, ext4.le16(e, 8)) << 32;
                if (!p.fs.geo.within(b, 1)) return error.Extent;
                try p.fs.count(1);
                try p.fs.reader.get(b, &p.nodes[p.used].bytes);
                if (p.kept_from) |tokens| {
                    try names.refuseOver(&p.nodes[p.used].bytes, block_size, tokens);
                    p.fs.kept.set(@intCast(b));
                }
                try p.enter(block_size, p.depth - 1);
                continue;
            }
            const raw = ext4.le16(e, 4);
            const len: u32 = if (raw > 32768) raw - 32768 else raw;
            const lblk = ext4.le32(e, 0);
            const pblk = @as(u64, ext4.le32(e, 8)) | @as(u64, ext4.le16(e, 6)) << 32;
            if (len == 0 or lblk < p.next_lblk or !p.fs.geo.within(pblk, len)) return error.Extent;
            p.next_lblk = @as(u64, lblk) + len;
            try p.fs.count(len);
            return .{ .lblk = lblk, .pblk = pblk, .len = len };
        }
        return null;
    }
};

/// One walk of a block map.
const BlockMap = struct {
    fs: *Fs,
    sink: Sink,
    tokens: []const []const u8,
    /// The file's index blocks, single, double and triple.
    indexes: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn take(w: *BlockMap, blk: u32) Error!void {
        if (!w.fs.geo.within(blk, 1)) return error.Extent;
        try w.fs.count(1);
    }

    /// Records index block `blk`, `depth` levels above the data, and the index blocks below it.
    fn collect(w: *BlockMap, blk: u32, depth: u8) Error!void {
        if (blk == 0) return;
        try w.take(blk);
        if (w.indexes.count() == index_blocks_max) return error.Extent;
        if ((try w.indexes.getOrPut(w.fs.gpa, blk)).found_existing) return error.Extent;
        if (depth == 1) return;
        var ib: Block = undefined;
        try w.fs.reader.get(blk, &ib);
        for (0..pointers) |i| try w.collect(ext4.le32(&ib, 4 * i), depth - 1);
    }

    /// Logical block `lblk` at `blk`; 0 is a hole.
    fn data(w: *BlockMap, lblk: u64, blk: u32) Error!void {
        if (blk == 0) return;
        if (w.indexes.contains(blk)) return error.Extent;
        try w.take(blk);
        switch (w.sink) {
            .file => |stream| try w.fs.feed(stream, w.tokens, lblk, blk),
            .folder => |folder| try w.fs.scrubFolderBlock(folder, blk, w.tokens),
        }
    }

    /// The tree of index block `blk`, `depth` levels above the data, from logical block `lblk`.
    fn index(w: *BlockMap, blk: u32, depth: u8, lblk: *u64) Error!void {
        const span = std.math.pow(u64, pointers, depth);
        if (blk == 0) {
            lblk.* += span;
            return;
        }
        try w.take(blk);
        var ib: Block = undefined;
        try w.fs.reader.get(blk, &ib);
        for (0..pointers) |i| {
            const p = ext4.le32(&ib, 4 * i);
            if (depth == 1) {
                try w.data(lblk.*, p);
                lblk.* += 1;
            } else {
                try w.index(p, depth - 1, lblk);
            }
        }
    }
};

/// Zeros `window[i..end]` and marks the 4 KiB blocks it touches in `dirty`.
fn wipe(window: []u8, i: usize, end: usize, dirty: []bool) void {
    @memset(window[i..end], 0);
    if (end == i) return;
    for (i / block_size..(end - 1) / block_size + 1) |b| {
        if (b < dirty.len) dirty[b] = true;
    }
}

/// The longest private key wiped with no `-----END` line: past it the scrub fails.
pub const pem_cap = 256 * 1024;
/// The bytes a window keeps unwiped at its end while a key runs on, so the next window reads
/// an end line split across the two whole.
const pem_line = 80;

/// A private key that runs past the end of a window into the next.
pub const Carry = struct {
    active: bool = false,
    /// Where the wipe stopped, in the window it stopped in; the caller moves it into the next.
    at: usize = 0,
    /// The bytes of the key wiped so far.
    wiped: usize = 0,
    /// The last window ended before the key did.
    cut: bool = false,
};

/// Wipes the private key from `from` through its `-----END ... PRIVATE KEY-----` line, whatever
/// lies between: base64, header lines, comments, punctuation. With no end line in the window's
/// usable part, it wipes that part and `carry` says where to go on; in the last window, it wipes
/// to the end. Returns where the wipe ended. A key wiped past `pem_cap` with no end fails.
fn wipePem(window: []u8, from: usize, final: bool, dirty: []bool, carry: *Carry) error{Pem}!usize {
    const end_marker = "-----END ";
    const tail = "PRIVATE KEY-----";
    const limit = if (final or window.len < pem_line) window.len else window.len - pem_line;
    carry.active = false;
    carry.cut = false;
    var found: ?usize = null;
    var search = from;
    // Each turn looks at one "-----END " past the last: at most one per byte of the window.
    while (search < limit) {
        // Searched in the whole window: an end line that starts before the cut and runs across it
        // is read whole here. One that starts after the cut is left, unwiped, to the next window.
        const e = std.mem.indexOfPos(u8, window, search, end_marker) orelse break;
        if (e >= limit) break;
        const line = window[e..@min(window.len, e + pem_line)];
        const line_end = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
        if (std.mem.indexOf(u8, line[0..line_end], tail)) |t| {
            found = e + t + tail.len;
            break;
        }
        search = e + end_marker.len;
    }
    const end = found orelse limit;
    if (found == null and !final) {
        carry.active = true;
        carry.at = limit;
    }
    carry.cut = found == null and final;
    if (end > from) {
        carry.wiped += end - from;
        wipe(window, from, end, dirty);
    }
    if (carry.wiped > pem_cap) return error.Pem;
    return end;
}

/// The most bytes of blank lines read between a key's first line and its body, and of the
/// body's first line.
const pem_body_look = 128;

/// Whether the `-----BEGIN ` at `i` starts a private key, of a file whose lines end or on one line.
pub fn pemStart(window: []const u8, i: usize) bool {
    const at = headerEnd(window, i) orelse return false;
    return linesAfter(window, at) or pem.bodyAfter(window, at) != null;
}

/// The end of the header at `i`, `-----BEGIN <label>PRIVATE KEY-----` with a label of capitals,
/// digits, spaces and dashes, or null when it is another.
fn headerEnd(window: []const u8, i: usize) ?usize {
    const tail = "PRIVATE KEY-----";
    const label = i + "-----BEGIN ".len;
    const t = std.mem.indexOfPos(u8, window[0..@min(window.len, i + pem_line)], label, tail) orelse return null;
    for (window[label..t]) |ch| {
        if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != ' ' and ch != '-') return null;
    }
    return t + tail.len;
}

/// Whether the body of a private key follows the header that ends at `header_end`, as a PEM file
/// writes one: the header has a line of its own; after any lines of spaces only, a first line of printable ASCII and
/// spaces with something printed, ended by LF or CR LF: no tab, no lone CR, no other control.
/// Programs and Python's compiled files hold the markers with no key after them: a NUL or a quote
/// after the header, or binary bytes where the body would be. A key once started is wiped through
/// its end line whatever its later lines hold.
fn linesAfter(window: []const u8, header_end: usize) bool {
    var at = header_end;
    if (at < window.len and window[at] == '\r') at += 1;
    if (at >= window.len or window[at] != '\n') return false;
    at += 1;
    // Blank lines, spaces and an end of line each, within `pem_body_look` bytes.
    const blank_end = @min(window.len, at + pem_body_look);
    while (true) {
        var j = at;
        while (j < blank_end and window[j] == ' ') j += 1;
        if (j < blank_end and window[j] == '\n') {
            at = j + 1;
        } else if (j + 1 < blank_end and window[j] == '\r' and window[j + 1] == '\n') {
            at = j + 2;
        } else break;
    }
    // The first line of the body: spaces and printable ASCII, ended by LF or CR LF.
    const line_end = @min(window.len, at + pem_body_look);
    var printed = false;
    var k = at;
    while (k < line_end) : (k += 1) {
        switch (window[k]) {
            '\n' => break,
            '\r' => {
                if (k + 1 < window.len and window[k + 1] == '\n') break;
                return false;
            },
            ' ' => {},
            0x21...0x7E => printed = true,
            else => return false,
        }
    }
    return printed;
}

/// Single-pass 2-byte SIMD scan over `window[0..starts]`, returning the earliest position where
/// any of `tokens` matches and the earliest position `>= pem_from` where `"-----BEGIN "` matches.
pub fn scanFirst(window: []const u8, starts: usize, pem_from: usize, tokens: []const []const u8) struct { tok: ?usize, pem: ?usize } {
    const begin = "-----BEGIN ";
    var pairs: [8][2]u8 = undefined;
    var npairs: usize = 0;
    var can_pair_simd = true;
    for (tokens) |t| {
        if (t.len == 0) continue;
        if (t.len < 2) {
            can_pair_simd = false;
            break;
        }
        const p = [2]u8{ t[0], t[1] };
        const seen = for (pairs[0..npairs]) |q| {
            if (q[0] == p[0] and q[1] == p[1]) break true;
        } else false;
        if (seen) continue;
        if (npairs == pairs.len) {
            can_pair_simd = false;
            break;
        }
        pairs[npairs] = p;
        npairs += 1;
    }
    if (!can_pair_simd) {
        return .{
            .tok = if (tokens.len > 0 and starts > 0) 0 else null,
            .pem = if (pem_from < starts) pem_from else null,
        };
    }

    var first_tok: ?usize = null;
    var first_pem: ?usize = null;
    const want_tok = npairs > 0;
    const want_pem = pem_from < starts;
    if (!want_tok and !want_pem) return .{ .tok = null, .pem = null };

    const lanes = 16;
    const V = @Vector(lanes, u8);
    const VB = @Vector(lanes, bool);
    const dash_v: V = @splat('-');
    var i: usize = if (want_tok) 0 else pem_from;
    while (i + lanes <= starts and i + lanes + 1 <= window.len) : (i += lanes) {
        const need_tok = want_tok and first_tok == null;
        const need_pem = want_pem and first_pem == null and i + lanes > pem_from;
        if (!need_tok and !need_pem) break;
        const v0: V = window[i..][0..lanes].*;
        const v1: V = window[i + 1 ..][0..lanes].*;
        if (need_tok) {
            var hit: VB = @splat(false);
            for (pairs[0..npairs]) |p| {
                hit = hit | ((v0 == @as(V, @splat(p[0]))) & (v1 == @as(V, @splat(p[1]))));
            }
            var bits: u16 = @bitCast(hit);
            while (bits != 0) : (bits &= bits - 1) {
                const k = i + @ctz(bits);
                if (tokenAt(window, k, tokens)) {
                    first_tok = k;
                    break;
                }
            }
        }
        if (need_pem) {
            const phit: VB = (v0 == dash_v) & (v1 == dash_v);
            var pbits: u16 = @bitCast(phit);
            while (pbits != 0) : (pbits &= pbits - 1) {
                const k = i + @ctz(pbits);
                if (k >= pem_from and std.mem.startsWith(u8, window[k..], begin)) {
                    first_pem = k;
                    break;
                }
            }
        }
    }
    while (i < starts) : (i += 1) {
        if (want_tok and first_tok == null and tokenAt(window, i, tokens)) first_tok = i;
        if (want_pem and first_pem == null and i >= pem_from and std.mem.startsWith(u8, window[i..], begin)) first_pem = i;
    }
    return .{ .tok = first_tok, .pem = first_pem };
}

fn tokenAt(window: []const u8, i: usize, tokens: []const []const u8) bool {
    for (tokens) |t| {
        if (std.mem.startsWith(u8, window[i..], t)) return true;
    }
    return false;
}

fn wipeTokensFrom(window: []u8, starts: usize, from: usize, tokens: []const []const u8, dirty: []bool) bool {
    var any = false;
    for (tokens) |t| {
        var at: usize = from;
        while (at < starts) {
            const i = std.mem.indexOfPos(u8, window, at, t) orelse break;
            if (i >= starts) break;
            const end = tokenEnd(window, i, t) orelse {
                at = i + 1;
                continue;
            };
            wipe(window, i, end, dirty);
            any = true;
            at = end;
        }
    }
    return any;
}

fn wipePemsFrom(window: []u8, starts: usize, pem_at: usize, dirty: []bool, carry: *Carry, final: bool) error{Pem}!bool {
    const begin = "-----BEGIN ";
    var any = false;
    var from = pem_at;
    while (from < starts and !carry.active) {
        const i = std.mem.indexOfPos(u8, window, from, begin) orelse break;
        if (i >= starts) break;
        const at = headerEnd(window, i) orelse {
            from = i + begin.len;
            continue;
        };
        carry.wiped = 0;
        if (!linesAfter(window, at)) {
            const body = pem.bodyAfter(window, at) orelse {
                from = i + begin.len;
                continue;
            };
            switch (pem.endOf(window, body)) {
                .at => |end| {
                    wipe(window, i, end, dirty);
                    any = true;
                    from = end;
                    continue;
                },
                .past_window => {},
                .lost => return error.Pem,
            }
        }
        from = try wipePem(window, i, final, dirty, carry);
        any = true;
    }
    return any;
}

/// Overwrites every token and private key that starts in `window[0..starts]`, reading what
/// follows up to the window's end, and first the rest of a key `carry` says runs on into it.
/// `final` says no window follows. Marks the blocks it changed in `dirty`; returns whether any.
pub fn scrubWindow(window: []u8, starts: usize, tokens: []const []const u8, dirty: []bool, carry: *Carry, final: bool) error{Pem}!bool {
    var any = false;
    var from: usize = 0;
    if (carry.active) {
        from = try wipePem(window, carry.at, final, dirty, carry);
        any = true;
    }
    const first = scanFirst(window, starts, if (carry.active) starts else from, tokens);
    if (first.tok) |tok_from| {
        if (wipeTokensFrom(window, starts, tok_from, tokens, dirty)) any = true;
    }
    if (first.pem) |pem_at| {
        if (try wipePemsFrom(window, starts, pem_at, dirty, carry, final)) any = true;
    }
    return any;
}

const testing = std.testing;

/// `scrubWindow` as it was before its fast paths: a scan of the window per token and per key
/// header. The fast one must do the same on every window.
fn scrubWindowRef(window: []u8, starts: usize, tokens: []const []const u8, dirty: []bool, carry: *Carry, final: bool) error{Pem}!bool {
    var any = false;
    var from: usize = 0;
    if (carry.active) {
        from = try wipePem(window, carry.at, final, dirty, carry);
        any = true;
    }
    if (wipeTokensFrom(window, starts, 0, tokens, dirty)) any = true;
    if (try wipePemsFrom(window, starts, from, dirty, carry, final)) any = true;
    return any;
}

test "the scrub's fast window scan does what the scan of each token in turn does" {
    const tokens = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "xoxb-", "xoxp-", "ya29." };
    const pieces = [_][]const u8{
        "ghp_",                                                                   "ghp_abc",     "github_pat_11AB",           "glpat-x", "sk-ant-api03-k",                                                                   "xoxb-1-2", "ya29.a0", "gh", "g",                                                                                               "sk-",                                                                      "x",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\n-----END RSA PRIVATE KEY-----\n", "-----BEGIN ", "-----",                     "-",       "-----BEGIN OPENSSH PRIVATE KEY-----\n\x00\x00-----END OPENSSH PRIVATE KEY-----\n", "\x00",     "\n",      " ",
        // Keys on one line: whole, with no end, cut by a page.
         "-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\\n-----END PRIVATE KEY-----\\n\"", "-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\\nAbCd...", "-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\x00\x00\x01\x37MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\"",
        "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC",                                       "\\n",         "-----END PRIVATE KEY-----",
    };
    const window_len = 3 * block_size;
    var prng = std.Random.DefaultPrng.init(0x5c4b);
    const r = prng.random();
    var a: [window_len]u8 = undefined;
    var b: [window_len]u8 = undefined;
    for (0..4000) |round| {
        // Zeros, text or binary bytes, then pieces at the lanes' edges and anywhere.
        switch (round % 3) {
            0 => @memset(&a, 0),
            1 => for (&a) |*x| {
                x.* = 0x20 + r.uintLessThan(u8, 95);
            },
            else => r.bytes(&a),
        }
        for ([_]usize{ 0, 15, 16, 17, 31, 32 }) |at| {
            if (r.boolean()) {
                const p = pieces[r.uintLessThan(usize, pieces.len)];
                @memcpy(a[at..][0..p.len], p);
            }
        }
        for (0..r.uintLessThan(usize, 12)) |_| {
            const p = pieces[r.uintLessThan(usize, pieces.len)];
            const at = r.uintLessThan(usize, window_len - p.len);
            @memcpy(a[at..][0..p.len], p);
        }
        b = a;
        const starts = r.uintLessThan(usize, window_len + 1);
        const final = r.boolean();
        var da: [3]bool = @splat(false);
        var db: [3]bool = @splat(false);
        var ca: Carry = .{};
        var cb: Carry = .{};
        if (r.uintLessThan(u8, 8) == 0) {
            ca = .{ .active = true, .at = r.uintLessThan(usize, window_len), .wiped = 0 };
            cb = ca;
        }
        const ra = scrubWindow(&a, starts, &tokens, &da, &ca, final);
        const rb = scrubWindowRef(&b, starts, &tokens, &db, &cb, final);
        if (ra) |x| try testing.expectEqual(try rb, x) else |err| try testing.expectError(err, rb);
        try testing.expectEqualSlices(u8, &b, &a);
        try testing.expectEqualSlices(bool, &db, &da);
        try testing.expectEqual(cb, ca);
    }
}

test "a key's body starts with a line of printable text and spaces, after blank lines only" {
    const keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJRXBRSUJBQUtD\n",
        "-----BEGIN RSA PRIVATE KEY-----\r\nTUlJRXBRSUJBQUtD\r\n",
        "-----BEGIN PRIVATE KEY-----\n\n\r\n  \nTUlJRXBRSUJBQUtD\n",
        "-----BEGIN RSA PRIVATE KEY-----\n  Proc-Type: 4,ENCRYPTED\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ",
    };
    for (keys) |k| try testing.expect(pemStart(k, 0));
    const not_keys = [_][]const u8{
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\tRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\tTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\rRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\x0bRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\nTUlJ\x0cRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\x0b\nTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n\x0cTUlJRXBR\n",
        "-----BEGIN RSA PRIVATE KEY-----\n   \n",
    };
    for (not_keys) |k| {
        if (pemStart(k, 0)) {
            std.debug.print("taken for a key: {any}\n", .{k[32..]});
            return error.TestUnexpectedResult;
        }
    }
}
