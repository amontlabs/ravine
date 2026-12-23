//! The walk's tests of what Git keeps around a tree: where a repository's patterns are, which
//! configs go without their credentials, which repositories are counted, links that pass through
//! links, and a root reached through a link.

const std = @import("std");
const io = @import("io");
const builtin = @import("builtin");
const walk = @import("walk.zig");
const fixture = @import("fixture_test.zig");

const c = std.c;
const sys = io.sys;
const testing = std.testing;
const makeGitDir = fixture.makeGitDir;
const Writer = std.Io.Writer;

const Walked = struct {
    summary: walk.Summary,
    archive: []u8,

    fn deinit(w: *Walked) void {
        testing.allocator.free(w.archive);
    }

    fn holds(w: *const Walked, needle: []const u8) bool {
        return std.mem.indexOf(u8, w.archive, needle) != null;
    }
};

/// The archive of `source` under `opts`, after its plan.
fn walkTo(source: []const u8, opts: *const walk.Options) !Walked {
    const gpa = testing.allocator;
    var root = try walk.Root.open(gpa, source, opts);
    defer root.close();
    const p = try walk.plan(gpa, &root, opts);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const summary = try walk.stream(gpa, &root, opts, &out.writer);
    try testing.expectEqual(p.summary.repositories, summary.repositories);
    return .{ .summary = summary, .archive = try out.toOwnedSlice() };
}

/// A folder with one file of each suffix, in a repository of its own.
fn makeSuffixes(tmp: *fixture.Tmp) ![]const u8 {
    _ = try tmp.mkdir("repo");
    _ = try tmp.mkdir("repo/.git");
    for ([_][]const u8{ "one", "two", "three", "four", "five", "six", "txt" }) |s| {
        _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/a.{s}", .{s}), try std.fmt.allocPrint(tmp.arena.allocator(), "SUFFIX-{s}", .{s}));
    }
    return tmp.path("repo");
}

/// Which of the suffixes' files the walk left behind.
fn leftBehind(repo: []const u8, opts: *const walk.Options, out: *[7]bool) !void {
    var walked = try walkTo(repo, opts);
    defer walked.deinit();
    for ([_][]const u8{ "one", "two", "three", "four", "five", "six", "txt" }, 0..) |s, i| {
        var buf: [32]u8 = undefined;
        out[i] = !walked.holds(try std.fmt.bufPrint(&buf, "SUFFIX-{s}", .{s}));
    }
}

test "Git worktrees, configs, global excludes, symlink climbs and env roots run concurrently" {
    const Cases = struct {
        fn worktreeAndSubmodule() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            // A linked worktree made by Git: its `.git` file names `.git/worktrees/wt` by an absolute
            // path, and that folder's `commondir` names the repository's `.git`, where `info` is.
            const repo = try tmp.mkdir("repo");
            try fixture.expectRun(&.{ "git", "init", "-q", repo });
            try fixture.expectRun(&.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init" });
            const wt = try tmp.path("wt");
            try fixture.expectRun(&.{ "git", "-C", repo, "worktree", "add", "-q", wt });
            _ = try tmp.writeFile("repo/.git/info/exclude", "secret.txt\n");
            _ = try tmp.writeFile("wt/secret.txt", "WT-SECRET");
            _ = try tmp.writeFile("wt/keep.txt", "WT-KEEP");
            _ = try tmp.mkdir("wt/sub");
            _ = try tmp.writeFile("wt/sub/secret.txt", "WT-SUB-SECRET");
            {
                var walked = try walkTo(wt, &.{});
                defer walked.deinit();
                try testing.expect(!walked.holds("WT-SECRET"));
                try testing.expect(!walked.holds("WT-SUB-SECRET"));
                try testing.expect(walked.holds("WT-KEEP"));
                try testing.expectEqual(@as(u32, 2), walked.summary.skipped_ignored);
            }
            {
                // A root below the worktree's top finds the patterns above it.
                var walked = try walkTo(try tmp.path("wt/sub"), &.{});
                defer walked.deinit();
                try testing.expect(!walked.holds("WT-SUB-SECRET"));
                try testing.expectEqual(@as(u32, 1), walked.summary.skipped_ignored);
            }
            {
                var walked = try walkTo(wt, &.{ .include_ignored = true });
                defer walked.deinit();
                try testing.expect(walked.holds("WT-SECRET"));
            }
            // A submodule as Git lays it out: `lib/.git` names `../.git/modules/lib` by a relative path.
            _ = try tmp.mkdir("super");
            try makeGitDir(&tmp, "super/.git");
            _ = try tmp.mkdir("super/.git/modules");
            try makeGitDir(&tmp, "super/.git/modules/lib");
            _ = try tmp.mkdir("super/.git/modules/lib/info");
            _ = try tmp.writeFile("super/.git/modules/lib/info/exclude", "*.key\n");
            _ = try tmp.mkdir("super/lib");
            _ = try tmp.writeFile("super/lib/.git", "gitdir: ../.git/modules/lib\n");
            _ = try tmp.writeFile("super/lib/a.key", "LIB-KEY");
            _ = try tmp.writeFile("super/lib/a.c", "LIB-C");
            for ([_][]const u8{ "super", "super/lib" }) |rel| {
                var walked = try walkTo(try tmp.path(rel), &.{});
                defer walked.deinit();
                try testing.expect(!walked.holds("LIB-KEY"));
                try testing.expect(walked.holds("LIB-C"));
                try testing.expectEqual(@as(u32, 1), walked.summary.skipped_ignored);
            }
        }

        fn gitConfigsWithoutCredentials() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("repo");
            try makeGitDir(&tmp, "repo/.git");
            // A byte order mark before the first section, which Git skips.
            _ = try tmp.writeFile("repo/.git/config", "\xEF\xBB\xBF[http]\n\textraheader = AUTH-BOM\n");
            _ = try tmp.writeFile("repo/.git/config.worktree", "[http]\n\textraheader = AUTH-CW\n");
            // A linked worktree's own folder: `HEAD` and `commondir`, no objects of its own.
            _ = try tmp.mkdir("repo/.git/worktrees");
            _ = try tmp.mkdir("repo/.git/worktrees/wt");
            _ = try tmp.writeFile("repo/.git/worktrees/wt/HEAD", "ref: refs/heads/wt\n");
            _ = try tmp.writeFile("repo/.git/worktrees/wt/commondir", "../..\n");
            _ = try tmp.writeFile("repo/.git/worktrees/wt/config.worktree", "[remote \"o\"]\n\turl = https://u:WT-TOK@h/x\n");
            _ = try tmp.mkdir("repo/.git/modules");
            try makeGitDir(&tmp, "repo/.git/modules/a");
            _ = try tmp.writeFile("repo/.git/modules/a/config", "[remote \"o\"]\n\turl = https://u:MOD-A@h/x\n");
            // A bare repository in the tree.
            try makeGitDir(&tmp, "repo/app.git");
            _ = try tmp.writeFile("repo/app.git/config", "[remote \"o\"]\n\turl = https://u:BARE-TOK@h/x\n");
            // One whose objects are a link, as each project of an Android tree has them.
            try makeGitDir(&tmp, "repo/linked.git");
            try fixture.rename(try tmp.path("repo/linked.git/objects"), try tmp.path("repo/shared-objects"));
            try fixture.symlink("../shared-objects", try tmp.path("repo/linked.git/objects"));
            _ = try tmp.writeFile("repo/linked.git/config", "[remote \"o\"]\n\turl = https://u:LINKED-TOK@h/x\n");
            // A file named `config` in no Git directory is the user's own.
            _ = try tmp.mkdir("repo/notes");
            _ = try tmp.writeFile("repo/notes/config", "url = https://u:KEEP-ME@h/x\n");
            const secrets = [_][]const u8{ "AUTH-BOM", "AUTH-CW", "WT-TOK", "MOD-A", "BARE-TOK", "LINKED-TOK" };
            {
                var walked = try walkTo(try tmp.path("repo"), &.{});
                defer walked.deinit();
                for (secrets) |s| {
                    if (walked.holds(s)) std.debug.print("{s} sent\n", .{s});
                    try testing.expect(!walked.holds(s));
                }
                try testing.expect(walked.holds("KEEP-ME"));
                try testing.expectEqual(@as(u16, 6), walked.summary.credentials_removed);
            }
            // A root chosen inside `.git`, or a Git directory of its own.
            const roots = [_]struct { rel: []const u8, removed: u16 }{
                .{ .rel = "repo/.git", .removed = 4 },
                .{ .rel = "repo/.git/modules", .removed = 1 },
                .{ .rel = "repo/.git/modules/a", .removed = 1 },
                .{ .rel = "repo/.git/worktrees", .removed = 1 },
                .{ .rel = "repo/.git/worktrees/wt", .removed = 1 },
                .{ .rel = "repo/app.git", .removed = 1 },
                .{ .rel = "repo/linked.git", .removed = 1 },
                // A config chosen alone.
                .{ .rel = "repo/.git/config", .removed = 1 },
                .{ .rel = "repo/.git/config.worktree", .removed = 1 },
                .{ .rel = "repo/.git/worktrees/wt/config.worktree", .removed = 1 },
                .{ .rel = "repo/app.git/config", .removed = 1 },
            };
            for (roots) |r| {
                var walked = try walkTo(try tmp.path(r.rel), &.{});
                defer walked.deinit();
                for (secrets) |s| {
                    if (walked.holds(s)) std.debug.print("{s}: {s} sent\n", .{ r.rel, s });
                    try testing.expect(!walked.holds(s));
                }
                try testing.expectEqual(r.removed, walked.summary.credentials_removed);
            }
            // The user's own Git configs, chosen alone.
            _ = try tmp.mkdir("home");
            _ = try tmp.writeFile("home/.gitconfig", "[credential]\n\thelper = HOME-HELPER\n[user]\n\tname = me\n");
            _ = try tmp.mkdir("home/.config");
            _ = try tmp.mkdir("home/.config/git");
            _ = try tmp.writeFile("home/.config/git/config", "[http]\n\textraHeader = XDG-HEADER\n");
            for ([_][]const u8{ "home/.gitconfig", "home/.config/git/config" }) |rel| {
                var walked = try walkTo(try tmp.path(rel), &.{});
                defer walked.deinit();
                try testing.expect(!walked.holds("HOME-HELPER"));
                try testing.expect(!walked.holds("XDG-HEADER"));
                try testing.expectEqual(@as(u16, 1), walked.summary.credentials_removed);
            }
            // A home, or a folder of dotfiles, copied whole: its Git configs go without credentials.
            {
                var walked = try walkTo(try tmp.path("home"), &.{});
                defer walked.deinit();
                try testing.expect(!walked.holds("HOME-HELPER"));
                try testing.expect(!walked.holds("XDG-HEADER"));
                try testing.expect(walked.holds("name = me"));
                try testing.expectEqual(@as(u16, 2), walked.summary.credentials_removed);
            }
            // The same file under another name is the user's own, sent as it is.
            {
                var walked = try walkTo(try tmp.path("repo/notes/config"), &.{});
                defer walked.deinit();
                try testing.expect(walked.holds("KEEP-ME"));
                try testing.expectEqual(@as(u16, 0), walked.summary.credentials_removed);
            }
        }

        fn globalExcludes() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            const repo = try makeSuffixes(&tmp);
            const a = tmp.arena.allocator();
            var left: [7]bool = undefined;
            const none = [7]bool{ false, false, false, false, false, false, false };
            // `~/.config/git/config`, read when `$XDG_CONFIG_HOME` is not set.
            {
                const home = try tmp.mkdir("h1");
                _ = try tmp.mkdir("h1/.config");
                _ = try tmp.mkdir("h1/.config/git");
                _ = try tmp.writeFile("h1/.config/git/config", "[core]\n\texcludesFile = ~/ig\n");
                _ = try tmp.writeFile("h1/ig", "*.one\n");
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ true, false, false, false, false, false, false }, left);
                // An empty `$XDG_CONFIG_HOME` is not set.
                try leftBehind(repo, &.{ .home = home, .xdg_config_home = "" }, &left);
                try testing.expectEqual([7]bool{ true, false, false, false, false, false, false }, left);
            }
            // `$XDG_CONFIG_HOME/git/config` in its place when it is set; `~/.gitconfig`, read after
            // it, wins.
            {
                const home = try tmp.mkdir("h2");
                const xdg = try tmp.mkdir("x2");
                _ = try tmp.mkdir("x2/git");
                _ = try tmp.writeFile("x2/git/config", "[core]\n\texcludesFile = ~/ig-two\n");
                _ = try tmp.writeFile("h2/ig-two", "*.two\n");
                try leftBehind(repo, &.{ .home = home, .xdg_config_home = xdg }, &left);
                try testing.expectEqual([7]bool{ false, true, false, false, false, false, false }, left);
                _ = try tmp.writeFile("h2/.gitconfig", "[core]\n\texcludesFile = ~/ig-six\n");
                _ = try tmp.writeFile("h2/ig-six", "*.six\n");
                try leftBehind(repo, &.{ .home = home, .xdg_config_home = xdg }, &left);
                try testing.expectEqual([7]bool{ false, false, false, false, false, true, false }, left);
            }
            // `include.path`: relative to the including file's folder, or from `~/`; an include's own
            // includes from its folder. No condition of a repository holds outside one.
            {
                const home = try tmp.mkdir("h3");
                _ = try tmp.mkdir("h3/cfg");
                _ = try tmp.writeFile("h3/.gitconfig", "[includeIf \"gitdir:/\"]\n\tpath = cfg/cond\n[include]\n\tpath = cfg/inc1\n");
                _ = try tmp.writeFile("h3/cfg/cond", "[core]\n\texcludesFile = ~/ig-two\n");
                _ = try tmp.writeFile("h3/cfg/inc1", "[include]\n\tpath = inc2\n");
                _ = try tmp.writeFile("h3/cfg/inc2", "[core]\n\texcludesFile = ~/ig-three\n");
                _ = try tmp.writeFile("h3/ig-three", "*.three\n");
                _ = try tmp.writeFile("h3/ig-two", "*.two\n");
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ false, false, true, false, false, false, false }, left);
                // A value set after the include wins over the include's.
                _ = try tmp.writeFile("h3/.gitconfig", "[include]\n\tpath = ~/cfg/inc1\n[core]\n\texcludesFile = ~/ig-six\n");
                _ = try tmp.writeFile("h3/ig-six", "*.six\n");
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ false, false, false, false, false, true, false }, left);
                // An include that is not there is passed over, as Git does.
                _ = try tmp.writeFile("h3/.gitconfig", "[include]\n\tpath = cfg/missing\n\tpath = cfg/inc2\n");
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ false, false, true, false, false, false, false }, left);
            }
            // A cycle of includes, or a chain deeper than Git follows, fails the walk: Git refuses it.
            {
                const home = try tmp.mkdir("h4");
                _ = try tmp.writeFile("h4/.gitconfig", "[include]\n\tpath = loop\n");
                _ = try tmp.writeFile("h4/loop", "[include]\n\tpath = .gitconfig\n");
                try testing.expectError(error.SourceUnreadable, walkTo(repo, &.{ .home = home }));
                _ = try tmp.writeFile("h4/.gitconfig", "[include]\n\tpath = c1\n");
                for (1..12) |i| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "h4/c{d}", .{i}), try std.fmt.allocPrint(a, "[include]\n\tpath = c{d}\n", .{i + 1}));
                _ = try tmp.writeFile("h4/c12", "[core]\n\texcludesFile = ~/ig\n");
                _ = try tmp.writeFile("h4/ig", "*.one\n");
                try testing.expectError(error.SourceUnreadable, walkTo(repo, &.{ .home = home }));
                // Nine deep is within Git's bound.
                _ = try tmp.writeFile("h4/c9", "[core]\n\texcludesFile = ~/ig\n");
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ true, false, false, false, false, false, false }, left);
            }
            // With no `core.excludesFile`, Git's default file: `$XDG_CONFIG_HOME/git/ignore`, else
            // `~/.config/git/ignore`.
            {
                const home = try tmp.mkdir("h5");
                const xdg = try tmp.mkdir("x5");
                _ = try tmp.mkdir("x5/git");
                _ = try tmp.writeFile("x5/git/ignore", "*.four\n");
                _ = try tmp.mkdir("h5/.config");
                _ = try tmp.mkdir("h5/.config/git");
                _ = try tmp.writeFile("h5/.config/git/ignore", "*.five\n");
                _ = try tmp.writeFile("h5/.gitconfig", "[core]\n\tautocrlf = false\n");
                try leftBehind(repo, &.{ .home = home, .xdg_config_home = xdg }, &left);
                try testing.expectEqual([7]bool{ false, false, false, true, false, false, false }, left);
                try leftBehind(repo, &.{ .home = home }, &left);
                try testing.expectEqual([7]bool{ false, false, false, false, true, false, false }, left);
            }
            try leftBehind(repo, &.{}, &left);
            try testing.expectEqual(none, left);
        }

        fn gitFileNotCounted() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("one");
            try makeGitDir(&tmp, "one/.git");
            _ = try tmp.mkdir("one/wt");
            _ = try tmp.writeFile("one/wt/.git", "gitdir: ../.git/worktrees/wt\n");
            _ = try tmp.mkdir("one/sub");
            _ = try tmp.writeFile("one/sub/.git", "gitdir: ../.git/modules/sub\n");
            {
                var walked = try walkTo(try tmp.path("one"), &.{});
                defer walked.deinit();
                try testing.expectEqual(@as(u16, 1), walked.summary.repositories);
            }
            {
                var walked = try walkTo(try tmp.path("one/wt"), &.{});
                defer walked.deinit();
                try testing.expectEqual(@as(u16, 0), walked.summary.repositories);
            }
        }

        fn linkClimbsOut() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("root");
            _ = try tmp.mkdir("root/sub");
            _ = try tmp.writeFile("root/sub/f", "F");
            try fixture.symlink(".", try tmp.path("root/s"));
            // Read lexically, both stay inside; through `s`, which is the root itself, both climb out.
            try fixture.symlink("s/s/s/../../..", try tmp.path("root/q"));
            try fixture.symlink("../s/../x", try tmp.path("root/sub/r"));
            // Through `s` and back down: inside.
            try fixture.symlink("../s/sub/f", try tmp.path("root/sub/ok"));
            // A link to a link that climbs out climbs out.
            try fixture.symlink("q", try tmp.path("root/via"));
            var walked = try walkTo(try tmp.path("root"), &.{});
            defer walked.deinit();
            try testing.expect(!walked.holds("s/s/s/../../.."));
            try testing.expect(!walked.holds("../s/../x"));
            try testing.expectEqual(@as(u32, 3), walked.summary.skipped_links_outside);
            try testing.expectEqual(@as(u32, 2), walked.summary.links);
        }

        fn envLinkRoot() !void {
            var tmp = try fixture.Tmp.make();
            defer tmp.remove();
            _ = try tmp.mkdir("root");
            _ = try tmp.writeFile("root/.env", "SECRET=ENV-LINKED");
            _ = try tmp.mkdir("root/.env.d");
            _ = try tmp.writeFile("root/.env.d/inner", "INNER");
            try fixture.symlink(try tmp.path("root/.env"), try tmp.path("settings"));
            try fixture.symlink("root/.env.d", try tmp.path("conf.d"));
            try testing.expectError(error.NothingToImport, walkTo(try tmp.path("settings"), &.{}));
            try testing.expectError(error.NothingToImport, walkTo(try tmp.path("conf.d"), &.{}));
            var sent = try walkTo(try tmp.path("settings"), &.{ .include_env = true });
            defer sent.deinit();
            try testing.expect(sent.holds("ENV-LINKED"));
        }
    };

    try fixture.runCases(6, &.{
        Cases.worktreeAndSubmodule,
        Cases.gitConfigsWithoutCredentials,
        Cases.globalExcludes,
        Cases.linkClimbsOut,
        Cases.envLinkRoot,
        Cases.gitFileNotCounted,
    });
}

/// Whether Git ignores `rel` of the repository whose top is `top`, with no excludes file.
fn gitIgnores(top: []const u8, rel: []const u8) !bool {
    return saysIgnored(&.{ "git", "-C", top, "-c", "core.excludesFile=/dev/null", "check-ignore", "-q", rel }, null);
}

/// Whether Git ignores it with the excludes files its configs and those of `home` name.
fn gitIgnoresFor(home: []const u8, top: []const u8, rel: []const u8) !bool {
    return saysIgnored(&.{ "git", "-C", top, "check-ignore", "-q", rel }, home);
}

/// Whether the Git of this machine reads all of `config`: one before 2.52 takes `:(optional)` for a
/// part of the path, and one before 2.36 takes `hasconfig` for no condition.
fn knows(config: []const u8) !bool {
    if (std.mem.indexOf(u8, config, ":(optional)") != null and !try fixture.gitSince(2, 52)) return false;
    return std.mem.indexOf(u8, config, "hasconfig:") == null or try fixture.gitSince(2, 36);
}

