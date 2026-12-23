//! A claim and the setup that takes it (`claim.zig`), on the machine's own disk, where two
//! descriptors of one file hold its lock apart as two processes do: the stamp a setup of the
//! claimed name is given, what a setup of another name or of a maker that is gone is given,
//! makers of one name taking turns, and a setup stopped at each step of taking a stamp.

const std = @import("std");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const claim = @import("claim.zig");
const builder = @import("builder.zig");
const store = @import("store.zig");
const machine = @import("machine.zig");
const nix = @import("nix.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const Claim = claim.Claim;

const kept_disk = "a recipe's kept disk";
const base_id = "the base";
const asked: builder.Asked = .{ .disk_mib = 1, .machine = .{ .cpus = 6, .memory_mib = 10 * 1024 } };

/// A data directory that holds one kept disk, and the folders of the computers of a test.
const Data = struct {
    tmp: fixtures.TmpDir,
    key: store.CacheKey = .{ .arch = .native, .content_hash = fixtures.sha_a.* },

    fn init() !Data {
        var d: Data = .{ .tmp = try fixtures.TmpDir.init() };
        errdefer d.tmp.deinit();
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try d.sub(&buf, "recipes", .{}));
        try sys.mkdirPrivate(try d.sub(&buf, "recipes/cache", .{}));
        const entry = try store.cachePath(&buf, d.path(), &d.key, "");
        try sys.mkdirPrivate(entry);
        try sys.writeFileAtomic(entry, store.disk_file, kept_disk);
        const meta = try store.Meta.init(d.key, nix.Pin.pinned, base_id, kept_disk.len);
        try store.writeMeta(&sys.real, entry, &meta);
        try sys.mkdirPrivate(try d.sub(&buf, "computers", .{}));
        return d;
    }

    fn deinit(d: *Data) void {
        d.tmp.deinit();
    }

    fn path(d: *const Data) [:0]const u8 {
        return d.tmp.path();
    }

    fn sub(d: *const Data, buf: *sys.PathBuf, comptime fmt: []const u8, args: anytype) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/" ++ fmt, .{d.path()} ++ args);
    }

    fn cfg(d: *const Data) builder.Config {
        return .{
            .data_dir = d.path(),
            .base_disk_path = "",
            .base_id = base_id,
            .runner = .{ .ctx = @constCast(d), .spawn_fn = refuse },
        };
    }

    fn refuse(_: *anyopaque, _: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
        return error.RunnerFailed;
    }

    fn make(d: *const Data, name: []const u8) builder.Error!Claim {
        const c = d.cfg();
        return Claim.make(gpa, &c, &d.key, name, asked, 0);
    }

    /// The folder of computer `id`, made as the driver's setup makes it.
    fn computer(d: *const Data, buf: *sys.PathBuf, id: u64) ![:0]const u8 {
        var name: [18]u8 = undefined;
        const dir = try d.sub(buf, "computers/{s}", .{helper_daemon.lease.folderName(&name, id)});
        try sys.mkdirPrivate(dir);
        return dir;
    }

    fn take(d: *const Data, name: []const u8, id: u64, dir: [:0]const u8) !claim.Found {
        return claim.take(&sys.real, gpa, d.path(), name, id, dir);
    }

    fn has(d: *const Data, comptime fmt: []const u8, args: anytype) !bool {
        var buf: sys.PathBuf = undefined;
        return fixtures.exists(try d.sub(&buf, fmt, args));
    }

    /// The names in the claims' folder, sorted, joined by one space.
    fn claims(d: *const Data, out: []u8) ![]const u8 {
        var buf: sys.PathBuf = undefined;
        const names = sys.listDir(gpa, try d.sub(&buf, claim.claims_dir, .{})) catch |err| switch (err) {
            error.NotFound => return out[0..0],
            else => return err,
        };
        defer sys.freeNames(gpa, names);
        std.mem.sort([]u8, names, {}, struct {
            fn before(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.before);
        var w: std.Io.Writer = .fixed(out);
        for (names, 0..) |name, i| {
            if (i != 0) try w.writeByte(' ');
            try w.writeAll(name);
        }
        return w.buffered();
    }
};

/// Ends a claim as its maker's end does: its locks are let go, and what it laid stays.
fn die(c: *Claim) void {
    c.s.close(c.held);
    c.turn.release();
    c.* = undefined;
}

fn expectStamped(dir: [:0]const u8, token: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const disk = try fixtures.readFile(try sys.pathZ(&buf, "{s}/{s}", .{ dir, store.disk_file }));
    defer gpa.free(disk);
    try testing.expectEqual(@as(usize, 1024 * 1024), disk.len);
    try testing.expectEqualStrings(kept_disk, disk[0..kept_disk.len]);
    const held = try fixtures.readFile(try sys.pathZ(&buf, "{s}/{s}", .{ dir, builder.fork_token_file }));
    defer gpa.free(held);
    try testing.expectEqualStrings(token, held);
    try testing.expectEqual(@as(?machine.Machine, asked.machine), try machine.read(&sys.real, dir));
}

fn expectNoDisk(dir: [:0]const u8) !void {
    var buf: sys.PathBuf = undefined;
    try testing.expect(!fixtures.exists(try sys.pathZ(&buf, "{s}/{s}", .{ dir, store.disk_file })));
    try testing.expect(!fixtures.exists(try sys.pathZ(&buf, "{s}/{s}", .{ dir, builder.fork_token_file })));
}

test "the setup of a claimed name is given the claim's stamp, with its token, and a setup of any other name is given none" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    var c = try data.make("web");
    defer c.release(gpa);
    try testing.expectEqualStrings("web web.lock", try data.claims(&names_buf));
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ claim.held_file, .{}));

    // A computer of another name is set up from the base system, and takes nothing.
    var other_buf: sys.PathBuf = undefined;
    const other = try data.computer(&other_buf, 3);
    try testing.expectEqual(claim.Found.none, try data.take("api", 3, other));
    try expectNoDisk(other);
    try testing.expect(!c.placedIn(other));
    try testing.expectEqualStrings("web web.lock", try data.claims(&names_buf));

    // The computer of the name has the stamp: the token this claim made, and the disk.
    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);
    try testing.expectEqual(claim.Found.placed, try data.take("web", 7, dir));
    try expectStamped(dir, &c.stamped.token);
    try testing.expect(c.placedIn(dir));
    try testing.expectEqual(@as(u64, 1024 * 1024), c.stamped.disk_bytes);
    // Nothing of it is left where claims are kept but the name's turn.
    try testing.expectEqualStrings("web.lock", try data.claims(&names_buf));

    // The stamp is one computer's: a second of the name, were there one, finds none.
    var again_buf: sys.PathBuf = undefined;
    const again = try data.computer(&again_buf, 8);
    try testing.expectEqual(claim.Found.none, try data.take("web", 8, again));
    try expectNoDisk(again);
    try testing.expect(!c.placedIn(again));
}

