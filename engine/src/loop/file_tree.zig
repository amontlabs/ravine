//! Which files a stretch of the record changed, from the disk source's lines (`DiffFolder` in server.zig
//! reads them): each path that was there at its start and each that is at its end.
//!
//! The paths are held as a tree of names, so that a folder moved takes along all that is known in it: one
//! made and filled before it is renamed has its files under its new name, and one that was there before has
//! them gone from the old name and come under the new, as a file that is renamed has. A file or a folder is
//! one node as long as it lives. The node keeps two places: where it was at the start and where it is now.
//!
//! The lines of one commit are taken together. The disk source says them by the names the commit leaves,
//! and an inode's change before its names: `mv a b` is `change b`, then `rename a > b`. So the names that go
//! are taken away first, then those that come are given, a folder before what lies in it, and only then does
//! each change find its file. The order of the lines within a commit says nothing more, which also mends the
//! records of older helpers, where a name could be said taken before it was said left. What went with a
//! removed folder is named by the commit before: those lines come first, and are told by that.
//!
//! A line that gives no commit is one by itself, and one that gives no inode is of whatever has its path.

const std = @import("std");

const none = std.math.maxInt(u32);
const root = 0;

/// The longest path a line gives: a folder's, and a name in it.
const path_max = 4096 + 1 + 255;

/// A file as the filesystem tells it from every other: its inode is another's once it is gone.
pub const Id = struct {
    ino: u64,
    gen: u64,

    fn differs(a: ?Id, b: ?Id) bool {
        return !std.meta.eql(a orelse return false, b orelse return false);
    }
};

/// The transaction a line is of: its number, in one count of the source's lines.
pub const Commit = struct { count: u64, tid: u64 };

pub const Op = enum {
    create,
    link,
    rename,
    unlink,
    /// Any other: of a file's bytes, or of what its inode says.
    change,

    fn gives(op: Op) bool {
        return switch (op) {
            .create, .link, .rename => true,
            .unlink, .change => false,
        };
    }

    fn takes(op: Op) bool {
        return switch (op) {
            .unlink => true,
            .create, .link, .rename, .change => false,
        };
    }

    fn changes(op: Op) bool {
        return switch (op) {
            .change => true,
            .create, .link, .rename, .unlink => false,
        };
    }
};

pub const Line = struct {
    op: Op,
    path: []const u8,
    /// Of a rename, the name left.
    old: ?[]const u8 = null,
    size: ?u64 = null,
    id: ?Id = null,
    commit: ?Commit = null,
};

/// What a path was at the start and is at the end, each with the size it had, when a line gave it.
pub const Ends = struct {
    was: bool = false,
    is: bool = false,
    was_size: ?u64 = null,
    size: ?u64 = null,
};
pub const Changes = std.StringArrayHashMapUnmanaged(Ends);

const Place = struct { parent: u32, name: []const u8 };

const Node = struct {
    /// Its folder, or `none` once it is in no folder.
    parent: u32,
    name: []const u8,
    /// Where it was at the start of the span; null when it was not there.
    was: ?Place = null,
    /// A line named it: else it is only on the way to a file that one named.
    known: bool = false,
    was_known: bool = false,
    /// A line of the span named it.
    touched: bool = false,
    /// Its name goes in the commit under way.
    leaves: bool = false,
    size: ?u64 = null,
    was_size: ?u64 = null,
    id: ?Id = null,
    /// The first of what lies in it, and its neighbours in its own folder.
    first: u32 = none,
    next: u32 = none,
    prev: u32 = none,

    const free: Node = .{ .parent = none, .name = "" };
};