fn saysIgnored(argv: []const []const u8, home: ?[]const u8) !bool {
    const ran = try fixture.run(testing.allocator, argv, "", home);
    defer testing.allocator.free(ran.out);
    return switch (ran.code) {
        0 => true,
        1 => false,
        else => error.TestUnexpectedResult,
    };
}

/// The walk of `root` leaves `LEFT` behind and sends `KEPT`.
fn expectFiltered(root: []const u8) !void {
    var walked = try walkTo(root, &.{});
    defer walked.deinit();
    if (walked.holds("LEFT-SECRET")) {
        std.debug.print("{s}: an ignored file was sent\n", .{root});
        return error.TestUnexpectedResult;
    }
    try testing.expect(walked.holds("KEPT-FILE"));
}

test "files imported: patterns a repository keeps behind links are read, as Git reads them" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    // What several checkouts share, as Android's repo tool and `git-new-workdir` lay it out.
    try makeGitDir(&tmp, "store");
    _ = try tmp.mkdir("store/info");
    _ = try tmp.writeFile("store/info/exclude", "secret.txt\n");
    for ([_][]const u8{ "exclude", "info", "git", "objects" }) |what| {
        const repo = try tmp.mkdir(what[0..1]);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const info = try std.fmt.allocPrint(a, "{s}/.git/info", .{repo});
        try fixture.expectRun(&.{ "/bin/rm", "-rf", info });
        try fixture.symlink("../../store/info", info);
        if (std.mem.eql(u8, what, "exclude")) {
            try fixture.expectRun(&.{ "/bin/rm", info });
            try fixture.expectRun(&.{ "/bin/mkdir", info });
            try fixture.symlink("../../../store/info/exclude", try std.fmt.allocPrint(a, "{s}/exclude", .{info}));
        } else if (std.mem.eql(u8, what, "git")) {
            try fixture.rename(try std.fmt.allocPrint(a, "{s}/.git", .{repo}), try tmp.path("moved"));
            try fixture.expectRun(&.{ "/bin/rm", try tmp.path("moved/info") });
            try fixture.symlink("../store/info", try tmp.path("moved/info"));
            try fixture.symlink("../moved", try std.fmt.allocPrint(a, "{s}/.git", .{repo}));
        } else if (std.mem.eql(u8, what, "objects")) {
            // As `repo` lays out each project of an Android tree.
            try fixture.rename(try std.fmt.allocPrint(a, "{s}/.git/objects", .{repo}), try tmp.path("objects"));
            try fixture.symlink("../../objects", try std.fmt.allocPrint(a, "{s}/.git/objects", .{repo}));
        }
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/secret.txt", .{what[0..1]}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/keep.txt", .{what[0..1]}), "KEPT-FILE");
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/sub", .{what[0..1]}));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/secret.txt", .{what[0..1]}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/keep.txt", .{what[0..1]}), "KEPT-FILE");
        try testing.expect(try gitIgnores(repo, "secret.txt"));
        try testing.expect(!try gitIgnores(repo, "keep.txt"));
        try expectFiltered(repo);
        try expectFiltered(try std.fmt.allocPrint(a, "{s}/sub", .{repo}));
    }
}

test "files imported: a .git that is no repository leaves the folder in the repository above" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("repo/.gitignore", "secret.txt\n");
    const subs = [_][]const u8{ "empty", "junk", "gone" };
    for (subs) |sub| {
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "repo/{s}", .{sub}));
        const dot_git = try std.fmt.allocPrint(a, "repo/{s}/.git", .{sub});
        if (std.mem.eql(u8, sub, "empty")) {
            _ = try tmp.mkdir(dot_git);
        } else {
            _ = try tmp.writeFile(dot_git, if (std.mem.eql(u8, sub, "junk")) "junk\n" else "gitdir: /nowhere/at/all\n");
        }
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/{s}/secret.txt", .{sub}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/{s}/keep.txt", .{sub}), "KEPT-FILE");
        try testing.expect(try gitIgnores(repo, try std.fmt.allocPrint(a, "{s}/secret.txt", .{sub})));
        try expectFiltered(try tmp.path(try std.fmt.allocPrint(a, "repo/{s}", .{sub})));
    }
    try expectFiltered(repo);
}

test "files imported: a .git file is followed to a Git directory only, and to plain files there" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    // A folder of the Mac that is no Git directory, and happens to hold `info/exclude`.
    _ = try tmp.mkdir("elsewhere");
    _ = try tmp.mkdir("elsewhere/info");
    _ = try tmp.writeFile("elsewhere/info/exclude", "keep.txt\n");
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile("root/keep.txt", "KEPT-FILE");
    _ = try tmp.writeFile("root/.git", try std.fmt.allocPrint(a, "gitdir: {s}\n", .{try tmp.path("elsewhere")}));
    try expectFiltered(try tmp.path("root"));
    // Made a Git directory, its patterns are read: a worktree's is one.
    _ = try tmp.writeFile("elsewhere/HEAD", "ref: refs/heads/main\n");
    _ = try tmp.mkdir("elsewhere/objects");
    _ = try tmp.mkdir("elsewhere/refs");
    {
        var walked = try walkTo(try tmp.path("root"), &.{});
        defer walked.deinit();
        try testing.expect(!walked.holds("KEPT-FILE"));
    }
    // What is no plain file there is never opened: opening this one for reading would wait for a
    // writer.
    try fixture.expectRun(&.{ "/bin/rm", try tmp.path("elsewhere/info/exclude") });
    try fixture.expectRun(&.{ "/usr/bin/mkfifo", try tmp.path("elsewhere/pipe") });
    try fixture.symlink("../pipe", try tmp.path("elsewhere/info/exclude"));
    try expectFiltered(try tmp.path("root"));
}

test "files imported: a pattern leaves a name behind whichever way the Mac spelled its accents" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    // "é" as one character, as an editor writes it, and as an "e" and an accent, as the Finder
    // names a folder.
    const one = "donn\u{e9}es";
    const two = "donne\u{301}es";
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    const home = try tmp.mkdir("home");
    _ = try tmp.mkdir("home/.config");
    _ = try tmp.mkdir("home/.config/git");
    _ = try tmp.writeFile("home/.config/git/ignore", one ++ "-global\n");
    _ = try tmp.writeFile("repo/.gitignore", "/" ++ one ++ "/secret*\n" ++ one ++ "-any\n\xff\xfe\n");
    _ = try tmp.mkdir("repo/" ++ two);
    _ = try tmp.writeFile("repo/" ++ two ++ "/.gitignore", "/sub/" ++ one ++ "-here\n");
    _ = try tmp.mkdir("repo/" ++ two ++ "/sub");
    for ([_][]const u8{ "secret.txt", "sub/" ++ two ++ "-any", "sub/" ++ two ++ ".key", "sub/" ++ two ++ "-here", "sub/" ++ two ++ "-global" }) |rel| {
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/" ++ two ++ "/{s}", .{rel}), "LEFT-SECRET");
    }
    _ = try tmp.writeFile("repo/" ++ two ++ "/sub/" ++ two ++ ".txt.keep", "KEPT-FILE");
    _ = try tmp.writeFile("repo/.git/info/exclude", one ++ ".key\n");
    const said = try fixture.run(testing.allocator, &.{ "git", "-C", repo, "status", "--porcelain", "--ignored", "-uall" }, "", home);
    defer testing.allocator.free(said.out);
    // Only Git on a Mac reads the two spellings as one (`core.precomposeUnicode`).
    const one_name = builtin.os.tag.isDarwin();
    try testing.expectEqual(@as(usize, if (one_name) 5 else 0), std.mem.count(u8, said.out, "!! "));
    for ([_][]const u8{ "repo", "repo/" ++ two, "repo/" ++ two ++ "/sub" }) |rel| {
        var walked = try walkTo(try tmp.path(rel), &.{ .home = home });
        defer walked.deinit();
        try testing.expectEqual(!one_name, walked.holds("LEFT-SECRET"));
        try testing.expect(walked.holds("KEPT-FILE"));
    }
}

test "files imported: the excludes file a repository's own config names is read" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/all\n");
    _ = try tmp.writeFile("home/all", "*.all\n");
    _ = try tmp.writeFile("home/.gitignore_team", "secret.txt\n");
    _ = try tmp.mkdir("home/.config");
    _ = try tmp.mkdir("home/.config/git");
    _ = try tmp.writeFile("home/.config/git/shared", "[core]\n\texcludesFile = ~/.gitignore_team\n");
    const values = [_][]const u8{ "team/patterns", "~/.gitignore_team", try tmp.path("home/.gitignore_team"), "" };
    for (values, 0..) |value, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        if (value.len > 0) {
            try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", value });
        } else {
            try fixture.expectRun(&.{ "git", "-C", repo, "config", "include.path", "~/.config/git/shared" });
        }
        for ([_][]const u8{ "team", "sub" }) |dir| _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, dir }));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/team/patterns", .{rel}), "secret.txt\n");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/secret.txt", .{rel}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/x.all", .{rel}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/keep.txt", .{rel}), "KEPT-FILE");
        const said = try fixture.run(testing.allocator, &.{ "git", "-C", repo, "check-ignore", "sub/secret.txt", "sub/keep.txt" }, "", home);
        defer testing.allocator.free(said.out);
        try testing.expectEqualStrings("sub/secret.txt\n", said.out);
        for ([_][]const u8{ rel, try std.fmt.allocPrint(a, "{s}/sub", .{rel}) }) |root| {
            // The user's own excludes stay in force beside the repository's.
            var walked = try walkTo(try tmp.path(root), &.{ .home = home });
            defer walked.deinit();
            if (walked.holds("LEFT-SECRET")) std.debug.print("{s} ({s}): an ignored file was sent\n", .{ root, value });
            try testing.expect(!walked.holds("LEFT-SECRET"));
            try testing.expect(walked.holds("KEPT-FILE"));
        }
    }
    // A project names what it likes: what is no plain file is not opened, and refuses the import.
    try fixture.expectRun(&.{ "/usr/bin/mkfifo", try tmp.path("pipe") });
    try fixture.expectRun(&.{ "git", "-C", try tmp.path("r0"), "config", "core.excludesFile", try tmp.path("pipe") });
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("r0"), &.{ .home = home }));
}

/// Opens, plans and streams `source` with `gpa`, whose allocations may fail.
fn walkOnce(gpa: std.mem.Allocator, source: []const u8, home: []const u8) !void {
    const opts: walk.Options = .{ .home = home, .https_remotes = true };
    var root = try walk.Root.open(gpa, source, &opts);
    defer root.close();
    _ = try walk.plan(gpa, &root, &opts);
    var out: Writer.Discarding = .init(&.{});
    _ = try walk.stream(gpa, &root, &opts, &out.writer);
}

test "files imported: a walk that runs out of memory says so, and keeps none of it" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const home = try tmp.mkdir("home");
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/all\n");
    _ = try tmp.writeFile("home/all", "*.all\n");
    _ = try tmp.mkdir("repo");
    try makeGitDir(&tmp, "repo/.git");
    _ = try tmp.writeFile("repo/.git/config", "[core]\n\texcludesFile = mine\n");
    _ = try tmp.writeFile("repo/mine", "*.mine\n");
    _ = try tmp.mkdir("repo/.git/info");
    _ = try tmp.writeFile("repo/.git/info/exclude", "*.info\n");
    _ = try tmp.writeFile("repo/.gitignore", "*.top\n");
    _ = try tmp.mkdir("repo/a");
    _ = try tmp.writeFile("repo/a/.gitignore", "donn\u{e9}es\n");
    _ = try tmp.mkdir("repo/a/b");
    _ = try tmp.writeFile("repo/a/b/donne\u{301}es", "x");
    try fixture.symlink("../b/f", try tmp.path("repo/a/b/l"));
    _ = try tmp.mkdir("repo/a/b/c");
    try makeGitDir(&tmp, "repo/a/b/c/.git");
    _ = try tmp.mkdir("repo/a/b/c/.git/info");
    _ = try tmp.writeFile("repo/a/b/c/.git/info/exclude", "*.info\n");
    _ = try tmp.writeFile("repo/a/b/c/.git/config", "[core]\n\texcludesFile = mine\n[remote \"o\"]\n\turl = git@h:o/r\n");
    _ = try tmp.writeFile("repo/a/b/c/mine", "*.mine\n");
    // One with a file of patterns in each of more folders above the root than their list first
    // has room for.
    _ = try tmp.mkdir("deep");
    try makeGitDir(&tmp, "deep/.git");
    const deepest = "deep" ++ fixture.rep("/d", 24);
    for (1..25) |i| {
        const at = deepest[0 .. "deep".len + 2 * i];
        _ = try tmp.mkdir(at);
        _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "{s}/.gitignore", .{at}), "*.top\n");
    }
    for ([_][]const u8{ "repo/a/b", deepest }) |rel| {
        try testing.checkAllAllocationFailures(testing.allocator, walkOnce, .{ @as([]const u8, try tmp.path(rel)), @as([]const u8, home) });
    }
}

test "files imported: the patterns above the chosen folder are found whatever the folders between hold or allow" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("repo/.gitignore", "secret.txt\n");
    for ([_][]const u8{ "crowded", "closed" }) |between| {
        const a = tmp.arena.allocator();
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "repo/{s}", .{between}));
        const root = try std.fmt.allocPrint(a, "repo/{s}/root", .{between});
        _ = try tmp.mkdir(root);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/secret.txt", .{root}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/keep.txt", .{root}), "KEPT-FILE");
    }
    // More names beside the chosen folder than the walk sends of one folder.
    for (0..8) |i| _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/crowded/f{d}", .{i}), "x");
    // A folder one may pass through and not list.
    if (c.chmod((try tmp.path("repo/closed")).ptr, 0o311) != 0) return error.TestUnexpectedResult;
    for ([_][]const u8{ "repo/crowded/root", "repo/closed/root" }) |root| {
        try testing.expect(try gitIgnores(try tmp.path(root), "secret.txt"));
        var walked = try walkTo(try tmp.path(root), &.{ .limits = .{ .entries = 6 } });
        defer walked.deinit();
        if (walked.holds("LEFT-SECRET")) std.debug.print("{s}: an ignored file was sent\n", .{root});
        try testing.expect(!walked.holds("LEFT-SECRET"));
        try testing.expect(walked.holds("KEPT-FILE"));
    }
}

/// Holds the walk of `rel`, a repository whose top it is, against the real Git with its own
/// config: no file Git ignores is sent. Each file's bytes are `ID-` and its number, and a `.`.
fn expectNoneIgnoredSent(tmp: *fixture.Tmp, rel: []const u8, home: []const u8) !void {
    const top = try tmp.path(rel);
    const said = try fixture.run(testing.allocator, &.{ "git", "-C", top, "ls-files", "-o", "-i", "--exclude-standard", "-z" }, "", home);
    defer testing.allocator.free(said.out);
    try testing.expectEqual(@as(u8, 0), said.code);
    var walked = try walkTo(top, &.{ .home = home });
    defer walked.deinit();
    var ignored = std.mem.splitScalar(u8, said.out, 0);
    while (ignored.next()) |name| {
        if (name.len == 0) continue;
        const bytes = try tmp.readFile(testing.allocator, rel, name);
        defer testing.allocator.free(bytes);
        if (walked.holds(bytes)) {
            std.debug.print("{s}: Git ignores {f}, and it was sent\n", .{ rel, std.zig.fmtString(name) });
            return error.TestUnexpectedResult;
        }
    }
}

test "files imported: a byte-order mark is a part of the line or the name it is in, as Git has it" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const mark = "\u{feff}";
    const cases = [_]struct { patterns: []const u8, name: []const u8, ignored: bool }{
        .{ .patterns = "secret.txt\n" ++ mark ++ "!secret.txt\n", .name = "secret.txt", .ignored = true },
        // The first mark of a file is skipped, and no other.
        .{ .patterns = mark ++ "secret.txt\n", .name = "secret.txt", .ignored = true },
        .{ .patterns = mark ++ mark ++ "!x\n*\n", .name = "x", .ignored = true },
        .{ .patterns = "*" ++ mark ++ "key\n", .name = mark ++ "key", .ignored = true },
        .{ .patterns = "*\n!key\n", .name = mark ++ "key", .ignored = true },
        .{ .patterns = "secret.txt\n!secret.txt\n", .name = "secret.txt", .ignored = false },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), case.patterns);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, case.name }), "ID-1.");
        try testing.expectEqual(case.ignored, try gitIgnores(repo, case.name));
        try expectNoneIgnoredSent(&tmp, rel, home);
    }
}

test "files imported: a name with an accent that Git ignores stays, however Git is set to read it" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    // "é" whole, as an editor writes it, and apart, as the Finder names a file.
    const one = "\u{e9}";
    const two = "e\u{301}";
    const cases = [_]struct { patterns: []const u8, name: []const u8 }{
        .{ .patterns = "resume*\n", .name = "resume\u{301} prive\u{301}.pdf" },
        .{ .patterns = "cle*\n", .name = "cl" ++ two ++ ".txt" },
        .{ .patterns = "cl???.txt\n", .name = "cl" ++ two ++ ".txt" },
        .{ .patterns = "*.txt\n!cl" ++ one ++ ".txt\n", .name = "cl" ++ two ++ ".txt" },
        .{ .patterns = "*.txt\n!cl" ++ two ++ ".txt\n", .name = "cl" ++ one ++ ".txt" },
        .{ .patterns = "*.txt\n!cl" ++ two ++ ".txt\n", .name = "cl" ++ two ++ ".txt" },
        .{ .patterns = "cl" ++ one ++ ".txt\n", .name = "cl" ++ two ++ ".txt" },
        .{ .patterns = "cl[" ++ one ++ "].txt\n", .name = "cl" ++ one ++ ".txt" },
    };
    var ignored: usize = 0;
    for ([_][]const u8{ "true", "false", "unset" }) |setting| for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "{s}{d}", .{ setting, i });
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        // What `git init` found on this Mac is taken out: a repository made on Linux has none.
        _ = try fixture.run(a, &.{ "git", "-C", repo, "config", "--unset", "core.precomposeunicode" }, "", home);
        if (!std.mem.eql(u8, setting, "unset")) try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.precomposeunicode", setting });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), case.patterns);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, case.name }), "ID-1.");
        const env = try std.fmt.allocPrint(a, "{s}/.env.cl{s}", .{ rel, two });
        _ = try tmp.writeFile(env, "ENV-SECRET");
        const said = try fixture.run(a, &.{ "git", "-C", repo, "ls-files", "-o", "-i", "--exclude-standard", "-z" }, "", home);
        if (said.out.len > 0) ignored += 1;
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("ENV-SECRET"));
    };
    // Git ignores most of them: a test that held nothing would pass.
    try testing.expect(ignored >= 13);
}

/// Whether the volume of the folder `path` does not tell case apart.
fn foldsCase(path: [:0]const u8) bool {
    const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true });
    defer _ = c.close(fd);
    return walk.caseInsensitive(fd);
}

/// The walk of `root` stops, and what it says of why holds each of `words`.
fn expectStopped(root: []const u8, home: []const u8, words: []const []const u8) !void {
    var why: walk.Why = .{};
    if (walkTo(root, &.{ .home = home, .why = &why })) |sent| {
        var walked = sent;
        walked.deinit();
        std.debug.print("{s}: imported\n", .{root});
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.SourceUnreadable, err);
    for (words) |word| if (std.mem.indexOf(u8, why.text(), word) == null) {
        std.debug.print("\"{s}\" is not in: {s}\n", .{ word, why.text() });
        return error.TestUnexpectedResult;
    };
}

test "files imported: a config that names /dev/null names an empty file, and a file that cannot be read is named" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = /dev/null\n[include]\n\tpath = /dev/null\n");
    try fixture.symlink("/dev/null", try tmp.path("nothing"));
    for ([_][]const u8{ "/dev/null", try tmp.path("nothing") }, 0..) |none, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", none });
        try fixture.expectRun(&.{ "git", "-C", repo, "config", "include.path", none });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), "secret.txt\n");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/secret.txt", .{rel}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/keep.txt", .{rel}), "KEPT-FILE");
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("LEFT-SECRET") and walked.holds("KEPT-FILE"));
    }

    // One that is there and may not be read, that holds too much, or that is no file: said by name.
    const repo = try tmp.path("r0");
    const rules = try tmp.writeFile("r0/rules", "x\n");
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "--unset", "include.path" });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", rules });
    const config = try tmp.path("r0/.git/config");
    if (c.geteuid() != 0) {
        _ = c.chmod(rules.ptr, 0);
        try expectStopped(repo, home, &.{ rules, config, "Line ", "cannot be read" });
        _ = c.chmod(rules.ptr, 0o644);
    }
    _ = try tmp.writeFile("r0/rules", fixture.rep("a*", 65));
    try expectStopped(repo, home, &.{ rules, config, "too many stars" });
    _ = try tmp.writeFile("r0/rules", "");
    _ = try tmp.writeFile("r0/.gitignore", fixture.rep("a*", 65));
    try expectStopped(repo, home, &.{ try tmp.path("r0/.gitignore"), "too many stars" });
    _ = try tmp.writeFile("r0/.gitignore", "");
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", try tmp.mkdir("r0/folder") });
    try expectStopped(repo, home, &.{ try tmp.path("r0/folder"), config, "is not a file" });
}

