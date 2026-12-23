//! The observer's paths and facts held to the guest's own tree. A guest makes, moves, links and
//! removes files and directories at random over the journal of a small disk, writes its blocks in
//! place when it likes, loses transactions the observer never sees whole, and starts again with
//! its log full or empty; the names are read beside it, a write landing between any two of the
//! reader's calls. Whatever the order, a path given is one the tree has for that inode, and with
//! nothing missed and the names read, each inode of the tree has one. With nothing missed, the
//! names each transaction's facts say went and came are those the tree lost and took, and followed
//! one after the other they leave each name to the file that has it.

const std = @import("std");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const names = @import("names.zig");
const observer = @import("observer.zig");
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

const Entry = names.testing_dirs.Entry;
const Observer = observer.Observer;

const disk_blocks = 800;
const journal_at = 64;
const journal_len = 200;
/// The first block of the directories': inode `i` as a directory has `dir_at + i * dir_span`.
const dir_at = 270;
const dir_span = 8;
/// The blocks a directory takes at most. Past four the inode has no room to list them, and a block
/// of their own does, the last of the directory's span.
const dir_blocks = 6;
const inos = image.inodes - image.first_ino;

const Node = struct {
    /// A directory `held` was removed while a program is in it: it has no name and holds none.
    kind: enum { free, file, dir, held } = .free,
    gen: u32 = 0,
    links: u16 = 0,
    /// A directory's entries, by the block they lie in.
    parts: [dir_blocks]std.ArrayList(Entry) = @splat(.empty),
    /// The blocks it takes, and those it had when it was last written.
    blocks: u16 = 1,
    written: u16 = 0,

    fn isDir(n: *const Node) bool {
        return switch (n.kind) {
            .dir => true,
            .free, .file, .held => false,
        };
    }

    fn count(n: *const Node) usize {
        var c: usize = 0;
        for (&n.parts) |*x| c += x.items.len;
        return c;
    }

    /// Where entry `i` of all lies.
    fn at(n: *const Node, i: usize) struct { usize, usize } {
        var left = i;
        for (&n.parts, 0..) |*x, k| {
            if (left < x.items.len) return .{ k, left };
            left -= x.items.len;
        }
        return .{ 0, 0 };
    }

    fn entry(n: *const Node, i: usize) Entry {
        const k, const e = n.at(i);
        return n.parts[k].items[e];
    }

    fn clear(n: *Node) void {
        for (&n.parts) |*x| x.clearRetainingCapacity();
        n.blocks = 1;
        n.written = 0;
    }
};