pub const Tree = struct {
    gpa: std.mem.Allocator,
    /// By number; the first is the root, whose own place is nowhere.
    nodes: std.ArrayList(Node) = .empty,
    /// Numbers let go of, to be given again.
    spare: std.ArrayList(u32) = .empty,
    /// Every node in a folder, by the folder and its name there.
    places: std.HashMapUnmanaged(u32, void, NodeContext, std.hash_map.default_max_load_percentage) = .empty,
    /// The span began: from then on what is gone is kept as long as it was there at the start.
    began: bool = false,
    /// The lines read of the commit under way, their paths in `held_text`.
    held: std.ArrayList(Line) = .empty,
    held_text: std.heap.ArenaAllocator,
    held_bytes: usize = 0,

    /// Past these the lines held are taken as a commit of their own.
    const held_max = 1 << 17;
    const held_bytes_max = 64 << 20;
    const Error = error{OutOfMemory};

    pub fn init(gpa: std.mem.Allocator) Tree {
        return .{ .gpa = gpa, .held_text = .init(gpa) };
    }

    pub fn deinit(t: *Tree) void {
        for (t.nodes.items) |*n| t.freeNames(n);
        t.nodes.deinit(t.gpa);
        t.spare.deinit(t.gpa);
        t.places.deinit(t.gpa);
        t.held.deinit(t.gpa);
        t.held_text.deinit();
    }

    /// How many files and folders it holds, those on the way to one named included.
    pub fn count(t: *const Tree) usize {
        return t.nodes.items.len - @min(t.nodes.items.len, 1) - t.spare.items.len;
    }

    /// Takes a line, in the record's order. Its texts are copied.
    pub fn take(t: *Tree, l: Line) Error!void {
        const whole = t.held.items.len == 0 or (std.meta.eql(t.held.items[0].commit, l.commit) and
            t.held.items.len < held_max and t.held_bytes < held_bytes_max);
        if (!whole or l.commit == null) try t.settle();
        if (l.commit == null) return t.apply(&.{l});
        var kept = l;
        const text = t.held_text.allocator();
        kept.path = try text.dupe(u8, l.path);
        if (l.old) |o| kept.old = try text.dupe(u8, o);
        try t.held.append(t.gpa, kept);
        t.held_bytes += l.path.len + if (l.old) |o| o.len else 0;
    }

    fn settle(t: *Tree) Error!void {
        if (t.held.items.len == 0) return;
        try t.apply(t.held.items);
        t.held.clearRetainingCapacity();
        t.held_bytes = 0;
        _ = t.held_text.reset(.{ .retain_with_limit = 1 << 20 });
    }

    /// What the tree holds now is what was there at the start of the span: the lines that follow are of it.
    pub fn begin(t: *Tree) Error!void {
        try t.settle();
        _ = try t.rootNode();
        t.began = true;
        for (t.nodes.items[root + 1 ..]) |*n| {
            if (n.parent == none) continue;
            n.was = .{ .parent = n.parent, .name = n.name };
            n.was_known = n.known;
            n.was_size = n.size;
        }
    }

    /// Gives each file a line of the span named, and that is still there, the size `sizes` has for it: what
    /// lines that could not name it said last.
    pub fn resize(t: *Tree, sizes: *const std.AutoArrayHashMapUnmanaged(Id, ?u64)) Error!void {
        if (sizes.count() == 0) return;
        try t.settle();
        for (t.nodes.items) |*n| {
            if (n.parent == none or !n.touched) continue;
            const size = sizes.get(n.id orelse continue) orelse continue;
            if (size) |s| n.size = s;
        }
    }

    /// The same files in a tree of their own, before the span: another branch goes on from here.
    pub fn branch(t: *Tree, gpa: std.mem.Allocator) Error!Tree {
        try t.settle();
        std.debug.assert(!t.began);
        var c: Tree = .init(gpa);
        errdefer c.deinit();
        try c.nodes.ensureTotalCapacityPrecise(gpa, t.nodes.items.len);
        for (t.nodes.items) |n| {
            var m = n;
            m.name = try gpa.dupe(u8, n.name);
            c.nodes.appendAssumeCapacity(m);
        }
        try c.spare.ensureTotalCapacity(gpa, t.nodes.items.len);
        c.spare.appendSliceAssumeCapacity(t.spare.items);
        try c.places.ensureTotalCapacityContext(gpa, t.places.count(), .{ .nodes = c.nodes.items });
        for (c.nodes.items, 0..) |*n, i| {
            if (n.parent != none) c.places.putAssumeCapacityContext(@intCast(i), {}, .{ .nodes = c.nodes.items });
        }
        return c;
    }

    // --- One commit.

    /// A name that goes in a commit: the node that has it, the folder it leaves, and whether another name
    /// in the commit is given to it.
    const Leaving = struct { node: u32, folder: u32, came: bool = false };

    fn apply(t: *Tree, lines: []const Line) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Most commits change files and no name. A change of a file that then went is of no file any more.
        const named = for (lines) |l| {
            if (!l.op.changes()) break true;
        } else false;
        const passed = if (named) try t.applyNames(arena, lines) else null;
        for (lines, 0..) |*l, i| {
            if (l.op.changes() and !(if (passed) |p| p.isSet(i) else false)) try t.changed(l);
        }
    }

    /// Takes away the names that go, and gives those that come. Returns the changes that are of a file the
    /// commit removed, by the name that went.
    fn applyNames(t: *Tree, arena: std.mem.Allocator, lines: []const Line) Error!std.DynamicBitSetUnmanaged {
        // The names that go, those of one file in a chain, and for each name that comes the one of the same
        // file that went. `gone` is each file that is given none.
        var gone: std.AutoHashMapUnmanaged(Id, void) = .empty;
        var went_of: std.AutoHashMapUnmanaged(Id, u32) = .empty;
        const chain = try arena.alloc(u32, lines.len);
        const pair = try arena.alloc(u32, lines.len);
        @memset(pair, none);
        const early = earlyOf(lines);
        for (lines, 0..) |*l, i| {
            if (!l.op.takes()) continue;
            const id = l.id orelse continue;
            const g = try went_of.getOrPut(arena, id);
            chain[i] = if (g.found_existing) g.value_ptr.* else none;
            g.value_ptr.* = @intCast(i);
            try gone.put(arena, id, {});
        }
        var moves: Tree = .init(arena);
        for (lines, 0..) |*l, i| {
            if (l.op.gives()) if (l.id) |id| {
                _ = gone.remove(id);
            };
            const from = switch (l.op) {
                .rename => l.old orelse continue,
                .link => from: {
                    const w = went_of.getPtr(l.id orelse continue) orelse continue;
                    if (w.* == none) continue;
                    pair[i] = w.*;
                    w.* = chain[w.*];
                    break :from lines[pair[i]].path;
                },
                .create, .unlink, .change => continue,
            };
            const place = try moves.make(l.path, false);
            const m = &moves.nodes.items[place];
            // All this tree keeps of a place is the path that was moved to it. `touched` says that that one
            // is as it was before the commit.
            m.was = .{ .parent = none, .name = from };
            m.touched = pair[i] < early;
        }

        // Each name that goes is found while every folder is where it was.
        const leaving = try arena.alloc(?Leaving, lines.len);
        @memset(leaving, null);
        for (lines, leaving, 0..) |*l, *out, i| {
            const name = switch (l.op) {
                .unlink => l.path,
                .rename => l.old orelse continue,
                .create, .link, .change => continue,
            };
            const before = if (i < early) name else try pathBefore(arena, &moves, name);
            var at = t.find(before) orelse try t.make(before, true);
            // Which of the two names it goes by is told by the file that is there, when that is known.
            if (before.ptr != name.ptr and Id.differs(t.nodes.items[at].id, l.id)) {
                if (t.find(name)) |other| if (std.meta.eql(t.nodes.items[other].id, l.id)) {
                    at = other;
                };
            }
            const n = &t.nodes.items[at];
            if (n.leaves) continue;
            t.mention(n);
            n.leaves = true;
            out.* = .{ .node = at, .folder = n.parent };
        }
        var passed: std.DynamicBitSetUnmanaged = try .initEmpty(arena, lines.len);
        for (lines, 0..) |*l, i| {
            if (!l.op.changes()) continue;
            if (l.id) |id| if (!gone.contains(id)) continue;
            const n = &t.nodes.items[t.find(l.path) orelse continue];
            if (n.leaves and !Id.differs(n.id, l.id)) passed.set(i);
        }
        for (leaving) |*x| if (x.*) |*l| t.detach(l.node);

        // A folder comes before what lies in it, whose path is longer.
        var coming: std.ArrayList(u32) = .empty;
        for (lines, 0..) |*l, i| {
            if (l.op.gives()) try coming.append(arena, @intCast(i));
        }
        std.mem.sort(u32, coming.items, lines, shorter);
        for (coming.items) |i| {
            const l = &lines[i];
            const from: ?*Leaving = switch (l.op) {
                .rename => if (leaving[i]) |*x| x else null,
                .link => if (pair[i] == none) null else if (leaving[pair[i]]) |*x| x else null,
                .create, .unlink, .change => null,
            };
            const same = if (from) |x| !x.came and t.nodes.items[x.node].parent == none and !Id.differs(t.nodes.items[x.node].id, l.id) else false;
            const node = if (same) blk: {
                from.?.came = true;
                break :blk from.?.node;
            } else try t.newNode();
            try t.attach(node, l.path);
            t.set(node, l);
        }
        for (leaving) |x| if (x) |l| {
            t.nodes.items[l.node].leaves = false;
            if (!l.came) t.letGo(l.node);
        };
        for (leaving) |x| if (x) |l| t.prune(l.folder);
        return passed;
    }

    /// How many lines at the start of a commit go by the names before it: what the commit did to a folder
    /// that was removed, and to what lay in it. Those end where a change follows names that went, with other
    /// names that go after it: the folder that held the removed one changed too, and lost it.
    fn earlyOf(lines: []const Line) usize {
        var went = false;
        var end: usize = 0;
        for (lines, 0..) |*l, i| switch (l.op) {
            .unlink => {
                if (end > 0) return end;
                went = true;
            },
            .change => if (went and end == 0) {
                end = i;
            },
            .create, .link, .rename => {},
        };
        return 0;
    }

    fn shorter(lines: []const Line, a: u32, b: u32) bool {
        const x = lines[a].path.len;
        const y = lines[b].path.len;
        return if (x == y) a < b else x < y;
    }

    /// The path that name `path`, which went in the commit, had before it: the folders it lies in may have
    /// moved, each in `moves` at its new place.
    fn pathBefore(arena: std.mem.Allocator, moves: *const Tree, path: []const u8) Error![]const u8 {
        if (moves.nodes.items.len == 0) return path;
        var cur = path;
        var rest: []const u8 = "";
        // A folder in a moved one may have moved as well. More of them in one commit are left as they are.
        for (0..16) |_| {
            var at: u32 = root;
            var from: ?struct { *const Node, usize } = null;
            var it: Parts = .{ .path = cur };
            while (it.next()) |name| {
                at = moves.child(at, name) orelse break;
                // Another file may have come to the name itself: only what it lies in is looked for.
                if (it.at <= cur.len and moves.nodes.items[at].was != null) from = .{ &moves.nodes.items[at], it.end };
            }
            const m, const end = from orelse break;
            const was = m.was orelse break;
            rest = try std.mem.concat(arena, u8, &.{ cur[end..], rest });
            cur = was.name;
            if (m.touched) break;
        } else return path;
        return if (rest.len == 0) path else std.mem.concat(arena, u8, &.{ cur, rest });
    }

    /// A line says that the file at its path changed.
    fn changed(t: *Tree, l: *const Line) Error!void {
        const node = t.find(l.path) orelse try t.make(l.path, true);
        if (Id.differs(t.nodes.items[node].id, l.id)) {
            // Another file has the name, and no line said how: the one known there is gone.
            t.detach(node);
            t.letGo(node);
            const other = try t.newNode();
            try t.attach(other, l.path);
            t.set(other, l);
        } else t.set(node, l);
    }

    fn set(t: *Tree, node: u32, l: *const Line) void {
        const n = &t.nodes.items[node];
        t.mention(n);
        if (l.id != null) n.id = l.id;
        if (l.size) |s| n.size = s;
    }

    /// A line names node `n`.
    fn mention(t: *const Tree, n: *Node) void {
        n.known = true;
        if (!t.began) return;
        n.touched = true;
        n.was_known = n.was != null;
    }

    // --- Nodes and their places.

    /// The names of a path, one at a time. A key that is no path (`recorder.named`) is one name.
    const Parts = struct {
        path: []const u8,
        /// Where the next name starts, past the end after the last.
        at: usize = 0,
        /// Where the name given last ends.
        end: usize = 0,

        fn next(p: *Parts) ?[]const u8 {
            if (p.at > p.path.len) return null;
            const whole = p.path.len > 0 and p.path[0] == 0;
            p.end = if (whole) p.path.len else std.mem.indexOfScalarPos(u8, p.path, p.at, '/') orelse p.path.len;
            defer p.at = p.end + 1;
            return p.path[p.at..p.end];
        }
    };

    fn hashOf(parent: u32, name: []const u8) u64 {
        return std.hash.Wyhash.hash(parent, name);
    }

    const NodeContext = struct {
        nodes: []const Node,

        pub fn hash(c: NodeContext, i: u32) u64 {
            return hashOf(c.nodes[i].parent, c.nodes[i].name);
        }

        pub fn eql(_: NodeContext, a: u32, b: u32) bool {
            return a == b;
        }
    };

    const PlaceContext = struct {
        nodes: []const Node,

        pub fn hash(_: PlaceContext, p: Place) u64 {
            return hashOf(p.parent, p.name);
        }

        pub fn eql(c: PlaceContext, p: Place, i: u32) bool {
            return c.nodes[i].parent == p.parent and std.mem.eql(u8, c.nodes[i].name, p.name);
        }
    };

    fn child(t: *const Tree, parent: u32, name: []const u8) ?u32 {
        return t.places.getKeyAdapted(Place{ .parent = parent, .name = name }, PlaceContext{ .nodes = t.nodes.items });
    }

    fn find(t: *const Tree, path: []const u8) ?u32 {
        var at: u32 = root;
        var it: Parts = .{ .path = path };
        while (it.next()) |name| at = t.child(at, name) orelse return null;
        return at;
    }

    /// The node at `path`, made with every folder on the way that is not known. One `found` was there all
    /// along: it was at the start too, where its folder was then, unless the span made that.
    fn make(t: *Tree, path: []const u8, found: bool) Error!u32 {
        var at = try t.rootNode();
        var it: Parts = .{ .path = path };
        while (it.next()) |name| {
            at = t.child(at, name) orelse blk: {
                const node = try t.newNode();
                try t.put(node, at, name);
                const n = &t.nodes.items[node];
                if (t.began and found and t.nodes.items[at].was != null) n.was = .{ .parent = at, .name = n.name };
                break :blk node;
            };
        }
        return at;
    }

    fn rootNode(t: *Tree) Error!u32 {
        if (t.nodes.items.len == 0) try t.nodes.append(t.gpa, .{ .parent = none, .name = "", .was = .{ .parent = none, .name = "" } });
        return root;
    }

    fn newNode(t: *Tree) Error!u32 {
        _ = try t.rootNode();
        try t.spare.ensureTotalCapacity(t.gpa, t.nodes.items.len + 1);
        if (t.spare.pop()) |i| return i;
        try t.nodes.append(t.gpa, .free);
        return @intCast(t.nodes.items.len - 1);
    }

    /// Puts node `node`, which is in no folder, at `path`. What is there already is gone.
    fn attach(t: *Tree, node: u32, path: []const u8) Error!void {
        const cut = if (path.len > 0 and path[0] == 0) null else std.mem.lastIndexOfScalar(u8, path, '/');
        // A folder no line named was there all along: one that was made has a line that says so.
        const parent = if (cut) |c| t.find(path[0..c]) orelse try t.make(path[0..c], true) else try t.rootNode();
        const name = if (cut) |c| path[c + 1 ..] else path;
        if (t.child(parent, name)) |there| {
            t.detach(there);
            t.letGo(there);
        }
        try t.put(node, parent, name);
    }

    fn put(t: *Tree, node: u32, parent: u32, name: []const u8) Error!void {
        const own = try t.gpa.dupe(u8, name);
        errdefer t.gpa.free(own);
        const n = &t.nodes.items[node];
        const old = n.name;
        const kept = if (n.was) |w| w.name.ptr == old.ptr else false;
        n.parent = parent;
        n.name = own;
        t.places.putContext(t.gpa, node, {}, .{ .nodes = t.nodes.items }) catch |err| {
            n.parent = none;
            n.name = old;
            return err;
        };
        if (!kept) t.gpa.free(old);
        const p = &t.nodes.items[parent];
        n.prev = none;
        n.next = p.first;
        if (p.first != none) t.nodes.items[p.first].prev = node;
        p.first = node;
    }

    /// Takes node `node` out of its folder, with all that lies in it.
    fn detach(t: *Tree, node: u32) void {
        const n = &t.nodes.items[node];
        if (n.parent == none) return;
        _ = t.places.removeContext(node, .{ .nodes = t.nodes.items });
        if (n.prev == none) t.nodes.items[n.parent].first = n.next else t.nodes.items[n.prev].next = n.next;
        if (n.next != none) t.nodes.items[n.next].prev = n.prev;
        n.parent = none;
        n.next = none;
        n.prev = none;
    }

    /// Frees node `node`, which is in no folder any more, and what lies in it, but for what was there at the
    /// start of the span: that is told gone.
    fn letGo(t: *Tree, node: u32) void {
        var at = node;
        while (true) {
            const n = &t.nodes.items[at];
            if (n.first != none) {
                at = n.first;
                continue;
            }
            const up = n.parent;
            const done = at == node;
            t.detach(at);
            if (n.was == null) {
                t.freeNames(n);
                n.* = .free;
                t.spare.appendAssumeCapacity(at);
            }
            if (done) return;
            at = up;
        }
    }

    /// Lets go of folder `node`, and of those it lies in, while each is empty and no line named it.
    fn prune(t: *Tree, node: u32) void {
        var at = node;
        while (at != root and at != none) {
            const n = &t.nodes.items[at];
            if (n.known or n.was != null or n.first != none or n.parent == none) return;
            const up = n.parent;
            t.detach(at);
            t.letGo(at);
            at = up;
        }
    }

    fn freeNames(t: *Tree, n: *const Node) void {
        if (n.was) |w| if (w.name.ptr != n.name.ptr) t.gpa.free(w.name);
        t.gpa.free(n.name);
    }

    // --- What changed.

    /// Every path a line of the span is about, or that moved with its folder, each once: what it was at the
    /// start and is now. In memory of `arena`.
    pub fn changes(t: *Tree, arena: std.mem.Allocator) Error!Changes {
        try t.settle();
        var out: Changes = .empty;
        const nodes = t.nodes.items;
        const moved = try arena.alloc(Moved, nodes.len);
        @memset(moved, .unasked);
        if (nodes.len > 0) moved[root] = .no;
        var text: std.ArrayList(u8) = .empty;
        var was_text: std.ArrayList(u8) = .empty;
        var way: std.ArrayList(u32) = .empty;
        for (nodes, 0..) |*n, i| {
            if (i == root or !(n.known or n.was_known)) continue;
            const stays, const there = switch (try t.movedOf(arena, &way, moved, @intCast(i))) {
                .no => .{ true, true },
                .yes => .{ false, true },
                .gone, .unasked => .{ false, false },
            };
            if (stays and !n.touched) continue;
            const was = if (n.was_known) try t.pathOf(arena, &was_text, @intCast(i), .was) else null;
            const now = if (n.known and there) try t.pathOf(arena, &text, @intCast(i), .now) else null;
            // Above the folder both paths start at something moved, and neither says so.
            if (!n.touched) if (was) |w| if (now) |p| if (std.mem.eql(u8, w, p)) continue;
            if (was) |w| {
                const e = try entryOf(arena, &out, w);
                e.was = true;
                if (n.was_size) |s| e.was_size = s;
            }
            if (now) |p| {
                const e = try entryOf(arena, &out, p);
                e.is = true;
                e.size = n.size;
            }
        }
        return out;
    }

    /// Every path that differs, or may, between the ends of two branches that left one tree: what it is at
    /// the end of `from`, then of `to`.
    pub fn across(arena: std.mem.Allocator, from: *Tree, to: *Tree) Error!Changes {
        try from.settle();
        try to.settle();
        // A file one branch found, which no line named before, was there for the other too: it may have
        // moved it with its folder.
        try from.share(arena, to);
        try to.share(arena, from);
        const a = try from.changes(arena);
        const b = try to.changes(arena);
        var out: Changes = .empty;
        for ([_]*const Changes{ &a, &b }) |side| for (side.keys()) |path| {
            if (out.contains(path)) continue;
            // A branch that says nothing of a path has it as it was where they parted.
            const x = a.get(path);
            const y = b.get(path);
            const was = if (x orelse y) |e| e.was else false;
            const size = if (x orelse y) |e| e.was_size else null;
            const p: Ends = x orelse .{ .is = was, .size = size };
            const q: Ends = y orelse .{ .is = was, .size = size };
            if (p.is or q.is) try out.put(arena, path, .{ .was = p.is, .is = q.is, .was_size = p.size, .size = q.size });
        };
        return out;
    }

    /// Notes each file that `other`, a branch that left the same tree, found there at the start.
    fn share(t: *Tree, arena: std.mem.Allocator, other: *const Tree) Error!void {
        var starts: std.HashMapUnmanaged(u32, void, StartContext, std.hash_map.default_max_load_percentage) = .empty;
        for (t.nodes.items, 0..) |*n, i| {
            if (i != root and n.was != null) try starts.putContext(arena, @intCast(i), {}, .{ .nodes = t.nodes.items });
        }
        // For each node of `other` asked for, the one here that was at the same place.
        const Here = union(enum) { unasked, lost, node: u32 };
        const here = try arena.alloc(Here, other.nodes.items.len);
        @memset(here, .unasked);
        if (here.len > 0) here[root] = .{ .node = root };
        var way: std.ArrayList(u32) = .empty;
        for (other.nodes.items, 0..) |*o, i| {
            if (i == root or !o.touched or !o.was_known) continue;
            var up: u32 = @intCast(i);
            while (true) switch (here[up]) {
                .unasked => {
                    try way.append(arena, up);
                    up = (other.nodes.items[up].was orelse unreachable).parent; // a node that was there has a folder that was
                },
                .lost, .node => break,
            };
            while (way.pop()) |k| {
                const was = other.nodes.items[k].was orelse unreachable; // as above
                here[k] = switch (here[was.parent]) {
                    .unasked => unreachable, // each folder is answered before what lies in it
                    .lost => .lost,
                    .node => |folder| blk: {
                        const place: Place = .{ .parent = folder, .name = was.name };
                        if (starts.getKeyAdapted(place, StartPlaceContext{ .nodes = t.nodes.items })) |at| break :blk .{ .node = at };
                        // Another file has its place since: this branch lost it.
                        if (t.child(folder, was.name) != null) break :blk .lost;
                        const node = try t.newNode();
                        try t.put(node, folder, was.name);
                        const n = &t.nodes.items[node];
                        n.was = .{ .parent = folder, .name = n.name };
                        try starts.putContext(arena, node, {}, .{ .nodes = t.nodes.items });
                        break :blk .{ .node = node };
                    },
                };
            }
            switch (here[i]) {
                .unasked => unreachable, // answered above
                .lost => {},
                .node => |at| {
                    const n = &t.nodes.items[at];
                    n.known = true;
                    n.was_known = true;
                    // Both start a path too long at the same folder.
                    if (n.id == null) n.id = o.id;
                },
            }
        }
    }

    /// Nodes by where they were at the start.
    const StartContext = struct {
        nodes: []const Node,

        pub fn hash(c: StartContext, i: u32) u64 {
            const w = c.nodes[i].was orelse return 0;
            return hashOf(w.parent, w.name);
        }

        pub fn eql(_: StartContext, a: u32, b: u32) bool {
            return a == b;
        }
    };

    const StartPlaceContext = struct {
        nodes: []const Node,

        pub fn hash(_: StartPlaceContext, p: Place) u64 {
            return hashOf(p.parent, p.name);
        }

        pub fn eql(c: StartPlaceContext, p: Place, i: u32) bool {
            const w = c.nodes[i].was orelse return false;
            return w.parent == p.parent and std.mem.eql(u8, w.name, p.name);
        }
    };

    fn entryOf(arena: std.mem.Allocator, out: *Changes, path: []const u8) Error!*Ends {
        const g = try out.getOrPut(arena, path);
        if (!g.found_existing) {
            g.key_ptr.* = try arena.dupe(u8, path);
            g.value_ptr.* = .{};
        }
        return g.value_ptr;
    }

    /// Whether a node is where it was at the start, by its path.
    const Moved = enum {
        unasked,
        no,
        yes,
        gone,

        fn isAsked(m: Moved) bool {
            return switch (m) {
                .unasked => false,
                .no, .yes, .gone => true,
            };
        }
    };

    fn movedOf(t: *const Tree, arena: std.mem.Allocator, way: *std.ArrayList(u32), moved: []Moved, node: u32) Error!Moved {
        way.clearRetainingCapacity();
        var at = node;
        while (!moved[at].isAsked()) {
            try way.append(arena, at);
            const up = t.nodes.items[at].parent;
            if (up == none) {
                moved[at] = .gone;
                break;
            }
            at = up;
        }
        while (way.pop()) |i| {
            const n = &t.nodes.items[i];
            if (moved[i].isAsked()) continue;
            moved[i] = switch (moved[n.parent]) {
                .gone => .gone,
                .yes => .yes,
                .no => if (n.was) |w| (if (w.parent == n.parent and std.mem.eql(u8, w.name, n.name)) .no else .yes) else .yes,
                .unasked => unreachable, // each folder is answered before what lies in it
            };
        }
        return moved[node];
    }

    /// The path of a node, now or at the start of the span, in `text`. One longer than any a line gives, as
    /// of folders moved one into another, starts at a folder on its way, as `<deep INO>/rest`, which is how
    /// the disk source says one that is too long (`Observer.path`). A line that moved one of its folders gave
    /// the inode of that.
    fn pathOf(t: *const Tree, arena: std.mem.Allocator, text: *std.ArrayList(u8), node: u32, when: enum { was, now }) Error![]const u8 {
        text.clearRetainingCapacity();
        // The folder highest on the way whose inode is known, and how much of the text lies in it.
        var start: ?struct { ino: u64, len: usize } = null;
        var at = node;
        while (at != root) {
            const n = &t.nodes.items[at];
            const p: Place = switch (when) {
                .now => .{ .parent = n.parent, .name = n.name },
                .was => n.was orelse unreachable, // a node that was there has a folder that was
            };
            if (at != node) {
                try text.append(arena, '/');
                if (n.id) |id| start = .{ .ino = id.ino, .len = text.items.len };
            }
            if (text.items.len + p.name.len > path_max) if (start) |s| {
                text.shrinkRetainingCapacity(s.len);
                try text.print(arena, "<deep {d}>", .{s.ino});
                std.mem.reverse(u8, text.items[s.len..]);
                break;
            };
            const from = text.items.len;
            try text.appendSlice(arena, p.name);
            std.mem.reverse(u8, text.items[from..]);
            at = p.parent;
        }
        std.mem.reverse(u8, text.items);
        return text.items;
    }
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// Files made, written, moved, linked and removed at random, and what the disk source says of each commit:
/// its lines in the order the observer gives them, and by the names it goes by (`Observer.tell`).
const Guest = struct {
    const inos = 24;
    const top = 0;
    const File = struct { kind: enum { free, file, dir } = .free, gen: u32 = 0, size: u64 = 0 };
    const Entry = struct { dir: u8, name: u8, ino: u8 };
    /// The files of the disk and their names at one moment.
    const Disk = struct {
        files: [inos]File = @splat(.{}),
        entries: [64]Entry = undefined,
        len: usize = 0,

        fn all(d: *const Disk) []const Entry {
            return d.entries[0..d.len];
        }

        fn idOf(d: *const Disk, ino: u8) Id {
            return .{ .ino = @as(u64, ino) + 11, .gen = d.files[ino].gen };
        }

        fn at(d: *const Disk, dir: u8, name: u8) ?usize {
            for (d.all(), 0..) |e, i| if (e.dir == dir and e.name == name) return i;
            return null;
        }

        fn names(d: *const Disk, ino: u8) usize {
            var n: usize = 0;
            for (d.all()) |e| n += @intFromBool(e.ino == ino);
            return n;
        }

        fn has(d: *const Disk, x: Entry, gen: u32) bool {
            const i = d.at(x.dir, x.name) orelse return false;
            return d.entries[i].ino == x.ino and d.files[x.ino].gen == gen;
        }

        fn isDir(d: *const Disk, ino: u8) bool {
            return switch (d.files[ino].kind) {
                .dir => true,
                .free, .file => false,
            };
        }

        fn isFree(d: *const Disk, ino: u8) bool {
            return switch (d.files[ino].kind) {
                .free => true,
                .dir, .file => false,
            };
        }

        /// Whether directory `dir` is `ino` or lies in it.
        fn under(d: *const Disk, ino: u8, dir: u8) bool {
            var cur = dir;
            while (cur != top) {
                if (cur == ino) return true;
                cur = for (d.all()) |e| {
                    if (e.ino == cur) break e.dir;
                } else return false;
            }
            return ino == top;
        }

        fn folder(d: *const Disk, arena: std.mem.Allocator, dir: u8) ![]const u8 {
            if (dir == top) return "";
            for (d.all()) |e| if (e.ino == dir) return d.pathOf(arena, e);
            return std.fmt.allocPrint(arena, "<orphan {d}>", .{dir});
        }

        fn pathOf(d: *const Disk, arena: std.mem.Allocator, e: Entry) std.mem.Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, "{s}/{c}", .{ try d.folder(arena, e.dir), 'a' + e.name });
        }
    };

    rand: std.Random,
    arena: std.mem.Allocator,
    now: Disk = .{},
    /// As the last commit left it.
    done: Disk = .{},
    touched: [inos]bool = @splat(false),
    gen: u32 = 1,
    tid: u64 = 100,
    /// Says a rename as the helpers did that gave no heed to a name taken again.
    old_order: bool,

    fn touch(g: *Guest, ino: u8) void {
        g.touched[ino] = true;
    }

    fn drop(g: *Guest, i: usize) void {
        const e = g.now.entries[i];
        g.now.len -= 1;
        g.now.entries[i] = g.now.entries[g.now.len];
        g.touch(e.dir);
        g.touch(e.ino);
        if (g.now.names(e.ino) == 0) {
            // A folder is removed with all it holds.
            while (for (g.now.all(), 0..) |x, k| {
                if (x.dir == e.ino) break k;
            } else null) |k| g.drop(k);
            g.now.files[e.ino].kind = .free;
        }
    }

    fn add(g: *Guest, dir: u8, name: u8, ino: u8) void {
        g.now.entries[g.now.len] = .{ .dir = dir, .name = name, .ino = ino };
        g.now.len += 1;
        g.touch(dir);
        g.touch(ino);
    }

    fn aDir(g: *Guest) u8 {
        const from = g.rand.uintLessThan(u8, inos);
        if (g.rand.uintLessThan(u8, 3) > 0) for (0..inos) |k| {
            const i: u8 = @intCast((from + k) % inos);
            if (g.now.isDir(i)) return i;
        };
        return top;
    }

    fn change(g: *Guest) void {
        const rand = g.rand;
        const dir = g.aDir();
        const name = rand.uintLessThan(u8, 6);
        const i = if (g.now.len > 0) rand.uintLessThan(usize, g.now.len) else 0;
        switch (rand.uintLessThan(u8, 16)) {
            0...4 => {
                if (g.now.len >= 40 or g.now.at(dir, name) != null) return;
                const ino: u8 = for (1..inos) |k| {
                    if (g.now.isFree(@intCast(k))) break @intCast(k);
                } else return;
                g.gen += 1;
                g.now.files[ino] = .{ .kind = if (rand.uintLessThan(u8, 3) == 0) .dir else .file, .gen = g.gen, .size = rand.uintLessThan(u64, 90) };
                g.add(dir, name, ino);
            },
            5, 6 => if (g.now.len > 0) {
                const ino = g.now.entries[i].ino;
                g.now.files[ino].size = rand.uintLessThan(u64, 90);
                g.touch(ino);
            },
            7 => if (g.now.len > 0 and g.now.len < 40) {
                const ino = g.now.entries[i].ino;
                if (!g.now.isDir(ino) and g.now.at(dir, name) == null) g.add(dir, name, ino);
            },
            8...13 => if (g.now.len > 0) {
                const e = g.now.entries[i];
                if (g.now.isDir(e.ino) and g.now.under(e.ino, dir)) return;
                if (g.now.at(dir, name)) |onto| {
                    const was = g.now.entries[onto].ino;
                    if (was == e.ino or g.now.isDir(was) or g.now.isDir(e.ino)) return;
                    g.drop(onto);
                }
                g.add(dir, name, e.ino);
                g.drop(g.now.at(e.dir, e.name).?);
            },
            else => if (g.now.len > 0) g.drop(i),
        }
    }

    /// The lines of a commit of what changed since the last, each path in memory of `arena`.
    fn commit(g: *Guest) ![]const Line {
        const arena = g.arena;
        const was = &g.done;
        const is = &g.now;
        var out: std.ArrayList(Line) = .empty;
        g.tid += 1;
        const at: Commit = .{ .count = 1, .tid = g.tid };
        const gone = struct {
            fn of(w: *const Disk, n: *const Disk, ino: u8) bool {
                return n.isFree(ino) or n.files[ino].gen != w.files[ino].gen;
            }
        }.of;
        for (1..inos) |k| {
            const ino: u8 = @intCast(k);
            if (was.isFree(ino) or !is.isFree(ino)) continue;
            for (was.all()) |e| if (e.ino == ino) {
                try out.append(arena, .{ .op = .change, .path = try was.pathOf(arena, e), .size = 0, .id = was.idOf(ino), .commit = at });
                break;
            };
        }
        for (was.all()) |e| if (e.dir != top and gone(was, is, e.dir)) {
            try out.append(arena, .{ .op = .unlink, .path = try was.pathOf(arena, e), .size = 0, .id = was.idOf(e.ino), .commit = at });
        };
        for (0..inos) |k| {
            const ino: u8 = @intCast(k);
            if (!g.touched[ino] or is.isFree(ino) or was.isFree(ino) or gone(was, is, ino)) continue;
            const from = g.rand.uintLessThan(usize, @max(is.len, 1));
            const path = if (ino == top) "/" else for (0..is.len) |x| {
                const e = is.entries[(from + x) % is.len];
                if (e.ino == ino) break try is.pathOf(arena, e);
            } else continue;
            try out.append(arena, .{ .op = .change, .path = path, .size = is.files[ino].size, .id = is.idOf(ino), .commit = at });
        }
        var named: [inos]bool = @splat(false);
        const turn = g.rand.uintLessThan(usize, inos);
        for ([_]bool{ true, false }) |goes| for (0..inos) |k| {
            const dir: u8 = @intCast((turn + k) % inos);
            if (!is.isDir(dir)) continue;
            const kept = !was.isFree(dir) and !gone(was, is, dir);
            if (goes) {
                if (!kept) continue;
                for (was.all()) |e| {
                    if (e.dir != dir or is.has(e, was.files[e.ino].gen) or g.renamed(e, true) != null) continue;
                    try out.append(arena, .{ .op = .unlink, .path = try is.pathOf(arena, e), .size = 0, .id = was.idOf(e.ino), .commit = at });
                }
            } else for (is.all()) |e| {
                if (e.dir != dir or (kept and was.has(e, is.files[e.ino].gen))) continue;
                const made = was.isFree(e.ino) or gone(was, is, e.ino);
                const old = if (kept) g.renamed(e, false) else null;
                try out.append(arena, .{
                    .op = if (made and !named[e.ino]) .create else if (old != null) .rename else .link,
                    .path = try is.pathOf(arena, e),
                    .old = if (old) |o| try is.pathOf(arena, o) else null,
                    .size = is.files[e.ino].size,
                    .id = is.idOf(e.ino),
                    .commit = at,
                });
                named[e.ino] = true;
            }
        };
        g.done = g.now;
        g.touched = @splat(false);
        return out.items;
    }

    /// The other half of a rename within one folder that entry `e` went by, or came by.
    fn renamed(g: *const Guest, e: Entry, went: bool) ?Entry {
        const mine = if (went) &g.done else &g.now;
        const other = if (went) &g.now else &g.done;
        if (other.isFree(e.ino) or other.files[e.ino].gen != mine.files[e.ino].gen) return null;
        var n: usize = 0;
        for (mine.all()) |x| {
            if (x.ino != e.ino or x.dir != e.dir or other.has(x, mine.files[x.ino].gen)) continue;
            if (x.name == e.name) break;
            n += 1;
        }
        for (other.all()) |x| {
            if (x.ino != e.ino or x.dir != e.dir or mine.has(x, mine.files[x.ino].gen)) continue;
            if (n > 0) {
                n -= 1;
                continue;
            }
            const old = if (went) e else x;
            if (!g.old_order and g.now.at(old.dir, old.name) != null) return null;
            return x;
        }
        return null;
    }
};