test "files imported: a .git counts only when its HEAD is one Git takes" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const id = "5845f98838c97f955775009bea141c8e442b692c";
    // What stands in `HEAD`, or where it leads, and whether Git takes the folder for a repository.
    const heads = [_]struct { text: ?[]const u8 = null, link: ?[]const u8 = null, counts: bool }{
        .{ .text = "", .counts = false },
        .{ .text = "garbage\n", .counts = false },
        .{ .text = &@as([40]u8, @splat(0)), .counts = false },
        .{ .text = "ref: foo\n", .counts = false },
        .{ .text = "ref:", .counts = false },
        .{ .text = id[0..39] ++ "\n", .counts = false },
        .{ .link = "ORIG_HEAD", .counts = false },
        .{ .link = "../../elsewhere", .counts = false },
        .{ .text = "ref: refs/heads/main\n", .counts = true },
        .{ .text = "ref:   \trefs/heads/main", .counts = true },
        .{ .text = id ++ "\n", .counts = true },
        .{ .text = "5845F98838C97F955775009BEA141C8E442B692C", .counts = true },
        .{ .text = id ++ " and more", .counts = true },
        .{ .text = &@as([64]u8, @splat('0')), .counts = true },
        .{ .link = "refs/heads/main", .counts = true },
    };
    for (heads, 0..) |head, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), "secret.txt\n");
        const sub = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/sub", .{rel}));
        try makeGitDir(&tmp, try std.fmt.allocPrint(a, "{s}/sub/.git", .{rel}));
        const at = try std.fmt.allocPrint(a, "{s}/sub/.git/HEAD", .{rel});
        try fixture.expectRun(&.{ "/bin/rm", try tmp.path(at) });
        if (head.text) |text| _ = try tmp.writeFile(at, text) else try fixture.symlink(head.link.?, try tmp.path(at));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/secret.txt", .{rel}), "SECRET-FILE");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/keep.txt", .{rel}), "KEPT-FILE");
        // A repository of its own in `sub` is under none of the patterns above it.
        const top = try fixture.run(a, &.{ "git", "-C", sub, "rev-parse", "--show-toplevel" }, "", home);
        errdefer std.debug.print("HEAD {d}: Git says {d} {s}\n", .{ i, top.code, top.out });
        const own = top.code == 0 and std.mem.endsWith(u8, std.mem.trimEnd(u8, top.out, "\n"), "/sub");
        try testing.expectEqual(head.counts, own);
        for ([_][]const u8{ repo, sub }) |root| {
            var walked = try walkTo(root, &.{ .home = home });
            defer walked.deinit();
            try testing.expectEqual(own, walked.holds("SECRET-FILE"));
            try testing.expect(walked.holds("KEPT-FILE"));
        }
    }
}

test "files imported: the excludes files a config names in every way Git reads are in force" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    _ = try tmp.mkdir("home/.config");
    _ = try tmp.mkdir("home/.config/git");
    _ = try tmp.writeFile("home/.config/git/ignore", "default.txt\n");
    // The user's own config, read for each repository: `secret.txt` is ignored where a condition
    // holds, `personal.txt` everywhere else.
    const mine = "[core]\n\texcludesFile = ~/personal\n";
    _ = try tmp.writeFile("home/personal", "personal.txt\n");
    _ = try tmp.writeFile("home/work", "secret.txt\n");
    _ = try tmp.writeFile("home/work.cfg", "[core]\n\texcludesFile = ~/work\n");
    // `own` is the repository's config beside what `git init` wrote, `in` its folder below the
    // test's.
    const Case = struct { user: []const u8 = mine, own: []const u8 = "", worktree: ?[]const u8 = null, in: []const u8 = "", secret: bool };
    const cases = [_]Case{
        .{ .own = "[core]\n\texcludesFile = :(optional)rules\n", .secret = true },
        .{ .own = "[core]\n\texcludesFile = :(optional)~/personal\n", .secret = false },
        // One that is optional and not there leaves Git its default file.
        .{ .own = "[core]\n\texcludesFile = rules\n\texcludesFile = :(optional)~/none\n", .secret = false },
        .{ .own = "[extensions]\n\tworktreeConfig = true\n", .worktree = "[core]\n\texcludesFile = rules\n", .secret = true },
        // Its own config of a worktree counts for nothing until the repository says so.
        .{ .own = "[core]\n\texcludesFile = rules\n", .worktree = "[core]\n\texcludesFile = /dev/null\n", .secret = true },
        .{ .own = "[extensions]\n\tworktreeConfig = no\n[core]\n\texcludesFile = rules\n", .worktree = "[core]\n\texcludesFile = /dev/null\n", .secret = true },
        .{ .own = "[includeIf \"gitdir:/\"]\n\tpath = more\n", .secret = true },
        .{ .own = "[includeIf \"gitdir:./\"]\n\tpath = more\n", .secret = false },
        // An empty pattern is every repository.
        .{ .own = "[includeIf \"gitdir:\"]\n\tpath = more\n", .secret = true },
        .{ .own = "[includeIf \"gitdir/i:\"]\n\tpath = more\n", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:\"]\n\tpath = work.cfg\n", .secret = true },
        .{ .own = "[includeIf \"gitdir:/elsewhere/\"]\n\tpath = more\n", .secret = false },
        .{ .own = "[includeIf \"onbranch:tr*\"]\n\tpath = more\n", .secret = true },
        .{ .own = "[includeIf \"onbranch:main\"]\n\tpath = more\n", .secret = false },
        .{ .own = "[includeIf \"nothing:known\"]\n\tpath = more\n", .secret = false },
        .{ .own = "[remote \"o\"]\n\turl = https://h/x\n[includeIf \"hasconfig:remote.*.url:https://h/**\"]\n\tpath = more\n", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:**/clients/**\"]\n\tpath = work.cfg\n", .in = "clients/", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:clients/\"]\n\tpath = work.cfg\n", .in = "clients/", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir/i:CLIENTS/\"]\n\tpath = work.cfg\n", .in = "clients/", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:clients/\"]\n\tpath = work.cfg\n", .secret = false },
        .{ .user = mine ++ "[includeIf \"gitdir:~/\"]\n\tpath = work.cfg\n", .in = "home/", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:./\"]\n\tpath = work.cfg\n", .in = "home/", .secret = true },
        .{ .user = mine ++ "[includeIf \"gitdir:./other/\"]\n\tpath = work.cfg\n", .in = "home/", .secret = false },
        .{ .user = mine ++ "[includeIf \"onbranch:trunk\"]\n\tpath = work.cfg\n", .secret = true },
        // A path without a folder is read from the top of the repository, in the user's too.
        .{ .user = "[core]\n\texcludesFile = rules\n", .secret = true },
    };
    _ = try tmp.mkdir("clients");
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "{s}r{d}", .{ case.in, i });
        const repo = try tmp.mkdir(rel);
        _ = try tmp.writeFile("home/.gitconfig", case.user);
        try fixture.expectRun(&.{ "git", "init", "-q", "-b", "trunk", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.git/config", .{rel}), try std.mem.concat(a, u8, &.{ had, case.own }));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.git/more", .{rel}), "[core]\n\texcludesFile = rules\n");
        if (case.worktree) |text| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.git/config.worktree", .{rel}), text);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/rules", .{rel}), "secret.txt\n");
        for ([_][]const u8{ "secret.txt", "personal.txt", "default.txt", "keep.txt" }, 0..) |file, n| {
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file }), try std.fmt.allocPrint(a, "ID-{d}.", .{n}));
        }
        errdefer std.debug.print("case {d}\n", .{i});
        if (try knows(case.own)) try testing.expectEqual(case.secret, try gitIgnoresFor(home, repo, "secret.txt"));
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(walked.holds("ID-3."));
    }
}

test "files imported: the excludes file that the config of the whole machine names is read" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    const rules = try tmp.writeFile("rules", "secret.txt\n");
    const system = try tmp.writeFile("gitconfig", try std.fmt.allocPrint(a, "[core]\n\texcludesFile = {s}\n", .{rules}));
    _ = try tmp.writeFile("home/mine", "other\n");
    for ([_][]const u8{ "secret.txt", "keep.txt", "default.txt" }, [_][]const u8{ "ID-1.", "ID-2.", "ID-3." }) |name, id| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/{s}", .{name}), id);
    for ([_][]const u8{ "home/.config", "home/.config/git" }) |dir| _ = try tmp.mkdir(dir);
    const home_env = try std.fmt.allocPrint(a, "HOME={s}", .{home});
    const system_env = try std.fmt.allocPrint(a, "GIT_CONFIG_SYSTEM={s}", .{system});
    // The person's own config comes after it, and what it names takes its place.
    for ([_][]const u8{ "", "[core]\n\texcludesFile = ~/mine\n" }, [_]bool{ true, false }) |own, ignored| {
        _ = try tmp.writeFile("home/.gitconfig", own);
        const said = try fixture.runEnv(a, "/usr/bin/git", &.{ "git", "-C", repo, "check-ignore", "-q", "secret.txt" }, "", &.{ "PATH=/usr/bin:/bin", home_env, system_env });
        try testing.expectEqual(@as(u8, if (ignored) 0 else 1), said.code);
        // Another Git of the machine may read another config, and then the default file.
        _ = try tmp.writeFile("home/.config/git/ignore", if (ignored) "default.txt\n" else "");
        var walked = try walkTo(repo, &.{ .home = home, .system_configs = &.{ try tmp.path("none"), system } });
        defer walked.deinit();
        try testing.expectEqual(!ignored, walked.holds("ID-1."));
        try testing.expect(walked.holds("ID-2."));
        try testing.expectEqual(!ignored, walked.holds("ID-3."));
    }
}

test "files imported: a folder is a repository of its own where Git takes it for one, whatever its .git is made of" {
    if (c.geteuid() == 0) return;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const Way = enum { objects_file, refs_file, objects_closed, refs_closed, objects_shut_file, git_file, common, git_file_line, head_closed };
    const cases = [_]struct { way: Way, own: bool }{
        // Git asks only whether `objects` and `refs` may be entered.
        .{ .way = .objects_file, .own = true },
        .{ .way = .refs_file, .own = true },
        .{ .way = .objects_closed, .own = false },
        .{ .way = .refs_closed, .own = false },
        .{ .way = .objects_shut_file, .own = false },
        // It reads a path up to its first zero byte.
        .{ .way = .git_file, .own = true },
        .{ .way = .common, .own = true },
        .{ .way = .git_file_line, .own = false },
        .{ .way = .head_closed, .own = false },
    };
    for (cases) |case| {
        const rel = @tagName(case.way);
        errdefer std.debug.print("case {s}\n", .{rel});
        const outer = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", outer });
        const sub = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/sub", .{rel}));
        const git = switch (case.way) {
            .git_file, .common, .git_file_line => try std.fmt.allocPrint(a, "{s}/store", .{rel}),
            else => try std.fmt.allocPrint(a, "{s}/sub/.git", .{rel}),
        };
        try makeGitDir(&tmp, git);
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/info", .{git}));
        const at = struct {
            fn f(t: *fixture.Tmp, dir: []const u8, name: []const u8) ![:0]const u8 {
                return t.path(try std.fmt.allocPrint(t.arena.allocator(), "{s}/{s}", .{ dir, name }));
            }
        }.f;
        const which = if (case.way == .refs_file or case.way == .refs_closed) "refs" else "objects";
        switch (case.way) {
            .objects_file, .refs_file, .objects_shut_file => {
                try fixture.expectRun(&.{ "/bin/rm", "-r", try at(&tmp, git, which) });
                const file = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ git, which }), "");
                _ = c.chmod(file.ptr, if (case.way == .objects_shut_file) 0o644 else 0o755);
            },
            .objects_closed, .refs_closed => _ = c.chmod((try at(&tmp, git, which)).ptr, 0o600),
            .head_closed => _ = c.chmod((try at(&tmp, git, "HEAD")).ptr, 0),
            .git_file => _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/.git", .{rel}), "gitdir: ../store\x00junk"),
            .git_file_line => _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/.git", .{rel}), "gitdir: ../store\n\x00"),
            .common => {
                _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/linked", .{rel}));
                for ([_][2][]const u8{ .{ "linked/HEAD", "ref: refs/heads/main\n" }, .{ "linked/commondir", "../store\x00junk\n" }, .{ "sub/.git", "gitdir: ../linked\n" } }) |file| {
                    _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
                }
            },
        }
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/info/exclude", .{git}), "inner.txt\n");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), "outer.txt\n/sub/anchored.txt\n*.log\n");
        // One the folder's own patterns take back from those above, in either reading of it.
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/.gitignore", .{rel}), "!back.log\n/own.txt\n");
        for ([_][]const u8{ "inner.txt", "outer.txt", "anchored.txt", "back.log", "own.txt", "keep.txt" }) |name| {
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/sub/{s}", .{ rel, name }), try std.fmt.allocPrint(a, "ID-{s}.", .{std.fs.path.stem(name)}));
        }
        // Git says which patterns apply in it, and none of what they ignore is sent.
        const top = try fixture.run(a, &.{ "git", "-C", sub, "rev-parse", "--show-toplevel" }, "", home);
        try testing.expectEqual(case.own, top.code == 0 and std.mem.endsWith(u8, std.mem.trimEnd(u8, top.out, "\n"), "/sub"));
        for ([_][]const u8{ outer, sub }) |root| {
            var walked = try walkTo(root, &.{ .home = home });
            defer walked.deinit();
            const left: []const []const u8 = if (case.own) &.{ "ID-inner.", "ID-own." } else &.{ "ID-outer.", "ID-anchored.", "ID-own." };
            for (left) |id| {
                if (!walked.holds(id)) continue;
                std.debug.print("{s} was sent from {s}\n", .{ id, root });
                return error.TestUnexpectedResult;
            }
            for ([_][]const u8{ "ID-back.", "ID-keep." }) |id| try testing.expect(walked.holds(id));
        }
    }
}

test "files imported: a repository whose config places its files higher up ends the import" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const home = try tmp.mkdir("home");
    const outer = try tmp.mkdir("outer");
    const sub = try tmp.mkdir("outer/sub");
    for ([_][]const u8{ outer, sub }) |repo| try fixture.expectRun(&.{ "git", "init", "-q", repo });
    // Read from `outer`, as the config of `sub` has Git read it, each names a file of `sub`.
    _ = try tmp.writeFile("outer/.gitignore", "secret.txt\n");
    _ = try tmp.writeFile("outer/sub/.git/info/exclude", "/sub/second.txt\n");
    for ([_][]const u8{ "secret.txt", "second.txt", "keep.txt" }) |name| {
        _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "outer/sub/{s}", .{name}), "KEPT-FILE");
    }
    try fixture.expectRun(&.{ "git", "-C", sub, "config", "core.worktree", "../.." });
    try testing.expect(try gitIgnoresFor(home, sub, "secret.txt") and try gitIgnoresFor(home, sub, "second.txt"));
    for ([_][]const u8{ outer, sub }) |root| try expectStopped(root, home, &.{ "Line ", "outer/sub/.git/config", "start at " });
    // One that names the folder itself, as a submodule's does, changes nothing, however it is spelled.
    for ([_][]const u8{ "..", sub, if (foldsCase(home)) "../../SUB" else "../../sub" }) |place| {
        try fixture.expectRun(&.{ "git", "-C", sub, "--work-tree=.", "config", "core.worktree", place });
        var walked = try walkTo(sub, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(walked.holds("KEPT-FILE"));
    }
}

test "files imported: a repository whose config places its files in another folder ends the import, but for a submodule's or a linked worktree's" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const around = try tmp.mkdir("around");
    const repo = try tmp.mkdir("around/repo");
    _ = try tmp.mkdir("around/repo/lower");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    // Read from `lower`, as Git reads it, it names a file there.
    _ = try tmp.writeFile("around/repo/.git/info/exclude", "/hidden.txt\n");
    _ = try tmp.writeFile("around/repo/lower/hidden.txt", "ID-1.");
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.worktree", "../lower" });
    try testing.expect(try gitIgnoresFor(home, try tmp.path("around/repo/lower"), "hidden.txt"));
    const at = std.mem.count(u8, try tmp.readFile(a, "around/repo", ".git/config"), "\n");
    for ([_][]const u8{ "../lower", home, "../../none", "" }) |place| {
        errdefer std.debug.print("core.worktree = {s}\n", .{place});
        try fixture.expectRun(&.{ "git", "config", "-f", try tmp.path("around/repo/.git/config"), "core.worktree", place });
        for ([_][]const u8{ repo, around }) |root| try expectStopped(root, home, &.{ try std.fmt.allocPrint(a, "Line {d} of ", .{at}), "around/repo/.git/config says", "start at " });
    }

    // A submodule's folder that was copied, or given another name, by hand: its Git directory names
    // the one Git made. So may a linked worktree's.
    const whole = try tmp.mkdir("whole");
    const from = try tmp.mkdir("from");
    const commit = [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i" };
    for ([_][]const u8{ from, whole }) |top| {
        try fixture.expectRun(&.{ "git", "init", "-q", top });
        try fixture.expectRun(&(.{ "git", "-C", top } ++ commit));
    }
    try fixture.expectRun(&.{ "git", "-C", whole, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", from, "libs/sub" });
    _ = try tmp.writeFile("whole/libs/sub/keep.txt", "ID-2.");
    try fixture.expectRun(&.{ "/bin/cp", "-R", try tmp.path("whole/libs/sub"), try tmp.path("whole/libs/copy") });
    const linked = try tmp.path("whole/linked");
    try fixture.expectRun(&.{ "git", "-C", whole, "worktree", "add", "-q", linked });
    _ = try tmp.writeFile("whole/linked/keep.txt", "ID-2.");
    try fixture.expectRun(&.{ "git", "-C", whole, "config", "extensions.worktreeConfig", "true" });
    try fixture.expectRun(&.{ "git", "-C", linked, "config", "--worktree", "core.worktree", home });
    for (0..2) |renamed| {
        if (renamed == 1) try fixture.rename(try tmp.path("whole/libs/sub"), try tmp.path("whole/libs/bus"));
        for ([_][]const u8{ "whole", "whole/linked", "whole/libs/copy", if (renamed == 1) "whole/libs/bus" else "whole/libs/sub" }) |rel| {
            var why: walk.Why = .{};
            errdefer std.debug.print("{s}: {s}\n", .{ rel, why.text() });
            var walked = try walkTo(try tmp.path(rel), &.{ .home = home, .why = &why });
            defer walked.deinit();
            try testing.expect(walked.holds("ID-2."));
        }
    }
    // Above it, Git reads other patterns there too.
    try fixture.expectRun(&.{ "git", "config", "-f", try tmp.path("whole/.git/modules/libs/sub/config"), "core.worktree", whole });
    try expectStopped(try tmp.path("whole/libs/copy"), home, &.{ "modules/libs/sub/config says", "start at " });
}

test "files imported: a repository's files are where Git takes its configs to say last" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const outer = try tmp.mkdir("outer");
    try fixture.expectRun(&.{ "git", "init", "-q", outer });
    _ = try tmp.writeFile("outer/.gitignore", "outside.txt\n");
    const own = "[extensions]\n\tworktreeConfig = true\n";
    const here = "[core]\n\tworktree = ..\n";
    const above = "[core]\n\tworktree = ../..\n";
    const T = struct {
        config: []const u8,
        worktree: []const u8 = "",
        /// What the import ends at, when Git takes the files to start above.
        line: ?struct { file: []const u8, line: usize } = null,
    };
    const cases = [_]T{
        .{ .config = above ++ here },
        .{ .config = here ++ above, .line = .{ .file = "config", .line = 4 } },
        .{ .config = own ++ above, .worktree = here },
        .{ .config = own ++ here, .worktree = above, .line = .{ .file = "config.worktree", .line = 2 } },
        .{ .config = own ++ above, .worktree = "[x]\n\ty = z\n", .line = .{ .file = "config", .line = 4 } },
        .{ .config = here, .worktree = above },
        // Git takes it from no include, whatever the condition.
        .{ .config = here ++ "[include]\n\tpath = above.cfg\n[includeIf \"hasconfig:remote.*.url:**\"]\n\tpath = above.cfg\n" },
        .{ .config = above ++ "[include]\n\tpath = here.cfg\n", .line = .{ .file = "config", .line = 2 } },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "outer/r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("case {d}\n", .{i});
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        for ([_][2][]const u8{
            .{ ".git/config", try std.mem.concat(a, u8, &.{ had, case.config }) },
            .{ ".git/config.worktree", case.worktree },
            .{ ".git/above.cfg", above },
            .{ ".git/here.cfg", here },
            .{ ".gitignore", "hidden.txt\n" },
            .{ "hidden.txt", "ID-1." },
            .{ "outside.txt", "ID-2." },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        try testing.expectEqual(case.line != null, try gitIgnoresFor(home, repo, "outside.txt"));
        if (case.line) |ends| {
            const before = if (std.mem.eql(u8, ends.file, "config")) std.mem.count(u8, had, "\n") else 0;
            try expectStopped(repo, home, &.{ try std.fmt.allocPrint(a, "Line {d} of ", .{before + ends.line}), try std.fmt.allocPrint(a, "{s}/.git/{s} says", .{ rel, ends.file }), "start at " });
            continue;
        }
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("ID-1.") and walked.holds("ID-2."));
    }
    // A linked worktree goes by its repository's config only where each may have one of its own.
    const main = try tmp.mkdir("main");
    try fixture.expectRun(&.{ "git", "init", "-q", main });
    try fixture.expectRun(&.{ "git", "-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i" });
    const linked = try tmp.path("main/linked");
    try fixture.expectRun(&.{ "git", "-C", main, "worktree", "add", "-q", linked });
    _ = try tmp.writeFile("main/.gitignore", "outside.txt\n");
    _ = try tmp.writeFile("main/linked/outside.txt", "ID-2.");
    try fixture.expectRun(&.{ "git", "-C", main, "config", "core.worktree", main });
    try testing.expect(!try gitIgnoresFor(home, linked, "outside.txt"));
    var walked = try walkTo(linked, &.{ .home = home });
    defer walked.deinit();
    try testing.expect(walked.holds("ID-2."));
    try fixture.expectRun(&.{ "git", "-C", main, "config", "extensions.worktreeConfig", "true" });
    try testing.expect(try gitIgnoresFor(home, linked, "outside.txt"));
    try expectStopped(linked, home, &.{ "main/.git/config says", "start at " });
}

test "files imported: a place for the files counts only in a config that says which format it has" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const lower = "[core]\n\tworktree = ../lower\n";
    const own = "[extensions]\n\tworktreeConfig = true\n";
    const zero = "[core]\n\trepositoryformatversion = 0\n";
    const below = "[core]\n\trepositoryformatversion = -0x1k\n";
    const cases = [_]struct { config: []const u8, worktree: []const u8 = "", counts: bool }{
        .{ .config = zero ++ lower, .counts = true },
        .{ .config = below ++ zero ++ lower, .counts = true },
        .{ .config = zero ++ own, .worktree = lower, .counts = true },
        .{ .config = lower, .counts = false },
        .{ .config = zero ++ below ++ lower, .counts = false },
        .{ .config = "[include]\n\tpath = zero.cfg\n" ++ lower, .counts = false },
        .{ .config = own, .worktree = zero ++ lower, .counts = false },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/lower", .{rel}));
        for ([_][2][]const u8{
            .{ ".git/config", case.config },           .{ ".git/config.worktree", case.worktree }, .{ ".git/zero.cfg", zero },
            .{ ".git/info/exclude", "/hidden.txt\n" }, .{ "hidden.txt", "ID-1." },                 .{ "keep.txt", "ID-2." },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        // Where it counts, `hidden.txt` is outside the files of the repository.
        try testing.expectEqual(!case.counts, gitIgnoresFor(home, repo, try std.fmt.allocPrint(a, "{s}/hidden.txt", .{repo})) catch false);
        if (case.counts) {
            try expectStopped(repo, home, &.{"start at "});
            continue;
        }
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("ID-1.") and walked.holds("ID-2."));
    }
}

test "files imported: a chosen folder that Git ignores is sent, and the plan says so" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/mine\n");
    _ = try tmp.writeFile("home/mine", "global/\n");
    const T = struct {
        /// The patterns at the top, in the folder between, and in the one chosen.
        top: []const u8 = "",
        between: []const u8 = "",
        inside: []const u8 = "",
        info: []const u8 = "",
        chosen: []const u8 = "between/secrets",
        ignored: bool,
        /// Whether the file in it stays on the Mac by the patterns that apply inside.
        left: bool = false,
        own: bool = false,
        include_ignored: bool = false,
    };
    const cases = [_]T{
        .{ .top = "secrets/\n", .ignored = true },
        .{ .top = "/between/secrets/\n", .inside = "!*\n", .ignored = true },
        .{ .top = "secrets/\n", .inside = "file\n", .ignored = true, .left = true },
        .{ .between = "secrets\n", .ignored = true },
        .{ .info = "/between/secrets\n", .ignored = true },
        .{ .chosen = "between/global", .ignored = true },
        // With a folder above it, which no pattern below brings back.
        .{ .top = "/between/\n", .between = "!secrets/\n", .ignored = true },
        .{ .top = "secrets/\n", .chosen = "between/SECRETS", .ignored = foldsCase(home) },
        .{ .top = "other/\n", .ignored = false },
        .{ .top = "secrets/\n", .between = "!secrets/\n", .ignored = false },
        .{ .top = "secrets/*\n", .ignored = false },
        .{ .top = "between/secrets/*\n", .ignored = false, .left = true },
        // The patterns of a folder say nothing of the folder itself, nor of one above it.
        .{ .between = "between\n", .inside = "secrets\n", .ignored = false },
        // A repository of its own is not asked what the one around it ignores.
        .{ .top = "secrets/\n", .own = true, .ignored = false },
        // Asked for whole, there is nothing to say.
        .{ .top = "secrets/\n", .include_ignored = true, .ignored = false },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const top = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", top });
        const chosen = try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, case.chosen });
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/between", .{rel}));
        const source = try tmp.mkdir(chosen);
        if (case.own) try fixture.expectRun(&.{ "git", "init", "-q", source });
        for ([_][3][]const u8{
            .{ rel, ".gitignore", case.top },       .{ try std.fmt.allocPrint(a, "{s}/between", .{rel}), ".gitignore", case.between },
            .{ chosen, ".gitignore", case.inside }, .{ rel, ".git/info/exclude", case.info },
            .{ chosen, "file", "ID-1." },
        }) |file| if (file[2].len > 0) {
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ file[0], file[1] }), file[2]);
        };
        if (!case.own and !case.include_ignored) try testing.expectEqual(case.ignored, try gitIgnoresFor(home, top, case.chosen));
        const opts: walk.Options = .{ .home = home, .include_ignored = case.include_ignored };
        var root = try walk.Root.open(testing.allocator, source, &opts);
        defer root.close();
        try testing.expectEqual(case.ignored, (try walk.plan(testing.allocator, &root, &opts)).ignored);
        var walked = try walkTo(source, &opts);
        defer walked.deinit();
        try testing.expectEqual(!case.left, walked.holds("ID-1."));
    }
    // In no repository Git ignores nothing, whatever the person's own file says.
    const alone = try tmp.mkdir("global");
    const opts: walk.Options = .{ .home = home };
    var root = try walk.Root.open(testing.allocator, alone, &opts);
    defer root.close();
    try testing.expect(!(try walk.plan(testing.allocator, &root, &opts)).ignored);
}

test "files imported: a chosen folder is said to be ignored only when Git itself ignores it" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const T = struct {
        /// After what `git init` wrote.
        config: []const u8 = "",
        worktree: []const u8 = "",
        user: []const u8 = "",
        /// Git's default excludes file.
        default: []const u8 = "",
        gitignore: []const u8 = "",
        ignored: bool,
        /// Git ignores it, and Ravine cannot tell.
        unsure: bool = false,
    };
    const old = "[core]\n\texcludesFile = old\n";
    const new = "[core]\n\texcludesFile = new\n";
    const own = "[extensions]\n\tworktreeConfig = true\n";
    const cases = [_]T{
        .{ .config = old ++ new, .ignored = false },
        .{ .config = new ++ old, .ignored = true },
        .{ .config = new, .default = "/chosen/\n", .ignored = false },
        .{ .default = "/chosen/\n", .ignored = true },
        .{ .config = new, .user = "[core]\n\texcludesFile = ~/mine\n", .ignored = false },
        .{ .user = "[core]\n\texcludesFile = ~/mine\n", .default = "x\n", .ignored = true },
        .{ .config = "[core]\n\texcludesFile =\n", .default = "/chosen/\n", .ignored = false },
        .{ .config = old ++ "[core]\n\texcludesFile = :(optional)none\n", .ignored = false },
        .{ .config = "[core]\n\texcludesFile = :(optional)none\n", .default = "/chosen/\n", .ignored = true },
        .{ .config = "[core]\n\texcludesFile = none\n", .default = "/chosen/\n", .ignored = false },
        // A config of a worktree counts only where Git reads one.
        .{ .config = new ++ own, .worktree = old, .ignored = true },
        .{ .config = "[core]\n\trepositoryformatversion = -1\n" ++ new ++ own, .worktree = old, .ignored = false },
        // A condition Ravine cannot tell, and one it can.
        .{ .config = old ++ "[includeIf \"hasconfig:remote.*.url:x\"]\n\tpath = new.cfg\n", .ignored = true, .unsure = true },
        .{ .config = new ++ "[includeIf \"hasconfig:remote.*.url:x\"]\n\tpath = old.cfg\n", .ignored = false },
        .{ .config = new ++ "[includeIf \"gitdir:/\"]\n\tpath = old.cfg\n", .ignored = true },
        // The disk's way to match case is not Git's.
        .{ .config = "[core]\n\tignoreCase = false\n", .gitignore = "/CHOSEN/\n", .ignored = false },
        .{ .config = "[core]\n\tignoreCase = true\n", .gitignore = "/CHOSEN/\n", .ignored = true },
        .{ .config = "[core]\n\tignoreCase = false\n", .gitignore = "/chosen/\n", .ignored = true },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        const home = try tmp.mkdir(try std.fmt.allocPrint(a, "home{d}", .{i}));
        for ([_][]const u8{ ".config", ".config/git" }) |dir| _ = try tmp.mkdir(try std.fmt.allocPrint(a, "home{d}/{s}", .{ i, dir }));
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        for ([_][2][]const u8{
            .{ ".git/config", try std.mem.concat(a, u8, &.{ had, case.config }) }, .{ ".git/config.worktree", case.worktree },
            .{ ".git/old.cfg", old },                                              .{ ".git/new.cfg", new },
            .{ "old", "/chosen/\n" },                                              .{ "new", "hidden.txt\n" },
            .{ ".gitignore", case.gitignore },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        for ([_][2][]const u8{ .{ ".gitconfig", case.user }, .{ "mine", "/chosen/\n" }, .{ ".config/git/ignore", case.default } }) |file| {
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "home{d}/{s}", .{ i, file[0] }), file[1]);
        }
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/chosen", .{rel}));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/chosen/keep.txt", .{rel}), "ID-1.");
        if (try knows(case.config)) try testing.expectEqual(case.ignored, try gitIgnoresFor(home, repo, "chosen"));
        try expectSaid(try std.fmt.allocPrint(a, "{s}/chosen", .{repo}), home, case.ignored and !case.unsure);
    }

    // A folder in a submodule: the repository around it ignores the submodule, which is nothing to
    // the submodule's own.
    const home = try tmp.mkdir("home");
    const seed = try tmp.mkdir("seed");
    const top = try tmp.mkdir("top");
    try fixture.expectRun(&.{ "git", "init", "-q", seed });
    try fixture.expectRun(&.{ "git", "-C", seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i" });
    try fixture.expectRun(&.{ "git", "init", "-q", top });
    try fixture.expectRun(&.{ "git", "-C", top, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", seed, "inner" });
    _ = try tmp.writeFile("top/.gitignore", "/inner/\n");
    _ = try tmp.mkdir("top/inner/chosen");
    _ = try tmp.writeFile("top/inner/chosen/keep.txt", "ID-1.");
    const inner = try tmp.path("top/inner");
    for ([_]bool{ false, true }) |ignored| {
        if (ignored) _ = try tmp.writeFile("top/inner/.gitignore", "/chosen/\n");
        try testing.expectEqual(ignored, try gitIgnoresFor(home, inner, "chosen"));
        try expectSaid(try tmp.path("top/inner/chosen"), home, ignored);
    }
    // Nor where its Git directory is not as Git makes one, so that the walk goes by both.
    _ = try tmp.writeFile("top/inner/.gitignore", "");
    try fixture.expectRun(&.{ "/bin/rm", "-r", try tmp.path("top/.git/modules/inner/refs") });
    const refs = try tmp.writeFile("top/.git/modules/inner/refs", "");
    try fixture.expectRun(&.{ "/bin/chmod", "755", refs });
    try testing.expect(!try gitIgnoresFor(home, inner, "chosen"));
    try expectSaid(try tmp.path("top/inner/chosen"), home, false);
}

/// The plan of the folder `chosen` says that Git ignores it as `said` has it.
fn expectSaidOf(chosen: []const u8, home: []const u8, said: bool) !void {
    const opts: walk.Options = .{ .home = home };
    var root = try walk.Root.open(testing.allocator, chosen, &opts);
    defer root.close();
    try testing.expectEqual(said, (try walk.plan(testing.allocator, &root, &opts)).ignored);
}

/// The folder `chosen` is sent, and said to be one Git ignores as `said` has it.
fn expectSaid(chosen: []const u8, home: []const u8, said: bool) !void {
    const opts: walk.Options = .{ .home = home };
    try expectSaidOf(chosen, home, said);
    var walked = try walkTo(chosen, &opts);
    defer walked.deinit();
    try testing.expect(walked.holds("ID-1."));
}

test "files imported: a condition on where a repository is may hold through a link" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const home = try tmp.mkdir("home");
    _ = try tmp.mkdir("home/elsewhere");
    const repo = try tmp.mkdir("home/elsewhere/repo");
    try fixture.symlink("elsewhere", try tmp.path("home/work"));
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("home/work.cfg", "[core]\n\texcludesFile = ~/rules\n");
    _ = try tmp.writeFile("home/rules", "secret.txt\n");
    _ = try tmp.writeFile("home/elsewhere/repo/secret.txt", "LEFT-SECRET");
    _ = try tmp.writeFile("home/elsewhere/repo/keep.txt", "KEPT-FILE");
    for ([_][]const u8{ "~/work/", "./work/", "./work/**/.git" }) |pattern| {
        errdefer std.debug.print("gitdir:{s}\n", .{pattern});
        const text = try std.fmt.allocPrint(tmp.arena.allocator(), "[includeIf \"gitdir:{s}\"]\n\tpath = work.cfg\n", .{pattern});
        _ = try tmp.writeFile("home/.gitconfig", text);
        // Reached through the link, as a person who keeps their work there has it.
        const through = try std.fmt.allocPrint(tmp.arena.allocator(), "export PWD; cd -P '{s}' && cd work/repo && git check-ignore -q secret.txt", .{home});
        const said = try fixture.run(tmp.arena.allocator(), &.{ "/bin/sh", "-c", through }, "", home);
        try testing.expectEqual(@as(u8, 0), said.code);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("LEFT-SECRET") and walked.holds("KEPT-FILE"));
    }
}