const Guest = struct {
    disk: []u8,
    logical: []u8,
    nodes: [image.inodes + 1]Node = @splat(.{}),
    dirty: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// Blocks freed since the last commit: the next one revokes them.
    freed: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// Committed and not written in place yet.
    pending: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// Written in place, with the journal's tail left where it was: the next commit moves it. A start before
    /// then writes them in place again.
    drained: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// The names each commit takes away and gives, until the observer has said them.
    said: std.ArrayList(Said) = .empty,
    /// The tree as the last commit left it, a line a name.
    tree: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// `logical` as the last commit left it: what a checkpoint writes in place.
    committed: []u8,
    j: image.Journal = .{ .base = journal_at },
    rand: std.Random,
    gen: u32 = 10,
    text: [64][24]u8 = undefined,
    /// The entry that went last: another file often takes its name. The same one does not, as it would in
    /// the block it left: ext4 finds that by the name.
    left: ?Entry = null,
    /// The last writes, landing one at a time.
    landing: std.ArrayList(u64) = .empty,
    bytes: std.ArrayList(ext4.Block) = .empty,

    fn init(g: *Guest, rand: std.Random) !void {
        g.* = .{ .disk = undefined, .logical = undefined, .committed = undefined, .rand = rand };
        g.disk = try gpa.alloc(u8, disk_blocks * bs);
        try image.format(g.disk, true);
        try image.placeJournal(g.disk, true, journal_at, journal_len, journal_len);
        g.logical = try gpa.dupe(u8, g.disk);
        g.committed = try gpa.dupe(u8, g.disk);
        for (&g.text, 0..) |*t, i| {
            @memset(t, 'n');
            _ = try std.fmt.bufPrint(t, "{d}_", .{i});
        }
        g.nodes[image.root_ino] = .{ .kind = .dir, .gen = 1, .links = 2 };
        try g.put(image.root_ino);
    }

    fn deinit(g: *Guest) void {
        for (&g.nodes) |*n| for (&n.parts) |*x| x.deinit(gpa);
        g.dirty.deinit(gpa);
        g.freed.deinit(gpa);
        for (g.said.items) |*x| x.deinit();
        g.said.deinit(gpa);
        for (g.tree.keys()) |k| gpa.free(k);
        g.tree.deinit(gpa);
        g.pending.deinit(gpa);
        g.drained.deinit(gpa);
        g.landing.deinit(gpa);
        g.bytes.deinit(gpa);
        gpa.free(g.disk);
        gpa.free(g.logical);
        gpa.free(g.committed);
    }

    fn blockOf(ino: u32, i: usize) u64 {
        return dir_at + @as(u64, ino) * dir_span + i;
    }

    /// Writes node `ino` in the guest's memory: its inode, and a directory's blocks.
    fn put(g: *Guest, ino: u32) !void {
        const n = &g.nodes[ino];
        g.gen += 1;
        switch (n.kind) {
            .free => image.clearInode(g.logical, ino),
            .file => image.writeInode(g.logical, ino, 0x81A4, g.gen, n.links, 0, 0, n.gen),
            .dir, .held => {
                const size = @as(u64, n.blocks) * bs;
                if (n.blocks <= 4) {
                    image.writeInode(g.logical, ino, 0x41ED, size, n.links, blockOf(ino, 0), n.blocks, n.gen);
                } else {
                    var runs: [dir_blocks]image.Run = undefined;
                    for (runs[0..n.blocks], 0..) |*x, i| x.* = .{ .start = blockOf(ino, i), .len = 1 };
                    const leaf = blockOf(ino, dir_span - 1);
                    image.writeInodeTree(g.logical, ino, 0x41ED, size, n.links, leaf, runs[0..n.blocks], n.gen);
                    if (n.written != n.blocks) {
                        _ = g.freed.swapRemove(leaf);
                        try g.dirty.put(gpa, leaf, {});
                    }
                }
                for (n.parts[0..n.blocks], 0..) |*part, i| {
                    const b = blockOf(ino, i);
                    const data = names.testing_dirs.block(part.items);
                    // A block a directory takes is logged whatever it holds.
                    const taken = i >= n.written;
                    if (!taken and std.mem.eql(u8, &data, g.logical[@intCast(b * bs)..][0..bs])) continue;
                    g.logical[@intCast(b * bs)..][0..bs].* = data;
                    _ = g.freed.swapRemove(b);
                    try g.dirty.put(gpa, b, {});
                }
                n.written = n.blocks;
            },
        }
        // The time of the change, as the kernel stamps it.
        const off: usize = @intCast(image.itable_block * bs + (ino - 1) * image.inode_size + 16);
        std.mem.writeInt(u32, g.logical[off..][0..4], g.gen, .little);
        try g.dirty.put(gpa, image.inodeBlock(ino), {});
    }

    fn pick(g: *Guest, comptime kind: @EnumLiteral()) ?u32 {
        const from = g.rand.uintLessThan(u32, inos);
        for (0..inos) |k| {
            const ino: u32 = @intCast(image.first_ino + (from + k) % inos);
            const have: []const u8 = @tagName(g.nodes[ino].kind);
            if (std.mem.eql(u8, have, @tagName(kind))) return ino;
        }
        return null;
    }

    fn aDir(g: *Guest) u32 {
        return if (g.rand.boolean()) image.root_ino else g.pick(.dir) orelse image.root_ino;
    }

    fn addEntry(g: *Guest, dir: u32, ino: u32) !void {
        const d = &g.nodes[dir];
        const t = &g.text[g.rand.uintLessThan(usize, g.text.len)];
        const left = if (g.rand.uintLessThan(u8, 3) == 0) g.left else null;
        const name = if (left) |l| (if (l.ino == ino) return else l.name) else t[0 .. 4 + g.rand.uintLessThan(usize, 20)];
        for (0..d.count()) |i| if (std.mem.eql(u8, d.entry(i).name, name)) return;
        const part = &d.parts[g.rand.uintLessThan(usize, d.blocks)];
        const at = g.rand.uintAtMost(usize, part.items.len);
        try part.insert(gpa, at, .{ .ino = ino, .name = name, .file_type = if (g.nodes[ino].isDir()) 2 else 1 });
        g.nodes[ino].links += 1;
        // A directory that outgrows a block moves half of its entries to the one it takes.
        if (part.items.len > 3 and d.blocks < dir_blocks) {
            const half = part.items.len / 2;
            try d.parts[d.blocks].appendSlice(gpa, part.items[half..]);
            part.shrinkRetainingCapacity(half);
            d.blocks += 1;
        }
        try g.put(ino);
        try g.put(dir);
    }

    fn dropEntry(g: *Guest, dir: u32, i: usize) !u32 {
        const d = &g.nodes[dir];
        const part, const k = d.at(i);
        const e = d.parts[part].orderedRemove(k);
        g.left = e;
        g.nodes[e.ino].links -= 1;
        try g.put(dir);
        return e.ino;
    }

    fn under(g: *const Guest, ino: u32, dir: u32) bool {
        if (ino == dir) return true;
        for (0..g.nodes[dir].count()) |i| {
            const e = g.nodes[dir].entry(i);
            if (g.nodes[e.ino].isDir() and g.under(ino, e.ino)) return true;
        }
        return false;
    }

    fn removeTree(g: *Guest, ino: u32) !void {
        const n = &g.nodes[ino];
        if (n.isDir()) {
            // A large tree goes in one transaction: its blocks are freed with their entries.
            for (0..n.count()) |i| {
                const e = n.entry(i);
                g.nodes[e.ino].links -= 1;
                if (g.nodes[e.ino].isDir() or g.nodes[e.ino].links == 0) try g.removeTree(e.ino) else try g.put(e.ino);
            }
            if (g.rand.uintLessThan(u8, 3) == 0) {
                // Its blocks stay, emptied one name after the other.
                for (&n.parts) |*x| x.clearRetainingCapacity();
                n.kind = .held;
                n.links = 0;
                return g.put(ino);
            }
            try g.freeBlocks(ino);
        }
        n.kind = .free;
        n.links = 0;
        try g.put(ino);
    }

    fn freeBlocks(g: *Guest, ino: u32) !void {
        const n = &g.nodes[ino];
        for (0..dir_span) |i| {
            const b = blockOf(ino, i);
            if (i >= n.written and !(i == dir_span - 1 and n.written > 4)) continue;
            _ = g.dirty.swapRemove(b);
            try g.freed.put(gpa, b, {});
        }
        n.clear();
    }

    fn change(g: *Guest) !void {
        const dir = g.aDir();
        const d = &g.nodes[dir];
        switch (g.rand.uintLessThan(u8, 15)) {
            0...3 => if (g.pick(.free)) |ino| {
                g.nodes[ino].kind = .file;
                g.nodes[ino].gen = g.gen;
                try g.addEntry(dir, ino);
                if (g.nodes[ino].links == 0) g.nodes[ino].kind = .free;
            },
            4, 5 => if (g.pick(.free)) |ino| {
                g.nodes[ino].kind = .dir;
                g.nodes[ino].gen = g.gen;
                try g.addEntry(dir, ino);
                if (g.nodes[ino].links == 0) g.nodes[ino].kind = .free;
            },
            6 => if (g.pick(.file)) |ino| try g.addEntry(dir, ino),
            7, 8 => if (d.count() > 0) {
                // Moved, into any directory but one of its own.
                const i = g.rand.uintLessThan(usize, d.count());
                const to = g.aDir();
                const ino = d.entry(i).ino;
                if (g.nodes[ino].isDir() and g.under(to, ino)) return;
                const had = g.nodes[to].count();
                try g.addEntry(to, ino);
                if (g.nodes[to].count() == had) return;
                const old = for (0..d.count()) |k| {
                    if (d.entry(k).ino == ino and !(to == dir and k == g.lastOf(dir, ino))) break k;
                } else return;
                _ = try g.dropEntry(dir, old);
                try g.put(ino);
            },
            9, 10 => if (d.count() > 0) {
                const i = g.rand.uintLessThan(usize, d.count());
                const ino = d.entry(i).ino;
                if (g.nodes[ino].isDir() and g.nodes[ino].count() > 0 and g.rand.uintLessThan(u8, 3) > 0) return;
                _ = try g.dropEntry(dir, i);
                if (g.nodes[ino].links == 0) try g.removeTree(ino) else try g.put(ino);
            },
            11, 12 => if (d.count() > 1) {
                // Moved over another file of the directory, which loses the name.
                const i = g.rand.uintLessThan(usize, d.count());
                const onto = g.rand.uintLessThan(usize, d.count());
                const ino = d.entry(i).ino;
                const was = d.entry(onto).ino;
                if (was == ino or g.nodes[ino].isDir() or g.nodes[was].isDir()) return;
                const part, const k = d.at(onto);
                d.parts[part].items[k].ino = ino;
                g.nodes[ino].links += 1;
                g.nodes[was].links -= 1;
                _ = try g.dropEntry(dir, i);
                try g.put(ino);
                if (g.nodes[was].links == 0) try g.removeTree(was) else try g.put(was);
            },
            13 => if (g.pick(.held)) |ino| {
                // The program leaves it.
                try g.freeBlocks(ino);
                g.nodes[ino].kind = .free;
                try g.put(ino);
            },
            else => if (g.pick(.file)) |ino| try g.put(ino),
        }
    }

    fn lastOf(g: *const Guest, dir: u32, ino: u32) usize {
        var last: usize = 0;
        for (0..g.nodes[dir].count()) |i| {
            if (g.nodes[dir].entry(i).ino == ino) last = i;
        }
        return last;
    }

    /// Commits what changed, or writes in place what was committed. The writes land on the disk
    /// one at a time, when `Run.landOne` says.
    fn write(g: *Guest, scratch: []u8, checkpoint: bool) !void {
        @memcpy(scratch, g.disk);
        // The disk as it will be once what is on its way landed.
        for (g.landing.items, g.bytes.items) |b, *data| scratch[@intCast(b * bs)..][0..bs].* = data.*;
        var touched: std.ArrayList(u64) = .empty;
        errdefer touched.deinit(gpa);
        if (checkpoint) {
            try g.j.checkpoint(g.committed, scratch, g.pending.keys(), &touched, gpa);
            g.pending.clearRetainingCapacity();
            g.drained.clearRetainingCapacity();
        } else {
            if (g.dirty.count() == 0) return;
            const first = g.j;
            // Room for all of it, or none is written.
            if (g.freed.count() > 0) {
                var list: [disk_blocks]u32 = undefined;
                for (g.freed.keys(), list[0..g.freed.count()]) |b, *x| x.* = @intCast(b);
                const was = g.j;
                errdefer g.j = was;
                try g.j.revoke(scratch, list[0..g.freed.count()], &touched, gpa);
                try g.j.commit(g.logical, scratch, g.dirty.keys(), &touched, gpa);
                for (g.freed.keys()) |b| _ = g.pending.swapRemove(b);
                g.freed.clearRetainingCapacity();
            } else try g.j.commit(g.logical, scratch, g.dirty.keys(), &touched, gpa);
            for (g.dirty.keys()) |b| try g.pending.put(gpa, b, {});
            g.dirty.clearRetainingCapacity();
            @memcpy(g.committed, g.logical);
            try g.treeCommitted(g.j.seq - 1);
            if (g.drained.count() > 0) {
                // No transaction before this one waits any more: a checkpoint for room names it as the
                // log's oldest, whatever of it landed.
                g.drained.clearRetainingCapacity();
                g.j.start = first.head;
                const js = scratch[journal_at * bs ..][0..bs];
                std.mem.writeInt(u32, js[0x18..0x1C], first.seq, .big);
                std.mem.writeInt(u32, js[0x1C..0x20], first.head, .big);
                image.sealJournal(js);
                try touched.insert(gpa, g.rand.uintAtMost(usize, touched.items.len), journal_at);
            }
        }
        for (touched.items) |b| {
            try g.landing.append(gpa, b);
            try g.bytes.append(gpa, scratch[@intCast(b * bs)..][0..bs].*);
        }
        touched.deinit(gpa);
    }

    /// Writes in place what was committed, and leaves the journal's tail for the next commit to move.
    fn drain(g: *Guest, scratch: []u8) !void {
        const start = g.j.start;
        var blocks = try g.pending.clone(gpa);
        defer blocks.deinit(gpa);
        try g.write(scratch, true);
        if (blocks.count() == 0) return;
        // The journal's superblock is the last of them.
        _ = g.landing.pop();
        _ = g.bytes.pop();
        g.j.start = start;
        std.mem.swap(@TypeOf(blocks), &blocks, &g.drained);
    }

    /// Notes what transaction `seq` does to the names of the tree.
    fn treeCommitted(g: *Guest, seq: u32) !void {
        var next: std.StringArrayHashMapUnmanaged(void) = .empty;
        errdefer next.deinit(gpa);
        for (&g.nodes, 0..) |*n, dir| for (0..n.count()) |k| {
            const e = n.entry(k);
            const line = try lineOf(@intCast(dir), e.name, e.ino, g.nodes[e.ino].gen);
            const slot = try next.getOrPut(gpa, line);
            if (slot.found_existing) gpa.free(line);
        };
        var said: Said = .{ .seq = seq };
        for (g.tree.keys()) |k| if (!next.contains(k)) try said.add('-', k);
        for (next.keys()) |k| if (!g.tree.contains(k)) try said.add('+', k);
        for (g.tree.keys()) |k| gpa.free(k);
        g.tree.deinit(gpa);
        g.tree = next;
        try g.said.append(gpa, said);
    }

    /// Commits what changed, written in place first when the log has no room.
    fn commit(g: *Guest, scratch: []u8) !void {
        g.write(scratch, false) catch |err| switch (err) {
            error.JournalFull => {
                try g.write(scratch, true);
                try g.write(scratch, false);
            },
            else => return err,
        };
    }

    /// Whether `path`, a mark's rest or whole, leads to `ino` in the tree.
    fn leads(g: *const Guest, path: []const u8, ino: u32) bool {
        var cur: u32 = image.root_ino;
        var rest = path;
        if (path.len > 0 and path[0] == '<') {
            const close = std.mem.indexOfScalar(u8, path, '>') orelse return false;
            const space = std.mem.indexOfScalar(u8, path, ' ') orelse return false;
            cur = std.fmt.parseInt(u32, path[space + 1 .. close], 10) catch return false;
            rest = path[close + 1 ..];
        }
        var it = std.mem.tokenizeScalar(u8, rest, '/');
        while (it.next()) |name| {
            cur = for (0..g.nodes[cur].count()) |i| {
                const e = g.nodes[cur].entry(i);
                if (std.mem.eql(u8, e.name, name)) break e.ino;
            } else return false;
        }
        return cur == ino;
    }
};