/// What is at each path of a disk.
const Truth = std.StringArrayHashMapUnmanaged(struct { id: Id, size: u64 });
/// The files some line named, and whether each ever had several names: a line gives one of them, and no more
/// is known of the others.
const Named = std.AutoHashMapUnmanaged(Id, bool);

fn truthOf(arena: std.mem.Allocator, d: *const Guest.Disk) !Truth {
    var out: Truth = .empty;
    for (d.all()) |e| try out.put(arena, try d.pathOf(arena, e), .{ .id = d.idOf(e.ino), .size = d.files[e.ino].size });
    return out;
}

/// Holds what is said of each path to the disk at both ends, and each file a line named to be said when
/// its path has another file, or another size, at one end than at the other.
fn holdTo(said: *const Changes, was: *const Truth, is: *const Truth, named: *const Named) !void {
    for (said.keys(), said.values()) |path, e| {
        if (std.mem.eql(u8, path, "/")) continue;
        errdefer std.debug.print("{s}: {}\n", .{ path, e });
        const a = was.get(path);
        const b = is.get(path);
        // Nothing can be said of a file no line named.
        if (e.was or (if (a) |x| named.contains(x.id) else false)) try testing.expect(a != null and e.was);
        if (e.is or (if (b) |x| named.contains(x.id) else false)) try testing.expect(b != null and e.is);
        if (a) |x| if (e.was_size) |s| if (named.get(x.id) == false) try testing.expectEqual(x.size, s);
        if (b) |x| if (e.size) |s| if (named.get(x.id) == false) try testing.expectEqual(x.size, s);
    }
    for ([_]*const Truth{ was, is }) |side| for (side.keys(), side.values()) |path, x| {
        if (named.get(x.id) orelse true) continue;
        if (was.get(path)) |y| if (is.get(path)) |z| if (std.meta.eql(y, z)) continue;
        errdefer std.debug.print("{s} is not said\n", .{path});
        try testing.expect(said.contains(path));
    };
}