test "a stamp whose maker is gone is never given to a computer, and the next maker of any name removes it" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    var dead = try data.make("web");
    const dead_token = dead.stamped.token;
    die(&dead);
    // What it laid is whole, and nobody holds it.
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ store.disk_file, .{}));
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ claim.held_file, .{}));

    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);
    try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
    try expectNoDisk(dir);
    // Asked twice, it says the same: finding the lock free leaves it free.
    try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ store.disk_file, .{}));

    // A maker of another name removes it.
    var api = try data.make("api");
    try testing.expectEqualStrings("api api.lock web.lock", try data.claims(&names_buf));
    api.release(gpa);
    try testing.expectEqualStrings("api.lock web.lock", try data.claims(&names_buf));

    // A maker of the same name lays its own in the dead one's place, with another token.
    var gone = try data.make("web");
    die(&gone);
    var live = try data.make("web");
    defer live.release(gpa);
    try testing.expect(!std.mem.eql(u8, &dead_token, &live.stamped.token));
    try testing.expectEqual(claim.Found.placed, try data.take("web", 7, dir));
    try expectStamped(dir, &live.stamped.token);
}

test "makers of one name take turns, a maker of another name does not wait, and a claim let go leaves the name free" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    var first = try data.make("web");
    try testing.expectError(error.Busy, data.make("web"));
    // The maker that was refused took nothing from the one at work.
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ store.disk_file, .{}));
    var other = try data.make("api");
    // Neither removed the other's stamp as one whose maker is gone.
    try testing.expectEqualStrings("api api.lock web web.lock", try data.claims(&names_buf));
    other.release(gpa);

    first.release(gpa);
    try testing.expectEqualStrings("api.lock web.lock", try data.claims(&names_buf));
    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);
    // Let go, the claim is given to no computer.
    try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
    var second = try data.make("web");
    second.release(gpa);
}