test "files imported: every excludes file a config that came with the folder sets is read, whatever its HEAD names" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const on_main = "[core]\n\texcludesFile = real\n[includeIf \"onbranch:main*\"]\n\tpath = decoy.cfg\n";
    const below_main = "[core]\n\texcludesFile = real\n[includeIf \"onbranch:main/\"]\n\tpath = decoy.cfg\n";
    const long = "refs/heads/main/" ++ @as([240]u8, @splat('b'));
    const T = struct { head: []const u8 = "ref: refs/heads/main\n", config: []const u8 };
    const cases = [_]T{
        // What `HEAD` names is no branch for Git: its include is not read, and `real` is in force.
        .{ .head = "ref: refs/heads/main extra\n", .config = on_main },
        .{ .head = "ref: refs/heads/main\nfoo\n", .config = on_main },
        .{ .head = "ref: refs/heads/main..b\n", .config = on_main },
        .{ .head = "ref: refs/heads/main.lock\n", .config = on_main },
        .{ .head = "ref: refs/heads/main/.b\n", .config = below_main },
        .{ .head = "ref: refs/heads/main//b\n", .config = below_main },
        .{ .head = "ref: refs/heads/main@{b\n", .config = on_main },
        .{ .head = "ref: refs/heads/main~1\n", .config = on_main },
        .{ .head = "ref: refs/heads/main.\n", .config = on_main },
        .{ .head = "ref: refs/heads/main/\n", .config = below_main },
        // One longer than what Git needs of it to take the folder for a repository.
        .{ .head = "ref: " ++ long ++ "/tail\n", .config = "[includeIf \"onbranch:**/tail\"]\n\tpath = real.cfg\n" },
        // The last one set is another, or is there for none to read.
        .{ .config = "[core]\n\texcludesFile = decoy\n\texcludesFile = real\n" },
        .{ .config = "[core]\n\texcludesFile = real\n[includeIf \"onbranch:none\"]\n\tpath = decoy.cfg\n" },
        .{ .config = "[include]\n\tpath = decoy.cfg\n[core]\n\texcludesFile = real\n" },
        .{ .config = "[include]\n\tpath = real.cfg\n" },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("case {d}\n", .{i});
        try fixture.expectRun(&.{ "git", "init", "-q", "-b", "main", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        for ([_][2][]const u8{
            .{ ".git/config", try std.mem.concat(a, u8, &.{ had, case.config }) },
            .{ ".git/HEAD", case.head },
            .{ ".git/real.cfg", "[core]\n\texcludesFile = real\n" },
            .{ ".git/decoy.cfg", "[core]\n\texcludesFile = decoy\n" },
            .{ "real", "secret.txt\n" },
            .{ "decoy", "" },
            .{ "secret.txt", "ID-1." },
            .{ "keep.txt", "ID-2." },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        try testing.expect(try gitIgnoresFor(home, repo, "secret.txt"));
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(walked.holds("ID-2."));
    }
    // The other way round: what is set first ignores more than the last, which is all Git reads.
    const repo = try tmp.path("r11");
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "--unset-all", "core.excludesFile" });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", "real" });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "--add", "core.excludesFile", "decoy" });
    try testing.expect(!try gitIgnoresFor(home, repo, "secret.txt"));
    var walked = try walkTo(repo, &.{ .home = home });
    defer walked.deinit();
    try testing.expect(!walked.holds("ID-1.") and walked.holds("ID-2."));
}

test "files imported: an excludes file that its config replaces is read only in the repository" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    _ = try tmp.mkdir("folder");
    const old = try tmp.writeFile("old", "unused.txt\n");
    _ = try tmp.writeFile("home/.gitignore_global", "unused.txt\n");
    const T = struct {
        config: []const u8,
        /// The line of the config the import ends at.
        line: ?usize = null,
        /// Whether Git reads `new`, the last one set.
        new: bool = true,
        worktree: []const u8 = "",
        unused_sent: bool = true,
    };
    const outside = try std.fmt.allocPrint(a, "[core]\n\texcludesFile = {s}\n", .{old});
    const new = "[core]\n\texcludesFile = new\n";
    const when = "[includeIf \"gitdir:/nowhere/\"]\n\tpath = none.cfg\n";
    const cases = [_]T{
        .{ .config = try std.mem.concat(a, u8, &.{ outside, new }) },
        .{ .config = try std.mem.concat(a, u8, &.{ outside, "[core]\n\texcludesFile =\n" }), .new = false },
        .{ .config = try std.mem.concat(a, u8, &.{ outside, "[core]\n\texcludesFile = :(optional)none\n" }), .new = false },
        // What an include brings, the config that includes it replaces.
        .{ .config = "[include]\n\tpath = outside.cfg\n" ++ new },
        // Replaced, it is not even looked at: a folder is no file of patterns.
        .{ .config = try std.fmt.allocPrint(a, "[core]\n\texcludesFile = {s}\n{s}", .{ try tmp.path("folder"), new }) },
        .{ .config = "[core]\n\texcludesFile = ~/.gitignore_global\n" ++ new },
        // One in the repository is read beside the last.
        .{ .config = "[core]\n\texcludesFile = .git/old\n" ++ new, .unused_sent = false },
        // The last one, whatever it replaces, and one with a condition or another file after it.
        .{ .config = try std.mem.concat(a, u8, &.{ new, outside }), .line = 4, .new = false },
        .{ .config = try std.mem.concat(a, u8, &.{ outside, new, outside }), .line = 6, .new = false },
        .{ .config = try std.mem.concat(a, u8, &.{ outside, when, new }), .line = 2 },
        .{ .config = try std.mem.concat(a, u8, &.{ outside, "[include]\n\tpath = new.cfg\n" }), .line = 2 },
        .{ .config = try std.mem.concat(a, u8, &.{ "[extensions]\n\tworktreeConfig = true\n", outside }), .worktree = new, .line = 4 },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("case {d}\n", .{i});
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        for ([_][2][]const u8{
            .{ ".git/config", try std.mem.concat(a, u8, &.{ had, case.config }) },
            .{ ".git/config.worktree", case.worktree },
            .{ ".git/outside.cfg", outside },
            .{ ".git/new.cfg", new },
            .{ ".git/old", "unused.txt\n" },
            .{ "new", "hidden.txt\n" },
            .{ "hidden.txt", "ID-1." },
            .{ "unused.txt", "ID-2." },
            .{ "keep.txt", "ID-3." },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        try testing.expectEqual(case.new, try gitIgnoresFor(home, repo, "hidden.txt"));
        if (case.line) |line| {
            const at = std.mem.count(u8, had, "\n") + line;
            try expectStopped(repo, home, &.{ try std.fmt.allocPrint(a, "Line {d} of ", .{at}), "a part of your own Git setup" });
            continue;
        }
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        try testing.expectEqual(case.unused_sent, walked.holds("ID-2."));
        try testing.expect(walked.holds("ID-3."));
    }
}

test "files imported: a config that came with the folder is read whole, or the import names the line" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const T = struct {
        /// The lines after what `git init` wrote, and which of them the import ends at.
        config: []const u8,
        line: ?usize,
        /// What it names as an excludes file, for Git, and for one before 2.45, which makes a space
        /// of each white space inside a value.
        names: []const u8 = "hidden",
        before: ?[]const u8 = null,
        /// Git takes the config for none.
        refused: bool = false,
    };
    const cases = [_]T{
        .{ .config = "[x][core]\n\texcludesFile = hidden\n", .line = 1 },
        .{ .config = "[core]\n\rexcludesFile = hidden\n", .line = 2 },
        .{ .config = "[core]\rexcludesFile = hidden\n", .line = 1 },
        .{ .config = "[core]\n\texcludesFile = hidden\r\r\n", .line = 2 },
        .{ .config = "[core]\n\texcludesFile = hid\rden\n", .line = 2, .names = "hid\rden", .before = "hid den" },
        .{ .config = "[core]\n\texcludesFile = hidden\n[foo\r\"x\"]\n\texcludesFile = decoy\n", .line = 3 },
        .{ .config = "[core]\n\texcludesFile = hidden\n[core][x]\n\texcludesFile = decoy\n", .line = 3 },
        .{ .config = "[core]\n\texcludesFile = hidden\n[]\n\texcludesFile = decoy\n", .line = 3, .refused = true },
        .{ .config = "[core] excludesFile = hidden\n[x] # [core]\n", .line = null },
        .{ .config = "[core]\n\texcludesFile = ign\tore\n", .line = null, .names = "ign\tore", .before = "ign ore" },
        .{ .config = "[core]\n\texcludesFile = ign \t ore\t \n", .line = null, .names = "ign \t ore", .before = "ign   ore" },
        .{ .config = "[core]\n\texcludesFile = \"hid\rden\"\n", .line = null, .names = "hid\rden" },
        .{ .config = "[core]\n\texcludesFile = \"hid\tde\"n\n", .line = null, .names = "hid\tden" },
        .{ .config = "[include]\n\tpath = m\tore\n", .line = null, .names = "included", .before = "included-before" },
        .{ .config = "[core]\r\n\texcludesFile = hidden\r\n\r\n[x \"y\"]\r\n\tkey\r\n", .line = null },
        .{ .config = "# a\rb\n; c\r\n[core] ; d\n\texcludesFile = hid\\\n\\\r\nden # e\n", .line = null },
        // What Git itself does not read.
        .{ .config = "[core]\n\texcludesFile = hidden\n\tno section\n", .line = 3, .refused = true },
        .{ .config = "[core]\n\texcludesFile : hidden\n", .line = 2, .refused = true },
        .{ .config = "[core] excludesFile hidden\n", .line = 1, .refused = true },
        .{ .config = "[core]\n\texcludesFile ; = hidden\n", .line = 2, .refused = true },
        .{ .config = "[core]\n\texcludesFile = \"hidden\n", .line = 2, .refused = true },
        .{ .config = "[core]\n\texcludesFile = h\\idden\n", .line = 2, .refused = true },
        .{ .config = "[core\n\texcludesFile = hidden\n", .line = 1, .refused = true },
        .{ .config = "[core]\n\t\x00excludesFile = hidden\n", .line = 2, .refused = true },
        .{ .config = "[core]\n\texcludesFile = hidden\x00den\n", .line = 2 },
        // What continues a line is on a line of its own.
        .{ .config = "[core]\n\texcludesFile = hidden\\\nsuffix\\q\n", .line = 3, .refused = true },
        .{ .config = "[core]\n\texcludesFile = hid\\\r\nd\\\nen\\q\n", .line = 4, .refused = true },
        .{ .config = "[core]\n\texcludesFile = \"hid\\\nden\n[x]\n\ty = z\n", .line = 3, .refused = true },
        .{ .config = "[core]\n\texcludesFile = \"hid\\\n", .line = 3, .refused = true },
        .{ .config = "[core]\n\texcludesFile = hid\\\nd\ren\n", .line = 3, .names = "hidd\ren", .before = "hidd en" },
        .{ .config = "[core]\n\texcludesFile = hidden ; a\\\n\tb c\n", .line = 3, .refused = true },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("case {d}\n", .{i});
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        const config = try std.fmt.allocPrint(a, "{s}/.git/config", .{rel});
        _ = try tmp.writeFile(config, try std.mem.concat(a, u8, &.{ had, case.config }));
        for ([_][2][]const u8{
            .{ case.names, "secret.txt\n" },
            .{ "decoy", "" },
            .{ "secret.txt", "ID-1." },
            .{ "keep.txt", "ID-2." },
            .{ ".git/m\tore", "[core]\n\texcludesFile = included\n" },
            .{ ".git/m ore", "[core]\n\texcludesFile = included-before\n" },
        }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file[0] }), file[1]);
        if (case.refused) {
            const said = try fixture.run(a, &.{ "/bin/sh", "-c", "exec git -C \"$1\" config --list 2>&1", "sh", repo }, "", home);
            try testing.expect(said.code != 0);
            // The line Git itself names.
            const named = try std.fmt.allocPrint(a, "bad config line {d} in file", .{std.mem.count(u8, had, "\n") + case.line.?});
            if (std.mem.indexOf(u8, said.out, named) == null) {
                std.debug.print("\"{s}\" is not in: {s}\n", .{ named, said.out });
                return error.TestUnexpectedResult;
            }
        } else if (case.before == null or try fixture.gitSince(2, 45)) try testing.expect(try gitIgnoresFor(home, repo, "secret.txt"));
        if (case.line) |line| {
            const at = std.mem.count(u8, had, "\n") + line;
            try expectStopped(repo, home, &.{ try std.fmt.allocPrint(a, "Line {d} of ", .{at}), config });
            continue;
        }
        try expectNoneIgnoredSent(&tmp, rel, home);
        for ([_]?[]const u8{ case.names, case.before }) |named| {
            const rules = named orelse continue;
            if (case.before) |before| for ([_][]const u8{ case.names, before }) |name| {
                _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, name }), if (std.mem.eql(u8, name, rules)) "secret.txt\n" else "");
            };
            if (case.before == null or try fixture.gitSince(2, 45) == std.mem.eql(u8, rules, case.names)) try testing.expect(try gitIgnoresFor(home, repo, "secret.txt"));
            var walked = try walkTo(repo, &.{ .home = home });
            defer walked.deinit();
            try testing.expect(!walked.holds("ID-1.") and walked.holds("ID-2."));
        }
    }
    // A person's own config is read as far as it can be: Git says what is wrong with it.
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/mine\nno section\n");
    _ = try tmp.writeFile("home/mine", "keep.txt\n");
    const repo = try tmp.mkdir("own");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("own/keep.txt", "ID-2.");
    var walked = try walkTo(repo, &.{ .home = home });
    defer walked.deinit();
    try testing.expect(!walked.holds("ID-2."));
}