/// Some commits of `g`, read by `t`.
fn goOn(g: *Guest, t: *Tree, named: *Named, commits: usize) !void {
    for (0..commits) |_| {
        for (0..1 + g.rand.uintLessThan(usize, 6)) |_| g.change();
        const lines = try g.commit();
        for (lines) |l| {
            try t.take(l);
            const n = try named.getOrPut(g.arena, l.id.?);
            if (!n.found_existing) n.value_ptr.* = false;
        }
        for (1..Guest.inos) |i| if (g.done.names(@intCast(i)) > 1) try named.put(g.arena, g.done.idOf(@intCast(i)), true);
    }
}

fn play(seed: u64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();
    var g: Guest = .{ .rand = rand, .arena = arena, .old_order = rand.boolean() };
    g.now.files[Guest.top] = .{ .kind = .dir, .gen = 1, .size = 4096 };
    // The image's own files, which no line names.
    for (0..rand.uintLessThan(usize, 40)) |_| g.change();
    g.done = g.now;
    g.touched = @splat(false);
    var t: Tree = .init(testing.allocator);
    defer t.deinit();
    var named: Named = .empty;
    for (1..Guest.inos) |i| if (g.done.names(@intCast(i)) > 1) try named.put(arena, g.done.idOf(@intCast(i)), true);
    try goOn(&g, &t, &named, rand.uintLessThan(usize, 12));
    const start = g;
    var other = try t.branch(testing.allocator);
    defer other.deinit();
    try t.begin();
    try goOn(&g, &t, &named, rand.uintAtMost(usize, 12));
    if (seed % 2 == 0) {
        const said = try t.changes(arena);
        return holdTo(&said, &try truthOf(arena, &start.done), &try truthOf(arena, &g.done), &named);
    }
    // Another branch goes on from the same place.
    var h = start;
    h.gen += 1000;
    try other.begin();
    try goOn(&h, &other, &named, rand.uintAtMost(usize, 12));
    const said = try Tree.across(arena, &t, &other);
    try holdTo(&said, &try truthOf(arena, &g.done), &try truthOf(arena, &h.done), &named);
}