test "a name nobody claimed, and a name no computer has, leave nothing behind" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);
    try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
    try testing.expectEqualStrings("", try data.claims(&names_buf));
    try testing.expect(!try data.has("recipes/claims", .{}));
    // A name that is no folder's name is no computer's, and reaches no file.
    for ([_][]const u8{ "", "../cache", "a/b", ".taken-0000000000000007", "Web" }) |name| {
        try testing.expectEqual(claim.Found.none, try data.take(name, 7, dir));
        try testing.expectError(error.IoFailed, data.make(name));
    }
    try expectNoDisk(dir);
    claim.settle(&sys.real, gpa, data.path(), 7);
    try testing.expect(!try data.has("recipes/claims", .{}));
}

test "a setup stopped after it took a claim finishes when it is run again, whether or not the maker still waits" {
    const taken = claim.claims_dir ++ "/.taken-0000000000000007";
    // Stopped once the stamp's folder had the computer's number, at each step after.
    inline for (.{ "renamed", "machine-moved", "token-moved", "disk-moved" }) |stopped_at| {
        for ([_]bool{ true, false }) |maker_waits| {
            var data = try Data.init();
            defer data.deinit();
            var c = try data.make("web");
            const token = c.stamped.token;
            var dir_buf: sys.PathBuf = undefined;
            const dir = try data.computer(&dir_buf, 7);
            var from_buf: sys.PathBuf = undefined;
            var to_buf: sys.PathBuf = undefined;
            try sys.rename(try data.sub(&from_buf, claim.claims_dir ++ "/web", .{}), try data.sub(&to_buf, taken, .{}));
            if (comptime !std.mem.eql(u8, stopped_at, "renamed")) {
                try sys.rename(try data.sub(&from_buf, taken ++ "/" ++ machine.file_name, .{}), try sys.pathZ(&to_buf, "{s}/{s}", .{ dir, machine.file_name }));
            }
            if (comptime std.mem.eql(u8, stopped_at, "token-moved") or std.mem.eql(u8, stopped_at, "disk-moved")) {
                try sys.rename(try data.sub(&from_buf, taken ++ "/" ++ builder.fork_token_file, .{}), try sys.pathZ(&to_buf, "{s}/{s}", .{ dir, builder.fork_token_file }));
            }
            if (comptime std.mem.eql(u8, stopped_at, "disk-moved")) {
                try sys.rename(try data.sub(&from_buf, taken ++ "/" ++ store.disk_file, .{}), try sys.pathZ(&to_buf, "{s}/{s}", .{ dir, store.disk_file }));
            }
            if (maker_waits) {
                // The maker's own letting go finds nothing of its claim to remove.
                c.release(gpa);
            } else die(&c);

            if (comptime std.mem.eql(u8, stopped_at, "disk-moved")) {
                // The driver's setup finds the disk in place, and only clears what is left.
                claim.settle(&sys.real, gpa, data.path(), 7);
            } else {
                try testing.expectEqual(claim.Found.placed, try data.take("web", 7, dir));
            }
            try expectStamped(dir, &token);
            try testing.expect(!try data.has(taken, .{}));
        }
    }
}