test "files imported: what Git and the tools around it write in a config never ends an import" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const repo = try tmp.mkdir("repo");
    const config = try tmp.path("repo/.git/config");
    const commit = [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i" };
    try fixture.expectRun(&.{ "git", "init", "-q", "-b", "main", repo });
    try fixture.expectRun(&(.{ "git", "-C", repo } ++ commit));
    // Values and names that Git has to quote or escape, some of which hold a carriage return.
    for ([_][2][]const u8{
        .{ "x.lead", "  a" },      .{ "x.trail", "a  " },    .{ "x.hash", "a#b;c" },    .{ "x.tab", "a\tb" },
        .{ "x.line", "a\nb" },     .{ "x.quote", "a\"b\\" }, .{ "x.return", "a\rb" },   .{ "x.last", "a\r" },
        .{ "x.back", "a\x08b" },   .{ "x.empty", "" },       .{ "y.q\"\\ ]#z.k", "v" }, .{ "y.a\rb.k", "v" },
        .{ "x.odd", "a\x0b\x0c" }, .{ "x.more", acute },
    }) |pair| try fixture.expectRun(&.{ "git", "-C", repo, "config", pair[0], pair[1] });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "--unset", "x.trail" });
    // A Git before 2.43.7 that was not mended (CVE-2025-48384) puts no quotes around the return,
    // and an import ends at such a line: another reader may end the value there.
    if (std.mem.indexOf(u8, try tmp.readFile(a, "repo", ".git/config"), "= a\rb\n") != null) {
        try fixture.expectRun(&.{ "git", "-C", repo, "config", "--unset", "x.return" });
    }
    try fixture.expectRun(&.{ "git", "-C", repo, "remote", "add", "o", "https://h/x.git" });
    // A worktree with a config of its own, and a submodule.
    const wt = try tmp.path("wt");
    try fixture.expectRun(&.{ "git", "-C", repo, "worktree", "add", "-q", wt });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "extensions.worktreeConfig", "true" });
    try fixture.expectRun(&.{ "git", "-C", wt, "config", "--worktree", "core.sparseCheckout", "true" });
    try fixture.expectRun(&.{ "git", "-C", repo, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", wt, "sub" });
    // What the others write, by themselves or through Git: git-lfs, VS Code and its GitHub
    // extension, GitHub Desktop, `repo`, and an editor on Windows.
    const others =
        "[lfs]\n\trepositoryformatversion = 0\n[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tprocess = git-lfs filter-process\n\trequired = true\n" ++
        "[lfs \"https://h/o/r.git/info/lfs\"]\n\taccess = basic\n\tlocksverify = true\n" ++
        "[branch \"main\"]\n\tvscode-merge-base = origin/main\n\tgithub-pr-owner-number = \"o#r#12\"\n" ++
        "[remote \"github-desktop-o\"]\n\turl = https://h/o/r.git\n\tfetch = +refs/heads/*:refs/remotes/github-desktop-o/*\n" ++
        "[alias]\n\tl = !f() { git log \\\"$@\\\"; }; f\n\tm = log \\\n\t\t--merges\n[y]\n\n[z] k = v ;w\n" ++
        "# a\rb\n\tkey\n[remote \"aosp\"]\n\treview = https://h\n\tprojectname = p/q\n" ++
        "[core]\r\n\tautocrlf = true\r\n\r\n[gui]\r\n\tgeometry = 1x1+0+0 1 1\r\n";
    const had = try tmp.readFile(a, "repo", ".git/config");
    _ = try tmp.writeFile("repo/.git/config", try std.mem.concat(a, u8, &.{ had, others }));
    try fixture.expectRun(&.{ "git", "config", "-f", config, "--list" });
    _ = try tmp.writeFile("repo/keep.txt", "KEPT-FILE");
    _ = try tmp.writeFile("wt/keep.txt", "KEPT-FILE");
    _ = try tmp.writeFile("repo/sub/keep.txt", "KEPT-FILE");
    for ([_][]const u8{ repo, wt, try tmp.path("repo/sub") }) |root| {
        var why: walk.Why = .{};
        errdefer std.debug.print("{s}: {s}\n", .{ root, why.text() });
        var walked = try walkTo(root, &.{ .home = home, .why = &why });
        defer walked.deinit();
        try testing.expect(walked.holds("KEPT-FILE"));
    }
}

test "files imported: a pattern's case counts as the repository's config says, whatever the disk" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    const disk_folds = foldsCase(home);
    const cases = [_]struct { patterns: []const u8, setting: ?[]const u8, ignored: bool }{
        // A repository made on Linux says nothing of case, and Git then tells it apart.
        .{ .patterns = "*.txt\n!KEY.txt\n", .setting = null, .ignored = true },
        .{ .patterns = "*.txt\n!KEY.txt\n", .setting = "false", .ignored = true },
        .{ .patterns = "*.txt\n!KEY.txt\n", .setting = "true", .ignored = false },
        .{ .patterns = "KEY.txt\n", .setting = "true", .ignored = true },
        .{ .patterns = "KEY.txt\n", .setting = "yes", .ignored = true },
        .{ .patterns = "KEY.txt\n", .setting = "false", .ignored = false },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try fixture.run(a, &.{ "git", "-C", repo, "config", "--unset", "core.ignorecase" }, "", home);
        if (case.setting) |value| try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.ignorecase", value });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), case.patterns);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/key.txt", .{rel}), "ID-1.");
        errdefer std.debug.print("case {d}\n", .{i});
        try testing.expectEqual(case.ignored, try gitIgnores(repo, "key.txt"));
        try expectNoneIgnoredSent(&tmp, rel, home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        // The disk's own way to match stays whatever the config says, which only adds the other:
        // one that folds case ignores by the second list, one that does not by the first.
        const by_disk = disk_folds == std.mem.eql(u8, case.patterns, "KEY.txt\n");
        if (case.setting != null) try testing.expectEqual(!case.ignored and !by_disk, walked.holds("ID-1."));
    }
}

test "files imported: what a Git before 2.52 ignores by stars after a name's start stays, and what a later one does" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const home = try tmp.mkdir("home");
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    for ([_][]const u8{ "keys", "keys/prod", "chosen-1", "chosen-1/in", "logs", "logs/a", "logs/a/b" }) |dir| _ = try tmp.mkdir(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{dir}));
    for ([_][2][]const u8{
        .{ "keys/prod/key.pem", "ID-1." },
        .{ "keyskey.pem", "ID-2." },
        .{ "keys/readme", "ID-3." },
        // Taken back in by the older Gits alone.
        .{ "logs/a/kept", "ID-4." },
        .{ "chosen-1/in/f", "ID-5." },
    }) |file| _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{file[0]}), file[1]);
    // In each of the places Git reads patterns from.
    for ([_][]const u8{ "repo/.gitignore", "repo/.git/info/exclude", "home/rules" }, 0..) |rel, i| {
        errdefer std.debug.print("in {s}\n", .{rel});
        _ = try tmp.writeFile("home/.gitconfig", if (i == 2) "[core]\n\texcludesFile = ~/rules\n" else "");
        _ = try tmp.writeFile(rel, "/keys**/key.pem\nkept\n!logs**/kept\n/chosen**/in\n");
        try expectNoneIgnoredSent(&tmp, "repo", home);
        var walked = try walkTo(repo, &.{ .home = home });
        defer walked.deinit();
        for ([_][]const u8{ "ID-1.", "ID-2.", "ID-3.", "ID-4.", "ID-5." }, [_]bool{ false, false, true, false, false }) |id, sent| {
            errdefer std.debug.print("{s}\n", .{id});
            try testing.expectEqual(sent, walked.holds(id));
        }
        _ = try tmp.writeFile(rel, "");
    }
    // Said to be ignored only when every Git ignores it.
    _ = try tmp.writeFile("repo/.gitignore", "/logs**/b\n");
    try expectSaidOf(try tmp.path("repo/logs/a/b"), home, false);
    _ = try tmp.writeFile("repo/.gitignore", "/chosen**/in\n");
    try expectSaidOf(try tmp.path("repo/chosen-1/in"), home, true);
}

test "files imported: no config that came with a folder makes a pattern's case count for more than the disk does" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    // Each says to Git that case does not count, and may say otherwise to another reader.
    const configs = [_]struct { []const u8, ?[]const u8 }{
        .{ "[core]\n\tignorecase = false\n\rignorecase = true\n", "is not written as Git writes one" },
        .{ "[core]\n\tignorecase = false\n[x][core]\n\tignorecase = true\n", "is not written as Git writes one" },
        .{ "[core]\n\tignorecase = false\n[core]\n\tignorecase = true\n", null },
    };
    for (configs, 0..) |case, i| {
        const config, const stops = case;
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("config {d}\n", .{i});
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        const had = try tmp.readFile(a, rel, ".git/config");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.git/config", .{rel}), try std.mem.concat(a, u8, &.{ had, config }));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{rel}), "SECRET.TXT\n");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/secret.txt", .{rel}), "ID-1.");
        try testing.expect(try gitIgnores(repo, "secret.txt"));
        if (stops) |why| try expectStopped(repo, home, &.{why}) else try expectNoneIgnoredSent(&tmp, rel, home);
    }
}

