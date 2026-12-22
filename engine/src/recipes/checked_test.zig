//! Whether a lock's nixpkgs commits are on the branch: what is noted (`checked.zig`), what the
//! resolve computer is asked (`resolve.checkCommits`), and what is made of its answer.

const std = @import("std");
const io = @import("io");
const storage = @import("storage");
const checked = @import("checked.zig");
const resolve = @import("resolve.zig");
const nix = @import("nix.zig");
const builder = @import("builder.zig");
const fixtures = @import("fixtures_test.zig");

const testing = std.testing;
const gpa = testing.allocator;
const sys = io.sys;
const image = storage.image;

const both: nix.Resolved = .{ .nixpkgs = &.{ fixtures.commit_a, fixtures.commit_b } };
const only_a: nix.Resolved = .{ .nixpkgs = &.{fixtures.commit_a} };

test "a commit noted once is known in its own data directory from then on" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    const s = &sys.real;
    try testing.expectEqual(@as(usize, 2), checked.unknown(s, tmp.path(), &both).len);
    try checked.note(s, tmp.path(), &.{fixtures.commit_a});
    try checked.note(s, tmp.path(), &.{fixtures.commit_a});
    try testing.expectEqual(@as(usize, 0), checked.unknown(s, tmp.path(), &only_a).len);
    const left = checked.unknown(s, tmp.path(), &both);
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqualStrings(fixtures.rev_b, &left.slice()[0].rev);
    var other = try fixtures.TmpDir.init();
    defer other.deinit();
    try testing.expectEqual(@as(usize, 1), checked.unknown(s, other.path(), &only_a).len);

    // A resolve vouches for what it found, never for what it kept of the lock before it.
    try testing.expectEqual(@as(usize, 2), checked.found(&both, null).len);
    try testing.expectEqualStrings(fixtures.rev_b, &checked.found(&both, &only_a).slice()[0].rev);
    try testing.expectEqual(@as(usize, 0), checked.found(&only_a, &both).len);

    // Another checksum for the same commit is another question, one that differs by the case of a
    // letter too.
    for ([_][]const u8{ fixtures.nar_b, "sha256-" ++ fixtures.repeat("a", 43) ++ "=" }) |nar| {
        const other_sum: nix.Resolved = .{ .nixpkgs = &.{nix.NixpkgsCommit.init(fixtures.rev_a, nar).?} };
        try testing.expectEqual(@as(usize, 1), checked.unknown(s, tmp.path(), &other_sum).len);
        try testing.expectEqual(@as(usize, 1), checked.found(&other_sum, &only_a).len);
    }
}

/// A resolve computer that writes `says` on its disk, or nothing when it is null.
const Computer = struct {
    says: ?[]const u8,
    hosts_ok: bool = false,
    script_ok: bool = false,

    fn spawn(ctx: *anyopaque, launch: *const builder.BuildLaunch) builder.RunnerError!builder.BuildChild {
        const self: *Computer = @ptrCast(@alignCast(ctx));
        self.hosts_ok = launch.allow_hosts.len == 1 and std.mem.eql(u8, launch.allow_hosts[0], "api.github.com");
        const request = "{\"branch\":\"nixpkgs-unstable\",\"check\":[\"" ++ fixtures.rev_a ++ "\",\"" ++ fixtures.rev_b ++ "\"]}\n";
        self.script_ok = std.mem.indexOf(u8, launch.script, request) != null and std.mem.indexOf(u8, launch.script, "releases.nixos.org") == null;
        if (self.says) |says| {
            const img = fixtures.readFile(launch.disk_path) catch return error.RunnerFailed;
            defer gpa.free(img);
            image.makeFile(img, 15, 29, 28, "resolved.json", says) catch return error.RunnerFailed;
            fixtures.writeFile(launch.disk_path, img) catch return error.RunnerFailed;
        }
        return .{ .ctx = self, .poll_fn = poll, .kill_and_wait_fn = kill };
    }
    fn poll(_: *anyopaque) builder.ChildStatus {
        return .exited_ok;
    }
    fn kill(_: *anyopaque) void {}
};