test "what is under a computer's number and is no whole stamp is removed, and the computer is given none of it" {
    const taken = claim.claims_dir ++ "/.taken-0000000000000007";
    var data = try Data.init();
    defer data.deinit();
    var buf: sys.PathBuf = undefined;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);

    // A maker let go as its folder was taken: the token is there, the disk is not.
    {
        var c = try data.make("web");
        var from_buf: sys.PathBuf = undefined;
        try sys.rename(try data.sub(&from_buf, claim.claims_dir ++ "/web", .{}), try data.sub(&buf, taken, .{}));
        try sys.unlink(try data.sub(&buf, taken ++ "/" ++ store.disk_file, .{}));
        die(&c);
        try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
        try expectNoDisk(dir);
        try testing.expect(!try data.has(taken, .{}));
    }
    // A disk with no token anywhere would make a computer with another's identity.
    {
        var c = try data.make("web");
        var from_buf: sys.PathBuf = undefined;
        try sys.rename(try data.sub(&from_buf, claim.claims_dir ++ "/web", .{}), try data.sub(&buf, taken, .{}));
        try sys.unlink(try data.sub(&buf, taken ++ "/" ++ builder.fork_token_file, .{}));
        die(&c);
        try testing.expectEqual(claim.Found.none, try data.take("web", 7, dir));
        try expectNoDisk(dir);
        try testing.expect(!try data.has(taken, .{}));
    }
    // With that gone, a live claim of the name is taken as any.
    var c = try data.make("web");
    defer c.release(gpa);
    try testing.expectEqual(claim.Found.placed, try data.take("web", 7, dir));
    try expectStamped(dir, &c.stamped.token);
}

test "a claim of a recipe that has no kept disk is not laid, and leaves the name free" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    const c = data.cfg();
    const unbuilt: store.CacheKey = .{ .arch = .native, .content_hash = fixtures.sha_b.* };
    try testing.expectError(error.NotBuilt, Claim.make(gpa, &c, &unbuilt, "web", asked, 0));
    try testing.expectEqualStrings("web.lock", try data.claims(&names_buf));
    var made = try data.make("web");
    made.release(gpa);
}

test "a stamp the engine took the setup of is its computer's, whether or not its maker lived to see it placed" {
    var data = try Data.init();
    defer data.deinit();
    var names_buf: [256]u8 = undefined;
    var c = try data.make("web");
    const token = c.stamped.token;
    // The engine took the setup as computer 7, and the maker went without seeing its end.
    try c.asked(7);
    c.leave();
    try testing.expectEqualStrings("web web.lock", try data.claims(&names_buf));

    // A maker of another name leaves it: only its own name's maker knows no setup waits for it.
    var api = try data.make("api");
    api.release(gpa);
    try testing.expect(try data.has(claim.claims_dir ++ "/web/" ++ store.disk_file, .{}));

    // A computer of the name with another number is not the one it was asked for.
    var other_buf: sys.PathBuf = undefined;
    const other = try data.computer(&other_buf, 8);
    try testing.expectEqual(claim.Found.none, try data.take("web", 8, other));
    try expectNoDisk(other);

    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 7);
    try testing.expectEqual(claim.Found.placed, try data.take("web", 7, dir));
    try expectStamped(dir, &token);
    try testing.expectEqualStrings("api.lock web.lock", try data.claims(&names_buf));
}

test "a maker of a name clears the stamp left under it, asked for or not, and saying a taken stamp was asked for changes nothing" {
    var data = try Data.init();
    defer data.deinit();
    var left = try data.make("web");
    const old_token = left.stamped.token;
    try left.asked(7);
    left.leave();
    // No computer of the name is being set up: the caller looked before it laid its claim.
    var c = try data.make("web");
    defer c.release(gpa);
    try testing.expect(!std.mem.eql(u8, &old_token, &c.stamped.token));
    try testing.expect(!try data.has(claim.claims_dir ++ "/web/" ++ claim.asked_file, .{}));

    var dir_buf: sys.PathBuf = undefined;
    const dir = try data.computer(&dir_buf, 9);
    try testing.expectEqual(claim.Found.placed, try data.take("web", 9, dir));
    try c.asked(9);
    try testing.expect(!try data.has(claim.claims_dir ++ "/web", .{}));
    try expectStamped(dir, &c.stamped.token);
}