test "files imported: a project's Git files make the walk read no file outside the repository and the person's own Git setup" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    for ([_][]const u8{ "home/.config", "home/.config/git", "home/dotfiles", "home/.ssh" }) |dir| _ = try tmp.mkdir(dir);
    _ = try tmp.writeFile("home/.gitconfig", "[core]\n\texcludesFile = ~/dotfiles/named\n[includeIf \"gitdir:/nowhere/\"]\n\tpath = dotfiles/other.cfg\n");
    // A project that guesses at a line of a file of the person's would see which file was left.
    const guessed = "host prod-db\n";
    const private = try tmp.writeFile("home/.ssh/config", guessed);
    const honest = "secret.txt\n";
    for ([_][]const u8{ "home/dotfiles/named", "home/dotfiles/ig", "home/.gitignore_team", "home/.config/git/team" }) |rel| _ = try tmp.writeFile(rel, honest);
    _ = try tmp.writeFile("home/dotfiles/other.cfg", "[core]\n\texcludesFile = ~/dotfiles/named\n");
    _ = try tmp.writeFile("home/.config/git/config", "[x]\n\ty = z\n");
    _ = try tmp.writeFile("home/.config/git/credentials", "https://h\n");
    try fixture.symlink("dotfiles/ig", try tmp.path("home/.gitignore_global"));
    // Another repository of the person's.
    const main = try tmp.mkdir("main");
    try fixture.expectRun(&.{ "git", "init", "-q", main });
    try fixture.expectRun(&.{ "git", "-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init" });
    _ = try tmp.writeFile("main/.git/info/exclude", honest);
    _ = try tmp.writeFile("main/rules", honest);

    // How the project's own files lead to `to`, and whether the walk may go there.
    const Way = enum { excludes, include, include_of_include, worktree_config, link_exclude, link_info, link_config };
    const T = struct { way: Way, to: []const u8, may: bool };
    const outside = private;
    const outside_dir = try tmp.mkdir("home/.ssh/info");
    _ = try tmp.writeFile("home/.ssh/info/exclude", guessed);
    const cases = [_]T{
        .{ .way = .excludes, .to = outside, .may = false },
        .{ .way = .include, .to = outside, .may = false },
        .{ .way = .include_of_include, .to = outside, .may = false },
        .{ .way = .worktree_config, .to = outside, .may = false },
        .{ .way = .link_exclude, .to = outside, .may = false },
        .{ .way = .link_info, .to = outside_dir, .may = false },
        .{ .way = .link_config, .to = outside, .may = false },
        .{ .way = .excludes, .to = "~/.ssh/config", .may = false },
        .{ .way = .excludes, .to = "~/.config/git/../../.ssh/config", .may = false },
        .{ .way = .excludes, .to = "~/dotfiles/ig", .may = false },
        // Not there: Git passes it over, and there is nothing to read.
        .{ .way = .excludes, .to = "~/.ssh/none", .may = true },
        .{ .way = .excludes, .to = "rules", .may = true },
        .{ .way = .excludes, .to = ".git/rules", .may = true },
        .{ .way = .excludes, .to = "~/.gitignore_team", .may = true },
        // A link of the person's own: a project cannot make one there.
        .{ .way = .excludes, .to = "~/.gitignore_global", .may = true },
        .{ .way = .excludes, .to = "~/.config/git/team", .may = true },
        .{ .way = .excludes, .to = "~/dotfiles/named", .may = true },
        .{ .way = .include, .to = "~/dotfiles/other.cfg", .may = true },
        .{ .way = .include, .to = "~/.gitconfig", .may = true },
        .{ .way = .excludes, .to = try tmp.path("main/.git/info/exclude"), .may = true },
        .{ .way = .link_exclude, .to = try tmp.path("main/.git/info/exclude"), .may = true },
        .{ .way = .link_info, .to = try tmp.path("main/.git/info"), .may = true },
        .{ .way = .link_config, .to = try tmp.path("main/.git/config"), .may = true },
        .{ .way = .excludes, .to = try tmp.path("main/rules"), .may = false },
        // A config is read as one alone: as patterns, each of its lines could be guessed at.
        .{ .way = .include, .to = try tmp.path("main/.git/config"), .may = true },
        .{ .way = .excludes, .to = try tmp.path("main/.git/config"), .may = false },
        .{ .way = .link_exclude, .to = try tmp.path("main/.git/config"), .may = false },
        .{ .way = .include, .to = try tmp.path("main/.git/info/exclude"), .may = false },
        .{ .way = .excludes, .to = "~/.gitconfig", .may = false },
        .{ .way = .excludes, .to = "~/dotfiles/other.cfg", .may = false },
        .{ .way = .include, .to = "~/dotfiles/named", .may = false },
        .{ .way = .include, .to = "~/.config/git/config", .may = true },
        .{ .way = .excludes, .to = "~/.config/git/config", .may = false },
        .{ .way = .excludes, .to = if (foldsCase(home)) "~/.config/git/CONFIG" else "~/.config/git/config", .may = false },
        .{ .way = .excludes, .to = "~/.config/git/credentials", .may = false },
        .{ .way = .include, .to = "~/.config/git/credentials", .may = false },
    };
    for (cases, 0..) |case, i| {
        const rel = try std.fmt.allocPrint(a, "r{d}", .{i});
        const repo = try tmp.mkdir(rel);
        errdefer std.debug.print("case {d}: {s} to {s}\n", .{ i, @tagName(case.way), case.to });
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        for ([_][]const u8{ "rules", ".git/rules" }) |own| _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, own }), honest);
        const config = try std.fmt.allocPrint(a, "{s}/.git/config", .{repo});
        const more = try std.fmt.allocPrint(a, "{s}/.git/more", .{repo});
        const exclude = try std.fmt.allocPrint(a, "{s}/.git/info/exclude", .{repo});
        const names: []const u8 = switch (case.way) {
            .excludes => blk: {
                try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.excludesFile", case.to });
                break :blk config;
            },
            .include => blk: {
                try fixture.expectRun(&.{ "git", "-C", repo, "config", "include.path", case.to });
                break :blk config;
            },
            .include_of_include => blk: {
                try fixture.expectRun(&.{ "git", "-C", repo, "config", "include.path", "more" });
                try fixture.expectRun(&.{ "git", "config", "-f", more, "include.path", case.to });
                break :blk more;
            },
            .worktree_config => blk: {
                try fixture.expectRun(&.{ "git", "-C", repo, "config", "extensions.worktreeConfig", "true" });
                const own = try std.fmt.allocPrint(a, "{s}/.git/config.worktree", .{repo});
                try fixture.expectRun(&.{ "git", "config", "-f", own, "core.excludesFile", case.to });
                break :blk own;
            },
            .link_exclude, .link_config => blk: {
                const at = if (case.way == .link_config) config else exclude;
                try fixture.expectRun(&.{ "/bin/rm", at });
                try fixture.symlink(case.to, at);
                break :blk at;
            },
            .link_info => blk: {
                try fixture.expectRun(&.{ "/bin/rm", "-rf", std.fs.path.dirname(exclude).? });
                try fixture.symlink(case.to, std.fs.path.dirname(exclude).?);
                break :blk exclude;
            },
        };
        for ([_][]const u8{ "host prod-db", "host other", "secret.txt", "keep.txt" }, 0..) |file, n| {
            _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, file }), try std.fmt.allocPrint(a, "ID-{d}.", .{n}));
        }
        const base = std.fs.path.basename(case.to);
        if (case.may) {
            var walked = try walkTo(repo, &.{ .home = home });
            defer walked.deinit();
            for ([_][]const u8{ "ID-0.", "ID-1.", "ID-3." }) |id| try testing.expect(walked.holds(id));
            // The user's own excludes file ignores it in all of them.
            try testing.expect(!walked.holds("ID-2."));
        } else try expectStopped(repo, home, &.{ base, names, "a part of your own Git setup" });
    }

    // A linked worktree may read what its repository's config names in the repository.
    const wt = try tmp.path("wt");
    try fixture.expectRun(&.{ "git", "-C", main, "worktree", "add", "-q", wt });
    try fixture.expectRun(&.{ "git", "-C", main, "config", "core.excludesFile", try tmp.path("main/rules") });
    _ = try tmp.writeFile("wt/secret.txt", "ID-2.");
    _ = try tmp.writeFile("wt/keep.txt", "ID-3.");
    var walked = try walkTo(wt, &.{});
    defer walked.deinit();
    try testing.expect(!walked.holds("ID-2.") and walked.holds("ID-3."));
    // One that only says it is a worktree of it may not.
    _ = try tmp.mkdir("fake");
    _ = try tmp.mkdir("fake/git");
    _ = try tmp.writeFile("fake/.git", "gitdir: git\n");
    _ = try tmp.writeFile("fake/git/HEAD", "ref: refs/heads/main\n");
    _ = try tmp.writeFile("fake/git/commondir", try tmp.path("main/.git"));
    try fixture.expectRun(&.{ "git", "-C", main, "config", "--unset", "core.excludesFile" });
    try fixture.expectRun(&.{ "git", "-C", main, "config", "extensions.worktreeConfig", "true" });
    try fixture.expectRun(&.{ "git", "config", "-f", try tmp.path("fake/git/config.worktree"), "core.excludesFile", try tmp.path("main/rules") });
    _ = try tmp.writeFile("fake/keep.txt", "ID-3.");
    try expectStopped(try tmp.path("fake"), home, &.{ "main/rules", "fake/git/config.worktree", "a part of your own Git setup" });
}

/// Gives the folder `mid` another name as the walk passes through it, so that the path the root was
/// opened by no longer names it.
const Renamer = struct {
    mid: []const u8,
    to: []const u8,
    /// Whether it can still be listed.
    listed: bool,

    fn act(ctx: ?*anyopaque) void {
        const r: *Renamer = @ptrCast(@alignCast(ctx.?));
        fixture.rename(r.mid, r.to) catch return;
        var buf: [1024]u8 = undefined;
        const above = std.fs.path.dirname(r.to).?;
        if (!r.listed) _ = c.chmod((std.fmt.bufPrintSentinel(&buf, "{s}", .{above}, 0) catch return).ptr, 0o311);
    }
};

test "files imported: a folder renamed as it is looked for is still found, and one that is not ends the import" {
    for ([_]bool{ true, false }) |listed| {
        if (!listed and c.geteuid() == 0) continue;
        var tmp = try fixture.Tmp.make();
        defer tmp.remove();
        const repo = try tmp.mkdir("repo");
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try tmp.writeFile("repo/.gitignore", "secret.txt\n");
        _ = try tmp.mkdir("repo/mid");
        const root = try tmp.mkdir("repo/mid/root");
        _ = try tmp.writeFile("repo/mid/root/secret.txt", "LEFT-SECRET");
        _ = try tmp.writeFile("repo/mid/root/keep.txt", "KEPT-FILE");
        var renamer: Renamer = .{ .mid = try tmp.path("repo/mid"), .to = try tmp.path("repo/moved"), .listed = listed };
        var why: walk.Why = .{};
        const opts: walk.Options = .{ .why = &why, .hooks = .{ .ctx = &renamer, .above = Renamer.act } };
        if (walk.Root.open(testing.allocator, root, &opts)) |opened| {
            var found = opened;
            defer found.close();
            try testing.expect(listed);
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            _ = try walk.stream(testing.allocator, &found, &opts, &out.writer);
            try testing.expect(std.mem.indexOf(u8, out.written(), "LEFT-SECRET") == null);
            try testing.expect(std.mem.indexOf(u8, out.written(), "KEPT-FILE") != null);
        } else |err| {
            try testing.expectEqual(error.SourceUnreadable, err);
            try testing.expect(!listed);
            try testing.expect(std.mem.indexOf(u8, why.text(), "above") != null);
        }
    }
}

/// Closes folders as the walk starts to look above the root: only then can one there not be opened,
/// since the path to the root leads through them all.
const Closer = struct {
    folders: []const [:0]const u8,

    fn act(ctx: ?*anyopaque) void {
        const closer: *Closer = @ptrCast(@alignCast(ctx.?));
        // The innermost first: each is reached through those above it.
        var i = closer.folders.len;
        while (i > 0) {
            i -= 1;
            _ = c.chmod(closer.folders[i].ptr, 0);
        }
    }
};

test "files imported: a folder above that cannot be opened ends the import only when what Git ignores may stand there" {
    if (c.geteuid() == 0) return;
    // The way down is `a/b/c/d/root`. What stands in it: folders that cannot be opened, tops of
    // repositories, and files of patterns, each by its letter.
    const cases = [_]struct { closed: []const u8, tops: []const u8 = "", patterns: []const u8 = "", ends: bool = false, says: bool = false }{
        .{ .closed = "d", .says = true },
        .{ .closed = "bd", .says = true },
        // A repository further up holds the root, and what the closed folder says of it is not known.
        .{ .closed = "d", .tops = "c", .ends = true },
        .{ .closed = "d", .tops = "a", .ends = true },
        // The closed folder may be the top these patterns are below.
        .{ .closed = "c", .patterns = "d", .ends = true },
        // One between two closed ones cannot be reached: nothing is known of what it holds.
        .{ .closed = "bd", .patterns = "c", .says = true },
        // Patterns above every folder that may be a top are no repository's.
        .{ .closed = "d", .patterns = "ab", .says = true },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var tmp = try fixture.Tmp.make();
        defer tmp.remove();
        var folders: [4][:0]const u8 = undefined;
        for ([_][]const u8{ "a", "a/b", "a/b/c", "a/b/c/d" }, &folders) |rel, *folder| folder.* = try tmp.mkdir(rel);
        const root = try tmp.mkdir("a/b/c/d/root");
        _ = try tmp.writeFile("a/b/c/d/root/secret.txt", "SECRET-FILE");
        _ = try tmp.writeFile("a/b/c/d/root/keep.txt", "KEPT-FILE");
        for (case.tops) |letter| try fixture.expectRun(&.{ "git", "init", "-q", folders[letter - 'a'] });
        for (case.patterns) |letter| {
            const at = try std.fmt.allocPrintSentinel(tmp.arena.allocator(), "{s}/.gitignore", .{folders[letter - 'a']}, 0);
            try sys.writeFileAtomic(folders[letter - 'a'], ".gitignore", "secret.txt\n");
            try testing.expect(fixture.lexists(at));
        }
        var closed: [4][:0]const u8 = undefined;
        for (case.closed, 0..) |letter, n| closed[n] = folders[letter - 'a'];
        var closer: Closer = .{ .folders = closed[0..case.closed.len] };
        var why: walk.Why = .{};
        const opts: walk.Options = .{ .why = &why, .hooks = .{ .ctx = &closer, .above = Closer.act } };
        if (walk.Root.open(testing.allocator, root, &opts)) |opened| {
            var found = opened;
            defer found.close();
            try testing.expect(!case.ends);
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            _ = try walk.stream(testing.allocator, &found, &opts, &out.writer);
            try testing.expect(std.mem.indexOf(u8, out.written(), "KEPT-FILE") != null);
            try testing.expectEqual(case.tops.len == 0, std.mem.indexOf(u8, out.written(), "SECRET-FILE") != null);
        } else |err| {
            errdefer std.debug.print("{s}: {s}\n", .{ @errorName(err), why.text() });
            try testing.expectEqual(error.SourceUnreadable, err);
            try testing.expect(case.ends);
        }
        // Said of the folder nearest to the root, whether the import ends or goes on.
        const nearest = closed[case.closed.len - 1];
        try testing.expectEqual(case.ends or case.says, std.mem.indexOf(u8, why.text(), nearest) != null);
        try testing.expectEqual(case.ends or case.says, why.text().len > 0);
    }
}

test "files imported: a file that is only in iCloud stops the import only when it would be sent" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile("root/.gitignore", "node_modules/\n*.iso\n");
    _ = try tmp.mkdir("root/node_modules");
    _ = try tmp.writeFile("root/disk.iso", "LEFT-SECRET");
    _ = try tmp.writeFile("root/notes.txt", "KEPT-FILE");
    const Cloud = struct {
        fn away(_: ?*anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "notes.txt") and !std.mem.eql(u8, name, ".gitignore");
        }
        fn all(_: ?*anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "notes.txt");
        }
    };
    const root = try tmp.path("root");
    var walked = try walkTo(root, &.{ .hooks = .{ .in_icloud = Cloud.away } });
    defer walked.deinit();
    try testing.expect(!walked.holds("LEFT-SECRET") and walked.holds("KEPT-FILE"));
    try testing.expectEqual(@as(u32, 2), walked.summary.skipped_ignored);
    var why: walk.Why = .{};
    try testing.expectError(error.SourceUnreadable, walkTo(root, &.{ .why = &why, .hooks = .{ .in_icloud = Cloud.all } }));
    try testing.expect(std.mem.indexOf(u8, why.text(), "notes.txt is only in iCloud") != null);
}

test "files imported: a checkout that shares another's Git directory through links is a repository of its own" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    const home = try tmp.mkdir("home");
    // The objects moved to another disk.
    const moved = try tmp.mkdir("moved");
    try fixture.expectRun(&.{ "git", "init", "-q", moved });
    try fixture.rename(try tmp.path("moved/.git/objects"), try tmp.path("objects-elsewhere"));
    try fixture.symlink("../../objects-elsewhere", try tmp.path("moved/.git/objects"));
    // As `git-new-workdir` makes one: all but `HEAD` is a link into the first checkout's.
    const first = try tmp.mkdir("first");
    try fixture.expectRun(&.{ "git", "init", "-q", first });
    const outer = try tmp.mkdir("outer");
    try fixture.expectRun(&.{ "git", "init", "-q", outer });
    _ = try tmp.writeFile("outer/.gitignore", "keep.txt\n");
    for ([_][]const u8{ "workdir", "outer/workdir" }) |rel| {
        _ = try tmp.mkdir(rel);
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/.git", .{rel}));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.git/HEAD", .{rel}), "ref: refs/heads/main\n");
        for ([_][]const u8{ "config", "refs", "objects", "info", "hooks" }) |name| {
            try fixture.symlink(try std.fmt.allocPrint(a, "{s}/.git/{s}", .{ first, name }), try tmp.path(try std.fmt.allocPrint(a, "{s}/.git/{s}", .{ rel, name })));
        }
    }
    for ([_][]const u8{ "moved/.git/info/exclude", "first/.git/info/exclude" }) |rel| _ = try tmp.writeFile(rel, "secret*\n");
    for ([_][]const u8{ "moved", "workdir", "outer/workdir" }) |rel| {
        const top = try tmp.path(rel);
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/secret.txt", .{rel}), "LEFT-SECRET");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/keep.txt", .{rel}), "KEPT-FILE");
        try testing.expect(try gitIgnores(top, "secret.txt") and !try gitIgnores(top, "keep.txt"));
        var walked = try walkTo(top, &.{ .home = home });
        defer walked.deinit();
        try testing.expect(!walked.holds("LEFT-SECRET") and walked.holds("KEPT-FILE"));
    }
    // From the outer repository, whose patterns end at it.
    var walked = try walkTo(outer, &.{ .home = home });
    defer walked.deinit();
    try testing.expect(!walked.holds("LEFT-SECRET") and walked.holds("KEPT-FILE"));
}

// ---------------------------------------------------------------------------------------------
// Whole repositories, hand-made and random, held against the real Git
// ---------------------------------------------------------------------------------------------

/// One repository in another, `sub` in `repo`, with what a hand can write in place of
/// what Git does: each file is put over what `git init` made.
const Shape = struct {
    files: []const [2][]const u8,
};