test "the commits of a lock pass only when the resolve computer says each is on the branch" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    const base_img = try gpa.alloc(u8, 64 * image.block_size);
    defer gpa.free(base_img);
    try image.format(base_img, true);
    try image.makeDir(base_img, 11, 25, image.root_ino, image.root_block, "var");
    try image.makeDir(base_img, 12, 26, 11, 25, "lib");
    try image.makeDir(base_img, 13, 27, 12, 26, "ravine");
    try image.makeDir(base_img, 14, 28, 13, 27, "recipe");
    var base_buf: sys.PathBuf = undefined;
    const base_path = try sys.pathZ(&base_buf, "{s}/base.raw", .{tmp.path()});
    try fixtures.writeFile(base_path, base_img);

    const a_on = "{\"rev\":\"" ++ fixtures.rev_a ++ "\",\"on_branch\":true}";
    const b = "{\"rev\":\"" ++ fixtures.rev_b ++ "\",\"on_branch\":";
    const cases = [_]struct { says: ?[]const u8, want: ?resolve.Error, detail: []const u8 }{
        .{ .says = "{\"checked_commits\":[" ++ a_on ++ "," ++ b ++ "true}]}", .want = null, .detail = "" },
        .{ .says = "{\"checked_commits\":[" ++ a_on ++ "," ++ b ++ "false}]}", .want = error.BranchUnverified, .detail = fixtures.rev_b ++ " is not on branch nixpkgs-unstable" },
        .{ .says = "{\"checked_commits\":[" ++ a_on ++ "," ++ b ++ "false,\"detail\":\"GitHub answered 403\"}]}", .want = error.DownloadFailed, .detail = "could not be checked: GitHub answered 403" },
        // One it says nothing of is not on the branch for that.
        .{ .says = "{\"checked_commits\":[" ++ a_on ++ "]}", .want = error.DownloadFailed, .detail = fixtures.rev_b ++ " was not checked" },
        .{ .says = "{\"checked_commits\":[" ++ b ++ "true}," ++ b ++ "true}]}", .want = error.DownloadFailed, .detail = fixtures.rev_a ++ " was not checked" },
        .{ .says = "{}", .want = error.ResolveFailed, .detail = "malformed JSON" },
        .{ .says = null, .want = error.ResolveFailed, .detail = "no valid resolved.json" },
    };
    for (cases) |case| {
        errdefer std.debug.print("facts: {?s}\n", .{case.says});
        var computer: Computer = .{ .says = case.says };
        const cfg: builder.Config = .{ .data_dir = tmp.path(), .base_disk_path = base_path, .base_id = "base-1", .runner = .{ .ctx = &computer, .spawn_fn = Computer.spawn }, .poll_ms = 1 };
        var report: resolve.Report = .{};
        const got: ?resolve.Error = if (resolve.checkCommits(gpa, &cfg, &.{ fixtures.commit_a, fixtures.commit_b }, &report)) |_| null else |err| err;
        try testing.expectEqual(case.want, got);
        try testing.expect(std.mem.indexOf(u8, report.detail(), case.detail) != null);
        try testing.expect(computer.hosts_ok and computer.script_ok);
    }
}

test "the resolver says a commit is on the branch only when GitHub does, and why when it did not answer" {
    var tmp = try fixtures.TmpDir.init();
    defer tmp.deinit();
    var program_buf: sys.PathBuf = undefined;
    const program = try sys.pathZ(&program_buf, "{s}/resolve.py", .{tmp.path()});
    try fixtures.writeFile(program, @embedFile("resolve.py"));
    var said_buf: sys.PathBuf = undefined;
    const said_path = try sys.pathZ(&said_buf, "{s}/said", .{tmp.path()});
    const in = try sys.open(program, .read);
    defer sys.close(in);
    const out = try sys.open(said_path, .append_create);
    defer sys.close(out);
    const argv = [_:null]?[*:0]const u8{ "python3", "-I", "-c", @embedFile("check_cases.py") };
    const pid = try io.proc.spawn(.{ .path = "/usr/bin/python3", .argv = &argv, .env = &io.proc.clean_env, .stdin = .{ .fd = in }, .stdout = .{ .fd = out }, .stderr = .{ .fd = out } });
    const ended = io.proc.wait(pid);
    const said = try fixtures.readFile(said_path);
    defer gpa.free(said);
    errdefer std.debug.print("detail: {s}\n", .{said});
    switch (ended) {
        .exited => |code| try testing.expectEqual(@as(u8, 0), code),
        .signalled, .gone => return error.TestUnexpectedResult,
    }
    try testing.expect(std.mem.indexOf(u8, said, "only-a-commit-github-says-is-on-the-branch-passes") != null);
}

test "what a copied recipes folder says of its commits is not believed" {
    const s = &sys.real;
    var from = try fixtures.TmpDir.init();
    defer from.deinit();
    var to = try fixtures.TmpDir.init();
    defer to.deinit();
    try checked.note(s, from.path(), &.{fixtures.commit_a});
    // A `recipes` folder taken whole from someone else, with whatever stands in it.
    var a_buf: sys.PathBuf = undefined;
    var b_buf: sys.PathBuf = undefined;
    const theirs = try sys.pathZ(&a_buf, "{s}/recipes", .{from.path()});
    try sys.mkdirPrivate(theirs);
    try sys.rename(theirs, try sys.pathZ(&b_buf, "{s}/recipes", .{to.path()}));
    try testing.expectEqual(@as(usize, 1), checked.unknown(s, to.path(), &only_a).len);
    try testing.expectEqual(@as(usize, 0), checked.unknown(s, from.path(), &only_a).len);
}