test "the size of a file replaced at one path belongs to the old file only" {
    var t: Tree = .init(testing.allocator);
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    try t.take(.{ .op = .create, .path = "/file", .size = 42 });
    try t.begin();
    try t.take(.{ .op = .unlink, .path = "/file" });
    try t.take(.{ .op = .create, .path = "/file" });

    const rows = try t.changes(arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), rows.count());
    try testing.expectEqual(Ends{ .was = true, .is = true, .was_size = 42 }, rows.get("/file").?);
}

/// The longest `<deep INO>`, which a path starts with when all of it is longer than `path_max`.
const deep_max = "<deep >".len + 20;

/// Makes folders `from..to`, a file in each, and moves each folder into the next: the names of the first one
/// lie as deep as there are folders, though no line gives a long path.
fn nest(t: *Tree, from: u32, to: u32) !void {
    var buf: [3][64]u8 = undefined;
    for (from..to) |i| {
        const commit: Commit = .{ .count = 1, .tid = i };
        try t.take(.{ .op = .create, .path = try std.fmt.bufPrint(&buf[0], "/d{d}", .{i}), .id = .{ .ino = 100 + i, .gen = 0 }, .commit = commit });
        try t.take(.{ .op = .create, .path = try std.fmt.bufPrint(&buf[1], "/d{d}/f", .{i}), .size = i, .id = .{ .ino = 100_000 + i, .gen = 0 }, .commit = commit });
        if (i > 0) try t.take(.{
            .op = .rename,
            .old = try std.fmt.bufPrint(&buf[2], "/d{d}", .{i - 1}),
            .path = try std.fmt.bufPrint(&buf[1], "/d{d}/inside", .{i}),
            .id = .{ .ino = 100 + i - 1, .gen = 0 },
            .commit = .{ .count = 1, .tid = 100_000 + i },
        });
    }
}