const on_head = [_][]const u8{
    "ref: refs/heads/main\n",
    "ref: refs/heads/feature/x\n",
    "ref: refs/heads/Main\n",
    "ref: refs/heads/.invalid\n",
    "ref: refs/remotes/o/main\n",
    "5845f98838c97f955775009bea141c8e442b692c\n",
    "ref: refs/heads/main extra\n",
};
const conditions = [_][]const u8{
    "onbranch:main",       "onbranch:m*",     "onbranch:*",               "onbranch:**",     "onbranch:feature/",
    "onbranch:feature/**", "onbranch:**/x",   "onbranch:f*/x",            "onbranch:MAIN",   "onbranch:[mf]*",
    "onbranch:",           "onbranch:/main",  "onbranch:refs/heads/main", "onbranch:ma\\in", "onbranch:?ain",
    "gitdir:",             "gitdir:/",        "gitdir:sub/",              "gitdir:sub",      "gitdir:sub/.git",
    "gitdir:**/sub/**",    "gitdir:s?b/.git", "gitdir:SUB/",              "gitdir/i:SUB/",   "gitdir/i:",
    "gitdir:./",           "gitdir:./.git",   "gitdir:~/",                "gitdir:**/.git",  "gitdir:*",
    "gitdir:[s]ub/",       "GITDIR:sub/",     "gitdir :sub/",             "unknown:x",       "",
};
const shapes = [_]Shape{
    // A worktree's own config, which counts where the extension says so.
    .{ .files = &.{ .{ "more", "[extensions]\n\tworktreeConfig = true\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[extensions]\n\tworktreeConfig = true\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[extensions]\n\tworktreeConfig\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[extensions]\n\tworktreeConfig = false\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[include]\n\tpath = more\n" }, .{ "more", "[extensions]\n\tworktreeConfig = true\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[extensions]\n\tworktreeConfig = true\n\tworktreeConfig = false\n" }, .{ "config.worktree", rules_config } } },
    .{ .files = &.{ .{ "config", "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tworktreeConfig = true\n" }, .{ "config.worktree", rules_config } } },
    // Heads that are none, or barely one.
    .{ .files = &.{ .{ "HEAD", "5845f98838c97f955775009bea141c8e442b692\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "5845F98838C97F955775009BEA141C8E442B692C\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref:\x0brefs/heads/main\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref:\x00refs/heads/main\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref: refs/heads/" ++ long_name[0..234] }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref: refs/heads/" ++ long_name[0..235] }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref: refs/heads/" ++ long_name[0..240] }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "HEAD", "ref:" ++ @as([250]u8, @splat(' ')) ++ "refs/heads/main\n" }, .{ "info/exclude", two_rules } } },
    // Files in place of the `.git` folder, and where they lead.
    .{ .files = &.{ .{ "../.git", "gitdir: ../store\r\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "../.git", "gitdir: ../store \n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "../.git", "gitdir: ../store\nmore\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "../.git", "gitdir:../store\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "../.git", bom ++ "gitdir: ../store\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "../.git", "gitdir: \x00../store\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "commondir", "../store \n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "commondir", ".\r\r\n" }, .{ "info/exclude", two_rules } } },
    .{ .files = &.{ .{ "commondir", ".\x00/none\n" }, .{ "info/exclude", two_rules } } },
    // Lines of patterns that end oddly.
    .{ .files = &.{.{ "../.gitignore", "a.txt\x00\nb.txt \x00\nc.txt\r\nd.txt \r\ne.txt\\ \n" }} },
    .{ .files = &.{.{ "../.gitignore", "a.txt\\\nb.txt\\\\\nc.txt  \nd.txt\\  \ne.txt\r\r\n" }} },
    .{ .files = &.{.{ "../.gitignore", "\x00a.txt\n!b.txt\x00\n*.txt \\\n\ra.txt\nc.txt \x00 \n" }} },
    .{ .files = &.{.{ "../.gitignore", "*.txt\n!a.txt\\\n!b.txt \r\n!c.txt\x00x\n!d.txt\\ \n" }} },
};
const long_name: [240]u8 = @splat('b');
const two_rules = "a.txt\nsecret.txt\n";
const rules_config = "[core]\n\texcludesFile = .git/rules\n";

test "files imported: no file the real Git ignores is sent, whatever shape a hand gives a repository's Git files" {
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    try fixture.eachCase(8, shapes.len + conditions.len, @as(*const fixture.GitTemplate, &git_tpl), struct {
        fn run(tpl: *const fixture.GitTemplate, gpa: std.mem.Allocator, case: usize) !void {
            var tmp = try fixture.Tmp.makeWith(gpa);
            defer tmp.remove();
            const a = tmp.arena.allocator();
            errdefer std.debug.print("shape {d}\n", .{case});
            const home = try tmp.mkdir("home");
            for ([_][]const u8{ "repo", "repo/sub" }) |rel| {
                _ = try tmp.mkdir(rel);
                try tpl.cloneInto(a, try tmp.path(rel));
            }
            _ = try tmp.writeFile("repo/.gitignore", "b.txt\n/sub/c.txt\n");
            for ([_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "e.txt ", "d.txt ", "a.txt\\", "secret.txt", "keep" }, 0..) |name, i| {
                _ = try tmp.writeFile(try std.fmt.allocPrint(a, "repo/sub/{s}", .{name}), try std.fmt.allocPrint(a, "ID-{d}.", .{i}));
            }
            const git = "repo/sub/.git";
            for ([_][2][]const u8{ .{ "rules", two_rules }, .{ "none", "" }, .{ "more", rules_config }, .{ "less", "[core]\n\texcludesFile = .git/none\n" } }) |file| {
                _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ git, file[0] }), file[1]);
            }
            if (case < shapes.len) {
                const files = shapes[case].files;
                const moved = std.mem.eql(u8, files[0][0], "../.git");
                if (moved) try fixture.rename(try tmp.path(git), try tmp.path("repo/store"));
                for (files) |file| {
                    const rel = if (std.mem.startsWith(u8, file[0], "../")) try std.fmt.allocPrint(a, "repo/sub/{s}", .{file[0][3..]}) else try std.fmt.allocPrint(a, "{s}/{s}", .{ if (moved) "repo/store" else git, file[0] });
                    _ = try tmp.writeFile(rel, file[1]);
                }
                // Asked in `sub`, and from the repository around it. Where Git fails it ignores nothing.
                for ([_][]const u8{ "repo/sub", "repo" }) |rel| {
                    const said = try fixture.run(a, &.{ "git", "-C", try tmp.path(rel), "ls-files", "-o" }, "", home);
                    if (said.code == 0) try expectNoneIgnoredSent(&tmp, rel, home);
                }
                return;
            }
            // The condition on each head, where its include brings the excludes file, and where it
            // brings an empty one after it.
            const condition = conditions[case - shapes.len];
            for (on_head) |head| {
                _ = try tmp.writeFile(git ++ "/HEAD", head);
                for ([_][2][]const u8{ .{ "", "more" }, .{ rules_config, "less" } }) |way| {
                    errdefer std.debug.print("{s} on {s}", .{ condition, head });
                    _ = try tmp.writeFile(git ++ "/config", try std.fmt.allocPrint(a, "{s}[includeIf \"{s}\"]\n\tpath = {s}\n", .{ way[0], condition, way[1] }));
                    try expectNoneIgnoredSent(&tmp, "repo/sub", home);
                }
            }
        }
    }.run);
}

const acute = "\u{e9}";
const apart = "e\u{301}";
const bom = "\u{feff}";

/// Lines and names someone found a file to be sent with, or might: each is held in every setting.
const hand_made = [_]struct { patterns: []const u8, names: []const []const u8 }{
    .{ .patterns = "resume*\n", .names = &.{ "resume\u{301} prive\u{301}.pdf", "resumes" } },
    .{ .patterns = "cle*\ncl???.txt\n", .names = &.{ "cl" ++ apart ++ ".txt", "cle.txt", "clef" } },
    .{ .patterns = "*.txt\n!cl" ++ acute ++ ".txt\n", .names = &.{ "cl" ++ apart ++ ".txt", "a.txt" } },
    .{ .patterns = "*.txt\n!cl" ++ apart ++ ".txt\n", .names = &.{ "cl" ++ acute ++ ".txt", "a.txt" } },
    .{ .patterns = "*.txt\n!cl" ++ apart ++ ".txt\n", .names = &.{ "cl" ++ apart ++ ".txt", "a.txt" } },
    .{ .patterns = acute ++ "t" ++ acute ++ "/\n", .names = &.{ apart ++ "t" ++ apart ++ "/key", apart ++ "t" ++ acute } },
    .{ .patterns = apart ++ "t" ++ apart ++ "/\n", .names = &.{ apart ++ "t" ++ apart ++ "/key", acute ++ "x/key" } },
    .{ .patterns = "cl[" ++ acute ++ "e]*\n*[!a-z].log\n", .names = &.{ "cl" ++ apart ++ ".txt", "cl" ++ acute, apart ++ ".log", "a.log" } },
    .{ .patterns = "secret\n" ++ bom ++ "!secret\n", .names = &.{ "secret", bom ++ "secret" } },
    .{ .patterns = bom ++ bom ++ "!x\n*\n!*/\n", .names = &.{ "x", bom ++ "x" } },
    .{ .patterns = "*" ++ bom ++ "key\n", .names = &.{ bom ++ "key", "key" } },
    .{ .patterns = "x\n" ++ bom ++ "cl" ++ acute ++ "\n", .names = &.{ bom ++ "cl" ++ apart, "cl" ++ apart } },
    .{ .patterns = "sec\x00ret\n!sec\x00\nsec\n", .names = &.{ "sec", "secret" } },
    .{ .patterns = "\u{212b}*\n\u{1112}\u{1161}\u{11ab}\n", .names = &.{ "\u{212b}ngstrom", "A\u{30a}ngstrom", "\u{d55c}" } },
    .{ .patterns = "=\u{338}" ++ acute ++ "\n", .names = &.{ "=\u{338}" ++ apart, "\u{2260}" ++ acute } },
    .{ .patterns = "*.txt\n!KEY.txt\n", .names = &.{ "key.txt", "a.txt" } },
    .{ .patterns = "KEY.txt\nBuild/\n", .names = &.{ "key.txt", "build/x" } },
    .{ .patterns = "/**\n!/a/\n!/a/k*\n/a/key\n", .names = &.{ "a/key", "a/kept", "b/kept" } },
    .{ .patterns = "x**/key\na/x**\n!a/x**/kept\n", .names = &.{ "x/key", "x/a/key", "xkey", "a/kept", "a/x1/kept", "a/x1/b/kept" } },
    .{ .patterns = "a\\\n\\!x\n\\#y\nz\\ \nw  \n", .names = &.{ "a", "!x", "#y", "z ", "w" } },
};

/// What `core.precomposeunicode` may be, and what a repository made elsewhere has: nothing.
const settings = [_][]const u8{ "true", "false", "unset" };

/// One random repository with others in it, its configs and the user's.
const World = struct {
    tmp: *fixture.Tmp,
    a: std.mem.Allocator,
    r: std.Random,
    tpl: *const fixture.GitTemplate,
    /// Names and patterns of ASCII alone, one excludes file and the disk's way to match case: the
    /// walk then says exactly what Git does.
    exact: bool,
    disk_folds: bool,
    files: usize = 0,
    tops: std.ArrayList([]const u8) = .empty,
    /// The tops whose config holds a line Git writes nowhere: an import that comes to one ends.
    odd: std.ArrayList([]const u8) = .empty,

    const names = [_][]const u8{ "a", "b", "d", "key", "KEY.txt", "x.txt", "y.log", "cl" ++ acute, "cl" ++ apart, apart ++ "t" ++ apart, acute ++ ".txt", apart ++ ".txt", bom ++ "k", "\u{1112}\u{1161}\u{11ab}", "\u{212b}" };
    const ascii_names = 7;
    const atoms = [_][]const u8{ "a", "b", "d", "key", "KEY", "x.txt", "*", "?", "**", "*.txt", "*.log", "[ab]", "[!a]", "a*", "k??", "y.log", "cl" ++ acute, "cl" ++ apart, "cl?", "cl??", "cl???", "cle*", "*" ++ acute ++ "*", "*" ++ apart, "[" ++ acute ++ "]*", acute ++ ".txt", "\u{d55c}", bom, "\u{212b}" };
    const ascii_atoms = 16;

    fn at(w: *World, dir: []const u8, name: []const u8) ![]const u8 {
        return if (dir.len == 0) name else std.fmt.allocPrint(w.a, "{s}/{s}", .{ dir, name });
    }

    fn chance(w: *World, of: u32) bool {
        return w.r.uintLessThan(u32, of) == 0;
    }

    fn file(w: *World, rel: []const u8) !void {
        if (fixture.lexists(try w.tmp.path(rel))) return;
        w.files += 1;
        _ = try w.tmp.writeFile(rel, try std.fmt.allocPrint(w.a, "ID-{d}.", .{w.files}));
    }

    fn lines(w: *World, n: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..n) |_| {
            if (w.chance(3)) try out.append(w.a, '!');
            if (w.chance(4)) try out.append(w.a, '/');
            for (0..1 + w.r.uintLessThan(usize, 2)) |i| {
                if (i > 0) try out.append(w.a, '/');
                try out.appendSlice(w.a, atoms[w.r.uintLessThan(usize, if (w.exact) ascii_atoms else atoms.len)]);
            }
            if (w.chance(5)) try out.append(w.a, '/');
            try out.append(w.a, '\n');
        }
        return out.items;
    }

    /// Fills `dir` with folders, files, ignore files and, now and then, a repository of its own or
    /// a `.git` that is none.
    fn fill(w: *World, dir: []const u8, depth: usize) !void {
        if (!w.chance(3)) _ = try w.tmp.writeFile(try w.at(dir, ".gitignore"), try w.lines(1 + w.r.uintLessThan(usize, 4)));
        _ = try w.tmp.writeFile(try w.at(dir, if (w.exact) ".env.key" else ".env.cl" ++ apart), "ENV-SECRET");
        for (0..5) |_| {
            const rel = try w.at(dir, names[w.r.uintLessThan(usize, if (w.exact) ascii_names else names.len)]);
            if (fixture.lexists(try w.tmp.path(rel))) continue;
            if (depth == 0 or w.chance(2)) {
                try w.file(rel);
                continue;
            }
            _ = try w.tmp.mkdir(rel);
            if (w.chance(5)) {
                try w.repository(rel, settings[w.r.uintLessThan(usize, 3)]);
            } else if (w.chance(6)) {
                const none = try w.at(rel, ".git");
                if (w.chance(2)) _ = try w.tmp.mkdir(none) else {
                    try makeGitDir(w.tmp, none);
                    _ = try w.tmp.writeFile(try w.at(none, "HEAD"), if (w.chance(2)) "" else "ref: nowhere\n");
                }
            }
            try w.fill(rel, depth - 1);
        }
    }

    /// Makes `dir` the top of a repository, its config as one of many.
    fn repository(w: *World, dir: []const u8, precompose: []const u8) !void {
        try w.tops.append(w.a, dir);
        try w.tpl.cloneInto(w.a, try w.tmp.path(dir));
        var config: std.ArrayList(u8) = .empty;
        try config.appendSlice(w.a, "[core]\n\trepositoryformatversion = 0\n\tbare = false\n");
        if (!std.mem.eql(u8, precompose, "unset")) try config.print(w.a, "\tprecomposeunicode = {s}\n", .{precompose});
        const case = if (w.exact) @intFromBool(!w.disk_folds) else w.r.uintLessThan(usize, 3);
        if (case < 2) try config.print(w.a, "\tignorecase = {s}\n", .{([_][]const u8{ "true", "false" })[case]});
        if (!w.exact) switch (w.r.uintLessThan(u8, 8)) {
            0 => try config.appendSlice(w.a, "\texcludesFile = .git/rules\n"),
            1 => try config.appendSlice(w.a, "\texcludesFile = :(optional).git/rules\n"),
            2 => try config.appendSlice(w.a, "\texcludesFile = ~/.gitignore_team\n\texcludesFile = :(optional).git/none\n"),
            3 => try config.appendSlice(w.a, "[include]\n\tpath = more\n"),
            4 => try config.appendSlice(w.a, "[includeIf \"onbranch:m*\"]\n\tpath = more\n[includeIf \"gitdir:**/none/**\"]\n\tpath = ../../../home/.gitconfig\n"),
            5 => try config.appendSlice(w.a, "[extensions]\n\tworktreeConfig = true\n"),
            6 => try config.appendSlice(w.a, "\texcludesFile = /dev/null\n"),
            else => {},
        };
        if (!w.exact) switch (w.r.uintLessThan(u8, 14)) {
            0 => try config.appendSlice(w.a, "[core]\n\texcludesFile = .git/ru\tles\n"),
            1 => try config.appendSlice(w.a, "[includeIf \"gitdir:\"]\n\tpath = more\n"),
            2 => try config.appendSlice(w.a, "[core]\n\texcludesFile = .git/rules\n[includeIf \"onbranch:m**\"]\n\tpath = less\n"),
            3 => try config.appendSlice(w.a, "[core]\r\n\texcludesFile = .git/rules\r\n"),
            4...7 => |which| {
                try w.odd.append(w.a, dir);
                try config.appendSlice(w.a, ([_][]const u8{
                    "[core]\n\rexcludesFile = .git/rules\n",
                    "[x][core]\n\texcludesFile = .git/rules\n",
                    "[core]\n\tignorecase = false\n\rignorecase = true\n",
                    "[core]\n\texcludesFile = .git/rules\n[core]\r[x]\n\texcludesFile = /dev/null\n",
                })[which - 4]);
            },
            else => {},
        };
        const git = try w.at(dir, ".git");
        _ = try w.tmp.writeFile(try w.at(git, "config"), config.items);
        // Names of branches that Git takes, and that it takes for none.
        const heads = [_][]const u8{ "main", "main", "main", "m/x", "m..b", "m b", "m.lock", "main\nfoo", "m/", "m~1", "main." };
        const head = heads[if (w.exact) 0 else w.r.uintLessThan(usize, heads.len)];
        _ = try w.tmp.writeFile(try w.at(git, "HEAD"), try std.fmt.allocPrint(w.a, "ref: refs/heads/{s}\n", .{head}));
        _ = try w.tmp.writeFile(try w.at(git, "ru\tles"), try w.lines(2));
        _ = try w.tmp.writeFile(try w.at(git, "less"), "[core]\n\texcludesFile = /dev/null\n");
        _ = try w.tmp.writeFile(try w.at(git, "more"), "[core]\n\texcludesFile = .git/rules\n\tprecomposeunicode = true\n");
        _ = try w.tmp.writeFile(try w.at(git, "config.worktree"), "[core]\n\texcludesFile = .git/rules\n");
        _ = try w.tmp.writeFile(try w.at(git, "rules"), try w.lines(2));
        _ = try w.tmp.writeFile(try w.at(git, "info/exclude"), try w.lines(1));
    }

    fn user(w: *World) !void {
        for ([_][]const u8{ "home", "home/.config", "home/.config/git" }) |dir| _ = try w.tmp.mkdir(dir);
        for ([_][]const u8{ "home/.gitignore_team", "home/work", "home/.config/git/ignore" }) |rel| _ = try w.tmp.writeFile(rel, try w.lines(2));
        _ = try w.tmp.writeFile("home/work.cfg", "[core]\n\texcludesFile = ~/work\n");
        const configs = [_][]const u8{
            "",
            "[core]\n\texcludesFile = ~/.gitignore_team\n",
            "[core]\n\texcludesFile = ~/.gitignore_team\n[includeIf \"gitdir:**/d/**\"]\n\tpath = work.cfg\n",
            "[includeIf \"gitdir/i:**/KEY/**\"]\n\tpath = work.cfg\n[core]\n\tprecomposeunicode = true\n",
            "[include]\n\tpath = work.cfg\n[core]\n\tignorecase = true\n",
        };
        const config = configs[w.r.uintLessThan(usize, configs.len)];
        // The way to match case it asks for is not the disk's everywhere.
        const asks_other = !w.disk_folds and std.mem.indexOf(u8, config, "ignorecase") != null;
        _ = try w.tmp.writeFile("home/.gitconfig", if (w.exact and asks_other) "[include]\n\tpath = work.cfg\n" else config);
    }

    /// Every file below `dir`, by what is in it.
    fn under(w: *World, dir: []const u8, out: *std.StringHashMapUnmanaged(void)) !void {
        const list = try sys.listDir(w.a, try w.tmp.path(dir));
        for (list) |name| {
            if (std.mem.eql(u8, name, ".git") or std.mem.startsWith(u8, name, ".env")) continue;
            const rel = try w.at(dir, name);
            const info = try sys.stat(try w.tmp.path(rel));
            switch (info.kind) {
                .directory => try w.under(rel, out),
                .file => try out.put(w.a, try w.tmp.readFile(w.a, "", rel), {}),
                .symlink, .socket, .other => {},
            }
        }
    }

    /// Holds the walk of each repository against what Git says there.
    fn hold(w: *World) !void {
        const home = try w.tmp.path("home");
        const by_top = try w.a.alloc(std.StringHashMapUnmanaged(void), w.tops.items.len);
        for (w.tops.items, by_top) |top, *ignored| {
            ignored.* = .empty;
            const said = try fixture.run(w.a, &.{ "git", "-C", try w.tmp.path(top), "ls-files", "-o", "-i", "--exclude-standard", "-z" }, "", home);
            if (said.code != 0) {
                std.debug.print("git in {s}: {s}\n", .{ top, said.out });
                return error.TestUnexpectedResult;
            }
            var listed = std.mem.splitScalar(u8, said.out, 0);
            while (listed.next()) |name| {
                if (name.len == 0 or std.mem.startsWith(u8, std.fs.path.basename(name), ".env")) continue;
                const rel = try w.at(top, std.mem.trimEnd(u8, name, "/"));
                // A repository inside this one is named as a folder.
                if (name[name.len - 1] == '/') try w.under(rel, ignored) else try ignored.put(w.a, try w.tmp.readFile(w.a, "", rel), {});
            }
        }
        for (w.tops.items) |top| {
            const may_end = for (w.odd.items) |inner| {
                if (std.mem.startsWith(u8, inner, top) and (inner.len == top.len or inner[top.len] == '/')) break true;
            } else false;
            var why: walk.Why = .{};
            var walked = walkTo(try w.tmp.path(top), &.{ .home = home, .why = &why }) catch |err| {
                if (may_end and std.mem.indexOf(u8, why.text(), "is not written as Git writes one") != null) continue;
                std.debug.print("walked from {s}: {s}\n", .{ top, why.text() });
                return err;
            };
            defer walked.deinit();
            try testing.expect(!walked.holds("ENV-SECRET"));
            var all: std.StringHashMapUnmanaged(void) = .empty;
            try w.under(top, &all);
            var each = all.keyIterator();
            while (each.next()) |id| {
                if (!std.mem.startsWith(u8, id.*, "ID-")) continue;
                const sent = walked.holds(id.*);
                // What the repository says, and each one inside it: none above it is asked.
                const left = for (w.tops.items, by_top) |inner, *ignored| {
                    const inside = std.mem.startsWith(u8, inner, top) and (inner.len == top.len or inner[top.len] == '/');
                    if (inside and ignored.contains(id.*)) break true;
                } else false;
                if (sent and left) {
                    std.debug.print("{s}, walked from {s}: Git ignores it, and it was sent\n", .{ id.*, top });
                    return error.TestUnexpectedResult;
                }
                if (w.exact and !sent and !left) {
                    std.debug.print("{s}, walked from {s}: Git does not ignore it, and it was left\n", .{ id.*, top });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
};

test "files imported: no file the real Git ignores is sent, over hand-made and random repositories, configs and names" {
    var git_tpl = try fixture.GitTemplate.init(testing.allocator);
    defer git_tpl.deinit();
    const random = 240;
    try fixture.eachCase(8, hand_made.len * settings.len + random, @as(*const fixture.GitTemplate, &git_tpl), struct {
        fn run(tpl: *const fixture.GitTemplate, gpa: std.mem.Allocator, case: usize) !void {
            var tmp = try fixture.Tmp.makeWith(gpa);
            defer tmp.remove();
            errdefer std.debug.print("kept to look at: case {d}\n", .{case});
            var prng = std.Random.DefaultPrng.init(0x617_2026 +% @as(u64, case) *% 0x9e3779b97f4a7c15);
            const by_hand = case < hand_made.len * settings.len;
            var w: World = .{ .tmp = &tmp, .a = tmp.arena.allocator(), .r = prng.random(), .tpl = tpl, .exact = !by_hand and case % 4 == 0, .disk_folds = foldsCase(tmp.root) };
            _ = try tmp.mkdir("repo");
            if (by_hand) {
                const row = hand_made[case / settings.len];
                _ = try tmp.mkdir("home");
                try w.repository("repo", settings[case % settings.len]);
                for ([_][]const u8{ "rules", "info/exclude" }) |rel| _ = try tmp.writeFile(try w.at("repo/.git", rel), "");
                _ = try tmp.writeFile("repo/.gitignore", row.patterns);
                _ = try tmp.writeFile("repo/.env.cl" ++ apart, "ENV-SECRET");
                for (row.names) |name| {
                    if (std.fs.path.dirname(name)) |dir| if (!fixture.lexists(try tmp.path(try w.at("repo", dir)))) {
                        _ = try tmp.mkdir(try w.at("repo", dir));
                    };
                    try w.file(try w.at("repo", name));
                }
            } else {
                try w.user();
                try w.repository("repo", settings[case % settings.len]);
                try w.fill("repo", 3);
            }
            try w.hold();
        }
    }.run);
}

test "files imported: a name no computer takes ends the walk before anything is sent" {
    // Linux makes no such file.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("root");
    // 90 characters of three bytes each: a Mac counts the characters, Linux the bytes.
    var name: [270]u8 = undefined;
    for (0..90) |i| @memcpy(name[3 * i ..][0..3], "\u{65E5}");
    _ = try tmp.writeFile("root/kept.txt", "kept");
    _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "root/{s}", .{&name}), "page");
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("root"), &.{}));
    // At what Linux takes, it goes.
    _ = try tmp.mkdir("fits");
    _ = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "fits/{s}", .{name[0..255]}), "page");
    var walked = try walkTo(try tmp.path("fits"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u32, 1), walked.summary.files);
}