fn lineOf(dir: u32, name: []const u8, ino: u32, gen: u32) ![]u8 {
    return std.fmt.allocPrint(gpa, "{d}/{s} {d}.{d}", .{ dir, name, ino, gen });
}

/// Names taken away (`-`) and given (`+`) by one transaction, each `dir/name inode.generation`.
const Said = struct {
    seq: u32,
    lines: std.ArrayList([]u8) = .empty,

    fn deinit(s: *Said) void {
        for (s.lines.items) |l| gpa.free(l);
        s.lines.deinit(gpa);
    }

    fn add(s: *Said, sign: u8, line: []const u8) !void {
        const l = try std.fmt.allocPrint(gpa, "{c}{s}", .{ sign, line });
        errdefer gpa.free(l);
        try s.lines.append(gpa, l);
    }

    /// Whether no name is taken away after another file was given it: who reads the lines in their
    /// order is left with the names the tree has.
    fn inOrder(s: *const Said) bool {
        for (s.lines.items, 0..) |given, i| {
            if (given[0] != '+') continue;
            for (s.lines.items[i + 1 ..]) |l| {
                if (l[0] == '-' and std.mem.eql(u8, nameIn(l), nameIn(given))) return false;
            }
        }
        return true;
    }

    /// The `dir/name` of a line.
    fn nameIn(line: []const u8) []const u8 {
        return line[1 .. std.mem.lastIndexOfScalar(u8, line, ' ') orelse line.len];
    }

    fn less(_: void, a: []u8, b: []u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// Whether the two say the same names, each once.
    fn same(a: *Said, b: *Said) bool {
        std.mem.sort([]u8, a.lines.items, {}, less);
        std.mem.sort([]u8, b.lines.items, {}, less);
        if (a.lines.items.len != b.lines.items.len) return false;
        for (a.lines.items, b.lines.items) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }
};

/// The observer of a guest, its names read beside the guest's writes.
const Run = struct {
    g: Guest,
    mr: image.MemReader = undefined,
    obs: Observer = undefined,
    reader: observer.NameReader = undefined,
    scratch: []u8,
    /// Writes land between the reader's calls.
    busy: bool = false,
    /// The reader holds the observer: nothing lands.
    held: bool = false,
    /// The write to come, counted from 1, that lands torn when it is one of the log's copies.
    torn: usize = 0,

    /// A gap was said since every name was last known.
    missed: bool = false,
    /// The names the facts of the transaction being applied say.
    heard: Said = .{ .seq = 0 },
    /// Some of its names were a gap: those told are still each one of its own.
    unsure: bool = false,
    wrong: bool = false,
    /// Holds each transaction's facts to what it did.
    exact: bool = false,
    /// The kernel runs, nothing it does is missed and the tables hold all of it: no gap is said of its
    /// log, nor of a block it writes in place.
    whole: bool = false,
    gapped: bool = false,

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        switch (e) {
            .gap => |g| {
                r.missed = true;
                if (r.whole) switch (g.reason) {
                    // A directory may not be read yet, and this guest clears no bit of the blocks it frees.
                    .names_unknown, .taken_back => {},
                    else => r.gapped = true,
                };
                r.unsure = r.unsure or g.ino != 0;
            },
            .fact => |f| r.hear(&f.fact) catch {
                r.wrong = true;
            },
            .commit => |seq| r.committed(seq),
        }
    }

    fn hear(r: *Run, f: *const @FieldType(@FieldType(observer.Event, "fact"), "fact")) !void {
        const key = f.file orelse return;
        const entry = f.entry orelse return;
        const line = try lineOf(@intCast(entry.parent), entry.name.slice(), @intCast(key.ino), key.gen);
        defer gpa.free(line);
        switch (f.op) {
            .create, .link => try r.heard.add('+', line),
            .unlink => try r.heard.add('-', line),
            .rename => {
                const o = f.old orelse return error.NoOldName;
                const was = try lineOf(@intCast(o.parent), o.name.slice(), @intCast(key.ino), key.gen);
                defer gpa.free(was);
                try r.heard.add('-', was);
                try r.heard.add('+', line);
            },
            .write, .change, .unowned => {},
        }
    }

    fn committed(r: *Run, seq: u32) void {
        defer {
            r.heard.deinit();
            r.heard = .{ .seq = 0 };
            r.unsure = false;
        }
        while (r.g.said.items.len > 0) {
            var want = r.g.said.orderedRemove(0);
            defer want.deinit();
            if (want.seq != seq) continue;
            if (!r.heard.inOrder()) r.wrong = true;
            if (!r.exact) return;
            if (!r.unsure) {
                if (!r.heard.same(&want)) r.wrong = true;
                return;
            }
            for (r.heard.lines.items) |l| {
                for (want.lines.items) |w| {
                    if (std.mem.eql(u8, l, w)) break;
                } else r.wrong = true;
            }
            return;
        }
    }

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        // A block half read when a write lands on it is torn.
        try r.mr.reader().get(b, out);
        const half = bs / 2;
        if (r.busy and !r.held) {
            r.landSome();
            var now: ext4.Block = undefined;
            try r.mr.reader().get(b, &now);
            @memcpy(out[half..], now[half..]);
        }
    }

    fn lock(ctx: *anyopaque) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        if (r.busy) r.landSome();
        r.held = true;
    }

    fn unlock(ctx: *anyopaque) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.held = false;
        if (r.busy) r.landSome();
    }

    fn landSome(r: *Run) void {
        if (r.g.rand.uintLessThan(u8, 4) > 0) return;
        for (0..r.g.rand.uintLessThan(usize, 4)) |_| r.landOne();
    }

    fn landOne(r: *Run) void {
        if (r.g.landing.items.len == 0) return;
        const b = r.g.landing.orderedRemove(0);
        const data = r.g.bytes.orderedRemove(0);
        const at = r.g.disk[@intCast(b * bs)..][0..bs];
        at.* = data;
        // The journal's own superblock is one sector, which no crash tears.
        if (r.torn == 1 and b > journal_at) at[at.len / 2] ^= 0xFF;
        r.torn -|= 1;
        const held = r.held;
        r.held = true;
        r.obs.written(b, at);
        r.held = held;
    }

    fn landAll(r: *Run) void {
        while (r.g.landing.items.len > 0) r.landOne();
    }

    fn start(r: *Run, limits: observer.Limits) !void {
        r.mr = .{ .img = r.g.disk };
        r.held = true;
        r.obs = try Observer.init(gpa, .{ .ctx = r, .read = read }, .{ .ctx = r, .emit = emit }, 1, limits);
        r.held = false;
        r.reader = try observer.NameReader.init(gpa, &r.obs, .{ .ctx = r, .lock = lock, .unlock = unlock });
    }

    fn stop(r: *Run) void {
        r.reader.deinit();
        r.obs.deinit();
        r.heard.deinit();
        r.heard = .{ .seq = 0 };
    }

    /// The kernel starts: it writes in place what the log it finds holds, and empties the log. The
    /// names are read before, meanwhile or after.
    fn boot(r: *Run) !void {
        const rand = r.g.rand;
        if (rand.boolean()) for (0..rand.uintLessThan(usize, 80)) |_| {
            _ = r.reader.step();
        };
        if (r.g.j.start != 0) {
            // It goes on one transaction past the last it found.
            if (rand.boolean()) r.g.j.seq += 1;
            for (r.g.drained.keys()) |b| try r.g.pending.put(gpa, b, {});
            try r.g.write(r.scratch, true);
            r.busy = rand.boolean();
            if (r.busy) for (0..rand.uintLessThan(usize, 80)) |_| {
                _ = r.reader.step();
            };
            r.busy = false;
            r.landAll();
        }
        // The kernel's own writes of what the log held are gaps, and nothing was missed.
        r.missed = false;
        try r.check(false);
    }

    /// No path given is wrong; with `whole`, none is missing.
    fn check(r: *Run, whole: bool) !void {
        if (r.wrong) return error.WrongFact;
        if (r.gapped) return error.Gap;
        var buf: [observer.path_max]u8 = undefined;
        for (image.first_ino..image.inodes + 1) |i| {
            const ino: u32 = @intCast(i);
            const n = &r.g.nodes[ino];
            const p = r.obs.path(ino, &buf);
            if (!r.g.leads(p, ino)) return error.WrongPath;
            if (whole and n.links > 0 and p[0] != '/') return error.NoPath;
        }
    }
};