test "folders moved one into another give no path longer than a line can, and each file in them a row of its own" {
    const n = 3000;
    var t: Tree = .init(testing.allocator);
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try t.begin();
    try nest(&t, 0, n);
    const rows = try t.changes(arena_state.allocator());
    var longest: usize = 0;
    var sizes: usize = 0;
    for (rows.keys(), rows.values()) |path, e| {
        longest = @max(longest, path.len);
        try testing.expect(e.is and !e.was);
        if (e.size) |s| sizes += s;
    }
    try testing.expect(longest <= path_max + deep_max);
    try testing.expectEqual(@as(usize, 2 * n), rows.count());
    try testing.expectEqual(@as(usize, n * (n - 1) / 2), sizes);
}

test "a file too deep for its whole path is told by the folder its path starts at, and only when it changed" {
    const n = 3000;
    var base: Tree = .init(testing.allocator);
    defer base.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try nest(&base, 0, n);
    var other = try base.branch(testing.allocator);
    defer other.deinit();
    try base.begin();
    try other.begin();
    var buf: [2][32]u8 = undefined;
    const top = try std.fmt.bufPrint(&buf[0], "/d{d}", .{n - 1});
    try base.take(.{ .op = .rename, .old = top, .path = "/top", .id = .{ .ino = 100 + n - 1, .gen = 0 }, .commit = .{ .count = 1, .tid = 900_000 } });

    // What lies near the top is gone from there and is under the new name. Of the rest, no path says that
    // anything above it moved.
    const rows = try base.changes(arena);
    try testing.expectEqual(Ends{ .was = true, .was_size = n - 2 }, rows.get(try std.fmt.bufPrint(&buf[1], "/d{d}/inside/f", .{n - 1})).?);
    try testing.expectEqual(Ends{ .is = true, .size = n - 2 }, rows.get("/top/inside/f").?);
    for (rows.keys(), rows.values()) |path, e| {
        try testing.expect(path.len <= path_max + deep_max);
        try testing.expect(e.was != e.is);
    }
    // Two branches say the same of it.
    const across = try Tree.across(arena, &other, &base);
    try testing.expectEqual(rows.count(), across.count());
    for (across.keys(), across.values()) |path, e| try testing.expectEqual(rows.get(path).?, e);
}

test "what is said of each path is what the disk has at both ends, whatever was made, moved, linked and removed between" {
    for (0..2000) |seed| play(seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}