test "files imported: a hidden file that no import sends does not end the walk by its long name" {
    // Linux makes no such file.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    // 85 characters of three bytes each: the name alone is what Linux takes, and "._" before it is over.
    var name: [255]u8 = undefined;
    for (0..85) |i| @memcpy(name[3 * i ..][0..3], "\u{65E5}");
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile(try std.fmt.allocPrint(a, "root/{s}", .{&name}), "page");
    _ = try tmp.writeFile(try std.fmt.allocPrint(a, "root/._{s}", .{&name}), "\x00\x05\x16\x07\x00\x02\x00\x00");
    var walked = try walkTo(try tmp.path("root"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u32, 1), walked.summary.files);
    try testing.expectEqual(@as(u32, 1), walked.summary.skipped_special);
    // One that holds anything else is sent, so its name counts.
    _ = try tmp.mkdir("sent");
    _ = try tmp.writeFile(try std.fmt.allocPrint(a, "sent/._{s}", .{&name}), "page");
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("sent"), &.{}));
}

test "files imported: a file the Mac does not let Ravine open does not end the walk by its long name" {
    // Linux makes no such file.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    var name: [270]u8 = undefined;
    for (0..90) |i| @memcpy(name[3 * i ..][0..3], "\u{65E5}");
    _ = try tmp.mkdir("root");
    _ = try tmp.writeFile("root/kept.txt", "kept");
    const closed = try tmp.writeFile(try std.fmt.allocPrint(tmp.arena.allocator(), "root/{s}", .{&name}), "page");
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(closed, 0));
    var walked = try walkTo(try tmp.path("root"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u32, 1), walked.summary.files);
    try testing.expectEqual(@as(u32, 1), walked.summary.skipped_unreadable);
}

test "files imported: the folder ~/.config/git chosen itself goes without its credentials" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("home");
    _ = try tmp.mkdir("home/.config");
    _ = try tmp.mkdir("home/.config/git");
    _ = try tmp.writeFile("home/.config/git/config", "[http \"https://dev.example/\"]\n\textraheader = XDG-HEADER\n[url \"https://x:XDG-TOKEN@h/\"]\n\tinsteadOf = https://h/\n");
    for ([_][]const u8{ "home/.config", "home/.config/git/config", "home/.config/git" }) |chosen| {
        var walked = try walkTo(try tmp.path(chosen), &.{});
        defer walked.deinit();
        try testing.expect(!walked.holds("XDG-HEADER") and !walked.holds("XDG-TOKEN"));
        try testing.expectEqual(@as(u32, 2), walked.summary.credentials_removed);
    }
}

test "files imported: a linked worktree below .git keeps what it ignores on the Mac" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    try fixture.expectRun(&.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init" });
    const wt = try tmp.path("repo/.git/wt/x");
    try fixture.expectRun(&.{ "git", "-C", repo, "worktree", "add", "-q", wt });
    _ = try tmp.writeFile("repo/.git/wt/x/.gitignore", "secrets.json\n");
    _ = try tmp.writeFile("repo/.git/wt/x/secrets.json", "WT-SECRET");
    _ = try tmp.mkdir("repo/.git/wt/x/below");
    _ = try tmp.writeFile("repo/.git/wt/x/below/secrets.json", "WT-SECRET");
    _ = try tmp.writeFile("repo/.git/wt/x/below/kept.txt", "WT-KEPT");
    try fixture.expectRun(&.{ "git", "-C", wt, "check-ignore", "-q", "secrets.json" });
    for ([_][]const u8{ repo, wt, try tmp.path("repo/.git/wt/x/below"), try tmp.path("repo/.git/wt") }) |chosen| {
        var walked = try walkTo(chosen, &.{});
        defer walked.deinit();
        try testing.expect(!walked.holds("WT-SECRET"));
        try testing.expect(walked.holds("WT-KEPT"));
    }
}

test "files imported: with ignored files asked for, no file of patterns refuses the import" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    _ = try tmp.mkdir("repo");
    try makeGitDir(&tmp, "repo/.git");
    _ = try tmp.mkdir("shared");
    _ = try tmp.writeFile("shared/ignore", "*.tmp\n");
    _ = try tmp.writeFile("repo/.git/config", "[core]\n\trepositoryformatversion = 0\n\texcludesFile = ../shared/ignore\n");
    _ = try tmp.writeFile("repo/a.tmp", "SENT-ANYWAY");
    _ = try tmp.mkdir("repo/sub");
    _ = try tmp.writeFile("repo/sub/b.tmp", "SENT-BELOW");
    try testing.expectError(error.SourceUnreadable, walkTo(try tmp.path("repo"), &.{}));
    {
        var walked = try walkTo(try tmp.path("repo"), &.{ .include_ignored = true });
        defer walked.deinit();
        try testing.expect(walked.holds("SENT-ANYWAY") and walked.holds("SENT-BELOW"));
        try testing.expectEqual(@as(u16, 1), walked.summary.repositories);
    }
    var below = try walkTo(try tmp.path("repo/sub"), &.{ .include_ignored = true });
    defer below.deinit();
    try testing.expect(below.holds("SENT-BELOW"));
}

test "files imported: a repository whose objects are elsewhere is not one sent whole" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    try fixture.expectRun(&.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init" });
    const clone = try tmp.path("clone");
    try fixture.expectRun(&.{ "git", "clone", "-q", "--shared", repo, clone });
    for ([_]struct { []const u8, u16 }{ .{ repo, 1 }, .{ clone, 0 }, .{ try tmp.path("clone/.git"), 0 } }) |case| {
        var walked = try walkTo(case[0], &.{});
        defer walked.deinit();
        try testing.expectEqual(case[1], walked.summary.repositories);
    }
    // As `git-new-workdir` leaves one: the objects are behind a link.
    _ = try tmp.mkdir("linked");
    try makeGitDir(&tmp, "linked/.git");
    _ = try fixture.run(testing.allocator, &.{ "rm", "-rf", try tmp.path("linked/.git/objects") }, "", null);
    try fixture.symlink(try tmp.path("repo/.git/objects"), try tmp.path("linked/.git/objects"));
    var walked = try walkTo(try tmp.path("linked"), &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(u16, 0), walked.summary.repositories);
}

/// Commits all that Git takes of `repo`, and `forced` whatever ignores it.
fn commitAll(repo: []const u8, forced: []const []const u8) !void {
    try fixture.expectRun(&.{ "git", "-C", repo, "add", "-A" });
    for (forced) |rel| try fixture.expectRun(&.{ "git", "-C", repo, "add", "-f", rel });
    try fixture.expectRun(&.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "all" });
}

/// Makes the tree `archive` holds in the folder `into` of `tmp`, and gives where its `item` is. A
/// computer's tar makes each name as it is written, where the Mac's own takes its accents apart.
fn unpack(tmp: *fixture.Tmp, archive: []const u8, into: []const u8) ![:0]const u8 {
    const a = tmp.arena.allocator();
    _ = try tmp.mkdir(into);
    var reader: std.Io.Reader = .fixed(archive);
    var name_buf: [4096]u8 = undefined;
    var link_buf: [4096]u8 = undefined;
    var it: std.tar.Iterator = .init(&reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    while (try it.next()) |file| {
        const rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ into, std.mem.trimEnd(u8, file.name, "/") });
        switch (file.kind) {
            .directory => _ = try tmp.mkdir(rel),
            .sym_link => try fixture.symlink(file.link_name, try tmp.path(rel)),
            .file => {
                var bytes: Writer.Allocating = .init(a);
                try it.streamRemaining(file, &bytes.writer);
                _ = try tmp.writeFile(rel, bytes.written());
            },
        }
    }
    return tmp.join(into, "item");
}

/// What `git status` says of `repo` when it takes each name byte for byte, as on a computer.
fn expectStatus(want: []const u8, repo: []const u8) !void {
    const ran = try fixture.run(testing.allocator, &.{ "git", "-C", repo, "-c", "core.precomposeUnicode=false", "-c", "core.quotePath=false", "status", "--porcelain" }, "", null);
    defer testing.allocator.free(ran.out);
    try testing.expectEqualStrings(want, ran.out);
}

test "files imported: a repository's logs go without the credentials in them, and nothing else of it is changed" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const id = "0123456789012345678901234567890123456789";
    const who = id ++ " " ++ id ++ " A U <a@u.example> 1700000000 +0000\t";
    const plain = who ++ "commit: say what a token: is, see https://h.example/x\n" ++ who ++ "clone: from ssh://git@h.example/x.git\n";
    const pack = "\x00https://u:PACK-BYTES@h.example/\xff";
    _ = try tmp.mkdir("repo");
    try makeGitDir(&tmp, "repo/.git");
    for ([_][]const u8{ "repo/.git/logs", "repo/.git/logs/refs", "repo/.git/logs/refs/heads", "repo/.git/modules" }) |rel| _ = try tmp.mkdir(rel);
    _ = try tmp.writeFile("repo/.git/logs/HEAD", plain ++ who ++ "clone: from https://alice:LOG-PASS@h.example/x.git\n" ++ who ++ "pull https://LOG-USER@h.example/x main: Fast-forward\n");
    _ = try tmp.writeFile("repo/.git/logs/refs/heads/main", who ++ "commit: use ghp_0123456789abcdefghijLOGKEY0123456789\n" ++ who ++ "fetch https://h.example/x?private_token=LOG-QUERY&a=b: done\n");
    // A submodule may be named as the folder of the logs is, and what it holds is no log.
    try makeGitDir(&tmp, "repo/.git/modules/logs");
    _ = try tmp.writeFile("repo/.git/modules/logs/objects/pack", pack);
    _ = try tmp.mkdir("repo/.git/modules/logs/logs");
    _ = try tmp.writeFile("repo/.git/modules/logs/logs/HEAD", who ++ "clone: from https://LOG-MODULE@h.example/x.git\n");
    for ([_]struct { []const u8, u16 }{ .{ "repo", 5 }, .{ "repo/.git", 5 }, .{ "repo/.git/logs", 4 }, .{ "repo/.git/logs/refs", 2 }, .{ "repo/.git/logs/HEAD", 2 } }) |case| {
        errdefer std.debug.print("chosen: {s}\n", .{case[0]});
        var walked = try walkTo(try tmp.path(case[0]), &.{});
        defer walked.deinit();
        for ([_][]const u8{ "LOG-PASS", "LOG-USER", "LOGKEY", "LOG-QUERY", "LOG-MODULE" }) |secret| try testing.expect(!walked.holds(secret));
        try testing.expectEqual(case[1], walked.summary.credentials_removed);
        if (case[1] != 2 or std.mem.endsWith(u8, case[0], "HEAD")) {
            try testing.expect(walked.holds(plain ++ who ++ "clone: from https://h.example/x.git\n" ++ who ++ "pull https://h.example/x main: Fast-forward\n"));
        }
        if (case[1] == 5) try testing.expect(walked.holds(pack));
    }
}

test "files imported: env files asked for are sent though Git ignores them, and stay when they are not though Git tracks them" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("repo/.gitignore", ".env*\n*.log\nout/\n");
    for ([_][]const u8{ "app", "out", ".env.d" }) |name| _ = try tmp.mkdir(try std.fmt.allocPrint(tmp.arena.allocator(), "repo/{s}", .{name}));
    _ = try tmp.writeFile("repo/.env", "ENV-TOP");
    _ = try tmp.writeFile("repo/app/.env.local", "ENV-BELOW");
    _ = try tmp.writeFile("repo/app/.env.test", "ENV-TRACKED");
    _ = try tmp.writeFile("repo/app/a.log", "A-LOG");
    // Git looks into no folder it ignores, and neither does the walk.
    _ = try tmp.writeFile("repo/out/.env", "ENV-IN-IGNORED");
    _ = try tmp.writeFile("repo/.env.d/lib", "ENV-FOLDER");
    try commitAll(repo, &.{"app/.env.test"});
    {
        var walked = try walkTo(repo, &.{ .include_env = true });
        defer walked.deinit();
        for ([_][]const u8{ "ENV-TOP", "ENV-BELOW", "ENV-TRACKED" }) |sent| try testing.expect(walked.holds(sent));
        for ([_][]const u8{ "A-LOG", "ENV-IN-IGNORED", "ENV-FOLDER" }) |left| try testing.expect(!walked.holds(left));
        try testing.expectEqual(@as(u32, 3), walked.summary.skipped_ignored);
        try testing.expectEqual(@as(u32, 0), walked.summary.skipped_env);
    }
    for ([_]bool{ false, true }) |include_ignored| {
        var walked = try walkTo(repo, &.{ .include_ignored = include_ignored });
        defer walked.deinit();
        for ([_][]const u8{ "ENV-TOP", "ENV-BELOW", "ENV-TRACKED", "ENV-FOLDER" }) |left| try testing.expect(!walked.holds(left));
        try testing.expectEqual(include_ignored, walked.holds("A-LOG"));
    }
}

test "files imported: what Git tracks is sent though a pattern ignores it, and only that of an ignored folder" {
    // Each way Git writes its index: its versions, and the longer names of its objects.
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "-c", "init.defaultRefFormat=files", "init", "-q", "--object-format=sha256" },
    }) |init| for ([_][]const u8{ "2", "4" }) |version| {
        errdefer std.debug.print("{s}, index version {s}\n", .{ init[init.len - 1], version });
        var tmp = try fixture.Tmp.make();
        defer tmp.remove();
        const a = tmp.arena.allocator();
        const repo = try tmp.mkdir("repo");
        try fixture.expectRun(try std.mem.concat(a, []const u8, &.{ init, &.{repo} }));
        _ = try tmp.writeFile("repo/.gitignore", "dist/\n*.key\n");
        for ([_][]const u8{ "repo/dist", "repo/dist/deep", "repo/dist/other", "repo/src", "repo/plain" }) |rel| _ = try tmp.mkdir(rel);
        _ = try tmp.writeFile("repo/dist/logo.svg", "TRACKED-LOGO");
        _ = try tmp.writeFile("repo/dist/deep/font.woff", "TRACKED-FONT");
        _ = try tmp.writeFile("repo/src/test.key", "TRACKED-KEY");
        try commitAll(repo, &.{ "dist/logo.svg", "dist/deep/font.woff", "src/test.key" });
        try fixture.expectRun(&.{ "git", "-C", repo, "update-index", "--index-version", version });
        _ = try tmp.writeFile("repo/dist/bundle.js", "BUILT-BUNDLE");
        _ = try tmp.writeFile("repo/dist/deep/font.map", "BUILT-MAP");
        _ = try tmp.writeFile("repo/dist/other/chunk.js", "BUILT-CHUNK");
        _ = try tmp.writeFile("repo/src/own.key", "OWN-KEY");
        // What stands below an ignored folder is no repository of the walk's.
        try fixture.expectRun(&.{ "git", "init", "-q", try tmp.path("repo/dist/deep/nested") });
        _ = try tmp.writeFile("repo/dist/deep/nested/file", "NESTED-FILE");
        for ([_][]const u8{ repo, try tmp.path("repo/src") }) |chosen| {
            var walked = try walkTo(chosen, &.{});
            defer walked.deinit();
            const whole = chosen.len == repo.len;
            try testing.expect(walked.holds("TRACKED-KEY") and !walked.holds("OWN-KEY"));
            for ([_][]const u8{ "TRACKED-LOGO", "TRACKED-FONT" }) |sent| try testing.expectEqual(whole, walked.holds(sent));
            for ([_][]const u8{ "BUILT-BUNDLE", "BUILT-MAP", "BUILT-CHUNK", "NESTED-FILE" }) |left| try testing.expect(!walked.holds(left));
            try testing.expectEqual(@as(u32, if (whole) 5 else 1), walked.summary.skipped_ignored);
            if (whole) try expectStatus("", try unpack(&tmp, walked.archive, "out"));
        }
    };
}

test "files imported: a submodule in an ignored folder is sent as the repository it is" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const lib = try tmp.mkdir("lib");
    try fixture.expectRun(&.{ "git", "init", "-q", lib });
    _ = try tmp.writeFile("lib/.gitignore", "*.o\n");
    _ = try tmp.writeFile("lib/a.c", "LIB-SOURCE");
    try commitAll(lib, &.{});
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("repo/.gitignore", "vendor/\n");
    try fixture.expectRun(&.{ "git", "-C", repo, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", "-f", lib, "vendor/lib" });
    _ = try tmp.writeFile("repo/vendor/lib/a.o", "LIB-BUILT");
    _ = try tmp.writeFile("repo/vendor/lib/new.c", "LIB-NEW");
    _ = try tmp.writeFile("repo/vendor/notes", "VENDOR-NOTES");
    var walked = try walkTo(repo, &.{});
    defer walked.deinit();
    try testing.expect(walked.holds("LIB-SOURCE") and walked.holds("LIB-NEW"));
    try testing.expect(!walked.holds("LIB-BUILT") and !walked.holds("VENDOR-NOTES"));
}

test "files imported: an index that does not read as Git writes it takes nothing back in" {
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    _ = try tmp.writeFile("repo/.gitignore", "*.key\n");
    _ = try tmp.writeFile("repo/a.key", "TRACKED-KEY");
    try commitAll(repo, &.{"a.key"});
    const whole = try tmp.readFile(testing.allocator, "repo", ".git/index");
    defer testing.allocator.free(whole);
    for (0..whole.len + 1) |len| {
        _ = try tmp.writeFile("repo/.git/index", whole[0..len]);
        var walked = try walkTo(repo, &.{});
        defer walked.deinit();
        try testing.expectEqual(len == whole.len, walked.holds("TRACKED-KEY"));
    }
}

test "files imported: a file goes under the name Git tracks it by, whichever way the Mac spelled its accents" {
    // Off a Mac a name is its bytes, and Git tracks it by them.
    if (!sys.is_darwin) return;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const a = tmp.arena.allocator();
    for ([_][]const u8{ "true", "false" }, [_][]const u8{ apart, acute }) |composes, given| {
        errdefer std.debug.print("core.precomposeUnicode={s}\n", .{composes});
        const top = try std.fmt.allocPrint(a, "repo-{s}", .{composes});
        const repo = try tmp.mkdir(top);
        try fixture.expectRun(&.{ "git", "init", "-q", repo });
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/.gitignore", .{top}), "*.log\n");
        // Its folder and it, and one that a pattern ignores.
        _ = try tmp.mkdir(try std.fmt.allocPrint(a, "{s}/d{s}", .{ top, apart }));
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/d{s}/caf{s}.txt", .{ top, apart, apart }), "CAFE");
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/caf{s}.log", .{ top, apart }), "CAFE-LOG");
        try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.precomposeUnicode", composes });
        try commitAll(repo, &.{try std.fmt.allocPrint(a, "caf{s}.log", .{apart})});
        // The disk may spell it the other way than the index, either way round.
        if (std.mem.eql(u8, given, acute)) {
            try fixture.rename(try tmp.path(try std.fmt.allocPrint(a, "{s}/caf{s}.log", .{ top, apart })), try tmp.path("aside"));
            try fixture.rename(try tmp.path("aside"), try tmp.path(try std.fmt.allocPrint(a, "{s}/caf{s}.log", .{ top, acute })));
        }
        _ = try tmp.writeFile(try std.fmt.allocPrint(a, "{s}/new{s}.txt", .{ top, apart }), "NEW");
        for ([_]bool{ false, true }) |include_ignored| {
            var walked = try walkTo(repo, &.{ .include_ignored = include_ignored });
            defer walked.deinit();
            try testing.expect(walked.holds("CAFE-LOG"));
            const out = try unpack(&tmp, walked.archive, try std.fmt.allocPrint(a, "out-{s}-{}", .{ composes, include_ignored }));
            // One that Git does not track keeps the name it has.
            try expectStatus("?? new" ++ apart ++ ".txt\n", out);
        }
    }
}

test "files imported: a name Git tracks both ways is sent once, as the disk has it" {
    if (!sys.is_darwin) return;
    var tmp = try fixture.Tmp.make();
    defer tmp.remove();
    const repo = try tmp.mkdir("repo");
    try fixture.expectRun(&.{ "git", "init", "-q", repo });
    try fixture.expectRun(&.{ "git", "-C", repo, "config", "core.precomposeUnicode", "false" });
    const file = try tmp.writeFile("repo/caf" ++ apart, "CAFE");
    const id = try fixture.run(testing.allocator, &.{ "git", "-C", repo, "hash-object", "-w", file }, "", null);
    defer testing.allocator.free(id.out);
    for ([_][]const u8{ "caf" ++ apart, "caf" ++ acute }) |name| {
        const info = try std.fmt.allocPrint(tmp.arena.allocator(), "100644,{s},{s}", .{ std.mem.trimEnd(u8, id.out, "\n"), name });
        try fixture.expectRun(&.{ "git", "-C", repo, "update-index", "--add", "--cacheinfo", info });
    }
    var walked = try walkTo(repo, &.{});
    defer walked.deinit();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, walked.archive, "item/caf" ++ apart));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, walked.archive, "item/caf" ++ acute));
}