const small: observer.Limits = .{
    .journal_blocks = 40,
    .shadows = 200,
    .names = .{ .names = 4096, .bytes = 1 << 18, .dirs = 128, .blocks = 256 },
    .logged = 512,
};

/// Tables that fill: of names, of committed copies, and of blocks known by the log.
const cramped: observer.Limits = .{
    .journal_blocks = 24,
    .shadows = 6,
    .names = .{ .names = 24, .bytes = 40 << 10, .dirs = 9, .blocks = 10 },
    .logged = 12,
};

/// One guest's life. With `faults`, some transactions are never seen whole; with `roomy`, the
/// limits hold everything, so that no path may be missing once the names are read.
fn play(seed: u64, limits: observer.Limits, faults: bool, roomy: bool) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var r: Run = .{ .g = undefined, .scratch = try gpa.alloc(u8, disk_blocks * bs), .exact = !faults };
    defer gpa.free(r.scratch);
    try r.g.init(rand);
    defer r.g.deinit();
    const g = &r.g;
    // What the base disk holds.
    for (0..rand.uintLessThan(usize, 60)) |_| try g.change();
    try g.write(r.scratch, false);
    for (g.landing.items, g.bytes.items) |b, *data| g.disk[@intCast(b * bs)..][0..bs].* = data.*;
    g.landing.clearRetainingCapacity();
    g.bytes.clearRetainingCapacity();
    try r.start(limits);
    defer r.stop();
    try r.boot();
    for (0..120) |_| {
        r.whole = !faults and roomy;
        switch (rand.uintLessThan(u8, 16)) {
            0...6 => {
                for (0..1 + rand.uintLessThan(usize, 5)) |_| try g.change();
                const before = g.landing.items.len;
                try g.commit(r.scratch);
                if (faults and before == 0 and g.landing.items.len > 0 and rand.uintLessThan(u8, 8) == 0) {
                    // One of its blocks is torn, on the disk as in what the observer is given.
                    r.torn = 1 + rand.uintLessThan(usize, g.landing.items.len);
                }
                r.landAll();
            },
            7, 8 => {
                if (rand.boolean()) try g.drain(r.scratch) else try g.write(r.scratch, true);
                r.landAll();
            },
            9 => {
                // The computer starts again on the disk as it is, its log empty or not.
                r.whole = false;
                r.stop();
                try r.start(limits);
                try r.boot();
            },
            10...13 => {
                r.busy = true;
                // Changes are committed while the names are read.
                for (0..3) |_| try g.change();
                try g.commit(r.scratch);
                for (0..rand.uintLessThan(usize, 60)) |_| _ = r.reader.step();
                // What was committed is written in place, and the log begun again over itself.
                if (rand.boolean()) try g.write(r.scratch, true);
                try g.change();
                try g.commit(r.scratch);
                for (0..rand.uintLessThan(usize, 60)) |_| _ = r.reader.step();
                r.busy = false;
                r.landAll();
            },
            else => while (r.reader.step()) {},
        }
        const idle = !r.reader.step();
        try r.check(idle and !r.missed and roomy);
        if (idle and r.missed and !r.obs.namesWait()) {
            // The log goes on, and what was missed is written in place: every name comes back.
            try g.write(r.scratch, true);
            r.landAll();
            for (0..2) |_| {
                try g.change();
                g.gen += 1;
                try g.put(image.root_ino);
                try g.commit(r.scratch);
                r.landAll();
                while (r.reader.step()) {}
            }
            try r.check(roomy);
            r.missed = false;
        }
    }
}

const seeds = 60;

test "every path said is the guest's own, whatever is written while the names are read" {
    for (0..seeds) |seed| play(seed, small, false, true) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

test "after transactions the observer missed, no path is wrong and every path comes back" {
    // Some transactions are torn, and some hold more blocks than are kept.
    var limits = small;
    limits.journal_blocks = 9;
    for (0..seeds) |seed| play(seed, limits, true, true) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

test "with every table full, no path is wrong" {
    for (0..seeds) |seed| play(seed, cramped, true, false) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

test "with room for almost no copy of a block, every fact is told and every path comes back" {
    var limits = small;
    limits.shadows = 3;
    for (0..seeds) |seed| play(seed, limits, false, true) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

test "with no room for the disk's names, a fact told is true and the rest is a gap" {
    var limits = small;
    limits.names = cramped.names;
    for (0..seeds) |seed| play(seed, limits, false, false) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}
